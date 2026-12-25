-- What the harness asks of the arguments of its context and of a wait of its fixture, for the doubles
-- of the scenario suites that answer those calls on their own. The rules are the functions of
-- TestHarness.lua and RuntimeFixture.lua themselves, loaded here, so there is no copy to keep equal.
-- Usage in a double, as its first statement:
--   dofile('lua-tests/fixtures/harness-context.lua').Checkpoint(self, phase, fields)
local KEY = 'bg3-harness.context'
if package.loaded[KEY] then return package.loaded[KEY] end
local SERVER = 'mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/Server/'
local function load(name)
    local environment = setmetatable({ Mods = { BG3InGameHarness = { EntityIdentity = {} } },
        Ext = { Events = { SessionLoaded = { Subscribe = function() end } } } }, { __index = _G })
    return assert(loadfile(SERVER .. name, 't', environment))()
end
local harness, fixture = load('TestHarness.lua'), load('RuntimeFixture.lua')

-- What each context of a suite has recorded, as the run of the harness counts it.
local runs = setmetatable({}, { __mode = 'k' })
local function run(context)
    runs[context] = runs[context] or { Checkpoints = 0, Assertions = {} }
    return runs[context]
end

local M = {}
function M.Checkpoint(context, phase, fields)
    harness.CheckCheckpoint(phase, fields)
    local state = run(context)
    state.Checkpoints = state.Checkpoints + 1
    harness.CheckCheckpointCount(state.Checkpoints)
end
function M.Assert(context, id, passed, message)
    local recorded = run(context).Assertions
    harness.CheckAssertion(id, passed, message, id ~= nil and recorded[id])
    recorded[id] = true
end
function M.Defer(callback) harness.CheckCleanup(callback) end
-- DeferCheck and BeforeCleanup.
function M.Cleanup(label, predicate) harness.CheckCleanupPredicate(label, predicate) end
function M.Error(code, message) harness.CheckError(code, message) end
-- Answers the predicate that a wait has to poll: the fixture takes only true and false from it.
function M.Wait(label, predicate, ready, timeoutMs)
    fixture.CheckWait(label, predicate, ready, timeoutMs or 5000)
    return function()
        local answer = predicate()
        if type(answer) ~= 'boolean' then error(label .. ': the wait answered ' .. tostring(answer)) end
        return answer
    end
end
package.loaded[KEY] = M
return M
