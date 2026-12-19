# Several maintainers can run instances, each with its own subscription and account. They
# coordinate through GitHub alone: a registry file lists the instances; every comment carries
# a marker naming the instance, what it covers and how many reviews it has posted on the PR;
# and a deterministic order per thread staggers the instances, so the first one reviews and
# the others wait, taking over only when it is down or out of budget.

struct Instance
    login::String
    repos::Vector{String}   # empty: every repo
end

struct Registry
    self::String
    instances::Vector{Instance}
end

const MARKER_RE = r"<!-- ai-review(?: v\d+)?((?: [a-z]+=[^\s>]+)*) -->"

function marker(; kind, sha="", by="", n=1)
    attrs = ["kind=$kind"]
    isempty(sha) || push!(attrs, "sha=$sha")
    isempty(by) || push!(attrs, "by=$by")
    push!(attrs, "n=$n")
    return "<!-- ai-review v1 $(join(attrs, ' ')) -->"
end

"The marker's attributes, or `nothing` if the text has no marker."
function parse_marker(text)
    m = match(MARKER_RE, text)
    m === nothing && return nothing
    attrs = Dict{String,String}()
    for kv in split(m.captures[1])
        k, v = split(kv, '='; limit=2)
        attrs[k] = v
    end
    return attrs
end

function load_registry(cfg, gh; log=logline)
    self = whoami(gh)
    c = cfg["coordination"]
    text = isempty(c["registry_repo"]) ? nothing : try
        get_file(gh, c["registry_repo"], c["registry_path"])
    catch e
        log("could not read the instance registry: " * sprint(showerror, e)); nothing
    end
    instances = Instance[]
    if text !== nothing
        for d in get(TOML.parse(text), "instance", Any[])
            push!(instances, Instance(d["login"], get(d, "repos", String[])))
        end
    end
    isempty(instances) || any(i -> i.login == self, instances) ||
        log("WARNING: $self is not in $(c["registry_repo"])/$(c["registry_path"]): other instances ignore its comments")
    return Registry(self, instances)
end

trusted(reg::Registry) = push!(Set(i.login for i in reg.instances), reg.self)

covers(i::Instance, repo) = isempty(i.repos) || basename(repo) in i.repos || repo in i.repos

"This instance's place among those covering the thread, by rendezvous hashing: 0 goes first."
function instance_rank(reg::Registry, repo, number)
    key = "$repo#$number"
    logins = [i.login for i in reg.instances if covers(i, repo)]
    reg.self in logins || return length(logins)
    sort!(logins; by=l -> bytes2hex(sha256("$l|$key")), rev=true)
    return findfirst(==(reg.self), logins) - 1
end

delay_minutes(cfg, reg::Registry, repo, number) = instance_rank(reg, repo, number) * cfg["coordination"]["delay_minutes"]

"Markers in a thread's comments, from trusted accounts only: anyone else could post one to block a review."
function thread_marks(gh, reg::Registry, repo, number)
    ok = trusted(reg)
    marks = NamedTuple{(:login, :attrs, :at),Tuple{String,Dict{String,String},String}}[]
    for c in ghpaged(gh, "/repos/$repo/issues/$number/comments"; query=Dict("per_page" => "100"))
        login = c["user"]["login"]
        login in ok || continue
        attrs = parse_marker(something(get(c, "body", nothing), ""))
        attrs === nothing || push!(marks, (; login, attrs, at=c["updated_at"]))
    end
    return marks
end

"Why another instance's work makes this PR review unnecessary now, or `nothing`."
function others_pr_reason(cfg, gh, reg::Registry, ps, repo, pr)
    sha = pr["head"]["sha"]
    others = filter(m -> m.login != reg.self && get(m.attrs, "kind", "review") == "review",
                    thread_marks(gh, reg, repo, pr["number"]))
    isempty(others) && return nothing
    for m in others
        get(m.attrs, "sha", "") == sha && return "reviewed by $(m.login)"
    end
    sel = cfg["selection"]
    per_login = Dict{String,Int}()
    for m in others
        per_login[m.login] = max(get(per_login, m.login, 0), something(tryparse(Int, get(m.attrs, "n", "1")), 1))
    end
    own = filter(r -> !haskey(r, "skipped"), ps["reviews"])
    total = length(own) + sum(values(per_login))
    total >= sel["max_reviews_per_pr"] && return "review cap reached across instances"
    latest = maximum(parsetime(m.at) for m in others)
    isempty(own) || (latest = max(latest, parsetime(own[end]["at"])))
    hours_since(isotime(latest)) < review_interval(sel, total) && return "reviewed recently by another instance"
    return nothing
end

"Why an issue needs no triage from this instance, or `nothing`."
function others_issue_reason(gh, reg::Registry, repo, number)
    for m in thread_marks(gh, reg, repo, number)
        m.login != reg.self && get(m.attrs, "kind", "") == "triage" && return "triaged by $(m.login)"
    end
    return nothing
end

"Why a finished or starting job is no longer worth posting, or `nothing`."
function stale_reason(cfg, gh, reg, job)
    head_moved(gh, job) && return "new commits arrived meanwhile; the latest state is reviewed after the quiet period"
    reg === nothing && return nothing
    if job.kind == :pr
        for m in thread_marks(gh, reg, job.repo, job.number)
            m.login != reg.self && get(m.attrs, "sha", "") == job.sha && return "reviewed by $(m.login) meanwhile"
        end
        return nothing
    end
    r = others_issue_reason(gh, reg, job.repo, job.number)
    return r === nothing ? nothing : r * " meanwhile"
end
