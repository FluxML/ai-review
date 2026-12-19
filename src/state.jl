mutable struct State
    path::String
    data::Dict{String,Any}
end

function tojulia(x)
    x isa AbstractDict && return Dict{String,Any}(String(k) => tojulia(v) for (k, v) in x)
    x isa AbstractVector && return Any[tojulia(v) for v in x]
    return x
end

function empty_state()
    Dict{String,Any}(
        "prs" => Dict{String,Any}(),
        "issues" => Dict{String,Any}(),
        "repos" => Dict{String,Any}(),
        "ledger" => Any[],
        "usage" => Dict{String,Any}(),
        "actions" => Any[],
    )
end

function load_state(path::AbstractString)
    data = isfile(path) ? tojulia(JSON.parse(read(path, String))) : empty_state()
    for (k, v) in empty_state()
        haskey(data, k) || (data[k] = v)
    end
    return State(path, data)
end

function save!(st::State)
    tmp = st.path * ".tmp"
    write(tmp, JSON.json(st.data; pretty=true))
    mv(tmp, st.path; force=true)
    return st
end

isotime(t::DateTime=now(UTC)) = Dates.format(t, dateformat"yyyy-mm-ddTHH:MM:SSZ")
parsetime(s::AbstractString) = DateTime(replace(s, r"(\.\d+)?Z$" => ""), dateformat"yyyy-mm-ddTHH:MM:SS")
hours_since(s::AbstractString, t::DateTime=now(UTC)) = Dates.value(t - parsetime(s)) / 3.6e6

const LEDGER_KEEP_DAYS = 14

function record_action!(st::State; kind, repo, number, author, outside::Bool)
    push!(st.data["actions"], Dict{String,Any}(
        "at" => isotime(), "kind" => kind, "repo" => repo, "number" => number,
        "author" => author, "outside" => outside))
    filter!(a -> hours_since(a["at"]) < 24 * LEDGER_KEEP_DAYS, st.data["actions"])
end

actions_by_author_24h(st::State, author) =
    count(a -> a["author"] == author && hours_since(a["at"]) < 24, st.data["actions"])
