-- The example scenario that answers one box of each kind, over boxes that answer as BG3 does.
local Double = dofile("lua-tests/fixtures/player-boxes.lua")
local ROOT = "examples/runtime-smoke/mod/Mods/HarnessExample_cd639062-7736-457d-aa6a-c364979b8921/ScriptExtender/Lua/Server/"
local MOD = "mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/Server/"
local HOST, OTHER = "11111111-1111-4111-8111-111111111111", "22222222-2222-4222-8222-222222222222"
local cases = 0

local function run(options)
    local boxes = Double.New({ [HOST] = 1 }, { "Elves_Player_" .. (options.Controlled or HOST) })
    local timers, w = {}, { Asserts = {}, Undo = {} }
    Osi = boxes.Osi
    Osi.GetHostCharacter = function() return "Elves_Player_" .. HOST end
    Ext = { Osiris = { RegisterListener = boxes.Listen }, Timer = { WaitForRealtime = function(_, fn) timers[#timers + 1] = fn end } }
    Mods = { BG3InGameHarness = { EntityIdentity = dofile(MOD .. "EntityIdentity.lua"),
        TestHarness = { RegisterScenario = function(definition) w.Scenario = definition end } } }
    dofile(ROOT .. "MessageBoxAnswers.lua")
    local context = {
        Defer = function(_, fn) w.Undo[#w.Undo + 1] = fn end,
        Assert = function(_, id, passed, _, expected, actual) w.Asserts[#w.Asserts + 1] = { Id = id, Passed = passed, Expected = expected, Actual = actual } end,
        Finish = function() w.Finished = true end,
        DriveClientWindow = function(_, kind, stepId, request, ready)
            assert(kind == "message-box" and #stepId > 0 and #boxes.Open == 1 and boxes.Open[1].Message == request.text)
            if options.Silent then boxes.Open = {}; ready({ left = true }, "message-box-never-shown"); return end
            if options.Deaf then boxes.Open = {} else boxes.Press(1, request.answer, request.text) end
            ready({ closed = true })
        end
    }
    w.Scenario.Run(context)
    for _ = 1, 200 do local current = timers; timers = {}; for _, fn in ipairs(current) do fn() end end
    assert(w.Finished, "the scenario did not finish")
    for _, fn in ipairs(w.Undo) do fn() end
    -- Another box after the run is none of its business.
    boxes.Users.late = 1; boxes.Osi.OpenMessageBox("late", "late"); boxes.Press(1, "yes", "late")
    assert(#w.Asserts == 4)
    cases = cases + 1
    return w
end

local w = run({})
assert(w.Scenario.Id == "example.message-box-answers" and w.Scenario.Mode == "runtime" and w.Scenario.SavePolicy == "never")
for index, id in ipairs({ "yes-heard", "no-heard", "choice-heard", "one-button-heard" }) do
    assert(w.Asserts[index].Id == id and w.Asserts[index].Passed, w.Asserts[index].Actual)
end
assert(w.Asserts[1].Actual:find("MessageBoxYesNoClosed(Elves_Player_" .. HOST, 1, true) and w.Asserts[1].Actual:find("number 1)", 1, true))
assert(w.Asserts[3].Actual:find("string First)", 1, true) and w.Asserts[4].Actual:find("nil nil)", 1, true))
for _, options in ipairs({ { Controlled = OTHER }, { Deaf = true }, { Silent = true } }) do
    for _, row in ipairs(run(options).Asserts) do assert(not row.Passed, row.Id .. " passed with another answer") end
end
print("Message box example: " .. cases .. " cases passed")
