-- Whether the boosts and the SpellBook of a caster are at rest. BG3 answers CantCast, and spends
-- nothing, to a cast that is asked for while they change, also for a spell that the caster has known
-- all along. The fixture knows the boosts it gives itself. A mod changes them too and tells nobody: a
-- choice that takes its own button away once its cast has ended had the next cast of that character
-- refused in the same poll, 86 ms later and after one more spawn. RuntimeFixture.lua asks here before
-- every cast, so that no scenario needs a pause of its own.
local EntityIdentity = Mods.BG3InGameHarness.EntityIdentity
-- CHANGED_MS: the rest after the last status with boosts or passives that came to the caster or left it.
-- AFTER_CAST_MS: a rule that answers the end of a cast acts a tick or two after CastedSpell. The next
-- request of the same caster leaves no sooner than this after it, so that it sees what the rule changed.
local Quiet = { CHANGED_MS = 600, AFTER_CAST_MS = 200 }
-- The last change of each creature and the end of its last cast, kept while a fixture is open.
local open, changes, ends, carries, listening = 0, {}, {}, {}, false

local function carriesBoosts(status)
    if carries[status] == nil then
        local ok, found = pcall(function()
            local definition = Ext.Stats.Get(status)
            local function filled(field)
                local read, value = pcall(function() return definition[field] end)
                return read and type(value) == "string" and value ~= ""
            end
            return definition ~= nil and (filled("Boosts") or filled("Passives") or tostring(definition.StatusType) == "POLYMORPHED")
        end)
        carries[status] = ok and found == true
    end
    return carries[status]
end

local function note(rows, actor, what)
    local id = EntityIdentity.Canonical(actor)
    if id ~= nil then rows[id] = { At = Ext.Timer.MonotonicTime(), What = what } end
end

Ext.Events.SessionLoaded:Subscribe(function()
    if listening then return end
    listening = true
    for _, event in ipairs({ "StatusApplied", "StatusRemoved" }) do
        Ext.Osiris.RegisterListener(event, 4, "after", function(actor, status)
            if open > 0 and carriesBoosts(status) then note(changes, actor, event .. " " .. status) end
        end)
    end
    for _, event in ipairs({ "CastedSpell", "CastSpellFailed" }) do
        Ext.Osiris.RegisterListener(event, 5, "after", function(actor, spell)
            if open > 0 then note(ends, actor, event .. " " .. spell) end
        end)
    end
end)

function Quiet.Open()
    if open == 0 then changes, ends = {}, {} end
    open = open + 1
end
function Quiet.Close() open = open - 1 end

-- How many boosts of each type and how many spells the caster holds: what a script gives without a
-- status changes it. nil when BG3 has nothing to read.
local function holdings(actor)
    local ok, text = pcall(function()
        local entity, parts, spells = Ext.Entity.Get(actor), {}, 0
        for _, row in pairs(entity.BoostsContainer.Boosts) do parts[#parts + 1] = tostring(row.Type) .. "=" .. #row.Boosts end
        table.sort(parts)
        for _ in pairs(entity.SpellBook.Spells) do spells = spells + 1 end
        return spells .. " " .. table.concat(parts, " ")
    end)
    return ok and text or nil
end

-- What last changed the boosts of this creature and how many milliseconds ago, or nil.
function Quiet.LastChange(actor)
    local change = changes[actor]
    return change and { What = change.What, Ago = Ext.Timer.MonotonicTime() - change.At } or nil
end

-- Whether the cast of `actor` still has to wait. `wait` is a table of that request alone: since when it
-- waits (Since, which the caller clears while a cast is running) and what the caster held in the last
-- poll. After limitMs the request leaves anyway. Every request that waited is in the log.
function Quiet.Restless(actor, spell, wait, limitMs)
    local now = Ext.Timer.MonotonicTime()
    local change, ended = changes[actor], ends[actor]
    local moving = change ~= nil and now - change.At < Quiet.CHANGED_MS or ended ~= nil and now - ended.At < Quiet.AFTER_CAST_MS
    if not moving and wait.Since == nil then return false end
    local held = holdings(actor)
    if wait.Held ~= nil and held ~= wait.Held then
        note(changes, actor, "boosts or spells without a status")
        change, moving = changes[actor], true
    end
    wait.Held, wait.Since = held, wait.Since or now
    local waited = now - wait.Since
    if moving and waited < limitMs then return true end
    if not wait.Told and waited > 0 then
        wait.Told = true
        local last = change
        if last == nil or ended ~= nil and ended.At > last.At then last = ended end
        Ext.Utils.Print("[BG3 In-Game Harness fixture settle] " .. spell .. " of " .. actor
            .. (moving and " leaves although its caster was never at rest in " or " waited ") .. waited .. " ms; last change, "
            .. now - last.At .. " ms ago: " .. last.What)
    end
    return false
end

return Quiet
