-- BG3 builds a new creature over several ticks. In the tick of CreateAt or Summon it exists for the
-- story, but its hit points read -1 of -1 and its Constitution 0; the stats arrive some 75 ms later,
-- and more after a load. A character deleted between those two moments closes BG3 in the frames that
-- follow, without an error. That happened in seven measured runs; the characters deleted with their
-- stats, about fifty runs, never did it. A rule or a test that ends a creature which may have just appeared goes through here.
local Build = { STEP_MS = 100, SETTLE_MS = 500, LIMIT_MS = 3000, YOUNG_MS = 1000 }

-- Whether BG3 has published the stats of a character. One that is gone has nothing left to build. A
-- value that cannot be read yet is not there yet.
function Build.Built(actor)
    if Osi.Exists(actor) ~= 1 then return true end
    local read, built = pcall(function()
        return Ext.Entity.Get(actor).Health.MaxHp > 0 and Osi.GetAbility(actor, 'Constitution') > 0
    end)
    return read and built
end

-- Whether a character that this script created `age` ms ago can be deleted. A built one is also
-- given time: BG3 was once lost with a creature of 100 to 300 ms whose stats nobody
-- read. One that never publishes its stats is not waited for beyond LIMIT_MS.
function Build.Settled(actor, age)
    return age >= Build.LIMIT_MS or age >= Build.YOUNG_MS and Build.Built(actor)
end

-- Runs `act` at once for a built creature, and otherwise SETTLE_MS after its stats arrive, or when
-- LIMIT_MS have passed. A creature that leaves meanwhile needs no end, so `act` does not run.
function Build.After(actor, act)
    if Build.Built(actor) then return act() end
    local limit, settled = Ext.Timer.MonotonicTime() + Build.LIMIT_MS, nil
    local function look()
        if Osi.Exists(actor) ~= 1 then return end
        local now = Ext.Timer.MonotonicTime()
        settled = Build.Built(actor) and (settled or now + Build.SETTLE_MS) or nil
        if now >= (settled or limit) then act() else Ext.Timer.WaitFor(Build.STEP_MS, look) end
    end
    Ext.Timer.WaitFor(Build.STEP_MS, look)
end

-- Deletes a temporary character. BG3 ignores the call for any other.
function Build.Delete(actor)
    Build.After(actor, function()
        if Osi.Exists(actor) == 1 then Osi.RequestDeleteTemporary(actor) end
    end)
end

return Build
