-- BG3 serves one Osi.Drop per creature at a time and forgets the others without a word: a creature
-- that has to let go of two swords drops the first and keeps the second. So the things of one
-- creature fall one after another, and an order that BG3 did not serve is given again.
-- api: Exists(item), Owner(item), Drop(item, waited), After(ms, fn), Warn(text), and optionally
-- Paused(): while a level changes BG3 answers that nothing exists, so the queue of a creature is
-- given up there and whoever asked asks again. OrderedDrops.Native builds one over Osiris.
-- A creature that is about to be gone has no time for that: Rush asks for everything at once.
local OrderedDrops = { STEP_MS = 100, AGAIN_MS = 1000, LIMIT_MS = 5000, RUSH_MS = 200, TICK_MS = 20 }
local NOBODY = '00000000-0000-0000-0000-000000000000'

function OrderedDrops.Create(api)
    local drops, queues, rushes = {}, {}, {}
    local function step(owner)
        local queue = queues[owner]
        if queue == nil then return end
        if api.Paused and api.Paused() then queues[owner] = nil; return end
        local row = queue[1]
        while row do
            local held = not row.Fallen and api.Exists(row.Item) and api.Owner(row.Item) == owner
            if held and row.Waited < OrderedDrops.LIMIT_MS then break end
            if held then api.Warn(owner .. ' did not let go of ' .. row.Item) end
            table.remove(queue, 1)
            if row.Done then row.Done(not held) end
            row = queue[1]
        end
        if row == nil then queues[owner] = nil; return end
        if row.Waited % OrderedDrops.AGAIN_MS == 0 then row.Order(row.Item, row.Waited) end
        row.Waited = row.Waited + OrderedDrops.STEP_MS
        api.After(OrderedDrops.STEP_MS, function() drops:Step(owner) end)
    end
    -- An error gives the queue up: one that stays without its timer would take orders for ever and
    -- serve none.
    function drops:Step(owner)
        local ok, err = pcall(step, owner)
        if not ok then queues[owner] = nil; api.Warn(tostring(err)) end
    end
    -- Orders an item out of the hands or the bags of whoever carries it. `done(left)` hears whether
    -- it left, and `order(item, waited)` replaces the fall.
    function drops:Ask(item, done, order)
        local owner = api.Owner(item)
        if owner == nil then if done then done(true) end; return end
        local row = { Item = item, Waited = 0, Done = done, Order = order or api.Drop }
        local queue = queues[owner]
        if queue then queue[#queue + 1] = row; return end
        queues[owner] = { row }
        self:Step(owner)
    end
    -- Everything that `items()` finds falls, and what comes meanwhile too. A creature that keeps one
    -- thing may keep all of them, so from then on the rest goes with `give(item, waited)`, to the bag
    -- of somebody else. `done(kept)` hears how many things did neither.
    function drops:Empty(items, give, done)
        local asked, giving = {}, false
        local function nextItem()
            local kept = 0
            for _, item in ipairs(items()) do
                if asked[item] == nil and not giving then
                    asked[item] = 'fall'
                    return self:Ask(item, function(left) giving = giving or not left; nextItem() end)
                elseif asked[item] ~= 'give' then
                    asked[item] = 'give'
                    return self:Ask(item, nextItem, give)
                end
                kept = kept + 1
            end
            done(kept)
        end
        nextItem()
    end
    -- Everything that `items()` finds goes with `give(item, waited)` in this tick, for a creature that dies
    -- or is taken off the board now. BG3 can lose one of several orders of a tick, so what is still there
    -- is asked for again: in every tick while the body may still lie there (RUSH_MS), then every RUSH_MS.
    -- One creature has one rush, and a second one only adds its `done(kept)`.
    function drops:Rush(creature, items, give, done)
        local row = rushes[creature]
        if row then row[#row + 1] = done; return end
        row = { done }
        rushes[creature] = row
        local push
        local function round(waited)
            if api.Paused and api.Paused() then rushes[creature] = nil; return end
            local left = items()
            if #left == 0 or waited >= OrderedDrops.LIMIT_MS then
                rushes[creature] = nil
                for _, heard in ipairs(row) do heard(#left) end
                return
            end
            for _, item in ipairs(left) do
                local ok, err = pcall(give, item, waited)
                if not ok then api.Warn(tostring(err)) end
            end
            local pause = waited < OrderedDrops.RUSH_MS and OrderedDrops.TICK_MS or OrderedDrops.RUSH_MS
            api.After(pause, function() push(waited + pause) end)
        end
        function push(waited)
            local ok, err = pcall(round, waited)
            if not ok then rushes[creature] = nil; api.Warn(tostring(err)) end
        end
        push(0)
    end
    -- The item reached the ground: whoever picks it up again keeps it, unless a new order comes.
    function drops:Fell(item)
        for _, queue in pairs(queues) do
            for _, row in ipairs(queue) do if row.Item == item then row.Fallen = true end end
        end
    end
    return drops
end

-- The api over Osiris. Osi is read when a drop is asked: its fields are nil while a bootstrap runs.
-- An equipped item falls straight from the hand; one that did not is taken off before it is asked again.
function OrderedDrops.Native(paused)
    return {
        Exists = function(item) return Osi.Exists(item) == 1 end,
        Owner = function(item)
            local owner = Osi.GetFirstInventoryOwnerCharacter(item)
            local id = type(owner) == 'string' and owner:match('%x+%-%x+%-%x+%-%x+%-%x+$')
            return id and id ~= NOBODY and id:lower() or nil
        end,
        Drop = function(item, waited)
            if waited > 0 and Osi.IsEquipped(item) == 1 then
                Osi.Unequip(Osi.GetFirstInventoryOwnerCharacter(item), item)
            else
                Osi.Drop(item)
            end
        end,
        After = function(ms, fn) Ext.Timer.WaitFor(ms, fn) end,
        Paused = paused,
        Warn = function(text) Ext.Utils.PrintWarning('[BG3 In-Game Harness ordered drops] ' .. text) end,
    }
end

return OrderedDrops
