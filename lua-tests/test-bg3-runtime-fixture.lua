local LUA_ROOT = "mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/"
local ACTOR = "11111111-2222-3333-4444-555555555555"
local TARGET = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
local TEMPLATE = "12345678-1234-1234-1234-123456789abc"

local passives = {}
local spells = {}
local inheritedSpells = {}
local deferred = {}
local removedSpells = {}
local failAfterAdding = nil
local failRemoving = nil

Osi = {
    GetHostCharacter = function() return ACTOR end, IsInForceTurnBasedMode = function() return 0 end,
    HasPassive = function(actor, passive)
        assert(actor == ACTOR)
        return passives[passive] and 1 or 0
    end,
    AddPassive = function(actor, passive)
        assert(actor == ACTOR)
        passives[passive] = true
        if passive == "GrantSpell" then
            inheritedSpells.Inherited = true
        end
        if passive == failAfterAdding then
            error("passive application failed after mutation")
        end
    end,
    RemovePassive = function(actor, passive)
        assert(actor == ACTOR)
        if passive == failRemoving then
            error("passive removal failed")
        end
        passives[passive] = nil
        if passive == "GrantSpell" then
            inheritedSpells.Inherited = nil
        end
    end,
    HasSpell = function(actor, spell)
        assert(actor == ACTOR)
        return (spells[spell] or inheritedSpells[spell]) and 1 or 0
    end,
    AddSpell = function(actor, spell, notification, containers)
        assert(actor == ACTOR and notification == 0 and containers == 0)
        spells[spell] = true
    end,
    RemoveSpell = function(actor, spell, containers)
        assert(actor == ACTOR and containers == 0)
        table.insert(removedSpells, spell)
        spells[spell] = nil
    end
}

local context = {
    DeferCheck = function() end,
    Error = function(_, code, message) error(code .. ": " .. message) end,
    Defer = function(_, callback)
        table.insert(deferred, callback)
    end
}

local function prepare(fixture, actor, requirements)
    local evidence
    fixture:PrepareActor(actor, requirements, function(value) evidence = value end)
    assert(evidence ~= nil, "Synchronous fake did not prepare immediately")
    return evidence
end

local function cleanup()
    assert(#deferred == 1, "A fixture must register exactly one cleanup callback")
    deferred[1]()
end

local function reset()
    passives = {}
    spells = {}
    inheritedSpells = {}
    deferred = {}
    removedSpells = {}
    failAfterAdding = nil
    failRemoving = nil
end

Mods = { BG3InGameHarness = {} }
Ext = {
    Require = function(modulePath)
        return dofile(LUA_ROOT .. modulePath)
    end,
    Events = { SessionLoaded = { Subscribe = function() end }, StatsLoaded = { Subscribe = function() end },
        SessionLoading = { Subscribe = function() end } },
    Utils = { Print = function() end, GenerateGuid = dofile('lua-tests/fixtures/cast-request.lua').Guid },
    Timer = { MonotonicTime = function() return 0 end }
}
dofile(LUA_ROOT .. "BootstrapServer.lua")
local RuntimeFixture = Mods.BG3InGameHarness.RuntimeFixture
-- Positional ground casts are limited to this mod's Target spells.
RuntimeFixture.GroundTargetSpellPattern = "^Target_Owned_"

reset()
passives.Existing = true
spells.ExistingSpell = true
local fixture = RuntimeFixture.Create(context)
local evidence = prepare(fixture, ACTOR, {
    Passives = { "Existing", "GrantSpell" },
    Spells = { "ExistingSpell", "Direct" },
    InheritedSpells = { GrantSpell = { "Inherited" } }
})
assert(Osi.HasPassive(ACTOR, "GrantSpell") == 1)
assert(Osi.HasSpell(ACTOR, "Inherited") == 1 and Osi.HasSpell(ACTOR, "Direct") == 1)
assert(table.concat(evidence.AddedPassives, ",") == "GrantSpell")
assert(table.concat(evidence.ExistingPassives, ",") == "Existing")
assert(table.concat(evidence.AddedSpells, ",") == "Direct")
assert(table.concat(evidence.ExistingSpells, ",") == "ExistingSpell")
cleanup()
assert(Osi.HasPassive(ACTOR, "Existing") == 1 and Osi.HasSpell(ACTOR, "ExistingSpell") == 1)
assert(Osi.HasPassive(ACTOR, "GrantSpell") == 0)
assert(Osi.HasSpell(ACTOR, "Inherited") == 0 and Osi.HasSpell(ACTOR, "Direct") == 0)
assert(table.concat(removedSpells, ",") == "Direct", "Cleanup removed a spell inherited from a passive")
cleanup()
assert(#removedSpells == 1, "Cleanup repeated a mutation")
assert(not pcall(function()
    prepare(fixture, ACTOR, { Passives = { "Late" } })
end), "Closed fixture accepted a new mutation")

reset()
fixture = RuntimeFixture.Create(context)
failAfterAdding = "Broken"
local prepared, prepareError = pcall(function()
    prepare(fixture, ACTOR, { Passives = { "First", "Broken" } })
end)
assert(not prepared and tostring(prepareError):find("failed after mutation", 1, true))
failRemoving = "Broken"
local cleaned, cleanupError = pcall(cleanup)
assert(not cleaned and tostring(cleanupError):find("Broken", 1, true))
assert(Osi.HasPassive(ACTOR, "First") == 0, "A failed rollback prevented remaining cleanup")
cleanup()
assert(not pcall(function()
    prepare(fixture, ACTOR, {})
end), "A failed cleanup reopened the fixture")

reset()
fixture = RuntimeFixture.Create(context)
local originalHasPassive = Osi.HasPassive
Osi.HasPassive = function() return nil end
assert(not pcall(function()
    prepare(fixture, ACTOR, { Passives = { "Unknown" } })
end), "An unavailable precondition query was accepted")
assert(passives.Unknown == nil, "Unknown preexisting state was modified")
Osi.HasPassive = originalHasPassive
cleanup()

reset()
local spawned = {}
local validPosition = true
local spawnCalls = 0
local returnedActor = TARGET
Osi.GetPosition = function(actor)
    assert(actor == ACTOR)
    return 10, 1, 20
end
Osi.FindValidPosition = function(x, y, z, radius, anchor, avoidDangerousSurfaces)
    assert(y == 1 and math.abs((x - 10)^2 + (z - 20)^2 - 9) < 1e-9 and radius == 4, "A direction changed the requested distance")
    assert(anchor == ACTOR and avoidDangerousSurfaces == 1)
    if validPosition then
        assert(x == 13 and z == 20, "The requested direction was not tried first")
        return 12, 1, 20
    end
    return nil
end
Osi.CreateAt = function(template, x, y, z, temporary, playSpawn, finishEvent)
    assert(template == TEMPLATE and x == 12 and y == 1 and z == 20)
    assert(temporary == 1 and playSpawn == 0 and finishEvent == "")
    spawnCalls = spawnCalls + 1
    spawned[returnedActor] = true
    return returnedActor
end
Osi.RequestDeleteTemporary = function(actor)
    assert(actor == TARGET, "Cleanup attempted to delete the anchor")
    spawned[actor] = nil
end
fixture = RuntimeFixture.Create(context)
assert(not fixture:OwnsActor(ACTOR) and not fixture:OwnsActor(TARGET))
assert(fixture:SpawnNear(ACTOR, {
    Template = TEMPLATE, Offset = { 3, 0, 0 }, Radius = 4
}) == TARGET)
assert(fixture:OwnsActor(TARGET) and not fixture:OwnsActor(ACTOR))
do
    local owned = fixture:OwnedCharacters()
    assert(#owned == 1 and owned[1] == TARGET, "The scope does not name the character it made")
end
assert(spawned[TARGET], "Spawn did not create a temporary actor")
cleanup()
assert(spawned[TARGET] == nil, "Cleanup did not request removal of its actor")
assert(#fixture:OwnedCharacters() == 0, "A closed scope still names its characters")
assert(not pcall(function()
    fixture:SpawnNear(ACTOR, { Template = TEMPLATE })
end), "Closed fixture accepted a spawn")

reset()
fixture = RuntimeFixture.Create(context)
validPosition = false
assert(not pcall(function()
    fixture:SpawnNear(ACTOR, { Template = TEMPLATE })
end), "An invalid position fell back to unchecked coordinates")
assert(spawnCalls == 1, "Invalid position still created an actor")
cleanup()

reset()
fixture = RuntimeFixture.Create(context)
validPosition = true
returnedActor = ACTOR
assert(not pcall(function()
    fixture:SpawnNear(ACTOR, { Template = TEMPLATE })
end), "Spawn accepted the existing anchor as a new actor")
cleanup()

local function searchSpawn(options, responses, onQuery, expired)
    reset()
    local queries, created, anchors, deadline = 0, 0, 0, 10000
    if expired then deadline = nil end
    context.GetDeadlineEpochMs = function() return deadline end
    Osi.GetPosition = function(actor)
        assert(actor == ACTOR); anchors = anchors + 1; return 10, 1, 20
    end
    Osi.FindValidPosition = function(x, y, z, radius, actor, avoid)
        queries = queries + 1
        assert(radius == 4 and actor == ACTOR and avoid == 1)
        if onQuery then onQuery(queries, function() deadline = nil end) end
        local value = responses[queries]
        if type(value) == "function" then return value() end
        if value == nil then return nil, nil, nil end
        return table.unpack(value, 1, 3)
    end
    Osi.CreateAt = function(template, x, y, z, temporary, playSpawn, finishEvent)
        assert(template == TEMPLATE and temporary == 1 and playSpawn == 0 and finishEvent == "")
        assert((x - 10)^2 + (z - 20)^2 >= 36^2, "Candidate violated separation before CreateAt")
        created = created + 1; return TARGET
    end
    local searchFixture = RuntimeFixture.Create(context)
    local ok, result = pcall(searchFixture.SpawnNear, searchFixture, ACTOR, options)
    cleanup()
    return ok, result, queries, created, anchors
end
local function searchOptions()
    return { Template = TEMPLATE, CandidateOffsets = { { 40, 0, 0 }, { 0, 0, 40 }, { -40, 0, 0 } },
        Radius = 4, MinHorizontalDistance = 36 }
end
do
    local ok, result, queries, created, anchors = searchSpawn(searchOptions(), { [2] = { 10, 1, 60 } })
    assert(ok and result == TARGET and queries == 2 and created == 1 and anchors == 1,
        "Candidate search did not use one anchor read and one creation after missing ground")
    ok, _, queries, created = searchSpawn(searchOptions(), { { 45, 1, 20 }, { 10, 1, 60 } })
    assert(ok and queries == 2 and created == 1, "Candidate search accepted a position below its minimum separation")
    ok, result, queries, created = searchSpawn(searchOptions(), {})
    assert(not ok and queries == 3 and created == 0 and tostring(result):find("3 candidates", 1, true),
        "Exhausted candidate search created an actor or lost its bounded diagnostic")
    local options = searchOptions()
    for i = 4, 16 do options.CandidateOffsets[i] = { 40, 0, 0 } end
    ok, _, queries, created = searchSpawn(options, {})
    assert(not ok and queries == 16 and created == 0, "Candidate search exceeded its budget of sixteen queries")
    ok, _, queries, created, anchors = searchSpawn(searchOptions(), { { 50, 1, 20 } }, nil, true)
    assert(not ok and queries == 0 and created == 0 and anchors == 0, "Expired search read positions or created an actor")
end
for _, invalid in ipairs({ { 50 }, { 50, 1 }, { 0/0, 1, 20 }, { 50, "1", 20 }, { 50, 1, math.huge },
    function() error("native position query failed") end }) do
    local ok, _, queries, created = searchSpawn(searchOptions(), { invalid, { 10, 1, 60 } })
    assert(not ok and queries == 1 and created == 0, "Invalid query output was hidden by a later successful candidate")
end
for _, malformed in ipairs({ "empty", "sparse", "spaced", "seventeen", "mixed", "bad-last", "extra-coordinate", "minimum", "false-minimum", "overflow" }) do
    local options = searchOptions()
    if malformed == "empty" then options.CandidateOffsets = {}
    elseif malformed == "sparse" then options.CandidateOffsets[2] = nil
    elseif malformed == "spaced" then options.CandidateOffsets = { [1] = { 40, 0, 0 }, [3] = { 0, 0, 40 }, [5] = { -40, 0, 0 } }
    elseif malformed == "seventeen" then for i = 4, 17 do options.CandidateOffsets[i] = { 40, 0, 0 } end
    elseif malformed == "mixed" then options.Offset = { 40, 0, 0 }
    elseif malformed == "bad-last" then options.CandidateOffsets[3][3] = 0/0
    elseif malformed == "extra-coordinate" then options.CandidateOffsets[3].Other = 1
    elseif malformed == "minimum" then options.MinHorizontalDistance = -1
    elseif malformed == "false-minimum" then options.MinHorizontalDistance = false
    else options.MinHorizontalDistance = 1e308 end
    local ok, _, queries, created = searchSpawn(options, { { 50, 1, 20 } })
    assert(not ok and queries == 0 and created == 0, "Candidate validation was partial: " .. malformed)
end
for _, found in ipairs({ false, true }) do
    local ok, _, queries, created = searchSpawn(searchOptions(), found and { { 50, 1, 20 } } or {},
        function(_, expire) expire() end)
    assert(not ok and queries == 1 and created == 0, "Expired candidate search continued or created an actor")
end

reset()
-- A host beside a cliff may have no ground on one side of it. A single Offset keeps
-- its distance and tries the other directions; the caller's own list does not grow.
do
    local ok, result, queries, created = searchSpawn({ Template = TEMPLATE, Offset = { 40, 0, 0 }, Radius = 4,
        MinHorizontalDistance = 36 }, { [3] = { 10, 1, -20 } })
    assert(ok and result == TARGET and queries == 3 and created == 1, "A single offset without ground did not try another direction")
    ok, result, queries, created = searchSpawn({ Template = TEMPLATE, Offset = { 40, 0, 0 }, Radius = 4 }, {})
    assert(not ok and queries == 8 and created == 0 and tostring(result):find("8 candidates", 1, true),
        "Exhausted directions created an actor or lost their diagnostic")
    ok, _, queries = searchSpawn({ Template = TEMPLATE, Offset = { 0, 2, 0 }, Radius = 4 }, {})
    assert(not ok and queries == 1, "An offset without a direction was repeated")
    for _, offset in ipairs({ { 0/0, 0, 0 }, { 40, 0 }, { 40, "0", 0 }, "far" }) do
        local tried, malformed, asked, made = searchSpawn({ Template = TEMPLATE, Offset = offset, Radius = 4 }, { { 50, 1, 20 } })
        assert(not tried and malformed and asked == 0 and made == 0, "A malformed single offset reached the world")
    end
end

-- Dry skips a candidate whose ground tile is water; an unreadable tile counts as dry.
do
    local tiles = {}
    Ext.Level = { GetTileDebugInfo = function(p) return tiles[p[1]] end }
    local options = searchOptions(); options.Dry = true
    tiles[50] = { GroundSurface = "Deepwater" }
    local ok, _, queries, created = searchSpawn(options, { { 50, 1, 20 }, { 10, 1, 60 } })
    assert(ok and queries == 2 and created == 1, "A dry spawn accepted deep water")
    tiles[10] = { GroundSurface = "Water" }
    ok, _, queries, created = searchSpawn(options, { { 50, 1, 20 }, { 10, 1, 60 }, { 10, 1, 60 } })
    assert(not ok and queries == 3 and created == 0, "A dry spawn without dry ground created an actor")
    ok, _, queries = searchSpawn(searchOptions(), { { 50, 1, 20 } })
    assert(ok and queries == 1, "Water was rejected without being asked")
    options.Dry = "yes"
    ok, _, queries = searchSpawn(options, { { 50, 1, 20 } })
    assert(not ok and queries == 0, "An invalid Dry option was accepted")
    Ext.Level = nil
end

-- Companions: an anchor only stands where the rest of its formation finds ground. In a
-- measured run the first anchor place was a dry spot with water on every side of it.
do
    local function formation(ground, change)
        reset()
        local queries, created = 0, nil
        Osi.GetPosition = function() return 0, 0, 0 end
        Ext.Level = { GetTileDebugInfo = function(p) return { GroundSurface = ground(p[1], p[3]) == "water" and "WaterDeep" or "None" } end }
        Osi.FindValidPosition = function(x, y, z) queries = queries + 1; if ground(x, z) ~= "none" then return x, y, z end end
        Osi.CreateAt = function(_, x, _, z) created = { x, z }; return TARGET end
        local options = { Template = TEMPLATE, CandidateOffsets = { { 0, 0, -9 }, { 9, 0, 0 } }, Radius = 1, MinHorizontalDistance = 8, Dry = true,
            Companions = { { CandidateOffsets = { { 2, 0, 0 }, { -2, 0, 0 } }, Radius = 0.6, MinHorizontalDistance = 1.5, Dry = true },
                { CandidateOffsets = { { 2, 0, 0 }, { -2, 0, 0 } }, Radius = 0.6, MinHorizontalDistance = 1.5, Dry = true } } }
        if change then change(options) end
        local current = RuntimeFixture.Create(context)
        local ok, why = pcall(current.SpawnNear, current, ACTOR, options)
        cleanup()
        Ext.Level = nil
        return ok, tostring(why), created, queries
    end
    local function dry() return "dry" end
    local function pond(x, z) return z < -8 and x ~= 0 and "water" or "dry" end
    local ok, _, created = formation(dry)
    assert(ok and created[2] == -9, "An open place was not used first")
    ok, _, created = formation(pond)
    assert(ok and created[1] == 9 and created[2] == 0, "The anchor landed where its companions have no dry ground")
    ok, _, created = formation(pond, function(o) o.Companions = nil end)
    assert(ok and created[2] == -9, "The double lost the dry spot between the water")
    local why
    ok, why, created = formation(function(x, z) return z < -8 and x ~= 0 and "none" or x > 10 and "water" or "dry" end)
    assert(not ok and created == nil and why:find("no place for companion 1 around 0.00, 0.00, -9.00", 1, true)
        and why:find("no place for companion 2 around 9.00, 0.00, 0.00", 1, true) and why:find("already holds another actor", 1, true),
        "Two companions shared one place, or the reason was lost: " .. why)
    -- A companion of a companion is planned around the place the first one takes.
    local function nested(o) o.Companions[2] = nil; o.Companions[1].Companions = { { CandidateOffsets = { { 0, 0, 3 } }, Radius = 0.6, Dry = true } } end
    ok, _, created = formation(function(x, z) return x == 2 and z == -6 and "water" or x == -2 and z == -6 and "none" or "dry" end, nested)
    assert(ok and created[1] == 9, "A nested companion without ground was ignored")
    -- Companions that depend on the place are asked for each candidate.
    local asked = {}
    ok, _, created = formation(pond, function(o) o.Companions = function(x, y, z)
        asked[#asked + 1] = { x, y, z }
        return { { CandidateOffsets = { { 2, 0, 0 } }, Radius = 0.6, Dry = true } }
    end end)
    assert(ok and created[1] == 9 and #asked == 2 and asked[1][3] == -9 and asked[2][1] == 9, "Companions of a place were not planned around it")
    ok = formation(dry, function(o) o.Companions = function() return { { Radius = 0 } } end end)
    assert(not ok, "Invalid companions of a place were accepted")
    for name, change in pairs({
        ["no table"] = function(o) o.Companions = 3 end, ["bad radius"] = function(o) o.Companions[2].Radius = 0 end,
        ["sparse"] = function(o) o.Companions[4] = o.Companions[1] end, ["not dry"] = function(o) o.Companions[1].Dry = 1 end,
        ["both offsets"] = function(o) o.Companions[1].Offset = { 1, 0, 0 } end,
        ["too deep"] = function(o) nested(o); nested(o.Companions[1]) end,
        ["nine"] = function(o) for index = 3, 9 do o.Companions[index] = o.Companions[1] end end,
    }) do
        local passed, _, made, asked = formation(dry, change)
        assert(not passed and made == nil and asked == 0, "Invalid companions reached the world: " .. name)
    end
end

reset()
local activeBoost = nil
local failBoost = false
Osi.AddBoosts = function(actor, boosts, source, owner)
    assert(actor == ACTOR and boosts == "RollBonus(Attack,100)")
    assert(source == "HARNESS_FIXTURE_TEST" and owner == ACTOR)
    activeBoost = { actor, boosts, source, owner }
    if failBoost then
        error("boost failed after mutation")
    end
end
Osi.RemoveBoosts = function(actor, boosts, onlyFirst, source, owner)
    assert(activeBoost ~= nil)
    assert(actor == activeBoost[1] and boosts == activeBoost[2])
    assert(onlyFirst == 0 and source == activeBoost[3] and owner == activeBoost[4])
    activeBoost = nil
end
fixture = RuntimeFixture.Create(context)
fixture:Boost(ACTOR, "RollBonus(Attack,100)", "HARNESS_FIXTURE_TEST", ACTOR)
assert(activeBoost ~= nil)
cleanup()
assert(activeBoost == nil, "Cleanup retained its boost")
assert(not pcall(function()
    fixture:Boost(ACTOR, "RollBonus(Attack,100)", "HARNESS_FIXTURE_TEST", ACTOR)
end), "Closed fixture accepted a boost")

reset()
fixture = RuntimeFixture.Create(context)
failBoost = true
assert(not pcall(function()
    fixture:Boost(ACTOR, "RollBonus(Attack,100)", "HARNESS_FIXTURE_TEST", ACTOR)
end))
cleanup()
assert(activeBoost == nil, "A partial boost failure leaked its mutation")

local positionalCases = 0
local function positional(variant)
    positionalCases = positionalCases + 1
    reset()
    local deadline, requests, sent = 10000, {}, false
    context.GetDeadlineEpochMs = function() return deadline end
    local id = { Prototype = "Zone_Test", OriginatorPrototype = "Zone_Test", SourceType = "Boost",
        Source = TARGET, ProgressionSource = TEMPLATE, SpellCastSource = ACTOR }
    local caster = { SpellBook = { Spells = { { Id = id } } } }
    local definition = { SpellType = "Zone", Shape = "Cone", Range = 4.5 }
    local point, victim = { 14, 1, 20 }, {}
    Ext.Entity = { Get = function(actor)
        if actor == TARGET then return variant == "aimed" and victim or nil end
        assert(actor == ACTOR); return caster
    end }
    Ext.Types = { Serialize = function(value) local result = {}; for key, child in pairs(value) do result[key] = child end; return result end }
    Ext.Stats = { Get = function() if variant == "expired-read" then deadline = nil end; return definition end }
    -- Osi.UseSpellAtPosition casts a zone without its saves and its costs.
    Ext.System = { ServerCastRequest = { NetworkStartRequests = requests } }
    Osi.UseSpellAtPosition = function() error("A zone must be a client request") end
    Osi.GetPosition = function() return 10, 1, 20 end
    if variant == "expired" then deadline = nil
    elseif variant == "busy" then caster.SpellCastIsCasting = {}
    elseif variant == "missing-book" then caster.SpellBook = nil
    elseif variant == "missing-spell" then caster.SpellBook.Spells = {}
    elseif variant == "ambiguous" then caster.SpellBook.Spells[2] = { Id = id }
    elseif variant == "partial-id" then id.Source = nil
    elseif variant == "other-type" then definition.SpellType = "Target"
    elseif variant == "other-shape" then definition.Shape = "Circle"
    elseif variant == "square" then definition.Shape = "Square"; definition.Base = 6
    elseif variant == "square-zero-base" then definition.Shape = "Square"; definition.Base = 0
    elseif variant == "square-missing-base" then definition.Shape = "Square"
    elseif variant == "zero-direction" then point = { 10, 4, 20 }
    elseif variant == "overflow-direction" then point = { 1e308, 1, 1e308 }
    elseif variant == "missing-coordinate" then point[2] = nil
    elseif variant == "extra-coordinate" then point[4] = 0
    elseif variant == "mixed-coordinate" then point.Other = 0
    elseif variant == "string-coordinate" then point[2] = "1"
    elseif variant == "nan-coordinate" then point[2] = 0/0
    elseif variant == "infinite-coordinate" then point[1] = math.huge
    elseif variant == "float-overflow" then point[2] = 1e100
    elseif variant == "vertical-range" then point[2] = 100
    elseif variant == "range-unreadable" then definition.Range = nil
    elseif variant == "origin-float-overflow" then Osi.GetPosition = function() return 10,1e100,20 end
    elseif variant == "origin-unreadable" then Osi.GetPosition = function() return 10,nil,20 end
    elseif variant == "origin-error" then Osi.GetPosition = function() error("origin read failed") end
    elseif variant == "spellbook-limit" then for index = 2, 513 do caster.SpellBook.Spells[index] = { Id = { Prototype = "Other" } } end
    end
    local current = RuntimeFixture.Create(context)
    if variant == "closed" then cleanup() end
    local ok = pcall(function() current:CastSpellAtPosition(ACTOR,"Zone_Test",point,(variant == "aimed" or variant == "lost-aim") and TARGET or nil); sent = true end)
    if variant == "pass" or variant == "square" or variant == "aimed" then
        assert(ok and sent and #requests == 1, "Positional request not dispatched synchronously")
        local request = requests[1]
        local target = request.Targets[1]
        assert(request.Caster == caster and request.Spell.Prototype == "Zone_Test" and request.CastOptions[1] == "FromClient")
        assert(#request.Targets == 1 and target.TargetingType == "Zone" and target.Target == (variant == "aimed" and victim or nil))
        assert(target.Position[1] == 14 and target.Position[2] == 1 and target.Position[3] == 20)
        assert(id.Source == TARGET and id.ProgressionSource == TEMPLATE and id.SpellCastSource == ACTOR,
            "Grant inspection mutated the actual SpellId")
        point[1] = 999
        assert(target.Position[1] == 14, "The request retained mutable coordinates")
    else assert(not ok and not sent and #requests == 0, "Unsafe positional request: " .. variant) end
    if variant ~= "closed" then cleanup() end
end
for _, variant in ipairs({ "pass", "aimed", "lost-aim", "expired", "expired-read", "busy", "missing-book", "missing-spell", "ambiguous", "partial-id",
    "other-type", "other-shape", "zero-direction", "overflow-direction", "missing-coordinate", "extra-coordinate", "mixed-coordinate",
    "string-coordinate", "nan-coordinate", "infinite-coordinate", "float-overflow", "vertical-range", "range-unreadable",
    "origin-float-overflow", "origin-unreadable", "origin-error", "spellbook-limit", "closed", "square", "square-zero-base", "square-missing-base" }) do
    positional(variant)
end
print("BG3 positional fixture: " .. positionalCases .. " cases passed")

-- Native Stats reads SpellProperties as groups of functors. PropertyContext is
-- a bitfield whose GROUND label indexes to a boolean in SE32.
local groundCases = 0
local function groundPosition(variant)
    groundCases = groundCases + 1
    reset()
    local deadline, requests = 10000, {}
    context.GetDeadlineEpochMs = function() return deadline end
    local spell = "Target_Owned_GroundFixture"
    if variant == "external-spell" then spell = "Target_ExternalGroundFixture" end
    local id = { Prototype = spell, OriginatorPrototype = spell, SourceType = "Boost",
        Source = TARGET, ProgressionSource = TEMPLATE }
    local caster = { SpellBook = { Spells = { { Id = id } } } }
    local ground = { PropertyContext = { GROUND = true } }
    local definition = { SpellType = "Target", TargetRadius = "27",
        SpellProperties = { { Functors = { ground } } } }
    local point = { 37, 1, 20 }
    Ext.Entity = { Get = function(actor) assert(actor == ACTOR); return caster end }
    Ext.Types = { Serialize = function(value) local result = {}; for k, v in pairs(value) do result[k] = v end; return result end }
    Ext.Stats = { Get = function() if variant == "expired-read" then deadline = nil end; return definition end }
    Ext.System = { ServerCastRequest = { NetworkStartRequests = setmetatable({}, { __newindex = function()
        error("Ground cast must use the public native entry point")
    end }) } }
    Osi.UseSpellAtPosition = function(...) requests[#requests + 1] = { ... } end
    Osi.GetPosition = function() return 10, 1, 20 end
    if variant == "same-position" then point = { 10, 1, 20 }
    elseif variant == "no-properties" then definition.SpellProperties = nil
    elseif variant == "no-ground" then ground.PropertyContext.GROUND = false
    elseif variant == "missing-context" then ground.PropertyContext = nil
    elseif variant == "nonboolean-ground" then ground.PropertyContext.GROUND = "GROUND"
    elseif variant == "wrong-type" then definition.SpellType = "Projectile"
    elseif variant == "order" or variant == "order-unpaid" then
        definition.SpellProperties, definition.SpellFlags = nil, { "CannotTargetCharacter", "CannotTargetItems" }
    elseif variant == "order-creature" then definition.SpellProperties, definition.SpellFlags = nil, { "CannotTargetItems" }
    elseif variant == "out-of-range" then point[1] = 37.01
    elseif variant == "vertical-range" then point = { 10, 28.01, 20 }
    elseif variant == "no-radius" then definition.TargetRadius = nil; definition.Range = 100
    elseif variant == "nonfinite-radius" then definition.TargetRadius = math.huge
    elseif variant == "zero-radius" then definition.TargetRadius = 0
    elseif variant == "missing-coordinate" then point[2] = nil
    elseif variant == "ambiguous" then caster.SpellBook.Spells[2] = { Id = id }
    elseif variant == "partial-id" then id.Source = nil
    elseif variant == "missing-spell" then caster.SpellBook.Spells = {}
    elseif variant == "busy" then caster.SpellCastIsCasting = {}
    elseif variant == "expired" then deadline = nil
    elseif variant == "groups-limit" then
        definition.SpellProperties = {}
        for i = 1, 65 do definition.SpellProperties[i] = { Functors = {} } end
        definition.SpellProperties[65].Functors = { ground }
    elseif variant == "functors-limit" then
        local functors = {}
        for i = 1, 65 do functors[i] = { PropertyContext = { GROUND = false } } end
        functors[65] = ground
        definition.SpellProperties = { { Functors = functors } }
    end
    -- A Paid cast is a client request: BG3 charges it, unlike the Osiris call.
    local paid = {}
    local pays = variant == "paid" or variant == "order" or variant == "order-creature"
    if pays then Ext.System.ServerCastRequest.NetworkStartRequests = paid end
    local current = RuntimeFixture.Create(context)
    if variant == "closed" then cleanup() end
    local ok, err = pcall(function()
        current:CastSpellAtPosition(ACTOR, spell, point, nil, pays and { Paid = true } or nil)
    end)
    -- An order to a place has no GROUND functor and only goes as a client request.
    if variant == "paid" or variant == "order" then
        assert(ok and #requests == 0 and #paid == 1, "Paid ground request not dispatched: " .. tostring(err))
        local request = paid[1]
        assert(request.Caster == caster and request.Spell.Prototype == spell and request.Spell.Source == TARGET
            and #request.CastOptions == 1 and request.CastOptions[1] == "FromClient" and #request.Targets == 1
            and request.Targets[1].TargetingType == "Target", "Paid ground request is not a client request")
        for axis = 1, 3 do assert(request.Targets[1].Position[axis] == point[axis], "Paid ground position") end
    elseif variant == "pass" or variant == "same-position" then
        assert(ok and #requests == 1, "Ground request not dispatched: " .. tostring(err))
        local request = requests[1]
        assert(#request == 6 and request[1] == ACTOR and request[2] == spell and request[6] == 1)
        assert(request[3] == point[1] and request[4] == point[2] and request[5] == point[3])
        assert(id.Source == TARGET and id.ProgressionSource == TEMPLATE, "Ground grant provenance changed")
    else assert(not ok and #requests == 0 and #paid == 0, "Unsafe ground request: " .. variant) end
    if variant ~= "closed" then cleanup() end
end
for _, variant in ipairs({ "pass", "paid", "order", "order-unpaid", "order-creature", "same-position", "external-spell", "no-properties", "no-ground", "missing-context",
    "nonboolean-ground", "wrong-type", "out-of-range", "vertical-range", "no-radius", "nonfinite-radius", "zero-radius",
    "missing-coordinate", "ambiguous", "partial-id", "missing-spell", "busy", "expired", "expired-read", "groups-limit",
    "functors-limit", "closed" }) do groundPosition(variant) end
print("BG3 ground positional fixture: " .. groundCases .. " cases passed")

-- A jump or flight Projectile goes as one FromClient request with a position
-- target, so BG3 charges Movement (CastSpellAtPosition refuses it).
local flightCases = 0
local function flightPosition(variant)
    flightCases = flightCases + 1
    reset()
    local deadline, queued, osiris = 10000, {}, 0
    context.GetDeadlineEpochMs = function() return deadline end
    local spell = "Projectile_Fly_Spell"
    local id = { Prototype = spell, OriginatorPrototype = spell, SourceType = "Boost",
        Source = TARGET, ProgressionSource = TEMPLATE }
    local caster = { SpellBook = { Spells = { { Id = id } } } }
    local definition = { SpellType = "Projectile", TargetRadius = 18,
        SpellFlags = { "IsJump", "HasHighGroundRangeExtension", "CannotTargetCharacter", "CannotTargetItems" } }
    local point = { 13, 1, 20 }
    Ext.Entity = { Get = function(actor) assert(actor == ACTOR); return caster end }
    Ext.Types = { Serialize = function(value) local result = {}; for k, v in pairs(value) do result[k] = v end; return result end }
    Ext.Stats = { Get = function() if variant == "expired-read" then deadline = nil end; return definition end }
    Ext.System = { ServerCastRequest = { NetworkStartRequests = queued } }
    Osi.UseSpellAtPosition = function() osiris = osiris + 1 end
    Osi.GetPosition = function() return 10, 1, 20 end
    if variant == "string-flags" then definition.SpellFlags = "IsJump;CannotTargetCharacter;Stealth"
    elseif variant == "not-jump" then definition.SpellFlags = { "CannotTargetCharacter" }
    elseif variant == "targets-characters" then definition.SpellFlags = { "IsJump" }
    elseif variant == "no-flags" then definition.SpellFlags = nil
    elseif variant == "flags-limit" then
        local flags = {}; for i = 1, 64 do flags[i] = "Other" end; flags[65] = "IsJump"; flags[66] = "CannotTargetCharacter"
        definition.SpellFlags = flags
    elseif variant == "wrong-type" then definition.SpellType = "Target"
    elseif variant == "out-of-range" then point = { 28.01, 1, 20 }
    elseif variant == "vertical-range" then point = { 11, 19.1, 20 }
    elseif variant == "same-position" then point = { 10, 3, 20 }
    elseif variant == "no-radius" then definition.TargetRadius = nil
    elseif variant == "missing-coordinate" then point[2] = nil
    elseif variant == "nan-coordinate" then point[2] = 0/0
    elseif variant == "ambiguous" then caster.SpellBook.Spells[2] = { Id = id }
    elseif variant == "partial-id" then id.Source = nil
    elseif variant == "missing-spell" then caster.SpellBook.Spells = {}
    elseif variant == "busy" then caster.SpellCastIsCasting = {}
    elseif variant == "expired" then deadline = nil
    end
    local current = RuntimeFixture.Create(context)
    if variant == "closed" then cleanup() end
    local ok, err = pcall(function() current:CastFlightAtPosition(ACTOR, spell, point) end)
    if variant == "pass" or variant == "string-flags" then
        assert(ok and #queued == 1 and osiris == 0, "Flight request not queued: " .. tostring(err))
        local request = queued[1]
        assert(request.Caster == caster and #request.CastOptions == 1 and request.CastOptions[1] == "FromClient")
        assert(request.Spell.Prototype == spell and request.Spell.Source == TARGET and request.Spell.ProgressionSource == TEMPLATE)
        assert(#request.Targets == 1 and request.Targets[1].TargetingType == "Projectile" and request.Targets[1].Target == nil)
        local p = request.Targets[1].Position
        assert(p[1] == 13 and p[2] == 1 and p[3] == 20)
        point[1] = 999
        assert(p[1] == 13, "Flight request retained mutable coordinates")
    else assert(not ok and #queued == 0 and osiris == 0, "Unsafe flight request: " .. variant) end
    if variant ~= "closed" then cleanup() end
end
for _, variant in ipairs({ "pass", "string-flags", "not-jump", "targets-characters", "no-flags", "flags-limit", "wrong-type",
    "out-of-range", "vertical-range", "same-position", "no-radius", "missing-coordinate", "nan-coordinate", "ambiguous",
    "partial-id", "missing-spell", "busy", "expired", "expired-read", "closed" }) do flightPosition(variant) end
-- The general positional cast keeps refusing a Projectile.
reset()
do
    local queuedByOsiris = 0
    context.GetDeadlineEpochMs = function() return 10000 end
    Ext.Entity = { Get = function() return { SpellBook = { Spells = {} } } end }
    Ext.Stats = { Get = function() return { SpellType = "Projectile", TargetRadius = 18, SpellFlags = { "IsJump", "CannotTargetCharacter" } } end }
    Osi.UseSpellAtPosition = function() queuedByOsiris = queuedByOsiris + 1 end
    Osi.GetPosition = function() return 10, 1, 20 end
    local current = RuntimeFixture.Create(context)
    local ok, err = pcall(function() current:CastSpellAtPosition(ACTOR, "Projectile_Fly_Spell", { 13, 1, 20 }) end)
    assert(not ok and queuedByOsiris == 0 and tostring(err):find("only supports Zone cones", 1, true), tostring(err))
    cleanup(); flightCases = flightCases + 1
end
print("BG3 flight positional fixture: " .. flightCases .. " cases passed")

local zoneCases = 0
local function zoneAtActor(variant)
    zoneCases = zoneCases + 1; reset()
    local group = "03b17647-161a-42e1-9660-5ba517e80ad2"
    local deadline, requests, hookCount = 10000, {}, 0
    context.GetDeadlineEpochMs = function() return deadline end
    local id = { Prototype="Zone_Test",OriginatorPrototype="Zone_Test",SourceType="Boost",Source=TEMPLATE,ProgressionSource=ACTOR }
    local caster = { SpellBook={Spells={{Id=id,PreferredCastingResource=group}}} }
    local destination = { Health={Hp=10} }
    local p = {13,1,20}
    Osi.GetPosition = function(actor) if actor==ACTOR then return 10,1,20 end; return table.unpack(p) end
    Osi.FindValidPosition = function(x,y,z) return x,y,z end
    Osi.CreateAt = function() return TARGET end
    Osi.RequestDeleteTemporary = function() end
    Osi.Exists = function() return 1 end
    Osi.IsCharacter = function() return 1 end
    Osi.IsDead = function() return 0 end
    Osi.UseSpellAtPosition = function() error("Client cone must not invoke Osiris cast") end
    Ext.Entity = {Get=function(actor) return actor==ACTOR and caster or actor==TARGET and destination or nil end}
    local definition={SpellType="Zone",Shape="Cone",Range=5,Angle=60}
    Ext.Stats = {Get=function()
        if variant=="expired-read" then deadline=nil end
        if variant=="moved-read" then p[1]=14 end
        if variant=="busy-read" then caster.SpellCastIsCasting={} end
        return definition
    end}
    Ext.Types = {Serialize=function(value) local result={}; for k,v in pairs(value) do result[k]=v end; return result end}
    Ext.System = {ServerCastRequest={NetworkStartRequests=requests}}
    if variant=="queue-length-error" then setmetatable(requests,{__len=function() error("Queue length unavailable") end}) end
    if variant=="queue-index-invalid" then setmetatable(requests,{__len=function() return -1 end}) end
    if variant=="append-then-error" then setmetatable(requests,{__newindex=function(self,key,value)
        rawset(self,key,value); error("Queue wrote before error")
    end}) end
    local current=RuntimeFixture.Create(context)
    local target=variant=="unowned" and TARGET or current:SpawnNear(ACTOR,{Template=TEMPLATE})
    local point={13,1,20}
    if variant=="expired" then deadline=nil
    elseif variant=="closed" then cleanup()
    elseif variant=="self" then target=ACTOR
    elseif variant=="target-dead" or variant=="caster-dead" then Osi.IsDead=function(v) return v==(variant=="target-dead" and TARGET or ACTOR) and 1 or 0 end
    elseif variant=="target-missing" or variant=="caster-missing" then Osi.Exists=function(v) return v==(variant=="target-missing" and TARGET or ACTOR) and 0 or 1 end
    elseif variant=="caster-item" then Osi.IsCharacter=function(v) return v==ACTOR and 0 or 1 end
    elseif variant=="caster-dead-unreadable" then Osi.IsDead=function(v) if v==TARGET then return 0 end end
    elseif variant=="caster-read-error" then Osi.Exists=function() error("Exists failed") end
    elseif variant=="moved" then p[1]=14
    elseif variant=="nonfinite" then point[1]=0/0
    elseif variant=="extra-position" then point[4]=0
    elseif variant=="zero-direction" then point={10,1,20}; p=point
    elseif variant=="range" then definition.Range=2
    elseif variant=="range-overflow" then definition.Range=1e308
    elseif variant=="angle" then definition.Angle=0
    elseif variant=="noncone" then definition.Shape="Circle"
    elseif variant=="wrong-resource" then caster.SpellBook.Spells[1].PreferredCastingResource=TEMPLATE
    elseif variant=="nil-resource" then caster.SpellBook.Spells[1].PreferredCastingResource=nil
    elseif variant=="ambiguous" then caster.SpellBook.Spells[2]=caster.SpellBook.Spells[1]
    elseif variant=="partial-id" then id.Source=nil
    elseif variant=="missing-book" then caster.SpellBook=nil
    elseif variant=="missing-grant" then caster.SpellBook.Spells={}
    elseif variant=="target-method" or variant=="targets-method" then definition.SpellType="Target"
    end
    local ok=pcall(function()
        if variant=="target-method" then current:CastSpell(ACTOR,"Zone_Test",target)
        elseif variant=="targets-method" then current:CastSpellTargets(ACTOR,"Zone_Test",{target})
        else current:CastZoneAtActor(ACTOR,"Zone_Test",target,point,group,
            variant=="invalid-hook" and true or function() hookCount=hookCount+1 end) end
    end)
    if variant=="pass" or variant=="target-method" or variant=="targets-method" then
        assert(ok and #requests==1,"Owned actor cone request was not dispatched")
        local r=requests[1]
        assert(r.Caster==caster and r.Targets[1].Target==destination and #r.Targets==1
            and r.Targets[1].TargetProxy==nil and #r.CastOptions==1 and r.CastOptions[1]=="FromClient" and r.Spell.Source==TEMPLATE)
        if variant=="pass" then
            assert(hookCount==1,"Dispatch hook did not precede append")
            assert(r.Targets[1].Position[1]==13 and r.Targets[1].TargetingType=="Zone")
            point[1]=900; assert(r.Targets[1].Position[1]==13,"Queued position retained mutable input")
        else assert(r.Targets[1].TargetingType=="Target" and r.Targets[1].Position==nil) end
    elseif variant=="append-then-error" then
        assert(not ok and hookCount==1 and rawget(requests,1),"Ambiguous append lost its attempted marker")
    else assert(not ok and hookCount==0 and rawget(requests,1)==nil,"Invalid client cone dispatched: "..variant) end
    if variant~="closed" then cleanup() end
end
for _,variant in ipairs({"pass","unowned","self","expired","expired-read","closed","target-dead","caster-dead",
    "target-missing","caster-missing","caster-item","caster-dead-unreadable","caster-read-error","moved","moved-read",
    "busy-read","nonfinite","extra-position","zero-direction","range","range-overflow","angle","noncone","wrong-resource","nil-resource",
    "ambiguous","partial-id","missing-book","missing-grant","target-method","targets-method","invalid-hook",
    "queue-length-error","queue-index-invalid","append-then-error"}) do zoneAtActor(variant) end
print("BG3 client cone fixture: "..zoneCases.." cases passed")

-- A Wizard holds Target_MageArmor as an unprepared class spell before the
-- scenario's UnlockSpell boost adds a second, castable entry. BG3 answers
-- CantCast to a request that names the first one.
local grantCases = 0
local function duplicateGrant(variant)
    grantCases = grantCases + 1; reset()
    local requests, printed = {}, {}
    local class = { Id = { Prototype = "Target_Test", OriginatorPrototype = "Target_Test", SourceType = "Learned",
        Source = "a865965f-501b-46e9-9eaa-7748e8c04d09", ProgressionSource = TEMPLATE }, PrepareType = "RequiresPreparation" }
    local boost = { Id = { Prototype = "Target_Test", OriginatorPrototype = "Target_Test", SourceType = "Boost",
        Source = TARGET, ProgressionSource = TEMPLATE }, PrepareType = "AlwaysPrepared" }
    local caster = { SpellBook = { Spells = { class, boost } }, SpellBookPrepares = { PreparedSpells = {} } }
    local options
    if variant == "single" then caster.SpellBook.Spells = { class }
    elseif variant == "prepared-class" then
        caster.SpellBookPrepares.PreparedSpells = { { OriginatorPrototype = "Target_Test", SourceType = "Learned",
            Source = class.Id.Source, ProgressionSource = TEMPLATE } }
    elseif variant == "numeric-prepare" then class.PrepareType = 1; boost.PrepareType = 0
    elseif variant == "named-boost" or variant == "prepared-named" then
        options = { SourceType = "Boost" }
        if variant == "prepared-named" then caster.SpellBookPrepares.PreparedSpells = { { OriginatorPrototype = "Target_Test",
            SourceType = "Learned", Source = class.Id.Source, ProgressionSource = TEMPLATE } } end
    elseif variant == "named-absent" then options = { SourceType = "Boost" }; caster.SpellBook.Spells = { class }
    elseif variant == "bad-options" then options = { Ability = "Intelligence" }
    elseif variant == "bad-identity" then options = { Identified = "yes" }
    elseif variant == "null-guid" then options = { Identified = false }
    end
    Ext.Utils.GenerateGuid = function() return "cast-guid" end
    Ext.Entity = { Get = function(actor) if actor == ACTOR then return caster end; return { Health = { Hp = 10 } } end }
    Ext.Types = { Serialize = function(value) local result = {}; for key, child in pairs(value) do result[key] = child end; return result end }
    Ext.Stats = { Get = function() return { SpellType = "Target" } end }
    Ext.System = { ServerCastRequest = { NetworkStartRequests = requests } }
    Ext.Utils.Print = function(line) printed[#printed + 1] = line end
    local current = RuntimeFixture.Create(context)
    local ok, err = pcall(function() current:CastSpell(ACTOR, "Target_Test", TARGET, options) end)
    Ext.Utils.Print = function() end
    if variant == "named-absent" or variant == "bad-options" or variant == "bad-identity" then
        assert(not ok and #requests == 0, "Invalid grant selection dispatched: " .. variant)
    else
        assert(ok and #requests == 1, "Grant request not dispatched: " .. variant .. " " .. tostring(err))
        assert(requests[1].RequestGuid == (variant ~= "null-guid" and "cast-guid" or nil),
            "Every cast carries a GUID of its own unless the scenario asks for the null one: " .. variant)
        local sent = requests[1].Spell.SourceType
        if variant == "single" or variant == "prepared-class" then
            assert(sent == "Learned", "The first entry must stay the request when it is the only one or castability is shared: " .. variant)
        else
            assert(sent == "Boost", "The castable grant was not sent: " .. variant)
        end
        if variant == "single" then
            assert(#printed == 1 and printed[1]:find("one SpellBook entry that is not ready", 1, true) and printed[1]:find("PrepareType=RequiresPreparation", 1, true),
                "The only entry is not prepared and nothing says so")
        elseif variant == "named-boost" or variant == "prepared-named" then
            assert(#printed == 0, "A single selected entry must not log duplicates: " .. variant)
        else assert(#printed == 1 and printed[1]:find("2 SpellBook entries", 1, true), "Duplicate entries were not logged") end
    end
    cleanup()
end
for _, variant in ipairs({ "unprepared-class", "numeric-prepare", "single", "prepared-class", "named-boost",
    "prepared-named", "named-absent", "bad-options", "bad-identity", "null-guid" }) do duplicateGrant(variant) end
print("BG3 duplicate grant fixture: " .. grantCases .. " cases passed")

-- BG3 lists a spell that a boost unlocks before it takes a request for it, and answers
-- CantCast to one sent in the poll that saw it appear. The double refuses a request
-- under 500 ms, the time that a scenario had to wait. A spell that was there before is asked for at once.
do
    -- grant: a passive of PrepareActor brings the spell, and the scenario asks for it grant.Later ms
    -- after the fixture says that it is there.
    local function unlock(listedAt, busyUntil, boost, own, grant)
        reset()
        local requests, now, sentAt = {}, 0, nil
        local caster = { SpellBook = { Spells = {} } }
        local id = { Prototype = "Target_Test", OriginatorPrototype = "Target_Test", SourceType = "Boost", Source = TARGET, ProgressionSource = TEMPLATE }
        Ext.Utils.GenerateGuid = function() return "cast-guid" end
        Ext.Entity = { Get = function(actor)
            if actor ~= ACTOR then return { Health = { Hp = 10 } } end
            caster.SpellBook.Spells = now >= listedAt and { { Id = id } } or {}
            caster.SpellCastIsCasting = now < busyUntil and {} or nil
            return caster
        end }
        Ext.Types = { Serialize = function(value) local result = {}; for key, child in pairs(value) do result[key] = child end; return result end }
        Ext.Stats = { Get = function() return { SpellType = "Target" } end }
        Ext.System = { ServerCastRequest = { NetworkStartRequests = setmetatable({}, { __newindex = function(_, _, request) requests[#requests + 1] = request; sentAt = now end }) } }
        local queue, timer = {}, Ext.Timer
        Ext.Timer = { MonotonicTime = function() return now end, WaitForRealtime = function(delay, callback) queue[#queue + 1] = { now + delay, callback }; return #queue end, Cancel = function() end }
        local current = RuntimeFixture.Create(context)
        local combat, player, add, remove = Osi.IsInCombat, Osi.IsPlayer, Osi.AddBoosts, Osi.RemoveBoosts
        boost = boost or {}
        Osi.IsInCombat = function() return boost.Combat and 1 or 0 end
        Osi.IsPlayer = function() return boost.Npc and 0 or 1 end
        Osi.AddBoosts, Osi.RemoveBoosts = function() end, function() end
        if boost.On then
            now = 1000
            current:Boost(boost.On, "AC(4)", "EX_FIXTURE_TEST", boost.On)
            now = now + (boost.Later or 0)
        end
        local query = Osi.HasSpell
        if grant then
            local ready
            Osi.HasSpell = function(_, spell) return spell == "Target_Test" and now >= listedAt and passives.GrantSpell and 1 or 0 end
            current:PrepareActor(ACTOR, { Passives = { "GrantSpell" }, InheritedSpells = { GrantSpell = { "Target_Test" } } }, function() ready = now end)
            local index = 0
            while ready == nil do index = index + 1; now = queue[index][1]; queue[index][2]() end
            for used = 1, index do queue[used] = { math.huge, function() end } end
            now = ready + (grant.Later or 0)
        end
        if own then
            current:WhenSettled(ACTOR, "Target_Test", function() RuntimeFixture.SendCastRequest({}) end, { TARGET })
        else current:CastSpell(ACTOR, "Target_Test", TARGET) end
        for index = 1, 60 do
            local row = queue[index]
            if row == nil then break end
            if row[1] < math.huge then now = row[1]; row[2]() end
        end
        assert(#requests == 1, "One request for a spell listed at " .. listedAt)
        cleanup()
        Osi.HasSpell = query
        Osi.IsInCombat, Osi.IsPlayer, Osi.AddBoosts, Osi.RemoveBoosts = combat, player, add, remove
        Ext.Timer = timer
        return sentAt
    end
    assert(unlock(0, 0) == 0, "A spell that the caster already knew waits for nothing")
    assert(unlock(0, 400) == 400, "A known spell of a busy caster goes out once the caster is idle")
    local sent = unlock(300, 0)
    assert(sent - 300 >= 500 and sent <= 1000, "A just unlocked spell was asked for after " .. sent - 300 .. " ms")
    assert(unlock(300, 2000) == 2000, "The unlock settles while the caster is busy")
    print("BG3 just unlocked spell fixture: 4 cases passed")

    -- With an AC boost on the caster in the poll before the request, BG3
    -- answers CantCast for a spell that the caster had known for a second.
    local after = unlock(0, 0, { On = ACTOR }) - 1000
    assert(after >= 500 and after <= 1000, "A boosted caster was asked for a known spell after " .. after .. " ms")
    assert(unlock(0, 0, { On = ACTOR, Combat = true }) - 1000 >= 500, "A boosted player in combat waits too")
    assert(unlock(0, 0, { On = ACTOR, Later = 400 }) - 1000 >= 500, "The wait counts from the boost, not from the request")
    assert(unlock(0, 0, { On = ACTOR, Later = 700 }) == 1700, "A boost already settled waits for nothing")
    -- The boost of the target pins its save or its Armor Class, and shows 300 to 500 ms later.
    assert(unlock(0, 0, { On = TARGET }) - 1000 >= 500, "A cast rolled against a target before its boost was published")
    assert(unlock(0, 0, { On = TARGET, Combat = true, Npc = true }) == 1000, "The boost of a target cost an NPC its free turn")
    assert(unlock(0, 0, { On = TARGET, Later = 700 }) == 1700, "A boost of the target already settled waits for nothing")
    assert(unlock(0, 0, { On = ACTOR, Combat = true, Npc = true }) == 1000, "The free turn of an NPC in combat is too short to wait")

    -- The same holds for a request that a scenario builds itself.
    assert(unlock(0, 0, nil, true) == 0, "An own request waited for nothing")
    for _, actor in ipairs({ ACTOR, TARGET }) do
        assert(unlock(0, 0, { On = actor }, true) - 1000 >= 500, "An own request left before the boosts were published")
    end
    assert(unlock(0, 0, { On = ACTOR, Combat = true, Npc = true }, true) == 1000, "An own request cost an NPC its free turn")
    print("BG3 just boosted caster fixture: 12 cases passed")

    -- A spell that came with a passive of PrepareActor and was asked for a few polls later ended
    -- in BG3 with CastSpellFailed and no UsingSpell.
    for _, later in ipairs({ 0, 300 }) do
        local gap = unlock(300, 0, nil, false, { Later = later }) - 300
        assert(gap >= 500 and gap <= 1000, "A spell of a new passive was asked for " .. gap .. " ms after it arrived")
        assert(unlock(300, 0, nil, true, { Later = later }) - 300 >= 500, "An own request left before the spell of a new passive settled")
    end
    assert(unlock(300, 0, nil, false, { Later = 900 }) == 1200, "A settled spell of a new passive waits for nothing")
    assert(unlock(0, 0, { Combat = true, Npc = true }, false, { Later = 0 }) == 0, "The spell of a new passive cost an NPC its free turn")
end
print("BG3 spell of a new passive fixture: 6 cases passed")

-- What a mod changes on the caster by itself (CasterQuiet.lua). A choice took its own button away once
-- CastedSpell was out, and BG3 refused the next cast of that character in the same poll, 86 ms later
-- and after one more spawn.
do
    -- plan: { ms, event, actor, name } rows that Osiris raises, or { ms, "Boost" } for a boost of a script.
    -- options: Npc, Combat, Busy (ms until which a cast is running), Every (ms: a status that comes back for
    -- ever), Kind ("Own": a request that the scenario builds, "Teleport" or "Several"), Without (the fixture
    -- without CasterQuiet).
    -- Returns when the request left and what the log says.
    local function ask(plan, options)
        reset()
        options = options or {}
        local now, sentAt, requests, queue, listeners, sessions, printed, extra = 0, nil, 0, {}, {}, {}, {}, 0
        local id = { Prototype = "Target_Test", OriginatorPrototype = "Target_Test", SourceType = "Boost", Source = TARGET, ProgressionSource = TEMPLATE }
        local boosts = {}
        local caster = { SpellBook = { Spells = { { Id = id } } }, BoostsContainer = { Boosts = { { Type = "AC", Boosts = boosts } } } }
        local events, osiris, stats, print_, timer, loaded = Ext.Events, Ext.Osiris, Ext.Stats, Ext.Utils.Print, Ext.Timer, Mods.BG3InGameHarness.CasterQuiet
        local combat, player, position, exists, dead = Osi.IsInCombat, Osi.IsPlayer, Osi.GetPosition, Osi.Exists, Osi.IsDead
        Osi.IsInCombat = function() return options.Combat and 1 or 0 end
        Osi.IsPlayer = function() return options.Npc and 0 or 1 end
        Osi.GetPosition, Osi.Exists, Osi.IsDead = function() return 1, 2, 3 end, function() return 1 end, function() return 0 end
        Ext.Utils.Print = function(text) printed[#printed + 1] = text end
        Ext.Utils.GenerateGuid = function() return "cast-guid" end
        Ext.Entity = { Get = function(actor)
            if actor ~= ACTOR then return { Health = { Hp = 10 } } end
            caster.SpellCastIsCasting = now < (options.Busy or 0) and {} or nil
            return caster
        end }
        Ext.Types = { Serialize = function(value) local result = {}; for key, child in pairs(value) do result[key] = child end; return result end }
        Ext.Stats = { Get = function(name)
            if name == "PLAIN" then return { Boosts = "", Passives = "", StatusType = "BOOST" } end
            if name == "GIVES_PASSIVE" then return { Boosts = "", Passives = "Darkvision", StatusType = "BOOST" } end
            if name == "FORM" then return { Boosts = "", StatusType = "POLYMORPHED" } end
            if name == "SELECT" then return { Boosts = "UnlockSpell(Shout_Test)", StatusType = "BOOST" } end
            return { SpellType = options.Kind == "Teleport" and "Teleportation" or "Target" }
        end }
        Ext.Events = { SessionLoaded = { Subscribe = function(_, fn) sessions[#sessions + 1] = fn end } }
        Ext.Osiris = { RegisterListener = function(name, _, _, fn) listeners[name] = fn end }
        Ext.System = { ServerCastRequest = { NetworkStartRequests = setmetatable({}, { __newindex = function() requests = requests + 1; sentAt = now end }) } }
        local function later(delay, fn) queue[#queue + 1] = { now + delay, fn }; return #queue end
        Ext.Timer = { MonotonicTime = function() return now end, WaitForRealtime = later, Cancel = function() end }
        Mods.BG3InGameHarness.CasterQuiet = not options.Without and dofile(LUA_ROOT .. "Server/CasterQuiet.lua") or nil
        for _, fn in ipairs(sessions) do fn(); fn() end
        local current = RuntimeFixture.Create(context)
        local function raise(row)
            if row[2] == "Boost" then extra = extra + 1; boosts[extra] = {}
            elseif listeners[row[2]] then listeners[row[2]](row[3] or ACTOR, row[4], TARGET, 0, 0) end
        end
        -- The request is asked for at 5000 ms, in the poll that the events of that moment reach.
        for _, row in ipairs(plan) do later(5000 + row[1], function() raise(row) end) end
        if options.Every then
            local function again() raise({ 0, "StatusApplied", ACTOR, "SELECT" }); later(options.Every, again) end
            later(5000, again)
        end
        later(5000, function()
            if options.Kind == "Own" then current:WhenSettled(ACTOR, "Target_Test", function() RuntimeFixture.SendCastRequest({}) end, { TARGET })
            elseif options.Kind == "Teleport" then current:CastTeleport(ACTOR, "Target_Test", TARGET)
            elseif options.Kind == "Several" then current:CastSpellTargets(ACTOR, "Target_Test", { TARGET })
            else current:CastSpell(ACTOR, "Target_Test", TARGET) end
        end)
        for _ = 1, 2000 do
            local first
            for index, row in ipairs(queue) do if not row.Done and (first == nil or row[1] < queue[first][1]) then first = index end end
            if first == nil or queue[first][1] > 20000 or sentAt ~= nil then break end
            queue[first].Done, now = true, queue[first][1]
            queue[first][2]()
        end
        assert(requests == 1, "One request, " .. requests .. " were sent")
        cleanup()
        -- After the cleanup nobody listens, so nothing of this run reaches the next one.
        if not options.Without then
            raise({ 0, "StatusApplied", TEMPLATE, "SELECT" })
            assert(Mods.BG3InGameHarness.CasterQuiet.LastChange(TEMPLATE) == nil, "A change after the cleanup was noted")
        end
        Mods.BG3InGameHarness.CasterQuiet = loaded
        Osi.IsInCombat, Osi.IsPlayer, Osi.GetPosition, Osi.Exists, Osi.IsDead = combat, player, position, exists, dead
        Ext.Events, Ext.Osiris, Ext.Stats, Ext.Utils.Print, Ext.Timer = events, osiris, stats, print_, timer
        return sentAt - 5000, table.concat(printed, "\n")
    end
    local CHOICE = { { 0, "CastedSpell", ACTOR, "Shout_Choice" }, { 0, "StatusRemoved", ACTOR, "SELECT" } }
    for _, kind in ipairs({ "Cast", "Own", "Teleport", "Several" }) do
        local function run(plan, without) return ask(plan, { Kind = kind, Without = without }) end
        assert(run({}) == 0, "A caster at rest waits for nothing")
        local after, log = run(CHOICE)
        assert(after >= 500 and after <= 800, "The cast after a choice left after " .. after .. " ms")
        assert(log:find("[BG3 In-Game Harness fixture settle] Target_Test of " .. ACTOR .. " waited " .. after .. " ms; last change, " .. after .. " ms ago: StatusRemoved SELECT", 1, true), log)
        assert(run(CHOICE, true) == 0, "The fixture alone sees the change of the mod")
        -- The rule that answers CastedSpell acts a tick or two later: nothing has changed yet when the cast is asked for.
        after = run({ { 0, "CastedSpell", ACTOR, "Shout_Choice" }, { 66, "StatusRemoved", ACTOR, "SELECT" } })
        assert(after - 66 >= 500 and after <= 900, "A button that left 66 ms later held the cast for " .. after .. " ms")
        -- A plain cast costs the next one a fifth of a second and no more.
        after, log = run({ { -3000, "StatusApplied", ACTOR, "SELECT" }, { 0, "CastedSpell", ACTOR, "Shout_Plain" } })
        assert(after == 200, "The cast after a plain one left after " .. after .. " ms")
        assert(log:find("last change, 200 ms ago: CastedSpell Shout_Plain", 1, true), "The log names an older change: " .. log)
        assert(run({ { -700, "StatusRemoved", ACTOR, "SELECT" } }) == 0, "A change already settled waits for nothing")
        assert(run({ { -300, "StatusApplied", ACTOR, "SELECT" } }) == 300, "The wait counts from the change, not from the request")
    end
    for _, status in ipairs({ "GIVES_PASSIVE", "FORM" }) do assert(ask({ { 0, "StatusApplied", ACTOR, status } }) >= 500, status .. " changes what its holder can cast") end
    assert(ask({ { 0, "StatusApplied", ACTOR, "PLAIN" } }) == 0, "A marker without boosts holds nothing")
    assert(ask({ { 0, "StatusRemoved", TARGET, "SELECT" } }) == 0, "The boosts of another creature hold nothing")
    assert(ask(CHOICE, { Npc = true, Combat = true }) == 0, "The free turn of an NPC in combat is too short to wait")
    assert(ask(CHOICE, { Npc = true }) >= 500 and ask(CHOICE, { Combat = true }) >= 500, "Everybody else waits")
    -- A boost that a script gives has no status: only what the caster holds tells it.
    local after, log = ask({ { 0, "CastedSpell", ACTOR, "Shout_Choice" }, { 150, "Boost" } })
    assert(after >= 650 and after <= 900 and log:find("boosts or spells without a status", 1, true), "A boost without a status held the cast for " .. after .. " ms: " .. log)
    -- A caster that never rests is asked anyway, and the log names what kept it moving.
    after, log = ask({}, { Every = 300 })
    assert(after >= 4000 and after <= 4200 and log:find("leaves although its caster was never at rest in " .. after .. " ms", 1, true) and log:find("StatusApplied SELECT", 1, true), after .. " " .. log)
    -- The limit counts from the end of the cast that is still running, and the wait has time for both.
    for _, kind in ipairs({ "Cast", "Teleport", "Several" }) do
        after = ask({}, { Every = 300, Busy = 10000, Kind = kind })
        assert(after >= 5000 + 3900 and after <= 5000 + 4300, "A busy caster that never rests was asked after " .. after .. " ms")
    end
end
print("BG3 caster changed by its mod fixture: 40 cases passed")

local itemCleanupCases = 0
for _, variant in ipairs({ "owned-item", "consumed-item", "character", "ambiguous", "unknown",
    "exists-nil", "exists-error", "item-query-error", "invalid-kind", "false-kind" }) do
    reset()
    local creates, itemDeletes, characterDeletes, queries = 0, 0, 0, 0
    Osi.GetPosition = function(actor) assert(actor == ACTOR); return 10, 1, 20 end
    Osi.FindValidPosition = function() return 12, 1, 20 end
    Osi.CreateAt = function() creates = creates + 1; return TARGET end
    Osi.Exists = function(actor)
        assert(actor == TARGET); queries = queries + 1
        if variant == "exists-error" then error("unreadable existence") end
        if variant == "exists-nil" then return nil end
        return variant == "consumed-item" and 0 or 1
    end
    Osi.IsItem = function(actor)
        assert(actor == TARGET and variant ~= "consumed-item")
        if variant == "item-query-error" then error("unreadable item type") end
        return variant ~= "character" and variant ~= "unknown" and 1 or 0
    end
    Osi.IsCharacter = function(actor)
        assert(actor == TARGET and variant ~= "consumed-item")
        return (variant == "character" or variant == "ambiguous") and 1 or 0
    end
    Osi.RequestDelete = function(actor) assert(actor == TARGET); itemDeletes = itemDeletes + 1 end
    Osi.RequestDeleteTemporary = function() characterDeletes = characterDeletes + 1 end
    local current = RuntimeFixture.Create(context)
    local kind = "Item"
    if variant == "invalid-kind" then kind = "item" elseif variant == "false-kind" then kind = false end
    local created = pcall(current.SpawnNear, current, ACTOR, { Template = TEMPLATE, EntityKind = kind })
    local cleaned = pcall(cleanup)
    if variant == "invalid-kind" or variant == "false-kind" then
        assert(not created and creates == 0 and cleaned and queries == 0, "Invalid entity kind mutated the world")
    else
        assert(created and creates == 1, "Item fixture was not created")
        if variant == "owned-item" then
            assert(cleaned and itemDeletes == 1, "Item cleanup did not use RequestDelete")
        elseif variant == "consumed-item" then
            assert(cleaned and itemDeletes == 0, "Consumed item received another delete request")
        else
            assert(not cleaned and itemDeletes == 0, "Unsafe item cleanup accepted " .. variant)
        end
    end
    assert(characterDeletes == 0, "Item cleanup used the character-only deletion API")
    cleanup()
    assert(itemDeletes <= 1, "Item cleanup repeated its deletion")
    itemCleanupCases = itemCleanupCases + 1
end
print("BG3 item cleanup: " .. itemCleanupCases .. " cases passed")
print("BG3 runtime fixture test passed")
