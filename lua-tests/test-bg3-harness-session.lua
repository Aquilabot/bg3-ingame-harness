-- Session batching on the server: admission of session arms at SessionLoaded,
-- and the in-game fixture reload a finished runtime run performs for the next
-- arm of its own session. A finished campaign loads nothing. Runs without BG3,
-- with doubles for Script Extender.
local SERVER_ROOT = "mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/Server/"
local HARNESS_PATH = SERVER_ROOT .. "TestHarness.lua"
local ARM_PATH = "BG3InGameHarness/TestHarness/arm.json"
local RUNS = "BG3InGameHarness/TestHarness/runs/"
local SAVE_ID = "harness-fixture__AutoSave_0"
local SCENARIO_ID = "example.runtime-mechanic"
local CAMPAIGN_SCENARIO_ID = "example.background-discard"

local function createEnvironment()
    local files = {}
    local parsed = {}
    local tokenCount = 0
    local timers = {}
    local nextTimer = 0
    local now = 2000
    local sessionLoaded = nil
    local loadGameCalls = {}
    local switches = { CanAutoSave = false }
    local loadGameFails = false

    Ext = {
        Events = {
            GameStateChanged = {
                Subscribe = function() return 1 end,
                Unsubscribe = function() end
            },
            SessionLoaded = {
                Subscribe = function(_, callback) sessionLoaded = callback end
            }
        },
        IO = {
            LoadFile = function(filePath) return files[filePath] end,
            SaveFile = function(filePath, contents)
                files[filePath] = contents
                return true
            end
        },
        Json = {
            Parse = function(contents)
                local value = parsed[contents]
                if value == nil then error("invalid JSON") end
                return value
            end,
            Stringify = function(value)
                tokenCount = tokenCount + 1
                local token = "JSON_" .. tokenCount
                parsed[token] = value
                return token
            end
        },
        Timer = {
            Cancel = function() return true end,
            ClockEpoch = function() return math.floor(now / 1000) end,
            MonotonicTime = function() return now end,
            WaitForRealtime = function(_, callback)
                nextTimer = nextTimer + 1
                timers[nextTimer] = callback
                return nextTimer
            end
        },
        Utils = {
            GetGlobalSwitches = function() return switches end,
            Print = function() end,
            PrintError = function() end
        }
    }
    Osi = {
        AutoSave = function() error("a runtime session must never save") end,
        LoadGame = function(saveId)
            if loadGameFails then error("LoadGame is not callable") end
            table.insert(loadGameCalls, saveId)
        end
    }
    Mods = { BG3InGameHarness = { EntityIdentity = dofile(SERVER_ROOT .. "EntityIdentity.lua") } }
    Mods.BG3InGameHarness.CastRefusals = dofile(SERVER_ROOT .. "CastRefusals.lua")
    Mods.BG3InGameHarness.RuntimeFixture = dofile(SERVER_ROOT .. "RuntimeFixture.lua")
    local Harness = dofile(HARNESS_PATH)
    for _, scenario in ipairs({
        { SCENARIO_ID, "runtime", "never" },
        { CAMPAIGN_SCENARIO_ID, "character-creation", "discard-campaign" }
    }) do
        Harness.RegisterScenario({
            Id = scenario[1],
            Mode = scenario[2],
            SavePolicy = scenario[3],
            Run = function(context)
                context:Assert("ran", true, "The scenario ran")
                context:Finish()
            end
        })
    end

    local env = {}
    function env.Put(filePath, value)
        tokenCount = tokenCount + 1
        local token = "JSON_" .. tokenCount
        parsed[token] = value
        files[filePath] = token
    end
    function env.Get(filePath)
        local contents = files[filePath]
        return contents ~= nil and parsed[contents] or nil
    end
    function env.Exists(filePath) return files[filePath] ~= nil end
    function env.Remove(filePath) files[filePath] = nil end
    function env.SessionLoaded() sessionLoaded() end
    -- Runs every timer scheduled so far, once, in order.
    function env.RunTimers()
        local pending = {}
        for id, callback in pairs(timers) do pending[#pending + 1] = { id = id, callback = callback } end
        table.sort(pending, function(left, right) return left.id < right.id end)
        timers = {}
        for _, timer in ipairs(pending) do timer.callback() end
        return #pending
    end
    function env.Drain(limit)
        for _ = 1, limit or 50 do
            if env.RunTimers() == 0 then return end
        end
    end
    function env.SetNow(value) now = value end
    function env.LoadGameCalls() return loadGameCalls end
    function env.SetCanAutoSave(value) switches.CanAutoSave = value end
    function env.FailLoadGame() loadGameFails = true end
    return env
end

local function arm(runId, position, previousRunId, overrides)
    local value = {
        schemaVersion = 2,
        runId = runId,
        scenarioId = SCENARIO_ID,
        mode = "runtime",
        savePolicy = "never",
        saveId = SAVE_ID,
        requiredAssertionIds = { "ran" },
        createdAtEpochMs = 1000 * position,
        expiresAtEpochMs = 1000 * position + 100000,
        timeoutMs = 100000,
        session = {
            sessionId = "session-run-1",
            position = position,
            launchRunId = "run-1",
            previousRunId = previousRunId
        }
    }
    for key, entry in pairs(overrides or {}) do value[key] = entry end
    return value
end

-- The same session arm for a new campaign that is discarded without saving.
local function campaignArm(runId, position, previousRunId, overrides)
    local value = arm(runId, position, previousRunId, {
        scenarioId = CAMPAIGN_SCENARIO_ID,
        mode = "character-creation",
        savePolicy = "discard-campaign",
        saveId = "__new_campaign__",
        creationPlan = {
            kind = "background",
            backgroundUuid = "56c19b4a-f7b7-4aba-ba1f-0ade44a98560",
            backgroundName = "Example Background",
            requiredTransitionModUuid = "bdb30fae-00c7-4cdb-99d3-7c3e00b4380c"
        }
    })
    for key, entry in pairs(overrides or {}) do value[key] = entry end
    return value
end

local function command(armValue)
    return {
        schemaVersion = 2,
        runId = armValue.runId,
        scenarioId = armValue.scenarioId,
        mode = armValue.mode,
        savePolicy = armValue.savePolicy,
        creationPlan = armValue.creationPlan,
        saveId = armValue.saveId,
        requiredAssertionIds = armValue.requiredAssertionIds,
        createdAtEpochMs = armValue.createdAtEpochMs + 500,
        expiresAtEpochMs = armValue.expiresAtEpochMs,
        timeoutMs = armValue.expiresAtEpochMs - armValue.createdAtEpochMs - 500
    }
end

local function guard(armValue)
    return {
        schemaVersion = 2,
        runId = armValue.runId,
        scenarioId = armValue.scenarioId,
        status = "suppressed",
        suppressedAtEpochMs = armValue.createdAtEpochMs
    }
end

local function request(nextArm, overrides)
    local value = {
        schemaVersion = 2,
        runId = nextArm.runId,
        scenarioId = nextArm.scenarioId,
        sessionId = nextArm.session.sessionId,
        previousRunId = nextArm.session.previousRunId,
        saveId = nextArm.saveId,
        requestedAtEpochMs = nextArm.createdAtEpochMs + 10
    }
    for key, entry in pairs(overrides or {}) do value[key] = entry end
    return value
end

-- Runs one admitted session run to a persisted passing result.
local function runToResult(env, armValue)
    env.Put(ARM_PATH, armValue)
    env.Put(RUNS .. armValue.runId .. "/autosave-guard.json", guard(armValue))
    env.SessionLoaded()
    env.Put(RUNS .. armValue.runId .. "/command.json", command(armValue))
    env.SetNow(armValue.createdAtEpochMs + 1000)
    env.Drain()
    local result = env.Get(RUNS .. armValue.runId .. "/result.json")
    assert(result ~= nil and result.status == "passed", "session run did not pass: " .. armValue.runId)
end

local passed = 0
local function test(name, body)
    body()
    passed = passed + 1
end

test("the finished run reloads the exact fixture for the next arm of its session", function()
    local env = createEnvironment()
    local first = arm("run-1", 1, nil)
    runToResult(env, first)
    local second = arm("run-2", 2, "run-1")
    env.SetNow(second.createdAtEpochMs + 5)
    env.Remove(ARM_PATH)
    env.Drain(3)
    assert(#env.LoadGameCalls() == 0, "reloaded without a next arm")
    env.Put(ARM_PATH, second)
    env.Drain(3)
    assert(#env.LoadGameCalls() == 0, "reloaded before the request")
    env.Put(RUNS .. "run-2/reload-request.json", request(second))
    env.SetNow(second.createdAtEpochMs + 20)
    env.Drain(3)
    local calls = env.LoadGameCalls()
    assert(#calls == 1 and calls[1] == SAVE_ID, "expected exactly one LoadGame of the fixture")
    local ack = env.Get(RUNS .. "run-2/reload-requested.json")
    assert(ack ~= nil and ack.status == "reloading" and ack.previousRunId == "run-1"
        and ack.sessionId == "session-run-1" and ack.saveId == SAVE_ID, "missing acknowledgement")
    assert(ack.acknowledgedAtEpochMs >= second.createdAtEpochMs, "acknowledgement predates the arm")
    env.Drain(3)
    assert(#env.LoadGameCalls() == 1, "reloaded twice")
end)

test("a new state admits a later run only with the acknowledgement", function()
    local env = createEnvironment()
    local second = arm("run-2", 2, "run-1")
    env.Put(ARM_PATH, second)
    env.Put(RUNS .. "run-2/autosave-guard.json", guard(second))
    env.SetNow(second.createdAtEpochMs + 100)
    env.SessionLoaded()
    env.Drain()
    local result = env.Get(RUNS .. "run-2/result.json")
    assert(result ~= nil and result.status == "error" and result.error.code == "session-reload-unverified",
        "an unacknowledged later run must be refused")

    local admitted = createEnvironment()
    admitted.Put(RUNS .. "run-2/reload-requested.json", {
        schemaVersion = 2, runId = "run-2", scenarioId = SCENARIO_ID, sessionId = "session-run-1",
        previousRunId = "run-1", saveId = SAVE_ID, status = "reloading",
        acknowledgedAtEpochMs = second.createdAtEpochMs + 10
    })
    runToResult(admitted, second)
end)

test("a recreated state never runs a session run that already started", function()
    local env = createEnvironment()
    local first = arm("run-1", 1, nil)
    env.Put(ARM_PATH, first)
    env.Put(RUNS .. "run-1/server-ready.json", {
        schemaVersion = 2, runId = "run-1", scenarioId = SCENARIO_ID, status = "ready", readyAtEpochMs = 1500
    })
    env.SetNow(1600)
    env.SessionLoaded()
    env.Put(RUNS .. "run-1/command.json", command(first))
    env.Drain()
    local result = env.Get(RUNS .. "run-1/result.json")
    assert(result ~= nil and result.error ~= nil and result.error.code == "session-state-lost",
        "a started run must end as session-state-lost")
    assert(#result.assertions == 0, "the scenario ran again")

    local finished = createEnvironment()
    local passedResult = { schemaVersion = 2, runId = "run-1", scenarioId = SCENARIO_ID, status = "passed" }
    finished.Put(RUNS .. "run-1/result.json", passedResult)
    finished.Put(ARM_PATH, first)
    finished.SessionLoaded()
    finished.Put(RUNS .. "run-1/command.json", command(first))
    finished.Drain()
    assert(finished.Get(RUNS .. "run-1/result.json") == passedResult, "a finished result was rewritten")
end)

local refusedChains = {
    { "a skipped position", function(value) value.session.position = 3 end },
    { "another predecessor", function(value) value.session.previousRunId = "run-0" end },
    { "another session", function(value) value.session.sessionId = "session-other" end },
    { "another launch run", function(value) value.session.launchRunId = "run-9" end },
    { "another save", function(value) value.saveId = "AnotherSave__AutoSave_0" end },
}
for _, case in ipairs(refusedChains) do
    test("never reloads for an arm with " .. case[1], function()
        local env = createEnvironment()
        runToResult(env, arm("run-1", 1, nil))
        local second = arm("run-2", 2, "run-1")
        local matching = request(second)
        case[2](second)
        -- The request still names the finished run and the fixture, so only
        -- the arm chain can refuse it.
        matching.sessionId = second.session.sessionId
        env.Put(ARM_PATH, second)
        env.Put(RUNS .. "run-2/reload-request.json", matching)
        env.SetNow(second.createdAtEpochMs + 20)
        env.Drain(5)
        assert(#env.LoadGameCalls() == 0, "reloaded for " .. case[1])
        assert(not env.Exists(RUNS .. "run-2/reload-requested.json"), "acknowledged " .. case[1])
        assert(not env.Exists(RUNS .. "run-2/reload-error.json"), "answered a foreign arm for " .. case[1])
    end)
end

test("refuses a request that does not match the next arm", function()
    local env = createEnvironment()
    runToResult(env, arm("run-1", 1, nil))
    local second = arm("run-2", 2, "run-1")
    env.Put(ARM_PATH, second)
    env.Put(RUNS .. "run-2/reload-request.json", request(second, { saveId = "AnotherSave__AutoSave_0" }))
    env.SetNow(second.createdAtEpochMs + 20)
    env.Drain(5)
    assert(#env.LoadGameCalls() == 0, "reloaded for a mismatched request")
    local reloadError = env.Get(RUNS .. "run-2/reload-error.json")
    assert(reloadError ~= nil and reloadError.error.code == "invalid-reload-request", "missing reload error")
end)

test("refuses to reload while autosave is enabled", function()
    local env = createEnvironment()
    runToResult(env, arm("run-1", 1, nil))
    local second = arm("run-2", 2, "run-1")
    env.Put(ARM_PATH, second)
    env.Put(RUNS .. "run-2/reload-request.json", request(second))
    env.SetCanAutoSave(true)
    env.SetNow(second.createdAtEpochMs + 20)
    env.Drain(5)
    assert(#env.LoadGameCalls() == 0, "reloaded with autosave enabled")
    local reloadError = env.Get(RUNS .. "run-2/reload-error.json")
    assert(reloadError ~= nil and reloadError.error.code == "autosave-guard-lost", "missing autosave error")
end)

test("reports a LoadGame call that fails", function()
    local env = createEnvironment()
    runToResult(env, arm("run-1", 1, nil))
    local second = arm("run-2", 2, "run-1")
    env.Put(ARM_PATH, second)
    env.Put(RUNS .. "run-2/reload-request.json", request(second))
    env.FailLoadGame()
    env.SetNow(second.createdAtEpochMs + 20)
    env.Drain(5)
    local reloadError = env.Get(RUNS .. "run-2/reload-error.json")
    assert(reloadError ~= nil and reloadError.error.code == "reload-call-failed", "missing call failure")
end)

test("stops watching after its window and never reloads late", function()
    local env = createEnvironment()
    runToResult(env, arm("run-1", 1, nil))
    env.SetNow(1000000)
    env.Drain(3)
    local second = arm("run-2", 2, "run-1", { createdAtEpochMs = 1000000, expiresAtEpochMs = 1100000 })
    env.Put(ARM_PATH, second)
    env.Put(RUNS .. "run-2/reload-request.json", request(second))
    env.Drain(5)
    assert(#env.LoadGameCalls() == 0, "reloaded after the watch window")
end)

test("a run outside any session never watches for reloads", function()
    local env = createEnvironment()
    local single = arm("run-1", 1, nil)
    single.session = nil
    runToResult(env, single)
    local second = arm("run-2", 2, "run-1")
    env.Put(ARM_PATH, second)
    env.Put(RUNS .. "run-2/reload-request.json", request(second))
    env.SetNow(second.createdAtEpochMs + 20)
    env.Drain(5)
    assert(#env.LoadGameCalls() == 0, "a single run reloaded")
end)

-- Writes what the bridge and the client harness write while a campaign ends, then drains to the result.
local function runCampaignToResult(env, armValue)
    local runRoot = RUNS .. armValue.runId .. "/"
    env.Put(ARM_PATH, armValue)
    env.Put(runRoot .. "autosave-guard.json", guard(armValue))
    env.Put(runRoot .. "command.json", command(armValue))
    env.SetNow(armValue.createdAtEpochMs + 1000)
    env.SessionLoaded()
    env.Drain(5)
    local finalizing = env.Get(runRoot .. "server-finalizing.json")
    assert(finalizing ~= nil, "the campaign never finalized: " .. armValue.runId)
    for _, name in ipairs({ "client-closed.json", "startup-closed.json" }) do
        env.Put(runRoot .. name, {
            schemaVersion = 2, runId = armValue.runId, scenarioId = armValue.scenarioId, status = "closed",
            finalizingAtEpochMs = name == "client-closed.json" and finalizing.finalizingAtEpochMs or nil,
            closedAtEpochMs = finalizing.finalizingAtEpochMs
        })
    end
    env.Drain(20)
    return env.Get(runRoot .. "result.json")
end

test("a finished campaign never loads a save, whatever the next arm asks", function()
    local env = createEnvironment()
    local result = runCampaignToResult(env, campaignArm("run-1", 1, nil))
    assert(result ~= nil and result.status == "passed", "the campaign did not pass")
    for index, second in ipairs({ campaignArm("run-2", 2, "run-1"), arm("run-3", 2, "run-1") }) do
        env.Put(ARM_PATH, second)
        env.Put(RUNS .. second.runId .. "/reload-request.json", request(second))
        env.SetNow(second.createdAtEpochMs + 20)
        env.Drain(5)
        assert(#env.LoadGameCalls() == 0, "a campaign loaded a save for next arm " .. index)
        assert(not env.Exists(RUNS .. second.runId .. "/reload-requested.json"),
            "the server answered a request that belongs to the client")
        assert(not env.Exists(RUNS .. second.runId .. "/reload-error.json"), "the server answered a campaign request")
    end
end)

test("a new state admits a later campaign only with the acknowledgement of the return", function()
    local second = campaignArm("run-2", 2, "run-1")
    local env = createEnvironment()
    env.Put(ARM_PATH, second)
    env.Put(RUNS .. "run-2/autosave-guard.json", guard(second))
    env.Put(RUNS .. "run-2/command.json", command(second))
    env.SetNow(second.createdAtEpochMs + 100)
    env.SessionLoaded()
    env.Drain()
    local refused = env.Get(RUNS .. "run-2/result.json")
    assert(refused ~= nil and refused.error ~= nil and refused.error.code == "session-reload-unverified",
        "an unacknowledged later campaign must be refused")

    local admitted = createEnvironment()
    admitted.Put(RUNS .. "run-2/reload-requested.json", {
        schemaVersion = 2, runId = "run-2", scenarioId = CAMPAIGN_SCENARIO_ID, sessionId = "session-run-1",
        previousRunId = "run-1", saveId = "__new_campaign__", status = "reloading",
        acknowledgedAtEpochMs = second.createdAtEpochMs + 10
    })
    local result = runCampaignToResult(admitted, second)
    assert(result ~= nil and result.status == "passed", "the acknowledged campaign did not run")
end)

local invalidTargets = {
    { "a campaign that saves in a session", function(value)
        for key, entry in pairs(campaignArm("run-1", 1, nil, { savePolicy = "create-test-fixture" })) do
            value[key] = entry
        end
    end },
    { "a launch run naming another launch", function(value) value.session.launchRunId = "run-9" end },
    { "an unknown session field", function(value) value.session.extra = true end },
    { "a position past the maximum", function(value) value.session.position = 257 end },
}
for _, case in ipairs(invalidTargets) do
    test("ignores an arm with " .. case[1], function()
        local env = createEnvironment()
        local value = arm("run-1", 1, nil)
        case[2](value)
        env.Put(ARM_PATH, value)
        env.Put(RUNS .. "run-1/autosave-guard.json", guard(value))
        env.SessionLoaded()
        env.Put(RUNS .. "run-1/command.json", command(value))
        env.SetNow(1500)
        env.Drain()
        assert(not env.Exists(RUNS .. "run-1/result.json"), "an invalid session arm ran")
    end)
end

print("BG3 harness session tests: " .. passed .. " passed")

-- The same admission without a reload.
dofile("lua-tests/bg3-harness-world-reuse.lua")
