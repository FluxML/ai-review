const WORK = "/work"

struct AgentRun
    ok::Bool
    output::Union{Nothing,Dict{String,Any}}
    cost_usd::Float64
    turns::Int
    model_id::String
    limits::Vector{Dict{String,Any}}
    error::String
    log::String
end

local_mode(cfg) = cfg["runner"]["mode"] == "local"
api_key_auth(cfg) = get(cfg["budget"], "auth", "subscription") == "api_key"

function claude_args(cfg, model; schema=nothing, system_file=nothing, mcp=nothing, max_turns=cfg["models"]["max_turns"],
                     effort=cfg["models"]["effort"])
    allowed = mcp === nothing ? "Read,Grep,Glob" : "Read,Grep,Glob,mcp__runner__run"
    args = ["-p", "--model", model, "--output-format", "stream-json", "--verbose",
            "--tools", "Read,Grep,Glob", "--allowedTools", allowed,
            "--permission-mode", "dontAsk", "--restricted", "--strict-mcp-config",
            "--no-session-persistence", "--disable-slash-commands", "--max-turns", string(max_turns)]
    isempty(effort) || append!(args, ["--effort", effort])
    schema === nothing || append!(args, ["--json-schema", schema])
    system_file === nothing || append!(args, ["--append-system-prompt-file", system_file])
    mcp === nothing || append!(args, ["--mcp-config", mcp])
    api_key_auth(cfg) && push!(args, "--bare")
    return args
end

function reviewer_cmd(cfg, args; workdir=nothing, timeout_s=1800)
    if local_mode(cfg)
        return workdir === nothing ? `claude $args` : Cmd(`claude $args`; dir=workdir)
    end
    r = cfg["runner"]
    secret, var = api_key_auth(cfg) ? (get(r, "api_key_secret", "anthropic_api_key"), "ANTHROPIC_API_KEY") :
                                      (r["token_secret"], "CLAUDE_CODE_OAUTH_TOKEN")
    name = "air-review-" * (workdir === nothing ? randstring(8) : basename(workdir))
    flags = ["-i", "--rm", "--name", name, "--userns=nomap", "--cap-drop=all", "--security-opt=no-new-privileges",
             "--read-only", "--tmpfs=/tmp:rw,size=512m,mode=1777", "--tmpfs=/home/agent:rw,size=256m,mode=1777",
             "--pids-limit=512", "--memory=4g", "--cpus=2", "--timeout=$timeout_s",
             "--secret=$secret,type=env,target=$var",
             "-e", "HOME=/home/agent", "-e", "DISABLE_AUTOUPDATER=1", "-e", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1",
             "-e", "MCP_TOOL_TIMEOUT=$(1000 * (r["run_timeout_seconds"] + 900))", "-e", "MCP_TIMEOUT=30000"]
    if workdir !== nothing
        append!(flags, ["-v", "$(joinpath(workdir, "repo")):$WORK/repo:ro",
                        "-v", "$(joinpath(workdir, "input")):$WORK/input:ro", "-w", WORK])
        sock = joinpath(workdir, "run.sock")
        ispath(sock) && append!(flags, ["-v", "$sock:$SOCKET_IN_CONTAINER"])
    end
    return `podman run $flags $(r["reviewer_image"]) claude $args`
end

"Run Claude, streaming its JSON events to `logpath`; `prompt` is a file fed to stdin."
function run_claude(cmd::Cmd, prompt::AbstractString, logpath::AbstractString; timeout_s=1800)
    limits = Dict{String,Any}[]
    result = nothing
    proc = open(pipeline(ignorestatus(cmd); stdin=prompt, stderr=logpath * ".stderr"), "r")
    watchdog = Timer(_ -> process_running(proc) && kill(proc), timeout_s)
    open(logpath, "w") do log
        for line in eachline(proc)
            println(log, line)
            ev = try
                JSON.parse(line)
            catch
                continue
            end
            ev isa AbstractDict || continue
            t = get(ev, "type", "")
            t == "rate_limit_event" && push!(limits, tojulia(ev["rate_limit_info"]))
            t == "result" && (result = tojulia(ev))
        end
    end
    wait(proc)
    close(watchdog)
    if result === nothing
        err = isfile(logpath * ".stderr") ? first(read(logpath * ".stderr", String), 2000) : ""
        return AgentRun(false, nothing, 0.0, 0, "", limits, "no result (exit $(proc.exitcode)): $err", logpath)
    end
    usage = get(result, "modelUsage", Dict{String,Any}())
    model_id = isempty(usage) ? "" : first(sort(collect(keys(usage)); by=k -> -get(usage[k], "costUSD", 0.0)))
    out = get(result, "structured_output", nothing)
    ok = !get(result, "is_error", true) && out isa AbstractDict
    err = ok ? "" : "$(get(result, "subtype", "")): $(first(string(get(result, "result", "")), 500))"
    return AgentRun(ok, out isa AbstractDict ? out : nothing, Float64(get(result, "total_cost_usd", 0.0)),
                    get(result, "num_turns", 0), model_id, limits, err, logpath)
end

function pretty_model(id::AbstractString)
    m = match(r"claude-([a-z]+)-(\d+)-(\d+)", id)
    m === nothing && return isempty(id) ? "Claude" : id
    return "Claude $(titlecase(m.captures[1])) $(m.captures[2]).$(m.captures[3])"
end

"A tiny call that returns the current rate-limit utilization."
function probe_usage(cfg, logdir)
    prompt = joinpath(logdir, "probe-prompt.txt")
    write(prompt, "Reply with the single word: ok")
    args = claude_args(cfg, cfg["budget"]["probe_model"]; max_turns=1, effort="low")
    args[findfirst(==("--tools"), args)+1] = ""
    return run_claude(reviewer_cmd(cfg, args; timeout_s=120), prompt, joinpath(logdir, "probe.jsonl"); timeout_s=180)
end
