-- The reuse of a loaded world between two scenarios of a session: the baseline read before
-- the first one, every difference that refuses the next one, and what a refusal, a finished
-- scenario or a foreign arm may never do. Runs the real server harness, runtime fixture and
-- world baseline on doubles of Script Extender. test-bg3-harness-session.lua runs this file.
local SERVER_ROOT = "mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/Server/"
local ARM_PATH = "BG3InGameHarness/TestHarness/arm.json"
local RUNS = "BG3InGameHarness/TestHarness/runs/"
local SAVE_ID = "harness-fixture__AutoSave_0"
local World = dofile("lua-tests/fixtures/reuse-world.lua")
local HOST, FRIEND, ACTOR = World.HOST, World.FRIEND, World.ACTOR
local LOAD_ORDER = { "41D551B8-e0c1-4c12-8a29-1be03b5f9054", World.MOD }

local function createEnvironment()
    local files, parsed, tokens, timers, serial, now = {}, {}, 0, {}, 0, 2000
    local sessionLoaded
    local env = { Loads = {}, Switches = { CanAutoSave = false }, Bodies = {} }
    Ext = {
        Events = { GameStateChanged = { Subscribe = function() return 1 end, Unsubscribe = function() end },
            SessionLoaded = { Subscribe = function(_, callback) sessionLoaded = callback end } },
        IO = { LoadFile = function(path) return files[path] end,
            SaveFile = function(path, contents)
                if env.FailWrites and path:find(env.FailWrites, 1, true) then return false end
                files[path] = contents
                return true
            end },
        Json = {
            Parse = function(contents) return parsed[contents] or error("invalid JSON") end,
            Stringify = function(value) tokens = tokens + 1; local token = "JSON_" .. tokens; parsed[token] = value; return token end
        },
        Mod = { GetLoadOrder = function() return env.LoadOrder end },
        Timer = {
            Cancel = function(id) if timers[id] then timers[id] = nil end return true end,
            ClockEpoch = function() return math.floor(now / 1000) end,
            MonotonicTime = function() return now end,
            WaitForRealtime = function(delay, callback)
                serial = serial + 1
                timers[serial] = { At = now + delay, Run = callback }
                return serial
            end
        },
        Utils = { GetGlobalSwitches = function() return env.Switches end, Print = function() end, PrintError = function() end }
    }
    env.LoadOrder = LOAD_ORDER
    Osi = { AutoSave = function() error("a runtime session must never save") end,
        LoadGame = function(saveId) env.Loads[#env.Loads + 1] = saveId end }
    Mods = { BG3InGameHarness = { EntityIdentity = dofile(SERVER_ROOT .. "EntityIdentity.lua") } }
    Mods.BG3InGameHarness.CastRefusals = dofile(SERVER_ROOT .. "CastRefusals.lua")
    Mods.BG3InGameHarness.RuntimeFixture = dofile(SERVER_ROOT .. "RuntimeFixture.lua")
    Mods.BG3InGameHarness.WorldRestore = dofile(SERVER_ROOT .. "WorldRestore.lua")
    Mods.BG3InGameHarness.WorldBaseline = dofile(SERVER_ROOT .. "WorldBaseline.lua")
    local restore = Mods.BG3InGameHarness.WorldRestore
    for _, key in ipairs({ "ItemTiers", "ItemCharges", "RestLog", "MarkSerials" }) do restore.AllowSavedTable("ExampleMod", key) end
    restore.AllowSavedTable("ExampleMod", "Workshop", true)
    Mods.BG3InGameHarness.WorldBaseline.TrackModVariables(World.MOD:upper(), { "ShopSupply", "Payments" })
    env.World = World.Create(Ext, Osi, Mods)
    local harness = dofile(SERVER_ROOT .. "TestHarness.lua")
    for _, id in ipairs({ "example.first", "example.second" }) do
        harness.RegisterScenario({ Id = id, Mode = "runtime", SavePolicy = "never", Run = function(context)
            env.Started = (env.Started or 0) + 1
            if env.Bodies[id] then env.Bodies[id](context); return end
            context:Assert("ran", true, "The scenario ran")
            context:Finish()
        end })
    end

    function env.Put(path, value) files[path] = Ext.Json.Stringify(value) end
    function env.Get(path) return files[path] ~= nil and parsed[files[path]] or nil end
    function env.Remove(path) files[path] = nil end
    function env.Artifact(runId, name) return env.Get(RUNS .. runId .. "/" .. name) end
    function env.SessionLoaded() sessionLoaded() end
    function env.Now() return now end
    -- Lets `ms` pass and runs every timer at its own time, in order.
    function env.Pass(ms)
        local limit = now + ms
        while true do
            local id, due
            for key, timer in pairs(timers) do
                if timer.At <= limit and (due == nil or timer.At < due.At or timer.At == due.At and key < id) then id, due = key, timer end
            end
            if due == nil then break end
            timers[id] = nil
            now = math.max(now, due.At)
            due.Run()
        end
        now = limit
    end
    -- Passes time until `done` holds, at most `ms`.
    function env.Until(done, ms, label)
        for _ = 1, ms / 50 do
            if done() then return end
            env.Pass(50)
        end
        error("never happened: " .. label, 2)
    end
    return env
end

local function arm(env, runId, position, previousRunId, overrides)
    local created = math.floor(env.Now() / 1000) * 1000
    local value = {
        schemaVersion = 2, runId = runId, scenarioId = position == 1 and "example.first" or "example.second",
        mode = "runtime", savePolicy = "never", saveId = SAVE_ID, requiredAssertionIds = { "ran" },
        createdAtEpochMs = created, expiresAtEpochMs = created + 60000, timeoutMs = 60000,
        session = { sessionId = "session-run-1", position = position, launchRunId = "run-1",
            previousRunId = previousRunId, reuseWorld = true }
    }
    for key, entry in pairs(overrides or {}) do value[key] = entry end
    return value
end
local function sendCommand(env, value)
    local created = math.max(value.createdAtEpochMs, math.floor(env.Now() / 1000) * 1000)
    env.Put(RUNS .. value.runId .. "/command.json", {
        schemaVersion = 2, runId = value.runId, scenarioId = value.scenarioId, mode = value.mode, saveId = value.saveId,
        savePolicy = value.savePolicy, requiredAssertionIds = value.requiredAssertionIds, createdAtEpochMs = created,
        expiresAtEpochMs = value.expiresAtEpochMs, timeoutMs = value.expiresAtEpochMs - created
    })
end
local function request(env, value, name, overrides)
    local body = { schemaVersion = 2, runId = value.runId, scenarioId = value.scenarioId, sessionId = "session-run-1",
        previousRunId = value.session.previousRunId, saveId = value.saveId,
        requestedAtEpochMs = value.createdAtEpochMs }
    for key, entry in pairs(overrides or {}) do body[key] = entry end
    env.Put(RUNS .. value.runId .. "/" .. name, body)
end
local function result(env, runId) return env.Artifact(runId, "result.json") end

-- The first scenario of a load, from SessionLoaded to its result.
local function first(env, overrides, status)
    local value = arm(env, "run-1", 1, nil, overrides)
    env.Put(ARM_PATH, value)
    env.Put(RUNS .. "run-1/autosave-guard.json", { schemaVersion = 2, runId = "run-1", scenarioId = value.scenarioId,
        status = "suppressed", suppressedAtEpochMs = value.createdAtEpochMs })
    env.SessionLoaded()
    sendCommand(env, value)
    env.Until(function() return result(env, "run-1") ~= nil end, 90000, "the first result")
    assert(result(env, "run-1").status == (status or "passed"), "unexpected first result " .. result(env, "run-1").status)
    env.Remove(ARM_PATH)
    return value
end
-- The next arm, which asks for the world of the run before it.
local function ask(env, runId, position, previousRunId, overrides, asked)
    local value = arm(env, runId, position, previousRunId, overrides)
    env.Put(ARM_PATH, value)
    request(env, value, "reuse-request.json", asked)
    return value
end
local function answer(env, runId)
    env.Until(function() return env.Artifact(runId, "reuse-answer.json") ~= nil end, 20000, "the answer for " .. runId)
    return env.Artifact(runId, "reuse-answer.json")
end

local passed = 0
local function test(name, body)
    local ok, failure = xpcall(body, debug.traceback)
    if not ok then error(name .. ": " .. failure, 0) end
    passed = passed + 1
end

test("the next scenario goes on in a world that is as the save left it", function()
    local env = createEnvironment()
    first(env)
    local baseline = env.Artifact("run-1", "world-baseline.json")
    assert(baseline.status == "captured" and baseline.settledMs == 1000, "no baseline of the load")
    local second = ask(env, "run-2", 2, "run-1")
    local asked = env.Now()
    local reuse = answer(env, "run-2")
    assert(reuse.status == "reused" and reuse.scenariosSinceLoad == 1 and reuse.difference == nil, "not reused: " .. tostring(reuse.difference))
    assert(env.Now() - asked >= 1000, "a single equal reading is not enough")
    assert(reuse.sessionId == "session-run-1" and reuse.previousRunId == "run-1" and reuse.saveId == SAVE_ID
        and reuse.answeredAtEpochMs >= second.createdAtEpochMs, "the answer does not name its run")
    local guard, mods = env.Artifact("run-2", "autosave-guard.json"), env.Artifact("run-2", "mod-load.json")
    assert(guard.status == "suppressed" and guard.runId == "run-2", "no autosave guard for the reused run")
    assert(mods.status == "observed" and mods.loadOrder[1] == LOAD_ORDER[1]:lower() and #mods.loadOrder == 2, "no load order for the reused run")
    sendCommand(env, second)
    env.Until(function() return result(env, "run-2") ~= nil end, 9000, "the second result")
    assert(result(env, "run-2").status == "passed" and env.Started == 2, "the second scenario did not run once")
    assert(#env.Loads == 0, "a reused world loaded a save")
    -- The third run counts both, and is compared with the reading of the load.
    ask(env, "run-3", 3, "run-2")
    assert(answer(env, "run-3").scenariosSinceLoad == 2, "the scenarios of the load were not counted")
end)

test("a session without the flag reads no world and refuses no reload", function()
    local env = createEnvironment()
    local plain = { sessionId = "session-run-1", position = 1, launchRunId = "run-1" }
    first(env, { session = plain })
    assert(env.World.Reads == 0 and env.Artifact("run-1", "world-baseline.json") == nil, "a baseline nobody asked for")
    ask(env, "run-2", 2, "run-1", { session = { sessionId = "session-run-1", position = 2, launchRunId = "run-1", previousRunId = "run-1" } })
    env.Pass(3000)
    assert(env.Artifact("run-2", "reuse-answer.json") == nil and env.Started == 1, "reused without the flag")
    assert(env.Artifact("run-2", "reload-error.json").error.code == "invalid-reload-request", "the request was not refused")
end)

local function drop(list) list[#list] = nil end
local DIFFERENCES = {
    { "party: " .. ACTOR, function(w) w.Character(ACTOR, { 11, 5, -20 }, 8); table.insert(w.Party, ACTOR) end },
    { "party: " .. FRIEND, function(w) drop(w.Party) end },
    { "position: moved 0.60 m", function(w) w.Host.Transform.Transform.Translate = { 10.6, 5, -20 } end },
    { FRIEND .. " position: moved", function(w) w.Friend.Transform.Transform.Translate = { 12, 5, -24 } end },
    { "health: hp 42.00 at the load, 41.00 now", function(w) w.Host.Health.Hp = 41 end },
    { "health: temporaryHp", function(w) w.Host.Health.TemporaryHp = 5 end },
    { "health: maxHp", function(w) w.Host.Health.MaxHp = 201 end },
    { "statuses: BLESS", function(w) w.Host.StatusContainer.Statuses[w.Npc] = "BLESS" end },
    { "statuses: HARNESS_ONE 1 at the load, 2 now", function(w) w.Host.StatusContainer.Statuses[w.Npc] = "HARNESS_ONE" end },
    { "statuses: HARNESS_TWO", function(w) w.Host.StatusContainer.Statuses[w.Friend] = nil end },
    { "passives: SneakAttack", function(w) table.insert(w.Host.PassiveContainer.Passives, { Passive = { PassiveId = "SneakAttack" } }) end },
    { "passives: Metamagic_Twinned on", function(w) w.Host.PassiveContainer.Passives[2].Passive.ToggledOn = true end },
    { "boosts: AC(5,)", function(w) w.Host.BoostsContainer.Boosts[1].Boosts[1].BoostInfo.Params.Params = "5" end },
    { "spells: Target_Bane", function(w) table.insert(w.Host.SpellBook.Spells, { Id = { Prototype = "Target_Bane" } }) end },
    { "prepared spells: Projectile_FireBolt", function(w) w.Host.SpellBookPrepares.PreparedSpells = {} end },
    { "spell cooldowns: Projectile_FireBolt", function(w) w.Host.SpellBookCooldowns.Cooldowns = { { SpellId = { Prototype = "Projectile_FireBolt" } } } end },
    { "action resources: ", function(w) for _, rows in pairs(w.Host.ActionResources.Resources) do rows[1].Amount = 0 end end },
    { "concentration: ", function(w) w.Host.Concentration = { SpellId = { Prototype = "Target_Bless" } } end },
    { "turn: combat 0 at the load, 1 now", function(w) w.Combat[HOST] = true end },
    { "turn: forceTurnBased", function(w) w.Turns[HOST] = true end },
    { "turn: zone", function(w) w.Host.IsInFTB = {} end },
    { "inventory: " .. World.POTIONS, function(w) w.Stacks[World.POTIONS] = 2 end },
    { "inventory: " .. World.SWORD, function(w)
        w.Worn.InventoryContainer.Items = {}; table.insert(w.Bag.InventoryContainer.Items, { Item = w.Sword }) end },
    { "gold: 120 at the load, 20 now", function(w) w.Gold[HOST] = 20 end },
    { "level: experience", function(w) w.Host.Experience.TotalExperience = 6600 end },
    { "level: level 5 at the load, 6 now", function(w) w.Host.EocLevel.Level = 6 end },
    { "abilities: 2", function(w) w.Host.Stats.Abilities[2] = 18 end },
    { "defences: armorClass", function(w) w.Host.Resistances.AC = 17 end },
    { "defences: 1", function(w) w.Host.Resistances.Resistances[1] = "Immune" end },
    { "allegiance: faction", function(w) w.Faction = "Evil_NPC" end },
    { "allegiance: canJoinCombat", function(w) w.CanJoinCombat = 0 end },
    { "allegiance: controlled", function(w) w.Controlled = FRIEND end },
    { "interrupt preferences: Interrupt_Riposte", function(w) w.Host.InterruptPreferences.Preferences.Interrupt_Riposte = 0 end },
    { "region: ", function(w) w.Region = "CTY_Main_A" end },
    { "days: 4", function(w) w.Calendar.CalendarDaysPassed.Days = 5 end },
    { "casts: ", function(w) w.Add(nil, { SpellCastState = {} }) end },
    { "combats: ", function(w) w.Add(nil, { CombatState = {} }) end },
    { "turn based zones: ", function(w) w.Add(nil, { FTBZone = {} }) end },
    { "items: 88888888-8888-4888-8888-888888888888 Template_88888888 exists=1", function(w) w.Item("88888888-8888-4888-8888-888888888888", 1).Stuck = true end },
    { "items: ", function(w) w.Remove(w.Loose) end, function(w) w.Loose = w.Item("88888888-8888-4888-8888-888888888888", 1) end },
    { "characters: " .. ACTOR .. " Template_99999999 exists=1", function(w) w.Character(ACTOR, { 60, 5, 60 }, 8) end },
    { "characters: " .. World.FAR, function(w) w.Far.Health.Hp = 1 end },
    { "characters: ", function(w) w.Remove(w.Far) end },
    { "characters: " .. World.NPC, function(w) w.Npc.Health.TemporaryHp = 2 end },
    { "statuses near the host: ", function(w) w.Npc.StatusContainer.Statuses[w.Host] = "PRONE" end },
    { "saved state: ExampleMod.Rests.Count", function(w) w.Saved.Rests.Count = 3 end },
    { "saved state: ExampleMod.Marks." .. HOST, function(w) w.Saved.Marks[HOST].Source = ACTOR end },
    { "saved state: Payments." .. HOST, function(w) w.Variables.Payments = { [HOST] = { State = "paid" } } end },
    { "None/None at the load, Fire/None now", function(w) w.Surface["30:-40"] = { Ground = "Fire", Stuck = true } end },
    { "None/None at the load, None/DarknessCloud now", function(w) w.Surface["10:-50"] = { Cloud = "DarknessCloud", Stuck = true } end },
    { "Water/None at the load, Blood/None now", function(w) w.Surface["30:-40"].Ground = "Blood" end,
        function(w) w.Surface["30:-40"] = { Ground = "Water" } end },
    { "Water/None at the load, None/None now", function(w) w.Surface["30:-40"] = nil end,
        function(w) w.Surface["30:-40"] = { Ground = "Water" } end },
    { "unreadable world: SpellCastState is not readable", function(w) w.Unreadable = "SpellCastState" end },
    { "unreadable world: " .. HOST .. " health", function(w) w.Host.Health = nil end },
}
for _, case in ipairs(DIFFERENCES) do
    test("refuses a world with a difference in " .. case[1], function()
        local env = createEnvironment()
        if case[3] then case[3](env.World) end
        env.Bodies["example.first"] = function(context)
            case[2](env.World)
            context:Assert("ran", true, "The scenario ran")
            context:Finish()
        end
        first(env)
        local second = ask(env, "run-2", 2, "run-1")
        local reuse = answer(env, "run-2")
        assert(reuse.status == "refused", "reused a world with a difference in " .. case[1])
        assert(reuse.difference:find(case[1], 1, true), case[1] .. " is not named by: " .. reuse.difference)
        assert(#reuse.difference <= 1000 and not reuse.difference:find("\n"), "the difference is no short line")
        assert(env.Artifact("run-2", "reload-error.json") == nil, "a refusal is an error")
        assert(#env.Loads == 0 and env.Started == 1, "a refusal loaded or ran something by itself")
        env.Pass(6000)
        assert(env.Artifact("run-2", "reuse-answer.json") == reuse, "answered the same request twice")
        -- The same watch then answers the ordinary reload.
        request(env, second, "reload-request.json")
        env.Pass(1000)
        assert(#env.Loads == 1 and env.Loads[1] == SAVE_ID, "the refused world was not reloaded")
        assert(env.Artifact("run-2", "reload-requested.json").status == "reloading", "the reload was not acknowledged")
    end)
end

test("ignores what cannot act again and what the engine rounds", function()
    local env = createEnvironment()
    env.Bodies["example.first"] = function(context)
        local w = env.World
        -- An owned actor that came and went, with its rows in the saved state.
        local actor = w.Character(ACTOR, { 11, 5, -20 }, 8)
        w.Saved.Marks[ACTOR] = { Uses = 3 }
        w.Saved.Log = { { Actor = "S_Owned_" .. ACTOR, Value = 1 } }
        w.Remove(actor)
        w.Host.Transform.Transform.Translate = { 10.2, 5, -20.2 }
        w.Far.Transform.Transform.Translate = { 95, 5, 40 }
        context:Assert("ran", true, "The scenario ran")
        context:Finish()
    end
    first(env)
    ask(env, "run-2", 2, "run-1")
    assert(answer(env, "run-2").status == "reused", "refused: " .. tostring(answer(env, "run-2").difference))
end)

-- What a finished scenario left in the saved state beside the empty tables of the load. GONE and
-- GONE_TOO are actors or items that came and went; the host and the companion are still there.
local GONE, GONE_TOO, FIGHT = ACTOR, "88888888-8888-4888-8888-888888888888", "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
local ROWS = {
    { "a row of the host that names a deleted actor", function(s) s.Foes[HOST] = GONE end, "Duels.Foes." .. HOST },
    { "a row between living actors", function(s) s.Foes[HOST] = FRIEND end, "Duels.Foes." .. HOST },
    { "a row between living actors beside one that names a deleted actor",
        function(s) s.Foes[HOST], s.Foes[FRIEND] = FRIEND, GONE end, "Duels.Foes." .. HOST },
    { "a row of the host beside one of deleted actors",
        function(s) s.Foes[HOST], s.Foes[GONE] = FRIEND, GONE_TOO end, "Duels.Foes." .. HOST },
    { "a row of the host that names a combat", function(s) s.Foes[HOST] = FIGHT end, "Duels.Foes." .. HOST },
    { "a row of a deleted actor that names the host", function(s) s.Foes[GONE] = HOST end, "Duels.Foes." .. GONE },
    { "a row of a deleted actor that holds the host",
        function(s) s.Links[GONE] = { [HOST] = true } end, "Duels.Links." .. GONE },
    { "a key with a deleted actor and the host", function(s) s.Foes[GONE .. ":" .. HOST] = 1 end, "Duels.Foes." .. GONE },
    { "a record of a deleted caster on the host",
        function(s) s.Zones[1] = { Caster = GONE, Target = HOST } end, "Duels.Zones.1" },
    { "a count beside the name of a deleted actor",
        function(s) s.Count, s.Last = 3, GONE end, "Duels.Count" },
    { "rows between deleted actors", function(s)
        s.Foes[GONE], s.Foes[GONE_TOO] = GONE_TOO, 2
        s.Links[GONE] = { [GONE_TOO] = true, Uses = 1 }
        s.Zones[1] = { Caster = GONE, Target = GONE_TOO, Radius = 3 }
        s.Zones["2"] = { Caster = GONE, Combat = FIGHT }
        s.List = { GONE, GONE_TOO }
    end },
}
for _, case in ipairs(ROWS) do
    test((case[3] and "refuses " or "accepts ") .. case[1], function()
        local env = createEnvironment()
        env.World.Saved.Duels = { Links = {}, Foes = {}, Zones = {}, Count = 2 }
        env.World.Item(GONE_TOO, 1)
        env.World.Remove(Ext.Entity.Get(GONE_TOO))
        env.Bodies["example.first"] = function(context)
            case[2](env.World.Saved.Duels)
            context:Assert("ran", true, "The scenario ran")
            context:Finish()
        end
        first(env)
        ask(env, "run-2", 2, "run-1")
        local reuse = answer(env, "run-2")
        assert(reuse.status == (case[3] and "refused" or "reused"), case[1] .. ": " .. reuse.status .. " " .. tostring(reuse.difference))
        assert(case[3] == nil or reuse.difference:find("saved state: ExampleMod." .. case[3], 1, true),
            case[1] .. " is not named by: " .. tostring(reuse.difference))
    end)
end

test("reads a save whose own rows name deleted actors the same way every time", function()
    local env = createEnvironment()
    env.World.Saved.Duels = { Links = {}, Foes = { [HOST] = GONE, [GONE] = GONE_TOO } }
    first(env)
    assert(env.Artifact("run-1", "world-baseline.json").status == "captured", "the save has no baseline")
    ask(env, "run-2", 2, "run-1")
    assert(answer(env, "run-2").status == "reused", "refused: " .. tostring(answer(env, "run-2").difference))
end)

test("refuses when it cannot tell whether an actor still exists", function()
    local env = createEnvironment()
    env.Bodies["example.first"] = function(context)
        env.World.Saved.Marks[GONE] = { Uses = 3 }
        Osi.Exists = function() error("no answer") end
        context:Assert("ran", true, "The scenario ran")
        context:Finish()
    end
    first(env)
    ask(env, "run-2", 2, "run-1")
    assert(answer(env, "run-2").status == "refused", "an unreadable row was left out")
end)

test("compares with the load and never with the scenario before", function()
    local env = createEnvironment()
    for index, id in ipairs({ "example.first", "example.second" }) do
        env.Bodies[id] = function(context)
            env.World.Host.Transform.Transform.Translate = { 10 + index * 0.4, 5, -20 }
            context:Assert("ran", true, "The scenario ran")
            context:Finish()
        end
    end
    first(env)
    sendCommand(env, ask(env, "run-2", 2, "run-1"))
    assert(answer(env, "run-2").status == "reused", "a step within the tolerance was refused")
    env.Until(function() return result(env, "run-2") ~= nil end, 9000, "the second result")
    ask(env, "run-3", 3, "run-2")
    local third = answer(env, "run-3")
    assert(third.status == "refused" and third.difference:find("moved 0.80 m", 1, true), "small steps added up unseen")
end)

test("waits for a world that settles and gives up on one that does not", function()
    local env = createEnvironment()
    env.Bodies["example.first"] = function(context)
        env.World.Host.StatusContainer.Statuses[env.World.Npc] = "STAGGERED"
        Ext.Timer.WaitForRealtime(3000, function() env.World.Host.StatusContainer.Statuses[env.World.Npc] = nil end)
        context:Assert("ran", true, "The scenario ran")
        context:Finish()
    end
    first(env)
    ask(env, "run-2", 2, "run-1")
    assert(answer(env, "run-2").status == "reused", "a status that ended was refused")

    local late = createEnvironment()
    late.Bodies["example.first"] = function(context)
        -- The world looks clean at first; the wound shows while the comparison still looks.
        Ext.Timer.WaitForRealtime(900, function() late.World.Host.Health.Hp = 40 end)
        context:Assert("ran", true, "The scenario ran")
        context:Finish()
    end
    first(late)
    ask(late, "run-2", 2, "run-1")
    local asked = late.Now()
    assert(answer(late, "run-2").status == "refused", "a late change was not seen")
    assert(late.Now() - asked <= 6000, "a refusal took too long")
end)

-- How a scenario can end, and whether its world may even be compared.
local ENDS = {
    { "a failed assertion", "failed", function(context)
        context:Assert("ran", false, "The scenario failed"); context:Finish() end },
    { "its own error", "error", function(context) context:Error("runtime-step-failed", "The step failed") end },
    { "a raised error", "error", function() error("broken") end },
    { "an assertion left out", "error", function(context) context:Finish() end },
    { "a fault that its cleanup found", "error", function(context)
        context:BeforeCleanup("turns", function() return true, { Fault = "a turn was still open" } end)
        context:Assert("ran", true, "The scenario ran"); context:Finish() end },
    { "a cleanup that raised", "error", function(context)
        context:Defer(function() error("stuck") end)
        context:Assert("ran", true, "The scenario ran"); context:Finish() end, "scenario-cleanup-error" },
    { "a cleanup check that never held", "error", function(context)
        context:DeferCheck("gone", function() return false end)
        context:Assert("ran", false, "The scenario failed"); context:Finish() end, "scenario-cleanup-error" },
    { "a barrier that never settled", "error", function(context)
        context:BeforeCleanup("turns", function() return false end)
        context:Error("runtime-step-failed", "The step failed") end, "scenario-cleanup-barrier-error" },
    { "a timeout", "error", function() end, "scenario-timeout" },
}
for _, case in ipairs(ENDS) do
    test((case[4] and "never compares" or "compares") .. " the world after " .. case[1], function()
        for _, wounded in ipairs({ false, true }) do
            local env = createEnvironment()
            env.Bodies["example.first"] = function(context)
                if wounded then env.World.Host.Health.Hp = 12 end
                case[3](context)
            end
            first(env, nil, case[2])
            ask(env, "run-2", 2, "run-1")
            local reuse = answer(env, "run-2")
            if case[4] then
                assert(reuse.difference == "the previous scenario did not end cleanly: " .. case[4], tostring(reuse.difference))
            elseif wounded then
                assert(reuse.status == "refused" and reuse.difference:find("hp 42.00 at the load, 12.00 now", 1, true), "a wound was not seen")
            else assert(reuse.status == "reused", "refused after " .. case[1] .. ": " .. tostring(reuse.difference)) end
        end
    end)
end

test("a window that the client left open refuses the world", function()
    for _, left in ipairs({ false, "the client left the window of example.first open: message-box-not-closed" }) do
        local env = createEnvironment()
        Mods.BG3InGameHarness.ClientWindows = { Left = function() return left or nil end }
        first(env)
        ask(env, "run-2", 2, "run-1")
        local reuse = answer(env, "run-2")
        assert(reuse.status == (left and "refused" or "reused") and reuse.difference == (left or nil), tostring(reuse.difference))
    end
end)

-- What a clean scenario leaves and the game can undo. `leave` changes the world, `text` is what
-- the answer must name, `check` looks at the world that was handed on.
local POTION, COINS = "88888888-8888-4888-8888-888888888888", "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
local function upgrades(w, item)
    w.Saved.ItemTiers = { Next = 1, Items = { [item] = "H1" }, Upgrades = { H1 = { Tier = 2, Item = item } } }
    w.Saved.ItemCharges = { Spent = { H1 = { Charm = 1 } }, Gates = {} }
end
-- A lake of the load, three tiles wide, with one dry tile in the middle. The host does not stand
-- on a corner of the grid, so no point of the scan does.
local function lake(w)
    w.Host.Transform.Transform.Translate = { 10.43, 5, -19.79 }
    for column = 29, 31 do for row = -41, -39 do
        if column ~= 30 or row ~= -40 then w.Surface[column .. ":" .. row] = { Ground = "Deepwater" } end
    end end
end
local function lakeIntact(w)
    for column = 29, 31 do for row = -41, -39 do
        if column ~= 30 or row ~= -40 then assert(w.Surface[column .. ":" .. row].Ground == "Deepwater", "the lake lost a tile") end
    end end
    assert((w.Surface["30:-40"] or {}).Ground == nil and (w.Surface["32:-40"] or {}).Ground == nil, "the blood stayed")
end
local RESTORES = {
    { "a loose item", function(w) w.Item(POTION, 1) end, "item Template_88888888 " .. POTION,
        function(w) assert(w.Exists[POTION] == 0, "the item stayed") end },
    { "the item of a container of the level", function(w) w.Item(POTION, 1).Owner = World.NPC end, "item Template_88888888 " .. POTION },
    { "a character of the fixture and the loot it drops", function(w)
        local actor = w.Character(ACTOR, { 11, 5, -20 }, 8); actor.Temporary, actor.Loot = true, COINS end,
        "character Template_99999999 " .. ACTOR .. "; item Template_bbbbbbbb " .. COINS,
        function(w) assert(w.Exists[ACTOR] == 0 and w.Exists[COINS] == 0, "something stayed") end },
    { "saved tables that the load did not have", function(w)
        upgrades(w, POTION); w.Saved.RestLog = { LongRests = 0, History = {} } end,
        "saved state ExampleMod.ItemCharges; saved state ExampleMod.ItemTiers; "
            .. "saved state ExampleMod.RestLog",
        function(w) assert(w.Saved.ItemTiers == nil and w.Saved.ItemCharges == nil and w.Saved.RestLog == nil
            and w.Saved.Rests.Count == 2, "a table kept its rows") end },
    { "a saved table in place", function(w)
        w.Held = w.Saved.RestLog; w.HeldHistory = w.Held.History
        w.Held.LongRests = 6; w.HeldHistory[2] = { Rest = 6, Days = 4 }; w.Held.Extra = {} end,
        "saved state ExampleMod.RestLog",
        function(w)
            assert(w.Saved.RestLog == w.Held and w.Held.History == w.HeldHistory, "a table was replaced")
            assert(w.Held.LongRests == 5 and #w.HeldHistory == 1 and w.HeldHistory[1].Rest == 5 and w.Held.Extra == nil, "the rows stayed")
        end,
        function(w) w.Saved.RestLog = { LongRests = 5, History = { { Rest = 5, Days = 4 } } } end },
    { "a serial number and a potion", function(w)
        w.Item(POTION, 1); w.Saved.MarkSerials = { Serial = 1, Rows = {}, Marks = { [ACTOR] = {} } } end,
        "item Template_88888888 " .. POTION .. "; saved state ExampleMod.MarkSerials",
        function(w) assert(w.Saved.MarkSerials == nil, "the serial stayed") end },
    { "the serial of a workshop in the tables that its runtime holds", function(w)
        w.HeldItems = w.Saved.Workshop.Items
        w.Saved.Workshop.Serial = 6; w.HeldItems[POTION] = { Creator = ACTOR, Sequence = 6 } end,
        "saved state ExampleMod.Workshop",
        function(w)
            assert(w.Saved.Workshop == w.Held and w.Held.Items == w.HeldItems, "a held table was replaced")
            assert(w.Held.Serial == 0 and next(w.HeldItems) == nil, "the rows stayed")
        end,
        function(w) w.Held = { Serial = 0, Items = {}, Created = {}, Kits = {} }; w.Saved.Workshop = w.Held end },
    { "a pool of blood and a cloud", function(w)
        for _, key in ipairs({ "24:-40", "25:-40", "24:-41" }) do w.Surface[key] = { Ground = "Blood" } end
        w.Surface["10:-50"] = { Cloud = "DarknessCloud" } end,
        "surface DarknessCloud (Cloud); surface Blood (Ground) x3",
        function(w) assert(w.Surface["24:-40"].Ground == nil and w.Surface["30:-40"].Ground == "Water", "the wrong surface went") end,
        function(w) w.Surface["30:-40"] = { Ground = "Water" } end },
    { "blood as far out as everything within reach was read", function(w) w.Surface["20:-73"] = { Ground = "Blood" } end,
        "surface Blood (Ground)", function(w) assert(w.Surface["20:-73"].Ground == nil, "the blood stayed") end },
    { "blood beside a lake of the load", function(w)
        for _, key in ipairs({ "28:-40", "29:-40", "29:-41" }) do w.Surface[key] = { Ground = "Blood" } end end,
        "surface Blood (Ground); surface Blood (Ground, aimed aside) x2",
        function(w)
            for _, key in ipairs({ "28:-40", "29:-40", "29:-41" }) do assert(w.Surface[key].Ground == nil, "the blood stayed on " .. key) end
            for row = -44, -36 do assert(w.Surface["30:" .. row].Ground == "Deepwater", "the lake lost a tile") end
        end,
        function(w) w.Split = 29; for row = -44, -36 do w.Surface["30:" .. row] = { Ground = "Deepwater" } end end },
    { "blood on a single dry tile of a lake", function(w) w.Surface["30:-40"] = { Ground = "Blood" } end,
        "surface Blood (Ground, one tile)", lakeIntact, lake },
    { "blood beside a lake when the first way does nothing", function(w)
        w.Deaf = 1; w.Surface["32:-40"] = { Ground = "Blood" } end,
        "surface Blood (Ground, aimed aside); surface Blood (Ground, one tile)", lakeIntact, lake },
    { "a cloud over a lake", function(w) w.Surface["31:-40"].Cloud = "DarknessCloud" end,
        "surface DarknessCloud (Cloud)", lakeIntact, lake },
    -- The scan begins off the grid, where the engine repeats a tile that somebody read before.
    { "blood on a tile that an earlier reading named", function(w) w.Surface["24:-40"] = { Ground = "Blood" } end,
        "surface Blood (Ground)", nil, function(w)
            w.Void, w.Tile = -6, { SubgridId = 1, TileX = 24, TileY = -40, GroundSurface = "None", CloudSurface = "None" } end },
}
for _, case in ipairs(RESTORES) do
    test("undoes " .. case[1], function()
        local env = createEnvironment()
        if case[5] then case[5](env.World) end
        env.Bodies["example.first"] = function(context)
            case[2](env.World)
            context:Assert("ran", true, "The scenario ran")
            context:Finish()
        end
        first(env)
        ask(env, "run-2", 2, "run-1")
        local asked = env.Now()
        local reuse = answer(env, "run-2")
        assert(reuse.status == "reused", "refused: " .. tostring(reuse.difference))
        assert(reuse.restored == case[3], "restored: " .. tostring(reuse.restored))
        assert(env.Now() - asked >= 2000, "the world did not have to prove itself again")
        if case[4] then case[4](env.World) end
        assert(#env.Loads == 0, "a restore loaded something")
    end)
end

test("restores the same table once for every scenario of the load", function()
    local env = createEnvironment()
    for _, id in ipairs({ "example.first", "example.second" }) do
        env.Bodies[id] = function(context)
            assert(env.World.Saved.ItemTiers == nil, "an upgrade of the scenario before")
            upgrades(env.World, POTION)
            context:Assert("ran", true, "The scenario ran")
            context:Finish()
        end
    end
    first(env)
    for position = 2, 4 do
        sendCommand(env, ask(env, "run-" .. position, position, "run-" .. position - 1))
        assert(answer(env, "run-" .. position).restored ~= nil, "nothing was restored")
        env.Until(function() return result(env, "run-" .. position) ~= nil end, 9000, "the result")
        assert(result(env, "run-" .. position).status == "passed", "the scenario saw a rest of the one before")
    end
end)

-- What must stay a refusal although part of it, or something like it, can be undone. `removed`
-- counts the calls that delete or clear something, `why` is the rule that the answer names.
local KEPT = {
    { "an item beside a wound", function(w) w.Item(POTION, 1); w.Npc.Health.Hp = 3 end, 0, Why = "an entry of characters: it existed at the load and is not as it was" },
    { "an item beside a combat that goes on", function(w) w.Item(POTION, 1); w.Add(nil, { CombatState = {} }) end, 0, Why = "combats has no way back" },
    { "an item in the hands of the party", function(w) w.Item(POTION, 1).Owner = "S_Harness_" .. HOST end, 0, Why = "the item 88888888-8888-4888-8888-888888888888 is carried by the party" },
    { "an item whose deletion the engine ignores", function(w) w.Item(POTION, 1).Stuck = true end, 1, Why = "item Template_88888888 88888888-8888-4888-8888-888888888888 was undone once and is there again or still" },
    { "an item without an id", function(w) w.Add(nil, { ServerItem = {} }) end, 0, Why = "an entry of items: the story does not know it" },
    { "an item that comes back", function(w)
        local function again() w.Item(POTION, 1) end
        again(); w.Remove = (function(remove) return function(entity) remove(entity); if entity.Id == POTION then again() end end end)(w.Remove)
    end, 1, Why = "was undone once and is there again or still" },
    { "a character that is not temporary", function(w) w.Character(ACTOR, { 60, 5, 60 }, 8) end, 1, Why = "character Template_99999999 99999999-9999-4999-8999-999999999999 was undone once" },
    { "a saved table that nobody declared", function(w) w.Saved.Undeclared = { Serial = 4 } end, 0, Why = "nobody declared how to rewind the saved table ExampleMod.Undeclared" },
    { "a declared table beside one that nobody declared", function(w) upgrades(w, POTION); w.Saved.Undeclared = { Serial = 4 } end, 0,
        function(w) assert(w.Saved.ItemTiers.Next == 1, "half of the saved state was put back") end, Why = "nobody declared how to rewind the saved table ExampleMod.Undeclared" },
    { "a saved table that names somebody alive", function(w)
        upgrades(w, POTION); w.Saved.ItemTiers.Upgrades.H1.Wearer = HOST end, 0, Why = "ItemTiers names somebody who still exists" },
    { "a saved table whose rows at the load named somebody alive", function(w) w.Saved.ItemTiers.Next = 2 end, 0, nil,
        function(w) upgrades(w, World.SWORD) end, Why = "names somebody who still exists" },
    { "a saved table that forgot somebody alive", function(w) w.Saved.ItemTiers = { Next = 1 } end, 0, nil,
        function(w) upgrades(w, World.SWORD) end, Why = "names somebody who still exists" },
    { "a held table that the load did not have", function(w) w.Saved.Workshop = { Serial = 3 } end, 0,
        function(w) assert(w.Saved.Workshop.Serial == 3, "a held table was emptied") end,
        Why = "Workshop is held by its runtime and has other tables than at the load" },
    { "a held table with a new table inside", function(w) w.Saved.Workshop.Escrows = { [POTION] = { Gold = 5 } }; w.Saved.Workshop.Serial = 3 end,
        0, nil, function(w) w.Saved.Workshop = { Serial = 0, Items = {} } end, Why = "Workshop is held by its runtime" },
    { "an undeclared serial", function(w) w.Saved.SpellSerial = 3 end, 0,
        Why = "nobody declared how to rewind the saved table ExampleMod.SpellSerial" },
    { "an item that the story no longer knows", function(w) w.Item(POTION, 1); w.Exists[POTION] = 0 end, 0, Why = "an entry of items: the story does not know it" },
    { "a mod variable", function(w) w.Variables.ShopSupply = { Version = 1 } end, 0, Why = "nobody declared how to rewind the saved table ShopSupply" },
    { "blood on a tile that had water", function(w) w.Surface["31:-40"].Ground = "Blood" end, 0, nil, lake,
        Why = "the tile 1:31:-40 had Deepwater at the load" },
    { "blood on a dry tile of a lake when the engine takes no circle that small", function(w)
        w.Smallest = 0.5; w.Surface["30:-40"] = { Ground = "Blood" } end, 1, nil, lake,
        Why = "Blood on 1:30:-40 was cleared 1 times and is still there, beside Deepwater of the load on 1:" },
    { "blood beside a lake when the engine clears more than the circle", function(w)
        w.Overreach = 0.3; w.Surface["32:-40"] = { Ground = "Blood" } end, 1,
        function(w) assert(w.Surface["31:-40"].Ground == nil, "the engine double did not reach the lake") end, lake,
        Why = "the tile 1:31:-39 had Deepwater at the load" },
    -- A native long rest takes the tutorial block of the summons with it, and moves the day too.
    { "a status of the host that a long rest took", function(w) w.Host.StatusContainer.Statuses[w.Npc] = nil end, 0, nil,
        function(w) w.Host.StatusContainer.Statuses[w.Npc] = "TUT_SUMMON_BLOCK" end, Why = HOST .. " statuses has no way back" },
    { "a deleted summon whose row stays in the party", function(w) w.Party[3] = ACTOR end, 0, nil, nil, Why = "party has no way back",
        Text = "party: " .. ACTOR .. " Template_99999999 exists=0 nil at the load, true now" },
    { "a host that walked away", function(w) w.Host.Transform.Transform.Translate = { 14, 5, -20 } end, 0,
        Why = "a fact that is not a list has no way back" },
    { "more differences than the answer holds", function(w)
        for index = 1, 9 do w.Saved["Undeclared" .. ("x"):rep(300) .. index] = 1 end end, 0, Why = "nobody declared how to rewind the saved table" },
    -- The host stands at 10, -20 and the scan reaches 18 m, so row -76 is the last one it reads.
    { "a surface at the edge of the scan, beside one of the load that was never read",
        function(w) w.Surface["20:-76"] = { Ground = "Blood" } end, 0,
        function(w) assert((w.Surface["20:-77"] or {}).Ground == "Water", "a surface of the load went") end,
        function(w) w.Surface["20:-77"] = { Ground = "Water" } end, Why = "the tile 1:20:-76 is at the edge of what was read" },
    { "a cloud at the edge of the scan", function(w) w.Surface["20:-4"] = { Cloud = "DarknessCloud" } end, 0, Why = "is at the edge of what was read" },
    { "a surface with one unread corner within reach", function(w) w.Surface["20:-74"] = { Ground = "Blood" } end, 0, Why = "is at the edge of what was read" },
    { "a surface that the engine keeps", function(w) w.Surface["24:-40"] = { Ground = "Blood", Stuck = true } end, 1, Why = "Blood on 1:24:-40 was cleared 1 times and is still there" },
}
for _, case in ipairs(KEPT) do
    test("still refuses " .. case[1], function()
        local env = createEnvironment()
        if case[5] then case[5](env.World) end
        env.Bodies["example.first"] = function(context)
            case[2](env.World)
            context:Assert("ran", true, "The scenario ran")
            context:Finish()
        end
        first(env)
        ask(env, "run-2", 2, "run-1")
        local reuse = answer(env, "run-2")
        assert(reuse.status == "refused" and reuse.difference ~= nil, "reused with " .. case[1])
        assert(#env.World.Removals == case[3], case[1] .. " removed " .. #env.World.Removals .. " things")
        local rule = reuse.difference:match(" | not undone: (.*)$")
        assert(rule and rule:find(case.Why, 1, true), case[1] .. " does not say why: " .. reuse.difference)
        assert(#reuse.difference <= 1000 and (not case.Text or reuse.difference:find(case.Text, 1, true)), reuse.difference)
        assert((reuse.restored ~= nil) == (case[3] > 0), "the answer hides what was undone: " .. tostring(reuse.restored))
        if case[4] then case[4](env.World) end
    end)
end

test("refuses when a restore raises, and says at what", function()
    for name, leave in pairs({
        RequestDelete = function(w) w.Item(POTION, 1) end,
        RequestDeleteTemporary = function(w) w.Character(ACTOR, { 11, 5, -20 }, 8).Temporary = true end,
        RemoveSurfaceLayerAtPosition = function(w) w.Surface["24:-40"] = { Ground = "Blood" } end,
        GetInventoryOwner = function(w) w.Item(POTION, 1) end,
    }) do
        local env = createEnvironment()
        env.Bodies["example.first"] = function(context)
            leave(env.World)
            Osi[name] = function() error("no such call") end
            context:Assert("ran", true, "The scenario ran")
            context:Finish()
        end
        first(env)
        ask(env, "run-2", 2, "run-1")
        local reuse = answer(env, "run-2")
        assert(reuse.status == "refused" and reuse.difference:find("the restore failed", 1, true)
            and reuse.difference:find("no such call", 1, true), name .. ": " .. tostring(reuse.difference))
    end
end)

test("undoes nothing that ends by itself, and stops when new things keep coming", function()
    local env = createEnvironment()
    env.Bodies["example.first"] = function(context)
        local item = env.World.Item(POTION, 1)
        Ext.Timer.WaitForRealtime(700, function() env.World.Remove(item) end)
        context:Assert("ran", true, "The scenario ran")
        context:Finish()
    end
    first(env)
    ask(env, "run-2", 2, "run-1")
    local reuse = answer(env, "run-2")
    assert(reuse.status == "reused" and reuse.restored == nil and #env.World.Removals == 0, "an item on its way out was deleted")

    local rain = createEnvironment()
    rain.Bodies["example.first"] = function(context)
        local count = 0
        local function fall()
            count = count + 1
            rain.World.Item(("88888888-8888-4888-8888-%012d"):format(count), 1)
            Ext.Timer.WaitForRealtime(2500, fall)
        end
        fall()
        context:Assert("ran", true, "The scenario ran")
        context:Finish()
    end
    first(rain)
    ask(rain, "run-2", 2, "run-1")
    local asked = rain.Now()
    local restless = answer(rain, "run-2")
    assert(restless.status == "refused" and rain.Now() - asked <= 18000, "a restless world was handed on")
    assert(restless.difference:find("| not undone: it kept changing", 1, true) or restless.difference:find("| not undone: no time was left", 1, true),
        restless.difference)
end)

test("never reuses without a baseline", function()
    local restless = createEnvironment()
    local real = Osi.GetGoldInMagicPockets
    local reads = 0
    Osi.GetGoldInMagicPockets = function(actor) reads = reads + 1; return real(actor) + reads end
    first(restless)
    assert(restless.Artifact("run-1", "world-baseline.json").status == "unavailable", "a restless world became a baseline")
    ask(restless, "run-2", 2, "run-1")
    assert(answer(restless, "run-2").difference:find("did not settle", 1, true), "reused without a baseline")

    local missing = createEnvironment()
    Mods.BG3InGameHarness.WorldBaseline = nil
    first(missing)
    ask(missing, "run-2", 2, "run-1")
    assert(answer(missing, "run-2").status == "refused", "reused without the baseline module")
end)

test("a late callback of a finished scenario writes nothing into the next run", function()
    local env = createEnvironment()
    local late, answers = nil, {}
    env.Bodies["example.first"] = function(context)
        late = context
        context:Assert("ran", true, "The scenario ran")
        context:Finish()
    end
    env.Bodies["example.second"] = function(context)
        env.Second = context
        context:Assert("ran", true, "The scenario ran")
    end
    first(env)
    sendCommand(env, ask(env, "run-2", 2, "run-1"))
    assert(answer(env, "run-2").status == "reused", "not reused")
    env.Until(function() return env.Second ~= nil end, 9000, "the second scenario")
    -- What a listener or a timer of the first scenario can still call.
    late:Assert("late", false, "A late assertion")
    late:Defer(function() answers[#answers + 1] = "deferred" end)
    late:Error("late-error", "A late error")
    late:Finish()
    assert(late:Checkpoint("late", {}) == false and late:GetDeadlineEpochMs() == nil, "the finished run is still active")
    for _, call in ipairs({
        function() late:DeferCheck("late", function() return true end) end,
        function() late:BeforeCleanup("late", function() return false end) end,
        function() late:CreateFixture() end,
    }) do assert(not pcall(call), "the finished run still accepts work") end
    env.Pass(1000)
    assert(result(env, "run-2") == nil, "a late callback ended the next run")
    assert(env.Second:GetDeadlineEpochMs() ~= nil, "the next run is not active")
    env.Second:Finish()
    env.Until(function() return result(env, "run-2") ~= nil end, 9000, "the second result")
    local second = result(env, "run-2")
    assert(second.status == "passed" and #second.assertions == 1 and second.assertions[1].id == "ran", "a late assertion reached the next run")
    assert(#answers == 0 and result(env, "run-1").status == "passed" and #result(env, "run-1").assertions == 1, "the first result changed")
end)

test("the timeout of a finished scenario never ends the next one", function()
    local env = createEnvironment()
    first(env, { timeoutMs = 9000, expiresAtEpochMs = math.floor(env.Now() / 1000) * 1000 + 9000 })
    env.Bodies["example.second"] = function(context)
        context:Assert("ran", true, "The scenario ran")
        Ext.Timer.WaitForRealtime(15000, function() context:Finish() end)
    end
    sendCommand(env, ask(env, "run-2", 2, "run-1"))
    env.Until(function() return result(env, "run-2") ~= nil end, 30000, "the second result")
    assert(result(env, "run-2").status == "passed", "the old timeout ended the next run")
end)

local FOREIGN = {
    { "a skipped position", function(value) value.session.position = 3 end },
    { "another predecessor", function(value) value.session.previousRunId = "run-0" end },
    { "another session", function(value) value.session.sessionId = "session-other" end },
    { "another launch run", function(value) value.session.launchRunId = "run-9" end },
    { "another save", function(value) value.saveId = "ProtectedSave__AutoSave_0" end },
}
for _, case in ipairs(FOREIGN) do
    test("never answers an arm with " .. case[1], function()
        local env = createEnvironment()
        first(env)
        local second = arm(env, "run-2", 2, "run-1")
        case[2](second)
        env.Put(ARM_PATH, second)
        request(env, second, "reuse-request.json", { sessionId = second.session.sessionId })
        sendCommand(env, second)
        env.Pass(9000)
        for _, name in ipairs({ "reuse-answer.json", "reload-error.json", "result.json", "autosave-guard.json" }) do
            assert(env.Artifact("run-2", name) == nil, "wrote " .. name .. " for " .. case[1])
        end
        assert(env.Started == 1 and #env.Loads == 0, "acted for " .. case[1])
    end)
end

test("refuses a request that names another save or came too late", function()
    for _, overrides in ipairs({ { saveId = "ProtectedSave__AutoSave_0" }, { previousRunId = "run-0" }, { requestedAtEpochMs = 1 } }) do
        local env = createEnvironment()
        first(env)
        ask(env, "run-2", 2, "run-1", nil, overrides)
        env.Pass(3000)
        assert(env.Artifact("run-2", "reload-error.json").error.code == "invalid-reload-request", "a wrong request was taken")
        assert(env.Artifact("run-2", "reuse-answer.json") == nil and env.Started == 1, "a wrong request was answered")
    end
end)

test("an arm that expires or changes during the comparison is not admitted", function()
    local env = createEnvironment()
    first(env)
    local created = math.floor(env.Now() / 1000) * 1000
    local short = ask(env, "run-2", 2, "run-1", { expiresAtEpochMs = created + 1000, timeoutMs = 1000 })
    env.Pass(500)
    sendCommand(env, short)
    env.Pass(5000)
    assert(env.Artifact("run-2", "reload-error.json").error.message:find("expired", 1, true), "an expired arm was admitted")
    assert(env.Artifact("run-2", "reuse-answer.json") == nil and env.Started == 1, "an expired arm was answered")

    local changed = createEnvironment()
    first(changed)
    ask(changed, "run-2", 2, "run-1")
    changed.Pass(600)
    changed.Put(ARM_PATH, arm(changed, "run-9", 1, nil))
    changed.Pass(9000)
    assert(changed.Artifact("run-2", "reload-error.json").error.code == "reload-arm-changed", "a replaced arm was admitted")
    assert(changed.Started == 1, "a replaced arm ran")
end)

test("fails closed when the autosaves are on, and reloads when the evidence cannot be written", function()
    local env = createEnvironment()
    first(env)
    ask(env, "run-2", 2, "run-1")
    env.Pass(600)
    env.Switches.CanAutoSave = true
    env.Pass(9000)
    assert(env.Artifact("run-2", "reload-error.json").error.code == "autosave-guard-lost", "reused with autosaves on")
    assert(env.Artifact("run-2", "reuse-answer.json") == nil and env.Switches.CanAutoSave == false, "answered with autosaves on")

    for _, name in ipairs({ "run-2/autosave-guard.json", "run-2/mod-load.json" }) do
        local blind = createEnvironment()
        first(blind)
        blind.FailWrites = name
        ask(blind, "run-2", 2, "run-1")
        assert(answer(blind, "run-2").status == "refused", "reused without " .. name)
    end
    local unordered = createEnvironment()
    first(unordered)
    unordered.LoadOrder = {}
    ask(unordered, "run-2", 2, "run-1")
    assert(answer(unordered, "run-2").status == "refused", "reused without a load order")
end)

test("a new Lua state never admits a run that was only allowed to reuse", function()
    local env = createEnvironment()
    local second = arm(env, "run-2", 2, "run-1")
    env.Put(ARM_PATH, second)
    env.Put(RUNS .. "run-2/reuse-answer.json", { status = "reused" })
    env.SessionLoaded()
    env.Pass(500)
    assert(result(env, "run-2").error.code == "session-reload-unverified", "a load outside the protocol was admitted")
end)

test("only a runtime arm may ask for it", function()
    local env = createEnvironment()
    for _, session in ipairs({ { reuseWorld = false }, { reuseWorld = "yes" } }) do
        local value = arm(env, "run-1", 1)
        value.session.reuseWorld = session.reuseWorld
        env.Put(ARM_PATH, value)
        env.SessionLoaded()
        sendCommand(env, value)
        env.Pass(3000)
        assert(result(env, "run-1") == nil and env.Started == nil, "an invalid flag was accepted")
    end
end)

test("declares what a mod saves only by complete names", function()
    createEnvironment()
    local restore, baseline = Mods.BG3InGameHarness.WorldRestore, Mods.BG3InGameHarness.WorldBaseline
    for _, row in ipairs({ { "Example.Mod", "Key" }, { "ExampleMod", "a.b" }, { "ExampleMod" }, { nil, "Key" } }) do
        assert(not pcall(restore.AllowSavedTable, row[1], row[2]), "a name that is not one table was taken")
    end
    for _, row in ipairs({ { "ExampleMod", { "A" } }, { World.MOD, {} }, { World.MOD, "A" }, { World.MOD, { 1 } } }) do
        assert(not pcall(baseline.TrackModVariables, row[1], row[2]), "a mod variable without its module or its name was taken")
    end
end)

print("BG3 harness world reuse tests: " .. passed .. " passed")
