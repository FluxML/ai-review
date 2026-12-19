# Keeps the bot under its share of the subscription. Claude reports total utilization
# (all of your use) per window; the bot's own share is estimated from its cost in dollars
# times a utilization-per-dollar factor, calibrated from the utilization reported at the
# start and end of each of its runs.

function window(info, name)
    w = get(get(info, "unifiedWindows", Dict{String,Any}()), name, nothing)
    w === nothing && return nothing
    return (util=Float64(w["utilization"]), resets=w["resetsAt"], status=w["status"])
end

function update_usage!(st::State, limits)
    isempty(limits) && return false
    info = limits[end]
    w5, w7 = window(info, "five_hour"), window(info, "seven_day")
    (w5 === nothing || w7 === nothing) && return false
    st.data["usage"] = Dict{String,Any}("at" => isotime(), "five_hour" => w5.util, "seven_day" => w7.util,
                                        "five_hour_resets" => w5.resets, "seven_day_resets" => w7.resets,
                                        "status" => get(info, "status", ""))
    return true
end

function ledger_entry!(st::State, run::AgentRun; kind, key)
    e = Dict{String,Any}("at" => isotime(), "kind" => kind, "key" => key, "model" => run.model_id,
                         "cost_usd" => run.cost_usd, "turns" => run.turns, "ok" => run.ok)
    w = [(window(l, "five_hour"), window(l, "seven_day")) for l in run.limits]
    filter!(x -> x[1] !== nothing && x[2] !== nothing, w)
    if length(w) >= 2
        e["d5"] = w[end][1].util - w[1][1].util
        e["d7"] = w[end][2].util - w[1][2].util
    end
    push!(st.data["ledger"], e)
    filter!(x -> hours_since(x["at"]) < 24 * LEDGER_KEEP_DAYS, st.data["ledger"])
    return e
end

"Utilization per dollar for a window, from runs that reported a start and an end."
function util_per_usd(cfg, st::State, which)
    key = which == :five_hour ? "d5" : "d7"
    default = cfg["budget"][which == :five_hour ? "default_util_per_usd_5h" : "default_util_per_usd_7d"]
    es = [e for e in st.data["ledger"] if haskey(e, key) && e["cost_usd"] > 0]
    cost = sum((e["cost_usd"] for e in es); init=0.0)
    cost < 5.0 && return default
    return max(sum(e[key] for e in es) / cost, 0.25default)
end

bot_cost(st::State, hours) = sum((e["cost_usd"] for e in st.data["ledger"] if hours_since(e["at"]) < hours); init=0.0)

function bot_shares(cfg, st::State)
    f5, f7 = util_per_usd(cfg, st, :five_hour), util_per_usd(cfg, st, :seven_day)
    return (five_hour=f5 * bot_cost(st, 5), seven_day=f7 * bot_cost(st, 24 * 7), day=f7 * bot_cost(st, 24))
end

expected_cost(st::State) = (c = [e["cost_usd"] for e in st.data["ledger"][max(1, end - 19):end] if e["kind"] != "probe"];
                            isempty(c) ? 1.0 : sort(c)[cld(length(c), 2)])

"Whether the bot may start another job now, and why not."
function budget_gate(cfg, st::State; refresh=nothing)
    b = cfg["budget"]
    u = st.data["usage"]
    if isempty(u) || hours_since(u["at"]) * 60 > b["usage_max_age_minutes"]
        refresh === nothing && return (ok=false, reason="no recent usage reading")
        refresh() || return (ok=false, reason="could not read usage: the rate-limit event is missing, so the bot stops")
        u = st.data["usage"]
    end
    u["status"] in ("allowed", "") || return (ok=false, reason="rate limit status is $(u["status"])")
    u["five_hour"] >= b["total_pause"] && return (ok=false, reason="your 5-hour use is at $(round(Int, 100u["five_hour"]))%")
    u["seven_day"] >= b["total_pause"] && return (ok=false, reason="your weekly use is at $(round(Int, 100u["seven_day"]))%")
    s = bot_shares(cfg, st)
    next5 = util_per_usd(cfg, st, :five_hour) * expected_cost(st)
    next7 = util_per_usd(cfg, st, :seven_day) * expected_cost(st)
    s.five_hour + next5 > b["bot_share"] && return (ok=false, reason="bot share of the 5-hour window would pass $(round(Int, 100b["bot_share"]))%")
    s.seven_day + next7 > b["bot_share"] && return (ok=false, reason="bot share of the week would pass $(round(Int, 100b["bot_share"]))%")
    s.day + next7 > b["bot_share"] / 7 && return (ok=false, reason="bot share of today would pass a seventh of its weekly share")
    return (ok=true, reason="")
end
