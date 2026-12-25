-- The host of lua-tests/test-combat-turn-clock.lua as BG3 and a rules mod treat what a fixture
-- lends to it. A boost is published some ticks after AddBoosts (300 to 500 ms) and taken back some
-- ticks after RemoveBoosts. IncreaseMaxHP raises the current hit points with the maximum. The rules
-- mod puts EXAMPLE_WOUNDED on a character that falls below half of its maximum and only a heal takes it away:
-- a maximum that falls afterwards leaves it on a full host. A passive
-- may bring a status of its own. Kept names one thing that BG3 would not give back.
local SLOTS = 'd136c5d9-0ff0-43da-acce-a74a07f8d6bf'
return function(s, env, H, options)
    options = options or {}
    local publish, leave = options.PublishMs or 400, options.LeaveMs or 300
    local host, kept = s.Actors[H], options.Kept
    local resources = host.ActionResources.Resources
    -- The rules mod gives every player a tenth of a slot of levels 1 and 2.
    resources[SLOTS] = { { ResourceUUID = SLOTS, Level = 1, Amount = 0.1, MaxAmount = 0.1 }, { ResourceUUID = SLOTS, Level = 2, Amount = 0.1, MaxAmount = 0.1 } }
    local lending = { Spells = {}, Passives = {}, Slots = SLOTS }
    function lending.Slot(level) for _, row in ipairs(resources[SLOTS]) do if row.Level == level then return row end end end
    function lending.Find(status)
        for _, row in ipairs(host.ServerCharacter.StatusManager.Statuses) do if row.StatusId == status then return row end end
    end
    function lending.Apply(status)
        if lending.Find(status) then return end
        s.Handle = (s.Handle or 900) + 1
        local rows = host.ServerCharacter.StatusManager.Statuses
        rows[#rows + 1] = { StatusId = status, StatusHandle = s.Handle, Owner = host, StatusSource = host, Started = true, RequestDelete = false }
        s.Emit('StatusApplied', H, status, H, -1)
    end
    function lending.Remove(status)
        if not lending.Find(status) then return end
        local rows = {}
        for _, row in ipairs(host.ServerCharacter.StatusManager.Statuses) do if row.StatusId ~= status then rows[#rows + 1] = row end end
        host.ServerCharacter.StatusManager.Statuses = rows
        s.Emit('StatusRemoved', H, status, '00000000-0000-0000-0000-000000000000', -1)
    end
    function lending.SetHp(value)
        host.Health.Hp = math.min(value, host.Health.MaxHp)
        if host.Health.Hp * 2 < host.Health.MaxHp then s.Later(100, function() lending.Apply('EXAMPLE_WOUNDED') end) end
    end
    env.Osi.SetHitpoints = function(actor, value) assert(actor == H); s.Later(30, function() lending.SetHp(value) end) end
    env.Osi.RemoveStatus = function(actor, status) assert(actor == H); lending.Remove(status) end
    env.Osi.HasSpell = function(actor, spell) return actor == H and lending.Spells[spell] and 1 or 0 end
    env.Osi.HasPassive = function(actor, passive) return actor == H and lending.Passives[passive] and 1 or 0 end
    env.Osi.AddPassive = function(actor, passive)
        assert(actor == H); lending.Passives[passive] = true
        if options.PassiveStatus then s.Later(publish, function() lending.Apply(options.PassiveStatus) end) end
    end
    env.Osi.RemovePassive = function(actor, passive)
        assert(actor == H); lending.Passives[passive] = nil
        if options.PassiveStatus and kept ~= 'status' then s.Later(leave, function() lending.Remove(options.PassiveStatus) end) end
    end
    env.Osi.AddBoosts = function(actor, boosts)
        if actor ~= H then return end
        s.Later(publish, function()
            for spell in boosts:gmatch('UnlockSpell%(([%w_]+)') do lending.Spells[spell] = true end
            for amount in boosts:gmatch('IncreaseMaxHP%((%d+)%)') do
                host.Health.MaxHp, host.Health.Hp = host.Health.MaxHp + tonumber(amount), host.Health.Hp + tonumber(amount)
            end
            for amount, level in boosts:gmatch('ActionResource%(SpellSlot,(%d+),(%d+)%)') do
                level = tonumber(level)
                if not lending.Slot(level) then resources[SLOTS][#resources[SLOTS] + 1] = { ResourceUUID = SLOTS, Level = level, Amount = 0, MaxAmount = 0 } end
                local row = lending.Slot(level); row.Amount, row.MaxAmount = row.Amount + tonumber(amount), row.MaxAmount + tonumber(amount)
            end
        end)
    end
    env.Osi.RemoveBoosts = function(actor, boosts)
        if actor ~= H then return end
        s.Later(leave, function()
            for spell in boosts:gmatch('UnlockSpell%(([%w_]+)') do lending.Spells[spell] = nil end
            if kept ~= 'maximum' then for amount in boosts:gmatch('IncreaseMaxHP%((%d+)%)') do
                host.Health.MaxHp = host.Health.MaxHp - tonumber(amount); host.Health.Hp = math.min(host.Health.Hp, host.Health.MaxHp)
            end end
            if kept ~= 'slot' then for amount, level in boosts:gmatch('ActionResource%(SpellSlot,(%d+),(%d+)%)') do
                local row = lending.Slot(tonumber(level)); row.MaxAmount = row.MaxAmount - tonumber(amount)
                row.Amount = math.min(row.Amount, row.MaxAmount)
            end end
            if options.Returned then options.Returned(lending) end
        end)
    end
    env.Ext.Timer.MonotonicTime = function() return s.Now end
    return lending
end
