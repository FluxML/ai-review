# Every comment starts with a marker: `marker()` in coordination.jl adds what it covers.
const COMMENT_MARKER = "<!-- ai-review"
const MAX_COMMENT = 15000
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

"Make model-written prose safe to post: no mentions, no images, no HTML, no links off GitHub/Julia sites."
function sanitize(s)
    s = something(s, "")
    s = string(s)
    s = replace(s, "\r" => "")
    s = replace(s, r"<!--.*?-->"s => "")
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

banner(what) = "> 🤖 AI-generated $what, not checked by a human: possibly helpful, possibly wrong.\n"

footer(model_name) = "\n---\n<sub>Add the `no-ai` label to stop these comments here.</sub>\n\n🧔‍♂️🤖  Assisted by $model_name\n"

function capped(body)
    length(body) <= MAX_COMMENT && return body
    return first(body, MAX_COMMENT - 200) * "\n\n[… comment truncated …]\n"
end

const SEVERITY_ORDER = Dict("blocker" => 1, "major" => 2, "minor" => 3, "nit" => 4)

function render_review(out::AbstractDict, ctx; model_name, marker="<!-- ai-review -->")
    job = ctx.job
    io = IOBuffer()
    println(io, marker)
    println(io, banner("review"))
    risk = get(out, "risk", "unknown")
    println(io, "### AI review · risk: **$(sanitize(risk))** · commit `$(first(job.sha, 7))`\n")
    println(io, sanitize(get(out, "summary", "")), "\n")
    rr = get(out, "risk_reason", "")
    isempty(rr) || println(io, "<sub>Risk: ", sanitize(rr), "</sub>\n")
    findings = sort(collect(get(out, "findings", Any[])); by=f -> get(SEVERITY_ORDER, get(f, "severity", "nit"), 5))
    if !isempty(findings)
        println(io, "**Findings**\n")
        for (i, f) in enumerate(findings)
            loc = filelink(job.repo, job.sha, get(f, "file", nothing), get(f, "line", nothing))
            println(io, "$i. **[$(sanitize(get(f, "severity", "")))]** ", sanitize(get(f, "title", "")),
                    isempty(loc) ? "" : " — $loc")
            println(io, "   ", replace(sanitize(get(f, "explanation", "")), "\n" => "\n   "))
            sug = get(f, "suggestion", "")
            if !isempty(something(sug, ""))
                println(io, "   <details><summary>Suggestion</summary>\n\n   ",
                        replace(sanitize(sug), "\n" => "\n   "), "\n   </details>")
            end
        end
        println(io)
    end
    perf = get(out, "performance", nothing)
    if perf isa AbstractDict && get(perf, "assessment", "not_applicable") != "not_applicable"
        println(io, "**Performance:** ", replace(sanitize(perf["assessment"]), "_" => " "),
                isempty(get(perf, "details", "")) ? "" : " — " * sanitize(perf["details"]), "\n")
        script = get(perf, "benchmark_script", "")
        isempty(something(script, "")) || println(io, "<details><summary>Benchmark script</summary>\n\n",
                                                   fence(script), "\n</details>\n")
    end
    checks = get(out, "checks_run", Any[])
    isempty(checks) || println(io, "<sub>Checked: ", join(sanitize.(checks), "; "), "</sub>\n")
    print(io, footer(model_name))
    return capped(String(take!(io)))
end

function render_triage(out::AbstractDict, ctx; model_name, marker="<!-- ai-review -->")
    job = ctx.job
    io = IOBuffer()
    println(io, marker)
    println(io, banner("triage"))
    println(io, "### AI triage · $(sanitize(get(out, "kind", "issue")))\n")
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
    print(io, footer(model_name))
    return capped(String(take!(io)))
end

valid_labels(out, available; max=4) =
    first([l for l in unique(string.(get(out, "labels", Any[]))) if l in available], max)
