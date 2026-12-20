# Running PR code: rootless Podman containers with no token, no network (except the
# package install step, which goes through the allowlisting proxy) and capped resources.

const NETWORK = "ai-review-int"
const PROXY_NAME = "ai-review-proxy"
const NETWORK_SUBNET = "10.89.77.0/24"
const PROXY_IP = "10.89.77.2"
const PROXY_URL = "http://$PROXY_IP:8888"

shared_depot(cfg) = mkpath(joinpath(cache_dir(cfg), "depot"))

# Code runs as an unprivileged user (a sub-UID on the host) with no capabilities. GPU runs
# cannot have a read-only root: NVIDIA's CDI hooks write into it before the container starts.
function sandbox_flags(name; gpu=false)
    flags = ["--rm", "--name", name, "--user=1000:1000", "--cap-drop=all", "--security-opt=no-new-privileges",
             "--tmpfs=/tmp:rw,size=4g,mode=1777", "--pids-limit=4096"]
    gpu ? push!(flags, "--device=nvidia.com/gpu=all") : push!(flags, "--read-only")
    return flags
end

const DEPOT_ENV = ["-e", "JULIA_DEPOT_PATH=/depot/review:/depot/shared:", "-e", "JULIA_LOAD_PATH=@:@tools:@stdlib",
                   "-e", "HOME=/tmp"]

"Delete a directory that sandbox containers wrote into (their files belong to sub-UIDs)."
function rm_sandboxed(dir)
    isdir(dir) || return
    Sys.islinux() && success(`podman unshare rm -rf $dir`) && return
    rm(dir; recursive=true, force=true)
end

function capture(cmd::Cmd; limit=20000)
    out = IOBuffer()
    t0 = time()
    p = run(pipeline(ignorestatus(cmd); stdout=out, stderr=out); wait=true)
    text = String(take!(out))
    if length(text) > limit
        text = first(text, limit ÷ 4) * "\n[… $(length(text) - limit) characters cut …]\n" * last(text, 3limit ÷ 4)
    end
    return text, p.exitcode, time() - t0
end

loadavg() = parse(Float64, first(split(read("/proc/loadavg", String))))

function wait_for_cpu(cfg; max_wait=600)
    Sys.islinux() || return true
    t0 = time()
    while loadavg() > cfg["runner"]["max_load"]
        time() - t0 > max_wait && return false
        sleep(30)
    end
    return true
end

function gpu_free(cfg)
    apps = try readchomp(`nvidia-smi --query-compute-apps=pid --format=csv,noheader`) catch; return false end
    isempty(strip(apps)) || return false
    used = parse(Int, strip(readchomp(`nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits`)))
    return used <= cfg["runner"]["gpu_max_used_mib"]
end

"Whether systemd delegates the cpuset controller to this user's containers (needed to pin cores)."
function cpuset_delegated()
    f = "/sys/fs/cgroup/user.slice/user-$(readchomp(`id -u`)).slice/user@$(readchomp(`id -u`)).service/cgroup.controllers"
    isfile(f) && occursin("cpuset", read(f, String))
end

function prepare_dirs!(workdir)
    for d in ("depot", "head", "base", "runs")
        p = joinpath(workdir, d)
        isdir(p) || continue
        run(`chmod -R a+rwX $p`)
    end
    p = mkpath(joinpath(workdir, "depot"))
    chmod(p, 0o777)
end

"Install the dependencies of the head and base checkouts, then precompile them offline."
function install_deps(cfg, workdir; log=println)
    r = cfg["runner"]
    ensure_proxy(cfg)
    prepare_dirs!(workdir)
    tag = basename(workdir)
    shared = shared_depot(cfg)
    script = """
        using Pkg
        for p in ("/work/head", "/work/base")
            isdir(p) || continue
            Pkg.activate(p); Pkg.instantiate()
            t = joinpath(p, "test")
            isfile(joinpath(t, "Project.toml")) && (Pkg.activate(t); Pkg.instantiate())
        end
        """
    mounts = String[]
    for d in ("head", "base")
        isdir(joinpath(workdir, d)) && append!(mounts, ["-v", "$(joinpath(workdir, d)):/work/$d:rw"])
    end
    common = vcat(DEPOT_ENV, mounts, ["-v", "$(joinpath(workdir, "depot")):/depot/review:rw",
                                      "-v", "$shared:/depot/shared:ro",
                                      "--cpus=$(r["cpus"])", "--memory=$(r["memory"])"])
    net = ["--network=$NETWORK", "-e", "HTTPS_PROXY=$PROXY_URL", "-e", "HTTP_PROXY=$PROXY_URL",
           "-e", "JULIA_PKG_SERVER=$(r["julia_pkg_server"])", "-e", "JULIA_PKG_PRECOMPILE_AUTO=0"]
    out, code, dt = capture(`podman run $(sandbox_flags("air-install-$tag")) $net $common
                             --timeout=$(r["install_timeout_seconds"]) $(r["runner_image"]) julia --startup-file=no -e $script`)
    log("install: exit $code after $(round(Int, dt)) s")
    code == 0 || return false, out
    pre = """
        using Pkg
        for p in ("/work/head", "/work/base")
            isdir(p) && (Pkg.activate(p); Pkg.precompile())
        end
        """
    out2, code2, dt2 = capture(`podman run $(sandbox_flags("air-precompile-$tag")) --network=none $common
                                -e JULIA_PKG_OFFLINE=true --timeout=$(r["install_timeout_seconds"])
                                $(r["runner_image"]) julia --startup-file=no -e $pre`)
    log("precompile: exit $code2 after $(round(Int, dt2)) s")
    return code2 == 0, out * out2
end

"The `run` tool: execute `args[\"code\"]` in a sandbox. Returns (text, iserror)."
function run_code(cfg, workdir, args; log=println)
    r = cfg["runner"]
    checkout = get(args, "checkout", "head")
    checkout in ("head", "base") || return "`checkout` must be \"head\" or \"base\".", true
    isdir(joinpath(workdir, checkout)) || return "No `$checkout` checkout in this review.", true
    timeout = clamp(something(get(args, "timeout_seconds", nothing), r["run_timeout_seconds"]), 10, r["run_timeout_seconds"])
    gpu = get(args, "gpu", false) === true
    if gpu
        r["gpu"] || return "No GPU on this host.", true
        gpu_free(cfg) || return "The GPU is in use by someone else right now; run on the CPU or skip the GPU check.", true
    end
    wait_for_cpu(cfg) || return "The machine is busy; no run was started. Skip this check.", true
    k = length(readdir(mkpath(joinpath(workdir, "runs")))) + 1
    rundir = mkpath(joinpath(workdir, "runs", string(k)))
    write(joinpath(rundir, "script.jl"), args["code"])
    run(`chmod -R a+rX $rundir`)
    shared = shared_depot(cfg)
    mounts = ["-v", "$(joinpath(workdir, "depot")):/depot/review:rw", "-v", "$shared:/depot/shared:ro",
              "-v", "$rundir:/work/run:ro"]
    for d in ("head", "base")
        isdir(joinpath(workdir, d)) && append!(mounts, ["-v", "$(joinpath(workdir, d)):/work/$d:ro"])
    end
    pin = isempty(r["cpuset"]) || !cpuset_delegated() ? String[] : ["--cpuset-cpus=$(r["cpuset"])"]
    limits = ["--network=none", "--cpus=$(r["cpus"])", pin..., "--memory=$(r["memory"])",
              "--timeout=$timeout", "-e", "JULIA_NUM_THREADS=$(r["cpus"])", "-e", "JULIA_PKG_OFFLINE=true"]
    cmd = `podman run $(sandbox_flags("air-run-$(basename(workdir))-$k"; gpu)) $limits $DEPOT_ENV $mounts -w /work/run
           $(r["runner_image"]) julia --startup-file=no --project=/work/$checkout /work/run/script.jl`
    out, code, dt = capture(cmd)
    log("run $k ($checkout$(gpu ? ", gpu" : "")): exit $code after $(round(Int, dt)) s")
    status = code == 0 ? "exit 0" :
             dt >= timeout ? "killed at the $(timeout) s time limit" :
             code == 137 ? "killed, probably at the $(r["memory"]) memory limit" : "exit $code"
    return "[$status, $(round(dt; digits=1)) s wall time]\n$out", code != 0
end

"Start the allowlisting proxy and its internal network if they are not running."
function ensure_proxy(cfg)
    # No DNS on the internal network: containers there resolve nothing and reach only the proxy's address.
    if success(`podman network exists $NETWORK`) &&
       strip(readchomp(`podman network inspect $NETWORK --format '{{.DNSEnabled}}'`)) == "true"
        run(ignorestatus(`podman rm -f $PROXY_NAME`))
        run(`podman network rm $NETWORK`)
    end
    success(`podman network exists $NETWORK`) ||
        run(`podman network create --internal --disable-dns --subnet=$NETWORK_SUBNET $NETWORK`)
    state = strip(read(pipeline(ignorestatus(`podman container inspect -f '{{.State.Running}}' $PROXY_NAME`); stderr=devnull), String))
    state == "true" && return
    run(ignorestatus(`podman rm -f $PROXY_NAME`))
    dns = ["--dns=$s" for s in upstream_dns()]
    run(`podman run -d --name $PROXY_NAME --network=podman --network=$NETWORK:ip=$PROXY_IP $dns --userns=nomap --cap-drop=all
         --security-opt=no-new-privileges --read-only --tmpfs=/tmp --restart=always $(cfg["runner"]["proxy_image"])`)
end

"The host's upstream DNS servers: the internal network's resolver does not answer for outside names."
function upstream_dns()
    for f in ("/run/systemd/resolve/resolv.conf", "/etc/resolv.conf")
        isfile(f) || continue
        servers = [m.captures[1] for m in eachmatch(r"^nameserver\s+(\S+)"m, read(f, String))]
        filter!(s -> !startswith(s, "127."), servers)
        isempty(servers) || return servers
    end
    return ["1.1.1.1"]
end

"Update the shared depot: General registry, the tools environment and each repo's default-branch dependencies."
function refresh_depot(cfg; log=println)
    ensure_proxy(cfg)
    r = cfg["runner"]
    shared = shared_depot(cfg)
    chmod(shared, 0o777)
    tools = r["gpu"] ? ["BenchmarkTools", "Chairmarks", "CUDA", "cuDNN"] : ["BenchmarkTools", "Chairmarks"]
    mounts = ["-v", "$shared:/depot/shared:rw"]
    repos = String[]
    for repo in cfg["github"]["repos"]
        full = fullrepo(cfg, repo)
        mirror_fetch!(cfg, full, ["+HEAD:refs/heads/_default"])
        dest = joinpath(cache_dir(cfg), "default-checkouts", basename(full))
        rm_sandboxed(dest)
        extract!(mirror_dir(cfg, full), "refs/heads/_default", dest)
        isfile(joinpath(dest, "Project.toml")) || (rm_sandboxed(dest); continue)
        run(`chmod -R a+rwX $dest`)
        append!(mounts, ["-v", "$dest:/work/$(basename(full)):rw"])
        push!(repos, "/work/$(basename(full))")
    end
    script = """
        using Pkg
        Pkg.Registry.update()
        Pkg.activate("tools"; shared=true); Pkg.add($(repr(tools)))
        for p in $(repr(repos))
            try
                Pkg.activate(p); Pkg.instantiate()
            catch e
                @warn "instantiate failed" p exception=e
            end
        end
        Pkg.activate("tools"; shared=true); Pkg.precompile()
        """
    # Separate top-level statements, so CUDA's methods are visible once it is loaded.
    r["gpu"] && (script *= """
        using CUDA
        CUDA.functional() ? CUDA.precompile_runtime() : @warn "CUDA is not functional in the refresh container"
        """)
    out, code, dt = capture(`podman run $(sandbox_flags("air-refresh"; gpu=r["gpu"])) --network=$NETWORK
                             -e HTTPS_PROXY=$PROXY_URL -e HTTP_PROXY=$PROXY_URL -e JULIA_PKG_SERVER=$(r["julia_pkg_server"])
                             -e JULIA_DEPOT_PATH=/depot/shared: -e HOME=/tmp $mounts --cpus=$(r["cpus"]) --memory=$(r["memory"])
                             $(r["runner_image"]) julia --startup-file=no -e $script`; limit=8000)
    log("refresh: exit $code after $(round(Int, dt)) s\n$out")
    return code == 0
end
