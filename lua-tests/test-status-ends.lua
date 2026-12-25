-- The end of a status that was applied again while it was active. The double tells a renewal as BG3
-- does: StatusApplied of the new row and then StatusRemoved of the old one.
local LUA = 'mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/Server/'
local Ends = dofile(LUA .. 'StatusEnds.lua')
local count = 0
local function test(name, run)
    local ok, failure = xpcall(run, debug.traceback)
    if not ok then error(name .. ': ' .. tostring(failure), 0) end
    count = count + 1
end

-- `late` leaves the active flag of a new row at 0 while its events are heard. `component` is the one
-- that carries the statuses of the object.
local function world(late, component)
    local w = { Rows = {}, Heard = {} }
    local function find(status)
        for _, row in ipairs(w.Rows) do if row.StatusId == status and not row.RequestDelete then return row end end
    end
    local function sweep()
        for index = #w.Rows, 1, -1 do if w.Rows[index].RequestDelete then table.remove(w.Rows, index) end end
    end
    local function removed(status) w.Heard[#w.Heard + 1] = Ends.Replaced('actor', status) end
    function w.Apply(status)
        local old, row = find(status), { StatusId = status, Active = not late }
        if old then old.RequestDelete, old.Active = true, false end
        table.insert(w.Rows, row)
        if old then removed(status) end
        row.Active = true
        sweep()
    end
    function w.Remove(status)
        local row = find(status)
        row.RequestDelete, row.Active = true, false
        removed(status)
        sweep()
    end
    Osi = {
        HasActiveStatus = function(_, status) local row = find(status); return row and row.Active and 1 or 0 end,
        -- BG3 still counts a row that is on its way out.
        HasAppliedStatus = function(_, status)
            for _, row in ipairs(w.Rows) do if row.StatusId == status then return 1 end end
            return 0
        end,
    }
    Ext = { Entity = { Get = function(object)
        if object == 'actor' then return { [component or 'ServerCharacter'] = { StatusManager = { Statuses = w.Rows } } } end
    end } }
    return w
end

for label, late in pairs({ ['at once'] = false, ['a moment later'] = true }) do
    test('a renewed status is not an end when its flag rises ' .. label, function()
        for _, component in ipairs({ 'ServerCharacter', 'ServerItem' }) do
            local w = world(late, component)
            w.Apply('X'); w.Apply('X'); w.Apply('X'); w.Remove('X')
            assert(#w.Heard == 3 and w.Heard[1] == true and w.Heard[2] == true and w.Heard[3] == false, component)
        end
    end)
    test('another status does not keep the ended one alive when the flag rises ' .. label, function()
        local w = world(late)
        w.Apply('X'); w.Apply('Y'); w.Remove('X')
        assert(#w.Heard == 1 and w.Heard[1] == false)
    end)
end
test('nothing, and an object that is gone, have no other row', function()
    world(false).Apply('X')
    assert(Ends.Replaced(nil, 'X') == false and Ends.Replaced('actor', nil) == false and Ends.Replaced('actor', 'Y') == false)
    Osi.HasActiveStatus = function() return 0 end
    assert(Ends.Replaced('elsewhere', 'X') == false)
end)
print('Status ends: ' .. count .. ' tests passed')
