-- Lichess HTTPS client for KOReader.
-- Primary transport: LuaSocket + LuaSec (both bundled with KOReader).
-- Fallback transport: `curl` subprocess (streams to a temp file that is polled).

local UIManager = require("ui/uimanager")
local json = require("json")
local _ = require("gettext")

local BASE_URL = "https://lichess.org"

local LichessClient = {}

-- Prefer HTTPS if LuaSec is available, rely on curl for everything otherwise.
local socket_ok = pcall(require, "socket")
local ssl_ok = pcall(require, "ssl")
local https, ltn12, socket, ssl

if socket_ok then socket = require("socket") end
if ssl_ok then ssl = require("ssl") end
if pcall(require, "ssl.https") then
    https = require("ssl.https")
end
if pcall(require, "ltn12") then ltn12 = require("ltn12") end

local function hasCmd(cmd)
    local f = io.popen("command -v " .. cmd .. " 2>/dev/null")
    if not f then return false end
    local out = f:read("*l") or ""
    f:close()
    return out ~= ""
end

-- Prefer curl (subprocess = never blocks the single-threaded UI). LuaSocket
-- remains as a fallback when curl is unavailable.
LichessClient.transport = hasCmd("curl") and "curl" or (socket and https and ltn12) and "luasocket" or nil

--- Read the API token from token.txt in the plugin root.
--- @param plugin_path string
--- @return string|nil
function LichessClient.readToken(plugin_path)
    local path = plugin_path .. "/token.txt"
    local f = io.open(path, "r")
    if not f then return nil end
    local content = f:read("*a")
    f:close()
    -- First non-empty, non-comment line is the token.
    for line in (content or ""):gmatch("[^\r\n]+") do
        line = line:gsub("^%s+", ""):gsub("%s+$", "")
        if line ~= "" and not line:match("^[#;]") then
            return line
        end
    end
    return nil
end

--- REST request with Bearer auth.
--- @param method string "GET"|"POST"|"DELETE"
--- @param path string e.g. "/api/account"
--- @param opts table { token, query, body }
--- @return boolean ok, string|table body, number status
local function queryPart(query)
    if not query or not next(query) then return "" end
    local parts = {}
    for k, v in pairs(query) do
        parts[#parts + 1] = k .. "=" .. tostring(v)
    end
    return "?" .. table.concat(parts, "&")
end

local function buildUrl(path, query)
    return BASE_URL .. path .. queryPart(query)
end

local function buildHeaders(opts)
    local headers = {
        ["Accept"] = "application/json",
    }
    if opts.token then
        headers["Authorization"] = "Bearer " .. opts.token
    end
    if opts.body then
        headers["Content-Type"] = "application/x-www-form-urlencoded"
    end
    return headers
end

--- Build a curl command line (quoted args) for the given request.
local function curlCommand(method, url, headers, body)
    local cmd = { "curl", "-sS", "-f", "-L", "--max-time", "30", "-X", method, "-A", "koreader-lichess/1.0" }
    for k, v in pairs(headers or {}) do
        cmd[#cmd + 1] = "-H"
        -- Quote the header value so curl receives it as a single argument.
        local escaped = tostring(v):gsub('"', '\\"')
        cmd[#cmd + 1] = string.format('"%s: %s"', k, escaped)
    end
    if body then
        cmd[#cmd + 1] = "--data-binary"
        cmd[#cmd + 1] = body
    end
    -- Quote the URL: query strings contain &, which the shell would
    -- otherwise treat as a background operator and split the command.
    cmd[#cmd + 1] = string.format('"%s"', tostring(url):gsub('"', '\\"'))
    return table.concat(cmd, " ")
end

local function jsonOrText(text)
    local ok, data = pcall(json.decode, text)
    if ok then
        return true, data
    end
    return false, text
end

--- Synchronous request (BLOCKING - do not use in UI handlers).
--- Kept for internal/simple uses only.
function LichessClient.request(method, path, opts)
    opts = opts or {}
    local url = buildUrl(path, opts.query)
    local headers = buildHeaders(opts)
    if LichessClient.transport == "luasocket" then
        return LichessClient.requestLuaSocket(method, url, headers, opts.body)
    end
    if LichessClient.transport == "curl" then
        return LichessClient.requestCurl(method, url, headers, opts.body)
    end
    return false, _("No network transport available (LuaSocket nor curl)."), 0
end

--- Asynchronous request: NEVER blocks the UI.
--- Spawns curl in the background, writes the response to a temp file, and
--- polls via UIManager timers. The callback runs on the UI thread.
--- @param method string "GET"|"POST"|"DELETE"
--- @param path string
--- @param opts table { token, query, body }
--- @param callback function(ok, body, status)
function LichessClient.requestAsync(method, path, opts, callback)
    opts = opts or {}
    local url = buildUrl(path, opts.query)
    local headers = buildHeaders(opts)

    if LichessClient.transport ~= "curl" then
        -- No curl: do a (blocking) request off the UI path via nextTick.
        -- curl is preferred so this is a rare fallback.
        local handle = { closed = false }
        function handle.cancel()
            handle.closed = true
        end
        UIManager:nextTick(function()
            if handle.closed then return end
            local ok, body, status = LichessClient.request(method, path, opts)
            if callback and not handle.closed then callback(ok, body, status) end
        end)
        return handle
    end

    local shell = curlCommand(method, url, headers, opts.body)
    local out = os.tmpname()
    local done = out .. ".done"

    -- Spawn curl in the background; write its exit code when it exits.
    os.execute(string.format('( %s > "%s" 2>/dev/null; echo $? > "%s" ) &',
        shell, out, done))

    local handle = { closed = false }
    -- Cancel the background request: stop the poll loop and remove the
    -- temp files. The detached curl child may still linger briefly, but it
    -- can no longer wake the UI.
    function handle.cancel()
        if handle.closed then return end
        handle.closed = true
        pcall(os.remove, out)
        pcall(os.remove, done)
    end
    local function poll()
        if handle.closed then return end
        local df = io.open(done, "r")
        if not df then
            UIManager:scheduleIn(0.25, poll)
            return
        end
        local exit_code = (df:read("*l") or ""):gsub("%s+", "")
        df:close()
        handle.closed = true
        local f = io.open(out, "rb")
        local text = ""
        if f then
            text = f:read("*a") or ""
            f:close()
        end
        pcall(os.remove, out)
        pcall(os.remove, done)
        -- curl -f exits non-zero on HTTP >= 400 (exit 22), network errors,
        -- timeouts, etc. A zero exit code means the server sent 2xx.
        local ok, body, status
        if exit_code == "0" or exit_code == "" then
            ok, body = jsonOrText(text)
            status = ok and 200 or 0
        else
            ok = false
            body = (text ~= "" and text) or _("Request failed (check token/network).")
            status = 0
        end
        if callback then callback(ok, body, status) end
    end
    UIManager:nextTick(poll)
    return handle
end

function LichessClient.requestLuaSocket(method, url, headers, body)
    local sink = {}
    local req = {
        url = url,
        method = method,
        headers = headers,
        sink = ltn12.sink.table(sink),
        timeout = 15,
    }
    if body then
        req.source = ltn12.source.string(body)
    end
    local ok, code, resp_headers = https.request(req)
    if not ok then
        return false, tostring(code), 0
    end
    local text = table.concat(sink)
    local ok, data = pcall(json.decode, text)
    if ok then
        return true, data, tonumber(code) or 0
    end
    return true, text, tonumber(code) or 0
end

function LichessClient.requestCurl(method, url, headers, body)
    local cmd = { "curl", "-sS", "-f", "-L", "--max-time", "30", "-X", method, "-A", "koreader-lichess/1.0" }
    for k, v in pairs(headers or {}) do
        cmd[#cmd + 1] = "-H"
        -- Quote the header value so curl receives it as a single argument
        -- ("Accept: application/json" would otherwise be split into two).
        local escaped = tostring(v):gsub('"', '\\"')
        cmd[#cmd + 1] = string.format('"%s: %s"', k, escaped)
    end
    if body then
        cmd[#cmd + 1] = "--data-binary"
        cmd[#cmd + 1] = body
    end
    -- Quote the URL: query strings contain &, which the shell would
    -- otherwise treat as a background operator and split the command.
    cmd[#cmd + 1] = string.format('"%s"', tostring(url):gsub('"', '\\"'))
    local shell_cmd = table.concat(cmd, " ")
    local f = io.popen(shell_cmd .. " 2>/dev/null")
    if not f then return false, _("Could not launch curl."), 0 end
    local text = f:read("*a")
    -- Lua 5.1: io.popen:close() returns (nil, "exit", code) on exit.
    local ok_close, reason, code = f:close()
    if not ok_close and reason == "exit" then
        -- curl -f exits 22 on HTTP >= 400; the real status is not available.
        return false, text, (tonumber(code) == 22) and 0 or (tonumber(code) or 0)
    elseif not ok_close then
        return false, text, 0
    end
    local ok, data = pcall(json.decode, text)
    if ok then
        return true, data, 200
    end
    return true, text, 200
end

return LichessClient