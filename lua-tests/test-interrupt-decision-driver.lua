ModuleUUID = '41d551b8-e0c1-4c12-8a29-1be03b5f9054'
local ROOT = 'mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/'
local OBSERVER = '11111111-1111-4111-8111-111111111111'
local TARGET = '33333333-3333-4333-8333-333333333333'
local OTHER = '66666666-6666-4666-8666-666666666666'
local SPELL = 'Interrupt_EX_TEST_Acceptance'
local count = 0
local function test(name, body) body(); count = count + 1; print('PASS ' .. name) end

local function visual(fields, children)
    fields.VisualChildrenCount = #(children or {})
    fields.VisualChild = function(_, index) return children[index] end
    return fields
end

local function setup(options)
    options = options or {}
    local time, timers, sent, calls, saved = 1000, {}, {}, {}, {}
    local handler, deferred, insideUi = nil, {}, false
    local authorized = true
    local events = {}
    local function command(name, effect)
        return { Type = 'ls::Command', CanExecute = function() return options.disabled ~= name end,
            Execute = function(_, parameter)
                assert(insideUi, 'Noesis command outside the UI update')
                calls[#calls + 1] = { name, parameter }
                if effect then effect(parameter) end
            end }
    end
    local function drop(event)
        for index, value in ipairs(events) do if value == event then table.remove(events, index) end end
    end
    local context = { Type = 'gui::DCReactionDecision', Data = { InterruptEvents = events } }
    context.InterruptDontReactPlayerCommand = command('decline', function(event) if not options.stuck then drop(event) end end)
    context.InterruptAcceptPlayerCommand = command('accept', drop)
    local panel = visual({ Type = 'Border' }, {})
    local widget = visual({ Type = 'ls.UIWidget', DataContext = context }, { panel })
    local function add(observer, target, interrupt)
        -- Read-only in the engine.
        local decision = setmetatable({ Type = 'ls.VMInterruptDecision', Interrupt = { PrototypeId = interrupt or SPELL } }, {
            __index = function(_, name) if name == 'Decision' then return 'Undecided' end end,
            __newindex = function(_, name) error('Property ' .. name .. ' of ls.VMInterruptDecision is read-only') end })
        local interruptor = { Type = 'ls.VMInterruptor', Character = { EntityUUID = observer or OBSERVER }, InterruptDecisions = { decision } }
        local event = { Type = 'ls.VMInterruptEvent', TargetCharacter = { EntityUUID = target or TARGET }, Interruptors = { interruptor } }
        events[#events + 1] = event
        local parameter = not options.unreadable and { Type = 'Noesis::BaseObject', decision, interruptor } or nil
        local button = visual({ Type = 'ToggleButton', Name = 'ReactButton', DataContext = decision, CommandParameter = parameter,
            Command = command('react', function() if not options.needsAccept then drop(event) end end) }, {})
        local group = visual({ Type = 'StackPanel', DataContext = interruptor }, { button })
        local item = visual({ Type = 'Grid', DataContext = event }, { group })
        local index = panel.VisualChildrenCount + 1
        local previous = panel.VisualChild
        panel.VisualChildrenCount = index
        panel.VisualChild = function(self, wanted) if wanted == index then return item end; return previous(self, wanted) end
        return event
    end
    Ext = {
        Timer = { ClockEpoch = function() return time / 1000 end,
            WaitForRealtime = function(ms, callback) timers[#timers + 1] = { at = time + ms, run = callback } end },
        Net = { CreateChannel = function(module, name)
            assert(module == '41d551b8-e0c1-4c12-8a29-1be03b5f9054' and name == 'HarnessInterruptDecision')
            return { SetHandler = function(_, callback) handler = callback end,
                SendToServer = function(_, message) sent[#sent + 1] = message end }
        end },
        UI = { GetRoot = function() return nil end, Defer = function(callback) deferred[#deferred + 1] = callback end },
        Json = { Stringify = function(value) return value.report.phase end },
        Entity = { GetAllEntitiesWithComponent = function(name)
            assert(name == 'ClientInterruptPlayerDecision')
            return { { ClientInterruptPlayerDecision = { Decisions = { handle = 2 } } } }
        end },
        IO = { SaveFile = function(path, value) saved[#saved + 1] = { path, value }; return true end },
    }
    dofile(ROOT .. 'Client/InterruptDecisionDriver.lua').Install({
        TypeName = function(object) return type(object) == 'table' and object.Type or nil end,
        Widgets = function() assert(insideUi, 'Noesis read outside the UI update'); return options.closed and {} or { widget } end,
        Authorize = function() return authorized end,
    })
    local function drain()
        local current = deferred; deferred = {}
        insideUi = true; for _, callback in ipairs(current) do callback() end; insideUi = false
    end
    local function tick(times)
        for _ = 1, times or 1 do
            time = time + 100
            local current = timers; timers = {}
            for _, timer in ipairs(current) do if timer.at <= time then timer.run() else timers[#timers + 1] = timer end end
            drain()
        end
    end
    local function request(overrides)
        local value = { runId = 'run', scenarioId = 'example.scenario', stepId = 'window', sequence = 1, slot = 'primary',
            interruptId = SPELL, observerUuid = OBSERVER, targetUuid = TARGET, decision = 'Use', deadline = 9000 }
        for key, item in pairs(overrides or {}) do value[key] = item or nil end
        handler(value); drain()
    end
    return { drop = drop, add = add, tick = tick, request = request, sent = sent, calls = calls, saved = saved, events = events,
        revoke = function() authorized = false end }
end

test('accepts with the reaction button and its own parameter once the popup has settled', function()
    local s = setup(); s.add(); s.request(); s.tick(1); assert(#s.calls == 0, 'answered an unsettled popup')
    s.tick(1); assert(#s.calls == 1 and s.calls[1][1] == 'react' and s.calls[1][2][1].Interrupt.PrototypeId == SPELL)
    s.tick(1); assert(#s.sent == 1 and s.sent[1].status == 'answered' and s.sent[1].report.popupClosed)
    s.tick(60); assert(#s.calls == 1 and #s.sent == 1)
end)

test('uses the popup Accept button once when the reaction alone does not close it', function()
    local s = setup({ needsAccept = true }); local event = s.add(); s.request(); s.tick(20)
    assert(#s.calls == 2 and s.calls[2][1] == 'accept' and s.calls[2][2] == event and s.sent[1].status == 'answered')
end)

test('declines with the event and never touches the reaction button', function()
    local s = setup(); local event = s.add(); s.request({ decision = 'Ignore' }); s.tick(4)
    assert(#s.calls == 1 and s.calls[1][1] == 'decline' and s.calls[1][2] == event and s.sent[1].status == 'answered')
end)

test('writes the evidence before the native command runs', function()
    local s = setup(); s.add(); s.request(); s.tick(2)
    assert(s.saved[1][2] == 'executing-InterruptReactCommand' and s.saved[1][1]:find('interrupt%-decision%-window%-primary'))
end)

test('leaves other observers, interrupts and targets alone and reports the popup it saw', function()
    local s = setup(); s.add(OTHER); s.add(nil, OTHER); s.add(nil, nil, 'Interrupt_Other'); s.request(); s.tick(90)
    assert(#s.calls == 0 and #s.sent == 1 and s.sent[1].status == 'error' and s.sent[1].error == 'reaction-popup-not-answered')
    assert(#s.sent[1].report.events == 3 and s.sent[1].report.events[3].options[1].interrupt == 'Interrupt_Other')
end)

test('two matching events are ambiguous', function()
    local s = setup(); s.add(); s.add(); s.request(); s.tick(3)
    assert(#s.calls == 0 and s.sent[1].status == 'error' and s.sent[1].error:find('ambiguous'))
end)

test('a cleanup decline takes any window of that observer and interrupt, one event at a time', function()
    local s = setup(); s.add(OTHER); s.add(nil, nil, 'Interrupt_Other'); local first = s.add(); s.add(nil, OTHER)
    s.request({ slot = 'cleanup-1', decision = 'Ignore', targetUuid = false }); s.tick(3)
    assert(#s.calls == 1 and s.calls[1][1] == 'decline' and s.calls[1][2] == first and #s.events == 3)
    s.tick(40); assert(#s.calls == 1 and #s.sent == 1 and s.sent[1].status == 'answered' and s.sent[1].slot == 'cleanup-1')
    s.request({ slot = 'cleanup-2', decision = 'Ignore', targetUuid = false, interruptId = 'Interrupt_Other' }); s.tick(5)
    assert(#s.calls == 2 and #s.events == 2 and s.sent[2].report.popupClosed)
    for _, bad in ipairs({ { slot = 'cleanup-3', decision = 'Use' }, { slot = 'cleanup-x', decision = 'Ignore' },
        { slot = 'primary', decision = 'Ignore', targetUuid = false } }) do s.request(bad) end
    s.tick(5); assert(#s.calls == 2 and #s.sent == 2)
end)

test('a button whose parameter SE cannot read waits for a person to press it', function()
    local s = setup({ unreadable = true }); local event = s.add(); s.request(); s.tick(40)
    assert(#s.calls == 0 and #s.sent == 0 and s.saved[1][2] == 'awaiting-player' and #s.saved == 1)
    s.drop(event); s.tick(2); assert(#s.sent == 0, 'one closed reading is not a pressed button')
    s.tick(1)
    local reply = s.sent[1]
    assert(reply.status == 'answered' and reply.report.pressedByPlayer and reply.report.popupClosed)
    assert(reply.report.reaction.decision == 'Undecided' and reply.report.reaction.clientAfter[1].decision == '2' and #s.calls == 0)
end)

test('a button nobody pressed is reported before the server gives up', function()
    local s = setup({ unreadable = true }); s.add(); s.request(); s.tick(74); assert(#s.sent == 0)
    s.tick(1); assert(#s.calls == 0 and s.sent[1].status == 'error' and s.sent[1].error == 'reaction-button-needs-a-person')
    s.tick(20); assert(#s.sent == 1)
end)

test('a disabled command is never forced', function()
    local s = setup({ disabled = 'react' }); s.add(); s.request(); s.tick(90)
    assert(#s.calls == 0 and s.sent[1].status == 'error' and s.sent[1].report.lastCommand.blocked == 'disabled')
end)

test('a stuck popup is answered once and reported as still open', function()
    local s = setup({ stuck = true }); s.add(); s.request({ decision = 'Ignore' }); s.tick(60)
    assert(#s.calls == 1 and #s.sent == 1 and s.sent[1].report.popupClosed == false)
end)

test('rejects malformed, repeated and unauthorized requests', function()
    local s = setup(); s.add()
    for _, bad in ipairs({ { interruptId = 'Passive_Test' }, { decision = 'Ask' }, { slot = 'secondary' },
        { observerUuid = 'x' }, { sequence = 2 }, { stepId = '../x' } }) do s.request(bad) end
    s.tick(5); assert(#s.calls == 0 and #s.sent == 0)
    s.request(); s.request(); s.tick(10); assert(#s.calls == 1 and #s.sent == 1)
    s = setup(); s.add(); s.request(); s.revoke(); s.tick(10); assert(#s.calls == 0)
end)

print('interrupt decision driver: ' .. count .. ' tests passed')
