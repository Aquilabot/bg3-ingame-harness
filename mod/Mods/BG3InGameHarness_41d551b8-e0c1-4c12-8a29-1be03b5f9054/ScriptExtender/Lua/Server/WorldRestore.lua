-- Undoes what a finished scenario left in the loaded world, when it can be undone exactly.
-- WorldBaseline.lua asks for a plan with the differences it found and compares again with the
-- first reading of the load afterwards: that comparison decides, never this file.
--
-- Only additions are undone: an item, a character or a surface that the load did not have, and
-- the saved tables that their mod declared with AllowSavedTable. Whatever existed at the load and
-- is missing or different now has no exact way back, so one such difference leaves the whole
-- world to the reload, and the plan says which rule refused it. Nothing here reads or writes an
-- inventory of the party, and nothing saves.
local Restore = {
    -- The width of a tile, the radius the scenarios measured for one point of a surface, and how
    -- far around the tiles it touches the first reading must reach. A circle SURFACE_ASIDE from the middle
    -- of its tile does not touch the tile on the other side, one of SURFACE_INSIDE touches no other.
    SURFACE_TILE = 0.5, SURFACE_RADIUS = 0.5, SURFACE_MARGIN = 0.5, SURFACE_ASIDE = 0.3, SURFACE_INSIDE = 0.15,
    SURFACE_CELLS = 400,
    TEXT = 900,
}

-- Saved tables, as 'ModTable.Key' of PersistentVars, whose mod declared that they may be rewound.
-- Any other table that changed refuses the reuse.
Restore.SAVED = {}

-- Declares that PersistentVars[key] of a mod table may be put back to its value at the load. Only for
-- a runtime that reads the table again on every use and keeps nothing beside it, in local tables,
-- subscriptions or timers, that a rewound table would contradict. A serial number that names
-- something the process keeps, such as a Stats object, never qualifies. `held` says that the runtime
-- keeps a reference to the table or to those inside it since the session began: it is then put back
-- only in place, and only while both have the same tables.
function Restore.AllowSavedTable(modTable, key, held)
    if type(modTable) ~= 'string' or not modTable:match('^[%w_]+$') or type(key) ~= 'string' or not key:match('^[%w_]+$') then
        error('A saved table needs the name of its mod table and its key in PersistentVars', 2)
    end
    Restore.SAVED[modTable .. '.' .. key] = held and 'held' or true
end

local UUID = '%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x'
local function canonical(value) return Mods.BG3InGameHarness.EntityIdentity.Canonical(value) end

local function copy(value)
    if type(value) ~= 'table' then return value end
    local result = {}
    for key, entry in pairs(value) do result[key] = copy(entry) end
    return result
end
-- Makes `live` equal to `saved` without replacing a table that both have, so that whoever holds
-- one of them sees the change.
local function putBack(live, saved)
    for key in pairs(live) do if saved[key] == nil then live[key] = nil end end
    for key, value in pairs(saved) do
        if type(value) == 'table' and type(live[key]) == 'table' then putBack(live[key], value)
        else live[key] = copy(value) end
    end
end
local function namesLiving(value)
    if type(value) == 'table' then
        for key, entry in pairs(value) do
            if namesLiving(key) or namesLiving(entry) then return true end
        end
    elseif type(value) == 'string' then
        for id in value:lower():gmatch(UUID) do if Osi.Exists(id) == 1 then return true end end
    end
    return false
end

-- The name of a tile, for WorldBaseline.lua too.
function Restore.Cell(tile)
    if tile == nil or tile.TileX == nil then return nil end
    return tostring(tile.SubgridId) .. ':' .. tostring(tile.TileX) .. ':' .. tostring(tile.TileY)
end

local function split(name) return name:match('^([%w_]+)%.([%w_]+)$') end
local function variables(mod) return Mods[mod] and Mods[mod].PersistentVars or nil end

-- The tables of SAVED as they are now, for PutBack.
function Restore.Keep()
    local kept = {}
    for name in pairs(Restore.SAVED) do
        local mod, key = split(name)
        local saved = variables(mod)
        kept[name] = { Value = copy(saved and saved[key]) }
    end
    return kept
end

-- Puts one saved table back to `kept`. A table that the load did not have is emptied and leaves
-- its key, because the runtimes create their default only for a key without a value.
function Restore.PutBack(name, kept)
    local mod, key = split(name)
    local saved = variables(mod)
    if type(kept.Value) == 'table' and type(saved[key]) == 'table' then putBack(saved[key], kept.Value); return end
    if type(saved[key]) == 'table' then putBack(saved[key], {}) end
    saved[key] = copy(kept.Value)
end

-- Whether `live` has the same tables as `saved`, so that putBack replaces and drops none.
local function sameTables(live, saved)
    if type(live) ~= 'table' or type(saved) ~= 'table' then return false end
    for key, value in pairs(saved) do if type(value) == 'table' and type(live[key]) ~= 'table' then return false end end
    for key, value in pairs(live) do if type(value) == 'table' and type(saved[key]) ~= 'table' then return false end end
    return true
end
-- Every rule below answers a step, or nil and why the change has no exact way back.
local function savedStep(change, frame)
    local name = change.Key:match('^([%w_]+%.[%w_]+)')
    local kept = name and frame.Saved and frame.Saved[name]
    if not kept then return nil, 'nobody declared how to rewind the saved table ' .. (name or change.Key) end
    local mod, key = split(name)
    local saved = variables(mod)
    if saved == nil then return nil, 'the saved table ' .. name .. ' is gone' end
    -- A row about somebody who is still there has a memory of its own in the engine.
    if namesLiving(saved[key]) or namesLiving(kept.Value) then
        return nil, 'the saved table ' .. name .. ' names somebody who still exists'
    end
    if Restore.SAVED[name] == 'held' and not sameTables(saved[key], kept.Value) then
        return nil, 'the saved table ' .. name .. ' is held by its runtime and has other tables than at the load'
    end
    return { Key = 'saved ' .. name, Text = 'saved state ' .. name, Run = function() Restore.PutBack(name, kept) end }
end

local function newThing(change)
    if change.Old ~= nil then return nil, 'it existed at the load and is not as it was' end
    local id = change.Entity ~= nil and canonical(change.Entity) or nil
    if id == nil or Osi.Exists(id) ~= 1 then return nil, 'the story does not know it' end
    return id
end
local function itemStep(change, frame)
    local id, why = newThing(change)
    if id == nil then return nil, 'an entry of items: ' .. why end
    if Osi.IsItem(id) ~= 1 then return nil, 'the item ' .. id .. ' is none for the story' end
    local owner = canonical(Osi.GetInventoryOwner(id))
    for _, member in ipairs(frame.Members) do
        if owner == member then return nil, 'the item ' .. id .. ' is carried by the party' end
    end
    return { Key = 'item ' .. id, Text = 'item ' .. tostring(Osi.GetTemplate(id)) .. ' ' .. id,
        Run = function() Osi.RequestDelete(id) end }
end
-- The engine deletes only temporary characters, such as those of the fixtures. Any other stays,
-- and the comparison refuses the world. A step runs after three equal readings, one second and
-- more, so the character is no longer being built (Server/CreatureBuild.lua).
local function characterStep(change, frame)
    local id, why = newThing(change)
    if id == nil then return nil, 'an entry of characters: ' .. why end
    if Osi.IsCharacter(id) ~= 1 then return nil, 'the character ' .. id .. ' is none for the story' end
    for _, member in ipairs(frame.Members) do
        if id == member then return nil, 'the character ' .. id .. ' is of the party' end
    end
    return { Key = 'character ' .. id, Text = 'character ' .. tostring(Osi.GetTemplate(id)) .. ' ' .. id,
        Run = function() Osi.RequestDeleteTemporary(id) end }
end

local function layers(cell)
    local ground, cloud = tostring(cell):match('^(.-)/(.*)$')
    return { Ground = ground, Cloud = cloud }
end
-- The first reading by the places of its scan: one point for every tile, SURFACE_TILE apart.
local function scanned(first)
    local at = {}
    for key, point in pairs(first.Points) do
        at[math.floor((point[1] - first.Centre[1]) / Restore.SURFACE_TILE + 0.5) .. ':'
            .. math.floor((point[3] - first.Centre[3]) / Restore.SURFACE_TILE + 0.5)] = key
    end
    return function(point, dx, dz)
        local column = math.floor((point[1] - first.Centre[1]) / Restore.SURFACE_TILE + 0.5) + dx
        local row = math.floor((point[3] - first.Centre[3]) / Restore.SURFACE_TILE + 0.5) + dz
        return at[column .. ':' .. row]
    end
end
-- Whether the scan of the load reached everything within `reach` of `point`. Beyond it nothing is
-- known, and the comparison would not see a loss there either.
local function reached(first, point, reach)
    local dx, dz = math.abs(point[1] - first.Centre[1]) + reach, math.abs(point[3] - first.Centre[3]) + reach
    return dx * dx + dz * dz <= first.Metres * first.Metres
end
-- Whether the tiles around `point`, by their distance in tiles, had nothing on `layer` at the
-- load, or nil and what was there. A place without a tile has no surface.
local function freeAtTheLoad(first, near, point, layer, columns, rows)
    for _, dx in ipairs(columns) do
        for _, dz in ipairs(rows) do
            local key = near(point, dx, dz)
            local was = key and layers(first.Value[key])[layer] or 'None'
            if was ~= 'None' then return nil, was .. ' of the load on ' .. key end
        end
    end
    return true
end
-- The middle of the tile of `point`. The grid is regular, so where it changes from one tile to
-- the next is searched once, at any two neighbours that were both read; the engine repeats the
-- tile before for a place that has none.
local function gridOffset(first, near, axis)
    local function tile(point) return Restore.Cell(Ext.Level.GetTileDebugInfo(point)) end
    for key, point in pairs(first.Points) do
        local beside = near(point, axis == 1 and 1 or 0, axis == 3 and 1 or 0)
        if beside then
            local low, high = 0, Restore.SURFACE_TILE
            local function at(offset)
                local other = { point[1], point[2], point[3] }
                other[axis] = other[axis] + offset
                return tile(other)
            end
            if at(low) == key and at(high) == beside then
                while high - low > 0.01 do
                    local middle = (low + high) / 2
                    if at(middle) == key then low = middle else high = middle end
                end
                return (low + high) / 2 - Restore.SURFACE_TILE / 2
            end
        end
    end
    return nil
end
-- Where to clear `layer` on the tile of `point`, the best way first, each of them only when
-- every tile that its circle touches was free at the load:
--   the point itself, which is how the scenarios clear their own surfaces;
--   the same circle moved from the middle of the tile away from what lies beside it;
--   a circle inside the tile, that touches no other one.
-- Whether the engine clears no more than the circle is not known for the last two. The scan saw
-- SURFACE_MARGIN farther than any of them, so the comparison finds what they should not have taken.
local ASIDE = { { 1, 0 }, { -1, 0 }, { 0, 1 }, { 0, -1 }, { 1, 1 }, { 1, -1 }, { -1, 1 }, { -1, -1 } }
local TOUCHED = { [-1] = { -2, -1, 0 }, [0] = { -1, 0, 1 }, [1] = { 0, 1, 2 } }
local function aims(first, grid, point, layer)
    local found = {}
    local clear, why = freeAtTheLoad(first, grid.Near, point, layer, TOUCHED[0], TOUCHED[0])
    if clear then return { { Name = '', At = point, Radius = Restore.SURFACE_RADIUS } } end
    if grid.Middle == nil then
        local x, z = gridOffset(first, grid.Near, 1), gridOffset(first, grid.Near, 3)
        grid.Middle = x and z and { x, z } or false
    end
    if not grid.Middle then return found, why .. ', and the grid could not be measured' end
    local x, z = point[1] + grid.Middle[1], point[3] + grid.Middle[2]
    local wide = reached(first, point, 3 * Restore.SURFACE_TILE + Restore.SURFACE_MARGIN)
    for _, side in ipairs(ASIDE) do
        if wide and #found == 0 and freeAtTheLoad(first, grid.Near, point, layer, TOUCHED[side[1]], TOUCHED[side[2]]) then
            found[1] = { Name = ', aimed aside', Radius = Restore.SURFACE_RADIUS,
                At = { x + side[1] * Restore.SURFACE_ASIDE, point[2], z + side[2] * Restore.SURFACE_ASIDE } }
        end
    end
    found[#found + 1] = { Name = ', one tile', At = { x, point[2], z }, Radius = Restore.SURFACE_INSIDE }
    return found, why
end
local function surfaceSteps(change, first, grid, undone, add)
    local old, new, point = layers(change.Old), layers(change.New), first.Points[change.Key]
    if change.Old == nil or change.New == nil or point == nil then
        return nil, 'the tile ' .. change.Key .. ' was not read both times'
    end
    if not reached(first, point, Restore.SURFACE_RADIUS + Restore.SURFACE_MARGIN) then
        return nil, 'the tile ' .. change.Key .. ' is at the edge of what was read'
    end
    for _, layer in ipairs({ 'Ground', 'Cloud' }) do
        if old[layer] ~= new[layer] then
            if old[layer] ~= 'None' then
                return nil, 'the tile ' .. change.Key .. ' had ' .. old[layer] .. ' at the load'
            end
            local key, chosen = 'surface ' .. layer .. ' ' .. change.Key, nil
            local ways, beside = aims(first, grid, point, layer)
            for _, way in ipairs(ways) do
                if not chosen and not undone[key .. way.Name] then chosen = way end
            end
            if not chosen then
                return nil, new[layer] .. ' on ' .. change.Key .. (#ways > 0 and ' was cleared ' .. #ways .. ' times and is still there' or '')
                    .. (beside and ', beside ' .. beside or '')
            end
            add({ Key = key .. chosen.Name, Text = 'surface ' .. new[layer] .. ' (' .. layer .. chosen.Name .. ')',
                Run = function()
                    Osi.RemoveSurfaceLayerAtPosition(chosen.At[1], chosen.At[2], chosen.At[3], layer, chosen.Radius)
                end })
        end
    end
    return true
end

local STEPS = { ['saved state'] = savedStep, items = itemStep, characters = characterStep }

-- The steps that undo every one of `changes`, sorted, or nil and the rule that left one of them
-- without an exact way back. `facts` holds the first reading by its labels, `undone` the keys of
-- the steps that already ran.
function Restore.Plan(changes, frame, facts, undone)
    if changes == nil or #changes == 0 then return nil, 'a fact that is not a list has no way back' end
    local steps, seen, cells, grid = {}, {}, 0, nil
    local function add(step)
        if not seen[step.Key] then seen[step.Key] = true; steps[#steps + 1] = step end
    end
    for _, change in ipairs(changes) do
        if change.Label == 'surfaces' then
            cells = cells + 1
            if cells > Restore.SURFACE_CELLS then return nil, 'more than ' .. Restore.SURFACE_CELLS .. ' tiles changed' end
            grid = grid or { Near = scanned(facts.surfaces) }
            local ok, why = surfaceSteps(change, facts.surfaces, grid, undone, add)
            if not ok then return nil, why end
        else
            local rule = STEPS[change.Label]
            if not rule then return nil, change.Label .. ' has no way back' end
            local step, why = rule(change, frame)
            if not step then return nil, why end
            add(step)
        end
    end
    for _, step in ipairs(steps) do
        if undone[step.Key] then return nil, step.Text .. ' was undone once and is there again or still' end
    end
    table.sort(steps, function(a, b) return a.Key < b.Key end)
    return steps
end

function Restore.Signature(steps)
    local keys = {}
    for index, step in ipairs(steps) do keys[index] = step.Key end
    return table.concat(keys, '\n')
end

-- Each thing that was undone, with how often: "item LOOT_Gold_A ...; surface Blood (Ground) x12".
function Restore.Describe(steps)
    local counts, order = {}, {}
    for _, step in ipairs(steps) do
        if counts[step.Text] == nil then counts[step.Text] = 0; order[#order + 1] = step.Text end
        counts[step.Text] = counts[step.Text] + 1
    end
    for index, text in ipairs(order) do
        if counts[text] > 1 then order[index] = text .. ' x' .. counts[text] end
    end
    return (table.concat(order, '; '):gsub('%s+', ' '):sub(1, Restore.TEXT))
end

return Restore
