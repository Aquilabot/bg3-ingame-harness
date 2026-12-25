-- Ends combat turns, also those of a player that a script made with Osi.MakePlayer. Osi.EndTurn ends the
-- turn of the host and of an NPC. For a converted actor it only writes TurnActionsCompleted, and the turn
-- stays open. RequestedEndTurn, written into TurnBased and replicated, ends it.
-- Players that follow each other in the order share one place. Their turns open together, and BG3 keeps
-- all of them open until each one has asked for the end. The flags of one that asked and is still held
-- read IsActiveCombatTurn, TurnActionsCompleted and RequestedEndTurn true, ActedThisRoundInCombat false.
local Identity = Mods.BG3InGameHarness.EntityIdentity
local End = { AGAIN_MS = 1500, LIMIT_MS = 15000 }
-- How many turns of each creature BG3 has ended. The next one may open between two polls.
local ends, listening = {}, false

Ext.Events.SessionLoaded:Subscribe(function()
    if listening then return end
    listening = true
    Ext.Osiris.RegisterListener("TurnEnded", 1, "after", function(actor)
        local id = Identity.Canonical(actor)
        if id ~= nil then ends[id] = (ends[id] or 0) + 1 end
    end)
end)

-- Whether it is the turn of `actor` in a combat.
function End.Open(actor)
    local entity = Ext.Entity.Get(actor)
    return entity ~= nil and entity.TurnBased ~= nil and entity.TurnBased.IsActiveCombatTurn == true
        and Osi.IsInCombat(actor) == 1
end

-- Script Extender v33 renamed Groups to CurrentGroups, and a name it lacks raises.
local function places(order)
    local ok, groups = pcall(function() return order.CurrentGroups end)
    if ok and groups ~= nil then return groups end
    return order.Groups
end

-- Who has the same place in the order as `actor`, holds its turn and has not asked for the end.
function End.Sharing(actor)
    local others = {}
    pcall(function()
        local combat = Ext.Entity.Get(Ext.Entity.Get(actor).CombatParticipant.CombatHandle)
        for _, group in pairs(places(combat.TurnOrder)) do
            local mine, found = false, {}
            for _, member in pairs(group.Members) do
                local id = Identity.Canonical(member.Entity)
                local turn = id ~= nil and Ext.Entity.Get(id).TurnBased or nil
                if id == actor then mine = true
                elseif turn ~= nil and turn.IsActiveCombatTurn == true and turn.RequestedEndTurn ~= true then found[#found + 1] = id end
            end
            if mine then others = found end
        end
    end)
    return others
end

local function reason(actor)
    local parts, sharing = {}, End.Sharing(actor)
    if #sharing > 0 then parts[1] = table.concat(sharing, " and ") .. " shares its place in the order and did not end its turn" end
    local read, windows = pcall(function() return #Mods.BG3InGameHarness.InterruptProbe.Windows(actor) end)
    if read and windows > 0 then parts[#parts + 1] = windows .. " reaction window(s) wait for an answer" end
    if Ext.Entity.Get(actor).SpellCastIsCasting ~= nil then parts[#parts + 1] = "its cast did not end" end
    return #parts > 0 and table.concat(parts, "; ") or "nothing that the harness can name holds it"
end

local function ask(actor)
    if Osi.IsPlayer(actor) ~= 1 or actor == Identity.Canonical(Osi.GetHostCharacter()) then return Osi.EndTurn(actor) end
    local entity = Ext.Entity.Get(actor)
    entity.TurnBased.RequestedEndTurn = true
    entity:Replicate("TurnBased")
end

-- One request for the open turns of `actors`. Poll it: true once BG3 has closed them all. It asks while
-- an actor is idle, again every AGAIN_MS, and raises with what holds the turn after limitMs.
function End.Request(actors, limitMs)
    local since, rows = Ext.Timer.MonotonicTime(), {}
    for index, actor in ipairs(actors) do rows[index] = { Actor = actor, Ends = ends[actor] or 0, Asked = 0 } end
    local request = {}
    function request:Poll()
        local now, held = Ext.Timer.MonotonicTime(), nil
        for _, row in ipairs(rows) do
            row.Over = row.Over or (ends[row.Actor] or 0) > row.Ends or not End.Open(row.Actor)
            if not row.Over then
                held = held or row
                if Ext.Entity.Get(row.Actor).SpellCastIsCasting == nil and (row.At == nil or now - row.At >= End.AGAIN_MS) then
                    row.Asked, row.At = row.Asked + 1, now
                    ask(row.Actor)
                end
            end
        end
        if held == nil then return true end
        if now - since < (limitMs or End.LIMIT_MS) then return false end
        error("BG3 kept the turn of " .. held.Actor .. " open after " .. held.Asked .. " request(s): " .. reason(held.Actor), 0)
    end
    return request
end

return End
