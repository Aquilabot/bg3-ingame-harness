-- BG3 has no event for a status that is renewed. A status applied again while it is active raises
-- StatusApplied for the new row and then StatusRemoved for the row it replaced. A rule that ends
-- something at StatusRemoved asks here first: it would otherwise end what the new row has just begun.
local Ends = {}

-- Whether another row of `status` stands on `object` while the end of one is heard. The active flag
-- can still read 0 for a row that has just arrived, so a row nobody has asked to delete counts too.
function Ends.Replaced(object, status)
    if object == nil or status == nil then return false end
    if Osi.HasActiveStatus(object, status) == 1 then return true end
    if Osi.HasAppliedStatus(object, status) ~= 1 then return false end
    local entity = Ext.Entity.Get(object)
    local owner = entity and (entity.ServerCharacter or entity.ServerItem)
    for _, row in pairs(owner and owner.StatusManager and owner.StatusManager.Statuses or {}) do
        if tostring(row.StatusId) == status and row.RequestDelete ~= true then return true end
    end
    return false
end

return Ends
