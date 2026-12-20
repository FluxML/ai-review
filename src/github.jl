mutable struct GitHub
    api::String
    org::String
    app_id::Int
    installation_id::Int
    key_path::String
    token::String
    expires::DateTime
    owner_tokens::Dict{String,String}   # lowercased owner => token, for repos of other organizations
end

GitHub(api, org, app_id, installation_id, key_path, token, expires) =
    GitHub(api, org, app_id, installation_id, key_path, token, expires, Dict{String,String}())

struct GitHubError <: Exception
    status::Int
    method::String
    url::String
    body::String
end
Base.showerror(io::IO, e::GitHubError) = print(io, "GitHub $(e.method) $(e.url) → $(e.status): ", first(e.body, 500))

"True for a failure that may pass on its own: GitHub unavailable or rate-limiting, or the network."
transient(e::GitHubError) = e.status >= 500 || e.status == 429 ||
                            (e.status == 403 && occursin("rate limit", lowercase(e.body)))
transient(e::Union{Base.IOError,EOFError}) = true
transient(e::Exception) = !(e isa SystemError) && HTTP.isrecoverable(e)
transient(e) = false

"Seconds to wait before each new attempt of a GitHub request that failed transiently."
const GITHUB_RETRY_WAITS = Ref([3.0, 15.0, 60.0])

# A POST that failed with 502 or 504 may have gone through: repeating it could post twice.
may_retry(method, e::GitHubError) = transient(e) && (method != "POST" || e.status in (429, 503))
may_retry(method, e) = transient(e)

retry_after(r) = (s = tryparse(Float64, HTTP.header(r, "Retry-After", "")); s === nothing ? nothing : min(s, 120.0))

function GitHub(cfg::AbstractDict; api="https://api.github.com")
    g = cfg["github"]
    if get(g, "post_as", "app") == "app" && g["app_id"] != 0
        return GitHub(api, g["org"], g["app_id"], g["installation_id"], expandpath(g["private_key"]), "", DateTime(0))
    end
    owners = Dict{String,String}(lowercase(o) => strip(read(expandpath(f), String))
                                 for (o, f) in get(g, "token_files", Dict()) if isfile(expandpath(f)))
    return GitHub(api, g["org"], 0, 0, "", personal_token(g), typemax(DateTime), owners)
end

"The token for a request: the owner's own (`github.token_files`) for its repos, else the default."
function token_for(gh::GitHub, url; owner=nothing)
    owner === nothing && (m = match(r"/repos/([^/]+)/", url); owner = m === nothing ? nothing : m.captures[1])
    owner === nothing ? token!(gh) : get(gh.owner_tokens, lowercase(owner), token!(gh))
end

"The maintainer's token: the dedicated token file if present, else \$GITHUB_TOKEN, else the gh CLI's."
function personal_token(g)
    f = expandpath(get(g, "token_file", ""))
    !isempty(f) && isfile(f) && return strip(read(f, String))
    tok = get(ENV, "GITHUB_TOKEN", "")
    isempty(tok) ? strip(read(`gh auth token`, String)) : tok
end

"The account comments go out under: the maintainer's, or the App's bot account."
function whoami(gh::GitHub)
    gh.app_id == 0 && return ghget(gh, "/user")["login"]
    hdr = ["Authorization" => "Bearer $(app_jwt(gh.app_id, gh.key_path))", "Accept" => "application/vnd.github+json",
           "User-Agent" => "ai-review"]
    return JSON.parse(String(HTTP.request("GET", "$(gh.api)/app", hdr).body))["slug"] * "[bot]"
end

"""
The repos to watch: `github.repos`, where "*" stands for every non-archived, non-fork repo of
the org, minus `github.exclude_repos`. With `active_days`, "*" keeps only repos pushed to since.
"""
function resolve_repos(cfg, gh; active_days=nothing)
    g = cfg["github"]
    names = String[]
    for r in g["repos"]
        r == "*" || (push!(names, r); continue)
        for x in ghpaged(gh, "/orgs/$(g["org"])/repos"; query=Dict("type" => "all", "per_page" => "100"))
            (x["archived"] || x["fork"] || get(x, "disabled", false)) && continue
            active_days === nothing || parsetime(x["pushed_at"]) >= now(UTC) - Day(active_days) || continue
            push!(names, x["name"])
        end
    end
    excluded = Set(basename.(get(g, "exclude_repos", String[])))
    return unique(filter(n -> !(basename(n) in excluded), names))
end

uses_token_file(cfg) = (f = expandpath(get(cfg["github"], "token_file", ""));
                        !isempty(f) && isfile(f))

function ghgraphql(gh::GitHub, query, variables=Dict{String,Any}(); owner=nothing)
    r = ghjson(ghrequest(gh, "POST", "/graphql"; body=Dict("query" => query, "variables" => variables), owner))
    haskey(r, "errors") && error("GraphQL: " * JSON.json(r["errors"]))
    return r["data"]
end

const SUBSCRIPTION_QUERY = "query(\$id: ID!) { node(id: \$id) { ... on Subscribable { viewerSubscription } } }"
const SUBSCRIPTION_MUTATION = "mutation(\$id: ID!, \$state: SubscriptionState!) { updateSubscription(input: {subscribableId: \$id, state: \$state}) { subscribable { viewerSubscription } } }"

thread_subscription(gh, node_id; owner=nothing) =
    ghgraphql(gh, SUBSCRIPTION_QUERY, Dict("id" => node_id); owner)["node"]["viewerSubscription"]
set_thread_subscription!(gh, node_id, state; owner=nothing) =
    ghgraphql(gh, SUBSCRIPTION_MUTATION, Dict("id" => node_id, "state" => state); owner)

b64url(x) = replace(base64encode(x), '+' => '-', '/' => '_', '=' => "")

function app_jwt(app_id::Integer, key_path::AbstractString; t=now(UTC))
    iat = round(Int, datetime2unix(t)) - 60
    header = b64url(JSON.json(Dict("alg" => "RS256", "typ" => "JWT")))
    payload = b64url(JSON.json(Dict("iat" => iat, "exp" => iat + 600, "iss" => string(app_id))))
    input = "$header.$payload"
    sig = read(pipeline(`openssl dgst -sha256 -sign $key_path`; stdin=IOBuffer(input)))
    return "$input.$(b64url(sig))"
end

function token!(gh::GitHub)
    now(UTC) < gh.expires - Minute(5) && return gh.token
    jwt = app_jwt(gh.app_id, gh.key_path)
    hdr = ["Authorization" => "Bearer $jwt", "Accept" => "application/vnd.github+json"]
    if gh.installation_id == 0
        insts = JSON.parse(String(HTTP.request("GET", "$(gh.api)/app/installations", hdr).body))
        i = findfirst(x -> lowercase(x["account"]["login"]) == lowercase(gh.org), insts)
        i === nothing && error("GitHub App is not installed on $(gh.org)")
        gh.installation_id = insts[i]["id"]
    end
    r = HTTP.request("POST", "$(gh.api)/app/installations/$(gh.installation_id)/access_tokens", hdr)
    j = JSON.parse(String(r.body))
    gh.token = j["token"]
    gh.expires = parsetime(j["expires_at"])
    return gh.token
end

function ghrequest(gh::GitHub, method, path; query=nothing, body=nothing,
                   accept="application/vnd.github+json", allow=(), owner=nothing)
    url = startswith(path, "http") ? path : gh.api * path
    hdr = ["Authorization" => "Bearer $(token_for(gh, url; owner))", "Accept" => accept,
           "X-GitHub-Api-Version" => "2022-11-28", "User-Agent" => "ai-review"]
    payload = body === nothing ? nothing : JSON.json(body)
    payload === nothing || push!(hdr, "Content-Type" => "application/json")
    kw = query === nothing ? (;) : (; query)
    waits = GITHUB_RETRY_WAITS[]
    for attempt in 0:length(waits)
        last_try = attempt == length(waits)
        r = try
            HTTP.request(method, url, hdr, payload; status_exception=false, retry=false, kw...)
        catch e
            (last_try || !may_retry(method, e)) && rethrow()
            sleep(waits[attempt+1])
            continue
        end
        (r.status < 400 || r.status in allow) && return r
        err = GitHubError(r.status, method, url, String(copy(r.body)))
        (last_try || !may_retry(method, err)) && throw(err)
        sleep(something(retry_after(r), waits[attempt+1]))
    end
end

ghjson(r) = isempty(r.body) ? nothing : tojulia(JSON.parse(String(copy(r.body))))
ghget(gh, path; kw...) = ghjson(ghrequest(gh, "GET", path; kw...))
ghpost(gh, path, body; kw...) = ghjson(ghrequest(gh, "POST", path; body, kw...))
ghpatch(gh, path, body; kw...) = ghjson(ghrequest(gh, "PATCH", path; body, kw...))
ghtext(gh, path; accept="application/vnd.github.raw+json", kw...) =
    String(copy(ghrequest(gh, "GET", path; accept, kw...).body))

function next_link(r)
    link = HTTP.header(r, "Link")
    m = match(r"<([^>]+)>;\s*rel=\"next\"", link)
    return m === nothing ? nothing : m.captures[1]
end

function ghpaged(gh, path; query=nothing, max_pages=10, stop=nothing)
    out = Any[]
    r = ghrequest(gh, "GET", path; query)
    for page in 1:max_pages
        items = ghjson(r)
        items isa AbstractDict && (items = first(v for v in values(items) if v isa AbstractVector))
        for it in items
            stop !== nothing && stop(it) && return out
            push!(out, it)
        end
        nxt = next_link(r)
        (nxt === nothing || page == max_pages) && break
        r = ghrequest(gh, "GET", nxt)
    end
    return out
end

function get_file(gh, repo, path, ref=nothing)
    r = ghrequest(gh, "GET", "/repos/$repo/contents/$path"; query=ref === nothing ? nothing : Dict("ref" => ref),
                  accept="application/vnd.github.raw+json", allow=(404,))
    return r.status == 404 ? nothing : String(copy(r.body))
end
