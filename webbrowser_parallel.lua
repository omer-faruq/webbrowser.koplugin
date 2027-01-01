local https = require("ssl.https")
local ssl = require("ssl")
local socketutil = require("socketutil")
local ltn12 = require("ltn12")
local json = require("json")
local util = require("util")
local Utils = require("webbrowser_utils")

local Parallel = {}
local ENDPOINT = "https://mcp.parallel.ai/mcp?tools=web_search"
local PROTOCOL = "2025-06-18"
local INVALID = "Invalid Parallel search response."

local function decode(text)
    local ok, value = pcall(json.decode, text)
    if ok and type(value) == "table" then
        return value
    end
end

local function response(body, content_type, id)
    if not content_type:lower():find("^text/event%-stream") then
        return decode(body)
    end
    -- Skip SSE comments and notifications. Multiple data lines form one event.
    local data = {}
    for line in (body .. "\n\n"):gmatch("([^\n]*)\n") do
        line = line:gsub("\r$", "")
        if line == "" and #data > 0 then
            local message = decode(table.concat(data, "\n"))
            if message and message.id == id then
                return message
            end
            data = {}
        elseif line:sub(1, 5) == "data:" then
            table.insert(data, (line:sub(6):gsub("^ ", "")))
        end
    end
end

local function post(headers, cafile, method, id, params)
    local body = json.encode { jsonrpc = "2.0", method = method, id = id, params = params }
    headers["Content-Length"] = tostring(#body)
    local chunks, size = {}, 0
    local sink = socketutil.table_sink(chunks)
    local ok, code, received = https.request {
        url = ENDPOINT, method = "POST", headers = headers, redirect = false,
        verify = "peer", cafile = cafile,
        source = ltn12.source.string(body),
        sink = function(chunk, err)
            size = size + (chunk and #chunk or 0)
            if size > 1024 * 1024 then
                return nil, "Parallel response too large."
            end
            return sink(chunk, err)
        end,
    }
    if not ok then
        return nil, "Parallel request failed."
    end
    if code == 429 then
        return nil, "Parallel rate limit reached. Try again later."
    end
    if code < 200 or code >= 300 then
        return nil, "Parallel returned HTTP " .. code
    end
    if not id then
        return true
    end
    local reply = response(table.concat(chunks), received["content-type"] or "", id)
    if not reply or reply.jsonrpc ~= "2.0" or reply.id ~= id or reply.error
            or type(reply.result) ~= "table" or reply.result.isError then
        return nil, INVALID
    end
    return reply.result, nil, received["mcp-session-id"]
end

local function search(query, cafile)
    local headers = {
        ["Content-Type"] = "application/json",
        ["User-Agent"] = "webbrowser.koplugin",
        Accept = "application/json, text/event-stream",
    }
    local init, err, session = post(headers, cafile, "initialize", 1, {
        protocolVersion = PROTOCOL, capabilities = {},
        clientInfo = { name = "webbrowser.koplugin", version = "1" },
    })
    if not init then
        return nil, err
    end
    if init.protocolVersion ~= PROTOCOL or (session and not session:match("^[!-~]+$")) then
        return nil, INVALID
    end
    headers["MCP-Protocol-Version"] = PROTOCOL
    headers["Mcp-Session-Id"] = session
    local ready, reason = post(headers, cafile, "notifications/initialized")
    if not ready then
        return nil, reason
    end
    return post(headers, cafile, "tools/call", 2, {
        name = "web_search", arguments = { objective = query, search_queries = { query } },
    })
end

local function citation_host(url)
    if type(url) ~= "string" or #url > 2048 or url:find("[%s%c\\]") then return end
    local authority = url:match("^https?://([^/?#]+)")
    if not authority then return end
    local host, port = authority:match("^([^:]+):(%d+)$")
    if port and (#port > 5 or tonumber(port) < 1 or tonumber(port) > 65535) then return end
    host = host or authority
    if #host > 253 then return end

    -- Accept DNS names and dotted-decimal IPv4, without userinfo.
    local ipv4 = host:match("^%d+%.%d+%.%d+%.%d+$")
    if not ipv4 and not host:match("%.%a[%w%-]*$") then return end
    for label in (host .. "."):gmatch("([^.]*)%.") do
        if #label > 63 or not label:match("^[%w%-]+$") or label:match("^%-") or label:match("%-$") then
            return
        end
        if ipv4 and (label:match("^0%d") or tonumber(label) > 255) then return end
    end
    -- The result viewer unwraps DuckDuckGo links. Keep the validated target.
    if Utils.decode_result_url(url) == url then return host end
end

local function display_text(value, limit)
    if type(value) ~= "string" then return "" end
    if #value > limit then
        return Utils.clean_text(util.fixUtf8(value:sub(1, limit), "")) .. "…"
    end
    return Utils.clean_text(value)
end

local function results(reply, limit)
    local payload = reply.structuredContent
    if not payload and type(reply.content) == "table" then
        for _, block in ipairs(reply.content) do
            if type(block) == "table" and block.type == "text" and type(block.text) == "string" then
                payload = decode(block.text)
                if payload and payload.results then break end
            end
        end
    end
    if type(payload) ~= "table" or type(payload.results) ~= "table" then
        return nil, INVALID
    end
    local entries = {}
    for _, item in ipairs(payload.results) do
        local url = type(item) == "table" and item.url
        local host = citation_host(url)
        if host then
            local excerpt = type(item.excerpts) == "table" and item.excerpts[1]
            local title = display_text(item.title, 200)
            table.insert(entries, {
                url = url, domain = host, title = title ~= "" and title or display_text(host, 200),
                snippet = display_text(excerpt, 500),
                published_at = type(item.publish_date) == "string" and item.publish_date or nil,
            })
            if #entries >= limit then break end
        end
    end
    return entries
end

function Parallel.search(query, opts)
    if type(opts) ~= "table" or opts.name ~= "parallel" then
        return nil, "Missing Parallel search profile."
    end
    if type(query) ~= "string" or not query:find("%S") then
        return nil, "Missing Parallel search query."
    end
    -- KOReader's LuaSec checks the hostname after the TLS handshake. Require
    -- its hostname support and force peer verification even if defaults change.
    local cafile = ssl.get_system_ca and ssl.get_system_ca()
    if type(ssl.checkhostname) ~= "function" or not cafile or cafile == "" then
        return nil, "Parallel requires KOReader with hostname verification and a CA bundle."
    end
    local limit = math.max(1, math.min(10, math.floor(tonumber(opts.max_results) or 5)))
    socketutil:set_timeout(15, 30)
    local ok, reply, err = pcall(search, query, cafile)
    socketutil:reset_timeout()
    if not ok then
        return nil, "Parallel request failed."
    end
    if not reply then
        return nil, err
    end
    return results(reply, limit)
end

return Parallel
