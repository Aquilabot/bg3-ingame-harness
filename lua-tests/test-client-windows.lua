-- Server/ClientWindows.lua: one step at a time, one answer, and nothing left behind.
local ROOT = 'mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/'
local HOST, USER = '11111111-1111-4111-8111-111111111111', 65537
local count = 0
local function test(name, body) body(); count = count + 1; print('PASS ' .. name) end
local function setup()
    local w = { Now = 1000, Timers = {}, Channels = {}, Sent = {}, Errors = {}, Barriers = {}, Heard = {}, Active = true }
    Osi = { GetReservedUserID = function(id) return id == HOST and USER or nil end }
    ModuleUUID = '41d551b8-e0c1-4c12-8a29-1be03b5f9054'
    Ext = { Timer = { ClockEpoch = function() return w.Now // 1000 end,
            WaitForRealtime = function(ms, fn) local t = { At = w.Now + ms, Fn = fn }; w.Timers[#w.Timers + 1] = t; return t end, Cancel = function(t) t.Off = true end },
        Net = { CreateChannel = function(module, name)
            assert(module == ModuleUUID)
            assert(w.Channels[name] == nil, 'a channel is created once')
            local channel = { SetHandler = function(self, fn) self.Fn = fn end, SendToClient = function(_, message, user) assert(user == USER); w.Sent[#w.Sent + 1] = message end }
            w.Channels[name] = channel
            return channel
        end } }
    w.Windows = dofile(ROOT .. 'Server/ClientWindows.lua')
    w.Context = { GetDeadlineEpochMs = function() return w.Expires or 200000 end, BeforeCleanup = function(_, label, fn) assert(#label > 0 and #label <= 160); w.Barriers[#w.Barriers + 1] = fn end, Error = function(_, code, message) w.Errors[#w.Errors + 1] = code .. message end }
    function w.Ask(kind, step, ready, changes)
        w.Request = { runId = 'run', scenarioId = 'example.x', stepId = step or 'a', sequence = 1, actorUuid = HOST, deadline = w.Now + 30000,
            text = 'Proceed?', answer = 'yes' }
        for key, value in pairs(changes or {}) do w.Request[key] = value end
        return w.Windows.Ask(w.Context, kind, w.Request, function() return w.Active end, ready or function(report, failure) w.Heard[#w.Heard + 1] = { report, failure } end)
    end
    function w.Reply(name, changes, user)
        local reply = { runId = 'run', scenarioId = 'example.x', stepId = 'a', sequence = 1, status = 'finished', report = { closed = true } }
        for key, value in pairs(changes or {}) do reply[key] = value end
        w.Channels[name].Fn(reply, user or USER)
    end
    function w.Pass(ms) w.Now = w.Now + ms; for _, t in ipairs(w.Timers) do if not t.Off and t.At <= w.Now then t.Off = true; t.Fn() end end end
    return w
end
test('sends the step to the host and hears one answer', function()
    local w = setup(); w.Ask('message-box')
    assert(#w.Sent == 1 and w.Sent[1] == w.Request)
    w.Reply('HarnessMessageBox'); w.Reply('HarnessMessageBox'); w.Pass(60000)
    assert(#w.Heard == 1 and w.Heard[1][1].closed and w.Heard[1][2] == nil)
    w.Ask('message-box', 'b'); assert(#w.Sent == 2, 'the channel serves the next step too')
end)
test('an error of the client is a reason and not an error of the run', function()
    local w = setup(); w.Ask('message-box'); w.Reply('HarnessMessageBox', { status = 'error', error = 'message-box-never-shown' })
    assert(w.Heard[1][2] == 'message-box-never-shown' and w.Heard[1][1].closed and #w.Errors == 0)
end)
test('ignores the answer of another step, run or user', function()
    local w = setup(); w.Ask('message-box')
    for _, changes in ipairs({ { stepId = 'b' }, { runId = 'other' }, { sequence = 2 }, { scenarioId = 'x' } }) do w.Reply('HarnessMessageBox', changes) end
    w.Reply('HarnessMessageBox', {}, 1); assert(#w.Heard == 0)
end)
test('says that the client never answered, after its deadline', function()
    local w = setup(); w.Ask('message-box'); w.Pass(30000); assert(#w.Heard == 0)
    w.Pass(1500); assert(w.Heard[1][2] == 'client-window-never-answered')
end)
test('takes one step at a time and known windows only', function()
    local w = setup(); w.Ask('message-box')
    assert(not pcall(w.Ask, 'message-box', 'b')); assert(not pcall(w.Ask, 'map', 'c'))
end)
test('refuses a box request that the client would leave without an answer', function()
    local w = setup()
    for _, changes in ipairs({ { text = '' }, { text = ('x'):rep(601) }, { text = 5 }, { answer = 'maybe' } }) do
        assert(not pcall(w.Ask, 'message-box', 'a', nil, changes))
    end
    assert(#w.Sent == 0 and #w.Barriers == 0); w.Ask('message-box', 'a'); assert(#w.Sent == 1)
end)
test('a roll takes text handles and is outside a dialogue unless it says so', function()
    local w = setup()
    for _, changes in ipairs({ { dialogue = 'yes' }, { answers = 'h1' }, { answers = { 'Persuade them.' } } }) do assert(not pcall(w.Ask, 'roll', 'a', nil, changes)) end
    w.Ask('roll'); assert(w.Sent[1].dialogue == false and #w.Sent[1].answers == 0)
    w.Reply('HarnessRollWindow', { status = 'finished' }); assert(w.Heard[1][1].closed and w.Heard[1][2] == nil and w.Barriers[1]() == true and #w.Sent == 1)
end)
test('an examine step names its character by the canonical id', function()
    local w = setup()
    Mods = { BG3InGameHarness = { EntityIdentity = dofile(ROOT .. 'Server/EntityIdentity.lua') } }
    assert(not pcall(w.Ask, 'examine', 'a', nil, { targetUuid = 'nobody' }))
    w.Ask('examine', 'a', nil, { targetUuid = 'Goblin_ABCDEF00-1111-4111-8111-111111111111' })
    assert(w.Sent[1].targetUuid == 'abcdef00-1111-4111-8111-111111111111')
    w.Reply('HarnessExamine', { status = 'read', report = { model = {} } }); assert(w.Heard[1][1].model and w.Windows.Left() == nil)
end)
-- The client may only touch a window until the run is marked as finalizing, which follows the cleanup.
test('the cleanup of a run that ends in the middle waits until the client has closed its window', function()
    local w = setup(); w.Ask('message-box'); w.Active = false
    assert(w.Barriers[1]() == false and w.Sent[2].cancel and w.Sent[2].stepId == 'a')
    w.Pass(1000); assert(w.Barriers[1]() == false and #w.Sent == 2, 'one cancel')
    w.Reply('HarnessMessageBox', { status = 'error', error = 'cancelled' })
    assert(w.Barriers[1]() == true and #w.Heard == 0 and w.Windows.Left() == nil); w.Pass(60000); assert(#w.Heard == 0)
    end)
test('a client that says nothing holds the cleanup for some seconds only, and its window may still be open', function()
    local w = setup(); w.Ask('message-box'); w.Active = false
    assert(w.Barriers[1]() == false); w.Pass(5000); assert(w.Barriers[1]() == false); w.Pass(1000)
    assert(w.Barriers[1]() == true and #w.Heard == 0 and w.Windows.Left():find('example%.x'))
end)
test('looks once more for the box of the last question before the cleanup', function()
    local w = setup(); w.Ask('message-box'); w.Reply('HarnessMessageBox', { status = 'answered' })
    w.Ask('message-box', 'b'); w.Reply('HarnessMessageBox', { status = 'answered', stepId = 'b' }); w.Active = false
    assert(w.Barriers[1]() == true and #w.Sent == 2 and w.Barriers[2]() == false and w.Barriers[2]() == false and #w.Sent == 3)
    local sweep = w.Sent[3]
    assert(sweep.sweep and sweep.stepId == 'b-sweep' and sweep.answer == 'no' and sweep.deadline == 7000 and w.Request.sweep == nil)
    w.Reply('HarnessMessageBox', { status = 'error', error = 'swept', stepId = 'b-sweep', report = { left = false } })
    assert(w.Barriers[2]() == true and w.Windows.Left() == nil and #w.Heard == 2)
    -- A box that stays, a client that says nothing, and a run without time for it.
    w = setup(); w.Ask('message-box'); w.Reply('HarnessMessageBox', { status = 'answered' }); w.Active = false; w.Barriers[1]()
    w.Reply('HarnessMessageBox', { status = 'error', error = 'swept', stepId = 'a-sweep', report = { left = true } })
    assert(w.Barriers[1]() == true and w.Windows.Left():find('swept'))
    w = setup(); w.Ask('message-box'); w.Reply('HarnessMessageBox', { status = 'answered' }); w.Active = false; w.Barriers[1]()
    w.Pass(7500); assert(w.Barriers[1]() == true and w.Windows.Left() ~= nil)
    w = setup(); w.Expires = 3000; w.Ask('message-box'); w.Reply('HarnessMessageBox', { status = 'answered' })
    assert(w.Barriers[1]() == true and #w.Sent == 1)
end)
test('says that a window stays, by the word of the client or for want of one', function()
    local w = setup(); w.Ask('message-box'); w.Reply('HarnessMessageBox', { status = 'error', error = 'message-box-not-closed', report = { left = true } })
    assert(w.Heard[1][2] == 'message-box-not-closed' and w.Windows.Left():find('message%-box%-not%-closed'))
    w = setup(); w.Ask('message-box'); w.Pass(31500); assert(w.Windows.Left():find('client%-window%-never%-answered'))
    w = setup(); w.Ask('message-box'); w.Reply('HarnessMessageBox', { status = 'error', error = 'x', report = { left = false } }); assert(w.Windows.Left() == nil)
end)
test('a step of the scenario that raises is an error of the run', function()
    local w = setup(); w.Ask('message-box', 'a', function() error('broken row') end); w.Reply('HarnessMessageBox')
    assert(#w.Errors == 1 and w.Errors[1]:find('broken row'))
end)
print(count .. ' tests passed')
