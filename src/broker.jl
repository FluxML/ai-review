# A minimal MCP server exposing one tool, `run`, for the length of one review. In Podman
# mode it listens on a Unix socket mounted only into the reviewer container, where socat
# bridges it to Claude's stdio transport; no network is involved. For development it can
# serve streamable HTTP on localhost with a bearer token instead.

const RUN_TOOL = Dict{String,Any}(
    "name" => "run",
    "description" => """
        Run a Julia script in a throwaway sandbox with the package checked out, and return its output.
        `checkout` selects the PR head (default) or the merge base, both with their dependencies
        installed; BenchmarkTools and Chairmarks are also available. There is no network. Runs are
        capped in time, cores and memory; keep them small (a benchmark, a reproduction, one testset).
        Set `gpu` only when the check needs CUDA; the GPU may be busy. With `gpu`, the package and CUDA
        are resolved together in one environment, so shared dependencies may differ from the CPU runs'.""",
    "inputSchema" => Dict{String,Any}(
        "type" => "object",
        "properties" => Dict{String,Any}(
            "code" => Dict("type" => "string", "description" => "Julia source to run as a script."),
            "checkout" => Dict("type" => "string", "enum" => ["head", "base"]),
            "gpu" => Dict("type" => "boolean"),
            "timeout_seconds" => Dict("type" => "integer", "minimum" => 10),
        ),
        "required" => ["code"],
    ),
)

mutable struct Broker
    server::Any
    token::String
    runfn::Function
    calls::Vector{Dict{String,Any}}
    max_calls::Int
    socket::String
end

const SOCKET_IN_CONTAINER = "/work/run.sock"

port(b::Broker) = HTTP.port(b.server)
function Base.close(b::Broker)
    close(b.server)
    isempty(b.socket) || rm(b.socket; force=true)
end

function start_broker(runfn; host="127.0.0.1", max_calls=12)
    b = Broker(nothing, randstring(40), runfn, Dict{String,Any}[], max_calls, "")
    b.server = HTTP.serve!(req -> handle_mcp(b, req), host, 0)
    return b
end

function start_socket_broker(runfn, path; max_calls=12)
    b = Broker(nothing, "", runfn, Dict{String,Any}[], max_calls, path)
    ispath(path) && rm(path)
    b.server = Sockets.listen(path)
    chmod(path, 0o666)
    errormonitor(@async while isopen(b.server)
        sock = try
            accept(b.server)
        catch
            break
        end
        @async serve_lines(b, sock)
    end)
    return b
end

function serve_lines(b::Broker, sock)
    try
        while !eof(sock)
            line = readline(sock)
            isempty(strip(line)) && continue
            msg = try
                JSON.parse(line)
            catch
                println(sock, JSON.json(jsonrpc_error(nothing, -32700, "parse error")))
                continue
            end
            for m in (msg isa AbstractVector ? msg : [msg])
                r = mcp_reply(b, m)
                r === nothing || println(sock, JSON.json(r))
            end
        end
    catch e
        e isa Base.IOError || @warn "broker connection failed" exception = e
    finally
        close(sock)
    end
end

function mcp_config(b::Broker; host="host.containers.internal")
    if !isempty(b.socket)
        return JSON.json(Dict("mcpServers" => Dict("runner" => Dict(
            "type" => "stdio", "command" => "socat", "args" => ["STDIO", "UNIX-CONNECT:$SOCKET_IN_CONTAINER"]))))
    end
    JSON.json(Dict("mcpServers" => Dict("runner" => Dict(
        "type" => "http", "url" => "http://$host:$(port(b))/mcp",
        "headers" => Dict("Authorization" => "Bearer $(b.token)")))))
end

jsonrpc(id, result) = Dict{String,Any}("jsonrpc" => "2.0", "id" => id, "result" => result)
jsonrpc_error(id, code, msg) = Dict{String,Any}("jsonrpc" => "2.0", "id" => id,
                                                "error" => Dict("code" => code, "message" => msg))

function handle_mcp(b::Broker, req)
    HTTP.header(req, "Authorization") == "Bearer $(b.token)" || return HTTP.Response(401, "unauthorized")
    req.method == "POST" || return HTTP.Response(405, "")
    msg = try
        JSON.parse(String(copy(req.body)))
    catch
        return HTTP.Response(400, ["Content-Type" => "application/json"], JSON.json(jsonrpc_error(nothing, -32700, "parse error")))
    end
    replies = [r for r in (mcp_reply(b, m) for m in (msg isa AbstractVector ? msg : [msg])) if r !== nothing]
    isempty(replies) && return HTTP.Response(202, "")
    body = msg isa AbstractVector ? JSON.json(replies) : JSON.json(only(replies))
    return HTTP.Response(200, ["Content-Type" => "application/json"], body)
end

function mcp_reply(b::Broker, m)
    id = get(m, "id", nothing)
    method = get(m, "method", "")
    params = something(get(m, "params", nothing), Dict{String,Any}())
    id === nothing && return nothing
    if method == "initialize"
        return jsonrpc(id, Dict("protocolVersion" => get(params, "protocolVersion", "2025-06-18"),
                                "capabilities" => Dict("tools" => Dict("listChanged" => false)),
                                "serverInfo" => Dict("name" => "ai-review-runner", "version" => "0.1.0")))
    elseif method == "ping"
        return jsonrpc(id, Dict{String,Any}())
    elseif method == "tools/list"
        return jsonrpc(id, Dict("tools" => [RUN_TOOL]))
    elseif method == "tools/call"
        get(params, "name", "") == "run" || return jsonrpc_error(id, -32602, "unknown tool")
        args = tojulia(something(get(params, "arguments", nothing), Dict{String,Any}()))
        text, iserror = if length(b.calls) >= b.max_calls
            "Run limit reached for this review ($(b.max_calls) runs).", true
        elseif !(get(args, "code", nothing) isa AbstractString)
            "`code` must be a string.", true
        else
            try
                b.runfn(args)
            catch e
                "The sandbox failed: " * sprint(showerror, e), true
            end
        end
        push!(b.calls, Dict{String,Any}("args" => args, "error" => iserror, "output" => first(text, 2000)))
        return jsonrpc(id, Dict("content" => [Dict("type" => "text", "text" => text)], "isError" => iserror))
    end
    return jsonrpc_error(id, -32601, "method not found: $method")
end
