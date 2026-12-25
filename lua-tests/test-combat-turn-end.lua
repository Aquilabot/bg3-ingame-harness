-- Server/CombatTurnEnd.lua through fixture:EndCombatTurn. The double ends turns as BG3 did in the game:
-- Osi.EndTurn closes the turn of the host and of an NPC and only marks the actions of a converted player
-- as completed, a replicated RequestedEndTurn closes that one, and players that share a place in the
-- order keep their turns until all of them have asked.
local LUA = 'mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/Server/'
local TurnOrder = dofile('lua-tests/fixtures/turn-order.lua')
local HOST, ONE, TWO, FOE = '10000000-0000-4000-8000-000000000001', '10000000-0000-4000-8000-000000000002',
    '10000000-0000-4000-8000-000000000003', '10000000-0000-4000-8000-000000000004'
local count = 0
local function test(name, run)
    local ok, failure = xpcall(run, debug.traceback)
    if not ok then error(name .. ': ' .. tostring(failure), 0) end
    count = count + 1
end

-- order: the places of a round, each one a list of creatures. The first place has the turn.
local function world(order)
    local w = { Now = 0, Timers = {}, Errors = {}, Asks = {}, Told = {}, Deaf = 0, Place = 1, Entities = {}, Combat = true, Windows = {} }
    local listeners, sessions = {}, {}
    local function wait(ms, fn) w.Timers[#w.Timers + 1] = { At = w.Now + ms, Fn = fn, Id = #w.Timers + 1 }; return #w.Timers end
    function w.Run(ms)
        local limit = w.Now + ms
        while true do
            local first
            for _, row in ipairs(w.Timers) do if not row.Done and row.At <= limit and (first == nil or row.At < first.At) then first = row end end
            if first == nil then break end
            w.Now, first.Done = first.At, true
            first.Fn()
        end
        w.Now = limit
    end
    local function begin()
        for _, id in ipairs(order[w.Place]) do
            w.Entities[id].TurnBased = { IsActiveCombatTurn = true, RequestedEndTurn = false, TurnActionsCompleted = false }
        end
    end
    -- Closes the place in course once everybody in it has asked. The next turn starts before the end is told.
    local function close()
        local members = order[w.Place]
        for _, id in ipairs(members) do if not w.Entities[id].Ends then return end end
        for _, id in ipairs(members) do w.Entities[id].Ends = nil; w.Entities[id].TurnBased.IsActiveCombatTurn = false end
        w.Place = w.Place % #order + 1
        begin()
        for _, id in ipairs(members) do w.Told[#w.Told + 1] = id; for _, fn in ipairs(listeners.TurnEnded) do fn('Template_' .. id) end end
        if w.Quick and order[w.Place][1] == FOE then w.Quick = nil; w.Entities[FOE].Ends = true; close() end
    end
    local function asked(way, id)
        w.Asks[#w.Asks + 1] = { Way = way, Actor = id, At = w.Now }
        if w.Deaf > 0 then w.Deaf = w.Deaf - 1; return end
        wait(50, function() if w.Entities[id].TurnBased.IsActiveCombatTurn then w.Entities[id].Ends = true; close() end end)
    end
    w.Ask = asked
    for _, id in ipairs({ HOST, ONE, TWO, FOE }) do
        w.Entities[id] = { Uuid = id, TurnBased = { IsActiveCombatTurn = false }, CombatParticipant = { CombatHandle = 'combat' },
            Replicate = function(self, component)
                assert(component == 'TurnBased')
                if self.TurnBased.RequestedEndTurn then asked('flag', id) end
            end }
    end
    Mods = { BG3InGameHarness = { InterruptProbe = { Windows = function(id) return w.Windows[id] or {} end } } }
    Osi = { GetHostCharacter = function() return HOST end, IsPlayer = function(id) return id == FOE and 0 or 1 end,
        IsInCombat = function() return w.Combat and 1 or 0 end, IsInForceTurnBasedMode = function() return 0 end,
        EndTurn = function(id)
            if id == ONE or id == TWO then w.Entities[id].TurnBased.TurnActionsCompleted = true else asked('story', id) end
        end }
    Ext = { Events = { SessionLoaded = { Subscribe = function(_, fn) sessions[#sessions + 1] = fn end } },
        Osiris = { RegisterListener = function(name, arity, _, fn)
            assert(name == 'TurnEnded' and arity == 1)
            listeners[name] = listeners[name] or {}; table.insert(listeners[name], fn)
        end },
        Entity = { HandleToUuid = function(entity) return entity.Uuid end, Get = function(id)
            if id ~= 'combat' then return w.Entities[id] end
            local groups = {}
            for index, members in ipairs(order) do
                groups[index] = { Members = {} }
                for position, member in ipairs(members) do groups[index].Members[position] = { Entity = w.Entities[member] } end
            end
            return { TurnOrder = TurnOrder(groups) }
        end },
        Timer = { MonotonicTime = function() return w.Now end, WaitForRealtime = wait, WaitFor = wait, Cancel = function(id) w.Timers[id].Done = true end },
        Utils = { Print = function() end } }
    Mods.BG3InGameHarness.EntityIdentity = dofile(LUA .. 'EntityIdentity.lua')
    Mods.BG3InGameHarness.CombatTurnEnd = dofile(LUA .. 'CombatTurnEnd.lua')
    local Fixture = dofile(LUA .. 'RuntimeFixture.lua')
    for _, fn in ipairs(sessions) do fn(); fn() end
    begin()
    w.Fixture = Fixture.Create({ Defer = function() end, DeferCheck = function() end, Error = function(_, code, text) w.Errors[#w.Errors + 1] = code .. ': ' .. text end })
    function w.End(actors, timeoutMs) w.Fixture:EndCombatTurn(actors, function() w.Ready = (w.Ready or 0) + 1; w.ReadyAt = w.Now end, timeoutMs) end
    return w
end

test('the turn of a converted player ends with one replicated flag', function()
    local w = world({ { ONE }, { FOE } })
    Osi.EndTurn(ONE); w.Run(3000)
    assert(#w.Told == 0 and w.Entities[ONE].TurnBased.TurnActionsCompleted, 'the double ends that turn by Osiris')
    w.End(ONE); w.Run(1000)
    assert(w.Ready == 1 and #w.Asks == 1 and w.Asks[1].Way == 'flag' and w.Told[1] == ONE and #w.Errors == 0, tostring(w.Errors[1]))
end)
test('the turns of the host and of an NPC end by Osi.EndTurn', function()
    for _, actor in ipairs({ HOST, FOE }) do
        local w = world({ { actor }, { ONE } })
        w.End('Template_' .. actor); w.Run(1000)
        assert(w.Ready == 1 and #w.Asks == 1 and w.Asks[1].Way == 'story' and w.Asks[1].Actor == actor)
    end
end)
test('players that share a place end together', function()
    local w = world({ { ONE, TWO }, { FOE } })
    w.End({ ONE, TWO }); w.Run(1000)
    assert(w.Ready == 1 and #w.Asks == 2 and #w.Told == 2 and #w.Errors == 0, 'both asked once, and one callback')
end)
test('a shared turn says who holds it', function()
    local w = world({ { ONE, TWO }, { FOE } })
    w.Windows[ONE] = { {} }
    w.End(ONE); w.Run(14000)
    local flags = w.Entities[ONE].TurnBased
    assert(w.Ready == nil and #w.Errors == 0 and #w.Told == 0 and flags.IsActiveCombatTurn and flags.RequestedEndTurn, 'the turn is still held')
    w.Run(2000)
    assert(#w.Errors == 1 and w.Errors[1] == 'fixture-readiness-error: Combat turn ended: BG3 kept the turn of ' .. ONE .. ' open after 11 request(s): '
        .. TWO .. ' shares its place in the order and did not end its turn; 1 reaction window(s) wait for an answer', tostring(w.Errors[1]))
    assert(w.Ready == nil)
end)
test('only the one that has not asked is named', function()
    local w = world({ { ONE, TWO, HOST }, { FOE } })
    w.End({ ONE, TWO }, 2000); w.Run(4000)
    assert(#w.Errors == 1 and w.Errors[1]:find('): ' .. HOST .. ' shares its place', 1, true), tostring(w.Errors[1]))
end)
test('a creature that leaves the fight has no turn left', function()
    for _, leaves in ipairs({ function(w) w.Combat = false end, function(w) w.Entities[ONE] = nil end }) do
        local w = world({ { ONE }, { FOE } })
        w.Deaf = 99
        w.End(ONE); w.Run(1000); assert(w.Ready == nil)
        leaves(w); w.Run(200)
        assert(w.Ready == 1 and #w.Errors == 0, tostring(w.Errors[1]))
    end
end)
test('a shared turn goes on when the other one asks later', function()
    local w = world({ { ONE, TWO }, { FOE } })
    w.End(ONE); w.Run(4000); assert(w.Ready == nil)
    w.Fixture:EndCombatTurn(TWO, function() end); w.Run(500)
    assert(w.Ready == 1 and #w.Errors == 0, tostring(w.Errors[1]))
end)
test('a creature of another place is not named', function()
    local w = world({ { ONE }, { TWO }, { FOE } })
    w.Deaf, w.Entities[TWO].TurnBased = 99, { IsActiveCombatTurn = true, RequestedEndTurn = false }
    w.End(ONE, 2000); w.Run(4000)
    assert(#w.Errors == 1 and w.Errors[1]:find('after 2 request(s): nothing that the harness can name holds it', 1, true), tostring(w.Errors[1]))
end)
test('the request waits for the cast of its actor, and is made again when BG3 drops it', function()
    local w = world({ { ONE }, { FOE } })
    w.Entities[ONE].SpellCastIsCasting, w.Deaf = {}, 1
    w.End(ONE); w.Run(2000); assert(#w.Asks == 0, 'asked during a cast')
    w.Entities[ONE].SpellCastIsCasting = nil; w.Run(1000); assert(#w.Asks == 1 and w.Ready == nil)
    w.Run(1500)
    assert(#w.Asks == 2 and w.Asks[2].At - w.Asks[1].At == 1500 and w.Ready == 1, 'one more request')
    w = world({ { ONE }, { FOE } })
    w.Entities[ONE].SpellCastIsCasting = {}
    w.End(ONE, 1000); w.Run(2000)
    assert(w.Errors[1]:find('after 0 request(s): its cast did not end', 1, true), tostring(w.Errors[1]))
end)
test('the next turn of the same actor is left alone', function()
    local w = world({ { ONE }, { FOE } })
    w.Quick = true
    w.End(ONE); w.Run(5000)
    assert(w.Entities[ONE].TurnBased.IsActiveCombatTurn and #w.Told == 2, 'the foe passed at once and its turn is back')
    assert(w.Ready == 1 and w.ReadyAt == 100 and #w.Asks == 1, 'its second turn was ended too')
end)
test('only an open combat turn can be ended', function()
    local w = world({ { ONE }, { FOE } })
    local function refuses(text, ...)
        local ok, failure = pcall(w.Fixture.EndCombatTurn, w.Fixture, ...)
        assert(not ok and tostring(failure):find(text, 1, true), tostring(failure))
    end
    refuses('no open combat turn: ' .. FOE, FOE, function() end)
    refuses('no open combat turn: ' .. FOE, { ONE, FOE }, function() end)
    refuses('1 to 16 UUIDs and a callback', ONE)
    refuses('1 to 16 UUIDs and a callback', {}, function() end)
    -- Force Turn Based has the same flag and its own way out (EndForceTurnBasedTurn).
    w.Combat = false; refuses('no open combat turn: ' .. ONE, ONE, function() end)
    assert(#w.Asks == 0)
end)
print('Combat turn end: ' .. count .. ' tests passed')
