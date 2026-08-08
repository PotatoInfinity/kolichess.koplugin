-- Lichess puzzle training screen.
-- Loads a general puzzle from the lichess API, builds the board from the
-- game PGN + initialPly, and lets the player solve the puzzle.

local Device = require("device")
local Screen = Device.screen
local UIManager = require("ui/uimanager")
local Blitbuffer = require("ffi/blitbuffer")
local Font = require("ui/font")
local Geometry = require("ui/geometry")
local Size = require("ui/size")
local FrameContainer = require("ui/widget/container/framecontainer")
local VerticalGroup = require("ui/widget/verticalgroup")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local ButtonWidget = require("ui/widget/button")
local TitleBarWidget = require("ui/widget/titlebar")
local ConfirmBox = require("ui/widget/confirmbox")
local _ = require("gettext")

local Chess = require("chessgame")
local Board = require("chessboard")

local BACKGROUND_COLOR = Blitbuffer.COLOR_WHITE

local PuzzleScreen = FrameContainer:extend{
    name = "lichess_puzzle",
    background = BACKGROUND_COLOR,
    bordersize = 0,
    padding = 0,
    full_width = Screen:getWidth(),
    full_height = Screen:getHeight(),
    token = nil,
    game = nil,
    board = nil,
    status_bar = nil,
    info_widget = nil,
    info_text = "",
    puzzle = nil,
    solution = {},
    solution_idx = 0,
    my_turn = true,
    my_color = nil,
    initial_pgn = "",
    initial_ply = 0,
    answered = false,
}

function PuzzleScreen:init()
    self.dimensions = Geometry:new{ w = self.full_width, h = self.full_height }
    self.covers_fullscreen = true
    self:setInfo(_("Loading puzzle..."))
    self:buildLayout()
    self:fetchPuzzle()
end

function PuzzleScreen:setInfo(text)
    self.info_text = text or ""
    if self.info_widget then
        self.info_widget:setText(self.info_text)
    end
    if self.status_bar then
        self.status_bar:setSubTitle(self.info_text)
    end
    UIManager:setDirty(self, "ui")
end

function PuzzleScreen:fetchPuzzle()
    -- Authenticated /api/puzzle/next is a per-user sequencer: it returns the
    -- same puzzle until a round result is posted, so it is useless for
    -- repeated "New Puzzle" taps. The batch endpoint (token optional,
    -- puzzle:read scope) returns a fresh random sample of puzzles on every
    -- call and is cheaper for logged-in users (rate-limit cost nb/3 instead
    -- of 5 per anonymous /next request).
    self._fetching = true
    self:setInfo(_("Loading puzzle..."))
    local LichessClient = require("lichessclient")
    local opts = { query = { angle = "mix", nb = "3" } }
    if self.token then
        opts.token = self.token
    end
    LichessClient.requestAsync("GET", "/api/puzzle/batch/mix", opts, function(ok, data)
        if not self._fetching then return end
        -- Batch entries have the same {game, puzzle} shape as /api/puzzle/next.
        local entry = (type(data) == "table" and data.puzzles and data.puzzles[1]) or nil
        if not ok or not entry or not entry.game or not entry.puzzle then
            self:setInfo(_("Could not fetch a puzzle. Check network/token."))
            self._fetching = nil
            return
        end
        local sol = entry.puzzle.solution or {}
        if #sol == 0 then
            self:setInfo(_("Puzzle has no solution."))
            self._fetching = nil
            return
        end
        self.puzzle = entry
        self.solution = sol
        self.initial_pgn = entry.game.pgn or ""
        self.initial_ply = tonumber(entry.puzzle.initialPly) or 0
        self._fetching = nil
        self:initPuzzle()
    end)
end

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
    self:fetchPuzzle()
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

function PuzzleScreen:buildLayout()
    self.status_bar = TitleBarWidget:new{
        fullscreen = true,
        title = _("Lichess Puzzles"),
        subtitle = self.info_text,
    }

    self.board = Board:new{
        game = Chess:new(),
        width = self.full_width,
        height = math.floor(0.7 * self.full_height),
        moveCallback = function(move) self:onMove(move) end,
        onPromotionNeeded = function(f, t, c) self:openPromotionDialog(f, t, c) end,
        flipped = false,
        learning_mode = false,
        show_selected = true,
    }

    local big = math.floor((self.full_width - 2 * Size.padding.large) / 4)
    local btn_h = Screen:scaleBySize(34)
    local toolbar = HorizontalGroup:new{
        ButtonWidget:new{ text = _("New Puzzle"), width = big, height = btn_h, padding = 0, border = 0, callback = function() self:newPuzzle() end },
        ButtonWidget:new{ text = _("Restart"), width = big, height = btn_h, padding = 0, border = 0, callback = function() self:restartPuzzle() end },
        ButtonWidget:new{ text = _("Show Answer"), width = big, height = btn_h, padding = 0, border = 0, callback = function() self:showAnswer() end },
        ButtonWidget:new{ text = _("Exit"), width = big, height = btn_h, padding = 0, border = 0, callback = function() self:onExit() end },
    }

    self.info_widget = require("ui/widget/textboxwidget"):new{
        text = self.info_text,
        face = Font:getFace("smallinfofont"),
        width = self.full_width,
        height = Screen:scaleBySize(44),
    }

    local vgroup = VerticalGroup:new{
        align = "center",
        width = self.full_width,
        height = self.full_height,
        self.board,
        self.info_widget,
        toolbar,
        self.status_bar,
    }
    self[1] = vgroup
end

function PuzzleScreen:onExit()
    UIManager:show(ConfirmBox:new{
        text = _("Exit Lichess Puzzles?"),
        ok_text = _("Exit"),
        ok_callback = function()
            UIManager:close(self)
        end,
    })
end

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
        if not self.game then return end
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
        if self._fetching then return end
        if self.solution_idx >= #self.solution and not self.answered then
            self:newPuzzle()
        end
    end)
end

function PuzzleScreen:onCloseWidget()
    if self._next_timer then
        self._next_timer:cancel()
        self._next_timer = nil
    end
    self._fetching = nil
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