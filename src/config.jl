const DEFAULTS = Dict{String,Any}(
    "github" => Dict{String,Any}(
        "org" => "FluxML",
        "repos" => ["*"],
        "exclude_repos" => ["ai-review"],
        "app_id" => 0,
        "installation_id" => 0,
        "private_key" => "~/.config/ai-review/app.pem",
        "post_as" => "user",
        "token_file" => "~/.config/ai-review/github-token",
        "token_files" => Dict{String,Any}(),
    ),
    "mode" => Dict{String,Any}(
        "post" => false,
        "state_dir" => "~/.local/state/ai-review",
        "cache_dir" => "~/.cache/ai-review",
        "shadow_repo" => "",
        "poll_minutes" => 10,
        "max_jobs_per_poll" => 3,
    ),
    "coordination" => Dict{String,Any}(
        "registry_repo" => "FluxML/ai-review",
        "registry_path" => "instances.toml",
        "delay_minutes" => 20,
    ),
    "feedback" => Dict{String,Any}(
        "repo" => "FluxML/ai-review",
        "command" => "/ai-review feedback",
        "label" => "review-feedback",
        "from" => String[],
    ),
    "selection" => Dict{String,Any}(
        "quiet_minutes" => 30,
        "max_reviews_per_pr" => 10,
        "min_hours_between_reviews" => 1.0,
        "max_hours_between_reviews" => 24.0,
        "skip_authors" => ["dependabot[bot]", "github-actions[bot]", "JuliaTagBot"],
        "optout_label" => "",   # off for now, see FluxML/ai-review#12
        "run_label" => "",
        "outside_daily_cap" => 3,
        "max_diff_lines" => 4000,
        "review_prs" => true,
        "triage_issues" => true,
    ),
    "models" => Dict{String,Any}(
        "default" => "sonnet",
        "strong" => "opus",
        "effort" => "xhigh",
        "strong_diff_lines" => 800,
        "strong_globs" => [".github/**", "**/Project.toml"],
        "strong_labels" => ["breaking"],
        "max_turns" => 60,
        "timeout_minutes" => 30,
        "repo_strong_globs" => Dict{String,Any}(),
    ),
    "budget" => Dict{String,Any}(
        "bot_share" => 0.30,
        "total_pause" => 0.70,
        "usage_max_age_minutes" => 20,
        "probe_model" => "haiku",
        "default_util_per_usd_5h" => 0.01,
        "default_util_per_usd_7d" => 0.002,
    ),
    "runner" => Dict{String,Any}(
        "mode" => "podman",
        "reviewer_image" => "localhost/ai-review-reviewer:latest",
        "runner_image" => "localhost/ai-review-runner:latest",
        "proxy_image" => "localhost/ai-review-proxy:latest",
        "token_secret" => "claude_token",
        "depot_active_days" => 90,
        "registry_update_minutes" => 60,
        "refresh_hour" => 4,
        "rebuild_days" => 7,
        "run_code_for" => "everyone",
        "screen_outsiders" => true,
        "cpus" => 8,
        "cpuset" => "8-15",
        "memory" => "32g",
        "run_timeout_seconds" => 1200,
        "install_timeout_seconds" => 1800,
        "max_job_gb" => 50,
        "min_free_gb" => 100,
        "gpu" => true,
        "max_load" => 12.0,
        "gpu_max_used_mib" => 2000,
        "julia_pkg_server" => "https://pkg.julialang.org",
    ),
)

expandpath(p::AbstractString) = startswith(p, "~") ? joinpath(homedir(), lstrip(p[2:end], '/')) : String(p)

function merge_defaults(defaults::AbstractDict, user::AbstractDict)
    out = Dict{String,Any}()
    for (k, v) in defaults
        out[k] = v isa AbstractDict && haskey(user, k) && user[k] isa AbstractDict ?
            merge_defaults(v, user[k]) : get(user, k, v)
    end
    for (k, v) in user
        haskey(out, k) || (out[k] = v)
    end
    return out
end

function load_config(path::AbstractString)
    cfg = merge_defaults(DEFAULTS, TOML.parsefile(expandpath(path)))
    isempty(cfg["github"]["repos"]) && error("config: github.repos is empty")
    return cfg
end

load_config(d::AbstractDict) = merge_defaults(DEFAULTS, d)

state_dir(cfg) = mkpath(expandpath(cfg["mode"]["state_dir"]))
cache_dir(cfg) = mkpath(expandpath(cfg["mode"]["cache_dir"]))
with_repos(cfg, repos) = merge_defaults(cfg, Dict{String,Any}("github" => Dict{String,Any}("repos" => repos)))

fullrepo(cfg, repo) = occursin('/', repo) ? repo : "$(cfg["github"]["org"])/$repo"
