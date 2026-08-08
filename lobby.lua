-- Lichess lobby: pre-game settings + entry points (play / puzzles).

local Device = require("device")
local Screen = Device.screen
local UIManager = require("ui/uimanager")
local Blitbuffer = require("ffi/blitbuffer")
local Font = require("ui/font")
local Geometry = require("ui/geometry")
local Size = require("ui/size")
local CenterContainer = require("ui/widget/container/centercontainer")
local RadioButtonTable = require("ui/widget/radiobuttontable")
local InputDialog = require("ui/widget/inputdialog")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local TextWidget = require("ui/widget/textwidget")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local ButtonWidget = require("ui/widget/button")
local FrameContainer = require("ui/widget/container/framecontainer")
local MovableContainer = require("ui/widget/container/movablecontainer")
local InfoMessage = require("ui/widget/infomessage")
local DoubleSpinWidget = require("ui/widget/doublespinwidget")
local _ = require("gettext")

local BACKGROUND_COLOR = Blitbuffer.COLOR_WHITE

-- Lichess supports pre-filling the token form via query parameters:
--   ?scopes[]=board:play&scopes[]=challenge:read&scopes[]=challenge:write&scopes[]=puzzle:read&description=KOReader
local TOKEN_URL = "https://lichess.org/account/oauth/token/create"
    .. "?scopes[]=board:play&scopes[]=challenge:read"
    .. "&scopes[]=challenge:write&scopes[]=puzzle:read"
    .. "&description=KOReader"

local TOKEN_HELP = _("Create a lichess access token:\n\n"
    .. "1. In a browser, open the pre-filled link:\n"
    .. TOKEN_URL .. "\n"
    .. "   and sign in. The required scopes are already\n"
    .. "   ticked: Board play, Challenges (read+write),\n"
    .. "   and Puzzles.\n"
    .. "2. Optionally change the description.\n"
    .. "3. Click Create access token and copy the token\n"
    .. "   (it starts with lip_).\n"
    .. "4. In the plugin folder (kolichess.koplugin)\n"
    .. "   create token.txt and paste the token inside.\n"
    .. "5. Reopen this plugin.")

-- Boards/captures for speed selection by selected time control.
local SPEED_BY_MIN = function(minutes, increment)
    local total = (minutes * 60 + increment)
    if total <= 60 then return "ultraBullet"
    elseif total <= 180 then return "bullet"
    elseif total <= 480 then return "blitz"
    elseif total <= 1800 then return "rapid"
    else return "classical" end
end

local TC_PRESETS = {
    { label = "1+0",   minutes = 1,  increment = 0 },
    { label = "1+1",   minutes = 1,  increment = 1 },
    { label = "3+0",   minutes = 3,  increment = 0 },
    { label = "3+2",   minutes = 3,  increment = 2 },
    { label = "5+0",   minutes = 5,  increment = 0 },
    { label = "5+3",   minutes = 5,  increment = 3 },
    { label = "10+0",  minutes = 10, increment = 0 },
    { label = "10+5",  minutes = 10, increment = 5 },
    { label = "15+10", minutes = 15, increment = 10 },
    { label = "30+0",  minutes = 30, increment = 0 },
    { label = "Custom", minutes = nil, increment = nil },
}

local LobbyWidget = {}
LobbyWidget.__index = LobbyWidget

function LobbyWidget:new(opts)
    assert(opts.parent, "parent widget required")
    self = setmetatable({
        parent = opts.parent,
        onStart = opts.onStart,
        onBot = opts.onBot,
        onPuzzles = opts.onPuzzles,
        onExit = opts.onExit,
        token = opts.parent.token,
        account = opts.parent.account,
        dialog = nil,
        changes = { preset_index = 6, time_minutes = 5, time_increment = 3, color = "random", rated = true },
    }, LobbyWidget)
    return self
end

function LobbyWidget:show()
    local dlg = InputDialog:new{ title = _("Lichess - New Game"), buttons = {} }
    dlg.element_width = math.floor(dlg.width * 0.82)
    self.dialog = dlg
    self:buildTokenRow()
    self:buildTimeControlGroup()
    self:buildColorGroup()
    self:buildRatedGroup()
    self:buildActions()
    self:assembleContent()
    dlg:refocusWidget()
    UIManager:show(dlg)
    self:refreshAccount()
end

function LobbyWidget:markDirty()
    if self.dialog and self.dialog._buttons_edit_callback then
        self.dialog:_buttons_edit_callback(true)
    end
    UIManager:setDirty(self, "ui")
end

function LobbyWidget:refreshAccount()
    if not self.token then return end
    local LichessClient = require("lichessclient")
    LichessClient.requestAsync("GET", "/api/account", { token = self.token }, function(ok, account)
        if not self.token then return end
        if ok and type(account) == "table" and account.id then
            self.parent.account = account
            if self.account_btn and self.account_btn.setText then
                self.account_btn:setText(_("View Profile") .. "  -  " .. tostring(account.username))
            end
            self:setTokenStatus(nil)
        else
            self.parent.account = nil
            self:setTokenStatus(_("Token invalid or network error"), Blitbuffer.COLOR_RED)
        end
    end)
end

function LobbyWidget:setTokenStatus(text, color)
    if not self.token_status then return end
    self.token_status:setText(text or "")
    self.token_status.color = color or Blitbuffer.COLOR_RED
    UIManager:setDirty(self.dialog, "ui")
end

function LobbyWidget:showProfile()
    local a = self.parent.account
    local lines = {}
    if not a then
        lines[#lines + 1] = _("Not logged in yet - check network/token.")
    else
        if a.username then lines[#lines + 1] = _("Username: ") .. tostring(a.username) end
        if a.title then lines[#lines + 1] = _("Title: ") .. tostring(a.title) end
        if a.patron then lines[#lines + 1] = _("Patron") end
        if a.createdAt then
            local y = os.date("*t", math.floor(a.createdAt / 1000))
            if y and y.year then lines[#lines + 1] = _("Member since: ") .. tostring(y.year) end
        end
        local perfs = a.perfs or {}
        for _, name in ipairs({ "bullet", "blitz", "rapid", "classical" }) do
            local p = perfs[name]
            if p and p.rating then
                local label = string.format("%s: %d", name:sub(1, 1):upper() .. name:sub(2), p.rating)
                if p.prov then label = label .. "?" end
                if p.games and p.games > 0 then
                    label = label .. string.format(" (%d games)", p.games)
                end
                lines[#lines + 1] = label
            end
        end
        if #lines == 0 then lines[#lines + 1] = _("Account loaded.") end
    end
    UIManager:show(InfoMessage:new{
        text = table.concat(lines, "\n"),
        show_animation = false,
    })
end

function LobbyWidget:buildTokenRow()
    local w = self.dialog.element_width
    local text = "Token: found"
    if not self.token then
        text = "WARNING: no token.txt found"
    end
    self.token_status = TextWidget:new{
        text = "", face = Font:getFace("smallinfofont"), color = Blitbuffer.COLOR_RED,
        width = w, truncate_left = true, max_width = w,
    }
    local btn_h = Screen:scaleBySize(34)
    self.account_btn = ButtonWidget:new{
        text = text,
        width = w,
        height = btn_h,
        radius = Size.radius.button,
        padding = Size.padding.small,
        callback = function()
            if self.token then
                self:refreshAccount()
                self:showProfile()
            else
                UIManager:show(InfoMessage:new{ text = TOKEN_HELP, show_animation = false })
            end
        end,
    }
    -- The button does all the work now; token row is just the button +
    -- an invisible error line for token problems.
    self.token_row = HorizontalGroup:new{ spacing = Size.padding.small, self.token_status }
    self.token_row_btn = self.account_btn
end

function LobbyWidget:currentTcDescription()
    local c = self.changes
    if c.time_increment and c.time_increment > 0 then
        return string.format("%d min inc %d sec", c.time_minutes, c.time_increment)
    end
    return string.format("%d min", c.time_minutes)
end

function LobbyWidget:refreshTcLabel()
    if self.tc_label then
        self.tc_label:setText(self:currentTcDescription())
    end
end

function LobbyWidget:openCustomPicker()
    local c = self.changes
    UIManager:show(DoubleSpinWidget:new{
        title_text = _("Custom time control"),
        left_text = _("Minutes"), left_min = 1, left_max = 180,
        left_value = c.time_minutes, left_default = 10,
        right_text = _("Increment (s)"), right_min = 0, right_max = 60,
        right_value = c.time_increment, right_default = 0,
        callback = function(lv, rv)
            c.time_minutes = lv
            c.time_increment = rv
            self:refreshTcLabel()
            self:markDirty()
            UIManager:setDirty(self.dialog, "ui")
        end,
    })
end

function LobbyWidget:buildTimeControlGroup()
    local w = self.dialog.element_width
    local function onSelect(entry)
        local p = TC_PRESETS[entry.preset_index]
        if not p then return end
        self.changes.preset_index = entry.preset_index
        if p.minutes then
            self.changes.time_minutes = p.minutes
            self.changes.time_increment = p.increment
            self:refreshTcLabel()
        else
            self:openCustomPicker()
        end
        self:markDirty()
    end
    self.tc_radio = RadioButtonTable:new{
        width = w,
        radio_buttons = {
            {
                { text = "1+0", checked = self.changes.preset_index == 1, preset_index = 1 },
                { text = "1+1", checked = self.changes.preset_index == 2, preset_index = 2 },
                { text = "3+0", checked = self.changes.preset_index == 3, preset_index = 3 },
                { text = "3+2", checked = self.changes.preset_index == 4, preset_index = 4 },
            },
            {
                { text = "5+0", checked = self.changes.preset_index == 5, preset_index = 5 },
                { text = "5+3", checked = self.changes.preset_index == 6, preset_index = 6 },
                { text = "10+0", checked = self.changes.preset_index == 7, preset_index = 7 },
                { text = "10+5", checked = self.changes.preset_index == 8, preset_index = 8 },
            },
            {
                { text = "15+10", checked = self.changes.preset_index == 9, preset_index = 9 },
                { text = "30+0", checked = self.changes.preset_index == 10, preset_index = 10 },
                { text = _("Custom"), checked = self.changes.preset_index == 11, preset_index = 11 },
            },
        },
        button_select_callback = onSelect,
        parent = self.dialog,
    }
    self.tc_label = TextWidget:new{ text = self:currentTcDescription(), face = Font:getFace("cfont", 20), width = w }
    self.time_group = VerticalGroup:new{
        width = w, spacing = Size.padding.small,
        TextWidget:new{ text = _("Time control:"), face = Font:getFace("cfont", 22), width = w },
        self.tc_radio, self.tc_label,
    }
end

function LobbyWidget:buildColorGroup()
    local w = self.dialog.element_width
    local function onSelect(entry)
        self.changes.color = entry.color
        self:markDirty()
    end
    self.color_radio = RadioButtonTable:new{
        width = w,
        radio_buttons = {
            {
                { text = _("White"), checked = self.changes.color == "white", color = "white" },
                { text = _("Black"), checked = self.changes.color == "black", color = "black" },
                { text = _("Lichess decides"), checked = self.changes.color == "random", color = "random" },
            },
        },
        button_select_callback = onSelect,
        parent = self.dialog,
    }
    self.color_group = VerticalGroup:new{
        width = w, spacing = Size.padding.small,
        TextWidget:new{ text = _("Play as:"), face = Font:getFace("cfont", 22), width = w },
        self.color_radio,
    }
end

function LobbyWidget:buildRatedGroup()
    local w = self.dialog.element_width
    local function onSelect(entry)
        self.changes.rated = entry.rated
        self:markDirty()
    end
    self.rated_radio = RadioButtonTable:new{
        width = w,
        radio_buttons = {
            {
                { text = _("Rated"), checked = self.changes.rated == true, rated = true },
                { text = _("Casual"), checked = self.changes.rated == false, rated = false },
            },
        },
        button_select_callback = onSelect,
        parent = self.dialog,
    }
    self.rated_group = VerticalGroup:new{
        width = w, spacing = Size.padding.small,
        TextWidget:new{ text = _("Game type:"), face = Font:getFace("cfont", 22), width = w },
        self.rated_radio,
    }
end

function LobbyWidget:buildActions()
    local w = self.dialog.element_width
    local function makeButton(text, cb)
        return ButtonWidget:new{ text = text, width = w, radius = Size.radius.button, padding = Size.padding.small, callback = cb }
    end
    self.action_start = makeButton(_("Start Game"), function() self:startGame() end)
    self.action_bot = makeButton(_("Play vs Stockfish"), function() self:startBotGame() end)
    self.action_puzzles = makeButton(_("Puzzles"), function()
        if self.onPuzzles then self.onPuzzles() end
    end)
    self.action_exit = makeButton(_("Exit"), function()
        UIManager:close(self.dialog)
        if self.onExit then self.onExit() end
    end)
end

function LobbyWidget:currentOpts()
    local c = self.changes
    return {
        rated = c.rated, minutes = c.time_minutes, increment = c.time_increment, color = c.color,
        speed = SPEED_BY_MIN(c.time_minutes, c.time_increment),
    }
end

function LobbyWidget:startGame()
    if not self.token then
        UIManager:show(InfoMessage:new{
            text = _("No token found.\n\nCreate token.txt in the plugin folder.\nTap the account button at the top for instructions."),
            show_animation = false,
        })
        return
    end
    UIManager:close(self.dialog)
    if self.onStart then self.onStart(self:currentOpts()) end
end

function LobbyWidget:startBotGame()
    if not self.token then
        UIManager:show(InfoMessage:new{
            text = _("No token found.\n\nCreate token.txt in the plugin folder.\nTap the account button at the top for instructions."),
            show_animation = false,
        })
        return
    end
    UIManager:close(self.dialog)
    if self.onBot then self.onBot(self:currentOpts()) end
end

function LobbyWidget:assembleContent()
    local D = self.dialog
    local content = FrameContainer:new{
        radius = Size.radius.window, bordersize = Size.border.window,
        background = BACKGROUND_COLOR, padding = 0, margin = 0,
        VerticalGroup:new{
            align = "left",
            D.title_bar,
            VerticalSpan:new{ width = Size.padding.large },
            CenterContainer:new{ dimen = Geometry:new{ w = D.width, h = self.account_btn:getSize().h }, self.account_btn },
            VerticalSpan:new{ width = Size.padding.small },
            CenterContainer:new{ dimen = Geometry:new{ w = D.width, h = self.token_row:getSize().h }, self.token_row },
            VerticalSpan:new{ width = Size.padding.large },
            CenterContainer:new{ dimen = Geometry:new{ w = D.width, h = self.time_group:getSize().h }, self.time_group },
            VerticalSpan:new{ width = Size.padding.small },
            CenterContainer:new{ dimen = Geometry:new{ w = D.width, h = self.color_group:getSize().h }, self.color_group },
            VerticalSpan:new{ width = Size.padding.small },
            CenterContainer:new{ dimen = Geometry:new{ w = D.width, h = self.rated_group:getSize().h }, self.rated_group },
            VerticalSpan:new{ width = Size.padding.small },
            CenterContainer:new{ dimen = Geometry:new{ w = D.width, h = self.action_start:getSize().h }, self.action_start },
            VerticalSpan:new{ width = Size.padding.small },
            CenterContainer:new{ dimen = Geometry:new{ w = D.width, h = self.action_bot:getSize().h }, self.action_bot },
            VerticalSpan:new{ width = Size.padding.small },
            CenterContainer:new{ dimen = Geometry:new{ w = D.width, h = self.action_puzzles:getSize().h }, self.action_puzzles },
            VerticalSpan:new{ width = Size.padding.small },
            CenterContainer:new{ dimen = Geometry:new{ w = D.width, h = self.action_exit:getSize().h }, self.action_exit },
            VerticalSpan:new{ width = Size.padding.large },
            CenterContainer:new{
                dimen = Geometry:new{ w = D.title_bar:getSize().w, h = D.button_table:getSize().h },
                D.button_table,
            },
        },
    }
    D.movable = MovableContainer:new{ content }
    D[1] = CenterContainer:new{ dimen = Screen:getSize(), D.movable }
end

return LobbyWidget