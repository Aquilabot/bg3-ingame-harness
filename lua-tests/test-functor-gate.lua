-- FunctorGate with the events of Script Extender doubled: what a judge changes before BG3 runs a list
-- of functors is undone after it, also when executions nest.
local LUA = 'mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/Server/'
Ext = { Entity = { HandleToUuid = function(value) return 'uuid-' .. value end } }
local Gate = dofile(LUA .. 'FunctorGate.lua')
local count = 0
local function test(name, run)
    local ok, failure = xpcall(run, debug.traceback)
    if not ok then error(name .. ': ' .. tostring(failure), 0) end
    count = count + 1
end

-- A native list: read by index, with a length, and an error for whoever walks it with pairs(). A text
-- written to HitPoints becomes an expression.
local function native(rows)
    return setmetatable({}, { __len = function() return #rows end, __pairs = function() error('pairs() over a native list') end,
        __index = function(_, index)
            local row = rows[index]
            return row and setmetatable({}, { __index = row, __newindex = function(_, key, value)
                row[key] = key == 'HitPoints' and { Code = value } or value
            end })
        end })
end
local function heal(code) return { TypeId = 'FunctorId(RegainHitPoints)', PropertyContext = 512, HitPoints = { Code = code } } end
local function event(rows, params)
    params = params or { Source = 'x' }
    params.Type, params.PropertyContext = params.Type or 'FunctorContextType(Source)', params.PropertyContext or 512
    return { Functor = { FunctorList = native(rows) }, Params = params }
end
local HEAL = { RegainHitPoints = true }

test('half of an amount rounds down and never becomes a negative or empty heal', function()
    assert(Gate.Half('25') == '12' and Gate.Half('2') == '1' and Gate.Half('1') == nil and Gate.Half('0') == nil)
    assert(Gate.Half('1d8+WisdomModifier') == '(1d8+WisdomModifier)/2')
end)
test('each execution names its own receiver and healer', function()
    local function sides(kind, functor, params)
        params.Type = 'FunctorContextType(' .. kind .. ')'
        return Gate.Sides(params, functor or {})
    end
    local function are(receiver, healer, r, h) assert(r == receiver and h == healer, tostring(r) .. ' from ' .. tostring(h)) end
    are('t', 'c', sides('AttackTarget', nil, { Caster = 'c', Target = 't' }))
    are('c', 'c', sides('AttackTarget', { Flags = { Self = true } }, { Caster = 'c', Target = 't' }))
    are('c', 't', sides('AttackTarget', { Flags = { Swap = true } }, { Caster = 'c', Target = 't' }))
    are('t', 's', sides('NearbyAttacked', nil, { Source = 's', Target = 't' }))
    are('b', 's', sides('Target', nil, { Source = 'b', StatusSource = 's' }))
    are('b', 'b', sides('Target', nil, { Source = 'b' }))
    assert(sides('Target', { Flags = { Self = true } }, { Source = 'b', StatusSource = 's' }) == nil)
    are('b', 'b', sides('Source', nil, { Source = 'b' }))
    are('c', 'c', sides('Equip', nil, { Caster = 'c' }))
    are('t', 'o', sides('Interrupt', { ObserverType = 'ObserverType(None)' }, { Observer = 'o', Source = 's', Target = 't' }))
    are('s', 'o', sides('Interrupt', { ObserverType = 'ObserverType(Source)' }, { Observer = 'o', Source = 's', Target = 't' }))
    assert(sides('AttackedInArea', nil, {}) == nil)
end)
test('a judge halves and skips single functors, and the list is as before afterwards', function()
    local rows = { heal('25'), heal('1'), { TypeId = 'FunctorId(Kill)', PropertyContext = 512 }, heal('7') }
    local gate = Gate.Create(HEAL, function() return 'half' end, error)
    gate.Execute(event(rows))
    assert(rows[1].HitPoints.Code == '12' and rows[1].PropertyContext == 512)
    -- Half of one is nothing, so BG3 skips it: a functor that heals 0 would still be a heal.
    assert(rows[2].HitPoints.Code == '1' and rows[2].PropertyContext == 0)
    assert(rows[3].PropertyContext == 512, 'a kind nobody asked for was judged')
    assert(rows[4].HitPoints.Code == '3')
    gate.After(event(rows))
    assert(rows[1].HitPoints.Code == '25' and rows[2].PropertyContext == 512 and rows[4].HitPoints.Code == '7')
end)
test('the judge hears who, what and from where, and never a functor of another context', function()
    local heard = {}
    local gate = Gate.Create({ ApplyStatus = true }, function(row) heard[#heard + 1] = row; return 'skip' end, error)
    local rows = { { TypeId = 'FunctorId(ApplyStatus)', PropertyContext = 2, StatusId = 'PRONE', StatsConditions = 'HasStatus()' },
        { TypeId = 'FunctorId(ApplyStatus)', PropertyContext = 4, StatusId = 'BURNING' } }
    gate.Execute(event(rows, { Type = 'FunctorContextType(Target)', PropertyContext = 2, Source = 'b', StatusSource = 's', StatusId = 'AURA' }))
    local row = heard[1]
    assert(#heard == 1 and row.Kind == 'ApplyStatus' and row.Status == 'PRONE' and row.Origin == 'AURA' and row.Conditional == true)
    assert(row.Receiver == 'b' and row.Healer == 's' and rows[1].PropertyContext == 0 and rows[2].PropertyContext == 4)
end)
test('nested executions are undone in reverse and a failing judge changes nothing', function()
    local rows, warnings, fail = { heal('10') }, {}, false
    local gate = Gate.Create(HEAL, function() if fail then error('judge') end; return 'half' end, function(text) warnings[#warnings + 1] = text end)
    gate.Execute(event(rows)); assert(rows[1].HitPoints.Code == '5')
    gate.Execute(event(rows)); assert(rows[1].HitPoints.Code == '2')
    fail = true; gate.Execute(event(rows)); assert(rows[1].HitPoints.Code == '2' and #warnings == 1)
    gate.After(event(rows)); assert(rows[1].HitPoints.Code == '2')
    gate.After(event(rows)); assert(rows[1].HitPoints.Code == '5')
    gate.After(event(rows)); assert(rows[1].HitPoints.Code == '10')
    gate.After(event(rows))
end)
test('an event is described with plain values, a side that cannot be read is left out', function()
    local rows = { heal('Level+2'), { TypeId = 'FunctorId(ApplyStatus)', PropertyContext = 512, StatusId = 'PRONE', Flags = { Self = true }, StatsConditions = '' }, heal('3') }
    local value = event(rows, { Source = 'x', Target = 'y', StatusId = 'AURA' })
    local row = Gate.Describe(value, nil, 2)
    assert(row.Type == 'Source' and row.Context == 512 and row.Origin == 'AURA' and row.Source == 'uuid-x' and row.Target == 'uuid-y')
    assert(row.Length == 3 and #row.Functors == 2 and row.Functors[1].Code == 'Level+2' and row.Functors[1].Self == false)
    assert(row.Functors[2].Kind == 'ApplyStatus' and row.Functors[2].Status == 'PRONE' and row.Functors[2].Self == true)
    row = Gate.Describe(value, function(side) if side == 'x' then error('gone') end; return side:upper() end)
    assert(row.Source == nil and row.Target == 'Y' and #row.Functors == 3)
    assert(Gate.Describe({}).Length == 0)
end)
print('Functor gate: ' .. count .. ' tests passed')
