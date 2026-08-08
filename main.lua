-- Lichess puzzles for KOReader.

local Device = require("device")
local Screen = Device.screen
local Blitbuffer = require("ffi/blitbuffer")
local Dispatcher = require("dispatcher")
local UIManager = require("ui/uimanager")
local DataStorage = require("datastorage")
local lfs = require("libs/libkoreader-lfs")
local util = require("util")
local _ = require("gettext")

local FrameContainer = require("ui/widget/container/framecontainer")

local Lichess = require("lichessclient")
local Puzzles = require("puzzles")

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

local Kochess = FrameContainer:extend{
    name = "kolichess",
    background = BACKGROUND_COLOR,
    bordersize = 0,
    padding = 0,
    full_width = Screen:getWidth(),
    full_height = Screen:getHeight(),
    token = nil,
}

-- lifecycle
function Kochess:onKoliChessStart()
    self:openPuzzles()
    return true
end

function Kochess:addToMainMenu(menu_items)
    menu_items.lichesschess = {
        text = _("Lichess Puzzles"),
        sorting_hint = "tools",
        callback = function() self:openPuzzles() end,
        keep_menu_open = false,
    }
end

function Kochess:init()
    Dispatcher:registerAction("kolichess", {
        category = "none", event = "KoliChessStart", title = _("Lichess Puzzles"), general = true,
    })
    self.ui.menu:registerToMainMenu(self)
    self:installIconsIfNeeded()
    self.token = Lichess.readToken(PLUGIN_PATH)
end

function Kochess:handleEvent(event)
    if event.handler == "onKoliChessStart" then
        return self:openPuzzles()
    end
    return FrameContainer.handleEvent(self, event)
end

-- puzzles
function Kochess:openPuzzles()
    UIManager:show(Puzzles:new{ token = self.token })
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