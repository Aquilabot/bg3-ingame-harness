-- The TurnOrderComponent of a combat as Script Extender v33 gives it: the round in
-- course in CurrentGroups and the next one in NextRoundGroups. The names it had before, Groups and
-- Groups2, raise.
return function(current, following)
    return setmetatable({ CurrentGroups = current or {}, NextRoundGroups = following or {}, CurrentTurnOrder = {}, NextRoundTurnOrder = {} }, { __index = function(_, key)
        error('Property does not exist: eoc::combat::TurnOrderComponent::' .. tostring(key) .. ' - property does not exist')
    end })
end
