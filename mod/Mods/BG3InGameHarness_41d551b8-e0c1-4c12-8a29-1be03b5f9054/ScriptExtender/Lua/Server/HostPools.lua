-- The action resources a runtime scenario compares when it gives the host back. BG3 does not
-- return a resource to the shape it had: the key of a pool that nothing grants any more stays
-- with an empty list (the sorcery points of a host), a slot level that lost its boost
-- stays as a row of 0 of 0, and a sum of doubles leaves 0.09999999999999998 of 0.1.
-- None of the three is a difference. Any other one is, and Drift names it. What a scenario lends to
-- the host, pools included, is HostLoans.lua.
local Pools = {}
local TOLERANCE = 1e-3
local Identity = Mods.BG3InGameHarness.EntityIdentity
-- The rows of an actor in the shape of a CombatTurnClock snapshot.
function Pools.Read(actor)
    local result = {}
    for id, rows in pairs(Ext.Entity.Get(actor).ActionResources.Resources) do
        local values = {}
        for _, row in pairs(rows) do values[#values + 1] = { Level = row.Level, Amount = row.Amount, MaxAmount = row.MaxAmount } end
        table.sort(values, function(a, b) return a.Level < b.Level end)
        result[Identity.Canonical(id)] = values
    end
    return result
end
-- The first difference between two maps of rows, in words, or nil.
function Pools.Drift(now, base)
    local function rows(list)
        local result = {}
        for _, row in ipairs(list or {}) do
            if math.abs(row.Amount) > TOLERANCE or math.abs(row.MaxAmount) > TOLERANCE then result[row.Level] = row end
        end
        return result
    end
    local function text(row) return row and tostring(row.Amount) .. '/' .. tostring(row.MaxAmount) or 'none' end
    local ids = {}
    for id in pairs(now) do ids[id] = true end
    for id in pairs(base) do ids[id] = true end
    for id in pairs(ids) do
        local a, b, levels = rows(now[id]), rows(base[id]), {}
        for level in pairs(a) do levels[level] = true end
        for level in pairs(b) do levels[level] = true end
        for level in pairs(levels) do
            local x, y = a[level], b[level]
            if not x or not y or math.abs(x.Amount - y.Amount) > TOLERANCE or math.abs(x.MaxAmount - y.MaxAmount) > TOLERANCE then
                return id .. ' level ' .. tostring(level) .. ' is ' .. text(x) .. ', was ' .. text(y)
            end
        end
    end
    return nil
end
return Pools
