-- Real clock and RuntimeFixture under supplied asynchronous native events.
-- These doubles cannot establish the engine's familiar entry or turn ordering.
local common = assert(loadfile('lua-tests/test-combat-turn-clock.lua'))('--fixture-module')
local H,N,C = common.Host, common.NPC, common.Combat
local S = '77777777-0000-0000-0000-000000000001'
local FOREIGN = '77777777-0000-0000-0000-000000000002'
local TEMPLATE = '739b8af1-643d-4cc9-b5bd-3628cd3acc40'
local SPELL = 'Target_Example_Familiar'
local POSITION = {1,0,1}
local cases = 0
local function run(change)
    cases = cases + 1
    local o = { Extras={}, MaxLoops=2000, NoHostile=true }
    o.Install = function(s, env)
        env.Osi.GetAbility = function(id) return id == S and s.Actors[S].Health.MaxHp < 0 and 0 or 10 end
        local template = env.Osi.GetTemplate
        env.Osi.GetTemplate = function(id) return id == S and (change == 'template' and FOREIGN or TEMPLATE) or template(id) end
    end
    o.Program = function(ctx, env, s)
        local clock
        local fixture=ctx:CreateFixture()
        ctx:Defer(function()
            local enrolled=clock and clock:SummonActor()
            if enrolled and change~='missing-delete' then
                assert(enrolled==S,'foreign actor claimed for cleanup')
                s.Actors[enrolled].Exists=0; s.Actors[H].SummonContainer.Characters={}
            end
        end)
        clock = env.Ext.Require('Server/CombatTurnClock.lua').Create(ctx,fixture,{
            OwnedSummon=change ~= 'no-opt-in' and true or nil, MaxHandoffs=3,
            -- As the familiar scenarios: nothing of the summon changes after its baseline.
            ValidateActors=function(view)
                for id,before in pairs(view.ExtrasBefore or {}) do
                    assert(view.Extras[id].Health[2]==before.Health[2] and #view.Extras[id].Statuses==#before.Statuses,'summon changed')
                end
                return true
            end, ValidateActivity=function() return true end,
        })
        local both = {}
        local function turn(token,info)
            both[info.Actor] = true
            if info.Actor ~= H or not both[N] then clock:Advance(token,turn); return end
            local function request()
                clock:ExpectSummon(token,{Spell=SPELL,Template=TEMPLATE,Position=POSITION})
            end
            if change=='preexisting' then s.Actors[H].SummonContainer={Characters={N}} end
            request()
            if change == 'second-registration' then request() end
            if change == 'timeout' then return end
            if change=='early-withdraw' then clock:Withdraw(token,function() ctx:Finish() end); return end
            if change=='advance-registered' then clock:Advance(token,function() ctx:Finish() end); return end
            local point=common.Copy(POSITION)
            if change=='wrong-point' then point[1]=5 end
            local cast={SpellCastState={Caster=H, SpellId={Prototype=SPELL,OriginatorPrototype=SPELL,
                SourceType='Spell',Source=H,ProgressionSource=H},Targets={{Position=point}}},ServerSpellCastState={StoryActionId=73}}
            if change=='entity-target' then cast.SpellCastState.Targets={{Target=N}} end
            if change=='duplicate-point' then cast.SpellCastState.Targets[2]={Position=point} end
            s.Actors[H].SpellCastIsCasting={Cast=cast}
            assert(clock:SummonEvidence()==nil,'summon accepted before cast')
            local function using()
                s.Emit('UsingSpell',H,change == 'spell' and 'Target_Foreign' or SPELL,'Target','None',73)
            end
            if change ~= 'no-using' then using() end
            local a = common.Copy(s.SummonBase); a.Uuid=S; a.Position=common.Copy(POSITION)
            a.Faction=s.Actors[H].Faction; a.Player=0; a.Controlled=0
            a.IsSummon={Summoner=change=='owner' and s.Actors[N] or s.Actors[H]}
            a.ServerCharacter.StatusManager.Statuses={}
            -- BG3 publishes the stats of a new creature 76 to 99 ms after it exists, then its statuses.
            local health=a.Health
            a.Health={Hp=-1,MaxHp=-1,TemporaryHp=0,MaxTemporaryHp=0}
            s.Later(90,function() if change~='never-built' then a.Health=health end end)
            s.Later(change=='late-status' and 1200 or 190,function()
                a.ServerCharacter.StatusManager.Statuses={{StatusId='UNSUMMON_ABLE',StatusHandle=901,Owner=a}} end)
            a.Combat=1; a.CombatParticipant={CombatHandle=s.Pool}; a.TurnBased.IsInCombat_M=true
            s.Actors[S]=a
            s.Actors[H].SummonContainer={Characters=change=='missing-link' and {} or {a}}
            s.Pool.CombatState.Participants[#s.Pool.CombatState.Participants+1]=a
            s.Pool.CombatState.Initiatives[a]=5
            o.Extras[#o.Extras+1]=S
            if change=='foreign' then
                local b=common.Copy(s.SummonBase); b.Uuid=FOREIGN; b.IsSummon=nil; b.Combat=1
                b.CombatParticipant={CombatHandle=s.Pool}; b.TurnBased.IsInCombat_M=true; s.Actors[FOREIGN]=b
                s.Pool.CombatState.Participants[#s.Pool.CombatState.Participants+1]=b
            end
            s.Emit('EnteredCombat',S,C)
            if change=='turn-start' then s.Emit('TurnStarted',S) end
            if change=='owner-changed' then a.IsSummon.Summoner=s.Actors[N] end
            if change=='no-terminal' then return end
            s.Actors[H].SpellCastIsCasting=nil
            s.Emit(change=='failed-terminal' and 'CastSpellFailed' or 'CastedSpell',H,SPELL,'Target','None',change=='action' and 74 or 73)
            if change=='double-terminal' then s.Emit('CastedSpell',H,SPELL,'Target','None',73) end
            if change=='cancel-after-terminal' then ctx:Error('cancelled','cancelled'); return end
            assert(clock:SummonEvidence()==nil,'summon accepted before BG3 built it')
            local evidence
            fixture:WaitUntil('owned summon built',function() evidence=evidence or clock:SummonEvidence();return evidence~=nil end,function()
            if change=='late-status' then fixture:WaitUntil('summon still compared',function() clock:SummonEvidence();return false end,function() end,3000);return end
            assert(evidence and evidence.Actor==S and evidence.Caster==H and evidence.Template==TEMPLATE)
            assert(evidence.Action==73 and evidence.Spell==SPELL and evidence.Combat==C)
            assert(evidence.Entered==true and evidence.Terminal=='CastedSpell')
            s.Evidence=evidence
            clock:Withdraw(token,function(report)
                assert(report.Extras[1]==S and report.Left[S]==C and report.Outside)
                ctx:Finish()
            end)
            end)
        end
        clock:Prepare(function() s.SummonBase=common.Copy(s.Actors[N]); clock:Enter(turn) end)
    end
    local result=common.Run(o)
    return result
end
local green=run()
assert(not green.Error,green.Message or green.Error)
assert(green.Evidence and green.Withdrawals==1 and not green.Withheld)
for _,change in ipairs({'no-opt-in','second-registration','timeout','no-using','spell','template','owner',
    'missing-link','foreign','turn-start','owner-changed','no-terminal','failed-terminal','action','double-terminal',
    'wrong-point','entity-target','duplicate-point','preexisting','early-withdraw','advance-registered','missing-delete','never-built','late-status'}) do
    local result=run(change)
    assert(result.Error,'unsafe summon accepted: '..change)
    if change=='late-status' then assert(result.Message:find('summon changed',1,true),'a status after the baseline was not the reason: '..result.Message) end
end
local cancelled=run('cancel-after-terminal')
assert(cancelled.Error=='cancelled' and not cancelled.Withheld and not cancelled.CleanupFailed,'settled cancelled summon did not clean up')
print('Combat owned summon: '..cases..' tests passed')
