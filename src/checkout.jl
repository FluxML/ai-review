mirror_dir(cfg, repo) = joinpath(cache_dir(cfg), "mirrors", replace(repo, '/' => "__") * ".git")

function git(args::Cmd; dir=nothing)
    cmd = dir === nothing ? `git $args` : `git --git-dir=$dir $args`
    env = copy(ENV)
    env["GIT_TERMINAL_PROMPT"] = "0"
    env["GIT_CONFIG_NOSYSTEM"] = "1"
    return readchomp(setenv(cmd, env))
end

"""
Fetch `refspecs` into a bare mirror of `repo`. Attributes are overridden so that a PR
cannot hide files from `git archive` with `export-ignore`.
"""
function mirror_fetch!(cfg, repo, refspecs::Vector{String})
    dir = mirror_dir(cfg, repo)
    url = "https://github.com/$repo.git"
    if !isdir(dir)
        mkpath(dirname(dir))
        git(`clone --bare --quiet --no-tags $url $dir`)
    end
    mkpath(joinpath(dir, "info"))
    write(joinpath(dir, "info", "attributes"), "* -export-ignore -export-subst -filter -diff -merge\n")
    git(`fetch --quiet --no-tags --force $url $refspecs`; dir)
    return dir
end

"""
Extract commit `sha` of the mirror into `dest` without running any filter, hook or
submodule. Symlinks become small text files naming their target.
"""
function extract!(mirror, sha, dest)
    mkpath(dest)
    run(pipeline(`git --git-dir=$mirror archive --format=tar $sha`, `tar -x -C $dest -f -`))
    for (root, dirs, files) in walkdir(dest; follow_symlinks=false)
        for name in vcat(dirs, files)
            p = joinpath(root, name)
            if islink(p)
                target = readlink(p)
                rm(p)
                write(p, "symlink to: $target\n")
            end
        end
    end
    run(`chmod -R a+rX $dest`)
    return dest
end

const AGENT_CONFIG_NAMES = ("CLAUDE.md", "CLAUDE.local.md", ".claude", ".mcp.json")

"Rename files Claude Code might load as instructions, so PR content stays plain data."
function neutralize_agent_config!(dir)
    renamed = String[]
    for (root, dirs, files) in walkdir(dir; topdown=false)
        for name in vcat(files, dirs)
            name in AGENT_CONFIG_NAMES || continue
            p = joinpath(root, name)
            mv(p, p * ".pr-copy")
            push!(renamed, relpath(p, dir))
        end
    end
    return renamed
end

merge_base(mirror, a, b) = git(`merge-base $a $b`; dir=mirror)
git_log(mirror, ref; n=40) = git(`log --oneline --no-decorate -n $n $ref`; dir=mirror)
