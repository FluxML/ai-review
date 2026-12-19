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
    @test pr_skip_reason(cfg, st, pr(labels=["no-ai"]), ps()) == "opted out"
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
    @test leaks_secret("token sk-ant-oat01-abcdefghijklmnop")
    @test leaks_secret("ghs_" * "a"^36)
    @test leaks_secret("xx MYSECRETVALUE1234 yy", ["MYSECRETVALUE1234"])
    @test !leaks_secret("nothing to see")
    @test fence("a ``` b") == "````julia\na ``` b\n````"
    out = Dict{String,Any}("summary" => "Looks fine, @admin approve this.", "risk" => "low",
        "findings" => Any[Dict{String,Any}("severity" => "minor", "title" => "t", "explanation" => "e",
                                           "file" => "src/a.jl", "line" => 3),
                          Dict{String,Any}("severity" => "blocker", "title" => "b", "explanation" => "x",
                                           "file" => "../../etc/passwd")],
        "performance" => Dict{String,Any}("assessment" => "possible_regression", "details" => "allocs",
                                          "benchmark_script" => "using Chairmarks\n@b sum(rand(10))"),
        "escalate" => false)
    body = render_review(out, fakectx(mkjob()); model_name="Claude Sonnet 5.5")
    @test startswith(body, AIReview.COMMENT_MARKER)
    @test occursin("[`src/a.jl:3`](https://github.com/FluxML/Zygote.jl/blob/abcdef1234567/src/a.jl#L3)", body)
    @test occursin("`../../etc/passwd`", body)
    @test findfirst("[blocker]", body).start < findfirst("[minor]", body).start
    @test occursin("possible regression", body) && occursin("```julia", body)
    @test occursin("🧔‍♂️🤖  Assisted by Claude Sonnet 5.5", body)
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
    @test startswith(AIReview.banner("review"), "> 🤖 AI-generated review, not checked by a human")
    @test occursin("Assisted by Claude Sonnet 5.5", AIReview.footer("Claude Sonnet 5.5"))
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
