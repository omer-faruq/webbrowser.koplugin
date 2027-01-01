-- Run from the plugin directory with LuaJIT, LuaSocket and KOReader's LuaJSON:
-- luajit tests/parallel.lua
local json = require("json")
local query = "synthetic lunar orbit"
local config = { engines = { duckduckgo = { name = "duckduckgo" } } }
local dialog, highlight, results
local calls, fallback = 0, 0
local function identity(value) return value end
local function widget(_, fields) return fields end

local function request(req)
    calls = calls + 1
    local body = json.decode(req.source())
    local result
    if body.method == "initialize" then
        result = { protocolVersion = body.params.protocolVersion }
    elseif body.method == "notifications/initialized" then
        return 1, 202
    else
        assert(body.method == "tools/call" and body.params.arguments.objective == query)
        result = { structuredContent = { results = {
            { url = "https://example.org:99999/" },
            { url = "https://bad..example.org/" },
            { url = "https://-bad.example.org/" },
            { url = "https://example.org/" .. ("x"):rep(2048) },
            { url = "https://example.org:443/source", title = ("x"):rep(20000) },
        } } }
    end
    assert(req.sink(json.encode { jsonrpc = "2.0", id = body.id, result = result }))
    return 1, 200, { ["content-type"] = "application/json" }
end

-- Scope fake KOReader widgets and transports to these modules.
local modules = {
    gettext = identity,
    util = { cleanupSelectedText = identity, htmlEntitiesToUtf8 = identity, fixUtf8 = identity },
    ["ui/uimanager"] = { show = function(_, value) dialog = value end, close = function() dialog = nil end },
    ["ui/network/manager"] = { runWhenOnline = function(_, fn) fn() end },
    webbrowser_configuration = config,
    webbrowser_duckduckgo = { search = function() fallback = fallback + 1 end },
    ssl = { checkhostname = identity, get_system_ca = function() return "fixture" end },
    ["ssl.https"] = { request = request },
    socketutil = { set_timeout = identity, reset_timeout = identity, table_sink = require("ltn12").sink.table },
    ["socket.url"] = require("socket.url"), ltn12 = require("ltn12"), json = json,
}
local function load_plugin(file)
    local env = { require = function(name) return modules[name] or { new = widget, extend = widget } end }
    return setfenv(assert(loadfile(file)), setmetatable(env, { __index = _G }))()
end
modules.webbrowser_utils = load_plugin("webbrowser_utils.lua")
modules.webbrowser_parallel = load_plugin("webbrowser_parallel.lua")
local browser = load_plugin("main.lua")
browser.showResultsMenu = function(_, _, entries) results = entries end
browser.ui = { highlight = { addToHighlightDialog = function(_, _, fn) highlight = fn end } }
browser:addToHighlightDialog()

local function typed()
    browser:showSearchDialog()
    browser.search_dialog.getInputText = function() return query end
    browser.search_dialog.buttons[1][2].callback()
end
local function highlighted()
    highlight({ selected_text = { text = query }, onClose = function() end }).callback()
end

for _, key in ipairs({ "parallel-work", "parallelwork", "pa_work" }) do
    config.engine = key
    for _, submit in ipairs({ typed, highlighted }) do
        calls, results = 0, nil
        for _, profile in ipairs({ false, {}, { name = "duckduckgo" }, { name = 42 } }) do
            config.engines[key] = profile or nil
            submit()
            assert(fallback == 0 and calls == 0 and not dialog.ok_callback, key)
        end
        config.engines[key] = { name = "parallel", max_results = 1 }
        submit()
        assert(fallback == 0 and calls == 0 and dialog.text:find(query, 1, true))
        dialog.ok_callback()
        assert(calls == 3 and #results == 1 and results[1].url == "https://example.org:443/source")
        assert(#results[1].title <= 203)
    end
end
config.engine = "duckduckgo"
typed()
highlighted()
assert(fallback == 2)
print("Parallel search regressions passed")
