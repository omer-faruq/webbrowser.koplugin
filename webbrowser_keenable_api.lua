local https = require("ssl.https")
local socket_url = require("socket.url")
local ltn12 = require("ltn12")
local socketutil = require("socketutil")
local json = require("json")
local Utils = require("webbrowser_utils")
local logger = require("logger")

local KeenableApi = {}

local DEFAULT_ENDPOINT = "https://api.keenable.ai/v1/search"
local DEFAULT_TIMEOUT = 15
local DEFAULT_MAXTIME = 30
local DEFAULT_MAX_RESULTS = 10
local MAX_RESULTS_ALLOWED = 50 -- the API rejects larger values with HTTP 400
-- Uncapped snippets can run to thousands of characters, too long for the result dialog
local SNIPPET_MAX_LENGTH = 500

local function fetch_post(url, headers, body, timeout, maxtime)
    local response_chunks = {}
    socketutil:set_timeout(timeout or DEFAULT_TIMEOUT, maxtime or DEFAULT_MAXTIME)

    local request_body = body or ""
    local ok, status_code, _, status_line = https.request {
        url = url,
        method = "POST",
        headers = headers,
        source = ltn12.source.string(request_body),
        sink = ltn12.sink.table(response_chunks),
    }
    socketutil:reset_timeout()

    local response_body = table.concat(response_chunks)

    if not ok then
        return nil, status_line or status_code or "Request failed", response_body
    end

    local numeric_code = tonumber(status_code) or 0
    if numeric_code < 200 or numeric_code >= 300 then
        local message = status_line or ("HTTP " .. tostring(status_code))
        return nil, message, response_body, numeric_code
    end

    return response_body
end

local function extract_error_message(body, fallback)
    if not body or body == "" then
        return fallback
    end

    local ok, decoded = pcall(function()
        return json.decode(body)
    end)
    if not ok or type(decoded) ~= "table" then
        return fallback
    end

    if type(decoded.error) == "table" then
        return decoded.error.message or decoded.error.code or fallback
    end

    if type(decoded.error) == "string" and decoded.error ~= "" then
        return decoded.error
    end

    if type(decoded.message) == "string" and decoded.message ~= "" then
        return decoded.message
    end

    return fallback
end

local function parse_results(payload, limit)
    local ok, decoded = pcall(function()
        return json.decode(payload)
    end)
    if not ok or type(decoded) ~= "table" then
        return nil, "Failed to decode Keenable Search response."
    end

    local items = decoded.results
    if type(items) ~= "table" then
        return {}
    end

    local results = {}
    for _, item in ipairs(items) do
        if type(item) == "table" then
            local url = item.url
            local title = Utils.clean_text(item.title or "")
            local snippet = Utils.clean_text(item.snippet or "")

            if url and url ~= "" and title ~= "" then
                local parsed = socket_url.parse(url)
                local domain = parsed and parsed.host or nil

                local result_entry = {
                    url = url,
                    title = title,
                    snippet = snippet,
                    domain = domain,
                }

                if type(item.published_at) == "string" and item.published_at ~= "" then
                    result_entry.published_at = item.published_at
                end

                table.insert(results, result_entry)
            end
        end
        if #results >= limit then
            break
        end
    end

    return results
end

function KeenableApi.search(query, opts)
    local settings = opts or {}
    local api_key = settings.api_key
    if not api_key or api_key == "" or api_key == "your-api-key" then
        return nil, "Missing Keenable Search API key."
    end

    local endpoint = settings.base_url or DEFAULT_ENDPOINT
    local max_results = tonumber(settings.max_results) or DEFAULT_MAX_RESULTS
    if max_results < 1 then
        max_results = 1
    elseif max_results > MAX_RESULTS_ALLOWED then
        max_results = MAX_RESULTS_ALLOWED
    end

    local request_payload = {
        query = query,
        max_results = max_results,
        snippet_max_length = SNIPPET_MAX_LENGTH,
    }

    if type(settings.mode) == "string" and settings.mode ~= "" then
        request_payload.mode = settings.mode
    end

    if type(settings.site) == "string" and settings.site ~= "" then
        request_payload.site = settings.site
    end

    if type(settings.exclude_domains) == "table" and #settings.exclude_domains > 0 then
        request_payload.exclude_domains = settings.exclude_domains
    end

    if type(settings.published_after) == "string" and settings.published_after ~= "" then
        request_payload.published_after = settings.published_after
    end

    if type(settings.published_before) == "string" and settings.published_before ~= "" then
        request_payload.published_before = settings.published_before
    end

    local ok, request_body = pcall(function()
        return json.encode(request_payload)
    end)
    if not ok then
        return nil, "Failed to encode Keenable request payload."
    end

    local headers = {
        ["Content-Type"] = "application/json",
        ["Authorization"] = "Bearer " .. api_key,
        ["Accept"] = "application/json",
        ["User-Agent"] = settings.user_agent or "Mozilla/5.0 (compatible; KOReader)",
        ["Content-Length"] = tostring(#request_body),
    }

    local body, err, err_body = fetch_post(endpoint, headers, request_body, settings.timeout, settings.maxtime)
    if not body then
        local message = extract_error_message(err_body, err)
        if logger then
            logger.warn("webbrowser", "Keenable API request failed", {
                url = endpoint,
                query = query,
                max_results = max_results,
                message = message,
                err_body = err_body,
            })
        end
        return nil, message
    end

    local results, parse_err = parse_results(body, max_results)
    if not results then
        return nil, parse_err
    end

    return results
end

return KeenableApi
