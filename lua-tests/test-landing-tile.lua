-- Server/LandingTile.lua over the grid as the executable of BG3 fills it: tiles of 0.5 m, and a creature
-- that shuts every tile that the square of 0.499 m around it touches.
local PATH = "mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/Server/LandingTile.lua"
local cases = 0
local function case(run) run(); cases = cases + 1 end
local function cell(value) return math.floor(value / 0.5) end

local function world(bodies, label)
    local asked = {}
    Ext = { Level = {
        GetHeightsAt = function() return { 0, 3 } end,
        GetTileDebugInfo = function(at)
            asked[#asked + 1] = at
            local shut = false
            for _, body in ipairs(bodies) do
                shut = shut or cell(at[1]) >= cell(body[1] - 0.499) and cell(at[1]) <= cell(body[1] + 0.499)
                    and cell(at[3]) >= cell(body[3] - 0.499) and cell(at[3]) <= cell(body[3] + 0.499)
            end
            return { Flags = "AiBaseFlags(" .. (shut and (label or "WalkBlockCharacter") .. "," or "") .. "WalkableRange)" }
        end
    } }
    return dofile(PATH), asked
end

case(function()
    local tile, asked = world({ { 10.8, 0, 10.8 } })
    local labels = tile.Shut({ 10.0, 0.24, 10.0 })
    assert(#labels == 1 and labels[1] == "WalkBlockCharacter", "a landing 1.1 m away on a diagonal shares a tile")
    assert(#asked == 4 and asked[1][2] == 0, "the tiles are read at the height of their own floor")
end)
case(function()
    -- The point itself lies on a free tile, and only the square around it reaches the shut one.
    local tile = world({ { 11.05, 0, 10.25 } })
    assert(#tile.Shut({ 10.3, 0, 10.25 }) == 1 and #tile.Shut({ 10.2, 0, 10.25 }) == 0, "only the tile of the point was read")
end)
case(function()
    local tile = world({})
    assert(#tile.Shut({ 10, 0, 10 }) == 0 and tile.Height(10, 2, 10) == 3 and tile.Height(10, 1, 10) == 0)
    -- Wherever the grid lies, a body at CLEAR along an axis leaves the landing free.
    for step = 0, 49 do
        local x, z = 10 + step / 100, 20 + (step * 7 % 50) / 100
        for _, side in ipairs({ { 1, 0 }, { -1, 0 }, { 0, 1 }, { 0, -1 } }) do
            local near = world({ { x + side[1] * tile.CLEAR, 0, z + side[2] * tile.CLEAR } })
            assert(#near.Shut({ x, 0, z }) == 0, "a body at the clear distance shut a tile of the landing")
        end
    end
end)
case(function()
    assert(world({ { 10, 0, 10 } }, "Door").Shut({ 10, 0, 10 })[1] == "Door")
    assert(#world({ { 10, 0, 10 } }, "WalkBlockSomethingElse").Shut({ 10, 0, 10 }) == 0, "a label that does not shut a landing was counted")
end)
case(function()
    local tile = world({})
    Ext.Level.GetHeightsAt = function() error("no level") end
    assert(tile.Height(1, 5, 1) == 5)
    Ext.Level.GetTileDebugInfo = function() return nil end
    assert(tile.Shut({ 1, 5, 1 }) == nil, "an unread tile passed as a free one")
end)
print("Landing tile: " .. cases .. " cases passed")
