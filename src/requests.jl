# Reviews and triages asked for by hand, with `ai-review trigger` or the review command in a
# comment. Each request is a file in the requests folder: the running service is the only one
# to read the state file, so asking never races with it.

const REVIEW_COMMAND = "/ai-review review"
const REQUEST_TICK_SECONDS = 15
const REQUEST_MAX_ATTEMPTS = 5

requests_dir(cfg) = mkpath(joinpath(state_dir(cfg), "requests"))
pid_path(cfg) = joinpath(state_dir(cfg), "serve.pid")

"OWNER/REPO#N, from that form or from the GitHub link of the PR or issue."
function parse_ref(ref)
    s = strip(ref)
    m = match(r"^([\w.-]+/[\w.-]+)#(\d+)$", s)
    m === nothing && (m = match(r"^https://github\.com/([\w.-]+/[\w.-]+)/(?:pull|issues)/(\d+)(?:[/?#].*)?$", s))
    m === nothing && error("expected OWNER/REPO#NUMBER or the link of a PR or issue, got $ref")
    return "$(m.captures[1])#$(m.captures[2])"
end

"Queue a review or triage of `ref` for the service; `comment` is the comment that asked, if any."
function request!(cfg, ref; by="cli", comment=nothing)
    ref = parse_ref(ref)
    t = now(UTC)
    name = "$(Dates.format(t, "yyyymmddTHHMMSSsss"))-$(string(rand(UInt32); base=16, pad=8))-$(replace(ref, r"[^\w.-]" => "_")).json"
    path = joinpath(requests_dir(cfg), name)
    write(path * ".tmp", JSON.json(Dict("ref" => ref, "at" => isotime(t), "by" => by, "comment" => comment)))
    mv(path * ".tmp", path; force=true)
    return path
end

pending_requests(cfg) = sort!(filter(f -> endswith(f, ".json"), readdir(requests_dir(cfg); join=true)))

function service_running(cfg)
    f = pid_path(cfg)
    isfile(f) || return false
    pid = tryparse(Int32, strip(read(f, String)))
    pid === nothing && return false
    return ccall(:kill, Cint, (Cint, Cint), pid, 0) == 0 || Libc.errno() == Libc.EPERM
end

function react!(gh, comment, content; log=logline)
    comment === nothing && return
    try
        ghpost(gh, "/repos/$(comment["repo"])/issues/comments/$(comment["id"])/reactions", Dict("content" => content))
    catch e
        log("could not react to the comment: " * sprint(showerror, e))
    end
end

"Why a request is not run, or `nothing`."
function request_skip_reason(cfg, st, job, req)
    lowercase(job.repo) in Set(lowercase(fullrepo(cfg, r)) for r in cfg["github"]["repos"]) ||
        return "not a watched repository"
    get(job.item, "state", "open") == "open" || return "closed"
    key = "$(job.repo)#$(job.number)"
    since(e) = haskey(e, "model") && parsetime(e["at"]) >= parsetime(req["at"])
    if job.kind == :pr
        any(e -> since(e) && e["sha"] == job.sha, get(get(st.data["prs"], key, Dict()), "reviews", Any[])) &&
            return "already reviewed since the request"
    else
        e = get(st.data["issues"], key, nothing)
        e !== nothing && since(e) && return "already triaged since the request"
    end
    return nothing
end

"""
Run the queued requests, oldest first, skipping the selection rules (quiet period, drafts,
threads open before the bot started, re-review limits) but not the budget gate or the security
check. Returns how many ran, and whether the budget gate or GitHub stopped them; those left wait
for the next poll, and a request is dropped after failing on GitHub `REQUEST_MAX_ATTEMPTS` times.
"""
function process_requests!(cfg, gh, st, reg; log=logline,
                           gate=st -> budget_gate(cfg, st; refresh=() -> refresh_usage!(cfg, st)),
                           review=job -> process_job!(cfg, gh, st, job; log, reg, rethrow_transient=true))
    n = 0
    for f in pending_requests(cfg)
        req = try
            JSON.parsefile(f)
        catch
            log("dropping the unreadable request $(basename(f))"); rm(f; force=true); continue
        end
        g = gate(st)
        g.ok || (log("paused: $(g.reason); the requested review of $(req["ref"]) waits"); return (ran=n, paused=true))
        comment = get(req, "comment", nothing)
        try
            job = job_for(cfg, gh, req["ref"])
            why = request_skip_reason(cfg, st, job, req)
            if why === nothing
                log("requested by $(req["by"]): $(req["ref"])")
                job.kind == :pr && get!(st.data["prs"], "$(job.repo)#$(job.number)",
                                        Dict{String,Any}("seen" => Dict{String,Any}(), "reviews" => Any[], "baseline" => ""))
                review(job) === nothing && react!(gh, comment, "confused"; log)
                n += 1
            else
                log("not running the requested review of $(req["ref"]): $why")
                react!(gh, comment, "confused"; log)
            end
        catch e
            attempts = get(req, "attempts", 0) + 1
            if transient(e) && attempts < REQUEST_MAX_ATTEMPTS
                req["attempts"] = attempts
                write(f * ".tmp", JSON.json(req))
                mv(f * ".tmp", f; force=true)
                log("the requested review of $(req["ref"]) waits for GitHub (attempt $attempts): " * sprint(showerror, e))
                save!(st)
                return (ran=n, paused=true)
            end
            log("the requested review of $(req["ref"]) failed: " * sprint(showerror, e))
            react!(gh, comment, "confused"; log)
        end
        rm(f; force=true)
        save!(st)
    end
    return (ran=n, paused=false)
end

function run_requests!(cfg; log=logline)
    isempty(pending_requests(cfg)) && return (ran=0, paused=false)
    st = load_state(state_path(cfg))
    gh = GitHub(cfg)
    cfg = with_repos(cfg, resolve_repos(cfg, gh))
    try
        return process_requests!(cfg, gh, st, load_registry(cfg, gh; log); log)
    finally
        save!(st)
    end
end

"Sleep `seconds`, running requests as they come; after the budget gate stops one, wait out the rest."
function wait_for_requests(cfg, seconds; log=logline, tick=REQUEST_TICK_SECONDS)
    deadline = time() + seconds
    while time() < deadline
        sleep(min(tick, max(0.0, deadline - time())))
        r = try
            run_requests!(cfg; log)
        catch e
            log("requests failed: " * sprint(showerror, e)); (ran=0, paused=true)
        end
        r.paused && (sleep(max(0.0, deadline - time())); return)
    end
end
