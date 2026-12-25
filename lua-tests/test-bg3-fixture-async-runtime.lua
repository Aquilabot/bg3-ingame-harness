local ROOT = "mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/"
local ACTOR = "11111111-2222-3333-4444-555555555555"
local timers, now, nextId, defers, checks, errors, passives, spells, adds
local rejectGrant = false

local function schedule(delay, callback)
    nextId = nextId + 1
    timers[nextId] = { At = now + delay, Callback = callback }
    return nextId
end

local function advance(to)
    while true do
        local id, selected
        for candidateId, timer in pairs(timers) do
            if timer.At <= to and (selected == nil or timer.At < selected.At
                or (timer.At == selected.At and candidateId < id)) then
                id, selected = candidateId, timer
            end
        end
        if selected == nil then break end
        timers[id] = nil
        now = selected.At
        selected.Callback()
    end
    now = to
end

Mods = { BG3InGameHarness = { EntityIdentity = dofile(ROOT .. "Server/EntityIdentity.lua") } }
Ext = { Timer = {
    MonotonicTime = function() return now end,
    WaitForRealtime = schedule,
    Cancel = function(id) timers[id] = nil end
} }
Osi = {
    GetHostCharacter = function() return ACTOR end, IsPlayer = function(actor) return actor == ACTOR and 1 or 0 end,
    Exists = function(actor) assert(actor == ACTOR); return 1 end,
    HasPassive = function(_, id) return passives[id] and 1 or 0 end,
    HasSpell = function(_, id) return spells[id] and 1 or 0 end,
    AddPassive = function(_, id)
        if rejectGrant then return end
        schedule(25, function() passives[id] = true end)
        schedule(150, function()
            if passives[id] and id == "GrantSpell" then spells.Inherited = true end
        end)
    end,
    RemovePassive = function(_, id)
        schedule(25, function()
            passives[id] = nil
            if id == "GrantSpell" then spells.Inherited = nil end
        end)
    end,
    AddSpell = function(_, id)
        table.insert(adds, id)
        schedule(50, function() spells[id] = true end)
    end,
    RemoveSpell = function(_, id) schedule(50, function() spells[id] = nil end) end
}
local RuntimeFixture = dofile(ROOT .. "Server/RuntimeFixture.lua")
local context = {
    Defer = function(_, callback) table.insert(defers, callback) end,
    DeferCheck = function(_, label, callback) table.insert(checks, { Label = label, Run = callback }) end,
    Error = function(_, code, message) table.insert(errors, { Code = code, Message = message }) end
}
local function reset()
    timers, now, nextId = {}, 0, 0
    defers, checks, errors, adds = {}, {}, {}, {}
    passives, spells = { Existing = true }, { ExistingSpell = true }
    rejectGrant = false
    return RuntimeFixture.Create(context)
end
local function close()
    for index = #defers, 1, -1 do defers[index]() end
end
local function isClean()
    for _, check in ipairs(checks) do
        if not check.Run() then return false end
    end
    return true
end

local fixture = reset()
local ready = 0
local evidence
fixture:PrepareActor(ACTOR, {
    Passives = { "Existing", "GrantSpell" },
    Spells = { "ExistingSpell", "Direct" },
    InheritedSpells = { GrantSpell = { "Inherited" } }
}, function(prepared) ready = ready + 1; evidence = prepared end)
assert(ready == 0, "Actor was reported ready before the engine published its requirements")
advance(100)
assert(ready == 0, "Passive presence incorrectly implied inherited spell readiness")
advance(300)
assert(ready == 1 and #errors == 0, "Deferred requirements never became ready")
assert(table.concat(adds, ",") == "Direct", "An inherited spell was also granted directly")
assert(evidence.ExistingPassives[1] == "Existing" and evidence.ExistingSpells[1] == "ExistingSpell")
close()
assert(not isClean(), "Cleanup passed before the engine removed granted features")
local function pending() return select(2, checks[1].Run()) end
assert(pending() == "GrantSpell", "Cleanup does not name the passive that is still there")
advance(330)
assert(not passives.GrantSpell and pending() == "Direct", "Cleanup does not name the spell that is still there")
advance(360)
spells.Inherited = true
assert(not spells.Direct and pending() == "Inherited", "Cleanup does not name the inherited spell that is still there")
spells.Inherited = nil
advance(500)
assert(isClean(), "Deferred removal did not settle")
assert(passives.Existing and spells.ExistingSpell, "Cleanup removed preexisting features")
assert(not passives.GrantSpell and not spells.Direct and not spells.Inherited)
assert(ready == 1, "Readiness callback repeated")

fixture = reset()
ready = 0
fixture:PrepareActor(ACTOR, { Passives = { "GrantSpell" }, InheritedSpells = { GrantSpell = { "Inherited" } } }, function()
    ready = ready + 1
end)
close()
advance(6000)
assert(ready == 0 and #errors == 0, "Closed fixture delivered a readiness callback or timeout")
assert(isClean() and not passives.GrantSpell and not spells.Inherited)

fixture = reset()
rejectGrant = true
fixture:PrepareActor(ACTOR, { Passives = { "Unavailable" } }, function()
    error("Missing passive was accepted")
end)
advance(6000)
assert(#errors == 1 and errors[1].Code == "fixture-readiness-timeout", "Missing requirements did not time out")
assert(errors[1].Message:find("Unavailable", 1, true), "Timeout omitted the missing requirement")
close()
advance(7000)
assert(isClean() and #errors == 1, "Timeout cleanup or cancellation failed")

fixture = reset()
passives.GrantSpell = true
schedule(150, function() spells.Inherited = true end)
fixture:PrepareActor(ACTOR, {
    Passives = { "GrantSpell", "Unrelated" },
    InheritedSpells = { GrantSpell = { "Inherited" } }
}, function() end)
advance(300)
close()
advance(500)
assert(isClean(), "Cleanup mistook a preexisting passive's delayed spell for an owned grant")
assert(passives.GrantSpell and spells.Inherited, "Cleanup removed a preexisting passive's spell")

-- A spell that leaves after the first look is granted once, and what is missing is printed.
fixture = reset()
local printed = {}
Ext.Utils = { GenerateGuid = dofile('lua-tests/fixtures/cast-request.lua').Guid, Print = function(text) printed[#printed + 1] = text end }
ready = 0
schedule(120, function() spells.ExistingSpell = nil end)
fixture:PrepareActor(ACTOR, { Passives = { "GrantSpell" }, Spells = { "ExistingSpell" } }, function() ready = ready + 1 end)
spells.ExistingSpell = nil
advance(1000)
assert(ready == 1 and table.concat(adds, ",") == "ExistingSpell" and #printed == 0, "A lost spell was not granted once")
close()
advance(2000)
assert(isClean() and not spells.ExistingSpell, "The spell that the fixture granted stayed")
fixture = reset()
rejectGrant = true
fixture:PrepareActor(ACTOR, { Passives = { "Unavailable" }, Spells = { "ExistingSpell" } }, function() error("Missing passive was accepted") end)
advance(6000)
assert(#errors == 1 and #printed == 1 and printed[1]:find("misses after 4000 ms: passive Unavailable", 1, true)
    and not printed[1]:find("ExistingSpell", 1, true), "The log does not name what is missing: " .. tostring(printed[1]))
close()

-- A one minute status ends after 60 s: its wait must be allowed and stay bounded.
fixture = reset()
local minuteEnded = 0
schedule(65000, function() passives.MinuteOver = true end)
fixture:WaitUntil("one minute duration ended", function() return passives.MinuteOver == true end, function() minuteEnded = now end, 75000)
advance(80000)
assert(minuteEnded == 65000 and #errors == 0, "A wait longer than one minute was not honored")
for _, invalid in ipairs({ 300001, 99, math.huge, 0/0, "75000" }) do
    assert(not pcall(fixture.WaitUntil, fixture, "unbounded", function() return true end, function() end, invalid), "Unbounded wait accepted")
end
close()

-- The caller's actor-specific initialization check must precede both baseline reads and grants.
local originalHasPassive, originalAddPassive, originalAddSpell = Osi.HasPassive, Osi.AddPassive, Osi.AddSpell
local requirementReads, grantCalls, nativeReady
Osi.HasPassive = function(actor, id)
    requirementReads = requirementReads + 1
    return originalHasPassive(actor, id)
end
Osi.AddPassive = function(actor, id)
    grantCalls = grantCalls + 1
    assert(nativeReady, "Granted a passive before caller-observed initialization")
    return originalAddPassive(actor, id)
end
Osi.AddSpell = function(actor, id, ...)
    grantCalls = grantCalls + 1
    assert(nativeReady, "Granted a spell before caller-observed initialization")
    return originalAddSpell(actor, id, ...)
end
fixture = reset()
requirementReads, grantCalls, nativeReady, ready = 0, 0, false, 0
local initPolls = 0
fixture:PrepareActor(ACTOR, {
    Readiness = function() initPolls = initPolls + 1; return nativeReady end,
    Passives = { "GrantSpell", "Unrelated" }, Spells = { "Direct" },
    InheritedSpells = { GrantSpell = { "Inherited" } }
}, function(prepared) ready = ready + 1; evidence = prepared end)
advance(200)
assert(requirementReads == 0 and grantCalls == 0 and ready == 0, "Initialization wait inspected or changed requirements")
-- A native initialization grant must become part of the baseline, not an owned addition.
schedule(25, function() passives.GrantSpell = true; spells.Inherited = true; nativeReady = true end)
advance(600)
assert(ready == 1 and grantCalls == 2 and evidence.ExistingPassives[1] == "GrantSpell")
assert(evidence.AddedPassives[1] == "Unrelated")
local completedInitPolls = initPolls
advance(900)
assert(initPolls == completedInitPolls and ready == 1, "Initialization predicate repeated after preparation")
close()
advance(1200)
assert(passives.GrantSpell and spells.Inherited and not passives.Unrelated and not spells.Direct)
assert(isClean(), "Initialization changed cleanup ownership")

for _, mode in ipairs({ "timeout", "closed", "invalid-result", "exception" }) do
    fixture = reset()
    requirementReads, grantCalls, nativeReady, ready = 0, 0, false, 0
    fixture:PrepareActor(ACTOR, {
        Passives = { "NeverAdded" },
        Readiness = function()
            if mode == "invalid-result" then return 1 end
            if mode == "exception" then error("initialization unavailable") end
            return false
        end,
    }, function() ready = ready + 1 end)
    if mode == "closed" then close() end
    advance(6000)
    assert(requirementReads == 0 and grantCalls == 0 and ready == 0, mode)
    if mode == "closed" then
        assert(#errors == 0 and next(timers) == nil, "Closed initialization wait stayed active")
    else
        assert(#errors == 1 and errors[1].Message:find("initialization", 1, true))
        assert(errors[1].Code == (mode == "timeout" and "fixture-readiness-timeout" or "fixture-readiness-error"))
        close()
    end
    assert(next(timers) == nil and isClean(), "Initialization failure left work or cleanup debt")
end
fixture = reset()
requirementReads, grantCalls = 0, 0
assert(not pcall(function()
    fixture:PrepareActor(ACTOR, { Readiness = true, Passives = { "NeverAdded" } }, function() end)
end), "Non-callable initialization predicate was accepted")
assert(requirementReads == 0 and grantCalls == 0)
close()
Osi.HasPassive, Osi.AddPassive, Osi.AddSpell = originalHasPassive, originalAddPassive, originalAddSpell

local TARGET = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
local caster = { SpellCastIsCasting = {}, SpellBook = {
    Spells = { { Id = { Prototype = "KnownSpell", OriginatorPrototype = "OriginalSpell", SourceType = "Passive" } } }
} }
local destination = {}
local castRequests, turnRequests = {}, {}
local roundCallback, unsubscribed
Ext.Entity = {
    Get = function(actor) if actor == ACTOR then return caster elseif actor == TARGET then return destination end end,
    OnCreateDeferred = function(name, callback)
        assert(name == "FTBPlayersTurnStartedEvent")
        roundCallback = callback
        return 91
    end,
    Unsubscribe = function(id) unsubscribed = id end
}
Ext.Types = { Serialize = function(value)
    local copy = {}; for key, item in pairs(value) do copy[key] = item end; return copy
end }
Ext.System = {
    ServerCastRequest = { NetworkStartRequests = castRequests },
    ServerFTBZone = { SetTurnActionsCompleted = turnRequests }
}
Ext.Stats = { Get = function() return { SpellType = "Target" } end }
Osi.IsInForceTurnBasedMode = function() return 1 end
fixture = reset()
fixture:CastSpell(ACTOR, "KnownSpell", TARGET)
advance(300)
assert(#castRequests == 0, "Fixture overlapped a spell still being cast")
caster.SpellCastIsCasting = nil
advance(400)
assert(#castRequests == 1 and castRequests[1].Caster == caster and castRequests[1].Targets[1].Target == destination)
assert(castRequests[1].Spell.OriginatorPrototype == "OriginalSpell" and castRequests[1].Spell.SourceType == "Passive", "Fixture lost the real spell identity")
assert(#castRequests[1].CastOptions == 1 and castRequests[1].CastOptions[1] == "FromClient", "Fixture disabled cast validation or costs")
fixture:EndForceTurnBasedTurn(ACTOR)
assert(#turnRequests == 1 and turnRequests[1].Entity == caster and turnRequests[1].ActionsCompleted)
local rounds = 0
fixture:OnForceTurnBasedRound(function() rounds = rounds + 1 end)
roundCallback()
assert(rounds == 1)
caster.SpellCastIsCasting = {}
fixture:CastSpell(ACTOR, "KnownSpell", TARGET)
close()
caster.SpellCastIsCasting = nil
advance(1000)
roundCallback()
assert(#castRequests == 1 and rounds == 1 and unsubscribed == 91, "Closed fixture delivered an action or retained a round callback")

fixture = reset()
fixture:CastSpell(ACTOR, "MissingSpell", TARGET)
advance(now + 2900)
assert(#castRequests == 1 and #errors == 0, "An absent spell failed before its bounded wait")
advance(now + 200)
assert(#castRequests == 1 and #errors == 1 and errors[1].Message:find("MissingSpell", 1, true))
Osi.IsInForceTurnBasedMode = function() return 0 end
assert(not pcall(function() fixture:EndForceTurnBasedTurn(ACTOR) end), "Fixture submitted an FTB action outside FTB")
close()

for _, kind in ipairs({ "Shout", "Projectile" }) do
    fixture = reset()
    Ext.Stats.Get = function() return { SpellType = kind } end
    fixture:CastSpell(ACTOR, "KnownSpell", ACTOR)
    assert(castRequests[#castRequests].Targets[1].TargetingType == kind,
        "Fixture must preserve the spell's targeting type")
    close()
end

-- Multi-target requests reuse the SpellBook identity and targeting type of
-- CastSpell and carry one native entry per distinct live target.
local SECOND, THIRD = "bbbbbbbb-bbbb-cccc-dddd-eeeeeeeeeeee", "cccccccc-bbbb-cccc-dddd-eeeeeeeeeeee"
local others = { [SECOND] = {}, [THIRD] = {} }
local alive, existing = {}, {}
Ext.Entity.Get = function(actor)
    if actor == ACTOR then return caster elseif actor == TARGET then return destination end
    return others[actor]
end
Osi.Exists = function(actor) return existing[actor] == false and 0 or 1 end
Osi.IsDead = function(actor) return alive[actor] == false and 1 or 0 end
Ext.Stats.Get = function() return { SpellType = "Target" } end
-- A spell from a new boost or status enters SpellBook some ticks after the grant.
for _, method in ipairs({ "CastSpell", "CastSpellTargets" }) do
    fixture = reset()
    local before = #castRequests
    fixture[method](fixture, ACTOR, "LateSpell", method == "CastSpell" and TARGET or { TARGET })
    schedule(450, function()
        caster.SpellBook.Spells[2] = { Id = { Prototype = "LateSpell", OriginatorPrototype = "LateSpell", SourceType = "Boost" } }
    end)
    advance(400)
    assert(#castRequests == before and #errors == 0, "The request preceded its SpellBook entry")
    advance(4000)
    assert(#castRequests == before + 1 and #errors == 0, "A late SpellBook entry was not cast once")
    caster.SpellBook.Spells[2] = nil
    close()
end

-- BG3 holds the request of an NPC while the players hold the Force Turn Based turn, so the
-- fixture ends that turn after queueing it.
local yieldCases = 0
local function yielding(variant)
    yieldCases = yieldCases + 1
    local ALLY = SECOND
    local names = { "GetHostCharacter", "IsPlayer", "IsInForceTurnBasedMode", "IsInCombat", "DB_PartyMembers" }
    local host, ally, saved = { TurnBased = { IsActiveCombatTurn = true } }, { TurnBased = {} }, {}
    for _, name in ipairs(names) do saved[name] = Osi[name] end
    local get, utils, json = Ext.Entity.Get, Ext.Utils, Ext.Json
    local lines, order = {}, {}
    Ext.Entity.Get = function(actor)
        return ({ [ACTOR] = caster, [TARGET] = destination, [THIRD] = host, [ALLY] = ally })[actor]
    end
    Ext.Utils = { GenerateGuid = dofile('lua-tests/fixtures/cast-request.lua').Guid, Print = function(line) lines[#lines + 1] = line end }
    Ext.Json = { Stringify = function() return "" end }
    Osi.GetHostCharacter = function() return "Tav_" .. THIRD end
    Osi.IsPlayer = function(actor) return (actor ~= ACTOR or variant == "player") and 1 or 0 end
    Osi.IsInCombat = function() return variant == "combat" and 1 or 0 end
    -- An NPC answers nil, never 0.
    Osi.IsInForceTurnBasedMode = function(actor)
        if actor == ACTOR and variant ~= "player" then return nil end
        return variant ~= "outside" and actor ~= TARGET and 1 or 0
    end
    Osi.DB_PartyMembers = { Get = function() return { { "Tav_" .. THIRD }, { ALLY }, { TARGET } } end }
    if variant == "world-turn" then host.TurnBased.IsActiveCombatTurn, ally.TurnBased.IsActiveCombatTurn = false, false end
    fixture = reset()
    caster.SpellCastIsCasting = nil
    local function logged(name) return setmetatable({}, { __newindex = function(t, k, v) order[#order + 1] = name; rawset(t, k, v) end }) end
    local requests, ends = logged("cast"), logged("end")
    local cast, zone = Ext.System.ServerCastRequest, Ext.System.ServerFTBZone
    Ext.System.ServerCastRequest, Ext.System.ServerFTBZone = { NetworkStartRequests = requests }, { SetTurnActionsCompleted = ends }
    if variant == "targets" then fixture:CastSpellTargets(ACTOR, "KnownSpell", { TARGET })
    else fixture:CastSpell(ACTOR, "KnownSpell", TARGET) end
    advance(now + 1000)
    assert(#errors == 0 and #requests == 1, variant .. ": the request was not queued once")
    if variant == "npc" or variant == "targets" then
        assert(#ends == 2 and ends[1].Entity == host and ends[2].Entity == ally and ends[1].ActionsCompleted and #lines == 1,
            variant .. ": every player ends its turn once")
        assert(order[1] == "cast", variant .. ": the turn ended before the request was queued")
    else assert(#ends == 0 and #lines == 0, variant .. ": a turn was ended without need") end
    close()
    Ext.System.ServerCastRequest, Ext.System.ServerFTBZone = cast, zone
    Ext.Entity.Get, Ext.Utils, Ext.Json = get, utils, json
    for _, name in ipairs(names) do Osi[name] = saved[name] end
end
for _, variant in ipairs({ "npc", "targets", "player", "outside", "combat", "world-turn" }) do yielding(variant) end
print("BG3 fixture turn yield: " .. yieldCases .. " cases passed")

local multiCases = 0
local function multi(variant)
    multiCases = multiCases + 1
    fixture = reset()
    alive, existing = {}, {}
    caster.SpellCastIsCasting = nil
    local before = #castRequests
    local targets = { TARGET, SECOND, THIRD }
    local spell = "KnownSpell"
    if variant == "empty" then targets = {}
    elseif variant == "nine" then for index = 4, 9 do targets[index] = string.format("%08d-bbbb-cccc-dddd-eeeeeeeeeeee", index) end
    elseif variant == "duplicate" then targets[3] = TARGET
    elseif variant == "alias" then targets[3] = "Human_" .. TARGET:upper()
    elseif variant == "sparse" then targets = { [1] = TARGET, [3] = THIRD }
    elseif variant == "keyed" then targets.Other = SECOND
    elseif variant == "null" then targets[2] = "00000000-0000-0000-0000-000000000000"
    elseif variant == "invalid" then targets[2] = 42
    elseif variant == "not-list" then targets = TARGET
    elseif variant == "missing-spell" then spell = "MissingSpell"
    elseif variant == "zone" then Ext.Stats.Get = function() return { SpellType = "Zone" } end
    elseif variant == "gone" then others[SECOND] = nil
    elseif variant == "removed" then existing[THIRD] = false
    elseif variant == "dead" then alive[SECOND] = false
    elseif variant == "busy" then caster.SpellCastIsCasting = {}
    elseif variant == "closed" then caster.SpellCastIsCasting = {}
    end
    local called = pcall(fixture.CastSpellTargets, fixture, ACTOR, spell, targets)
    if variant == "busy" then
        advance(now + 300)
        assert(#castRequests == before, "Multi-target request overlapped a spell still being cast")
        caster.SpellCastIsCasting = nil
    elseif variant == "closed" then
        close(); caster.SpellCastIsCasting = nil
    end
    advance(now + (variant == "missing-spell" and 3400 or 400))
    local added = #castRequests - before
    if variant == "pass" or variant == "busy" then
        assert(called and added == 1 and #errors == 0, "Multi-target request was not dispatched: " .. variant)
        local request = castRequests[#castRequests]
        assert(request.Caster == caster and #request.CastOptions == 1 and request.CastOptions[1] == "FromClient",
            "Multi-target request disabled validation or costs")
        assert(request.Spell.OriginatorPrototype == "OriginalSpell" and request.Spell.SourceType == "Passive",
            "Multi-target request lost the real spell identity")
        assert(#request.Targets == 3 and request.Targets[1].Target == destination
            and request.Targets[2].Target == others[SECOND] and request.Targets[3].Target == others[THIRD],
            "Multi-target request lost the target order")
        for _, entry in ipairs(request.Targets) do assert(entry.TargetingType == "Target") end
    elseif variant == "closed" then
        assert(called and added == 0 and #errors == 0, "Closed fixture dispatched a multi-target request")
    elseif variant == "missing-spell" or variant == "zone" or variant == "gone" or variant == "removed" or variant == "dead" then
        assert(called and added == 0 and #errors == 1 and errors[1].Code == "fixture-readiness-error",
            "Invalid dispatch-time multi-target request was not rejected: " .. variant)
    else
        assert(not called and added == 0 and #errors == 0, "Invalid multi-target list was accepted: " .. variant)
    end
    if variant ~= "closed" then close() end
    others[SECOND] = others[SECOND] or {}
    Ext.Stats.Get = function() return { SpellType = "Target" } end
end
for _, variant in ipairs({ "pass", "busy", "closed", "empty", "nine", "duplicate", "alias", "sparse", "keyed", "null", "invalid",
    "not-list", "missing-spell", "zone", "gone", "removed", "dead" }) do multi(variant) end
do
    local list = RuntimeFixture.BuildCastRequestTargets(caster, { destination, others[SECOND] }, { Prototype = "KnownSpell" }, "Target")
    local single = RuntimeFixture.BuildCastRequest(caster, destination, { Prototype = "KnownSpell" }, "Target")
    assert(#list.Targets == 2 and list.Targets[2].Target == others[SECOND] and list.Targets[2].TargetingType == "Target")
    assert(list.Caster == single.Caster and list.Spell.Prototype == single.Spell.Prototype
        and list.CastOptions[1] == single.CastOptions[1] and #list.CastOptions == #single.CastOptions)
    assert(#single.Targets == 1 and single.Targets[1].Target == destination, "Single request builder changed")
end
print("BG3 multi-target fixture: " .. multiCases .. " cases passed")
-- A teleportation of another creature names the place first and the creature in Target2.
do
    local position, cases = Osi.GetPosition, 0
    Osi.GetPosition = function(id) assert(id == TARGET); return 4, 1, 7 end
    local function teleport(kind, place)
        cases = cases + 1
        fixture = reset(); caster.SpellCastIsCasting = nil
        Ext.Stats.Get = function() return { SpellType = kind } end
        local before = #castRequests
        local called = pcall(fixture.CastTeleport, fixture, ACTOR, "KnownSpell", TARGET, place)
        advance(now + 400)
        close()
        return called, castRequests[before + 1]
    end
    local called, request = teleport("Teleportation")
    local aim = request.Targets[1]
    assert(called and #errors == 0 and request.Caster == caster and request.RequestGuid ~= nil and request.CastOptions[1] == "FromClient")
    assert(#request.Targets == 1 and aim.TargetingType == "Teleportation" and aim.Target == nil and aim.Target2.Target == destination)
    assert(aim.Position[1] == 4 and aim.Position[2] == 1 and aim.Position[3] == 7, "the creature does not stay where it is")
    _, request = teleport("Teleportation", { 9, 2, 3 })
    assert(request.Targets[1].Position[1] == 9 and request.Targets[1].Target2.Target == destination)
    called, request = teleport("Target")
    assert(called and request == nil and #errors == 1, "another type of spell was sent as a teleportation")
    called, request = teleport("Teleportation", { 9, 2 })
    assert(not called and request == nil, "a place of two coordinates was accepted")
    -- CastSpell would name the creature in the wrong place, so it still refuses one.
    fixture = reset(); local before = #castRequests
    fixture:CastSpell(ACTOR, "KnownSpell", TARGET); advance(now + 400); close()
    assert(#castRequests == before and #errors == 1, "CastSpell sent a teleportation")
    Osi.GetPosition, Ext.Stats.Get = position, function() return { SpellType = "Target" } end
    print("BG3 teleport request: " .. cases + 1 .. " cases passed")
end
-- A CreateAt character reads Constitution 0 at first. A passive added then ends as two
-- Passive entities with doubled boosts, and boosts always arrive after HasPassive reads 1.
do
    local SPAWNED = "dddddddd-bbbb-cccc-dddd-eeeeeeeeeeee"
    local world
    local saved = { Get = Ext.Entity.Get, Exists = Osi.Exists, HasPassive = Osi.HasPassive, AddPassive = Osi.AddPassive }
    Ext.Entity.Get = function(actor)
        if actor ~= SPAWNED then return saved.Get(actor) end
        return { PassiveContainer = { Passives = world.Passives } }
    end
    Osi.GetPosition = function() return 0, 0, 0 end
    Osi.FindValidPosition = function(x, y, z) return x, y, z end
    Osi.CreateAt = function() world.CreatedAt = now; return SPAWNED end
    Osi.RequestDeleteTemporary = function() end
    Osi.RequestDelete = function() end
    Osi.IsItem, Osi.IsCharacter = function() return 1 end, function() return 0 end
    Osi.Exists = function(actor) if actor == SPAWNED then return 1 end; return saved.Exists(actor) end
    Osi.GetLevel = function() return 1 end
    Osi.GetAbility = function(actor, ability)
        assert(actor == SPAWNED and ability == "Constitution")
        return now - world.CreatedAt >= world.StatsMs and 10 or 0
    end
    Osi.HasPassive = function(_, id)
        for _, entity in ipairs(world.Passives) do if entity.Passive.PassiveId == id then return 1 end end
        return 0
    end
    Osi.AddPassive = function(_, id)
        world.AddedAt = now
        local copies = (world.Force or now - world.CreatedAt < world.StatsMs) and 2 or 1
        for _ = 1, copies do world.Passives[#world.Passives + 1] = { Passive = { PassiveId = id } } end
        schedule(150, function() world.Boosts = world.Boosts + copies end)
    end
    local cases = 0
    for _, case in ipairs({ { Name = "character", Stats = 250 }, { Name = "never", Stats = math.huge }, { Name = "item", Stats = math.huge, Kind = "Item" },
        { Name = "doubled", Stats = 250, Force = true } }) do
        cases = cases + 1
        local current = reset()
        local printed, boostsAtReady = {}, nil
        world = { Passives = {}, Boosts = 0, StatsMs = case.Stats, Force = case.Force }
        Ext.Utils = { GenerateGuid = dofile('lua-tests/fixtures/cast-request.lua').Guid, Print = function(line) printed[#printed + 1] = line end }
        local actor = current:SpawnNear(ACTOR, { Template = TARGET, EntityKind = case.Kind })
        assert(current:OwnsActor(actor))
        current:PrepareActor(actor, { Passives = { "Tested" } }, function() boostsAtReady = world.Boosts end)
        advance(5000)
        assert(#errors == 0 and boostsAtReady ~= nil, "Spawned actor was not prepared: " .. case.Name)
        assert(boostsAtReady > 0, "Actor was ready before BG3 published the passive's boosts: " .. case.Name)
        if case.Name == "character" then
            assert(world.AddedAt >= 250 and #world.Passives == 1 and boostsAtReady == 1, "Passive was granted before the stats initialized")
            assert(#printed == 0)
        elseif case.Name == "never" then assert(world.AddedAt == 3000, "The stats wait lost its bound")
        elseif case.Name == "item" then assert(world.AddedAt == 0, "An item waited for character stats")
        else assert(#printed == 1 and printed[1]:find("Tested has 2 instances", 1, true), "A doubled passive was not reported") end
        close()
    end
    -- The saved host is not a CreateAt character: its grant keeps the direct path.
    local current = reset()
    world = { Passives = {}, Boosts = 0, StatsMs = math.huge, CreatedAt = 0 }
    current:PrepareActor(ACTOR, { Passives = { "Tested" } }, function() cases = cases + 1 end)
    assert(world.AddedAt == 0 and cases == 5, "A settled actor waited for the CreateAt barrier")
    close()
    Ext.Entity.Get, Osi.Exists, Osi.HasPassive, Osi.AddPassive = saved.Get, saved.Exists, saved.HasPassive, saved.AddPassive
    print("BG3 spawned actor preparation: " .. cases .. " cases passed")
end

-- What BG3 publishes some ticks after an object or a creature appears.
do
    local OBJECT, CREATURE = "aaaaaaaa-bbbb-cccc-dddd-000000000001", "aaaaaaaa-bbbb-cccc-dddd-000000000002"
    local saved, cases = Ext.Entity.Get, 0
    local entities
    Ext.Entity.Get = function(id) return entities[id] end
    local function world() entities = { [OBJECT] = { ObjectSize = { Size = -1 } }, [CREATURE] = { ObjectSize = { Size = -1 }, SightData = { DarkvisionRange = 0 } } } end
    local function case(run) world(); run(reset()); cases = cases + 1; close() end
    case(function(current)
        local sizes, count = nil, 0
        current:WhenSized({ OBJECT, CREATURE }, function(values) sizes, count = values, count + 1 end)
        schedule(40, function() entities[OBJECT].ObjectSize.Size = 0 end)
        schedule(220, function() entities[CREATURE].ObjectSize.Size = 2 end)
        advance(200); assert(sizes == nil, "a creature of Size.None passed for one with a size")
        advance(400); assert(count == 1 and sizes[OBJECT] == 0 and sizes[CREATURE] == 2 and #errors == 0)
    end)
    case(function(current)
        entities[OBJECT].ObjectSize.Size = 0
        local size
        current:WhenSized(OBJECT, function(values) size = values[OBJECT] end)
        assert(size == 0, "a Tiny object that has its size was made to wait")
    end)
    case(function(current)
        current:WhenSized(OBJECT, function() error("an object without a size passed") end)
        advance(6000)
        assert(#errors == 1 and errors[1].Code == "fixture-readiness-timeout" and errors[1].Message:find("Size published of " .. OBJECT, 1, true))
    end)
    case(function(current)
        entities[OBJECT].ObjectSize = nil
        assert(RuntimeFixture.PublishedSize(OBJECT) == nil and RuntimeFixture.PublishedSize("gone") == nil)
        entities[CREATURE].ObjectSize.Size = 255
        assert(RuntimeFixture.PublishedSize(CREATURE) == nil, "a None read as an unsigned byte is no size")
        assert(not pcall(current.WhenSized, current, {}, function() end) and not pcall(current.WhenSized, current, OBJECT))
    end)
    case(function(current)
        local ranges
        current:WhenSighted(CREATURE, function(values) ranges = values end)
        schedule(100, function() entities[CREATURE].SightData.DarkvisionRange = 2.0 end)
        assert(ranges == nil, "the 0 of the first tick passed for a range")
        advance(300); assert(ranges[CREATURE] == RuntimeFixture.BASE_DARKVISION and #errors == 0)
        -- An object has no sight.
        assert(RuntimeFixture.PublishedDarkvision(OBJECT) == nil)
    end)
    Ext.Entity.Get = saved
    print("BG3 published size and sight: " .. cases .. " cases passed")
end
print("BG3 asynchronous runtime fixture tests passed")
