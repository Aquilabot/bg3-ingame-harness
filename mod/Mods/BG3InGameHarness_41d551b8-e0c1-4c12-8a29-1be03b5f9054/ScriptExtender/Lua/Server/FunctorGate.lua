-- Changes what one execution of functors does before BG3 runs it.
-- Script Extender throws ExecuteFunctor right before the engine function, with the functors that
-- the engine then runs, and AfterExecuteFunctor right after it. BG3 reads the PropertyContext of each
-- functor there and skips one that shares no bit with the execution, and Script Extender parses a
-- string written to HitPoints into a new expression.
-- So a judge can make BG3 skip a functor or run it with half of its hit points, and nothing is left
-- changed: the functors belong to the Stats entry and serve every later execution.
-- * Both events run in the same call. Executions nest, so what was written is undone in reverse.
-- * A native object of an event expires with that event: a frame keeps the index and plain values,
--   and the later event reads the functor again.
-- * Lists are read by index: with Script Extender v33 pairs() over a native list closed the game.
local Gate = {}

local function label(value) return tostring(value):match('^[%w_]+%((.-)%)$') or tostring(value) end
Gate.Label = label
local function read(value, key)
    local ok, result = pcall(function() return value[key] end)
    if ok then return result end
    return nil
end
Gate.Read = read
local function number(value)
    if type(value) == 'number' then return value end
    return tonumber(read(value, '__Value')) or 0
end
local function flag(functor, name) return read(read(functor, 'Flags'), name) == true end

-- Who receives a functor and who causes it, as entity references of the event, or nil when BG3
-- does not run it for that side. TargetContext skips the functors that name SELF or SWAP: they run
-- on their own as a SourceContext.
function Gate.Sides(params, functor)
    local kind = label(read(params, 'Type'))
    local own, swap = flag(functor, 'Self'), flag(functor, 'Swap')
    local function side(name) return read(params, name) end
    if kind == 'AttackTarget' or kind == 'NearbyAttacked' or kind == 'NearbyAttacking' then
        local caster = side(kind == 'AttackTarget' and 'Caster' or 'Source')
        if own then return caster, caster elseif swap then return caster, side('Target') end
        return side('Target'), caster
    elseif kind == 'Target' then
        if own or swap then return nil end
        return side('Source'), side('StatusSource') or side('Source')
    elseif kind == 'Source' then return side('Source'), side('Source')
    elseif kind == 'Equip' or kind == 'Move' then
        if own then return side('Caster'), side('Caster') end
        return side('Target') or side('Caster'), side('Caster')
    elseif kind == 'Interrupt' then
        local observed = label(read(functor, 'ObserverType'))
        return side((observed == 'Observer' or observed == 'Source') and observed or 'Target'), side('Observer')
    end
    return nil
end

local function plain(value)
    if value == nil or type(value) == 'number' or type(value) == 'boolean' then return value end
    return tostring(value):sub(1, 120)
end

-- What an event of functors carries, as plain values that may be kept and written down: the kind of
-- execution, its sides and its first `limit` functors (6 by default). `name(entity)` turns a side into
-- a value of yours; without it a side is its UUID.
function Gate.Describe(event, name, limit)
    name = name or function(entity) return Ext.Entity.HandleToUuid(entity) end
    local params = read(event, 'Params')
    local row = { Type = label(read(params, 'Type')), Context = number(read(params, 'PropertyContext')),
        Origin = plain(read(params, 'StatusId')), Functors = {} }
    for _, side in ipairs({ 'Source', 'StatusSource', 'Caster', 'Target', 'Observer' }) do
        local entity = read(params, side)
        if entity ~= nil then
            local ok, value = pcall(name, entity)
            row[side] = ok and value or nil
        end
    end
    local list = read(read(event, 'Functor'), 'FunctorList')
    row.Length = list ~= nil and #list or 0
    for index = 1, math.min(row.Length, limit or 6) do
        local functor = list[index]
        row.Functors[index] = { Kind = label(read(functor, 'TypeId')), Context = number(read(functor, 'PropertyContext')),
            Code = plain(read(read(functor, 'HitPoints'), 'Code')), Status = plain(read(functor, 'StatusId')),
            Self = flag(functor, 'Self'), Conditions = plain(read(functor, 'StatsConditions')) }
    end
    return row
end

-- The expression that heals half, rounded down. A constant is halved here; the division of any
-- other is left to BG3, as in RegainHitPoints(MaxHP/2). nil when half of it is nothing.
function Gate.Half(code)
    local constant = tonumber(code)
    if constant then
        local half = constant // 2
        return half > 0 and string.format('%d', half) or nil
    end
    return '(' .. code .. ')/2'
end

-- judge(row) returns nil, 'skip' or 'half'. row: { Kind, Receiver, Healer (entity references),
-- Status (what an ApplyStatus applies), Origin (the status that runs the functor, or ''),
-- Conditional (the functor carries a condition that BG3 judges later) }.
-- kinds: the functor types to judge, as { [name] = true }.
function Gate.Create(kinds, judge, warn)
    local frames, gate = {}, {}
    local function open(event, frame)
        local list, params = event.Functor.FunctorList, event.Params
        local context, origin = number(read(params, 'PropertyContext')), read(params, 'StatusId')
        for index = 1, #list do
            local functor = list[index]
            local kind = label(functor.TypeId)
            local own = kinds[kind] and number(functor.PropertyContext) or 0
            if own & context ~= 0 then
                local receiver, healer = Gate.Sides(params, functor)
                local verdict = receiver ~= nil and judge({ Kind = kind, Receiver = receiver, Healer = healer,
                    Status = kind == 'ApplyStatus' and tostring(functor.StatusId) or nil, Origin = origin and tostring(origin) or '',
                    Conditional = (read(functor, 'StatsConditions') or '') ~= '' })
                if verdict then
                    local code = verdict == 'half' and tostring(functor.HitPoints.Code) or nil
                    local half = code and Gate.Half(code)
                    if half then
                        functor.HitPoints = half
                        frame[#frame + 1] = { Index = index, Code = code }
                    else
                        functor.PropertyContext = 0
                        frame[#frame + 1] = { Index = index, Context = own }
                    end
                end
            end
        end
    end
    function gate.Execute(event)
        local frame = {}
        frames[#frames + 1] = frame
        local ok, failure = pcall(open, event, frame)
        if not ok then warn('functors: ' .. tostring(failure)) end
    end
    function gate.After(event)
        local frame = table.remove(frames)
        if frame == nil or #frame == 0 then return end
        local ok, failure = pcall(function()
            local list = event.Functor.FunctorList
            for at = #frame, 1, -1 do
                local row = frame[at]
                if row.Code then list[row.Index].HitPoints = row.Code else list[row.Index].PropertyContext = row.Context end
            end
        end)
        if not ok then warn('functors kept a change: ' .. tostring(failure)) end
    end
    return gate
end

return Gate
