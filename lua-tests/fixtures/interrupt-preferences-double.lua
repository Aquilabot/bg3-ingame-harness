-- The native InterruptPreferences.Preferences map as SE 32 exposes it: each read
-- returns an InterruptInteractionTypes bitfield, never a number. tostring gives
-- "InterruptInteractionTypes(Ask,Enabled)" and __Value the numeric mask. Writes accept a number or a bitfield, as SE assignment does.
-- SE's own Lua also lets a bitfield compare equal to a number; plain Lua cannot,
-- so this double is stricter: code must read __Value before comparing.
local Double = {}
local LABELS = { { 1, 'Ask' }, { 2, 'Enabled' } }

function Double.Bitfield(value)
    assert(math.type(value) == 'integer' and value >= 0 and value <= 3, 'InterruptInteractionTypes mask out of range')
    local labels = {}
    for _, row in ipairs(LABELS) do if value & row[1] ~= 0 then labels[#labels + 1] = row[2] end end
    return setmetatable({}, {
        __index = function(_, key)
            if key == '__Value' then return value end
            if key == '__Labels' then return { table.unpack(labels) } end
            if key == '__EnumName' then return 'InterruptInteractionTypes' end
        end,
        __newindex = function() error('bitfields are passed by value') end,
        __tostring = function() return 'InterruptInteractionTypes(' .. table.concat(labels, ',') .. ')' end,
    })
end

function Double.IsBitfield(value)
    return type(value) == 'table' and getmetatable(value) ~= nil and math.type(value.__Value) == 'integer'
end

local function number(value)
    if value == nil or math.type(value) == 'integer' then return value end
    if Double.IsBitfield(value) then return value.__Value end
    error('unsupported InterruptInteractionTypes assignment: ' .. tostring(value))
end

-- initial: { [interrupt] = mask }. The returned map stores masks and hands out bitfields.
function Double.Map(initial)
    local store = {}
    for key, value in pairs(initial or {}) do store[key] = number(value) end
    return setmetatable({}, {
        __index = function(_, key) local value = store[key]; return value ~= nil and Double.Bitfield(value) or nil end,
        __newindex = function(_, key, value) store[key] = number(value) end,
    }), store
end

-- BG3 registers an interrupt first and stores its default, Ask and Enabled, some time later,
-- over whatever a script wrote meanwhile. Call it
-- whenever the interrupt is seen registered: the default of each store arrives only once.
Double.LATE_MS = 400
local stored = setmetatable({}, { __mode = 'k' })
function Double.Late(store, interrupt, schedule)
    stored[store] = stored[store] or {}
    if stored[store][interrupt] then return end
    stored[store][interrupt] = true
    schedule(Double.LATE_MS, function() store[interrupt] = 3 end)
end

return Double
