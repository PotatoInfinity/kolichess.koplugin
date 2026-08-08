-- Lichess online chess for KOReader.

local Device = require("device")
local Screen = Device.screen
local Blitbuffer = require("ffi/blitbuffer")
local Dispatcher = require("dispatcher")
local UIManager = require("ui/uimanager")
local Font = require("ui/font")
local Size = require("ui/size")
local Geometry = require("ui/geometry")
local DataStorage = require("datastorage")
local lfs = require("libs/libkoreader-lfs")
local util = require("util")
local _ = require("gettext")

local CenterContainer = require("ui/widget/container/centercontainer")
local FrameContainer = require("ui/widget/container/framecontainer")
local VerticalGroup = require("ui/widget/verticalgroup")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local TitleBarWidget = require("ui/widget/titlebar")
local TextBoxWidget = require("ui/widget/textboxwidget")
local ButtonWidget = require("ui/widget/button")
local ConfirmBox = require("ui/widget/confirmbox")

local Chess = require("chessgame")
local ChessBoard = require("chessboard")
local Lichess = require("lichessclient")
local Lobby = require("lobby")
local Puzzles = require("puzzles")

local BASE_URL = "https://lichess.org"
local BACKGROUND_COLOR = Blitbuffer.COLOR_WHITE

local function getPluginPath()
    local src = debug.getinfo(1, "S").source or ""
    src = src:gsub("^@", "")
    local path = src:match("^(.*[/\\])main%.lua$") or "."
    return path
end

local function normalizePath(path)
    path = (path or ""):gsub("\\", "/")
    return path:gsub("/+", "/")
end

local PLUGIN_PATH = normalizePath(getPluginPath()):gsub("/+$", "")

local TERMINATION_TEXT = {
    mate = _("Checkmate"),
    resign = _("Resignation"),
    timeout = _("Time out"),
    draw = _("Draw"),
    stalemate = _("Stalemate"),
    outoftime = _("Out of time"),
    aborted = _("Game aborted"),
    cheat = _("Game cancelled"),
    variantend = _("Game over"),
    agreement = _("Draw by agreement"),
    repetition = _("Draw by repetition"),
    fiftymove = _("Draw by fifty-move rule"),
}

local Kochess = FrameContainer:extend{
    name = "kolichess",
    background = BACKGROUND_COLOR,
    bordersize = 0,
    padding = 0,
    full_width = Screen:getWidth(),
    full_height = Screen:getHeight(),
    token = nil,
    account = nil,
    game = nil,
    board = nil,
    status_bar = nil,
    info_widget = nil,
    pgn_widget = nil,
    game_id = nil,
    my_color = nil,
    opponent = nil,
    status = "idle",
    seek_handle = nil,
    seek_post_handle = nil,
    challenge_id = nil,
    challenge_watchdog = nil,
    last_seek_opts = nil,
    game_handle = nil,
    game_watchdog = nil,
    game_retry_count = 0,
    game_connected = false,
    last_moves = "",
    pgn_moves = {},
    wtime = 0,
    btime = 0,
    clock_running = false,
    move_pending = false,
    draw_offered = false,
    opponent_draw_offer = false,
    rated = nil,
    speed = nil,
}

-- lifecycle
function Kochess:onKoliChessStart()
    self:showLobby()
    return true
end

function Kochess:addToMainMenu(menu_items)
    menu_items.lichesschess = {
        text = _("Lichess Chess"),
        sorting_hint = "tools",
        callback = function() self:showLobby() end,
        keep_menu_open = false,
    }
end

function Kochess:init()
    self.dimensions = Geometry:new{ w = self.full_width, h = self.full_height }
    self.covers_fullscreen = true
    Dispatcher:registerAction("kolichess", {
        category = "none", event = "KoliChessStart", title = _("Lichess Chess"), general = true,
    })
    self.ui.menu:registerToMainMenu(self)
    self:installIconsIfNeeded()
    self.token = Lichess.readToken(PLUGIN_PATH)
    if self.token then
        Lichess.requestAsync("GET", "/api/account", { token = self.token }, function(ok, account)
            if ok and type(account) == "table" then
                self.account = account
            end
        end)
    end
end

function Kochess:onCloseWidget()
    self:closeStreams()
    self.clock_running = false
end

function Kochess:closeStreams()
    if self.challenge_watchdog then
        self.challenge_watchdog:cancel()
        self.challenge_watchdog = nil
    end
    if self.seek_handle then
        self.seek_handle:close()
        self.seek_handle = nil
    end
    if self.seek_post_handle then
        self.seek_post_handle:close()
        self.seek_post_handle = nil
    end
    if self.game_handle then
        self.game_handle:close()
        self.game_handle = nil
    end
    if self.game_watchdog then
        self.game_watchdog:cancel()
        self.game_watchdog = nil
    end
    self.game_connected = false
end

function Kochess:handleEvent(event)
    if event.handler == "onKoliChessStart" then
        return self:showLobby()
    end
    return FrameContainer.handleEvent(self, event)
end

-- lobby / puzzle
function Kochess:showLobby()
    if UIManager.isWidgetShown and UIManager:isWidgetShown(self) then
        UIManager:close(self, "full")
    end
    self:closeStreams()
    self.clock_running = false
    self.status = "idle"
    local lobby = Lobby:new{
        parent = self,
        onStart = function(opts) self:startSeek(opts) end,
        onBot = function(opts) self:startBotGame(opts) end,
        onPuzzles = function() self:openPuzzles() end,
        onExit = function() self:onExitPlugin() end,
    }
    lobby:show()
end

function Kochess:onExitPlugin()
    self:closeStreams()
    self.clock_running = false
    self.status = "idle"
    UIManager:close(self, "full")
end
function Kochess:openPuzzles()
    if UIManager.isWidgetShown and UIManager:isWidgetShown(self) then
        UIManager:close(self, "full")
    end
    self:closeStreams()
    self.clock_running = false
    UIManager:show(Puzzles:new{ token = self.token, parent = self })
end

-- seek
function Kochess:startSeek(opts)
    self.rated = opts.rated
    self.speed = opts.speed or "blitz"
    self.wtime = opts.minutes * 60
    self.btime = opts.minutes * 60
    self.game_id = nil
    self.last_seek_opts = opts
    self.status = "seeking"
    self:buildGameLayout()
    UIManager:show(self)
    self.status_bar:setTitle(_("Seeking game..."))
    self.status_bar:setSubTitle(_("Looking for an opponent"))
    self:setInfoString(_("Looking for an opponent..."))

    local token = self.token
    -- Lichess API docs: /api/board/seek is a streaming endpoint. The POST
    -- body carries the form params; the connection must stay open to keep
    -- the seek active (closing it cancels the seek). The response sends no
    -- JSON on success - the event stream delivers the gameStart event.
    local form = {}
    for k, v in pairs({
        rated = opts.rated and "true" or "false",
        time = tostring(opts.minutes),
        increment = tostring(opts.increment),
        color = opts.color,
        variant = "standard",
    }) do
        form[#form + 1] = k .. "=" .. tostring(v)
    end
    local body = table.concat(form, "&")
    self.retry_count = 0
    -- Docs: open the event stream FIRST, then the seek stream, so a
    -- gameStart event is not missed if the seek is accepted immediately.
    UIManager:nextTick(function()
        if self.status ~= "seeking" then return end
        self.seek_handle = Lichess.openStream(
            BASE_URL .. "/api/stream/event",
            token,
            function(data) self:onEvent(data) end,
            function(err) self:onStreamError("event", err) end
        )
        if self.status ~= "seeking" then return end
        self.seek_post_handle = Lichess.openStream(
            BASE_URL .. "/api/board/seek",
            token,
            function(data)
                -- The seek stream sends no data on success; a JSON error
                -- object means the seek was rejected (e.g. invalid params).
                if data and data.error then self:onSeekError(data.error) end
            end,
            function() self:onSeekStreamClosed() end,
            { method = "POST", body = body }
        )
    end)
end

-- bot play
local STOCKFISH_BOT = "stockfish"

function Kochess:startBotGame(opts)
    self.rated = opts.rated
    self.speed = opts.speed or "blitz"
    self.wtime = opts.minutes * 60
    self.btime = opts.minutes * 60
    self.game_id = nil
    self.challenge_id = nil
    self.status = "seeking"
    self:buildGameLayout()
    UIManager:show(self)
    self.status_bar:setTitle(_("Challenging Stockfish..."))
    self.status_bar:setSubTitle(_("Waiting for the bot to accept"))
    self:setInfoString(_("Challenging Stockfish..."))

    local token = self.token
    -- The challenge API takes the clock in seconds via form params. Bots
    -- with bot:play enabled auto-accept; the gameStart event then arrives
    -- on the event stream (game id == challenge id).
    local form = {
        "rated=" .. (opts.rated and "true" or "false"),
        "clock.limit=" .. tostring(opts.minutes * 60),
        "clock.increment=" .. tostring(opts.increment),
        "color=" .. tostring(opts.color),
        "variant=standard",
    }
    local body = table.concat(form, "&")
    self.retry_count = 0
    UIManager:nextTick(function()
        if self.status ~= "seeking" then return end
        self.seek_handle = Lichess.openStream(
            BASE_URL .. "/api/stream/event",
            token,
            function(data) self:onEvent(data) end,
            function(err) self:onStreamError("event", err) end
        )
        if self.status ~= "seeking" then return end
        Lichess.requestAsync("POST", "/api/challenge/" .. STOCKFISH_BOT, { token = token, body = body }, function(ok, challenge)
            if self.status ~= "seeking" then return end
            if ok and type(challenge) == "table" and challenge.id then
                self.challenge_id = challenge.id
                -- Defensive timeout: bots usually accept instantly, but if
                -- the bot is offline the 20s challenge would expire quietly
                -- and we would be stuck. Cancel it and report the failure.
                self.challenge_watchdog = UIManager:scheduleIn(30, function()
                    self.challenge_watchdog = nil
                    if self.status == "seeking" and not self.game_id and self.challenge_id then
                        Lichess.requestAsync("POST", "/api/challenge/" .. self.challenge_id .. "/cancel", { token = token })
                        self:onSeekError(_("Stockfish did not accept the challenge."))
                    end
                end)
            else
                local err = type(challenge) == "table" and challenge.error or tostring(challenge)
                self:onSeekError(err)
            end
        end)
    end)
end

function Kochess:onSeekError(err)
    if self.status ~= "seeking" then return end
    if self.challenge_watchdog then
        self.challenge_watchdog:cancel()
        self.challenge_watchdog = nil
    end
    if self.seek_handle then
        self.seek_handle:close()
        self.seek_handle = nil
    end
    if self.seek_post_handle then
        self.seek_post_handle:close()
        self.seek_post_handle = nil
    end
    self.status = "idle"
    self:setInfoString(_("Seek failed: ") .. tostring(err))
    self.status_bar:setTitle(_("Seek failed"))
    self.status_bar:setSubTitle("")
    UIManager:setDirty(self, "ui")
end

function Kochess:onSeekStreamClosed()
    -- The seek stream closed. This happens when the seek was accepted (in
    -- which case gameStart follows on the event stream) or when Lichess
    -- expired the seek because no opponent was found. Wait briefly for a
    -- gameStart before reporting the seek as failed.
    if self.status ~= "seeking" then return end
    UIManager:scheduleIn(5, function()
        if self.status ~= "seeking" or self.game_id then return end
        if self.seek_handle then
            self.seek_handle:close()
            self.seek_handle = nil
        end
        if self.seek_post_handle then
            self.seek_post_handle:close()
            self.seek_post_handle = nil
        end
        self.status = "idle"
        self:setInfoString(_("No opponent found. Please try again."))
        self.status_bar:setTitle(_("No opponent found"))
        self.status_bar:setSubTitle("")
        UIManager:setDirty(self, "ui")
        UIManager:show(ConfirmBox:new{
            text = _("No opponent found.\n\nPlay against Stockfish instead?"),
            ok_text = _("Play vs Bot"),
            cancel_text = _("Lobby"),
            ok_callback = function()
                self:startBotGame(self.last_seek_opts)
            end,
            cancel_callback = function()
                self:showLobby()
            end,
        })
    end)
end

function Kochess:onEvent(data)
    if not data then return end
    if data.type == "gameStart" then
        if self.challenge_watchdog then
            self.challenge_watchdog:cancel()
            self.challenge_watchdog = nil
        end
        if self.seek_handle then
            self.seek_handle:close()
            self.seek_handle = nil
        end
        if self.seek_post_handle then
            self.seek_post_handle:close()
            self.seek_post_handle = nil
        end
        local game_id = data.game and data.game.id
        if game_id then
            self.game_id = game_id
            self:openGameStream(game_id)
        end
    end
end

function Kochess:openGameStream(game_id)
    if self.game_handle then self.game_handle:close() end
    self.game_retry_count = 0
    self.game_connected = false
    self.game_id = game_id
    self:setInfoString(_("Game found - connecting..."))
    self:connectGameStream(game_id)
    self:armGameWatchdog(game_id)
end

function Kochess:connectGameStream(game_id)
    self.game_handle = Lichess.openStream(
        BASE_URL .. "/api/board/game/stream/" .. game_id,
        self.token,
        function(data) self:onGameEvent(data) end,
        function(err) self:onStreamError("game", err) end
    )
end

function Kochess:armGameWatchdog(game_id)
    if self.game_watchdog then
        self.game_watchdog:cancel()
        self.game_watchdog = nil
    end
    -- Lichess aborts games when the board client does not connect in time
    -- (about 30s). On slow connections the TLS handshake alone can take
    -- 10-20s, so use a generous window. Crucially, never kill an attempt
    -- that is still alive: a slow-but-connecting stream must be allowed to
    -- finish. Only reconnect when the current attempt has actually failed
    -- (closed), otherwise simply keep waiting.
    self.game_watchdog = UIManager:scheduleIn(15, function()
        self.game_watchdog = nil
        if self.status == "seeking" and self.game_id == game_id and not self.game_connected then
            if self.game_handle and not self.game_handle.closed then
                -- Attempt still connecting/streaming: keep waiting.
                self:armGameWatchdog(game_id)
            else
                self:retryGameStream(game_id)
            end
        end
    end)
end

function Kochess:retryGameStream(game_id)
    if self.status ~= "seeking" or self.game_id ~= game_id then return end
    self.game_retry_count = (self.game_retry_count or 0) + 1
    if self.game_retry_count > 4 then
        self:setInfoString(_("Cannot connect to the game. It may have been aborted."))
        return
    end
    if self.game_handle then
        self.game_handle:close()
        self.game_handle = nil
    end
    self:setInfoString(_("Game found - reconnecting..."))
    self:connectGameStream(game_id)
    self:armGameWatchdog(game_id)
end

function Kochess:onStreamError(kind, err)
    -- err may be nil on a clean server-close (LuaSocket fallback transport).
    if kind == "event" and self.status == "seeking" and not self.game_id then
        self.retry_count = (self.retry_count or 0) + 1
        if self.retry_count > 3 then
            self:setInfoString(_("Cannot connect to lichess. Please try again."))
            return
        end
        self:setInfoString(_("Event stream error - retrying..."))
        UIManager:scheduleIn(3, function()
            if self.status == "seeking" and not self.game_id then
                self.seek_handle = Lichess.openStream(
                    BASE_URL .. "/api/stream/event",
                    self.token,
                    function(data) self:onEvent(data) end,
                    function(e2) self:onStreamError("event", e2) end
                )
            end
        end)
    elseif kind == "game" then
        if self.status == "started" and self.game_id then
            -- Game stream dropped mid-game; reconnect.
            self.game_retry_count = (self.game_retry_count or 0) + 1
            if self.game_retry_count > 4 then
                self:setInfoString(_("Connection lost to lichess."))
                return
            end
            self:setInfoString(_("Connection lost - reconnecting..."))
            if self.game_handle then
                self.game_handle:close()
                self.game_handle = nil
            end
            self:connectGameStream(self.game_id)
        else
            -- Game stream connection failed before the game started;
            -- reconnect to avoid the game being aborted because we never
            -- saw gameFull.
            self:retryGameStream(self.game_id)
        end
    else
        self:setInfoString(_("Game stream error: ") .. tostring(err))
    end
end

-- game events
function Kochess:onGameEvent(data)
    if not data then return end
    if data.type == "gameFull" then
        self:onGameFull(data)
    elseif data.type == "gameState" then
        self:onGameState(data)
    else
        local e = data.error
        if e then
            -- Terminal stream error (e.g. game not found): stop retrying.
            if self.game_watchdog then
                self.game_watchdog:cancel()
                self.game_watchdog = nil
            end
            self:setInfoString(_("Stream error: ") .. tostring(e))
        end
    end
end

function Kochess:onGameFull(data)
    self.status = "started"
    self.game_connected = true
    if self.game_watchdog then
        self.game_watchdog:cancel()
        self.game_watchdog = nil
    end
    self:initGame(data)
    self:onGameState(data.state or {})
    self:startClockTicker()
end

function Kochess:initGame(data)
    self.game = Chess:new()
    self.game.set_human(Chess.WHITE, true)
    self.game.set_human(Chess.BLACK, true)

    local account_id = self.account and self.account.id

    -- The Board API sends gameFull with top-level white/black player objects:
    --   { "white": { "id": "bobby", "name": "Bobby", "rating": 1751 }, ... }
    -- (no "players" array, no nested "user"). The bot API / other formats may
    -- use players = { { color, user = { id, username } } }, so support both.
    local function playerFor(data, color)
        if type(data) ~= "table" then return nil end
        -- Top-level white/black (Board API)
        local p = data[color]
        if type(p) == "table" then return p end
        -- players.white / players.black object form
        if type(data.players) == "table" and type(data.players[color]) == "table" then
            return data.players[color]
        end
        -- players = { { color = "white", ... }, ... } array form
        if type(data.players) == "table" then
            for _, pl in ipairs(data.players) do
                if pl and pl.color == color then return pl end
            end
        end
        return nil
    end

    local function playerId(p)
        if not p then return nil end
        if p.user and p.user.id then return p.user.id end
        return p.id or nil
    end

    local function playerName(p)
        if not p then return nil end
        if p.user then return p.user.username or p.user.name end
        return p.username or p.name or nil
    end

    local white_player = playerFor(data, "white")
    local black_player = playerFor(data, "black")
    local white_id = playerId(white_player)
    local black_id = playerId(black_player)
    if account_id and white_id == account_id then
        self.my_color = Chess.WHITE
    elseif account_id and black_id == account_id then
        self.my_color = Chess.BLACK
    elseif account_id == nil then
        -- Account unavailable: if exactly one side has a user id, that is us.
        if white_id and not black_id then
            self.my_color = Chess.BLACK
        elseif black_id and not white_id then
            self.my_color = Chess.WHITE
        else
            self.my_color = Chess.WHITE
        end
    else
        self.my_color = Chess.WHITE
    end

    local my_color_str = (self.my_color == Chess.WHITE) and "white" or "black"
    local opp_color_str = (self.my_color == Chess.WHITE) and "black" or "white"
    local me = playerFor(data, my_color_str)
    local opp = playerFor(data, opp_color_str)
    self.my_user = me or nil
    self.opponent = {
        name = playerName(opp) or _("Anonymous"),
        rating = (opp and opp.rating) or nil,
    }

    self.last_moves = ""
    self.pgn_moves = {}
    self.draw_offered = false
    self.opponent_draw_offer = false
    self.move_pending = false

    self.board.game = self.game
    self.board.enabled = false
    self.board:setFlipped(self.my_color == Chess.BLACK)
    self.board:updateBoard()

    if self.opponent then
        self.status_bar:setSubTitle(string.format(
            "%s (%s)  ||  %s (%s)",
            self:myName(), self:ratingText(self:myRating()),
            self.opponent.name, self:ratingText(self.opponent.rating)
        ))
    end
end

function Kochess:onGameState(state)
    if not state then return end
    if self.status == "over" then return end
    if state.moves and state.moves ~= "" then
        self:syncMoves(state.moves)
    end
    if state.wtime then self.wtime = state.wtime / 1000 end
    if state.btime then self.btime = state.btime / 1000 end
    self:updateClockTitle()

    local opp_flag = (self.my_color == Chess.WHITE) and state.bdraw or state.wdraw
    if opp_flag and not self.opponent_draw_offer and not self.draw_offered then
        self.opponent_draw_offer = true
        self:showDrawOfferDialog()
    elseif not opp_flag then
        self.opponent_draw_offer = false
    end

    if state.status and state.status ~= "started" and state.status ~= "created" then
        self:handleGameOver(state)
        return
    end

    self:updateBoardEnabled()
end

function Kochess:applyUciMove(uci)
    local m = self.game.move{
        from = uci:sub(1, 2),
        to = uci:sub(3, 4),
        promotion = uci:match("[qrbn]$") and uci:sub(5, 5) or nil,
    }
    if m and m.san then
        table.insert(self.pgn_moves, m.san)
    end
    return m
end

function Kochess:syncMoves(moves_uci)
    if moves_uci == self.last_moves then return end
    local known = self.last_moves
    local new_part = moves_uci
    if known ~= "" and moves_uci:sub(1, #known) == known then
        -- Only the tail is new: apply incrementally (fast).
        new_part = moves_uci:sub(#known + 1):gsub("^%s+", "")
    else
        -- First sync or divergence: rebuild from scratch.
        self.pgn_moves = {}
        self.game.reset()
    end
    for uci in new_part:gmatch("[a-h][1-8][a-h][1-8][qrbn]?") do
        self:applyUciMove(uci)
    end
    self.last_moves = moves_uci
    self.board:updateBoard()
    self:updatePgnLog()
end

function Kochess:isMyTurn()
    if not self.game then return false end
    if self.status ~= "started" then return false end
    if self.move_pending then return false end
    local turn = self.game.turn()
    return (self.my_color == Chess.WHITE and turn == "w")
        or (self.my_color == Chess.BLACK and turn == "b")
end

function Kochess:updateBoardEnabled()
    if not self.board then return end
    self.board.enabled = self.status == "started" and self:isMyTurn()
end

-- moves
function Kochess:onMoveExecuted(move)
    if not self:isMyTurn() then return end
    if not self.game_id then return end

    local uci = move.from .. move.to .. (move.promotion or "")
    self.move_pending = true
    self:updateBoardEnabled()

    local token = self.token
    local game_id = self.game_id
    Lichess.requestAsync("POST", "/api/board/game/" .. game_id .. "/move/" .. uci, { token = token }, function(ok, body, status)
        self.move_pending = false
        if not ok then
            self:setInfoString(_("Move failed: ") .. tostring(body or status))
        end
        self:updateBoardEnabled()
    end)
end

-- resign / draw
function Kochess:onResign()
    if self.status ~= "started" then return end
    UIManager:show(ConfirmBox:new{
        text = _("Resign the game?"),
        ok_text = _("Resign"),
        ok_callback = function()
            local game_id = self.game_id
            local token = self.token
            Lichess.requestAsync("POST", "/api/board/game/" .. game_id .. "/resign", { token = token })
        end,
    })
end

function Kochess:onOfferDraw()
    if self.status ~= "started" then return end
    if self.draw_offered then return end
    self.draw_offered = true
    local game_id = self.game_id
    local token = self.token
    Lichess.requestAsync("POST", "/api/board/game/" .. game_id .. "/draw/yes", { token = token })
    self:setInfoString(_("Draw offered - waiting..."))
end

function Kochess:showDrawOfferDialog()
    UIManager:show(ConfirmBox:new{
        text = _("Opponent offers a draw. Accept?"),
        ok_text = _("Accept"),
        cancel_text = _("Decline"),
        ok_callback = function()
            self.opponent_draw_offer = false
            local game_id = self.game_id
            local token = self.token
            Lichess.requestAsync("POST", "/api/board/game/" .. game_id .. "/draw/yes", { token = token })
        end,
        cancel_callback = function()
            self.opponent_draw_offer = false
            local game_id = self.game_id
            local token = self.token
            Lichess.requestAsync("POST", "/api/board/game/" .. game_id .. "/draw/no", { token = token })
        end,
    })
end

-- end / clock / info
function Kochess:handleGameOver(state)
    self.status = "over"
    self.clock_running = false
    if self.game_watchdog then
        self.game_watchdog:cancel()
        self.game_watchdog = nil
    end
    self:updateBoardEnabled()
    self:syncMoves(state.moves or self.last_moves)

    local winner = state.winner
    -- state.winner is "white"/"black" (full color name), while myColorStr()
    -- returns "w"/"b" - compare against the Chess color constants instead.
    local winner_color = (winner == "white") and Chess.WHITE
        or (winner == "black") and Chess.BLACK or nil
    local me_won = winner_color and winner_color == self.my_color
    local reason = TERMINATION_TEXT[state.status] or state.status
    local text
    if winner then
        if me_won then
            text = _("You win!") .. " (" .. reason .. ")"
        else
            text = _("You lost.") .. " (" .. reason .. ")"
        end
    else
        text = _("Draw.") .. " (" .. reason .. ")"
    end
    self:setInfoString(text)
    self:updateClockTitle()

    UIManager:nextTick(function()
        UIManager:show(ConfirmBox:new{
            text = text .. "\n\n" .. _("Back to lobby?"),
            ok_text = _("Lobby"),
            cancel_text = nil,
            ok_callback = function()
                self:showLobby()
            end,
        })
    end)
end

function Kochess:myName()
    if self.account and self.account.username then
        return self.account.username
    end
    if self.my_user then
        if self.my_user.user then
            return self.my_user.user.username or self.my_user.user.name
        end
        return self.my_user.username or self.my_user.name
    end
    return _("Me")
end

function Kochess:myRating()
    if not self.speed then return nil end
    if self.account and self.account.perfs and self.account.perfs[self.speed] then
        local r = self.account.perfs[self.speed].rating
        if r then return r end
    end
    return nil
end

function Kochess:ratingText(r)
    if not r then return "?" end
    return tostring(r)
end

function Kochess:startClockTicker()
    if self.clock_running then return end
    self.clock_running = true
    local last = os.time()
    local function tick()
        if not self.clock_running then return end
        local now = os.time()
        local dt = now - last
        last = now
        if self.status == "started" and self.game then
            local turn = self.game.turn()
            if turn == "w" then
                self.wtime = math.max(0, self.wtime - dt)
            else
                self.btime = math.max(0, self.btime - dt)
            end
            self:updateClockTitle()
        end
        UIManager:scheduleIn(1, tick)
    end
    UIManager:scheduleIn(1, tick)
end

function Kochess:updateClockTitle()
    if not self.status_bar then return end
    local wt = self:fmtClock(self.wtime)
    local bt = self:fmtClock(self.btime)
    local mid = (self.status == "started") and (self:isMyTurn() and " < " or " > ") or " = "
    self.status_bar:setTitle(string.format("%s %s %s", wt, mid, bt))
    UIManager:setDirty(self.status_bar, "ui")
end

function Kochess:fmtClock(secs)
    secs = math.floor(math.max(0, secs or 0))
    local h = math.floor(secs / 3600)
    local m = math.floor((secs % 3600) / 60)
    local s = secs % 60
    if h > 0 then
        return string.format("%d:%02d:%02d", h, m, s)
    end
    return string.format("%02d:%02d", m, s)
end

function Kochess:setInfoString(text)
    if self.info_widget then
        self.info_widget:setText(text or "")
    end
    UIManager:setDirty(self, "ui")
end

function Kochess:updatePgnLog()
    if not self.pgn_widget then return end
    -- Build from cached SANs (appended during sync) - no expensive history()
    -- rebuild / SAN regeneration on every move.
    local txt = ""
    for i, m in ipairs(self.pgn_moves or {}) do
        if i % 2 == 1 then txt = txt .. " " .. (math.floor(i / 2) + 1) .. "." end
        txt = txt .. " " .. m
    end
    self.pgn_widget:setText(txt)
    if self.pgn_widget.scrollToBottom then
        self.pgn_widget:scrollToBottom()
    end
end

-- layout
function Kochess:buildGameLayout()
    local pad = Screen:scaleBySize(8)
    local line_h = Screen:scaleBySize(14) + 4
    local toolbar_btn_h = Screen:scaleBySize(34)
    local log_border = Screen:scaleBySize(1)
    local status_h = Screen:scaleBySize(40)
    local BOARD_SIZE = 8
    local board_pad = Screen:scaleBySize(8)
    local available_h = self.full_height - status_h - toolbar_btn_h - line_h * 2 - board_pad * 4
    local usable_w = self.full_width - 2 * board_pad
    local cell = math.floor(math.min(usable_w, available_h - board_pad) / BOARD_SIZE)
    local board_h = cell * BOARD_SIZE + board_pad

    self.status_bar = TitleBarWidget:new{
        fullscreen = true,
        title = _("Lichess"),
        subtitle = _("Connecting..."),
    }

    self.board = ChessBoard:new{
        game = self.game or Chess:new(),
        width = self.full_width,
        height = board_h,
        moveCallback = function(move) self:onMoveExecuted(move) end,
        onPromotionNeeded = function(f, t, c) self:openPromotionDialog(f, t, c) end,
        flipped = false,
        enabled = false,
        learning_mode = false,
        show_selected = true,
    }

    self.info_widget = TextBoxWidget:new{
        text = "",
        face = Font:getFace("smallinfofont"),
        width = self.full_width - 2 * pad,
        height = line_h,
    }

    self.pgn_widget = TextBoxWidget:new{
        text = "",
        face = Font:getFace("smallinfofont"),
        width = self.full_width - 2 * pad,
        height = line_h,
    }

    local btn_w = math.floor((self.full_width - 2 * pad) / 4)
    local resign_btn = ButtonWidget:new{
        text = _("Resign"), width = btn_w, height = toolbar_btn_h,
        padding = 0, margin = 0, bordersize = 0,
        callback = function() self:onResign() end,
    }
    local draw_btn = ButtonWidget:new{
        text = _("Draw"), width = btn_w, height = toolbar_btn_h,
        padding = 0, margin = 0, bordersize = 0,
        callback = function() self:onOfferDraw() end,
    }
    local lobby_btn = ButtonWidget:new{
        text = _("Lobby"), width = btn_w, height = toolbar_btn_h,
        padding = 0, margin = 0, bordersize = 0,
        callback = function() self:onExitGame() end,
    }
    local exit_btn = ButtonWidget:new{
        text = _("Exit"), width = btn_w, height = toolbar_btn_h,
        padding = 0, margin = 0, bordersize = 0,
        callback = function() self:onExitGame() end,
    }
    local toolbar = HorizontalGroup:new{ resign_btn, draw_btn, lobby_btn, exit_btn }

    local log_section = FrameContainer:new{
        background = BACKGROUND_COLOR,
        bordersize = log_border,
        padding = 0,
        padding_left = pad,
        padding_right = pad,
        padding_top = pad,
        padding_bottom = pad,
        width = self.full_width,
        VerticalGroup:new{
            width = self.full_width - 2 * pad,
            self.info_widget,
            self.pgn_widget,
        },
    }

    local main_vgroup = VerticalGroup:new{
        align = "center",
        width = self.full_width,
        height = self.full_height,
        self.board,
        log_section,
        toolbar,
        self.status_bar,
    }
    self[1] = main_vgroup
end

function Kochess:onExitGame()
    if self.status == "idle" or self.status == "over" then
        self:showLobby()
        return
    end
    local text = (self.status == "started")
        and _("Leave the game? It will continue on lichess.")
        or _("Cancel the seek and return to the lobby?")
    UIManager:show(ConfirmBox:new{
        text = text,
        ok_text = _("Leave"),
        ok_callback = function()
            self:showLobby()
        end,
    })
end

function Kochess:openPromotionDialog(f, t, c)
    local icons_p = {
        q = { ["w"] = "kolichess/wQ", ["b"] = "kolichess/bQ" },
        r = { ["w"] = "kolichess/wR", ["b"] = "kolichess/bR" },
        b = { ["w"] = "kolichess/wB", ["b"] = "kolichess/bB" },
        n = { ["w"] = "kolichess/wN", ["b"] = "kolichess/bN" },
    }
    local icon_size = Screen:scaleBySize(60)
    local dialog = require("ui/widget/inputdialog"):new{ title = _("Promote to"), buttons = {} }
    local btns = {}
    for char in pairs(icons_p) do
        table.insert(btns, ButtonWidget:new{
            icon = icons_p[char][c], width = icon_size, icon_width = icon_size, icon_height = icon_size,
            callback = function()
                UIManager:close(dialog)
                self:onMoveExecuted{ from = f, to = t, promotion = char }
            end,
        })
    end
    local content = FrameContainer:new{
        radius = Size.radius.window, bordersize = Size.border.window, background = BACKGROUND_COLOR,
        padding = Size.padding.large,
        VerticalGroup:new{ align = "center", dialog.title_bar,
            HorizontalGroup:new{ spacing = 20, unpack(btns) } },
    }
    dialog.movable = require("ui/widget/container/movablecontainer"):new{ content }
    dialog[1] = CenterContainer:new{ dimen = Screen:getSize(), dialog.movable }
    UIManager:show(dialog)
end


function Kochess:installIconsIfNeeded()
    local data_dir = DataStorage:getDataDir()
    local dest_dir = data_dir .. "/icons/kolichess"
    local src_dir = PLUGIN_PATH .. "/icons"
    if lfs.attributes(src_dir, "mode") ~= "directory" then return end
    util.makePath(dest_dir)
    for entry in lfs.dir(src_dir) do
        if entry:match("%.svg$") then
            local dest_file = dest_dir .. "/" .. entry
            if lfs.attributes(dest_file, "mode") ~= "file" then
                os.execute("cp \"" .. src_dir .. "/" .. entry .. "\" \"" .. dest_file .. "\"")
            end
        end
    end
end

return Kochess

