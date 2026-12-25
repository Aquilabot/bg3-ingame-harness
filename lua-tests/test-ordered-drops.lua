-- A creature lets go of several things, one after another. The double serves one drop per creature at
-- a time and forgets the others, as BG3 does.
local LUA = 'mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/Server/'
local OrderedDrops = dofile(LUA .. 'OrderedDrops.lua')
local A, B = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb'
local count = 0
local function test(name, run)
    local ok, failure = xpcall(run, debug.traceback)
    if not ok then error(name .. ': ' .. tostring(failure), 0) end
    count = count + 1
end

-- Items: where each thing is, a creature or 'ground'. Sticky does not fall, Fixed goes to no bag
-- either, and Worn is equipped.
local function world()
    local w = { Items = {}, Sticky = {}, Fixed = {}, Worn = {}, Now = 0, Timers = {}, Asked = {}, Warnings = {}, Unequipped = {} }
    local dropping = {}
    local function later(ms, fn) w.Timers[#w.Timers + 1] = { At = w.Now + ms, Fn = fn } end
    function w.Run(ms)
        local limit = w.Now + ms
        while true do
            local index
            for i, row in ipairs(w.Timers) do
                if row.At <= limit and (index == nil or row.At < w.Timers[index].At) then index = i end
            end
            if index == nil then break end
            local row = table.remove(w.Timers, index)
            w.Now = row.At
            row.Fn()
        end
        w.Now = limit
    end
    local function move(item, place, stays)
        local owner = w.Items[item]
        later(60, function()
            if place == 'ground' then dropping[owner] = nil end
            if w.Items[item] == owner and not stays[item] then w.Items[item] = place end
        end)
    end
    Osi = {
        Exists = function(item) return not w.Unloaded and w.Items[item] and 1 or 0 end,
        GetFirstInventoryOwnerCharacter = function(item)
            local owner = w.Items[item]
            if owner == 'ground' then return '00000000-0000-0000-0000-000000000000' end
            return owner and 'S_Someone_' .. owner:upper()
        end,
        IsEquipped = function(item) return w.Worn[item] and 1 or 0 end,
        Unequip = function(_, item) w.Unequipped[#w.Unequipped + 1] = item; w.Worn[item], w.Sticky[item] = nil, nil end,
        Drop = function(item)
            w.Asked[#w.Asked + 1] = item
            local owner = w.Items[item]
            if not dropping[owner] then dropping[owner] = true; move(item, 'ground', w.Sticky) end
        end,
    }
    Ext = { Timer = { WaitFor = later }, Utils = { PrintWarning = function(text) w.Warnings[#w.Warnings + 1] = text end } }
    function w.Carry(actor, ...) for _, item in ipairs({ ... }) do w.Items[item] = actor end end
    function w.Of(actor)
        local list = {}
        for item, owner in pairs(w.Items) do if owner == actor then list[#list + 1] = item end end
        table.sort(list)
        return list
    end
    function w.Give(item) move(item, B, w.Fixed) end
    w.Drops = OrderedDrops.Create(OrderedDrops.Native(function() return w.Unloaded == true end))
    return w
end

test('the double keeps the second of two drops asked at once, as BG3 does', function()
    local w = world()
    w.Carry(A, 'one', 'two')
    Osi.Drop('one'); Osi.Drop('two')
    w.Run(5000)
    assert(w.Items.one == 'ground' and w.Items.two == A)
end)
test('several things fall one after another, each with one order', function()
    local w, left = world(), {}
    w.Carry(A, 'one', 'two', 'three')
    for _, item in ipairs({ 'one', 'two', 'three' }) do w.Drops:Ask(item, function(gone) left[item] = gone end) end
    w.Run(2000)
    for _, item in ipairs({ 'one', 'two', 'three' }) do assert(w.Items[item] == 'ground' and left[item] == true, item) end
    assert(#w.Asked == 3 and #w.Warnings == 0 and #w.Timers == 0, 'a served order was repeated')
end)
test('two creatures do not wait for each other', function()
    local w = world()
    w.Carry(A, 'one'); w.Carry(B, 'two')
    w.Drops:Ask('one'); w.Drops:Ask('two')
    w.Run(99)
    assert(w.Items.one == 'ground' and w.Items.two == 'ground')
end)
test('an order that BG3 did not serve is given again, and what is worn is taken off first', function()
    local w = world()
    w.Carry(A, 'one')
    w.Worn.one, w.Sticky.one = true, true
    w.Drops:Ask('one')
    w.Run(4000)
    assert(w.Items.one == 'ground' and #w.Unequipped == 1 and #w.Asked == 2, #w.Asked)
end)
test('what does not fall is given up in five seconds and the next one is served', function()
    local w, left = world(), {}
    w.Carry(A, 'one', 'two')
    w.Sticky.one = true
    w.Drops:Ask('one', function(gone) left.one = gone end)
    w.Drops:Ask('two', function(gone) left.two = gone end)
    w.Run(OrderedDrops.LIMIT_MS + 500)
    assert(left.one == false and left.two == true and w.Items.two == 'ground' and #w.Warnings == 1)
end)
test('an item that nobody carries has already left', function()
    local w, left = world(), nil
    w.Carry('ground', 'one')
    w.Drops:Ask('one', function(gone) left = gone end)
    assert(left == true and #w.Asked == 0 and #w.Timers == 0)
end)
test('an item that fell and was picked up again is not ordered twice', function()
    local w = world()
    w.Carry(A, 'one')
    w.Drops:Ask('one')
    w.Drops:Fell('one')
    w.Run(3000)
    assert(#w.Asked == 1 and #w.Timers == 0)
end)
test('a creature is emptied, with what it receives meanwhile', function()
    local w, kept = world(), nil
    w.Carry(A, 'one', 'two')
    w.Drops:Empty(function() return w.Of(A) end, w.Give, function(value) kept = value end)
    w.Run(80)
    w.Carry(A, 'three')
    w.Run(2000)
    assert(kept == 0 and #w.Of('ground') == 3)
end)
test('after the first thing that does not fall the rest goes to another bag', function()
    local w, kept = world(), nil
    w.Carry(A, 'one', 'two', 'three')
    w.Sticky, w.Fixed = { one = true, two = true, three = true }, { three = true }
    w.Drops:Empty(function() return w.Of(A) end, w.Give, function(value) kept = value end)
    w.Run(20000)
    assert(w.Items.one == B and w.Items.two == B and w.Items.three == A and kept == 1)
end)
test('a level that is not in play does not say that everything fell', function()
    local w, answers = world(), 0
    w.Carry(A, 'one', 'two')
    w.Drops:Ask('one', function() answers = answers + 1 end)
    w.Drops:Ask('two', function() answers = answers + 1 end)
    w.Unloaded = true
    w.Run(5000)
    assert(answers == 0 and #w.Timers == 0)
    w.Unloaded = nil
    w.Drops:Ask('two', function() answers = answers + 1 end)
    w.Run(1000)
    assert(answers == 1 and w.Items.two == 'ground')
end)
test('an error in the queue of a creature does not leave it closed', function()
    local w = world()
    w.Carry(A, 'one')
    local drop = Osi.Drop
    Osi.Drop = function() error('no') end
    w.Drops:Ask('one')
    assert(#w.Warnings == 1 and #w.Timers == 0)
    Osi.Drop = drop
    w.Drops:Ask('one')
    w.Run(1000)
    assert(w.Items.one == 'ground')
end)
test('a rush asks for everything in the same tick and again for what stayed', function()
    local w, kept, orders = world(), nil, {}
    w.Carry(A, 'one', 'two', 'three')
    -- BG3 loses the first order of one of them.
    w.Drops:Rush(A, function() return w.Of(A) end, function(item, waited)
        orders[#orders + 1] = { Item = item, At = w.Now }
        if item ~= 'two' or waited > 0 then w.Give(item) end
    end, function(value) kept = value end)
    assert(#orders == 3 and orders[3].At == 0, 'the orders wait for each other')
    w.Run(300)
    assert(kept == 0 and #w.Of(B) == 3 and #w.Timers == 0)
end)
test('a rush asks in every tick at first, then slower, and ends', function()
    local w, at, heard = world(), {}, {}
    w.Carry(A, 'one')
    w.Fixed.one = true
    local function rush(index)
        w.Drops:Rush(A, function() return w.Of(A) end, function() at[#at + 1] = w.Now end, function(kept) heard[index] = kept end)
    end
    rush(1); rush(2)
    w.Run(10000)
    assert(at[2] == OrderedDrops.TICK_MS and at[#at] - at[#at - 1] == OrderedDrops.RUSH_MS)
    assert(#at == OrderedDrops.RUSH_MS / OrderedDrops.TICK_MS + OrderedDrops.LIMIT_MS / OrderedDrops.RUSH_MS - 1, #at)
    assert(heard[1] == 1 and heard[2] == 1 and #w.Timers == 0, 'one creature has one rush, and both hear its end')
end)
test('a rush survives an order that raises, and an error of its list or a level that leaves gives it up', function()
    local w, kept, ended = world(), nil, 0
    w.Carry(A, 'one', 'two')
    w.Drops:Rush(A, function() return w.Of(A) end, function(item, waited)
        if item == 'one' and waited == 0 then error('no') end
        w.Give(item)
    end, function(value) kept = value end)
    w.Run(200)
    assert(kept == 0 and #w.Of(B) == 2 and #w.Warnings == 1)
    w.Drops:Rush(A, function() error('gone') end, w.Give, function() ended = ended + 1 end)
    w.Carry(A, 'three'); w.Unloaded = true
    w.Drops:Rush(A, function() return { 'three' } end, w.Give, function() ended = ended + 1 end)
    assert(ended == 0 and #w.Warnings == 2 and #w.Timers == 0)
    w.Unloaded = nil
    w.Drops:Rush(A, function() return w.Of(A) end, w.Give, function() ended = ended + 1 end)
    w.Run(200)
    assert(ended == 1 and w.Items.three == B, 'the rush of the creature stayed closed')
end)
print('Ordered drops: ' .. count .. ' tests passed')
