module AIReview

using Base64, Dates, Random, Sockets, TOML
using HTTP, JSON, SHA

include("config.jl")
include("state.jl")
include("github.jl")
include("select.jl")
include("coordination.jl")
include("feedback.jl")
include("requests.jl")
include("screen.jl")
include("routing.jl")
include("checkout.jl")
include("render.jl")
include("context.jl")
include("agent.jl")
include("budget.jl")
include("broker.jl")
include("runner.jl")

const PROMPTS = joinpath(dirname(@__DIR__), "prompts")

logline(msg) = (println(stdout, Dates.format(now(), "yyyy-mm-dd HH:MM:SS"), "  ", msg); flush(stdout))

state_path(cfg) = joinpath(state_dir(cfg), "state.json")
logs_dir(cfg) = mkpath(joinpath(state_dir(cfg), "logs", Dates.format(now(UTC), "yyyy-mm")))

const SECRET_CACHE = String[]

function known_secrets(cfg, gh)
    if isempty(SECRET_CACHE)
        for name in (cfg["runner"]["token_secret"], get(cfg["runner"], "api_key_secret", "anthropic_api_key"))
            local_mode(cfg) && break
            s = try
                readchomp(pipeline(`podman secret inspect --showsecret --format '{{.SecretData}}' $name`; stderr=devnull))
            catch
                ""
            end
            isempty(s) || push!(SECRET_CACHE, s)
        end
        for var in ("CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY")
            isempty(get(ENV, var, "")) || push!(SECRET_CACHE, ENV[var])
        end
    end
    return vcat(SECRET_CACHE, filter(!isempty, [gh.token; collect(values(gh.owner_tokens))]))
end

function refresh_usage!(cfg, st)
    res = probe_usage(cfg, logs_dir(cfg))
    ledger_entry!(st, res; kind="probe", key="")
    ok = update_usage!(st, res.limits)
    save!(st)
    return ok
end

function write_inputs!(cfg, ctx)
    input = joinpath(ctx.workdir, "input")
    kind = ctx.job.kind == :pr ? "review" : "triage"
    system = read(joinpath(PROMPTS, "$kind-system.md"), String)
    write(joinpath(input, "system.md"), system)
    if local_mode(cfg)
        w = ctx.workdir
        write(joinpath(input, "system.local.md"), replace(system, "$WORK/" => "$w/"))
        write(joinpath(input, "prompt.local.md"), replace(read(joinpath(input, "prompt.md"), String), "$WORK/" => "$w/"))
    end
    run(`chmod -R a+rX $input`)
    return JSON.json(JSON.parse(read(joinpath(PROMPTS, "$kind-schema.json"), String)))
end

function run_review(cfg, ctx, model, schema, broker; system="system", prompt="prompt", tag="")
    input = joinpath(ctx.workdir, "input")
    loc = local_mode(cfg)
    system_file = loc ? joinpath(input, "$system.local.md") : "$WORK/input/$system.md"
    prompt = joinpath(input, loc ? "$prompt.local.md" : "$prompt.md")
    mcp = broker === nothing ? nothing : mcp_config(broker; host=loc ? "127.0.0.1" : "host.containers.internal")
    timeout = 60 * cfg["models"]["timeout_minutes"]
    args = claude_args(cfg, model; schema, system_file, mcp)
    log = joinpath(logs_dir(cfg), "$(basename(ctx.workdir))-$(isempty(tag) ? "" : "$tag-")$model.jsonl")
    return run_claude(reviewer_cmd(cfg, args; workdir=ctx.workdir, timeout_s=timeout), prompt, log; timeout_s=timeout + 60)
end

shadow_ref(body, repo) = replace(body, r"(?<![\w/])#(\d+)" => SubstitutionString("$repo#\\1"))

"Comments go out as the account `github.post_as` names: the GitHub App, or the maintainer's own."
function check_posting_identity(cfg, gh)
    cfg["mode"]["post"] || return false
    who = get(cfg["github"], "post_as", "app")
    who in ("app", "user") || error("github.post_as must be \"app\" or \"user\", not $(repr(who))")
    who == "app" && gh.app_id == 0 &&
        error("github.post_as = \"app\" needs the GitHub App (github.app_id); refusing to post with a personal token")
    return false
end

"Post as the maintainer without subscribing them to every thread the bot comments on."
function keeping_subscription(f, cfg, gh, job; log)
    gh.app_id == 0 && cfg["mode"]["post"] || return f()
    node = get(job.item, "node_id", nothing)
    prior = node === nothing ? nothing : try
        thread_subscription(gh, node; owner=first(split(job.repo, '/')))
    catch e
        log("could not read the thread subscription: " * sprint(showerror, e)); nothing
    end
    result = f()
    if prior in ("UNSUBSCRIBED", "IGNORED")
        try
            set_thread_subscription!(gh, node, prior; owner=first(split(job.repo, '/')))
        catch e
            log("could not restore the thread subscription: " * sprint(showerror, e))
        end
    end
    return result
end

"The shadow repo receives issues under the maintainer's own name, so it must be private."
function check_shadow_repo(sgh, srepo)
    get(ghget(sgh, "/repos/$srepo"), "private", false) === true ||
        error("mode.shadow_repo = $srepo is not a private repository; refusing to post shadow reviews there")
end

"Post (or, in shadow mode, write) the comment that `render(inline)` gives, after the comments on specific lines."
function publish!(cfg, gh, st, ctx, render, inline, labels, entry; log=logline)
    if cfg["mode"]["post"]
        return keeping_subscription(cfg, gh, ctx.job; log) do
            done = post_inline!(gh, ctx, inline, entry["model_name"]; log)
            post!(cfg, gh, st, ctx, render(done), labels)
        end
    end
    return write_shadow!(cfg, ctx, render(inline) * shadow_inline(inline), labels, entry)
end

"Post `inline` findings as one review of comments on their lines; returns those now on the PR."
function post_inline!(gh, ctx, inline, model_name; log=logline)
    isempty(inline) && return Any[]
    job = ctx.job
    me = whoami(gh)
    existing = try
        ghget(gh, "/repos/$(job.repo)/pulls/$(job.number)/comments"; query=Dict("per_page" => "100"))
    catch e
        log("could not list the PR's line comments: " * sprint(showerror, e)); Any[]
    end
    have = Set{Tuple{String,Int,String}}()
    for c in existing
        m = match(INLINE_MARKER, something(get(c, "body", nothing), ""))
        (m === nothing || get(c, "line", nothing) === nothing || get(get(c, "user", Dict()), "login", "") != me) && continue
        push!(have, (c["path"], c["line"], m.captures[1]))
    end
    new = filter(f -> !((f["file"], f["line"], inline_key(f)) in have), inline)
    isempty(new) && return inline
    comments = [Dict("path" => f["file"], "line" => f["line"], "side" => "RIGHT", "body" => render_inline(f)) for f in new]
    try
        ghpost(gh, "/repos/$(job.repo)/pulls/$(job.number)/reviews",
               Dict("commit_id" => job.sha, "event" => "COMMENT", "body" => inline_review_body(model_name), "comments" => comments))
        return inline
    catch e
        log("comments on lines failed, keeping them in the summary: " * sprint(showerror, e))
        return filter(f -> !any(x -> x === f, new), inline)
    end
end

function post!(cfg, gh, st, ctx, body, labels)
    job = ctx.job
    key = "$(job.repo)#$(job.number)"
    check_posting_identity(cfg, gh)
    if job.kind == :pr
        cid = get(st.data["prs"][key], "comment_id", nothing)
        r = cid === nothing ? nothing :
            ghrequest(gh, "PATCH", "/repos/$(job.repo)/issues/comments/$cid"; body=Dict("body" => body), allow=(404,))
        if r === nothing || r.status == 404
            c = ghpost(gh, "/repos/$(job.repo)/issues/$(job.number)/comments", Dict("body" => body))
            st.data["prs"][key]["comment_id"] = c["id"]
            return c["html_url"]
        end
        return ghjson(r)["html_url"]
    else
        c = ghpost(gh, "/repos/$(job.repo)/issues/$(job.number)/comments", Dict("body" => body))
        # Failing here must not fail the job: posting again would repeat the comment.
        isempty(labels) || try
            ghpost(gh, "/repos/$(job.repo)/issues/$(job.number)/labels", Dict("labels" => labels))
        catch e
            logline("could not add labels to $(job.repo)#$(job.number): " * sprint(showerror, e))
        end
        return c["html_url"]
    end
end

function write_shadow!(cfg, ctx, body, labels, entry)
    job = ctx.job
    key = "$(job.repo)#$(job.number)"
    dir = mkpath(joinpath(state_dir(cfg), "shadow", replace(job.repo, '/' => "__")))
    name = "$(job.kind)-$(job.number)-$(job.kind == :pr ? first(job.sha, 7) : Dates.format(now(UTC), "yyyymmddHHMM"))"
    write(joinpath(dir, name * ".md"), body)
    write(joinpath(dir, name * ".json"), JSON.json(entry; pretty=true))
    srepo = cfg["mode"]["shadow_repo"]
    isempty(srepo) && return joinpath(dir, name * ".md")
    sgh = GitHub(Dict{String,Any}("github" => Dict{String,Any}("org" => "", "app_id" => 0, "post_as" => "user",
                                                               "token_file" => cfg["github"]["token_file"])))
    check_shadow_repo(sgh, srepo)
    title = "[$(job.kind == :pr ? "review" : "triage")] $key · $(entry["model_name"])" *
            (job.kind == :pr ? " · risk $(get(entry["output"], "risk", "?"))" : "")
    head = "Shadow $(job.kind == :pr ? "review" : "triage") of https://github.com/$(job.repo)/$(job.kind == :pr ? "pull" : "issues")/$(job.number)" *
           (isempty(labels) ? "" : " · would add labels: " * join(labels, ", ")) *
           " · cost \$$(round(entry["cost_usd"]; digits=2)), $(entry["turns"]) turns" *
           (isempty(entry["route_reasons"]) ? "" : " · strong model: " * join(entry["route_reasons"], "; ")) * "\n\n---\n\n"
    issue = ghpost(sgh, "/repos/$srepo/issues", Dict("title" => title, "body" => head * shadow_ref(body, job.repo)))
    return issue["html_url"]
end

"Count a failure; after `limit` of them on the same commit or issue, stop trying it."
function record_failure!(st, job, msg; log, limit=2)
    key = "$(job.repo)#$(job.number)"
    log("FAILED $key: $msg")
    tbl = job.kind == :pr ? get!(st.data["prs"][key], "failures", Dict{String,Any}()) :
                            get!(st.data, "issue_failures", Dict{String,Any}())
    k = job.kind == :pr ? job.sha : key
    tbl[k] = get(tbl, k, 0) + 1
    if tbl[k] >= limit
        done = Dict{String,Any}("sha" => job.sha, "at" => isotime(), "failed" => msg)
        job.kind == :pr ? push!(st.data["prs"][key]["reviews"], done) : (st.data["issues"][key] = done)
    end
end

"Whether new commits reached the PR while it was being reviewed: only its latest state is worth posting."
head_moved(gh, job) = job.kind == :pr && ghget(gh, "/repos/$(job.repo)/pulls/$(job.number)")["head"]["sha"] != job.sha

function drop_stale(key, why; log)
    log("dropped the result for $key: $why")
    return nothing
end

const TRANSIENT_FAILURE_LIMIT = 4

"Seconds to wait before each new attempt to post a finished review, while GitHub fails transiently."
const POST_RETRY_WAITS = Ref([60.0, 120.0, 300.0, 600.0])

"Run `f`, again after each of `waits` while it fails transiently: a finished review is worth waiting for."
function with_retries(f; log=logline, waits=POST_RETRY_WAITS[])
    for w in waits
        try
            return f()
        catch e
            transient(e) || rethrow()
            log("posting failed, retrying in $(round(Int, w)) s: " * sprint(showerror, e))
            sleep(w)
        end
    end
    return f()
end

"Why a finished review should not be posted, or `nothing`; when GitHub cannot say, post it."
function stale_after_review(cfg, gh, reg, job; log=logline)
    try
        return stale_reason(cfg, gh, reg, job)
    catch e
        transient(e) || rethrow()
        log("could not check $(job.repo)#$(job.number) for new commits; posting anyway: " * sprint(showerror, e))
        return nothing
    end
end

"Review one PR or triage one issue: prepare, run the agent (escalating if asked), check, publish."
function process_job!(cfg, gh, st, job::Job; log=logline, keep=false, reg=nothing, rethrow_transient=false)
    key = "$(job.repo)#$(job.number)"
    workroot = mkpath(joinpath(cache_dir(cfg), "work"))
    workdir = mktempdir(workroot; prefix="$(basename(job.repo))-$(job.number)-", cleanup=false)
    chmod(workdir, 0o755)
    broker = nothing
    try
        prep = job.kind == :pr ? prepare_pr(cfg, gh, job, workdir) : prepare_issue(cfg, gh, job, workdir)
        prep === nothing && (log("skip $key: changed since it was selected"); return nothing)
        if first(prep) === :too_big
            log("skip $key: $(last(prep)) changed lines is above the limit")
            push!(st.data["prs"][key]["reviews"], Dict{String,Any}("sha" => job.sha, "at" => isotime(), "skipped" => "too large"))
            return nothing
        end
        ctx, _ = prep
        (why = stale_reason(cfg, gh, reg, job)) === nothing || (log("skip $key: $why"); return nothing)
        can_run = ctx.can_run && cfg["runner"]["mode"] == "podman"
        check = nothing
        if can_run && needs_screening(cfg, job)
            check = screen_pr!(cfg, st, ctx; log)
            log("security check of $key with $(check.model): $(check.verdict)")
            check.verdict == "malicious" && log("ALERT $key: the security check judged the PR malicious: $(check.summary)")
            if !check.safe
                can_run = false
                open(io -> print(io, screen_note(check)), joinpath(workdir, "input", "prompt.md"), "a")
            end
        end
        schema = write_inputs!(cfg, ctx)
        if can_run
            ok, out = install_deps(cfg, workdir; log)
            if ok
                broker = start_socket_broker(args -> run_code(cfg, workdir, args; log), joinpath(workdir, "run.sock"))
            else
                log("dependency install failed for $key:\n$(last(out, 3000))")
                open(joinpath(workdir, "input", "prompt.md"), "a") do io
                    println(io, "\n## Note\n\nInstalling the dependencies failed, so the `run` tool is unavailable after all.")
                end
            end
        end
        log("$(job.kind == :pr ? "reviewing" : "triaging") $key with $(ctx.model)" *
            (isempty(ctx.route_reasons) ? "" : " ($(join(ctx.route_reasons, "; ")))") *
            (broker === nothing ? "" : ", code execution on"))
        res = run_review(cfg, ctx, ctx.model, schema, broker)
        ledger_entry!(st, res; kind=string(job.kind), key)
        update_usage!(st, res.limits) || (res.ok && log("warning: no rate-limit event in the run"))
        (why = stale_after_review(cfg, gh, reg, job; log)) === nothing || return drop_stale(key, why; log)
        reasons = copy(ctx.route_reasons)
        if res.ok && ctx.model == cfg["models"]["default"] && get(res.output, "escalate", false) === true
            gate = budget_gate(cfg, st)
            if gate.ok
                log("escalating $key to $(cfg["models"]["strong"]): $(get(res.output, "escalate_reason", ""))")
                res2 = run_review(cfg, ctx, cfg["models"]["strong"], schema, broker)
                ledger_entry!(st, res2; kind=string(job.kind), key)
                update_usage!(st, res2.limits)
                res2.ok && (why = stale_after_review(cfg, gh, reg, job; log)) !== nothing && return drop_stale(key, why; log)
                res2.ok && (res = res2; push!(reasons, "escalated by the default model"))
            else
                log("not escalating $key: $(gate.reason)")
            end
        end
        res.ok || (record_failure!(st, job, res.error; log); return nothing)
        name = pretty_model(res.model_id)
        mk = marker(; kind=job.kind == :pr ? "review" : "triage", sha=job.sha, by=reg === nothing ? "" : reg.self,
                    n=job.kind == :pr ? count(r -> !haskey(r, "skipped"), st.data["prs"][key]["reviews"]) + 1 : 1)
        runs = broker === nothing ? 0 : length(broker.calls)
        render(inline) = job.kind == :pr ? render_review(res.output, ctx; model_name=name, turns=res.turns, runs, marker=mk, inline) :
                                           render_triage(res.output, ctx; model_name=name, turns=res.turns, runs, marker=mk)
        inline = job.kind == :pr ? inline_findings(res.output, diff_lines(read(joinpath(workdir, "input", "pr.diff"), String))) : Any[]
        body = render(Any[])
        labels = job.kind == :issue ? valid_labels(res.output, ctx.labels_available) : String[]
        if leaks_secret(body, known_secrets(cfg, gh)) || leaks_secret(JSON.json(res.output), known_secrets(cfg, gh))
            log("ALERT $key: the output contains a credential-shaped string; nothing was posted. Log: $(res.log)")
            record_failure!(st, job, "output held a secret"; log)
            return nothing
        end
        entry = Dict{String,Any}("at" => isotime(), "sha" => job.sha, "model" => res.model_id, "model_name" => name,
                                 "cost_usd" => res.cost_usd, "turns" => res.turns, "route_reasons" => reasons,
                                 "runs" => runs, "output" => res.output,
                                 "shadow" => !cfg["mode"]["post"], "log" => res.log,
                                 "security_check" => check === nothing ? "not needed" : check.verdict)
        entry["url"] = with_retries(() -> publish!(cfg, gh, st, ctx, render, inline, labels, entry; log); log)
        entry["inline_comments"] = length(inline)
        delete!(entry, "output")
        job.kind == :pr ? push!(st.data["prs"][key]["reviews"], entry) : (st.data["issues"][key] = entry)
        record_action!(st; kind=string(job.kind), repo=job.repo, number=job.number, author=job.author,
                       outside=!is_member(job.association))
        log("done $key: $(entry["url"]) (\$$(round(res.cost_usd; digits=2)), $(res.turns) turns, $(entry["runs"]) runs)")
        return entry
    catch e
        if transient(e)
            # Given more tries, since it may pass; each retry after the agent ran costs a review.
            record_failure!(st, job, "for now: " * sprint(showerror, e); log, limit=TRANSIENT_FAILURE_LIMIT)
            rethrow_transient && rethrow()
        else
            record_failure!(st, job, sprint(showerror, e); log)
            log(sprint(Base.display_error, e, catch_backtrace()))
        end
        return nothing
    finally
        broker === nothing || close(broker)
        keep || rm_sandboxed(workdir)
        save!(st)
    end
end

function poll_once(cfg; log=logline)
    st = load_state(state_path(cfg))
    gh = GitHub(cfg)
    cfg = with_repos(cfg, resolve_repos(cfg, gh))
    reg = load_registry(cfg, gh; log)
    try
        process_commands!(cfg, gh, st, reg; log)
    catch e
        log("command scan failed: " * sprint(showerror, e))
    end
    jobs = select_jobs(cfg, gh, st; log, reg)
    save!(st)
    isempty(jobs) && return 0
    n = 0
    for job in jobs
        n >= cfg["mode"]["max_jobs_per_poll"] && break
        gate = budget_gate(cfg, st; refresh=() -> refresh_usage!(cfg, st))
        gate.ok || (log("paused: $(gate.reason); $(length(jobs) - n) waiting"); break)
        process_job!(cfg, gh, st, job; log, reg)
        n += 1
    end
    return n
end

refresh_active!(cfg; log=logline) =
    refresh_depot(with_repos(cfg, resolve_repos(cfg, GitHub(cfg); active_days=cfg["runner"]["depot_active_days"])); log)

"Which upkeep is due: `:images` every `rebuild_days`, `:refresh` daily at `refresh_hour`, else `:registry` hourly."
function upkeep_due(cfg, dir; t=time(), hour_now=hour(now()))
    r = cfg["runner"]
    age(name) = (f = joinpath(dir, name); isfile(f) ? (t - mtime(f)) / 3600 : Inf)
    due = Symbol[]
    r["rebuild_days"] > 0 && age("images-built") >= 24 * r["rebuild_days"] && push!(due, :images)
    a = age("depot-refreshed")
    # A new Julia invalidates the compiled caches, so new images mean a refresh too.
    (:images in due || a >= 48 || (a >= 12 && hour_now == r["refresh_hour"])) && push!(due, :refresh)
    :refresh in due || 60 * age("registry-updated") < r["registry_update_minutes"] || push!(due, :registry)
    return due
end

"Keep the sandboxes' packages and images fresh. Runs between polls, so no review is reading them meanwhile."
function upkeep!(cfg; log=logline)
    cfg["runner"]["mode"] == "podman" || return
    dir = state_dir(cfg)
    stamp(name) = touch(joinpath(dir, name))
    isfile(joinpath(dir, "images-built")) || stamp("images-built")   # built at setup
    due = upkeep_due(cfg, dir)
    if :images in due
        rebuild_images(cfg; log) || log("WARNING: rebuilding the images failed; next try in $(cfg["runner"]["rebuild_days"]) days")
        stamp("images-built")
    end
    if :refresh in due
        refresh_active!(cfg; log) || log("WARNING: the depot refresh failed")
        stamp("depot-refreshed"); stamp("registry-updated")
    elseif :registry in due
        update_registry(cfg; log) && stamp("registry-updated")
    end
end

function serve(cfg; log=logline)
    check_posting_identity(cfg, GitHub(cfg))
    cfg["mode"]["post"] && get(cfg["github"], "post_as", "app") == "user" && !uses_token_file(cfg) &&
        log("WARNING: posting with the gh CLI's token, which can push code; a fine-grained token in github.token_file is safer")
    if cfg["mode"]["post"] && uses_token_file(cfg)
        gh = GitHub(cfg)
        for owner in unique(first(split(fullrepo(cfg, r), '/')) for r in cfg["github"]["repos"] if r != "*")
            lowercase(owner) == lowercase(cfg["github"]["org"]) || haskey(gh.owner_tokens, lowercase(owner)) ||
                log("WARNING: no token for $owner in github.token_files: posting to its repos will fail")
        end
    end
    repos = cfg["github"]["repos"] == ["*"] ? "all non-archived $(cfg["github"]["org"]) repos" : join(cfg["github"]["repos"], ", ")
    log("ai-review started: $repos; posting $(cfg["mode"]["post"] ? "on, as the $(cfg["github"]["post_as"] == "app" ? "GitHub App" : "maintainer's account")" : "off (shadow)")")
    write(pid_path(cfg), string(getpid()))
    atexit(() -> rm(pid_path(cfg); force=true))
    while true
        try
            upkeep!(cfg; log)
        catch e
            log("upkeep failed: " * sprint(showerror, e))
        end
        try
            poll_once(cfg; log)
        catch e
            log("poll failed: " * sprint(showerror, e))
        end
        wait_for_requests(cfg, 60 * cfg["mode"]["poll_minutes"]; log)
    end
end

"Build a job for one PR or issue by reference, e.g. \"FluxML/Flux.jl#2902\" or its link."
function job_for(cfg, gh, ref)
    repo, n = split(parse_ref(ref), '#')
    n = parse(Int, n)
    it = ghget(gh, "/repos/$repo/issues/$n")
    if haskey(it, "pull_request")
        pr = ghget(gh, "/repos/$repo/pulls/$n")
        return Job(:pr, repo, n, pr["head"]["sha"], pr["user"]["login"], pr["author_association"], pr["title"],
                   labelnames(pr), pr)
    end
    return Job(:issue, repo, n, "", it["user"]["login"], it["author_association"], it["title"], labelnames(it), it)
end

"Review or triage one item now, in shadow mode, whatever the selection rules say."
function review_one(cfg, ref; log=logline, keep=false)
    cfg = merge_defaults(cfg, Dict{String,Any}("mode" => Dict{String,Any}("post" => false)))
    st = load_state(state_path(cfg))
    # The running service owns the state file: work on a copy, whose cost the ledger then misses.
    service_running(cfg) && (st = State(tempname(), st.data))
    gh = GitHub(cfg)
    job = job_for(cfg, gh, ref)
    key = "$(job.repo)#$(job.number)"
    job.kind == :pr && get!(st.data["prs"], key, Dict{String,Any}("seen" => Dict{String,Any}(), "reviews" => Any[], "baseline" => ""))
    return process_job!(cfg, gh, st, job; log, keep)
end

function status(cfg; probe=false)
    st = load_state(state_path(cfg))
    probe && refresh_usage!(cfg, st)
    u = st.data["usage"]
    s = bot_shares(cfg, st)
    println("usage (all of yours): ", isempty(u) ? "unknown" :
            "5-hour $(round(Int, 100u["five_hour"]))%, week $(round(Int, 100u["seven_day"]))% (read $(u["at"]))")
    println("bot share estimate: 5-hour $(round(100s.five_hour; digits=1))%, week $(round(100s.seven_day; digits=1))%, today $(round(100s.day; digits=1))%")
    println("bot cost: 5 h \$$(round(bot_cost(st, 5); digits=2)), 24 h \$$(round(bot_cost(st, 24); digits=2)), 7 d \$$(round(bot_cost(st, 168); digits=2))")
    println("utilization per dollar: 5-hour $(round(util_per_usd(cfg, st, :five_hour); sigdigits=3)), week $(round(util_per_usd(cfg, st, :seven_day); sigdigits=3))")
    gate = budget_gate(cfg, st)
    println("gate: ", gate.ok ? "open" : gate.reason)
end

function main(args=ARGS)
    path = get(ENV, "AI_REVIEW_CONFIG", expandpath("~/.config/ai-review/config.toml"))
    cmd = isempty(args) ? "help" : args[1]
    cmd == "help" && return println("""
        usage: ai-review COMMAND
          serve            poll forever (what the systemd service runs)
          poll             one polling round
          trigger REF...   ask the running service to review or triage these now, posting as usual
          review REF       review or triage one now, in shadow mode (add --keep to keep the work folder)
          status [--probe] usage and budget (--probe asks Claude for fresh numbers)
          setup            create the internal network and start the package proxy
          refresh          update the shared Julia depot (serve also does it daily)
          build            rebuild the container images on fresh base images (serve also does it weekly)
        REF is OWNER/REPO#N or the link of a PR or issue.
        config: \$AI_REVIEW_CONFIG or ~/.config/ai-review/config.toml""")
    cfg = load_config(path)
    cmd == "serve" && return serve(cfg)
    cmd == "poll" && return poll_once(cfg)
    cmd == "review" && return review_one(cfg, args[2]; keep="--keep" in args)
    if cmd == "trigger"
        length(args) >= 2 || error("usage: ai-review trigger REF...")
        refs = parse_ref.(args[2:end])
        foreach(r -> request!(cfg, r), refs)
        println("queued ", join(refs, ", "), ". ", service_running(cfg) ?
                "The service starts within $(REQUEST_TICK_SECONDS) s, or after the reviews it is running; follow it with `journalctl --user -u ai-review -f`." :
                "The service is not running: the requests wait until it starts.")
        return
    end
    cmd == "status" && return status(cfg; probe="--probe" in args)
    cmd == "setup" && return ensure_proxy(cfg)
    if cmd == "refresh"
        ok = refresh_active!(cfg)
        ok && foreach(n -> touch(joinpath(state_dir(cfg), n)), ("depot-refreshed", "registry-updated"))
        return ok
    end
    if cmd == "build"
        ok = rebuild_images(cfg; log=logline)
        ok && touch(joinpath(state_dir(cfg), "images-built"))
        return ok
    end
    error("unknown command $cmd")
end

end
