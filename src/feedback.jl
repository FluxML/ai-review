# Commands in comments by the instance's owner. The feedback command opens an issue in the
# ai-review repo, quoting the AI comment it is about; the review command queues a review or
# triage of the thread (requests.jl). Only the owner's comments count: the bot posts under
# their account, so anyone else could otherwise act in their name. The bot's own comments
# start with the marker, so they never match.

"The text after `cmd` at the start of `body`, or `nothing` if the comment is not that command."
function command_text(cmd, body)
    s = lstrip(body)
    startswith(s, cmd) || return nothing
    rest = s[ncodeunits(cmd)+1:end]
    isempty(rest) || isspace(first(rest)) || return nothing
    return String(strip(rest))
end

feedback_text(cfg, body) = command_text(cfg["feedback"]["command"], body)

"Accounts whose commands count: the token's owner, or `feedback.from` (needed when posting as the App)."
command_authors(cfg, reg) = isempty(cfg["feedback"]["from"]) ? [reg.self] : cfg["feedback"]["from"]

"The last AI comment in the thread posted before `before`, from a trusted instance."
function latest_ai_comment(gh, reg, repo, number, before)
    ok = trusted(reg)
    found = nothing
    for c in ghpaged(gh, "/repos/$repo/issues/$number/comments"; query=Dict("per_page" => "100"))
        c["user"]["login"] in ok || continue
        parsetime(c["created_at"]) <= parsetime(before) || continue
        parse_marker(something(get(c, "body", nothing), "")) === nothing || (found = c)
    end
    return found
end

"What this instance recorded about its last run on the thread: model, turns, runs, routing."
function run_summary(st, key)
    entry = if haskey(st.data["prs"], key)
        rs = filter(r -> !haskey(r, "skipped") && haskey(r, "model_name"), st.data["prs"][key]["reviews"])
        isempty(rs) ? nothing : rs[end]
    else
        get(st.data["issues"], key, nothing)
    end
    (entry === nothing || !haskey(entry, "model_name")) && return ""
    s = run_line(entry["model_name"], entry["turns"], get(entry, "runs", 0))
    reasons = get(entry, "route_reasons", Any[])
    isempty(reasons) || (s *= "; strong model because: " * join(reasons, "; "))
    return s
end

const LABELS_SEEN = Set{String}()

function ensure_label!(gh, repo, name)
    "$repo/$name" in LABELS_SEEN && return
    r = ghrequest(gh, "GET", "/repos/$repo/labels/$(HTTP.escapeuri(name))"; allow=(404,))
    r.status == 404 && ghpost(gh, "/repos/$repo/labels",
                              Dict("name" => name, "color" => "d93f0b", "description" => "Feedback on an AI review or triage"))
    push!(LABELS_SEEN, "$repo/$name")
end

function open_feedback_issue!(cfg, gh, st, reg, repo, c, text)
    f = cfg["feedback"]
    number = parse(Int, split(c["issue_url"], '/')[end])
    key = "$repo#$number"
    thread = replace(c["html_url"], r"#.*$" => "")
    ai = latest_ai_comment(gh, reg, repo, number, c["created_at"])
    io = IOBuffer()
    println(io, isempty(text) ? "_No details given._" : text, "\n")
    println(io, "---\n\nFeedback by $(c["user"]["login"]) on $thread ([their comment]($(c["html_url"]))).\n")
    if ai === nothing
        println(io, "No AI comment found in the thread before the feedback.")
    else
        attrs = parse_marker(ai["body"])
        what = get(attrs, "kind", "review") * (haskey(attrs, "sha") ? " of `$(first(attrs["sha"], 7))`" : "")
        by = get(attrs, "by", ai["user"]["login"])
        summary = run_summary(st, key)
        println(io, "AI $what by the instance of $by", isempty(summary) ? "" : " ($summary)", ":\n")
        quoted = replace(ai["body"], r"^<!-- ai-review[^\n]*-->\n?" => "")
        println(io, "<details><summary>The AI comment, as it was</summary>\n\n", quoted, "\n</details>")
    end
    firstline = first(split(text, '\n'))
    title = "Feedback on $key" * (isempty(firstline) ? "" : ": " * clip(firstline, 70))
    ensure_label!(gh, f["repo"], f["label"])
    issue = ghpost(gh, "/repos/$(f["repo"])/issues",
                   Dict("title" => title, "body" => String(take!(io)), "labels" => [f["label"]]))
    return issue["html_url"]
end

"Act on new commands from the owner: feedback becomes an issue, the review command a request. Returns how many."
function process_commands!(cfg, gh, st, reg; log=logline)
    f = cfg["feedback"]
    done = get!(st.data, "feedback", Dict{String,Any}())
    requested = get!(st.data, "requests", Dict{String,Any}())
    authors = command_authors(cfg, reg)
    acted = 0
    for repo in cfg["github"]["repos"]
        full = fullrepo(cfg, repo)
        rs = get!(st.data["repos"], full, Dict{String,Any}())
        haskey(rs, "feedback_since") || (rs["feedback_since"] = isotime(); continue)
        since = isotime(parsetime(rs["feedback_since"]) - Minute(2))   # `since` may be exclusive; ids dedupe
        comments = ghpaged(gh, "/repos/$full/issues/comments";
                           query=Dict("since" => since, "sort" => "updated", "direction" => "asc", "per_page" => "100"))
        for c in comments
            rs["feedback_since"] = isotime(max(parsetime(rs["feedback_since"]), parsetime(c["updated_at"])))
            c["user"]["login"] in authors || continue
            id = string(c["id"])
            (haskey(done, id) || haskey(requested, id)) && continue
            body = something(get(c, "body", nothing), "")
            if command_text(REVIEW_COMMAND, body) !== nothing
                ref = "$full#$(split(c["issue_url"], '/')[end])"
                request!(cfg, ref; by=c["user"]["login"], comment=Dict("repo" => full, "id" => c["id"]))
                requested[id] = Dict{String,Any}("ref" => ref, "at" => isotime())
                react!(gh, Dict("repo" => full, "id" => c["id"]), "eyes"; log)
                log("review requested on $(c["html_url"])")
                acted += 1
                continue
            end
            text = feedback_text(cfg, body)
            (text === nothing || isempty(f["repo"])) && continue
            url = open_feedback_issue!(cfg, gh, st, reg, full, c, text)
            done[id] = Dict{String,Any}("issue" => url, "at" => isotime())
            try
                ghpost(gh, "/repos/$full/issues/comments/$id/reactions", Dict("content" => "rocket"))
            catch e
                log("could not react to the feedback comment: " * sprint(showerror, e))
            end
            log("feedback on $(c["html_url"]) → $url")
            acted += 1
        end
    end
    return acted
end
