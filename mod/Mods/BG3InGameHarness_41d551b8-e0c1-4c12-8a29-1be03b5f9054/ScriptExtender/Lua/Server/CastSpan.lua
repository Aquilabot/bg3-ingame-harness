-- When a cast is over, for whatever a rule keeps up while it lives. The entity of a cast says it late:
-- its SpellCastState can still be there more than a second after CastedSpell, so a mark of that cast
-- would meet the rolls of the next one. BG3 raises SpellCastFinishedEvent on the same entity when a cast
-- finishes and when it refuses one.
-- Loading this file listens to nothing: call Install once, from the bootstrap of the mod.
local Span = {}
-- What a finished cast still had to land, such as its last hit, came within this time of its end.
Span.TAIL_MS = 1500
local ended, installed = {}, false

function Span.Install()
    if installed then return end
    installed = true
    Ext.Events.SessionLoaded:Subscribe(function()
        Ext.Entity.OnCreateDeferred("SpellCastFinishedEvent", function(cast)
            local key = tostring(cast)
            ended[key] = ended[key] or Ext.Timer.MonotonicTime()
        end)
        Ext.Entity.OnDestroy("SpellCastState", function(cast)
            -- Whoever follows this cast still has to read that it is over.
            local key = tostring(cast)
            Ext.Timer.WaitFor(Span.TAIL_MS, function() ended[key] = nil end)
        end)
    end)
end

-- Whether the cast of this entity ended at least `tail` milliseconds ago (0 by default). A caster who is
-- gone takes the entity with it, so a cast without SpellCastState is over as well.
function Span.Over(cast, tail)
    if not installed then error("CastSpan.Install has to run in the bootstrap of the mod") end
    local at = ended[tostring(cast)]
    return at ~= nil and Ext.Timer.MonotonicTime() - at >= (tail or 0)
end

return Span
