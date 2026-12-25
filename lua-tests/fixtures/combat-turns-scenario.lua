-- One round of a fight between the host and an NPC of the clock in which nobody may do anything.
local Clock = Ext.Require('Server/CombatTurnClock.lua')
local ID = 'example.combat-turns'
-- A pool that the rules mod of this example gives to every creature some ticks after it exists.
local RULEPOOL = '88888888-2222-3333-4444-555555555555'
local FULL = { ['734cbcfb-8922-4b6d-8330-b2a7e4c14b6a'] = true,
    ['420c8df5-45c2-4253-93c2-7ec44e127930'] = true, ['d6b2369d-84f0-4ca4-a3a7-62d2d192a185'] = true }
local function need(value, message) if not value then error('Combat turns: ' .. message) end return value end
local function same(a, b)
    if type(a) ~= 'table' then return a == b end
    if type(b) ~= 'table' then return false end
    for k, v in pairs(a) do if not same(v, b[k]) then return false end end
    for k in pairs(b) do if a[k] == nil then return false end end
    return true
end
local function run(context)
    local function check(id, value, expected, actual)
        context:Assert('combat-turns-' .. id, value, id, expected, actual); need(value, 'assertion failed ' .. id)
    end
    local clock = Clock.Create(context, context:CreateFixture(), {
        ValidateActors = function(v)
            if v.HostBefore then need(same(v.Host, v.HostBefore), 'host baseline changed')
            else
                for key in pairs(FULL) do
                    local found = false
                    for _, row in ipairs(need(v.Host.Resources[key], 'required resource absent')) do
                        if row.Level == 0 then need(row.MaxAmount > 0 and row.Amount == row.MaxAmount, 'host resource not full'); found = true end
                    end
                    need(found, 'required resource level absent')
                end
            end
            if v.NPCBefore then need(same(v.NPC, v.NPCBefore), 'NPC baseline changed') end
            return true
        end,
        ValidateActivity = function() return false end,
        NPCReady = function(npc)
            local rows = npc.Resources[RULEPOOL]
            if rows == nil then return false end
            need(#rows == 1 and rows[1].Level == 0 and rows[1].Amount == 1 and rows[1].MaxAmount == 1, 'pool of the rules mod differs')
            return true
        end,
    })
    clock:Prepare(function()
        check('host-baseline', true, true, true)
        check('own-npc-ready', true, true, true)
        clock:Enter(function(first)
            clock:Advance(first, function(second)
                clock:Withdraw(second, function(s)
                    check('combat-guid', s.EntryObserved == true and s.Combat ~= nil, true, s.EntryObserved == true)
                    check('exactly-two-participants', s.EntryObserved == true, true, s.EntryObserved == true)
                    check('both-entered', s.Entered[s.Host] == s.Combat and s.Entered[s.NPC] == s.Combat, true, true)
                    check('host-turn-started', s.Starts[s.Host] == 1, 1, s.Starts[s.Host] or 0)
                    check('npc-turn-started', s.Starts[s.NPC] == 1, 1, s.Starts[s.NPC] or 0)
                    check('turn-ended-correlated', s.EndCount == 1 and s.Ends[s.First] == 1 and s.Pending == nil, 1, s.EndCount or 0)
                    check('end-turn-once', s.EndRequested == 1, 1, s.EndRequested or 0)
                    check('no-unexpected-activity', not s.Invalid, true, not s.Invalid)
                    check('both-left', s.Left[s.Host] == s.Combat and s.Left[s.NPC] == s.Combat, true, true)
                    check('combat-ended', s.CombatEnded == s.Combat, s.Combat, s.CombatEnded)
                    check('combat-state-cleared', s.Outside, true, s.Outside)
                    check('host-preserved', same(s.Snapshot.Host, s.HostBefore), true, same(s.Snapshot.Host, s.HostBefore))
                    check('npc-preserved', same(s.Snapshot.NPC, s.NPCBefore), true, same(s.Snapshot.NPC, s.NPCBefore))
                    context:Finish()
                end)
            end)
        end)
    end)
end
Mods.BG3InGameHarness.TestHarness.RegisterScenario({ Id = ID, Mode = 'runtime', SavePolicy = 'never', Run = run })
