-- What BG3 would refuse a jump or a flight for at its landing point, before the cast is asked for.
-- BG3 names the refusal InvalidTarget and not its cause. Each 0.5 m tile of the AI grid that the square
-- of 0.249 m around the point touches has to be free, and a creature shuts each tile that the square of
-- 0.499 m around it touches. Both numbers are read in the executable of BG3, not measured.
local Tile = {}
local HALF = 0.249
local SHUTTING = { WalkBlock2 = true, WalkBlockCharacter = true, WalkBlockItem = true, Door = true }
-- A body this far away along x or along z shares no tile with the landing, wherever the grid lies.
Tile.CLEAR = 1.25

-- The height of the walkable ground at a point, the nearest to `y` when there are several floors, or `y`
-- itself when BG3 names none.
function Tile.Height(x, y, z)
    local ok, heights = pcall(function() return Ext.Level.GetHeightsAt(x, z) end)
    local best
    for _, height in pairs(ok and heights or {}) do
        if type(height) == "number" and (best == nil or math.abs(height - y) < math.abs(best - y)) then best = height end
    end
    return best or y
end

-- The labels that shut the landing { x, y, z }: an empty list when it is free, and nil when one of its
-- tiles could not be read.
function Tile.Shut(point)
    local seen, labels = {}, {}
    for _, side in ipairs({ { -1, -1 }, { -1, 1 }, { 1, -1 }, { 1, 1 } }) do
        local x, z = point[1] + side[1] * HALF, point[3] + side[2] * HALF
        local ok, flags = pcall(function() return tostring(Ext.Level.GetTileDebugInfo({ x, Tile.Height(x, point[2], z), z }).Flags) end)
        if not ok then return nil end
        for label in flags:gmatch("%w+") do
            if SHUTTING[label] and not seen[label] then seen[label] = true; labels[#labels + 1] = label end
        end
    end
    return labels
end

return Tile
