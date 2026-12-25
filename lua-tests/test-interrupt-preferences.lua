-- The stored reaction preferences of a fixture-owned actor (Server/InterruptPreferences.lua).
local CORE = 'mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/Server/InterruptPreferences.lua'
local count = 0
local function case(name, fn)
    local ok, err = pcall(fn)
    if not ok then error(name .. ': ' .. tostring(err), 0) end
    count = count + 1
end
-- options.Replicate: false makes Replicate throw, as on a component SE cannot replicate.
local function world(value, options)
    options = options or {}
    local w = { Preferences = { Interrupt_EX_Test = value }, Defers = {}, Replicated = {}, Now = 0, Timers = {}, Printed = {} }
    w.Data = { h1 = { InterruptData = { Interrupt = 'Interrupt_EX_Test' } }, h2 = { InterruptData = { Interrupt = 'Interrupt_Other' } } }
    w.Actor = { InterruptPreferences = { Preferences = w.Preferences }, InterruptContainer = { Interrupts = { 'h1', 'h2' } } }
    function w.Actor:Replicate(component)
        if options.Replicate == false then error('component cannot be replicated') end
        w.Replicated[#w.Replicated + 1] = { Component = component, Value = w.Preferences.Interrupt_EX_Test }
    end
    _G.Osi = { Exists = function() return 1 end, GetHostCharacter = function() return 'host' end }
    function w.Pass(ms)
        local stop = w.Now + ms
        while w.Timers[1] and w.Timers[1].At <= stop do local row = table.remove(w.Timers, 1); w.Now = row.At; row.Fn() end
        w.Now = stop
    end
    _G.Ext = { Timer = { MonotonicTime = function() return w.Now end, WaitFor = function(ms, fn)
            assert(#w.Timers == 0, 'one poll for every actor'); w.Timers[1] = { At = w.Now + ms, Fn = fn } end },
        Utils = { Print = function(text) w.Printed[#w.Printed + 1] = text end }, Entity = { Get = function(id) return w.Data[id] or w.Actor end },
        -- The second interrupt of the actor asks only where a case says so.
        Stats = { Get = function(id) return { InterruptDefaultValue = id == 'Interrupt_Other' and not w.OtherAsks and { 'Enabled' } or options.Default or { 'Ask', 'Enabled' } } end },
        System = { ServerInterruptManagement = options.Management or { IsAsk = { h1 = false }, IsEnabled = { h1 = true } } } }
    _G.Mods = { BG3InGameHarness = { EntityIdentity = { Canonical = function(v) return v end } } }
    w.Context = { Defer = function(_, fn) w.Defers[#w.Defers + 1] = fn end }
    w.Helper = dofile(CORE)
    w.Helper.OwnInterruptPattern = '^Interrupt_EX_'
    return w
end
case('sets real owned interrupt preference and restores prior Ask', function()
    local w = world(3)
    local value, report = w.Helper.Automatic(w.Context, 'owned', 'Interrupt_EX_Test', function(v) return v == 'owned' end)
    assert(value == 2 and w.Preferences.Interrupt_EX_Test == 2)
    assert(report.Before == 3 and report.After == 2 and report.Replicated == true and report.ReplicateError == nil)
    w.Defers[1](); assert(w.Preferences.Interrupt_EX_Test == 3)
end)
case('a prompted reaction stays enabled, because Ask alone switches it off', function()
    local w = world(2)
    local value, report = w.Helper.Prompted(w.Context, 'owned', 'Interrupt_EX_Test', function() return true end)
    assert(value == 3 and w.Helper.PROMPT == 3 and w.Preferences.Interrupt_EX_Test == 3 and report.Before == 2)
    w.Defers[1](); assert(w.Preferences.Interrupt_EX_Test == 2)
end)
case('replicates the written value and then the restored one', function()
    local w = world(3)
    w.Helper.Automatic(w.Context, 'owned', 'Interrupt_EX_Test', function() return true end)
    assert(#w.Replicated == 1 and w.Replicated[1].Component == 'InterruptPreferences' and w.Replicated[1].Value == 2)
    w.Defers[1](); assert(#w.Replicated == 2 and w.Replicated[2].Value == 3)
end)
case('reports a replication failure as evidence without failing the write', function()
    local w = world(3, { Replicate = false })
    local value, report = w.Helper.Automatic(w.Context, 'owned', 'Interrupt_EX_Test', function() return true end)
    assert(value == 2 and report.Replicated == false and report.ReplicateError:find('cannot be replicated', 1, true))
end)
case('restores absent preference', function()
    local w = world(nil)
    local _, report = w.Helper.Automatic(w.Context, 'owned', 'Interrupt_EX_Test', function() return true end)
    assert(report.Before == nil)
    w.Defers[1](); assert(w.Preferences.Interrupt_EX_Test == nil)
end)
for _, actor in ipairs({ 'host', 'foreign' }) do
    case('refuses ' .. actor, function()
        local w = world(3)
        assert(not pcall(w.Helper.Automatic, w.Context, actor, 'Interrupt_EX_Test', function(v) return v ~= 'foreign' end))
        assert(w.Preferences.Interrupt_EX_Test == 3 and #w.Defers == 0)
    end)
end
-- After the Force Turn Based turn of an owned member GetHostCharacter names it. The harness knows whom its fixtures made, whichever helper writes.
case('writes for an owned member that the player controls, never for the avatar of the save', function()
    for _, helper in ipairs({ 'Automatic', 'Prompted' }) do
        local w = world(1)
        w.Context.OwnsActor = function(_, id) return id == 'member' end
        Osi.GetHostCharacter = function() return 'member' end
        w.Helper[helper](w.Context, 'member', 'Interrupt_EX_Test', function() return true end)
        assert(w.Preferences.Interrupt_EX_Test ~= 1, helper)
        w = world(1)
        w.Context.OwnsActor = function(_, id) return id == 'member' end
        assert(not pcall(w.Helper[helper], w.Context, 'host', 'Interrupt_EX_Test', function() return true end))
        assert(w.Preferences.Interrupt_EX_Test == 1, helper)
    end
end)
-- Two reactions may answer the same hit, and one of them may hand its roll to another reaction
-- that BG3 has to keep taking by itself.
case('an automatic reaction turns the ones that would ask off and restores them', function()
    local w = world(3)
    local function interrupt(handle, id, value)
        w.Data[handle] = { InterruptData = { Interrupt = id } }
        table.insert(w.Actor.InterruptContainer.Interrupts, handle)
        w.Preferences[id] = value
    end
    interrupt('h3', 'Interrupt_EX_Asks', 3)
    interrupt('h4', 'Interrupt_EX_Alone', 2)
    interrupt('h5', 'Interrupt_EX_DefaultAsks', nil)
    interrupt('h6', 'Interrupt_EX_DefaultOff', nil)
    w.Preferences.Interrupt_Other = 3
    interrupt('h7', 'Interrupt_EX_AlsoAlone', 3)
    Ext.Stats = { Get = function(id) return { InterruptDefaultValue = id:find('DefaultAsks') and { 'Ask', 'Enabled' } or { 'Ask' } } end }
    local value, report = w.Helper.Automatic(w.Context, 'owned', 'Interrupt_EX_Test', function() return true end)
    assert(value == 2 and w.Preferences.Interrupt_EX_Test == 2 and w.Preferences.Interrupt_EX_Alone == 2)
    assert(w.Preferences.Interrupt_EX_Asks == 1 and w.Preferences.Interrupt_EX_DefaultAsks == 1)
    assert(w.Preferences.Interrupt_EX_DefaultOff == nil and w.Preferences.Interrupt_Other == 1, 'a reaction outside the pattern asks as well')
    assert(table.concat(report.Silenced, ',') == 'Interrupt_EX_AlsoAlone,Interrupt_EX_Asks,Interrupt_EX_DefaultAsks,Interrupt_Other')
    -- Two automatic ones written together keep each other, and switching one off touches no other.
    local both = w.Helper.Write(w.Context, 'owned', { Interrupt_EX_Test = 2, Interrupt_EX_AlsoAlone = 2 }, function() return true end)
    assert(#both.Silenced == 0 and w.Preferences.Interrupt_EX_AlsoAlone == 2)
    w.Preferences.Interrupt_EX_Asks = 3
    assert(#w.Helper.Write(w.Context, 'owned', { Interrupt_EX_AlsoAlone = 1 }, function() return true end).Silenced == 0 and w.Preferences.Interrupt_EX_Asks == 3)
    w.Preferences.Interrupt_EX_Asks = 1
    for index = #w.Defers, 1, -1 do w.Defers[index]() end
    assert(w.Preferences.Interrupt_EX_Test == 3 and w.Preferences.Interrupt_EX_Asks == 3
        and w.Preferences.Interrupt_EX_DefaultAsks == nil and w.Preferences.Interrupt_Other == 3)
end)
-- A created avatar is the host, and nobody is there to answer what BG3 and other mods ask it.
case('silences every reaction that would ask, also of the host, and restores them', function()
    local w = world(3)
    local function interrupt(handle, id, value)
        w.Data[handle] = { InterruptData = { Interrupt = id } }
        table.insert(w.Actor.InterruptContainer.Interrupts, handle)
        w.Preferences[id] = value
    end
    interrupt('h3', 'Interrupt_EX_Alone', 2)
    interrupt('h4', 'Interrupt_EX_Measured', 3)
    interrupt('h5', 'Interrupt_Another_Late', nil)
    w.OtherAsks = true
    local own = function(id) return id == 'host' end
    assert(not pcall(w.Helper.Silence, w.Context, 'host', own))
    local report = w.Helper.Silence(w.Context, 'host', own, { Avatar = true }, { Interrupt_EX_Measured = true })
    assert(table.concat(report.Silenced, ',') == 'Interrupt_Another_Late,Interrupt_EX_Test,Interrupt_Other')
    for _, id in ipairs(report.Silenced) do assert(w.Preferences[id] == 1, id) end
    assert(w.Preferences.Interrupt_EX_Alone == 2 and w.Preferences.Interrupt_EX_Measured == 3)
    -- BG3 stores the default of the late one over it, and the guard writes again.
    w.Preferences.Interrupt_Another_Late = 3
    w.Pass(200)
    assert(w.Preferences.Interrupt_Another_Late == 1)
    for index = #w.Defers, 1, -1 do w.Defers[index]() end
    assert(w.Preferences.Interrupt_EX_Test == 3 and w.Preferences.Interrupt_Other == nil and w.Preferences.Interrupt_Another_Late == nil)
end)
case('takes the interrupt of any mod until a suite narrows the pattern', function()
    local w = world(3)
    w.Helper = dofile(CORE)
    for _, id in ipairs({ 'Interrupt_EX_Test', 'Interrupt_Other' }) do assert(w.Helper.Owned(id), id) end
    for _, id in ipairs({ 'Target_Other', 'Interrupt_', 'Interrupt_Other;' }) do assert(not w.Helper.Owned(id), id) end
    assert(w.Helper.Automatic(w.Context, 'owned', 'Interrupt_Other', function() return true end) == 2)
end)
case('refuses non-owned interrupt IDs', function()
    local w = world(3)
    assert(not pcall(w.Helper.Automatic, w.Context, 'owned', 'Interrupt_OtherMod', function() return true end))
    assert(w.Preferences.Interrupt_EX_Test == 3)
end)
case('refuses an actor without the native component', function()
    local w = world(3)
    w.Actor.InterruptPreferences = nil
    assert(not pcall(w.Helper.Automatic, w.Context, 'owned', 'Interrupt_EX_Test', function() return true end))
    assert(#w.Defers == 0)
end)
case('snapshot reads the preference, registrations and management maps of that interrupt only', function()
    local w = world(3)
    local snapshot = w.Helper.Snapshot('owned', 'Interrupt_EX_Test')
    assert(snapshot.Component == true and snapshot.Preference == 3 and snapshot.Registered == 1)
    assert(#snapshot.Management == 1 and snapshot.Management[1].IsAsk == false and snapshot.Management[1].IsEnabled == true)
end)
case('snapshot records an unavailable management system instead of failing', function()
    local w = world(3)
    Ext.System.ServerInterruptManagement = nil
    local snapshot = w.Helper.Snapshot('owned', 'Interrupt_EX_Test')
    assert(snapshot.Management == 'unavailable' and snapshot.Registered == 1)
end)
case('snapshot bounds the interrupt container', function()
    local w = world(3)
    local many = {}
    for i = 1, 1024 do many[i] = 'h2' end
    w.Actor.InterruptContainer.Interrupts = many
    assert(pcall(w.Helper.Snapshot, 'owned', 'Interrupt_EX_Test'))
    many[1025] = 'h2'
    assert(not pcall(w.Helper.Snapshot, 'owned', 'Interrupt_EX_Test'))
end)
-- SE hands out InterruptInteractionTypes bitfields. Every value the
-- route returns or records is the numeric mask, comparable with ENABLED.
case('reads native bitfields as numeric masks in the report, snapshot and restore', function()
    local w = world(nil)
    local Bitfields = dofile('lua-tests/fixtures/interrupt-preferences-double.lua')
    local map, store = Bitfields.Map({ Interrupt_EX_Test = 3 })
    w.Actor.InterruptPreferences.Preferences = map
    local before = w.Helper.Snapshot('owned', 'Interrupt_EX_Test')
    assert(before.Preference == 3 and before.PreferenceText == 'InterruptInteractionTypes(Ask,Enabled)' and before.PreferenceError == nil)
    local value, report = w.Helper.Automatic(w.Context, 'owned', 'Interrupt_EX_Test', function() return true end)
    assert(math.type(value) == 'integer' and value == w.Helper.ENABLED and store.Interrupt_EX_Test == 2)
    assert(report.Before == 3 and report.After == w.Helper.ENABLED and report.Replicated == true)
    local after = w.Helper.Snapshot('owned', 'Interrupt_EX_Test')
    assert(after.Preference == w.Helper.ENABLED and after.PreferenceText == 'InterruptInteractionTypes(Enabled)')
    w.Defers[1](); assert(store.Interrupt_EX_Test == 3)
end)
-- BG3 stores the default of an interrupt after it registers it, over what a script wrote
-- meanwhile.
case('a late default does not undo a preference written before it', function()
    local w = world(nil)
    w.Helper.Automatic(w.Context, 'owned', 'Interrupt_EX_Test', function() return true end)
    w.Pass(300); assert(w.Preferences.Interrupt_EX_Test == 2 and #w.Printed == 0)
    w.Preferences.Interrupt_EX_Test = 3
    w.Pass(100)
    assert(w.Preferences.Interrupt_EX_Test == 2 and #w.Replicated == 2 and w.Replicated[2].Value == 2 and #w.Printed == 1)
    assert(w.Printed[1]:find('Interrupt_EX_Test=2, stored first over the choice, 400 ms after it', 1, true), w.Printed[1])
    -- It may come again, and is put back again.
    w.Preferences.Interrupt_EX_Test = 3
    w.Pass(100); assert(w.Preferences.Interrupt_EX_Test == 2 and #w.Printed == 2)
    w.Pass(10000); assert(#w.Timers == 0, 'the guard ends by itself')
    w.Preferences.Interrupt_EX_Test = 3
    w.Pass(5000); assert(w.Preferences.Interrupt_EX_Test == 3)
    w.Defers[1](); assert(w.Preferences.Interrupt_EX_Test == nil)
end)
case('a default stored again does not undo a preference written over the first one', function()
    local w = world(3)
    w.Helper.Automatic(w.Context, 'owned', 'Interrupt_EX_Test', function() return true end)
    w.Pass(350); w.Preferences.Interrupt_EX_Test = 3; w.Pass(100)
    assert(w.Preferences.Interrupt_EX_Test == 2 and #w.Printed == 1)
    assert(w.Printed[1]:find('Interrupt_EX_Test=2, stored again over the choice, 400 ms after it', 1, true), w.Printed[1])
    -- A new choice starts a new guard, and the guard follows it.
    w.Pass(9000)
    w.Helper.Write(w.Context, 'owned', { Interrupt_EX_Test = 1 }, function() return true end)
    w.Pass(5000); w.Preferences.Interrupt_EX_Test = 3; w.Pass(100)
    assert(w.Preferences.Interrupt_EX_Test == 1 and #w.Printed == 2)
    for index = #w.Defers, 1, -1 do w.Defers[index]() end
    assert(w.Preferences.Interrupt_EX_Test == 3)
    w.Pass(200); assert(w.Preferences.Interrupt_EX_Test == 3 and #w.Timers == 0 and #w.Printed == 2)
end)
case('the guard keeps the last choice, also one a scenario wrote by itself', function()
    local w = world(nil)
    w.Helper.Automatic(w.Context, 'owned', 'Interrupt_EX_Test', function() return true end)
    w.Preferences.Interrupt_EX_Test = 1
    w.Pass(100); w.Preferences.Interrupt_EX_Test = 3; w.Pass(100)
    assert(w.Preferences.Interrupt_EX_Test == 1)
    w = world(nil)
    w.Helper.Automatic(w.Context, 'owned', 'Interrupt_EX_Test', function() return true end)
    w.Helper.Prompted(w.Context, 'owned', 'Interrupt_EX_Test', function() return true end)
    w.Pass(200); assert(w.Preferences.Interrupt_EX_Test == 3 and #w.Printed == 0)
    for index = #w.Defers, 1, -1 do w.Defers[index]() end
    assert(w.Preferences.Interrupt_EX_Test == nil)
end)
-- An interrupt that ships Ask alone is stored as 1, which is no choice of the scenario either.
case('a late default of Ask alone does not switch off a reaction', function()
    for _, wanted in ipairs({ 'Automatic', 'Prompted' }) do
        local w = world(nil, { Default = { 'Ask' } })
        local value = w.Helper[wanted](w.Context, 'owned', 'Interrupt_EX_Test', function() return true end)
        w.Pass(200); w.Preferences.Interrupt_EX_Test = 1; w.Pass(100)
        assert(w.Preferences.Interrupt_EX_Test == value and #w.Printed == 1, wanted)
        w.Preferences.Interrupt_EX_Test = 1; w.Pass(100)
        assert(w.Preferences.Interrupt_EX_Test == value and #w.Printed == 2, wanted)
    end
end)
case('the guard ends by itself and with the run', function()
    local w = world(nil)
    w.Helper.Automatic(w.Context, 'owned', 'Interrupt_EX_Test', function() return true end)
    w.Pass(10100); assert(#w.Timers == 0)
    w = world(nil)
    w.Helper.Automatic(w.Context, 'owned', 'Interrupt_EX_Test', function() return true end)
    w.Defers[1](); w.Preferences.Interrupt_EX_Test = 3
    w.Pass(200); assert(w.Preferences.Interrupt_EX_Test == 3 and #w.Timers == 0)
end)
case('writes, reads and restores several entries of one actor at once', function()
    local w = world(3)
    local report = w.Helper.Write(w.Context, 'owned', { Interrupt_EX_Test = 1, Interrupt_EX_Second = 2 }, function() return true end)
    assert(#w.Defers == 1 and #w.Replicated == 1 and report.Before.Interrupt_EX_Test == 3 and report.Before.Interrupt_EX_Second == nil)
    local names = { 'Interrupt_EX_Test', 'Interrupt_EX_Second', 'Interrupt_EX_Third' }
    local masks = w.Helper.Masks('owned', names)
    assert(masks.Interrupt_EX_Test == 1 and masks.Interrupt_EX_Second == 2 and masks.Interrupt_EX_Third == nil)
    w.Defers[1]()
    masks = w.Helper.Masks('owned', names)
    assert(masks.Interrupt_EX_Test == 3 and masks.Interrupt_EX_Second == nil)
    assert(not pcall(w.Helper.Write, w.Context, 'owned', { Interrupt_EX_Test = 1, Interrupt_Other = 1 }, function() return true end))
    assert(w.Preferences.Interrupt_EX_Test == 3 and #w.Defers == 1)
end)
-- Counterspell is outside OwnInterruptPattern here, and its default arrives as late.
case('the native scope takes the interrupts of BG3 on an owned actor and guards them too', function()
    local w = world(3)
    local own = function(id) return id == 'owned' end
    assert(not pcall(w.Helper.Write, w.Context, 'owned', { Interrupt_Counterspell = 1 }, own))
    assert(not pcall(w.Helper.Write, w.Context, 'host', { Interrupt_Counterspell = 1 }, function() return true end, { Native = true }))
    assert(not pcall(w.Helper.Write, w.Context, 'foreign', { Interrupt_Counterspell = 1 }, own, { Native = true }))
    assert(not pcall(w.Helper.Write, w.Context, 'owned', { Counterspell = 1 }, own, { Native = true }))
    assert(#w.Defers == 0 and w.Preferences.Interrupt_Counterspell == nil)
    w.Helper.Write(w.Context, 'owned', { Interrupt_Counterspell = 1 }, own, { Native = true })
    w.Pass(200); w.Preferences.Interrupt_Counterspell = 3; w.Pass(100)
    assert(w.Preferences.Interrupt_Counterspell == 1)
    w.Defers[1](); assert(w.Preferences.Interrupt_Counterspell == nil)
end)
case('a member the fixture made stays writable while the player controls it', function()
    local w = world(3)
    local made = function(id) return id == 'host' end
    assert(not pcall(w.Helper.Write, w.Context, 'host', { Interrupt_EX_Test = 1 }, made))
    assert(not pcall(w.Helper.Write, w.Context, 'host', { Interrupt_EX_Test = 1 }, function() return false end, { Created = true }))
    w.Helper.Write(w.Context, 'host', { Interrupt_EX_Test = 1 }, made, { Created = true })
    assert(w.Preferences.Interrupt_EX_Test == 1)
end)
case('the avatar scope takes the host of a discarded campaign, but no foreign interrupt', function()
    local w = world(nil)
    local any = function() return true end
    assert(not pcall(w.Helper.Write, w.Context, 'host', { Interrupt_Counterspell = 1 }, any, { Avatar = true }) and #w.Defers == 0)
    w.Helper.Write(w.Context, 'host', { Interrupt_EX_Test = 1 }, any, { Avatar = true })
    w.Pass(100); w.Preferences.Interrupt_EX_Test = 3; w.Pass(100)
    assert(w.Preferences.Interrupt_EX_Test == 1)
end)
case('names an absent preference and absent management entries instead of dropping them', function()
    local w = world(nil, { Management = { IsAsk = {}, IsEnabled = {} } })
    local snapshot = w.Helper.Snapshot('owned', 'Interrupt_EX_Test')
    assert(snapshot.Preference == nil and snapshot.PreferenceText == 'absent')
    assert(snapshot.Management[1].IsAsk == 'absent' and snapshot.Management[1].IsEnabled == 'absent')
end)
print('Shared interrupt preferences: ' .. count .. ' cases passed')
