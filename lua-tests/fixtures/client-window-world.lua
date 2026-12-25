-- The client of BG3 as the window drivers meet it: Noesis objects are only valid inside the UI
-- update, commands refuse a Lua boolean, and time only moves with tick(). The clock of SE counts whole
-- seconds, and the harness authorizes nothing from the deadline of a request on.
local ROOT = 'mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/'
local MODULE = '41d551b8-e0c1-4c12-8a29-1be03b5f9054'
local M = { ACTOR = '11111111-1111-4111-8111-111111111111', TARGET = '33333333-3333-4333-8333-333333333333',
    OTHER = '66666666-6666-4666-8666-666666666666' }

function M.Suite()
    local count = 0
    return function(name, body)
        if body == nil then print(count .. ' tests passed'); return end
        body(); count = count + 1; print('PASS ' .. name)
    end
end

function M.New(channelName, driver, options)
    options = options or {}
    local w = { Time = 1000, Sent = {}, Saved = {}, Calls = {}, Pages = {}, Authorized = true, OnTick = nil }
    local timers, deferred, insideUi, handler = {}, {}, false, nil
    -- The boxed booleans of the shared styles.
    local TRUE, FALSE = { Box = true }, { Box = false }
    w.True, w.False = TRUE, FALSE

    local kinds = setmetatable({}, { __mode = 'k' })
    -- An object whose properties can only be read inside the UI update.
    -- writable names the properties that a driver may set.
    function w.Object(kind, fields, writable)
        local object = setmetatable({}, { __index = function(_, name)
            assert(insideUi, 'Noesis read outside the UI update: ' .. tostring(name))
            local value = fields[name]
            if type(value) == 'function' and name:match('^[a-z]') == nil and not (name == 'Resource' or name == 'VisualChild' or name == 'CanExecute'
                or name == 'Execute' or name == 'TypeInfo' or name == 'GetProperty') then return value() end
            return value
        end, __newindex = function(_, name, value)
            assert(insideUi and writable and writable[name], 'Property ' .. tostring(name) .. ' is not written by a driver')
            fields[name] = value
        end,
            __tostring = function() return kind .. ' ' .. tostring(fields) end })
        kinds[object] = kind
        return object
    end
    function w.Command(name, effect, can)
        return w.Object('ls::Command', { CanExecute = function() return can == nil or can() end,
            Execute = function(_, parameter)
                assert(insideUi, 'Noesis command outside the UI update')
                assert(type(parameter) ~= 'boolean', 'a Lua boolean is no Noesis object')
                w.Calls[#w.Calls + 1] = { Name = name, Parameter = parameter }
                if effect then effect(parameter) end
            end })
    end
    function w.Visual(kind, fields, children, writable)
        children = children or {}
        fields.VisualChildrenCount = #children
        fields.VisualChild = function(_, index) return children[index] end
        fields.Resource = function(_, name) return name == 'TrueValue' and TRUE or name == 'FalseValue' and FALSE or nil end
        return w.Object(kind, fields, writable)
    end
    function w.Count(name) local n = 0; for _, call in ipairs(w.Calls) do if call.Name == name then n = n + 1 end end return n end

    local function drain()
        local current = deferred; deferred = {}
        insideUi = true; for _, callback in ipairs(current) do callback() end; insideUi = false
    end
    function w.Tick(times)
        for _ = 1, times or 1 do
            w.Time = w.Time + 100
            if w.OnTick then w.OnTick() end
            local current = timers; timers = {}
            for _, timer in ipairs(current) do if timer.At <= w.Time then timer.Run() else timers[#timers + 1] = timer end end
            drain()
        end
    end
    local function later(callback) deferred[#deferred + 1] = callback end
    w.Later = later
    local requires = {}
    ModuleUUID = MODULE
    Ext = {
        Require = function(path) requires[path] = requires[path] or dofile(ROOT .. path); return requires[path] end,
        Timer = { ClockEpoch = function() return w.Time // 1000 end,
            WaitForRealtime = function(ms, callback) timers[#timers + 1] = { At = w.Time + ms, Run = callback } end },
        Net = { CreateChannel = function(module, name)
            assert(module == MODULE and name == channelName)
            return { SetHandler = function(_, callback) handler = callback end,
                SendToServer = function(_, message) w.Sent[#w.Sent + 1] = message end }
        end },
        UI = { Defer = later },
        Json = { Stringify = function(value) return value end },
        Loca = { GetTranslatedString = function(handle, fallback) return (options.Texts or {})[handle] or fallback or '' end },
        IO = { SaveFile = function(path, value) w.Saved[#w.Saved + 1] = { Path = path, Value = value }; return true end },
    }
    w.Ui = {
        TypeName = function(object) return object ~= nil and kinds[object] or nil end,
        PageWidgets = function() assert(insideUi, 'Noesis read outside the UI update'); return w.Pages end,
        Authorize = function(request) return w.Authorized and w.Time // 1000 * 1000 < request.deadline end,
    }
    Ext.Require(driver).Install(w.Ui)
    function w.Request(fields)
        local request = { runId = 'run', scenarioId = 'example.scenario', stepId = 'step', sequence = 1, actorUuid = M.ACTOR, deadline = w.Time + 30000 }
        for name, value in pairs(fields or {}) do request[name] = value end
        handler(request); drain()
    end
    return w
end

return M
