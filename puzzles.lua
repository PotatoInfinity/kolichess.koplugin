-- Lichess puzzle training screen.
-- Renders as a compact popup floating over the reader (so the book stays
-- visible, and closing only repaints a small region, which makes exiting
-- fast). One puzzle is buffered ahead so "New Puzzle" is instant.
-- Difficulty + topic are selectable via dropdown menus (both are supported
-- by the lichess batch endpoint).

local Device = require("device")
local Screen = Device.screen
local UIManager = require("ui/uimanager")
local Blitbuffer = require("ffi/blitbuffer")
local Size = require("ui/size")
local FrameContainer = require("ui/widget/container/framecontainer")
local CenterContainer = require("ui/widget/container/centercontainer")
local VerticalGroup = require("ui/widget/verticalgroup")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local ButtonWidget = require("ui/widget/button")
local TitleBarWidget = require("ui/widget/titlebar")
local ConfirmBox = require("ui/widget/confirmbox")
local Menu = require("ui/widget/menu")
local _ = require("gettext")

local Chess = require("chessgame")
local Board = require("chessboard")

local BACKGROUND_COLOR = Blitbuffer.COLOR_WHITE

local DIFFICULTIES = { "easiest", "easier", "normal", "harder", "hardest" }
local DIFFICULTY_LABELS = {
    easiest = _("Easiest"),
    easier = _("Easier"),
    normal = _("Normal"),
    harder = _("Harder"),
    hardest = _("Hardest"),
}

-- Curated subset of https://lichess.org/training/themes (the `angle` path
-- parameter of /api/puzzle/batch/{angle}).
local TOPICS = {
    { id = "mix",              label = _("Default") },
    { id = "mateIn1",          label = _("Mate in 1") },
    { id = "mateIn2",          label = _("Mate in 2") },
    { id = "mateIn3",          label = _("Mate in 3") },
    { id = "mateIn4",          label = _("Mate in 4") },
    { id = "mateIn5",          label = _("Mate in 5") },
    { id = "fork",             label = _("Fork") },
    { id = "pin",              label = _("Pin") },
    { id = "skewer",           label = _("Skewer") },
    { id = "discoveredAttack", label = _("Discovered Attack") },
    { id = "deflection",       label = _("Deflection") },
    { id = "attraction",       label = _("Attraction") },
    { id = "sacrifice",        label = _("Sacrifice") },
    { id = "clearance",        label = _("Clearance") },
    { id = "interference",     label = _("Interference") },
    { id = "intermezzo",       label = _("Intermezzo") },
    { id = "quietMove",        label = _("Quiet Move") },
    { id = "xRayAttack",       label = _("X-Ray Attack") },
    { id = "zugzwang",         label = _("Zugzwang") },
    { id = "promotion",        label = _("Promotion") },
    { id = "underPromotion",   label = _("Underpromotion") },
    { id = "hangingPiece",     label = _("Hanging Piece") },
    { id = "trappedPiece",     label = _("Trapped Piece") },
    { id = "doubleCheck",      label = _("Double Check") },
    { id = "castling",         label = _("Castling") },
    { id = "defensiveMove",    label = _("Defensive Move") },
    { id = "backRankMate",     label = _("Back-Rank Mate") },
    { id = "smotheredMate",    label = _("Smothered Mate") },
    { id = "endgame",          label = _("Endgame") },
    { id = "middlegame",       label = _("Middlegame") },
    { id = "opening",          label = _("Opening") },
    { id = "queensideAttack",  label = _("Queenside Attack") },
    { id = "kingsideAttack",   label = _("Kingside Attack") },
    { id = "crushing",         label = _("Crushing") },
    { id = "advancedPawn",     label = _("Advanced Pawn") },
    { id = "exposedKing",      label = _("Exposed King") },
}

local PuzzleScreen = FrameContainer:extend{
    name = "lichess_puzzle",
    background = BACKGROUND_COLOR,
    bordersize = 0,
    padding = 0,
    token = nil,
    game = nil,
    board = nil,
    status_bar = nil,
    info_text = "",
    puzzle = nil,
    solution = {},
    solution_idx = 0,
    my_turn = true,
    my_color = nil,
    initial_pgn = "",
    initial_ply = 0,
    answered = false,
    -- Puzzle scope (lichess API supports both).
    difficulty = "normal",
    topic = "mix",
    -- Queue of ready-to-play puzzle entries (fetched in batches of 2).
    queue = {},
    _handles = {},
    _fetching = nil,
    _need_puzzle = false,
    _closed = false,
}

function PuzzleScreen:init()
    self.full_width = Screen:getWidth()
    self.full_height = Screen:getHeight()
    self:setInfo(_("Loading puzzle..."))
    self:buildLayout()
    self._need_puzzle = true
    self:prefetchPuzzles()
end

function PuzzleScreen:setInfo(text)
    text = text or ""
    if text == self.info_text then return end
    self.info_text = text
    if self.status_bar then
        self.status_bar:setSubTitle(self.info_text)
    end
    UIManager:setDirty(self, "ui")
end

---------------------------------------------------------------------------
-- Puzzle fetching (buffered one ahead)
---------------------------------------------------------------------------

-- Fetches enough puzzles to keep the queue at 2 entries. Entries have the
-- same {game, puzzle} shape as /api/puzzle/next. The batch endpoint returns
-- a fresh random sample on every call and is cheaper for logged-in users.
function PuzzleScreen:prefetchPuzzles()
    if self._closed or self._fetching then return end
    local need = 2 - #self.queue
    if need <= 0 then return end
    self._fetching = true
    local LichessClient = require("lichessclient")
    local angle = self.topic or "mix"
    local query = { nb = tostring(need) }
    if self.difficulty and self.difficulty ~= "" then
        query.difficulty = self.difficulty
    end
    local opts = { query = query }
    if self.token then
        opts.token = self.token
    end
    local handle = LichessClient.requestAsync("GET", "/api/puzzle/batch/" .. angle, opts, function(ok, data)
        -- Forget this finished handle (keeps _handles short over a long session).
        local alive = {}
        for _, h in ipairs(self._handles) do
            if not h.closed then
                alive[#alive + 1] = h
            end
        end
        self._handles = alive
        if self._closed then return end
        self._fetching = nil
        if not ok or type(data) ~= "table" or not data.puzzles or #data.puzzles == 0 then
            self:setInfo(_("Could not fetch a puzzle. Check network/token."))
            return
        end
        for _, entry in ipairs(data.puzzles) do
            if entry and entry.game and entry.puzzle
                and entry.puzzle.solution and #entry.puzzle.solution > 0 then
                self.queue[#self.queue + 1] = entry
            end
        end
        -- If a puzzle was requested (first load / New Puzzle / settings
        -- change), reveal it right away; otherwise leave it buffered.
        if self._need_puzzle and #self.queue > 0 then
            self:initNextPuzzle()
        end
    end)
    table.insert(self._handles, handle)
end

-- Starts the next puzzle immediately if one is buffered; otherwise shows
-- "Loading..." and waits for the in-flight fetch (prefetchPuzzles handles it).
function PuzzleScreen:initNextPuzzle()
    local entry = table.remove(self.queue, 1)
    if not entry then
        self:setInfo(_("Loading puzzle..."))
        self:prefetchPuzzles()
        return
    end
    self._need_puzzle = false
    self.puzzle = entry
    self.solution = entry.puzzle.solution or {}
    self.initial_pgn = entry.game.pgn or ""
    self.initial_ply = tonumber(entry.puzzle.initialPly) or 0
    self:initPuzzle()
    self:prefetchPuzzles() -- buffer one ahead again
end

function PuzzleScreen:cancelRequests()
    for _, h in ipairs(self._handles) do
        h:cancel()
    end
    self._handles = {}
    self._fetching = nil
end

---------------------------------------------------------------------------
-- Puzzle scope: difficulty & topic dropdowns
---------------------------------------------------------------------------

-- KOReader's Menu has no checkmark rendering; mark the current entry inline.
local function marked(label, is_current)
    if is_current then
        return "✓  " .. label
    end
    return "   " .. label
end

function PuzzleScreen:showDropdown(title, items)
    local row_h = Screen:scaleBySize(58)
    local header = Screen:scaleBySize(52)
    local width = math.min(math.floor(self.full_width * 0.72), Screen:scaleBySize(500))
    local height = math.min(#items * row_h + header, math.floor(self.full_height * 0.9))
    local menu = Menu:new{
        title = title,
        item_table = items,
        width = width,
        height = height,
        onMenuSelect = function(menu_self, item)
            UIManager:close(menu)
            if item.action then item.action() end
        end,
    }
    UIManager:show(menu)
end

function PuzzleScreen:openDifficultyMenu()
    local items = {}
    for _, d in ipairs(DIFFICULTIES) do
        items[#items + 1] = {
            text = marked(DIFFICULTY_LABELS[d], d == self.difficulty),
            action = function() self:setDifficulty(d) end,
        }
    end
    self:showDropdown(_("Difficulty"), items)
end

function PuzzleScreen:setDifficulty(value)
    self.difficulty = value
    if self.diff_btn then
        self.diff_btn:setText(_("Difficulty: ") .. DIFFICULTY_LABELS[value])
    end
    self:changeSettings()
end

function PuzzleScreen:openTopicMenu()
    local items = {}
    for _, t in ipairs(TOPICS) do
        items[#items + 1] = {
            text = marked(t.label, t.id == self.topic),
            action = function() self:setTopic(t.id) end,
        }
    end
    self:showDropdown(_("Topic"), items)
end

function PuzzleScreen:setTopic(value)
    self.topic = value
    local label = _("Default")
    for _, t in ipairs(TOPICS) do
        if t.id == value then
            label = t.label
            break
        end
    end
    if self.topic_btn then
        self.topic_btn:setText(_("Topic: ") .. label)
    end
    self:changeSettings()
end

-- Applies a new scope: drop the buffered puzzles and any in-flight request,
-- then load a fresh puzzle with the new parameters.
function PuzzleScreen:changeSettings()
    self:cancelRequests()
    self.queue = {}
    self._need_puzzle = true
    if self.board then
        self.board.enabled = false
    end
    self:setInfo(_("Loading puzzle..."))
    self:prefetchPuzzles()
end

---------------------------------------------------------------------------
-- Board setup
---------------------------------------------------------------------------

function PuzzleScreen:buildGameFromPgn()
    local game = Chess:new()
    if not game.load_pgn(self.initial_pgn) then
        return nil
    end
    -- The lichess puzzle API's game.pgn ends exactly at the puzzle position
    -- (initialPly is metadata). The final PGN position is the puzzle start,
    -- so no further cutting is needed.
    self.initial_fen = game.fen()
    return game
end

function PuzzleScreen:buildGameFromFen()
    local game = Chess:new()
    if not game.load(self.initial_fen) then
        return nil
    end
    return game
end

function PuzzleScreen:initPuzzle()
    self.game = self:buildGameFromPgn()
    if not self.game then
        self:setInfo(_("Could not build the puzzle position."))
        return
    end
    self.game.set_human(Chess.WHITE, true)
    self.game.set_human(Chess.BLACK, true)

    -- The player always plays the side to move in the puzzle: that is the
    -- side to move at the final PGN position (authoritative).
    local fen_turn = self.initial_fen:match("^%S+%s+(%S)")
    if fen_turn == "b" or fen_turn == "w" then
        self.my_color = (fen_turn == "b") and Chess.BLACK or Chess.WHITE
    else
        -- Fallback: initialPly odd -> White to move; even -> Black to move.
        self.my_color = (self.initial_ply % 2 == 1) and Chess.WHITE or Chess.BLACK
    end
    self.solution_idx = 0
    self.my_turn = true
    self.answered = false

    self.board.game = self.game
    self.board.enabled = true
    self.board:setFlipped(self.my_color == Chess.BLACK)
    self.board:updateBoard()
    self:setInfo(_("Solve the puzzle. Your move:"))
end

function PuzzleScreen:newPuzzle()
    self._need_puzzle = true
    if self.board then
        self.board.enabled = false
    end
    self:initNextPuzzle()
end

function PuzzleScreen:restartPuzzle()
    if not self.game then return end
    -- Rebuild from the cached FEN (fast) instead of re-parsing the full PGN.
    self.game = (self.initial_fen and self:buildGameFromFen()) or self:buildGameFromPgn()
    if not self.game then
        self:setInfo(_("Could not rebuild the puzzle position."))
        return
    end
    self.game.set_human(Chess.WHITE, true)
    self.game.set_human(Chess.BLACK, true)
    self.solution_idx = 0
    self.my_turn = true
    self.answered = false
    self.board.game = self.game
    self.board.enabled = true
    self.board:setFlipped(self.my_color == Chess.BLACK)
    self.board:updateBoard()
    self:setInfo(_("Solve the puzzle. Your move:"))
end

function PuzzleScreen:showAnswer()
    if not self.game or self.answered then return end
    self.answered = true
    self.my_turn = false
    self.board.enabled = false
    -- Play all remaining solution moves and show them as SAN.
    local san_moves = {}
    while self.solution_idx < #self.solution do
        self.solution_idx = self.solution_idx + 1
        local m = self:applyUci(self.solution[self.solution_idx])
        if m and m.san then
            san_moves[#san_moves + 1] = m.san
        end
    end
    if #san_moves > 0 then
        self:setInfo(_("Solution: ") .. table.concat(san_moves, " "))
    else
        self:setInfo(_("Puzzle solved!"))
    end
end

---------------------------------------------------------------------------
-- Layout
---------------------------------------------------------------------------

function PuzzleScreen:buildLayout()
    local pad = Size.padding.large
    -- The popup floats over the reader; only its region is repainted on
    -- updates and on close, so exiting back to the book is instant.
    local popup_w = math.floor(self.full_width * 0.92)

    -- Fixed chrome: title bar + info line + two button rows + spacing.
    local chrome_h = Screen:scaleBySize(64)  -- title bar
        + Screen:scaleBySize(40)             -- info line
        + 2 * Screen:scaleBySize(36)         -- settings row + toolbar
        + Screen:scaleBySize(28)             -- row spacing
    -- Square board sized to fit the popup while staying readable.
    local board_size = math.min(
        popup_w - 2 * pad,
        math.floor(self.full_height * 0.62)
    )
    local popup_h = math.min(chrome_h + board_size, math.floor(self.full_height * 0.97))
    board_size = math.min(board_size, popup_h - chrome_h)

    self.status_bar = TitleBarWidget:new{
        fullscreen = false,
        title = _("Lichess Puzzles"),
        subtitle = self.info_text,
        close_callback = function() self:onExit() end,
    }

    self.board = Board:new{
        game = Chess:new(),
        width = board_size,
        height = board_size,
        moveCallback = function(move) self:onMove(move) end,
        onPromotionNeeded = function(f, t, c) self:openPromotionDialog(f, t, c) end,
        flipped = false,
        learning_mode = false,
        show_selected = true,
    }

    local btn_h = Screen:scaleBySize(36)
    local inner_w = popup_w - 2 * pad
    local half = math.floor(inner_w / 2)

    self.diff_btn = ButtonWidget:new{
        text = _("Difficulty: ") .. DIFFICULTY_LABELS[self.difficulty],
        width = half, height = btn_h, padding = 0, border = 0,
        callback = function() self:openDifficultyMenu() end,
    }
    self.topic_btn = ButtonWidget:new{
        text = _("Topic: Default"),
        width = half, height = btn_h, padding = 0, border = 0,
        callback = function() self:openTopicMenu() end,
    }
    local settings_row = HorizontalGroup:new{ self.diff_btn, self.topic_btn }

    local big = math.floor(inner_w / 4)
    local toolbar = HorizontalGroup:new{
        ButtonWidget:new{ text = _("New Puzzle"), width = big, height = btn_h, padding = 0, border = 0, callback = function() self:newPuzzle() end },
        ButtonWidget:new{ text = _("Restart"), width = big, height = btn_h, padding = 0, border = 0, callback = function() self:restartPuzzle() end },
        ButtonWidget:new{ text = _("Show Answer"), width = big, height = btn_h, padding = 0, border = 0, callback = function() self:showAnswer() end },
        ButtonWidget:new{ text = _("Exit"), width = big, height = btn_h, padding = 0, border = 0, callback = function() self:onExit() end },
    }

    local vgroup = VerticalGroup:new{
        align = "center",
        width = inner_w,
        spacing = Size.padding.small,
        self.status_bar,
        self.board,
        settings_row,
        toolbar,
    }

    local popup = FrameContainer:new{
        bordersize = Screen:scaleBySize(1),
        border_color = Blitbuffer.COLOR_BLACK,
        background = BACKGROUND_COLOR,
        padding = pad,
        vgroup,
    }
    self._popup = popup
    self[1] = CenterContainer:new{ dimen = Screen:getSize(), popup }
end

function PuzzleScreen:onExit()
    UIManager:show(ConfirmBox:new{
        text = _("Exit Lichess Puzzles?"),
        ok_text = _("Exit"),
        ok_callback = function()
            -- The puzzle popup covers the full screen; without an explicit
            -- refresh the e-ink display keeps showing the stale puzzle until
            -- the next input, making it look like a second tap is needed.
            UIManager:close(self, "ui")
        end,
    })
end

---------------------------------------------------------------------------
-- Solving
---------------------------------------------------------------------------

function PuzzleScreen:uciFromMove(from, to, promotion)
    return from .. to .. (promotion or "")
end

function PuzzleScreen:applyUci(uci)
    if not uci or #uci < 4 then return end
    local m = self.game.move{
        from = uci:sub(1, 2),
        to = uci:sub(3, 4),
        promotion = (#uci == 5) and uci:sub(5, 5) or nil,
    }
    if m then
        self.board:updateBoard()
    end
    return m
end

function PuzzleScreen:onMove(move)
    if not self.my_turn or not self.game then return end
    if #self.solution == 0 then return end
    if self.solution_idx >= #self.solution then return end

    local uci = self:uciFromMove(move.from, move.to, move.promotion)
    if uci ~= self.solution[self.solution_idx + 1] then
        self:restartPuzzle()
        self:setInfo(_("Wrong move. Try again."))
        return
    end

    self.solution_idx = self.solution_idx + 1
    self:applyUci(uci)

    if self.solution_idx >= #self.solution then
        self.my_turn = false
        self.board.enabled = false
        self:setInfo(_("Puzzle solved!"))
        self:scheduleNextPuzzle()
        return
    end

    -- Next solution move is the opponent's reply: auto-play it.
    self.my_turn = false
    self.board.enabled = false
    local current_idx = self.solution_idx
    local opp_uci = self.solution[current_idx + 1]
    UIManager:nextTick(function()
        -- The screen may have been closed since the move.
        if self._closed or not self.game then return end
        -- Skip if the puzzle was restarted or the answer was shown meanwhile.
        if self.answered or self.solution_idx ~= current_idx then return end
        self.solution_idx = current_idx + 1
        self:applyUci(opp_uci)
        if self.solution_idx >= #self.solution then
            self.my_turn = false
            self.board.enabled = false
            self:setInfo(_("Puzzle solved!"))
            self:scheduleNextPuzzle()
        else
            self.my_turn = true
            self.board.enabled = true
            self:setInfo(_("Your move:"))
        end
    end)
end

function PuzzleScreen:scheduleNextPuzzle()
    -- Briefly show the solved state, then auto-advance to the next puzzle.
    -- The player can still interrupt with Restart / New Puzzle.
    if self._next_timer then
        self._next_timer:cancel()
    end
    self._next_timer = UIManager:scheduleIn(1.5, function()
        self._next_timer = nil
        if self._closed or self._fetching then return end
        if self.solution_idx >= #self.solution and not self.answered then
            self:newPuzzle()
        end
    end)
end

function PuzzleScreen:onCloseWidget()
    -- Stop everything that could touch this (now hidden) widget: pending
    -- auto-advance, in-flight requests, and their poll timers. This makes
    -- exiting back to the file browser instant and glitch-free.
    self._closed = true
    self:cancelRequests()
    if self._next_timer then
        self._next_timer:cancel()
        self._next_timer = nil
    end
end

function PuzzleScreen:openPromotionDialog(f, t, c)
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
                self:onMove{ from = f, to = t, promotion = char }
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
    dialog[1] = require("ui/widget/container/centercontainer"):new{ dimen = Screen:getSize(), dialog.movable }
    UIManager:show(dialog)
end

return PuzzleScreen