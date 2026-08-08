-- Chess game wrapper for online (lichess) play.
-- Undo/redo preserved by the chess core itself if ever needed, but the
-- plugin is online-only, so no undo/redo UI is exposed.

local _Chess = require("chess/src/chess")

local Chess = {}
Chess.__index = Chess

setmetatable(Chess, {
                 __index = function(_, key)
                     return _Chess[key]
                 end,
})

function Chess:new()
    local instance = _Chess()
    instance.human_player = {
        [instance.WHITE] = true,
        [instance.BLACK] = true,
    }
    instance.set_human = function(color, isHuman)
        assert(color == instance.WHITE or color == instance.BLACK,
               "Invalid color: " .. tostring(color))
        instance.human_player[color] = isHuman
    end

    instance.is_human = function(color)
        assert(color == instance.WHITE or color == instance.BLACK,
               "Invalid color: " .. tostring(color))
        return instance.human_player[color]
    end

    local _reset = instance.reset
    instance.reset = function()
        return _reset()
    end

    setmetatable(instance, Chess)

    return instance
end

return Chess