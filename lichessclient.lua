-- Lichess HTTPS + SSE client for KOReader.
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
        UIManager:nextTick(function()
            local ok, body, status = LichessClient.request(method, path, opts)
            if callback then callback(ok, body, status) end
        end)
        return { closed = true }
    end

    local shell = curlCommand(method, url, headers, opts.body)
    local out = os.tmpname()
    local done = out .. ".done"

    -- Spawn curl in the background; write its exit code when it exits.
    os.execute(string.format('( %s > "%s" 2>/dev/null; echo $? > "%s" ) &',
        shell, out, done))

    local handle = { closed = false }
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

--- Open a non-blocking NDJSON/SSE stream.
--- Each non-empty JSON line is passed to onData. The stream must be closed
--- with handle:close() when done.
--- @param url string
--- @param token string
--- @param onData function(json_value)
--- @param onError function(message)
--- @return table handle { close = function }
function LichessClient.openStream(url, token, onData, onError, opts)
    opts = opts or {}
    if LichessClient.transport == "luasocket" then
        return LichessClient.openStreamSocket(url, token, onData, onError, opts)
    end
    if LichessClient.transport == "curl" then
        return LichessClient.openStreamCurl(url, token, onData, onError, opts)
    end
    onError(_("No network transport available (LuaSocket nor curl)."))
    return nil
end

function LichessClient.openStreamSocket(url, token, onData, onError, opts)
    opts = opts or {}
    url = url .. queryPart(opts.query)
    local parsed_url = url:match("^https?://([^/]+)(.*)$")
    if not parsed_url then
        onError(_("Invalid stream URL."))
        return nil
    end
    local host, path = parsed_url:match("^([^/]+)(/.*)$")
    if not host then
        host = parsed_url:match("^([^/]+)$")
        path = "/"
    end

    local handle = { closed = false }
    local HTTP_TIMEOUT = 15
    local deadline = os.time() + HTTP_TIMEOUT

    local tls_sock = nil
    local http_body_started = false

    local function fail(msg)
        handle.closed = true
        pcall(function()
            if tls_sock then tls_sock:close() end
        end)
        if onError then onError(msg) end
    end

    local function finish()
        handle.closed = true
        pcall(function()
            if tls_sock then tls_sock:close() end
        end)
    end

    local function startTls()
        local ok_wrap, sock2 = pcall(ssl.wrap, sock, {
            mode = "client",
            protocol = "any",
            verify = "none",
            options = { "all" },
        })
        if not ok_wrap then
            pcall(function() sock:close() end)
            fail(_("TLS setup failed: ") .. tostring(sock2))
            return
        end
        tls_sock = sock2
        tls_sock:settimeout(0)
        handshakeStep()
    end

    local function connectStep()
        if handle.closed then return end
        -- Non-blocking connect: the first connect() call returns
        -- nil,"timeout" while the connection is in progress. Once the
        -- TCP handshake completes, getpeername() returns the peer.
        local ok, err = sock:connect(host, 443)
        if ok then
            startTls()
            return
        end
        local _, peer = sock:getpeername()
        if peer then
            startTls()
            return
        end
        if err ~= "timeout" then
            pcall(function() sock:close() end)
            fail(_("Could not connect to lichess: ") .. tostring(err))
            return
        end
        if os.time() > deadline then
            pcall(function() sock:close() end)
            fail(_("Connection timed out."))
        else
            UIManager:scheduleIn(0.1, connectStep)
        end
    end

    local function handshakeStep()
        if handle.closed then return end
        local hs_ok, hs_err = tls_sock:dohandshake()
        if hs_ok then
            local method = opts.method or "GET"
            local body = opts.body or ""
            local request = string.format(
                "%s %s HTTP/1.1\r\nHost: %s\r\nAuthorization: Bearer %s\r\nAccept: application/x-ndjson\r\nConnection: close\r\nUser-Agent: koreader-lichess/1.0",
                method, path, host, token)
            if method == "POST" then
                request = request .. "\r\nContent-Length: " .. #body
                if body ~= "" then
                    request = request .. "\r\nContent-Type: application/x-www-form-urlencoded"
                end
            end
            request = request .. "\r\n\r\n"
            if method == "POST" and body ~= "" then
                request = request .. body
            end
            local w_ok, w_err = tls_sock:send(request)
            if not w_ok then
                fail(_("Stream request failed: ") .. tostring(w_err))
                return
            end
            readStep()
        elseif hs_err == "timeout" then
            if os.time() > deadline then
                fail(_("Connection timed out."))
            else
                UIManager:scheduleIn(0.1, handshakeStep)
            end
        else
            fail(_("TLS handshake failed: ") .. tostring(hs_err or "unknown"))
        end
    end

    local function readStep()
        if handle.closed then return end
        local line, err = tls_sock:receive("*l")
        if line then
            if not http_body_started then
                if line == "" then
                    http_body_started = true
                end
            elseif line ~= "" and line:sub(1, 1) == "{" then
                local ok_parse, data = pcall(json.decode, line)
                if ok_parse and data then
                    onData(data)
                end
            end
            UIManager:scheduleIn(0.05, readStep)
            return
        end
        if err == "timeout" then
            UIManager:scheduleIn(0.2, readStep)
            return
        end
        -- Connection closed by server or fatal error.
        if err == "closed" then
            if onError then onError(nil) end
        else
            if onError then onError(tostring(err)) end
        end
        finish()
    end

    -- Non-blocking connect: return immediately, poll via UIManager timers.
    local sock = socket.tcp()
    sock:settimeout(0)
    -- OS-level keepalive so a silently dropped connection eventually errors
    -- instead of hanging forever on the LuaSocket fallback transport.
    pcall(function() sock:setoption("keepalive", true) end)
    UIManager:nextTick(connectStep)

    handle.close = function()
        if handle.closed then return end
        handle.closed = true
        pcall(function()
            if tls_sock then tls_sock:close() end
        end)
        pcall(function() sock:close() end)
    end

    return handle
end

function LichessClient.openStreamCurl(url, token, onData, onError, opts)
    opts = opts or {}
    local method = opts.method or "GET"
    local body = opts.body or ""
    local method_flag = ""
    if method == "POST" then
        if body ~= "" then
            method_flag = '--data-binary "' .. tostring(body):gsub('"', '\\"') .. '"'
        else
            method_flag = "-X POST"
        end
    end
    local full_url = url .. queryPart(opts.query)
    local tmp = os.tmpname()
    local errfile = os.tmpname()
    local pidfile = os.tmpname()
    local headers = string.format('-H "Authorization: Bearer %s" -H "Accept: application/x-ndjson"', token)
    if method == "POST" and body ~= "" then
        headers = headers .. ' -H "Content-Type: application/x-www-form-urlencoded"'
    end
    local cmd = string.format(
        '( curl -sN -L --connect-timeout 15 -A "koreader-lichess/1.0" %s %s "%s" > "%s" 2> "%s" & echo $! > "%s" )',
        headers, method_flag, full_url, tmp, errfile, pidfile)
    os.execute(cmd)

    local handle = { closed = false, tmp = tmp, errfile = errfile, pidfile = pidfile }
    local size = 0
    local buffer = ""
    local poll_count = 0

    local function cleanup()
        pcall(os.remove, tmp)
        pcall(os.remove, errfile)
        pcall(os.remove, pidfile)
    end

    local function fail(msg)
        if handle.closed then return end
        handle.closed = true
        os.execute('pkill -f "curl.*' .. tmp .. '" 2>/dev/null')
        cleanup()
        if onError then onError(msg) end
    end

    -- Returns true while the curl subprocess is still running.
    local function curlAlive()
        local f = io.open(pidfile, "r")
        if not f then return true end
        local pid = (f:read("*l") or ""):gsub("%s+", "")
        f:close()
        if pid == "" then return true end
        -- os.execute returns a numeric exit status on LuaJIT (Lua 5.1):
        -- 0 means the process is alive, non-zero means it has exited.
        -- Some Lua builds return true/nil instead, so accept both forms.
        local ok = os.execute('kill -0 ' .. pid .. ' 2>/dev/null')
        return ok == 0 or ok == true
    end

    local function poll()
        if handle.closed then return end

        -- If curl wrote to stderr, the connection failed (e.g. connect timeout).
        local ef = io.open(errfile, "r")
        if ef then
            local errtext = ef:read("*a") or ""
            ef:close()
            if errtext ~= "" then
                fail(_("Stream connection failed: ") .. tostring(errtext):gsub("%s+", " "))
                return
            end
        end

        local f = io.open(tmp, "r")
        if f then
            f:seek("set", size)
            local chunk = f:read("*a")
            f:close()
            if chunk and #chunk > 0 then
                size = size + #chunk
                buffer = buffer .. chunk
                while true do
                    local line, rest = buffer:match("^(.-)\n(.*)$")
                    if not line then break end
                    buffer = rest
                    line = line:gsub("\r$", "")
                    if line ~= "" and line:sub(1, 1) == "{" then
                        local ok_parse, data = pcall(json.decode, line)
                        if ok_parse and data then
                            onData(data)
                        end
                    end
                end
            end
        end

        -- If curl has exited, the stream is over (connection failed before
        -- any data, or the server closed the connection after data flowed).
        -- curlAlive() spawns a subprocess, so only check it ~once per second
        -- (every 5th 0.2s poll) instead of on every poll.
        if not handle.closed and poll_count % 5 == 0 and not curlAlive() then
            if size == 0 then
                fail(_("Stream connection failed."))
            else
                handle.closed = true
                cleanup()
                if onError then onError(_("Stream closed by server.")) end
            end
            return
        end

        if not handle.closed then
            poll_count = poll_count + 1
            UIManager:scheduleIn(0.2, poll)
        end
    end

    handle.close = function()
        if handle.closed then return end
        handle.closed = true
        os.execute('pkill -f "curl.*' .. tmp .. '" 2>/dev/null')
        cleanup()
    end

    UIManager:nextTick(poll)
    return handle
end

return LichessClient