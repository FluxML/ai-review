function glob_regex(glob::AbstractString)
    out = IOBuffer()
    print(out, '^')
    i = firstindex(glob)
    while i <= lastindex(glob)
        if startswith(SubString(glob, i), "**/")
            print(out, "(?:.*/)?"); i += 3
        elseif startswith(SubString(glob, i), "**")
            print(out, ".*"); i += 2
        else
            c = glob[i]
            if c == '*'
                print(out, "[^/]*")
            elseif c == '?'
                print(out, "[^/]")
            elseif c in ".+()[]{}^\$|\\"
                print(out, '\\', c)
            else
                print(out, c)
            end
            i = nextind(glob, i)
        end
    end
    print(out, '$')
    return Regex(String(take!(out)))
end

globmatch(glob, path) = occursin(glob_regex(glob), path)

"""
    choose_model(cfg, job, paths, changed_lines) -> (model, reasons)

The strong model for large diffs, sensitive paths or labels; the default model otherwise.
"""
function choose_model(cfg, job::Job, paths, changed_lines::Integer)
    m = cfg["models"]
    job.kind == :issue && return m["default"], String[]
    reasons = String[]
    changed_lines > m["strong_diff_lines"] && push!(reasons, "$changed_lines changed lines")
    reponame = last(split(job.repo, '/'))
    globs = vcat(m["strong_globs"], get(m["repo_strong_globs"], reponame, String[]))
    hits = [p for p in paths if any(g -> globmatch(g, p), globs)]
    isempty(hits) || push!(reasons, "sensitive paths: " * join(first(hits, 3), ", "))
    labs = intersect(job.labels, m["strong_labels"])
    isempty(labs) || push!(reasons, "labels: " * join(labs, ", "))
    return isempty(reasons) ? (m["default"], reasons) : (m["strong"], reasons)
end
