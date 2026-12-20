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
function sandbox_flags(cfg, name; gpu=false)
    flags = ["--rm", "--name", name, "--user=1000:1000", "--cap-drop=all", "--security-opt=no-new-privileges",
             "--security-opt=seccomp=$(sandbox_seccomp(cfg))", "--tmpfs=/tmp:rw,size=4g,mode=1777", "--pids-limit=4096"]
    gpu ? push!(flags, "--device=nvidia.com/gpu=all") : push!(flags, "--read-only")
    return flags
end

const SECCOMP_DEFAULTS = ["/etc/containers/seccomp.json", "/usr/share/containers/seccomp.json"]
# Podman's default lets any container create namespaces, mount and use the kernel keyring
# (for nested containers). Code in the sandbox needs none of it, and user namespaces are
# the usual way into kernel bugs.
const DENIED_SYSCALLS = ["unshare", "setns", "mount", "umount", "umount2", "pivot_root", "mount_setattr",
                         "move_mount", "open_tree", "fsopen", "fsconfig", "fsmount", "fspick",
                         "open_by_handle_at", "name_to_handle_at", "keyctl", "add_key", "request_key",
                         "bpf", "userfaultfd", "perf_event_open"]
const CLONE_NAMESPACE_FLAGS = 0x7E020000

"Podman's default seccomp profile without the calls above, and `clone` only without namespace flags, as in Docker's."
function tightened_seccomp(default::AbstractDict)
    p = deepcopy(default)
    drop = Set([DENIED_SYSCALLS; "clone"; "clone3"])
    rules = Any[]
    for s in p["syscalls"]
        s["names"] = filter(n -> !(n in drop), s["names"])
        isempty(s["names"]) || push!(rules, s)
    end
    push!(rules, Dict("names" => ["clone"], "action" => "SCMP_ACT_ALLOW",
                      "args" => [Dict("index" => 0, "value" => CLONE_NAMESPACE_FLAGS, "valueTwo" => 0, "op" => "SCMP_CMP_MASKED_EQ")]))
    push!(rules, Dict("names" => ["clone3"], "action" => "SCMP_ACT_ERRNO", "errnoRet" => 38))   # ENOSYS: glibc falls back to clone
    push!(rules, Dict("names" => DENIED_SYSCALLS, "action" => "SCMP_ACT_ERRNO", "errnoRet" => 1))
    p["syscalls"] = rules
    return p
end

const SECCOMP_WRITTEN = Ref(false)

function sandbox_seccomp(cfg; defaults=SECCOMP_DEFAULTS)
    path = joinpath(state_dir(cfg), "seccomp-sandbox.json")
    SECCOMP_WRITTEN[] && isfile(path) && return path
    i = findfirst(isfile, defaults)
    i === nothing && error("no seccomp profile to start from in $(join(defaults, " or "))")
    write(path, JSON.json(tightened_seccomp(JSON.parse(read(defaults[i], String)))))
    SECCOMP_WRITTEN[] = true
    return path
end

"Why a sandbox writing into `workdir` must stop, or `nothing`."
function disk_problem(cfg, workdir)
    r = cfg["runner"]
    Base.Filesystem.diskstat(workdir).available < r["min_free_gb"] * 2^30 &&
        return "free disk space fell below $(r["min_free_gb"]) GB"
    used = dir_bytes(workdir)
    used !== nothing && used > r["max_job_gb"] * 2^30 && return "the review's files passed $(r["max_job_gb"]) GB"
    return nothing
end

function dir_bytes(dir)
    # Sandboxed files belong to sub-UIDs and may be unreadable to us outside `podman unshare`.
    podman = Sys.islinux() && Sys.which("podman") !== nothing
    cmd = podman ? `podman unshare du -sb $dir` : Sys.islinux() ? `du -sb $dir` : `du -sk $dir`
    n = tryparse(Int, first(split(read(pipeline(ignorestatus(cmd); stderr=devnull), String) * " x")))
    return n === nothing || Sys.islinux() ? n : 1024n
end

"`capture`, killing container `name` if `disk_problem` finds one. Returns (text, code, seconds, problem)."
function guarded_capture(cfg, cmd, name, workdir; every=15, kw...)
    done, why = Ref(false), Ref{Union{Nothing,String}}(nothing)
    @async while !done[]
        sleep(every)
        done[] && break
        why[] = disk_problem(cfg, workdir)
        why[] === nothing && continue
        try
            run(pipeline(ignorestatus(`podman kill $name`); stdout=devnull, stderr=devnull))
        catch
        end
        break
    end
    text, code, dt = try
        capture(cmd; kw...)
    finally
        done[] = true
    end
    return text, code, dt, why[]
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

# CUDA comes from the shared tools environment, stacked after the checkout's. Julia takes
# each dependency from the first environment that has it, so a checkout pinning part of the
# GPU stack at other versions breaks loading CUDA. GPU runs use instead a copy of the tools
# environment with the package added, resolved together (#15).
gpu_env(workdir, checkout) = joinpath(workdir, "depot", "environments", "gpu-$checkout")
run_project(workdir, checkout, gpu) =
    gpu && isdir(gpu_env(workdir, checkout)) ? "/depot/review/environments/gpu-$checkout" : "/work/$checkout"

function is_package(checkout)
    f = joinpath(checkout, "Project.toml")
    isfile(f) || return false
    p = try TOML.parsefile(f) catch; return false end
    return haskey(p, "name") && haskey(p, "uuid")
end

function install_script(gpu_checkouts)
    return """
        using Pkg
        for p in ("/work/head", "/work/base")
            isdir(p) || continue
            Pkg.activate(p); Pkg.instantiate()
            t = joinpath(p, "test")
            isfile(joinpath(t, "Project.toml")) && (Pkg.activate(t); Pkg.instantiate())
        end
        tools = "/depot/shared/environments/tools"
        for d in $(repr(gpu_checkouts))
            isfile(joinpath(tools, "Project.toml")) || break
            env = "/depot/review/environments/gpu-" * d
            try
                mkpath(env)
                for f in readdir(tools)
                    (f == "Project.toml" || startswith(f, "Manifest")) && write(joinpath(env, f), read(joinpath(tools, f)))
                end
                Pkg.activate(env); Pkg.develop(path="/work/" * d)
            catch e
                @warn "no GPU environment for the " * d * " checkout" exception=e
                rm(env; recursive=true, force=true)
            end
        end
        """
end

"Install the dependencies of the head and base checkouts, then precompile them offline."
function install_deps(cfg, workdir; log=println)
    r = cfg["runner"]
    ensure_proxy(cfg)
    prepare_dirs!(workdir)
    tag = basename(workdir)
    shared = shared_depot(cfg)
    gpu = r["gpu"] ? [d for d in ("head", "base") if is_package(joinpath(workdir, d))] : String[]
    script = install_script(gpu)
    mounts = String[]
    for d in ("head", "base")
        isdir(joinpath(workdir, d)) && append!(mounts, ["-v", "$(joinpath(workdir, d)):/work/$d:rw"])
    end
    common = vcat(DEPOT_ENV, mounts, ["-v", "$(joinpath(workdir, "depot")):/depot/review:rw",
                                      "-v", "$shared:/depot/shared:ro",
                                      "--cpus=$(r["cpus"])", "--memory=$(r["memory"])"])
    net = ["--network=$NETWORK", "-e", "HTTPS_PROXY=$PROXY_URL", "-e", "HTTP_PROXY=$PROXY_URL",
           "-e", "JULIA_PKG_SERVER=$(r["julia_pkg_server"])", "-e", "JULIA_PKG_PRECOMPILE_AUTO=0"]
    out, code, dt, why = guarded_capture(cfg, `podman run $(sandbox_flags(cfg, "air-install-$tag")) $net $common
                             --timeout=$(r["install_timeout_seconds"]) $(r["runner_image"]) julia --startup-file=no -e $script`,
                             "air-install-$tag", workdir)
    log("install: exit $code after $(round(Int, dt)) s" * (why === nothing ? "" : ", stopped: $why"))
    why === nothing || return false, out * "\nStopped: $why."
    code == 0 || return false, out
    pre = """
        using Pkg
        for p in ("/work/head", "/work/base")
            isdir(p) && (Pkg.activate(p); Pkg.precompile())
        end
        """
    out2, code2, dt2, why2 = guarded_capture(cfg, `podman run $(sandbox_flags(cfg, "air-precompile-$tag")) --network=none $common
                                -e JULIA_PKG_OFFLINE=true --timeout=$(r["install_timeout_seconds"])
                                $(r["runner_image"]) julia --startup-file=no -e $pre`, "air-precompile-$tag", workdir)
    log("precompile: exit $code2 after $(round(Int, dt2)) s" * (why2 === nothing ? "" : ", stopped: $why2"))
    code2 == 0 && why2 === nothing || return false, out * out2 * (why2 === nothing ? "" : "\nStopped: $why2.")
    built = filter(d -> isdir(gpu_env(workdir, d)), gpu)
    isempty(built) && return true, out * out2
    pre_gpu = """
        using Pkg
        for d in $(repr(built))
            Pkg.activate("/depot/review/environments/gpu-" * d); Pkg.precompile()
        end
        """
    # With the GPU visible, or CUDA's runtime package selects no toolkit when it compiles.
    name = "air-precompile-gpu-$tag"
    out3, code3, dt3, why3 = guarded_capture(cfg, `podman run $(sandbox_flags(cfg, name; gpu=true)) --network=none $common
                                -e JULIA_PKG_OFFLINE=true --timeout=$(r["install_timeout_seconds"])
                                $(r["runner_image"]) julia --startup-file=no -e $pre_gpu`, name, workdir)
    log("GPU environment ($(join(built, ", "))): exit $code3 after $(round(Int, dt3)) s" * (why3 === nothing ? "" : ", stopped: $why3"))
    code3 == 0 && why3 === nothing || foreach(d -> rm_sandboxed(gpu_env(workdir, d)), built)
    return true, out * out2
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
    name = "air-run-$(basename(workdir))-$k"
    cmd = `podman run $(sandbox_flags(cfg, name; gpu)) $limits $DEPOT_ENV $mounts -w /work/run
           $(r["runner_image"]) julia --startup-file=no --project=$(run_project(workdir, checkout, gpu)) /work/run/script.jl`
    out, code, dt, why = guarded_capture(cfg, cmd, name, workdir)
    log("run $k ($checkout$(gpu ? ", gpu" : "")): exit $code after $(round(Int, dt)) s" * (why === nothing ? "" : ", stopped: $why"))
    status = why !== nothing ? "stopped: $why" :
             code == 0 ? "exit 0" :
             dt >= timeout ? "killed at the $(timeout) s time limit" :
             code == 137 ? "killed, probably at the $(r["memory"]) memory limit" : "exit $code"
    return "[$status, $(round(dt; digits=1)) s wall time]\n$out", code != 0
end

"Update the shared depot's registry, so that installs resolve against recent releases."
function update_registry(cfg; log=println)
    ensure_proxy(cfg)
    r = cfg["runner"]
    out, code, dt = capture(`podman run $(sandbox_flags(cfg, "air-registry")) --network=$NETWORK
                             -e HTTPS_PROXY=$PROXY_URL -e HTTP_PROXY=$PROXY_URL -e JULIA_PKG_SERVER=$(r["julia_pkg_server"])
                             -e JULIA_DEPOT_PATH=/depot/shared: -e HOME=/tmp -v $(shared_depot(cfg)):/depot/shared:rw
                             --timeout=600 $(r["runner_image"]) julia --startup-file=no -e "using Pkg; Pkg.Registry.update()"`)
    log("registry update: exit $code after $(round(Int, dt)) s" * (code == 0 ? "" : "\n" * last(out, 2000)))
    return code == 0
end

const CONTAINERS = joinpath(dirname(@__DIR__), "containers")

"Rebuild the images on fresh base images (Julia patch releases, security fixes); the Claude CLI stays pinned."
function rebuild_images(cfg; log=println)
    r = cfg["runner"]
    ok = true
    for (c, image) in (("reviewer", r["reviewer_image"]), ("runner", r["runner_image"]), ("proxy", r["proxy_image"]))
        id() = strip(read(pipeline(ignorestatus(`podman image inspect --format '{{.Id}}' $image`); stderr=devnull), String))
        old = id()
        out, code, dt = capture(`podman build --pull=newer -q -t $image $(joinpath(CONTAINERS, c))`; limit=4000)
        log("image $c: exit $code after $(round(Int, dt)) s" * (code == 0 ? (id() == old ? ", unchanged" : ", updated") : "\n" * out))
        ok &= code == 0
        code == 0 && !isempty(old) && id() != old && run(pipeline(ignorestatus(`podman rmi $old`); stdout=devnull, stderr=devnull))
    end
    run(pipeline(ignorestatus(`podman rm -f $PROXY_NAME`); stdout=devnull, stderr=devnull))   # restarts from the new image
    return ok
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
        Pkg.activate("tools"; shared=true); Pkg.add($(repr(tools))); Pkg.update()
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
    out, code, dt = capture(`podman run $(sandbox_flags(cfg, "air-refresh"; gpu=r["gpu"])) --network=$NETWORK
                             -e HTTPS_PROXY=$PROXY_URL -e HTTP_PROXY=$PROXY_URL -e JULIA_PKG_SERVER=$(r["julia_pkg_server"])
                             -e JULIA_DEPOT_PATH=/depot/shared: -e HOME=/tmp $mounts --cpus=$(r["cpus"]) --memory=$(r["memory"])
                             $(r["runner_image"]) julia --startup-file=no -e $script`; limit=8000)
    log("refresh: exit $code after $(round(Int, dt)) s\n$out")
    return code == 0
end
