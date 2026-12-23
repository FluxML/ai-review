# Every comment starts with a marker: `marker()` in coordination.jl adds what it covers.
const COMMENT_MARKER = "<!-- ai-review"
const MAX_COMMENT = 60000
const ALLOWED_HOSTS = r"^(?:[a-z0-9-]+\.)*(?:github\.com|githubusercontent\.com|julialang\.org|fluxml\.ai|juliahub\.com)$"i

const SECRET_PATTERNS = [
    r"sk-ant-[A-Za-z0-9_\-]{8,}",
    r"\bgh[pousr]_[A-Za-z0-9]{20,}",
    r"github_pat_[A-Za-z0-9_]{20,}",
    r"-----BEGIN [A-Z ]*PRIVATE KEY-----",
    r"\bAKIA[0-9A-Z]{16}\b",
]

"True if `text` contains a credential-shaped string or one of `secrets`."
function leaks_secret(text::AbstractString, secrets=String[])
    any(p -> occursin(p, text), SECRET_PATTERNS) && return true
    return any(s -> length(s) >= 12 && occursin(s, text), secrets)
end

host_of(url) = (m = match(r"^[a-z][a-z0-9+.-]*://([^/:?#\s]+)"i, url); m === nothing ? "" : lowercase(m.captures[1]))
allowed_url(url) = occursin(ALLOWED_HOSTS, host_of(url))

# Fenced blocks at the start of a line, and code spans not opened by an escaped backtick.
# GitHub renders neither HTML, links nor mentions inside them, so they are left as written:
# escaping `<` there would show `&lt;` in the code.
const CODE_SEGMENT = r"(?:^|(?<=\n))[ ]{0,3}(`{3,})[^\n]*\n.*?\n[ \t]*\1|(?<![\\`])``(?:[^`\n]|`(?!`))+``(?!`)|(?<![\\`])`[^`\n]+`(?!`)"s

"Make model-written text safe to post: no mentions, no images, no HTML, no links off GitHub/Julia sites."
function sanitize(s)
    s = replace(string(something(s, "")), "\r" => "")
    s = replace(s, r"<!--.*?-->"s => "")
    io = IOBuffer()
    i = 1
    for m in eachmatch(CODE_SEGMENT, s)
        print(io, sanitize_prose(s[i:prevind(s, m.offset)]), m.match)
        i = m.offset + ncodeunits(m.match)
    end
    print(io, sanitize_prose(s[i:end]))
    return String(take!(io))
end

function sanitize_prose(s)
    s = replace(s, "<" => "&lt;")
    s = replace(s, r"!\[([^\]]*)\]\(([^)]*)\)" => s"[image: \1]")
    s = replace(s, r"\[([^\]]*)\]\(([^)\s]*)[^)]*\)" => m -> begin
        mm = match(r"\[([^\]]*)\]\(([^)\s]*)", m)
        allowed_url(mm.captures[2]) ? m : "$(mm.captures[1]) (`$(mm.captures[2])`)"
    end)
    s = replace(s, r"(?<![(`<\w])(https?://[^\s)`>\]]+)" => m -> allowed_url(m) ? m : "`$m`")
    s = replace(s, r"(?<![\w`/@.])@(?=[A-Za-z0-9])" => "@\u200b")
    return s
end

"A fenced code block that the code itself cannot close."
function fence(code, lang="julia")
    code = string(something(code, ""))
    n = maximum((length(m.match) for m in eachmatch(r"`+", code)); init=2) + 1
    f = "`"^max(n, 3)
    return "$f$lang\n$(rstrip(code))\n$f"
end

function filelink(repo, sha, file, line)
    file = string(something(file, ""))
    isempty(file) && return ""
    (occursin("..", file) || !occursin(r"^[\w./+\-@ ]+$", file)) && return "`$(sanitize(file))`"
    url = "https://github.com/$repo/blob/$sha/$(replace(file, " " => "%20"))"
    line isa Integer && line > 0 && return "[`$file:$line`]($url#L$line)"
    return "[`$file`]($url)"
end

banner(what) = "> 🤖 AI-generated $what, possibly helpful, not necessarily checked by a human.\n"

plural(n, what) = n == 0 ? "no $(what)s" : n == 1 ? "1 $what" : "$n $(what)s"

"Which model wrote it and how much it did, e.g. \"Claude Opus 5.5, 9 turns, 3 code runs\"."
function run_line(model_name, turns=nothing, runs=nothing)
    parts = [string(model_name)]
    turns isa Integer && push!(parts, plural(turns, "turn"))
    runs isa Integer && push!(parts, plural(runs, "code run"))
    return join(parts, ", ")
end

function capped(body)
    length(body) <= MAX_COMMENT && return body
    return first(body, MAX_COMMENT - 200) * "\n\n[… comment truncated …]\n"
end

const SEVERITY_ORDER = Dict("blocker" => 1, "major" => 2, "minor" => 3, "nit" => 4)
const INLINE_SEVERITIES = ("blocker", "major")

"The lines of the PR head that each file's diff shows (added or context): only these can carry a comment."
function diff_lines(diff)
    lines = Dict{String,Set{Int}}()
    file, n, prev = nothing, 0, ""
    for l in eachsplit(diff, '\n')
        if startswith(l, "+++ ") && startswith(prev, "--- ")
            p = chopprefix(l, "+++ ")
            file = p == "/dev/null" ? nothing : String(chopprefix(p, "b/"))
            file === nothing || get!(lines, file, Set{Int}())
        elseif startswith(l, "@@")
            m = match(r"\+(\d+)", l)
            n = m === nothing ? 0 : parse(Int, m.captures[1])
        elseif file !== nothing && (startswith(l, '+') || startswith(l, ' '))
            push!(lines[file], n)
            n += 1
        end
        prev = l
    end
    return lines
end

repo_path(file) = replace(string(file), r"^(/work/repo/|\./)+" => "")

"Blocker and major findings on a line the diff shows, to post as comments on that line."
function inline_findings(out::AbstractDict, lines)
    found = Any[]
    for f in get(out, "findings", Any[])
        get(f, "severity", "") in INLINE_SEVERITIES || continue
        file, line = get(f, "file", nothing), get(f, "line", nothing)
        (file isa AbstractString && line isa Integer) || continue
        repo_path(file) in keys(lines) && line in lines[repo_path(file)] || continue
        f["file"] = repo_path(file)
        push!(found, f)
    end
    return found
end

"Identifies an inline finding across re-reviews, so the same comment isn't posted twice."
inline_key(f) = first(bytes2hex(sha256(string(f["file"], "\n", strip(string(get(f, "title", "")))))), 12)
const INLINE_MARKER = r"<!-- ai-review inline key=([0-9a-f]+) -->"

const SEVERITY_LABELS = Dict("blocker" => "🔴 Blocker", "major" => "🟠 Major", "minor" => "🟡 Minor", "nit" => "⚪ Nit")
const MAX_OPEN_FIX = 500

severity_label(f) = get(SEVERITY_LABELS, get(f, "severity", ""), "⚪ Note")
one_line(s) = strip(replace(sanitize(s), r"\s+" => " "))
bold_line(s) = replace(one_line(s), "**" => "")
field(d, key) = strip(sanitize(get(d, key, "")))
items(d, key) = filter!(!isempty, [one_line(x) for x in something(get(d, key, nothing), Any[])])

"A finding's suggestion: in the open when short, collapsed when long."
function render_fix(f)
    fix = field(f, "suggestion")
    isempty(fix) && return ""
    length(fix) > MAX_OPEN_FIX && return "\n<details><summary>Suggested fix</summary>\n\n$fix\n\n</details>\n"
    return "\n**Fix:**$(startswith(fix, "```") ? "\n\n" : " ")$fix\n"
end

function render_inline(f)
    io = IOBuffer()
    println(io, "<!-- ai-review inline key=$(inline_key(f)) -->")
    println(io, "🤖 **$(severity_label(f)): ", bold_line(get(f, "title", "")), "**\n")
    println(io, field(f, "explanation"))
    print(io, render_fix(f))
    return capped(String(take!(io)))
end

inline_review_body(model_name) =
    "<!-- ai-review inline-review -->\n" * banner("comments on specific lines") *
    "\nBy $model_name. The summary is in the AI review comment of this pull request.\n"

"What the shadow file shows of the comments that would go on specific lines."
function shadow_inline(inline)
    isempty(inline) && return ""
    io = IOBuffer()
    println(io, "\n---\n\n**On specific lines** (posted as one review):\n")
    for f in inline
        println(io, "`$(f["file"]):$(f["line"])`\n\n", render_inline(f))
    end
    return String(take!(io))
end

"The findings by severity, e.g. \"1 major, 2 minor findings\"."
function count_findings(findings)
    isempty(findings) && return "no findings"
    counts = [(sev, count(f -> get(f, "severity", "nit") == sev, findings)) for sev in ("blocker", "major", "minor", "nit")]
    filter!(c -> c[2] > 0, counts)
    isempty(counts) && return plural(length(findings), "finding")
    text = join((sev == "nit" ? plural(n, sev) : "$n $sev" for (sev, n) in counts), ", ")
    sev, n = last(counts)
    return sev == "nit" ? text : text * (n == 1 ? " finding" : " findings")
end

bullets(io, xs) = (foreach(x -> println(io, "- ", x), xs); println(io))

const PERFORMANCE_LABELS = Dict("no_concern" => "no concern", "measured_no_change" => "no measurable change",
    "possible_regression" => "possible regression", "measured_regression" => "regression", "measured_improvement" => "improvement")

"The performance result: the label and conclusion, then any list of comparisons; empty when performance cannot change."
function render_performance(out)
    perf = get(out, "performance", nothing)
    label = perf isa AbstractDict ? get(PERFORMANCE_LABELS, get(perf, "assessment", ""), "") : ""
    isempty(label) && return ""
    details = field(perf, "details")
    sep = isempty(details) ? "" : occursin(r"^[-*] ", details) ? "\n\n" : " "
    return "**Performance:** $label.$sep$details\n"
end

"What supports the review, collapsed: checks, what stayed unverified, the risk's reason, the benchmark."
function render_evidence(out)
    io = IOBuffer()
    checks, limits = items(out, "checks_run"), items(out, "limitations")
    isempty(checks) || (println(io, "**Checked**\n"); bullets(io, checks))
    isempty(limits) || (println(io, "**Not verified**\n"); bullets(io, limits))
    reason = field(out, "risk_reason")
    isempty(reason) || println(io, "**Risk:** ", reason, "\n")
    perf = get(out, "performance", nothing)
    script = perf isa AbstractDict ? something(get(perf, "benchmark_script", ""), "") : ""
    isempty(script) || println(io, "**Benchmark**\n\n", fence(script), "\n")
    body = String(take!(io))
    return isempty(body) ? "" : "<details><summary>Checks and limitations</summary>\n\n$body</details>\n"
end

function render_review(out::AbstractDict, ctx; model_name, turns=nothing, runs=nothing, marker="<!-- ai-review -->", inline=Any[])
    job = ctx.job
    io = IOBuffer()
    println(io, marker)
    findings = sort(collect(get(out, "findings", Any[])); by=f -> get(SEVERITY_ORDER, get(f, "severity", "nit"), 5))
    println(io, "### 🤖 AI review: ", count_findings(findings), ", ", sanitize(get(out, "risk", "unknown")), " risk\n")
    verdict = bold_line(get(out, "verdict", ""))
    isempty(verdict) || println(io, "**", verdict, "**\n")

    context, approach, changes = field(out, "context"), field(out, "approach"), items(out, "changes")
    if isempty(changes)   # a small PR: one paragraph, no headings
        intro = join(filter(!isempty, [context, approach]), " ")
        isempty(intro) || println(io, intro, "\n")
    else
        isempty(context) || println(io, "#### Context\n\n", context, "\n")
        println(io, "#### What the PR does\n")
        isempty(approach) || println(io, approach, "\n")
        bullets(io, changes)
    end

    assessment, before = field(out, "assessment"), items(out, "before_merge")
    isempty(assessment) || println(io, "#### Assessment\n\n", assessment, "\n")
    performance = render_performance(out)
    isempty(performance) || println(io, performance)
    if length(before) == 1
        println(io, "**Before merging:** ", only(before), "\n")
    elseif !isempty(before)
        println(io, "**Before merging:**\n")
        bullets(io, before)
    end

    isempty(findings) || println(io, "#### Findings\n")
    for (i, f) in enumerate(findings)
        println(io, "**$i. $(severity_label(f)): ", bold_line(get(f, "title", "")), "**\n")
        loc = filelink(job.repo, job.sha, get(f, "file", nothing), get(f, "line", nothing))
        posted = any(x -> x === f, inline)
        isempty(loc) || println(io, loc, posted ? " (see the comment on that line)" : "", "\n")
        posted && continue
        println(io, field(f, "explanation"))
        println(io, render_fix(f))
    end

    footer = "<sub>$(run_line(model_name, turns, runs)), commit `$(first(job.sha, 7))`. AI-generated, not necessarily checked by a human.</sub>\n"
    evidence = render_evidence(out)
    isempty(evidence) || println(io, evidence)
    return capped(String(take!(io)) * footer)
end

function render_triage(out::AbstractDict, ctx; model_name, turns=nothing, runs=nothing, marker="<!-- ai-review -->")
    job = ctx.job
    io = IOBuffer()
    println(io, marker)
    println(io, banner("triage"))
    println(io, "### AI triage · $(sanitize(get(out, "kind", "issue")))")
    println(io, "<sub>", run_line(model_name, turns, runs), "</sub>\n")
    println(io, sanitize(get(out, "summary", "")), "\n")
    dups = get(out, "duplicates", Any[])
    if !isempty(dups)
        println(io, "**Possibly related:** ", join(("#$(Int(d["number"])) ($(sanitize(get(d, "reason", ""))))"
                                                    for d in dups if get(d, "number", nothing) isa Integer), "; "), "\n")
    end
    fixed = get(out, "already_fixed", nothing)
    if fixed isa AbstractDict && get(fixed, "status", "unknown") == "yes"
        println(io, "**Possibly already fixed on `$(ctx.base_ref)`:** ", sanitize(get(fixed, "details", "")), "\n")
    end
    rep = get(out, "reproduction", nothing)
    if rep isa AbstractDict && get(rep, "status", "not_attempted") in ("reproduced", "not_reproduced")
        println(io, "**Reproduction:** ", replace(rep["status"], "_" => " "), " — ", sanitize(get(rep, "details", "")), "\n")
        script = get(rep, "script", "")
        isempty(something(script, "")) || println(io, "<details><summary>Script</summary>\n\n", fence(script), "\n</details>\n")
    end
    locs = get(out, "likely_location", Any[])
    if !isempty(locs)
        println(io, "**Where to look:**\n")
        for l in locs
            println(io, "- ", filelink(job.repo, ctx.base_ref, get(l, "file", nothing), get(l, "line", nothing)),
                    " — ", sanitize(get(l, "why", "")))
        end
        println(io)
    end
    fix = get(out, "suggested_fix", "")
    isempty(something(fix, "")) || println(io, "**Possible fix:** ", sanitize(fix), "\n")
    missing_info = get(out, "missing_information", Any[])
    if !isempty(missing_info)
        println(io, "**It would help to know:**\n")
        foreach(m -> println(io, "- ", sanitize(m)), missing_info)
        println(io)
    end
    return capped(rstrip(String(take!(io))) * "\n")
end

valid_labels(out, available; max=4) =
    first([l for l in unique(string.(get(out, "labels", Any[]))) if l in available], max)
