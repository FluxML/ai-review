struct Job
    kind::Symbol
    repo::String
    number::Int
    sha::String
    author::String
    association::String
    title::String
    labels::Vector{String}
    item::Dict{String,Any}
end

is_member(assoc) = assoc in ("OWNER", "MEMBER", "COLLABORATOR")
is_bot(user) = get(user, "type", "") == "Bot" || endswith(get(user, "login", ""), "[bot]")
labelnames(item) = String[l["name"] for l in get(item, "labels", Any[])]
minutes_since(s) = 60 * hours_since(s)

const ISSUE_LOOKBACK_DAYS = 7

"Hours to wait after the n-th review of a PR: doubling from the minimum, up to the maximum."
review_interval(sel, n) = min(sel["min_hours_between_reviews"] * 2.0^(n - 1), sel["max_hours_between_reviews"])

function pr_skip_reason(cfg, st::State, pr, ps; delay=0)
    sel = cfg["selection"]
    sha = pr["head"]["sha"]
    pr["draft"] && return "draft"
    (is_bot(pr["user"]) || pr["user"]["login"] in sel["skip_authors"]) && return "bot author"
    sel["optout_label"] in labelnames(pr) && return "opted out"
    sha == ps["baseline"] && return "existed before the bot started"
    any(r -> r["sha"] == sha, ps["reviews"]) && return "already reviewed"
    waited = minutes_since(ps["seen"][sha])
    waited < sel["quiet_minutes"] && return "quiet period"
    waited < sel["quiet_minutes"] + delay && return "another instance goes first"
    reviews = filter(r -> !haskey(r, "skipped"), ps["reviews"])
    length(reviews) >= sel["max_reviews_per_pr"] && return "review cap reached"
    if !isempty(reviews) && hours_since(reviews[end]["at"]) < review_interval(sel, length(reviews))
        return "reviewed recently"
    end
    if !is_member(pr["author_association"]) &&
       actions_by_author_24h(st, pr["user"]["login"]) >= sel["outside_daily_cap"]
        return "daily cap for outside author"
    end
    return nothing
end

function issue_skip_reason(cfg, st::State, issue; delay=0)
    sel = cfg["selection"]
    haskey(issue, "pull_request") && return "pull request"
    is_bot(issue["user"]) && return "bot author"
    sel["optout_label"] in labelnames(issue) && return "opted out"
    haskey(st.data["issues"], issue_key(issue)) && return "already triaged"
    waited = minutes_since(issue["created_at"])
    waited < sel["quiet_minutes"] && return "quiet period"
    waited < sel["quiet_minutes"] + delay && return "another instance goes first"
    if !is_member(issue["author_association"]) &&
       actions_by_author_24h(st, issue["user"]["login"]) >= sel["outside_daily_cap"]
        return "daily cap for outside author"
    end
    return nothing
end

issue_key(issue) = "$(replace(issue["repository_url"], r"^.*/repos/" => ""))#$(issue["number"])"

function select_jobs(cfg, gh, st::State; log=println, reg=nothing)
    jobs = Job[]
    sel = cfg["selection"]
    for repo in cfg["github"]["repos"]
        full = fullrepo(cfg, repo)
        rs = get!(st.data["repos"], full, Dict{String,Any}())
        first_time = !haskey(rs, "initialized")
        if sel["review_prs"]
            prs = ghpaged(gh, "/repos/$full/pulls"; query=Dict("state" => "open", "per_page" => "100"))
            open_keys = Set{String}()
            for pr in prs
                key = "$full#$(pr["number"])"
                push!(open_keys, key)
                sha = pr["head"]["sha"]
                ps = get!(st.data["prs"], key,
                          Dict{String,Any}("seen" => Dict{String,Any}(), "reviews" => Any[], "baseline" => ""))
                haskey(ps["seen"], sha) || (ps["seen"][sha] = isotime())
                first_time && (ps["baseline"] = sha; continue)
                delay = reg === nothing ? 0 : delay_minutes(cfg, reg, full, pr["number"])
                reason = pr_skip_reason(cfg, st, pr, ps; delay)
                if reason === nothing && reg !== nothing
                    reason = others_pr_reason(cfg, gh, reg, ps, full, pr)
                    reason !== nothing && startswith(reason, "reviewed by") &&
                        push!(ps["reviews"], Dict{String,Any}("sha" => sha, "at" => isotime(), "skipped" => reason))
                end
                if reason === nothing
                    push!(jobs, Job(:pr, full, pr["number"], sha, pr["user"]["login"], pr["author_association"],
                                    pr["title"], labelnames(pr), pr))
                elseif !(reason in ("already reviewed", "existed before the bot started", "draft", "bot author"))
                    log("skip $key: $reason")
                end
            end
            first_time || filter!(kv -> !startswith(kv.first, "$full#") || kv.first in open_keys, st.data["prs"])
        end
        if sel["triage_issues"]
            first_time && (rs["issues_since"] = isotime())
            since = max(parsetime(get(rs, "issues_since", isotime())), now(UTC) - Day(ISSUE_LOOKBACK_DAYS))
            issues = ghpaged(gh, "/repos/$full/issues";
                             query=Dict("state" => "open", "sort" => "created", "direction" => "desc", "per_page" => "50"),
                             max_pages=4, stop=it -> parsetime(it["created_at"]) < since)
            for issue in issues
                delay = reg === nothing ? 0 : delay_minutes(cfg, reg, full, issue["number"])
                reason = issue_skip_reason(cfg, st, issue; delay)
                if reason === nothing && reg !== nothing
                    reason = others_issue_reason(gh, reg, full, issue["number"])
                    reason === nothing ||
                        (st.data["issues"][issue_key(issue)] = Dict{String,Any}("at" => isotime(), "skipped" => reason))
                end
                if reason === nothing
                    push!(jobs, Job(:issue, full, issue["number"], "", issue["user"]["login"],
                                    issue["author_association"], issue["title"], labelnames(issue), issue))
                elseif !(reason in ("pull request", "already triaged", "bot author"))
                    log("skip $(issue_key(issue)): $reason")
                end
            end
        end
        first_time && (rs["initialized"] = isotime(); log("initialized $full: existing PRs and issues are left alone"))
    end
    return jobs
end
