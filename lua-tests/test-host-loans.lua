-- What a scenario lends to the host (HostLoans.lua): alone, over the shapes BG3 leaves a pool in, and
-- through the real RuntimeFixture and CombatTurnClock over a host that BG3 and a rules mod treat as they
-- did in the game (lua-tests/fixtures/host-lending.lua).
local CORE = 'mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/Server/'
local common = assert(loadfile('lua-tests/test-combat-turn-clock.lua'))('--fixture-module')
local lend = dofile('lua-tests/fixtures/host-lending.lua')
local cases = 0
local function check(value, message) cases = cases + 1; assert(value, message) end
local POOL, SLOT, BA = '99999999-2222-3333-4444-555555555555', 'd136c5d9-0ff0-43da-acce-a74a07f8d6bf', '420c8df5-45c2-4253-93c2-7ec44e127930'

-- ------------------------------------------------------------------ the loan alone
local world
local calls = {}
Mods = { BG3InGameHarness = { EntityIdentity = { Canonical = function(value) return tostring(value):lower() end } } }
Osi = { SetHitpoints = function(actor, value) calls[#calls + 1] = 'hp ' .. actor .. ' ' .. value; world.Hp = value end,
    RemoveStatus = function(actor, status) calls[#calls + 1] = 'status ' .. actor .. ' ' .. status; world.Statuses = {} end }
Ext = { Json = { Stringify = function() return '{}' end }, Utils = { Print = function(text) calls[#calls + 1] = text end },
    Timer = { MonotonicTime = function() return world.Now end },
    Entity = { Get = function(actor)
        assert(actor == 'host')
        return { Health = { Hp = world.Hp, MaxHp = world.MaxHp, TemporaryHp = 0, MaxTemporaryHp = 0 }, ActionResources = { Resources = world.Resources },
            ServerCharacter = { StatusManager = { Statuses = world.Statuses } } }
    end } }
Mods.BG3InGameHarness.HostPools = dofile(CORE .. 'HostPools.lua')
local Loans = dofile(CORE .. 'HostLoans.lua')
Loans.WoundedStatus, Loans.MarkPattern = 'EXAMPLE_WOUNDED', '^EXAMPLE_%u+_INIT$'
local function rows(...)
    local result = {}
    for _, row in ipairs({ ... }) do result[#result + 1] = { Level = row[1], Amount = row[2], MaxAmount = row[3] } end
    return result
end
local function fresh() world = { Now = 0, Hp = 14, MaxHp = 14, Statuses = { { StatusId = 'OWN', StatusHandle = 1 } },
    Resources = { [BA] = rows({ 0, 1, 1 }), [SLOT] = rows({ 1, 0.1, 0.1 }) } }; calls = {} end
-- A snapshot of the clock: the plain host with these differences.
local function snapshot(change)
    local value = { Health = { 14, 14, 0, 0 }, Casting = false, Statuses = { { Id = 'OWN', Handle = '1' } },
        Resources = { [BA] = rows({ 0, 1, 1 }), [SLOT] = rows({ 1, 0.1, 0.1 }) } }
    if change then change(value) end
    return value
end
local function add(id, handle) return function(v) v.Statuses[#v.Statuses + 1] = { Id = id, Handle = handle or '9' } end end

-- A lent pool is back in every shape that BG3 leaves it in, and one that stayed is named.
fresh()
local loan = Loans.Open('host'); loan:Lent({ Boosts = 'ActionResource(SpellSlot,1,4)' })
local before = snapshot(function(v) v.Resources[POOL] = rows({ 0, 1, 1 }); v.Resources[SLOT] = rows({ 1, 0.1, 0.1 }, { 4, 1, 1 }) end)
for _, left in ipairs({ false, {}, rows({ 0, 0, 0 }) }) do
    local current, base, owed = loan:Return(snapshot(function(v)
        v.Resources[POOL] = left or nil; v.Resources[SLOT] = rows({ 1, 0.09999999999999998, 0.1 }, { 4, 0, 0 })
    end), before)
    check(owed == nil, owed)
    check(current.Resources[POOL] == nil and base.Resources[POOL] == nil and #base.Resources[SLOT] == 1, 'the loan leaves the baseline')
    check(current.Resources[SLOT][1].Amount == 0.1 and #current.Resources[SLOT] == 1, 'a residue is handed over as what it was')
end
check(#before.Resources[POOL] == 1 and #calls == 1 and calls[1]:find('[BG3 In-Game Harness host loan]', 1, true), 'the baseline of the caller stays, and the return is printed once')
for _, left in ipairs({ rows({ 0, 1, 1 }), rows({ 0, 0, 1 }), rows({ 0, 0, 0 }, { 1, 1, 1 }) }) do
    local _, _, owed = loan:Return(snapshot(function(v) v.Resources[POOL] = left end), before)
    check(owed and owed:find('lent pool not returned: ' .. POOL, 1, true), 'a pool that stayed passed')
end
for _, left in ipairs({ rows({ 1, 0.1, 0.1 }, { 4, 0, 1 }), rows({ 1, 0, 0.1 }), {} }) do
    local _, _, owed = loan:Return(snapshot(function(v) v.Resources[SLOT] = left end), before)
    check(owed and owed:find('lent pool not returned: ' .. SLOT, 1, true), 'a slot that did not come back passed')
end
-- What was not lent is left as it is for the validator: a spent bonus action is still a difference.
do
    local current, base, owed = loan:Return(snapshot(function(v) v.Resources[BA] = rows({ 0, 0, 1 }) end), before)
    check(owed == nil and current.Resources[BA][1].Amount == 0 and base.Resources[BA][1].Amount == 1, 'a spent bonus action was hidden')
end
-- One that was refilled between the loan and the baseline is no loan.
fresh(); world.Resources[BA] = rows({ 0, 0, 1 })
do
    local current, base, owed = Loans.Open('host'):Return(snapshot(), snapshot())
    check(owed == nil and current.Resources[BA][1].Amount == 1 and base.Resources[BA][1].Amount == 1, 'a refilled pool counts as lent')
end

-- Hit points: nothing is paid while the lent maximum is there, because 14 of 114 is a wound.
fresh()
loan = Loans.Open('host'); loan:Lent({ Boosts = 'IncreaseMaxHP(100);RollBonus(Attack,100)' })
before = snapshot(function(v) v.Health = { 114, 114, 0, 0 } end)
do
    local _, _, owed = loan:Return(snapshot(function(v) v.Health = { 86, 114, 0, 0 } end), before)
    check(owed == 'lent maximum hit points not returned: 114, was 14' and #calls == 0, tostring(owed))
    _, _, owed = loan:Return(snapshot(function(v) v.Health = { 5, 14, 0, 0 } end), before)
    check(owed == 'hit points not returned: 5, was 14' and calls[1] == 'hp host 14', tostring(owed))
    local _, base, last = loan:Return(snapshot(), before)
    check(last == nil and base.Health[1] == 14 and base.Health[2] == 14, 'the baseline keeps the lent maximum')
end
-- EXAMPLE_WOUNDED on a host that is whole goes; a host that had it keeps it, and a real wound is no loan.
calls = {}
do
    local _, _, owed = loan:Return(snapshot(add('EXAMPLE_WOUNDED')), before)
    check(owed and owed:find('EXAMPLE_WOUNDED', 1, true) and calls[1] == 'status host EXAMPLE_WOUNDED', 'EXAMPLE_WOUNDED stayed on a whole host')
end
fresh(); world.Statuses = { { StatusId = 'OWN', StatusHandle = 1 }, { StatusId = 'EXAMPLE_WOUNDED', StatusHandle = 9 } }
do
    local current, base, owed = Loans.Open('host'):Return(snapshot(add('EXAMPLE_WOUNDED')), snapshot(add('EXAMPLE_WOUNDED')))
    check(owed == nil and #calls == 0 and #current.Statuses == 2 and #base.Statuses == 2, 'a status of the host was taken')
end
fresh()
do
    local wounded = function(v) v.Health = { 5, 14, 0, 0 }; add('EXAMPLE_WOUNDED')(v) end
    local current, base, owed = Loans.Open('host', snapshot()):Return(snapshot(wounded), snapshot())
    check(owed == nil and #calls == 0 and current.Health[1] == 5 and base.Health[1] == 14 and #current.Statuses == 2, 'the loan healed a wound that it did not make')
end

-- Statuses: one that came with the loan has to leave with it, and one that the loan replaced may
-- be back or not. Anything else is for the validator.
fresh()
loan = Loans.Open('host')
before = snapshot(function(v) v.Statuses = { { Id = 'LENT', Handle = '5' } } end)
do
    local _, _, owed = loan:Return(snapshot(add('LENT', '5')), before)
    check(owed == 'lent status not returned: LENT', tostring(owed))
    for _, back in ipairs({ true, false }) do
        local current, base, last = loan:Return(snapshot(function(v) if not back then v.Statuses = {} end end), before)
        check(last == nil and #current.Statuses == 0 and #base.Statuses == 0, 'a replaced status counts')
    end
    local current = loan:Return(snapshot(add('FOREIGN')), snapshot())
    check(#current.Statuses == 2, 'a foreign status was hidden')
end

-- Still: nothing changed for 600 ms, or 1500 ms once a passive was lent.
for quiet, what in pairs({ [600] = { Boosts = 'ActionResource(SpellSlot,1,4)' }, [1500] = { Passives = true } }) do
    fresh(); loan = Loans.Open('host'); loan:Lent(what)
    check(not loan:Still(), 'the loan is still at once')
    world.Now = quiet - 100; world.Resources[SLOT] = rows({ 1, 0.1, 0.1 }, { 4, 1, 1 })
    check(not loan:Still(), 'the slot arrived now')
    world.Now = 2 * quiet - 101; check(not loan:Still(), 'too early')
    world.Now = 2 * quiet - 100; check(loan:Still(), 'the loan never rests')
end

-- ------------------------------------------------------------------ with the clock
-- The scenario lends and calls Prepare in the same tick.
local function fight(options)
    return common.Run({ NoHostile = true, MaxLoops = 3000, Withdraw = function(s) s.Emit('TurnEnded', s.CurrentTurn) end,
        ValidateActors = function(v, phase, _, s)
            s.Seen = s.Seen or {}
            for _, role in ipairs({ 'Host', 'HostBefore', 'NPC', 'NPCBefore' }) do
                for _, row in ipairs(v[role] and v[role].Statuses or {}) do s.Seen[phase .. ' ' .. row.Id] = true end
            end
            if v.HostBefore then
                -- The scenario's own part: it admits the damage that it asked for.
                if phase ~= 'after-cleanup' and options.Wound then v.Host.Health[1] = v.HostBefore.Health[1] end
                local left, right = v.Host, v.HostBefore
                assert(left.Health[1] == right.Health[1] and left.Health[2] == right.Health[2], 'host health changed')
                assert(Mods.BG3InGameHarness.HostPools.Drift(left.Resources, right.Resources) == nil, 'resource shape changed')
                assert(#left.Statuses == #right.Statuses, 'host statuses changed')
            end
            return true
        end,
        Install = function(s, env) s.Lending = lend(s, env, common.Host, options) end,
        Program = function(ctx, env, s)
            local fixture = ctx:CreateFixture()
            local clock = env.Ext.Require('Server/CombatTurnClock.lua').Create(ctx, fixture, { MaxHandoffs = 1,
                ValidateActors = function() return true end, ValidateActivity = function() return false end })
            local function prepare()
                clock:Prepare(function(prepared)
                    s.Baseline = prepared.Host
                    if options.Late then fixture:Boost(common.Host, options.Late, 'TEST_LATE', common.Host) end
                    fixture:WaitUntil('late loan', function() return s.Now > 3000 end, function()
                        clock:Enter(function(token)
                            if options.Wound then s.Lending.SetHp(options.Wound) end
                            if options.Mark then s.Lending.Apply(options.Mark) end
                            clock:Advance(token, function(last)
                                fixture:WaitUntil('wound seen', function() return s.Now > 4000 end, function()
                                    clock:Withdraw(last, function() ctx:Finish() end)
                                end)
                            end)
                        end)
                    end)
                end)
            end
            if options.Passive then fixture:LendHost({ Passives = true }); env.Osi.AddPassive(common.Host, options.Passive)
                ctx:Defer(function() env.Osi.RemovePassive(common.Host, options.Passive) end) end
            if options.Boosts then fixture:Boost(common.Host, options.Boosts, 'TEST_LOAN', common.Host) end
            prepare()
        end })
end
local function clean(r) return r.Error == nil and r.Actors[common.Host].Health.Hp == 20 and r.Actors[common.Host].Health.MaxHp == 20
    and #r.Actors[common.Host].ServerCharacter.StatusManager.Statuses == 0 end
local function why(r) return tostring(r.CheckMessage or r.Message or r.CleanupFailed or r.Error) end
local r = fight({})
check(clean(r), 'nothing lent: ' .. why(r))
r = fight({ Boosts = 'ActionResource(SpellSlot,1,2)' })
check(clean(r), 'a lent slot: ' .. why(r))
check(math.abs(r.Baseline.Resources[SLOT][2].MaxAmount - 1.1) < 1e-9, 'the baseline was taken before the slot was published')
r = fight({ Boosts = 'IncreaseMaxHP(100)' })
check(clean(r) and r.Baseline.Health[1] == 120, 'a lent maximum: ' .. why(r))
-- The host that falls below half shows EXAMPLE_WOUNDED to no validator and leaves without it.
r = fight({ Boosts = 'IncreaseMaxHP(100)', Wound = 40 })
check(clean(r), 'a wound under a lent maximum: ' .. why(r))
for seen in pairs(r.Seen) do check(not seen:find('EXAMPLE_WOUNDED', 1, true), 'a validator saw ' .. seen) end
r = fight({ Late = 'IncreaseMaxHP(100)', Wound = 9 })
check(not clean(r), 'a maximum that a scenario adds after the baseline and never declares is a difference')
r = fight({ Late = 'ActionResource(SpellSlot,1,5)' })
check(not clean(r), 'a slot that a scenario adds after the baseline is a difference of the run')
r = fight({ Passive = 'TEST_PASSIVE', PassiveStatus = 'TEST_PASSIVE_STATUS' })
check(clean(r) and #r.Baseline.Statuses == 1, 'a lent passive with a status: ' .. why(r))
for kept, options in pairs({ maximum = { Boosts = 'IncreaseMaxHP(100)' }, slot = { Boosts = 'ActionResource(SpellSlot,1,2)' },
    status = { Passive = 'TEST_PASSIVE', PassiveStatus = 'TEST_PASSIVE_STATUS' } }) do
    options.Kept = kept; r = fight(options)
    local text = ({ maximum = 'lent maximum hit points not returned: 120, was 20', slot = 'lent pool not returned: ' .. SLOT .. ' level 2 is 1.1/1.1, was 0.1/0.1',
        status = 'lent status not returned: TEST_PASSIVE_STATUS' })[kept]
    check(r.Error and why(r):find(text, 1, true), kept .. ' stayed: ' .. why(r))
end
-- BG3 creates the passives of the avatar again in the combat: the mark of ours that comes back is
-- no difference, with or without a loan, and any other status still is.
for _, boosts in ipairs({ 'IncreaseMaxHP(100)', false }) do
    r = fight({ Mark = 'EXAMPLE_DWELLER_INIT', Boosts = boosts or nil })
    check(r.Error == nil, 'the mark of a passive: ' .. why(r))
    for seen in pairs(r.Seen) do check(not seen:find('_INIT', 1, true), 'a validator saw ' .. seen) end
    r = fight({ Mark = 'EXAMPLE_DWELLER_CHOSEN', Boosts = boosts or nil })
    check(r.Error ~= nil, 'a status of ours that is no mark was hidden')
end
fresh(); loan = Loans.Open('host'); loan:Lent({ Passives = true })
do
    local mark = add('EXAMPLE_DWELLER_INIT')
    local current, base, owed = loan:Return(snapshot(mark), snapshot(mark))
    check(owed == nil and #current.Statuses == 1 and #base.Statuses == 1, 'the mark is owed as a loan: ' .. tostring(owed))
end
-- An author who sets nothing has no such status and no such mark.
Loans = dofile(CORE .. 'HostLoans.lua')
fresh(); loan = Loans.Open('host'); loan:Lent({ Boosts = 'IncreaseMaxHP(100)' })
do
    local current, _, owed = loan:Return(snapshot(add('EXAMPLE_WOUNDED')), snapshot(function(v) v.Health = { 114, 114, 0, 0 } end))
    check(owed == nil and #calls == 1 and #current.Statuses == 2 and not Loans.IsMark('EXAMPLE_DWELLER_INIT'), 'a status that nobody configured was taken')
end
print('Host loans: ' .. cases .. ' cases passed')
