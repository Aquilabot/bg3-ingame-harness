-- Exercises a scenario of one round, CombatTurnClock and RuntimeFixture; the API double cannot
-- establish native combat ordering or AI preemption.
local CORE = 'mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/'
local PROBE = 'lua-tests/fixtures/combat-turns-scenario.lua'
local ID = 'example.combat-turns'
local H,N,C,X = '11111111-2222-3333-4444-555555555555','22222222-2222-3333-4444-555555555555','33333333-2222-3333-4444-555555555555','44444444-2222-3333-4444-555555555555'
local HERO, NEUTRAL = '6545a015-1b3d-66a4-6a0e-6ec62065cdb7','cfb709b3-220f-9682-bcfb-6f0d8837462e'
local AP,BA,MOVE = '734cbcfb-8922-4b6d-8330-b2a7e4c14b6a','420c8df5-45c2-4253-93c2-7ec44e127930','d6b2369d-84f0-4ca4-a3a7-62d2d192a185'
local TEMP = 'TEMPORARILY_HOSTILE'
local RULEPOOL = '88888888-2222-3333-4444-555555555555'
local function rulePool()return {{ResourceUUID=RULEPOOL,Level=0,Amount=1,MaxAmount=1}}end
local function copy(v) if type(v)~='table' then return v end local t={} for k,x in pairs(v)do t[k]=copy(x)end return t end
local cases=0
local function run(o)
 o=o or {}; cases=cases+1
 local s={Now=0,Timers={},Actors={},Calls={},Assertions={},Observations={},Prints={},Ends=0,Withdrawals=0,Deleted=0}
 local serial,listeners,defers,barriers,checks,sessions=0,{},{},{},{},{}
 local function later(ms,fn) serial=serial+1;s.Timers[serial]={At=s.Now+ms,Fn=fn};return serial end
 local function emit(name,...) for _,fn in ipairs(listeners[name]or{})do fn(...)end end
 local function make(id)
  return {Uuid=id,Exists=1,Player=id==H and 1 or 0,Controlled=id==H and 1 or 0,User=id==H and 65537 or 0,
   Faction=HERO,Combat=0,Join=1,Fight=1,Position={0,0,0},
   Health={Hp=20,MaxHp=20,TemporaryHp=0,MaxTemporaryHp=0},
   Experience={CurrentLevelExperience=0,NextLevelExperience=300,TotalExperience=0},
   ServerCharacter={Dead=false,InDialog=false,ReservedForDialog=false,StatusManager={Statuses={}}},
   TurnBased={IsActiveCombatTurn=false,IsInCombat_M=false,RequestedEndTurn=false,TurnActionsCompleted=false},
   ActionResources={Resources={[AP]={{ResourceUUID=AP,Level=0,Amount=1,MaxAmount=1}},[BA]={{ResourceUUID=BA,Level=0,Amount=1,MaxAmount=1}},[MOVE]={{ResourceUUID=MOVE,Level=0,Amount=9,MaxAmount=9}},[RULEPOOL]=rulePool()}}}
 end
 s.Actors[H]=make(H)
 -- Extras: owned actors of a consumer that a three-actor clock registers with
 -- Join. They stand in the host's faction, ready to fight, beside the host.
 for _,id in ipairs(o.Extras or {})do s.Actors[id]=make(id);s.Actors[id].Position={2,0,0}end
 -- Owned party allies a consumer converted; the roster lists them after the host.
 for _,id in ipairs(o.PartyMembers or {})do
  s.Actors[id]=make(id);s.Actors[id].Player=1;s.Actors[id].User=65537;s.Actors[id].PartyMember=true
 end
 s.PartyMembers=o.PartyMembers
 local function actor(id)return assert(s.Actors[type(id)=='table'and id.Uuid or id],'unknown actor')end
 -- The initiative order. Two actors alternate as before; Order names three.
 local function order()if o.Order then return o.Order end;return o.NPCFirst and {N,H} or {H,N}end
 local function nextOf(id)
  if not o.Order then return id==H and N or H end
  local list,index=order()
  for i,v in ipairs(list)do if v==id then index=i end end
  for step=1,#list-1 do
   local candidate=list[(index+step-1)%#list+1];local a=s.Actors[candidate]
   if a and a.Combat==1 and (a.DeadFlag or 0)==0 then return candidate end
  end
  return id
 end
 local function successor(id)local value=nextOf(id);if o.NextActor then value=o.NextActor(s,id,value)end;return value end
 local ctx={}
 function ctx:Defer(fn)defers[#defers+1]=fn end
 function ctx:DeferCheck(_,fn)checks[#checks+1]=fn end
 function ctx:BeforeCleanup(_,fn)barriers[#barriers+1]=fn end
 function ctx:GetDeadlineEpochMs()return not s.Closing and not s.Expired and 180000 or nil end
 function ctx:Assert(id,passed)assert(not s.Closing and s.Assertions[id]==nil);s.Assertions[id]=passed end
 function ctx:Checkpoint(phase, v) dofile('lua-tests/fixtures/harness-context.lua').Checkpoint(self, phase, v);for _,x in pairs(v)do assert(type(x)~='table')end return true end
 function ctx:Finish()
  if s.Closing then return end;s.Closing=true;local start=s.Now;s.ClosedAt=start
  if o.OnFinish then o.OnFinish(s)end
  local function cleanup()
   -- Like TestHarness, every barrier runs on each poll; a failure withholds at once.
   local failed,pending=false,false
   for _,fn in ipairs(barriers)do local ok,v=pcall(fn)
    if not ok or type(v)~='boolean'then failed=true;s.BarrierError=s.BarrierError or tostring(v)elseif not v then pending=true end
   end
   if failed or pending then
    if failed or s.Now-start>=5000 then s.Withheld=true;s.Done=true;s.Error=s.Error or 'cleanup-unsettled';return end
    later(100,cleanup);return
   end
   for i=#defers,1,-1 do local ok,e=pcall(defers[i]);if not ok then s.CleanupFailed=s.CleanupFailed or tostring(e);s.Error=s.Error or tostring(e)end end
   -- Like TestHarness, a check that answers false is asked again every 100 ms for 5000 ms and one
   -- that raises ends the run at once.
   local waited=0
   local function poll()
    local waiting,failed=false,nil
    for _,fn in ipairs(checks)do local ok,v=pcall(fn)
     if not ok or type(v)~='boolean'then failed=failed or tostring(v)elseif not v then waiting=true end
    end
    if waiting and not failed and waited<5000 then waited=waited+100;later(100,poll);return end
    s.CheckWaited=waited
    if failed or waiting then
     s.CleanupFailed=s.CleanupFailed or 'cleanup-check';s.Error=s.Error or 'cleanup-check';s.CheckMessage=failed
    end
    s.Done=true
   end
   poll()
  end
  cleanup()
 end
 function ctx:Error(code,message)s.Error=s.Error or code;s.Message=s.Message or tostring(message);self:Finish()end
 s.Emit,s.Later,s.Cancel=emit,later,function()ctx:Error('cancelled','cancelled')end
 local function call(name,id,value)
  -- The clock ends an extra's turn as it ends the others'; it mutates it in no other way.
  local extra=false;for _,e in ipairs(o.Extras or {})do if e==id then extra=true end end
  assert(id==H or id==N or extra and name=='EndTurn','foreign mutation');assert(id~=H or name=='EndTurn','host mutation outside contract')
  s.Calls[#s.Calls+1]={Name=name,Actor=id,Value=value,At=s.Now,Fight=actor(id).Fight,Join=actor(id).Join,Relation=s.Relation}
 end
 local function temporaryHostility()
  if o.NoHostile then return end
  local row={StatusId=TEMP,StatusHandle=567,Owner=actor(N),Started=not o.VanishUnapplied,RequestDelete=o.VanishUnapplied==true,RequestDeleteAtTurnEnd=false,ForceFailStatus=false}
  if o.HostileRow then o.HostileRow(s,row)end
  actor(N).ServerCharacter.StatusManager.Statuses[#actor(N).ServerCharacter.StatusManager.Statuses+1]=row
  if not o.NoApplied and not o.VanishUnapplied and not o.SecondTurnApplied then emit('StatusApplied',N,TEMP,'00000000-0000-0000-0000-000000000000',-1)end
 end
 local function startTurn(id)
  for _,a in pairs(s.Actors)do if a.TurnBased then a.TurnBased.IsActiveCombatTurn=false end end
  s.CurrentTurn=id;actor(id).TurnBased.IsActiveCombatTurn=true
  local first=not s.FirstTurn
  if first then s.FirstTurn=id;if not o.StatusAfterTurn then temporaryHostility()end end
  if o.BeforeTurnStarted then o.BeforeTurnStarted(s,id)end
  emit('TurnStarted',id)
  if first and o.StatusAfterTurn then temporaryHostility()end
  if o.AfterTurnStarted then o.AfterTurnStarted(s,id)end
 end
 local function enter()
  if s.Pool then return end
  s.Pool={Uuid=C,CombatState={MyGuid=C,IsInNarrativeCombat=false,Participants={s.Actors[H],s.Actors[N]},Initiatives={[s.Actors[H]]=12,[s.Actors[N]]=9}},
   TurnOrder=dofile('lua-tests/fixtures/turn-order.lua')({{Team=C,Participant=H,Round=1,IsPlayer=true,Initiative=12,Members={{Entity=s.Actors[H],Initiative=12}}},
    {Team=X,Participant=N,Round=1,IsPlayer=false,Initiative=9,Members={{Entity=s.Actors[N],Initiative=9}}}})}
  local joined={H,N}
  -- A host in magical darkness is not taken in.
  if o.HostStaysOut then joined={N};table.remove(s.Pool.CombatState.Participants,1);s.Pool.CombatState.Initiatives[s.Actors[H]]=nil;table.remove(s.Pool.TurnOrder.CurrentGroups,1)end
  -- An extra joins with the relation when it fights, may join and is the NPC's enemy.
  for index,id in ipairs(o.Extras or {})do
   local a=s.Actors[id]
   if a and a.Exists==1 and a.Join==1 and a.Fight==1 and a.Faction==s.Actors[H].Faction and not o.ExtraStaysOut then
    joined[#joined+1]=id;s.Pool.CombatState.Participants[#s.Pool.CombatState.Participants+1]=a
    s.Pool.CombatState.Initiatives[a]=10-index
    s.Pool.TurnOrder.CurrentGroups[#s.Pool.TurnOrder.CurrentGroups+1]={Team=C,Participant=id,Round=1,IsPlayer=false,Initiative=10-index,Members={{Entity=a,Initiative=10-index}}}
   end
  end
  for _,id in ipairs(joined)do actor(id).Combat=1;actor(id).CombatParticipant={CombatHandle=s.Pool};actor(id).TurnBased.IsInCombat_M=true end
  if o.BeforeEntryEvents then o.BeforeEntryEvents(s)end
  for _,id in ipairs(joined)do emit('EnteredCombat',id,C)end;emit('CombatStarted',C)
  if o.SynchronousFirst then startTurn(order()[1])else later(50,function()startTurn(order()[1])end)end
 end
 -- A three-actor case drives native ends and the next start through these.
 s.StartTurn,s.Successor=startTurn,successor
 local env=setmetatable({}, {__index=_G})
 env.Osi={
  GetHostCharacter=function()return H end,Exists=function(id)return s.Actors[id]and s.Actors[id].Exists or 0 end,
  IsCharacter=function(id)local a=s.Actors[id];if a and a.Item then return 0 end;return a and 1 or 0 end,
  IsItem=function(id)if o.ReadIsItem then return o.ReadIsItem(s,id)end;return s.Actors[id]and s.Actors[id].Item and 1 or 0 end,IsPlayer=function(id)return actor(id).Player end,IsControlled=function(id)return actor(id).Controlled end,
  GetReservedUserID=function(id)return actor(id).User end,GetFaction=function(id)return actor(id).Faction end,
  IsPartyMember=function(id)return (id==H or s.Actors[id] and s.Actors[id].PartyMember) and 1 or 0 end,
  IsInPartyWith=function(id)return (id==H or s.Actors[id] and s.Actors[id].PartyMember) and 1 or 0 end,
  DB_PartyMembers={Get=function()
   local rows={{H}};for _,id in ipairs(s.PartyMembers or {})do if s.Actors[id] and s.Actors[id].Exists==1 then rows[#rows+1]={id}end end
   return rows
  end},IsInCombat=function(id)return actor(id).Combat end,IsDead=function(id)return s.Actors[id] and s.Actors[id].DeadFlag or 0 end,
  IsInForceTurnBasedMode=function(id)return id==H and 0 or nil end,
  GetObscuredState=function(id)return o.Obscured and o.Obscured[id] end,
  HasActiveStatus=function(id,status)
   assert(status==TEMP);if o.ReadActive then return o.ReadActive(s)end
   for _,row in ipairs(actor(id).ServerCharacter.StatusManager.Statuses)do if row.StatusId==status then return row.Started and 1 or 0 end end
   return 0
  end,
  HasAppliedStatus=function(id,status)
   assert(status==TEMP);if o.ReadApplied then return o.ReadApplied(s)end
   for _,row in ipairs(actor(id).ServerCharacter.StatusManager.Statuses)do if row.StatusId==status then return 1 end end
   return 0
  end,
  GetPosition=function(id)if o.ReadPosition then o.ReadPosition(s,id)end;return table.unpack(actor(id).Position)end,CanFight=function(id)if o.ReadCanFight then return o.ReadCanFight(s,id)end;return actor(id).Fight end,
  CanJoinCombat=function(id)if o.ReadCanJoin then return o.ReadCanJoin(s,id)end;return actor(id).Join end,
  CombatGetGuidFor=function(id)if o.ReadCombatGuid then return o.ReadCombatGuid(s,id)end;local a=actor(id);if a.Item then if o.ItemGuidAbsent then return nil end;return a.ItemCombatGuid or (s.Pool and C or nil)end;return a.Combat==1 and C or nil end,
  CombatIsActive=function(id)assert(id==C)
   if not s.Pool and o.ActiveAfterExit then
    if o.ActiveAfterExit=='absent'then return nil elseif o.ActiveAfterExit=='error'then error('active query failed')
    elseif o.ActiveAfterExit=='false'then return false else return 1 end
   end
   return s.Pool and 1 or 0 end,
  FindValidPosition=function(x,y,z)return x,y,z end,GetTemplate=function()return 'fd7f2707-8f86-4836-bda8-e0db99c389cc'end,
  CreateAt=function(_,x,y,z)s.Actors[N]=make(N);s.Actors[N].Position={x,y,z};if o.Spawn then o.Spawn(s)end;return N end,
  SetFaction=function(id,v)call('SetFaction',id,v);actor(id).Faction=v end,
  SetIndividualRelation=function(id,_,v)call('SetIndividualRelation',id,v);s.Relation=v;s.RelationAt=s.Now;if o.Relation then o.Relation(s)end;if o.AutoEntry then enter()end end,
  ClearIndividualRelation=function(id)call('ClearIndividualRelation',id);s.Relation=nil end,
  GetIndividualRelation=function()return s.Relation end,
  -- The relation sets the NPC against the host's faction; extras share it.
  IsEnemy=function(a,b)
   if s.Relation~=0 or a==b or a~=N and b~=N then return 0 end
   local other=s.Actors[a==N and b or a];return other and other.Faction==s.Actors[H].Faction and 1 or 0
  end,
  SetCanJoinCombat=function(id,v)
   call('SetCanJoinCombat',id,v);assert(v~=0 or actor(id).Fight==0,'undefined Fight1 Join0')
   local apply=function()actor(id).Join=v end
   if o.FlagDelay then later(100,apply)else apply()end
   if o.FlagCall then o.FlagCall(s,'Join',v)end
  end,
  SetCanFight=function(id,v)
   call('SetCanFight',id,v);assert(v~=1 or actor(id).Join==1,'undefined Fight1 Join0')
   local function apply()
    actor(id).Fight=v
    if v==0 and s.Pool then
     s.Withdrawals=s.Withdrawals+1;if o.Withdraw then o.Withdraw(s)end
     if o.NoExit then return end
     local function finish()
      if o.RemovedBeforeScan and not o.NoRemoved and not o.NoHostile and not o.VanishUnapplied then emit('StatusRemoved',N,TEMP,'00000000-0000-0000-0000-000000000000',71)end
      local leaving=o.HostStaysOut and {N} or {H,N}
      for _,who in ipairs(o.Extras or {})do if s.Actors[who] and s.Actors[who].Combat==1 then leaving[#leaving+1]=who end end
      for _,who in ipairs(leaving)do actor(who).Combat=0;actor(who).CombatParticipant=nil;actor(who).TurnBased.IsInCombat_M=false;actor(who).TurnBased.IsActiveCombatTurn=false end
      s.Pool=nil
      if not o.KeepHostile then
       -- Natively every removal fires StatusRemoved; TEMP keeps its own optional ordering.
       -- KeepOnExit lets a consumer keep rows that outlive combat, such as
       -- permanent feat choice statuses.
       local cleared,kept=actor(N).ServerCharacter.StatusManager.Statuses,{}
       for _,row in ipairs(cleared)do if row.StatusId~=TEMP and o.KeepOnExit and o.KeepOnExit(row)then kept[#kept+1]=row end end
       actor(N).ServerCharacter.StatusManager.Statuses=kept
       for _,row in ipairs(cleared)do
        if row.StatusId~=TEMP and not (o.KeepOnExit and o.KeepOnExit(row))then emit('StatusRemoved',N,row.StatusId,'00000000-0000-0000-0000-000000000000',-1)end
       end
      end
      if not o.NoRemoved and not o.RemovedBeforeScan and not o.NoHostile and not o.VanishUnapplied then emit('StatusRemoved',N,TEMP,'00000000-0000-0000-0000-000000000000',71)end
      if not o.NoLeft then for _,who in ipairs(leaving)do emit('LeftCombat',who,C)end end
      if not o.NoCombatEnded then emit('CombatEnded',C)end
      if o.AfterExit then o.AfterExit(s)end
     end
     if o.SynchronousExit then finish()else later(100,finish)end
    end
   end
   if o.FlagDelay then later(100,apply)else apply()end
   if o.FlagCall then o.FlagCall(s,'Fight',v)end
  end,
  EnterCombat=function(a,b)assert(a==N and b==H);call('EnterCombat',a);s.EnterCalls=(s.EnterCalls or 0)+1
   if o.EntryError then error('entry-call-error')end
   if o.NoEntry then return end
   later(100,enter)
  end,
  EndTurn=function(id)
   call('EndTurn',id);s.Ends=s.Ends+1;assert(s.CurrentTurn==id)
   if o.EndRequest then o.EndRequest(s,id)end
   if o.NoEnd and not o.StartBeforeEnd then return end
   local finish=function()
    if o.StartBeforeEnd and not o.NoSecond then
     startTurn(successor(id))
     assert(s.Withdrawals==0,'withdrew before the requested TurnEnded')
     if o.AfterEarlyStart then o.AfterEarlyStart(s,id)end
    end
    if o.NoEnd then return end
    actor(id).TurnBased.IsActiveCombatTurn=false;emit('TurnEnded',id)
    if not o.NoSecond and not o.StartBeforeEnd then later(30,function()startTurn(successor(id))end)end
   end
   if o.SynchronousEnd then finish()else later(o.EndDelay and o.EndDelay(id) or 100,finish)end
  end,
  RequestDeleteTemporary=function(id)call('RequestDeleteTemporary',id);assert(id==N and actor(N).Combat==0);actor(N).Exists=0;s.Deleted=s.Deleted+1 end,
 }
 -- A native NPC AI completion is an observed event, not an Osiris EndTurn request.
 s.NativeAITurnEnd=function(id)
  assert(id==N and s.CurrentTurn==N,'native AI may only finish its current NPC turn')
  if o.StartBeforeEnd then startTurn(H)end
  actor(N).TurnBased.IsActiveCombatTurn=false;emit('TurnEnded',N)
  if not o.StartBeforeEnd then later(30,function()startTurn(H)end)end
 end
 -- Track the external mutation stack independently of the clock. Every ready
 -- callback must happen after all reentrant native calls have returned.
 for _,name in ipairs({'SetFaction','SetIndividualRelation','ClearIndividualRelation','SetCanJoinCombat','SetCanFight','EnterCombat','EndTurn'})do
  local native=env.Osi[name]
  env.Osi[name]=function(...)
   s.NativeDepth=(s.NativeDepth or 0)+1
   local result=table.pack(pcall(native,...));s.NativeDepth=s.NativeDepth-1
   if not result[1]then error(result[2])end
   return table.unpack(result,2,result.n)
  end
 end
 env.Ext={Entity={Get=function(id)if o.ReadEntity then o.ReadEntity(s,id)end;local a=type(id)=='table'and id or s.Actors[id];return a and a.Exists~=0 and a or nil end,
  HandleToUuid=function(v)return v.Uuid end,GetAllEntitiesWithComponent=function(name)
   if name=='IsSummon'then local rows={};for _,a in pairs(s.Actors)do if a.IsSummon and a.Exists==1 then rows[#rows+1]=a end end;return rows end
   assert(name=='CombatState'or name=='FTBZone');if name=='FTBZone'then return {}end
   if o.PoolError then error('pool-read')end;return s.Pool and {s.Pool}or{}end},
  Timer={MonotonicTime=function()return s.Now end,WaitForRealtime=later,Cancel=function(id)s.Timers[id]=nil end},
  Json={Stringify=function(v)s.Observations[#s.Observations+1]=copy(v);if o.SecondBeforeRequest and not s.UnrequestedSecond and v.Phase=='event' and v.Events[#v.Events].Name=='TurnStarted'then
   s.UnrequestedSecond=true;assert(s.Ends==0);emit('TurnStarted',N)
  end;if o.SecondTurnApplied and not s.DeliveredApplied and v.Phase=='event' then
   local starts=0;for _,event in ipairs(v.Events or{})do if event.Name=='TurnStarted'then starts=starts+1 end end
   if starts==2 then s.DeliveredApplied=true;assert(s.Withdrawals==0);emit('StatusApplied',N,TEMP,H,91)end
  end;if o.VanishUnapplied and v.Phase=='event' and v.TemporaryHostile and v.TemporaryHostile.Present then actor(N).ServerCharacter.StatusManager.Statuses={}end;if o.JsonError then error('diagnostic JSON failed')end;if o.TemporaryOverflow and v.Phase=='temporary-hostility-before-comparison'then return string.rep('x',8193)end;if o.EventOverflow and v.Phase=='native-event-before-validation' and not v.Snapshot.DetailOmitted then return string.rep('x',32769)end;return '{}'end},Utils={GenerateGuid = dofile('lua-tests/fixtures/cast-request.lua').Guid,Print=function(text)if o.PrintError then error('diagnostic Print failed')end;s.Prints[#s.Prints+1]=text end},
  Events={SessionLoaded={Subscribe=function(_,fn)sessions[#sessions+1]=fn end}},
  Osiris={RegisterListener=function(name,arity,when,fn)assert(when=='after');listeners[name]=listeners[name]or{};table.insert(listeners[name],fn)end}}
 env.Mods={BG3InGameHarness={EntityIdentity={Canonical=function(v)
  if type(v)=='table'then return v.Uuid end;if type(v)=='string'and #v==36 then return v:lower()end
 end},TestHarness={RegisterScenario=function(v)s.Scenario=v end}}}
 for _,name in ipairs({'CreatureBuild','HostPools','HostLoans','CombatHostStatuses'})do
  env.Mods.BG3InGameHarness[name]=assert(loadfile(CORE..'Server/'..name..'.lua','t',env))()
 end
 -- What the author of a mod configures: a status of a low creature, marks of passives and statuses
 -- that a passive renews.
 env.Mods.BG3InGameHarness.HostLoans.WoundedStatus='EXAMPLE_WOUNDED'
 env.Mods.BG3InGameHarness.HostLoans.MarkPattern='^EXAMPLE_%u+_INIT$'
 env.Mods.BG3InGameHarness.CombatHostStatuses.Renewed={EXAMPLE_FEAT_CANTRIP=true,EXAMPLE_FEAT_SPELL=true}
 local required={}
 env.Ext.Require=function(path)
  if required[path]~=nil then return required[path]end
  local module=assert(loadfile(CORE..path,'t',env))()
  if path=='Server/CombatTurnClock.lua'then
   assert(module.Install()==module and module.Install()==module,'Install returned another clock')
   s.ClockLoads=(s.ClockLoads or 0)+1
   local create=module.Create
   module.Create=function(context,fixture,validators)
    local actorValidator,activityValidator=validators.ValidateActors,validators.ValidateActivity
    if o.NoReady then validators.NPCReady=nil end
    validators.ValidateActors=function(snapshot,phase)
     if o.ValidateActors then return o.ValidateActors(snapshot,phase,actorValidator,s)end
     return actorValidator(snapshot,phase)
    end
    validators.ValidateActivity=function(event,turn)
     if o.ValidateActivity then return o.ValidateActivity(event,turn,activityValidator,s)end
     return activityValidator(event,turn)
    end
    local clock=create(context,fixture,validators)
    s.ClockCallbacks={}
    for _,name in ipairs({'Prepare','Enter','Advance','AdvanceNatural','Withdraw'})do
     local operation=clock[name]
     clock[name]=function(self,...)
      local arguments=table.pack(...);local ready=arguments[arguments.n]
      if type(ready)=='function'then
       arguments[arguments.n]=function(...)
        assert((s.NativeDepth or 0)==0,'clock callback during native mutation: '..name)
        s.ClockCallbacks[#s.ClockCallbacks+1]=name
        if o.ClockReady then o.ClockReady(s,clock,name,...)end
        if o.DeferClockReady and #s.ClockCallbacks<=3 and (name=='Enter' or name=='Advance')then
         local values=table.pack(...);later(5,function()if not s.Closing then ready(table.unpack(values,1,values.n))end end);return
        end
        return ready(...)
       end
      end
      return operation(self,table.unpack(arguments,1,arguments.n))
     end
    end
    if o.ClockCreated then o.ClockCreated(s,clock)end
    return clock
   end
  end
  required[path]=module;return module
 end
 local fixture=assert(loadfile(CORE..'Server/RuntimeFixture.lua','t',env))()
 env.Mods.BG3InGameHarness.RuntimeFixture=fixture
 function ctx:CreateFixture()return fixture.Create(self)end
 if o.Install then o.Install(s,env,ctx)end
 if o.Configure then o.Configure(s)end
 assert(loadfile(PROBE,'t',env))()
 if o.RequireAgain then
  local first=env.Ext.Require('Server/CombatTurnClock.lua')
  assert(first==env.Ext.Require('Server/CombatTurnClock.lua'),'Require did not retain the clock instance')
 end
 for _,fn in ipairs(sessions)do fn()end
 -- A loaded save starts its level after the session, for a runtime whose loop waits for it.
 for _,fn in ipairs(o.LevelStarts and listeners.LevelGameplayStarted or {})do fn('TEST_REGION',0)end
 if o.RequireAgain then
  assert(s.ClockLoads==1 and #sessions==1 and #listeners.TurnStarted==1 and #listeners.StatusApplied==1,'duplicate clock subscriptions')
 end
 assert(s.Scenario.Id==(o.Id or ID) and s.Scenario.SavePolicy=='never')
 local ok,e=pcall(o.Program or s.Scenario.Run,ctx,env,s);if not ok then ctx:Error('scenario-error',e)end
 local loops=0
 while not s.Done do
  local id,nextTimer;for k,v in pairs(s.Timers)do if not nextTimer or v.At<nextTimer.At then id,nextTimer=k,v end end
  assert(nextTimer,'scenario stalled');s.Timers[id]=nil;s.Now=nextTimer.At
  loops=loops+1;assert(loops<(o.MaxLoops or 1000),'unbounded timers');nextTimer.Fn()
 end
 return s
end
-- The other combat suites reuse this native API double, while still loading the
-- real RuntimeFixture and CombatTurnClock.
if ... == '--fixture-module' then return { Run=run, Host=H, NPC=N, Combat=C, Item=X, Copy=copy } end
local success=run()
assert(not success.Error,success.Message or success.Error)
assert(success.ClockLoads==1,'probe did not load the real CombatTurnClock')
assert(table.concat(success.ClockCallbacks,',')=='Prepare,Enter,Advance,Withdraw','clock interface was bypassed')
assert(success.Ends==1 and success.Withdrawals==1 and success.Deleted==1)
-- Successful orchestration is allowed in either initiative order, including
-- automatic combat entry and synchronous native callback delivery.
for _,option in ipairs({{NPCFirst=true},{AutoEntry=true},{SynchronousEnd=true}})do
 local r=run(option);assert(not r.Error,r.Message or r.Error);assert(r.Ends==1 and r.Deleted==1)
 if option.AutoEntry then assert(not r.EnterCalls,'automatic entry was followed by another EnterCombat')end
end
for _,fieldValue in ipairs({'absent','false','error'})do
 local r=run({BeforeTurnStarted=function(s,id)
  if fieldValue=='error'then s.Actors[id].TurnBased=setmetatable({}, {__index=function()error('diagnostic field not published')end})
  elseif fieldValue=='absent'then s.Actors[id].TurnBased={}
  else s.Actors[id].TurnBased.IsActiveCombatTurn=false;s.Actors[id].TurnBased.IsInCombat_M=false end
 end})
 assert(not r.Error,r.Message or r.Error)
end
local pending=run({NoEnd=true});assert(pending.Error and pending.Withheld and pending.Ends==1 and pending.Withdrawals==0 and pending.Deleted==0)
for _,option in ipairs({{NoLeft=true},{NoCombatEnded=true},{NoExit=true}})do
 local r=run(option);assert(r.Error and r.Withheld and r.Withdrawals==1 and r.Deleted==0,'missing exit evidence was accepted')
end
local neverEntered=run({NoEntry=true});assert(neverEntered.Error and neverEntered.Withheld and neverEntered.EnterCalls==1 and neverEntered.Ends==0 and neverEntered.Deleted==0)
local entryError=run({EntryError=true});assert(entryError.Error and entryError.Withheld and entryError.Deleted==0 and entryError.Withdrawals==0)
local poolError=run({PoolError=true});assert(poolError.Error and poolError.Ends==0 and poolError.Deleted==0)
local cancelPending=run({EndRequest=function(s)s.Cancel()end})
assert(cancelPending.Error=='cancelled' and cancelPending.Ends==1 and cancelPending.Withdrawals==1 and cancelPending.Deleted==1,'cancellation did not drain EndTurn')
local cancelAmbiguous=run({NoEnd=true,EndRequest=function(s)s.Cancel()end})
assert(cancelAmbiguous.Error=='cancelled' and cancelAmbiguous.Withheld and cancelAmbiguous.Deleted==0)
local cancelRelation=run({Relation=function(s)s.Cancel()end})
assert(cancelRelation.Error=='cancelled' and cancelRelation.Ends==0 and cancelRelation.Deleted==1 and not cancelRelation.EnterCalls,'cancelled preparation entered combat')
for _,field in ipairs({'damage','movement','xp','resource','control','status'})do
 local r=run({EndRequest=function(s)
  if field=='damage'then s.Actors[H].Health.Hp=19
  elseif field=='movement'then s.Actors[N].Position[1]=5
  elseif field=='xp'then s.Actors[H].Experience.TotalExperience=10
  elseif field=='resource'then s.Actors[H].ActionResources.Resources[AP][1].Amount=0
  elseif field=='control'then s.Actors[H].User=65538
  else s.Actors[H].ServerCharacter.StatusManager.Statuses={{StatusId='FOREIGN',StatusHandle=123,Owner=s.Actors[H]}}end
 end})
 assert(r.Error and r.Withheld and r.Deleted==0,'unexpected '..field..' was accepted')
end
local restoredAction=run({EndRequest=function(s)s.Emit('UsingSpell',N,'Shout_Dash','Shout','None',1)end})
assert(restoredAction.Error and restoredAction.Assertions['combat-turns-no-unexpected-activity']==nil)
local transientForeign=run({EndRequest=function(s)s.Emit('EnteredCombat',X,C);s.Emit('LeftCombat',X,C)end})
assert(transientForeign.Error and transientForeign.Assertions['combat-turns-no-unexpected-activity']==nil,'foreign participant event was forgotten')
local replacedCombat=run({EndRequest=function(s)s.Pool.CombatState.MyGuid=X end})
assert(replacedCombat.Error and replacedCombat.Withheld and replacedCombat.Withdrawals==0 and replacedCombat.Deleted==0)
local third=run({BeforeEntryEvents=function(s)s.Actors[X]={Uuid=X,Exists=1,Player=0,Combat=1,Fight=1};table.insert(s.Pool.CombatState.Participants,{Uuid=X})end})
assert(third.Error and third.Withheld and third.Ends==0 and third.Withdrawals==0)
local duplicate=run({EndRequest=function(s)s.Emit('TurnStarted',H)end})
assert(duplicate.Error and duplicate.Ends==1,'duplicate turn triggered another EndTurn')
local wrongEnd=run({EndRequest=function(s)s.Emit('TurnEnded',N)end})
assert(wrongEnd.Error and wrongEnd.Ends==1)
for _,field in ipairs({'HP','resource','XP'})do
 local r=run({Configure=function(s)
  if field=='HP'then s.Actors[H].Health.Hp=0
  elseif field=='resource'then s.Actors[H].ActionResources.Resources[AP][1].Amount=0
  else s.Actors[H].Experience.TotalExperience=nil end
 end})
 assert(r.Error and not r.EnterCalls and r.Ends==0 and not r.Actors[N])
end
local hostJoinChanged=run({Withdraw=function(s)s.Actors[H].Join=0 end})
assert(hostJoinChanged.Error and hostJoinChanged.Withheld and hostJoinChanged.Deleted==0,'host CanJoinCombat changed during withdrawal was accepted')
if os.getenv('COMBAT_RED_CASE')~='proxy'then
 local missingTHP=run({Configure=function(s)s.Actors[H].Health.TemporaryHp=nil end})
 assert(missingTHP.Error and not missingTHP.Actors[N],'missing third Health getter accepted through a sparse array')
end
if os.getenv('COMBAT_RED_CASE')~='health'then
 local proxy=assert(io.tmpfile());local original=getmetatable(proxy);local mt={}
 for k,v in pairs(original)do mt[k]=v end
 mt.__pairs=function()return function()return nil end end
 debug.setmetatable(proxy,mt)
 local emptyNativeTargets=run({Configure=function(s)s.Actors[H].Concentration={
  SpellId={Prototype='',OriginatorPrototype='',SourceType='Sentinel'},Targets=proxy}
 end})
 debug.setmetatable(proxy,original);proxy:close()
 assert(not emptyNativeTargets.Error,emptyNativeTargets.Message or emptyNativeTargets.Error)
end
for _,value in ipairs({'one','absent','error','false'})do
 local r=run({ActiveAfterExit=value})
 assert(r.Error and r.Withheld and r.Deleted==0 and r.Withdrawals==1,'CombatIsActive '..value..' after exit was accepted')
end
local actionBeforeFirstTurn=run({BeforeTurnStarted=function(s,id)s.Emit('UsingSpell',id,'Shout_Dash','Shout','None',10)end})
assert(actionBeforeFirstTurn.Error and actionBeforeFirstTurn.Ends==0,'EndTurn issued after a previously observed action')
local afterFinishAction=run({OnFinish=function(s)s.Emit('UsingSpell',H,'Shout_Dash','Shout','None',99)end})
assert(afterFinishAction.Error and afterFinishAction.Withheld and afterFinishAction.Deleted==0,'late contradiction during finalization was accepted')
local baselineChanged=run({Relation=function(s)s.Actors[N].Health.Hp=19 end})
assert(baselineChanged.Error and baselineChanged.Message:find('NPC baseline changed',1,true))
local difference
for _,obs in ipairs(baselineChanged.Observations)do if obs.Phase=='npc-baseline-difference'then difference=obs.Snapshot;break end end
assert(difference,'NPC mismatch was rejected before publishing the differing observation')
assert(difference.Before.Value.Health[1]==20 and difference.Current.Value.Health[1]==19)
local hpDiff
for _,entry in ipairs(difference.Differences.Entries)do if entry.Path=='Health.1'then hpDiff=entry end end
assert(hpDiff and hpDiff.Before.State=='present' and hpDiff.Before.Value==20 and hpDiff.Current.Value==19)
for _,errors in ipairs({{PrintError=true},{JsonError=true}})do
 errors.Relation=function(s)s.Actors[N].Health.Hp=19 end
 local r=run(errors);assert(r.Error and r.Message:find('NPC baseline changed',1,true) and r.Deleted==0 and r.Ends==0)
end
local removedResource=run({Relation=function(s)s.Actors[N].ActionResources.Resources[BA]=nil end})
local absence=false
for _,obs in ipairs(removedResource.Observations)do if obs.Phase=='npc-baseline-difference'then
 for _,entry in ipairs(obs.Snapshot.Differences.Entries)do if entry.Path==('Resources.'..BA) and entry.Current.State=='absent'then absence=true end end
end end
assert(absence and removedResource.Error,'removed field was not represented as absent')
local manyDifferences=run({Relation=function(s)
 for i=1,24 do local key=string.format('%08x-2222-3333-4444-555555555555',i)
  s.Actors[N].ActionResources.Resources[key]={{ResourceUUID=key,Level=0,Amount=1,MaxAmount=1}}
 end
end})
local diagnosticCount=0
for _,obs in ipairs(manyDifferences.Observations)do if obs.Phase=='npc-baseline-difference'then
 diagnosticCount=diagnosticCount+1
 assert(obs.Snapshot.Differences.Complete==false and #obs.Snapshot.Differences.Entries==16)
end end
assert(manyDifferences.Error and diagnosticCount>=1 and diagnosticCount<=2,'difference diagnostics were unbounded')
-- A rules mod publishes a pool of the NPC some ticks after it exists: NPCReady of the scenario waits for it.
local deferredRulePool=run({Spawn=function(s)
 s.Actors[N].ActionResources.Resources[RULEPOOL]=nil
 s.Later(300,function()s.Actors[N].ActionResources.Resources[RULEPOOL]=rulePool()end)
end})
assert(not deferredRulePool.Error and deferredRulePool.RelationAt>=300,'hostile relation preceded the pool of the rules mod')
local missingRulePool=run({Spawn=function(s)s.Actors[N].ActionResources.Resources[RULEPOOL]=nil end})
assert(missingRulePool.Error=='fixture-readiness-timeout' and missingRulePool.Now>=5000 and missingRulePool.RelationAt==nil
 and not missingRulePool.EnterCalls and missingRulePool.Ends==0 and missingRulePool.Deleted==1,'an absent pool of the rules mod did not wait safely to timeout')
for _,shape in ipairs({'empty','duplicate','level','amount','capacity','missing','type','getter'})do
 local r=run({Spawn=function(s)
  local rows=s.Actors[N].ActionResources.Resources[RULEPOOL]
  if shape=='empty'then s.Actors[N].ActionResources.Resources[RULEPOOL]={}
  elseif shape=='duplicate'then rows[2]=copy(rows[1])
  elseif shape=='level'then rows[1].Level=1
  elseif shape=='amount'then rows[1].Amount=0
  elseif shape=='capacity'then rows[1].MaxAmount=2
  elseif shape=='missing'then rows[1].Amount=nil
  elseif shape=='type'then rows[1].Amount='1'
  else rows[1].MaxAmount=nil;setmetatable(rows[1],{__index=function()error('resource getter failed')end})end
 end})
 assert(r.Error and r.RelationAt==nil and not r.EnterCalls and r.Ends==0,'a contradictory pool of the rules mod, '..shape..', was accepted')
end
-- Without NPCReady the NPC only has to stay unchanged for 600 ms, so what comes late moves the start.
local steady=run({NoReady=true})
assert(not steady.Error and steady.RelationAt>=600,'the fight began before the NPC had been steady')
local lateRows=run({NoReady=true,Spawn=function(s)
 s.Later(400,function()s.Actors[N].ActionResources.Resources[X]={{ResourceUUID=X,Level=0,Amount=1,MaxAmount=1}}end)
end})
assert(not lateRows.Error and lateRows.RelationAt>=1000 and lateRows.RelationAt>steady.RelationAt,'a late pool did not restart the wait')
local restless=run({NoReady=true,Spawn=function(s)
 local pool={ResourceUUID=X,Level=0,Amount=1,MaxAmount=1};s.Actors[N].ActionResources.Resources[X]={pool}
 local function flicker()if s.Closing then return end;pool.Amount=1-pool.Amount;s.Later(300,flicker)end;flicker()
end})
assert(restless.Error=='fixture-readiness-timeout' and restless.RelationAt==nil and not restless.EnterCalls and restless.Deleted==1,
 'an NPC that never settles entered the fight')
local callbackChanged=run({ReadEntity=function(s,id)
 if id==N and s.Actors[N].Faction==NEUTRAL and s.Relation==nil then
  s.NeutralReads=(s.NeutralReads or 0)+1
  if s.NeutralReads==3 then s.Actors[N].ActionResources.Resources[RULEPOOL]=nil end
 end
end})
assert(callbackChanged.Error and callbackChanged.RelationAt==nil and not callbackChanged.EnterCalls and callbackChanged.Deleted==1,
 'resource missing in ready callback was captured as baseline')
local rulePoolAfterBaseline=run({Relation=function(s)s.Actors[N].ActionResources.Resources[RULEPOOL][1].MaxAmount=2 end})
assert(rulePoolAfterBaseline.Error and rulePoolAfterBaseline.Message:find('NPC baseline changed',1,true) and rulePoolAfterBaseline.Deleted==0,
 'the pool of the rules mod was excluded from the preserved baseline')
local resourceAppearedAfterBaseline=run({Relation=function(s)
 s.Actors[N].ActionResources.Resources[X]={{ResourceUUID=X,Level=0,Amount=1,MaxAmount=1}}
end})
assert(resourceAppearedAfterBaseline.Error and resourceAppearedAfterBaseline.Message:find('NPC baseline changed',1,true),
 'a new resource after baseline was accepted')
local cancelReadiness=run({Spawn=function(s)
 s.Actors[N].ActionResources.Resources[RULEPOOL]=nil;s.Later(200,s.Cancel)
end})
assert(cancelReadiness.Error=='cancelled' and cancelReadiness.Deleted==1 and cancelReadiness.RelationAt==nil and cancelReadiness.Ends==0)
-- The offending list must be logged before rejecting it, rather than logging Last.
local foreignIdentity=run({BeforeEntryEvents=function(s)
 s.Actors[X]={Uuid={EntityUuid=X},Exists=1,Player=0,Position={7,0,2},Combat=1,Fight=1,CombatParticipant={CombatHandle=s.Pool}}
 s.Pool.CombatState.Participants[#s.Pool.CombatState.Participants+1]={Uuid=X}
end})
local foreignObservation
for _,obs in ipairs(foreignIdentity.Observations)do if obs.Phase=='foreign-combat-participant'then foreignObservation=obs.Snapshot;break end end
assert(foreignObservation,'foreign participant was rejected without its current list')
assert(foreignObservation.ResolvedUUID==X and foreignObservation.Guid==C and #foreignObservation.Combats[1].Participants==3)
assert(foreignObservation.Reader=='EntityIdentity.Canonical(CombatState.Participants)')
assert(foreignObservation.Independent.UuidComponent.Value==X)
assert(foreignObservation.Independent.IsCharacter.Value==1 and foreignObservation.Independent.IsPlayer.Value==0)
assert(foreignObservation.Independent.CombatGuid.Value==C and foreignObservation.Independent.Position.Value[1]==7)
assert(foreignIdentity.Error and foreignIdentity.Withheld and foreignIdentity.Deleted==0 and foreignIdentity.Ends==0)
for _,failure in ipairs({'uuid','entity','position','print','json'})do
 local option={BeforeEntryEvents=function(s)
  s.Actors[X]={Uuid={EntityUuid=X},Exists=1,Player=0,Position={7,0,2},Combat=1,Fight=1,CombatParticipant={CombatHandle=s.Pool}}
  if failure=='uuid'then s.Actors[X].Uuid=nil;setmetatable(s.Actors[X],{__index=function(_,key)if key=='Uuid'then error('uuid getter failed')end end})end
  s.Pool.CombatState.Participants[#s.Pool.CombatState.Participants+1]={Uuid=X}
 end}
 if failure=='entity'then option.ReadEntity=function(_,id)if id==X then error('independent entity getter failed')end end end
 if failure=='position'then option.ReadPosition=function(_,id)if id==X then error('independent position failed')end end end
 if failure=='print'then option.PrintError=true end
 if failure=='json'then option.JsonError=true end
 local r=run(option)
 assert(r.Error and r.Message:find('foreign combat participant',1,true) and r.Withheld and r.Deleted==0 and r.Ends==0,
  'diagnostic failure changed the foreign-participant rejection: '..failure)
 local found,count=nil,0
 for _,obs in ipairs(r.Observations)do if obs.Phase=='foreign-combat-participant'then found=obs.Snapshot;count=count+1 end end
 assert(found and count<=2,'foreign diagnostic unbounded or absent')
 if failure=='uuid'then assert(found.Independent.UuidComponent.State=='error')end
 if failure=='entity'then assert(found.Independent.Entity.State=='error')end
 if failure=='position'then assert(found.Independent.Position.State=='error')end
end
local function addInspector(s)
 s.Actors[X]={Uuid={EntityUuid=X},Exists=1,Item=true,Player=0,Position={7,0,2},Fight=0,CombatParticipant={CombatHandle=s.Pool}}
 s.Pool.CombatState.Participants[#s.Pool.CombatState.Participants+1]={Uuid=X}
end
local inspector=run({BeforeEntryEvents=addInspector})
assert(not inspector.Error and inspector.Ends==1 and inspector.Deleted==1,'non-fighting scene item was treated as a third combat actor')
for _,call in ipairs(inspector.Calls)do assert(call.Actor~=X,'scene item mutated')end
local classified
for _,obs in ipairs(inspector.Observations)do
 local combats=obs.Snapshot and obs.Snapshot.Combats
 if combats and combats[1]and #combats[1].Participants==3 then classified=combats[1];break end
end
assert(classified and #classified.Actors==2 and classified.Classifications[X].CanFight.Value==0)
assert(classified.Classifications[X].IsCharacter.Value==0 and classified.Classifications[X].IsItem.Value==1 and classified.Classifications[X].CombatGuid.Value==C)
-- 'defended': a scene item only hit by the host still
-- fails without a consumer's SceneItemTarget.
for _,kind in ipairs({'fighting','nil','error','combat','changed','restored','turn','ended','spell','attack','defended'})do
 local option={BeforeEntryEvents=function(s)
  addInspector(s)
  if kind=='fighting'then s.Actors[X].Fight=1 end
  if kind=='combat'then s.Actors[X].ItemCombatGuid=H end
 end}
 if kind=='nil'or kind=='error'then option.ReadCanFight=function(s,id)
  if id==X then if kind=='error'then error('CanFight unreadable')end;return nil end
  return s.Actors[id].Fight
 end end
 if kind=='changed'then option.EndRequest=function(s)s.Actors[X].ItemCombatGuid=H end end
 if kind=='restored'then option.EndRequest=function(s)
  s.Actors[X].Fight=1;s.Emit('CombatStarted',C);s.Actors[X].Fight=0
 end end
 if kind=='turn'then option.EndRequest=function(s)s.Emit('TurnStarted',X)end end
 if kind=='ended'then option.EndRequest=function(s)s.Emit('TurnEnded',X)end end
 if kind=='spell'then option.EndRequest=function(s)s.Emit('UsingSpell',X,'Shout_Dash','Shout','None',1)end end
 if kind=='attack'then option.EndRequest=function(s)s.Emit('AttackedBy',H,X,X,'Physical',1,'Attack',1)end end
 if kind=='defended'then option.EndRequest=function(s)s.Emit('AttackedBy',X,H,H,'',0,'',1)end end
 local r=run(option)
 assert(r.Error and r.Assertions['combat-turns-no-unexpected-activity']==nil,'unsafe scene item accepted: '..kind)
 for _,call in ipairs(r.Calls)do assert(call.Actor~=X,'unsafe item mutated')end
end
local itemEntryAndExit=run({BeforeEntryEvents=addInspector,EndRequest=function(s)
 s.Emit('EnteredCombat',X,C);s.Emit('LeftCombat',X,C)
end})
assert(not itemEntryAndExit.Error,itemEntryAndExit.Message or itemEntryAndExit.Error)
for _,value in ipairs({'absent','error','contradictory'})do
 local r=run({BeforeEntryEvents=addInspector,ReadIsItem=function(s,id)
  if id==X then if value=='error'then error('IsItem unreadable')elseif value=='contradictory'then return 0 end;return nil end
  return 0
 end})
 assert(r.Error and r.Ends==0,'item identity '..value..' accepted')
end
local itemGuidAbsent=run({BeforeEntryEvents=addInspector,ItemGuidAbsent=true})
assert(itemGuidAbsent.Error and itemGuidAbsent.Ends==0,'absent item combat GUID accepted')
local itemTurnAfterLeaving=run({BeforeEntryEvents=addInspector,EndRequest=function(s)
 table.remove(s.Pool.CombatState.Participants,3);s.Emit('LeftCombat',X,C);s.Emit('TurnStarted',X)
end})
assert(itemTurnAfterLeaving.Error and itemTurnAfterLeaving.Assertions['combat-turns-no-unexpected-activity']==nil,
 'item turn after leaving participant list was forgotten')
-- Fight/Join follow only supported combinations, with readback before each step.
local sequence={}
for _,call in ipairs(success.Calls)do sequence[#sequence+1]=call.Name..':'..tostring(call.Value)end
assert(table.concat(sequence,',')=='SetCanFight:0,SetCanJoinCombat:0,SetFaction:'..NEUTRAL..',SetCanJoinCombat:1,SetCanFight:1,SetIndividualRelation:0,EnterCombat:nil,EndTurn:nil,SetCanFight:0,ClearIndividualRelation:nil,RequestDeleteTemporary:nil')
assert(success.Actors[N].Fight==0 and success.Actors[N].Join==1)
for _,call in ipairs(success.Calls)do
 if call.Name=='SetCanJoinCombat' and call.Value==0 then assert(call.Fight==0 and not call.Relation)end
 if call.Name=='SetCanFight' and call.Value==1 then assert(call.Join==1 and not call.Relation)end
 if call.Name=='SetIndividualRelation'then assert(call.Fight==1 and call.Join==1)end
end
for _,option in ipairs({{FlagDelay=true},{StatusAfterTurn=true},{RemovedBeforeScan=true},{SynchronousExit=true},{NPCFirst=true,StatusAfterTurn=true}})do
 local r=run(option);assert(not r.Error,r.Message or r.Error);assert(r.Ends==1 and r.Withdrawals==1 and r.Deleted==1)
 if option.FlagDelay then assert(r.RelationAt>=400,'hostility before sequential flag readback')end
end
-- Vanilla may remove TEMP during OnApply, without either status callback.
for _,optional in ipairs({'VanishUnapplied','NoHostile','NoApplied','NoRemoved'})do
 local r=run({[optional]=true})
 assert(not r.Error,r.Message or r.Error)
 assert(r.Ends==1 and r.Withdrawals==1 and r.Deleted==1,'optional TEMP blocked lifecycle: '..optional)
end
local persistentHostile=run({KeepHostile=true})
assert(persistentHostile.Error and persistentHostile.Withheld and persistentHostile.Deleted==0)
for _,kind in ipairs({'zero','string','owner','duplicate'})do
 local r=run({HostileRow=function(s,row)
  if kind=='zero'then row.StatusHandle=0 elseif kind=='string'then row.StatusHandle='567'
  elseif kind=='owner'then row.Owner=s.Actors[H]
  else s.Actors[N].ServerCharacter.StatusManager.Statuses[1]={StatusId=TEMP,StatusHandle=row.StatusHandle,Owner=s.Actors[N]}end
 end})
 assert(r.Error and r.Withheld and r.Ends==0 and r.Deleted==0,'invalid hostility identity '..kind..' accepted')
end
local initialHostile=run({Spawn=function(s)s.Actors[N].ServerCharacter.StatusManager.Statuses={{StatusId=TEMP,StatusHandle=567,Owner=s.Actors[N]}}end})
assert(initialHostile.Error and not initialHostile.RelationAt and initialHostile.Ends==0)
for _,kind in ipairs({'replaced','removed','duplicate-applied','cower'})do
 local r=run({EndRequest=function(s)
  local statuses=s.Actors[N].ServerCharacter.StatusManager.Statuses
  if kind=='replaced'then statuses[1].StatusHandle=568;s.Emit('TurnEnded',H);statuses[1].StatusHandle=567
  elseif kind=='removed'then s.Actors[N].ServerCharacter.StatusManager.Statuses={};s.Emit('StatusRemoved',N,TEMP,'00000000-0000-0000-0000-000000000000',1)
  elseif kind=='duplicate-applied'then s.Emit('StatusApplied',N,TEMP,H,1)
  else statuses[#statuses+1]={StatusId='ANIM_COWER',StatusHandle=568,Owner=s.Actors[N]};s.Emit('StatusApplied',N,'ANIM_COWER',N,1)end
 end})
 assert(r.Error and r.Assertions['combat-turns-no-unexpected-activity']==nil,'unexpected status transition accepted: '..kind)
end
local transientWithdrawal=run({Withdraw=function(s)
 s.Emit('CombatStarted',C)
end})
assert(not transientWithdrawal.Error,transientWithdrawal.Message or transientWithdrawal.Error)
local withdrawalCallbacks=run({StartBeforeEnd=true,BeforeEntryEvents=addInspector,Withdraw=function(s)
 s.Emit('TurnStarted',X);s.Emit('TurnEnded',s.CurrentTurn);s.Emit('TurnEnded',X)
end})
assert(not withdrawalCallbacks.Error,withdrawalCallbacks.Message or withdrawalCallbacks.Error)
assert(withdrawalCallbacks.Ends==1 and withdrawalCallbacks.Withdrawals==1 and withdrawalCallbacks.Deleted==1)
local autoEnd=run({Withdraw=function(s)s.Emit('TurnEnded',s.CurrentTurn)end})
assert(not autoEnd.Error,autoEnd.Message or autoEnd.Error);assert(autoEnd.Ends==1 and autoEnd.Withdrawals==1 and autoEnd.Deleted==1)
local seenAutoEnd
for _,obs in ipairs(autoEnd.Observations)do
 if obs.Phase=='native-event-before-validation' and obs.Snapshot.NativeEvent=='TurnEnded' and obs.Snapshot.WithdrawRequested then seenAutoEnd=obs.Snapshot end
end
assert(seenAutoEnd and seenAutoEnd.Actor.Value==N and seenAutoEnd.Classification.CanFight.Value==0)
local actionEvidence
for _,obs in ipairs(restoredAction.Observations)do
 if obs.Phase=='native-event-before-validation' and obs.Snapshot.NativeEvent=='UsingSpell'then actionEvidence=obs.Snapshot end
end
assert(actionEvidence and actionEvidence.Fields.Spell.Value=='Shout_Dash' and actionEvidence.Fields.Role.Value=='caster'
 and actionEvidence.Fields.Action.Value==1 and actionEvidence.Order.Complete and #actionEvidence.Order.Rows[1].Initiatives.Rows==2)
assert(#actionEvidence.Order.Rows[1].Groups.Rows==2 and actionEvidence.Order.Rows[1].Groups.Rows[1].Members.Rows[1].Actor.Value==H)
for _,failure in ipairs({'groups','initiative','json','print'})do
 local option={EndRequest=function(s)
  if failure=='groups'then s.Pool.TurnOrder=setmetatable({}, {__index=function()error('groups getter failed')end})
  elseif failure=='initiative'then s.Pool.CombatState.Initiatives=setmetatable({}, {__pairs=function()error('initiative iteration failed')end})end
  s.Emit('UsingSpell',N,'Shout_Dash','Shout','None',10)
 end}
 if failure=='json'then option.JsonError=true elseif failure=='print'then option.PrintError=true end
 local r=run(option);assert(r.Error and r.Assertions['combat-turns-no-unexpected-activity']==nil,'diagnostic failure accepted action: '..failure)
 local found
 for _,obs in ipairs(r.Observations)do if obs.Phase=='native-event-before-validation' and obs.Snapshot.NativeEvent=='UsingSpell'then found=obs.Snapshot end end
 assert(found and found.Actor.Value==N and found.Fields.Spell.Value=='Shout_Dash')
 if failure=='groups'then assert(found.Order.Rows[1].Groups.State=='error' and found.Order.Rows[1].Initiatives.Complete)end
 if failure=='initiative'then assert(found.Order.Rows[1].Initiatives.State=='error' and found.Order.Rows[1].Groups.Complete)end
end
local boundedOrders=run({BeforeEntryEvents=function(s)
 for i=1,20 do
  s.Pool.CombatState.Initiatives[{Uuid=string.format('%08x-2222-3333-4444-555555555555',i)}]=i
 end
 for i=3,10 do s.Pool.TurnOrder.CurrentGroups[i]={Team=C,Participant=N,Round=1,IsPlayer=false,Initiative=9,Members={}}end
end})
assert(not boundedOrders.Error,boundedOrders.Message or boundedOrders.Error)
local boundedOrderSeen
for _,obs in ipairs(boundedOrders.Observations)do
 if obs.Phase=='native-event-before-validation'then
  local row=obs.Snapshot.Order.Rows[1]
  assert(not row.Initiatives.Complete and row.Initiatives.Truncated and #row.Initiatives.Rows==16)
  assert(not row.Groups.Complete and row.Groups.Truncated and #row.Groups.Rows==8)
  boundedOrderSeen=true
 end
end
assert(boundedOrderSeen,'order diagnostic absent')
for _,option in ipairs({{JsonError=true},{PrintError=true}})do
 local r=run(option);assert(not r.Error,r.Message or r.Error);assert(r.Ends==1 and r.Withdrawals==1 and r.Deleted==1)
 if option.JsonError then
  local logs=table.concat(r.Prints,'\n')
  assert(logs:find('native-event=TurnStarted actor='..H,1,true) and logs:find('character=1 item=0 fight=1',1,true),
   'JSON failure erased the fixed event summary')
 end
end
local attackData=run({EndRequest=function(s)s.Emit('AttackedBy',N,H,H,nil,nil,nil,7)end})
assert(attackData.Error)
local attackCaptured
for _,obs in ipairs(attackData.Observations)do
 if obs.Phase=='native-event-before-validation' and obs.Snapshot.NativeEvent=='AttackedBy'then
  local row=obs.Snapshot
  assert(row.Fields.DamageType.State=='absent' and row.Fields.Amount.State=='absent' and row.Fields.Cause.State=='absent')
  assert(row.Fields.Action.Value==7 and row.Fields.Role.State=='present' and row.Fields.Defender.Value==N)
  attackCaptured=true
 end
end
assert(attackCaptured,'AttackedBy identity/absence lost before rejection')
local signedStatusHandle=run({HostileRow=function(_,row)row.StatusHandle=-567 end})
assert(not signedStatusHandle.Error,signedStatusHandle.Message or signedStatusHandle.Error)
local replacementAtRemoval=run({Withdraw=function(s)
 local row=s.Actors[N].ServerCharacter.StatusManager.Statuses[1]
 row.StatusHandle=568;s.Emit('StatusRemoved',N,TEMP,'00000000-0000-0000-0000-000000000000',71);row.StatusHandle=567
end})
assert(replacementAtRemoval.Error and replacementAtRemoval.Assertions['combat-turns-no-unexpected-activity']==nil,
 'replacement visible only in removal callback was forgotten')
for _,reject in ipairs({false,true})do
 local r=run({EventOverflow=true,EndRequest=reject and function(s)s.Emit('UsingSpell',N,'Shout_Dash','Shout','None',9)end or nil})
 if reject then assert(r.Error and not r.Assertions['combat-turns-no-unexpected-activity'])else assert(not r.Error,r.Message or r.Error)end
 local reduced
 for _,obs in ipairs(r.Observations)do
  if obs.Phase=='native-event-before-validation' and obs.Snapshot.DetailOmitted then
   reduced=obs.Snapshot
   assert(reduced.Actor.State=='present' and reduced.NativeEvent and reduced.Classification.IsCharacter.Value==1)
   assert(reduced.ExpectedCombat==C and reduced.Fields.Role.State)
  end
 end
 assert(reduced,'overflow erased original native event identity')
end
local secondTurnApplied=run({SecondTurnApplied=true})
assert(not secondTurnApplied.Error,secondTurnApplied.Message or secondTurnApplied.Error)
assert(secondTurnApplied.DeliveredApplied and secondTurnApplied.Ends==1 and secondTurnApplied.Withdrawals==1 and secondTurnApplied.Deleted==1)
-- Optional TEMP keeps its first identity after absence; no second instance or reappearance.
for _,handle in ipairs({567,568})do
 local r=run({VanishUnapplied=true,EndRequest=function(s)
  s.Actors[N].ServerCharacter.StatusManager.Statuses={{StatusId=TEMP,StatusHandle=handle,Owner=s.Actors[N]}}
  s.Emit('CombatStarted',C)
  s.Actors[N].ServerCharacter.StatusManager.Statuses={}
 end})
 assert(r.Error and not r.Assertions['combat-turns-no-unexpected-activity'],'TEMP reappearance accepted')
 assert(r.Message:find('temporary hostility reappeared',1,true),r.Message)
end
local optionalRemoved=run({NoApplied=true,NoRemoved=true,EndRequest=function(s)
 s.Actors[N].ServerCharacter.StatusManager.Statuses={};s.Emit('StatusRemoved',N,TEMP,'00000000-0000-0000-0000-000000000000',73)
end})
assert(not optionalRemoved.Error,optionalRemoved.Message or optionalRemoved.Error)
local appliedAfterRemoved=run({NoApplied=true,NoRemoved=true,EndRequest=function(s)
 s.Actors[N].ServerCharacter.StatusManager.Statuses={};s.Emit('StatusRemoved',N,TEMP,'00000000-0000-0000-0000-000000000000',73);s.Emit('StatusApplied',N,TEMP,H,74)
end})
assert(appliedAfterRemoved.Error and not appliedAfterRemoved.Assertions['combat-turns-no-unexpected-activity'])
local transient=run({VanishUnapplied=true})
assert(not transient.Error,transient.Message or transient.Error)
local visible,absent
for _,obs in ipairs(transient.Observations)do
 if obs.Phase=='temporary-hostility-before-comparison'then
  local row=obs.Snapshot
  if #row.Rows==1 then
   visible=true
   assert(row.Rows[1].Started.Value==false and row.Rows[1].RequestDelete.Value==true)
   assert(row.HasActiveStatus.Value==0 and row.HasAppliedStatus.Value==1)
  elseif visible then absent=true;assert(row.HasActiveStatus.Value==0 and row.HasAppliedStatus.Value==0)end
 end
end
assert(visible and absent,'TEMP transition diagnostics lost')
for _,kind in ipairs({'getter','active','applied','nil','json','print','overflow'})do
 local option={VanishUnapplied=true}
 if kind=='getter'then option.HostileRow=function(_,row)row.ForceFailStatus=nil;setmetatable(row,{__index=function(_,key)if key=='ForceFailStatus'then error('flag getter failed')end end})end
 elseif kind=='active'then option.ReadActive=function()error('active query failed')end
 elseif kind=='applied'then option.ReadApplied=function()error('applied query failed')end
 elseif kind=='nil'then option.ReadActive=function()return nil end;option.ReadApplied=function()return nil end
 elseif kind=='json'then option.JsonError=true
 elseif kind=='print'then option.PrintError=true
 else option.TemporaryOverflow=true end
 local r=run(option);assert(not r.Error,r.Message or r.Error);assert(r.Ends==1 and r.Deleted==1)
 local count,seen=0
 for _,obs in ipairs(r.Observations)do
  if obs.Phase=='temporary-hostility-before-comparison'then
   count=count+1;local row=obs.Snapshot
   if #row.Rows==1 then
    seen=true
    if kind=='getter'then assert(row.Rows[1].ForceFailStatus.State=='error' and row.Rows[1].Started.Value==false)end
    if kind=='active'then assert(row.HasActiveStatus.State=='error' and row.HasAppliedStatus.Value==1)end
    if kind=='applied'then assert(row.HasAppliedStatus.State=='error' and row.HasActiveStatus.Value==0)end
    if kind=='nil'then assert(row.HasActiveStatus.State=='absent' and row.HasAppliedStatus.State=='absent')end
   end
  end
 end
 assert(seen and count<=8,'TEMP diagnostic missing or unbounded')
 if kind=='overflow' or kind=='json'then assert(table.concat(r.Prints,'\n'):find('temporary-hostility actor='..N..' rows=1 detail-unavailable',1,true))end
end
-- BG3 may deliver the second start before the requested first end.
for _,option in ipairs({{StartBeforeEnd=true},{StartBeforeEnd=true,NPCFirst=true},{StartBeforeEnd=true,SynchronousEnd=true}})do
 local r=run(option);assert(not r.Error,r.Message or r.Error)
 assert(r.Ends==1 and r.Withdrawals==1 and r.Deleted==1)
end
local earlyWithoutEnd=run({StartBeforeEnd=true,NoEnd=true})
assert(earlyWithoutEnd.Error and earlyWithoutEnd.Withheld and earlyWithoutEnd.Ends==1 and earlyWithoutEnd.Withdrawals==0 and earlyWithoutEnd.Deleted==0)
local secondWithoutRequest=run({SecondBeforeRequest=true})
assert(secondWithoutRequest.Error and secondWithoutRequest.Ends==0)
assert(secondWithoutRequest.Withdrawals==1 and secondWithoutRequest.Deleted==1,'an unrequested second turn kept the owned combat')
assert(secondWithoutRequest.Message:find('next turn without requested end',1,true),secondWithoutRequest.Message)
for _,kind in ipairs({'duplicate-start','wrong-end','duplicate-end','combat'})do
 local r=run({StartBeforeEnd=true,AfterEarlyStart=function(s,first)
  if kind=='duplicate-start'then s.Emit('TurnStarted',N)
  elseif kind=='wrong-end'then s.Emit('TurnEnded',N)
  elseif kind=='duplicate-end'then s.Emit('TurnEnded',first)
  else s.Pool.CombatState.MyGuid=X end
 end})
 assert(r.Error and not r.Assertions['combat-turns-no-unexpected-activity'],'invalid joined events accepted: '..kind)
 assert(r.Ends==1,'another EndTurn requested: '..kind)
end
local cancelledEarly=run({StartBeforeEnd=true,AfterEarlyStart=function(s)s.Cancel()end})
assert(cancelledEarly.Error=='cancelled' and cancelledEarly.Ends==1 and cancelledEarly.Withdrawals==1 and cancelledEarly.Deleted==1)
for _,option in ipairs({{NPCFirst=true},{SynchronousExit=true},{StartBeforeEnd=true,NPCFirst=true}})do
 option.BeforeEntryEvents=addInspector
 option.Withdraw=function(s)s.Emit('TurnStarted',X);s.Emit('TurnEnded',s.CurrentTurn);s.Emit('TurnEnded',X)end
 local r=run(option);assert(not r.Error,r.Message or r.Error);assert(r.Ends==1 and r.Deleted==1)
 local done
 for _,obs in ipairs(r.Observations)do if obs.WithdrawalEvents and #obs.WithdrawalEvents==3 then done=obs end end
 assert(done and #done.WithdrawalEvents==3)
 assert(done.WithdrawalEvents[1].SceneItem and not done.WithdrawalEvents[2].SceneItem and done.WithdrawalEvents[3].SceneItem)
end
-- No optional closure callback, or either item callback alone, still drains.
for _,name in ipairs({'TurnStarted','TurnEnded'})do
 local r=run({BeforeEntryEvents=addInspector,Withdraw=function(s)s.Emit(name,X)end})
 assert(not r.Error,r.Message or r.Error);assert(r.Ends==1 and r.Deleted==1)
end
for _,kind in ipairs({'duplicate-start','duplicate-item-end','duplicate-actor-end','first-end','item-action','actor-action','timeout','item-fight','item-character','item-guid','item-unclassified','npc-fight','after-ended'})do
 local r=run({BeforeEntryEvents=kind~='item-unclassified' and addInspector or nil,Withdraw=function(s)
  if kind=='duplicate-start'then s.Emit('TurnStarted',X);s.Emit('TurnStarted',X)
  elseif kind=='duplicate-item-end'then s.Emit('TurnEnded',X);s.Emit('TurnEnded',X)
  elseif kind=='duplicate-actor-end'then s.Emit('TurnEnded',s.CurrentTurn);s.Emit('TurnEnded',s.CurrentTurn)
  elseif kind=='first-end'then s.Emit('TurnEnded',s.FirstTurn)
  elseif kind=='item-action'then s.Emit('UsingSpell',X,'Shout_Dash','Shout','None',10)
  elseif kind=='actor-action'then s.Emit('UsingSpell',s.CurrentTurn,'Shout_Dash','Shout','None',10)
  elseif kind=='timeout'then s.Emit('CombatTurnTimedOut',X)
  elseif kind=='item-fight'then s.Actors[X].Fight=1;s.Emit('TurnStarted',X);s.Actors[X].Fight=0
  elseif kind=='item-character'then s.Actors[X].Item=false;s.Emit('TurnStarted',X);s.Actors[X].Item=true
  elseif kind=='item-guid'then s.Actors[X].ItemCombatGuid=H;s.Emit('TurnStarted',X);s.Actors[X].ItemCombatGuid=nil
  elseif kind=='item-unclassified'then addInspector(s);s.Emit('TurnStarted',X)
  elseif kind=='npc-fight'then s.Actors[N].Fight=1;s.Emit('TurnEnded',s.CurrentTurn);s.Actors[N].Fight=0
  else s.Emit('CombatEnded',C);s.Emit('TurnStarted',X)end
 end})
 assert(r.Error and not r.Assertions['combat-turns-no-unexpected-activity'],'invalid withdrawal callback accepted: '..kind)
 assert(r.Ends==1,'withdrawal generated another EndTurn: '..kind)
end
for _,kind in ipairs({'nil','error'})do
 local r=run({BeforeEntryEvents=addInspector,ReadIsItem=function(s,id)
  if id==X and s.Withdrawals>0 then if kind=='error'then error('withdrawal item query failed')end;return nil end
  return s.Actors[id] and s.Actors[id].Item and 1 or 0
 end,Withdraw=function(s)s.Emit('TurnEnded',X)end})
 assert(r.Error and not r.Assertions['combat-turns-no-unexpected-activity'],'unreadable item accepted')
end
local function detachCurrent(s)
 local id=s.CurrentTurn;local a=s.Actors[id]
 a.Combat=0;a.CombatParticipant=nil;a.TurnBased.IsInCombat_M=false;a.TurnBased.IsActiveCombatTurn=false
 for i=#s.Pool.CombatState.Participants,1,-1 do
  if s.Pool.CombatState.Participants[i].Uuid==id then table.remove(s.Pool.CombatState.Participants,i)end
 end
end
-- The second actor is detached before its optional withdrawal end.
for _,npcFirst in ipairs({false,true})do
 local r=run({NPCFirst=npcFirst,StartBeforeEnd=true,BeforeEntryEvents=addInspector,Withdraw=function(s)
  detachCurrent(s);s.Emit('TurnStarted',X);s.Emit('TurnEnded',s.CurrentTurn);s.Emit('TurnEnded',X)
 end})
 assert(not r.Error,r.Message or r.Error)
 assert(r.Ends==1 and r.Withdrawals==1 and r.Deleted==1 and r.Assertions['combat-turns-no-unexpected-activity'])
end
local lateHistoricalApplied=run({NPCFirst=true,StartBeforeEnd=true,VanishUnapplied=true,BeforeEntryEvents=addInspector,Withdraw=function(s)
 detachCurrent(s);s.Emit('TurnStarted',X);s.Emit('TurnEnded',s.CurrentTurn);s.Emit('TurnEnded',X)
 s.Later(50,function()s.Emit('StatusApplied',N,TEMP,'00000000-0000-0000-0000-000000000000',-1);s.Emit('StatusRemoved',N,TEMP,'00000000-0000-0000-0000-000000000000',-1)end)
end})
assert(not lateHistoricalApplied.Error,lateHistoricalApplied.Message or lateHistoricalApplied.Error)
assert(lateHistoricalApplied.Ends==1 and lateHistoricalApplied.Withdrawals==1 and lateHistoricalApplied.Deleted==1)
local historicalEvent
for _,obs in ipairs(lateHistoricalApplied.Observations)do
 for _,event in ipairs(obs.Events or{})do if event.Association then historicalEvent=event end end
end
assert(historicalEvent and historicalEvent.Association=='pre-withdrawal-history' and historicalEvent.HistoricalHandle=='567' and historicalEvent.Handle==nil)
for _,kind in ipairs({'combat-one','combat-nil','participant-remains','guid-foreign','guid-error','guid-invalid','guid-null','duplicate','new-pool','pool-error'})do
 local r=run({NPCFirst=true,StartBeforeEnd=true,
  ReadCombatGuid=function(s,id)
   if s.GuidOverride and id==s.CurrentTurn then
    if kind=='guid-error'then error('withdrawal GUID unreadable')end
    if kind=='guid-foreign'then return X end
    if kind=='guid-invalid'then return false end
    if kind=='guid-null'then return '00000000-0000-0000-0000-000000000000'end
    return nil
   end
   return s.Actors[id].Combat==1 and C or nil
  end,
  Withdraw=function(s)
   local a=s.Actors[s.CurrentTurn];detachCurrent(s);s.GuidOverride=true
   if kind=='combat-one'then a.Combat=1
   elseif kind=='combat-nil'then a.Combat=nil
   elseif kind=='participant-remains'then s.Pool.CombatState.Participants[#s.Pool.CombatState.Participants+1]=a
   elseif kind=='new-pool'then s.Pool.CombatState.MyGuid=X
   elseif kind=='pool-error'then s.Pool.CombatState.Participants=nil end
   s.Emit('TurnEnded',s.CurrentTurn)
   if kind=='duplicate'then s.Emit('TurnEnded',s.CurrentTurn)end
  end})
 assert(r.Error and not r.Assertions['combat-turns-no-unexpected-activity'],'uncorroborated detached end accepted: '..kind)
 assert(r.Ends==1 and r.Withdrawals==1,'another turn/withdrawal requested: '..kind)
end
for _,kind in ipairs({'no-history','not-absent-before-withdrawal','reappeared','replaced','duplicate','removed-first','unreadable-statuses'})do
 local r=run({VanishUnapplied=kind~='not-absent-before-withdrawal',NoHostile=kind=='no-history',NoApplied=true,NoRemoved=true,Withdraw=function(s)
  local a=s.Actors[N]
  if kind=='reappeared' or kind=='replaced'then a.ServerCharacter.StatusManager.Statuses={{StatusId=TEMP,StatusHandle=kind=='replaced'and 568 or 567,Owner=a}}
  elseif kind=='unreadable-statuses'then a.ServerCharacter.StatusManager.Statuses=nil
  elseif kind=='removed-first'then s.Emit('StatusRemoved',N,TEMP,'00000000-0000-0000-0000-000000000000',73)end
  s.Emit('StatusApplied',N,TEMP,H,74)
  if kind=='duplicate'then s.Emit('StatusApplied',N,TEMP,H,74)end
 end})
 assert(r.Error and not r.Assertions['combat-turns-no-unexpected-activity'],'invalid late TEMP callback accepted: '..kind)
 assert(r.Ends==1 and r.Withdrawals==1)
end
local sharedClock=run({RequireAgain=true});assert(not sharedClock.Error,sharedClock.Message or sharedClock.Error)
-- The same scenario now crosses the extracted interface, including reentrant
-- native entry/end/exit. Tokens carry no caller-controlled identity or counters.
for _,npcFirst in ipairs({false,true})do
 local seen={}
 local r=run({NPCFirst=npcFirst,AutoEntry=true,SynchronousFirst=true,SynchronousEnd=true,SynchronousExit=true,DeferClockReady=true,
  ClockReady=function(state,clock,name,token,info)
   if name=='Enter' or name=='Advance'then
    assert(type(token)=='table' and next(token)==nil)
    assert(info.Combat==C and info.Actor==(name=='Enter'and(npcFirst and N or H)or(npcFirst and H or N)))
    assert(info.ActorOrdinal==1 and info.Sequence==(name=='Enter'and 1 or 2))
    assert(info.RoundEvidence and info.RoundEvidence.Complete)
    seen[#seen+1]=token
    -- Neither changing the public copy nor adding fields to the token changes
    -- the private identity used by the following real operation.
    info.Actor=X;info.Sequence=99;info.RoundEvidence.Rows={};token.Actor=X;token.Sequence=99
   end
  end})
 assert(not r.Error,r.Message or r.Error)
 assert(#seen==2 and seen[1]~=seen[2] and r.Ends==1 and r.Withdrawals==1 and r.Deleted==1)
end
for _,kind in ipairs({'second-advance','forged','early-withdraw','used'})do
 local first,rejected,rejectedCallback
 local r=run({DeferClockReady=true,ClockReady=function(state,clock,name,token)
  if name=='Enter'then
   first=token
   if kind=='forged'then rejected=not pcall(clock.Advance,clock,{},function()error('forged callback')end)
   elseif kind=='early-withdraw'then rejected=not pcall(clock.Withdraw,clock,token,function()error('early withdrawal callback')end)end
  elseif name=='Advance'then
   if kind=='used'then rejected=not pcall(clock.Advance,clock,first,function()error('replayed callback')end)
   elseif kind=='second-advance' and rejected==nil then
    rejected=not pcall(clock.Advance,clock,token,function()rejectedCallback=true;error('extra handoff callback')end)
    state.Later(1,function()state.Emit('CombatStarted',C)end)
   end
  end
 end})
 assert(rejected,'invalid token/operation was accepted: '..kind)
 assert(r.Ends<=1 and r.Withdrawals<=1,'invalid operation generated another mutation: '..kind)
 assert(not rejectedCallback,'rejected operation retained its callback')
 assert(not r.Error,r.Message or r.Error)
end
for _,value in ipairs({'false','nil','error'})do
 local r=run({ValidateActors=function(snapshot,phase,validate)
  if phase=='prepared'then
   if value=='error'then error('caller actor validator failed')end
   if value=='false'then return false end
   return nil
  end
  return validate(snapshot,phase)
 end})
 assert(r.Error and r.Ends==0 and not r.EnterCalls,'actor validator accepted '..value)
 local activity=run({EndRequest=function(state)state.Emit('UsingSpell',H,'Shout_Dash','Shout','None',7)end,
  ValidateActivity=function(event)
   assert(event.Actor==H and event.Detail.NativeEvent=='UsingSpell')
   if value=='error'then error('caller activity validator failed')end
   if value=='false'then return false end
   return nil
  end})
 assert(activity.Error and not activity.Assertions['combat-turns-no-unexpected-activity'],'activity validator accepted '..value)
end
local independentCopies=run({ValidateActors=function(snapshot,phase,validate)
 local accepted=validate(snapshot,phase)
 snapshot.Host.Resources={};snapshot.Host.Actor=X
 if snapshot.HostBefore then snapshot.HostBefore.Actor=X end
 if snapshot.NPC then snapshot.NPC.Health[1]=0 end
 return accepted
end})
assert(not independentCopies.Error,independentCopies.Message or independentCopies.Error)
assert(independentCopies.Ends==1 and independentCopies.Deleted==1)
for _,field in ipairs({'owner','faction','casting','inspector'})do
 local r=run({ValidateActors=function()return true end,ValidateActivity=function()return true end,
  EndRequest=function(state)
   if field=='owner'then state.Actors[H].User=999
   elseif field=='faction'then state.Actors[N].Faction=HERO
   elseif field=='casting'then state.Actors[N].SpellCastIsCasting={}
   else addInspector(state);state.Emit('TurnStarted',X)end
  end})
 assert(r.Error and not r.Assertions['combat-turns-no-unexpected-activity'],'caller waived clock ownership: '..field)
end
local function multiple(count, callback)
 return function(context, env, state)
  local clock=env.Ext.Require('Server/CombatTurnClock.lua').Create(context,context:CreateFixture(),{
   MaxHandoffs=count,TimeoutMs=30000,ValidateActors=function()return true end,ValidateActivity=function()return false end})
  local advances=0
  local function turn(token,info)
   assert(info.Sequence==advances+1 and info.ActorOrdinal==math.floor(advances/2)+1)
   if callback then callback(state,clock,advances,token,info)end
   if advances<count then advances=advances+1;clock:Advance(token,turn)
   else clock:Withdraw(token,function(report)
    assert(report.EndCount==count and report.EndRequested==count and #report.Handoffs==count)
    context:Finish()
   end)end
  end
  clock:Prepare(function()clock:Enter(turn)end)
 end
end
-- Six handoffs serve a scenario that sees a status of its next turn end: five ends, plus one
-- when turn 6 is the NPC's so it withdraws from a host turn. Each one adds an
-- EndTurn mutation: five preparation calls, relation, entry, N EndTurn,
-- withdrawal and relation cleanup make 9 + N, so the call budget follows N.
-- Eight serve four source turns that really end, with the NPC's end after each.
for _,count in ipairs({2,3,4,5,6,7,8})do
 for _,npcFirst in ipairs({false,true})do
  for _,startFirst in ipairs({false,true})do
   local r=run({NPCFirst=npcFirst,StartBeforeEnd=startFirst,Program=multiple(count),Withdraw=function(s)s.Emit('TurnEnded',s.CurrentTurn)end})
   assert(not r.Error,r.Message or r.Error);assert(r.Ends==count and r.Withdrawals==1 and r.Deleted==1)
   local mutations=0;for _,call in ipairs(r.Calls)do if call.Name~='RequestDeleteTemporary'then mutations=mutations+1 end end
   assert(mutations==9+count,'unexpected mutation count for '..count..' handoffs: '..mutations)
  end
 end
end
for _,count in ipairs({3,6,8})do
 local limited=run({Program=multiple(count,function(s,clock,n,token)
  if n==count then
   local called=false;assert(not pcall(clock.Advance,clock,token,function()called=true end));assert(not called)
  end
 end)})
 assert(not limited.Error,limited.Message or limited.Error)
end
for _,count in ipairs({0,9,2.5})do
 local refused=run({Program=function(context,env)
  local ok,err=pcall(env.Ext.Require('Server/CombatTurnClock.lua').Create,context,context:CreateFixture(),{
   MaxHandoffs=count,TimeoutMs=30000,ValidateActors=function()return true end,ValidateActivity=function()return false end})
  assert(not ok and tostring(err):find('invalid handoff budget',1,true),'handoff budget accepted: '..tostring(count))
  context:Finish()
 end})
 assert(not refused.Error and refused.Ends==0 and not refused.EnterCalls,'refused budget still ran: '..tostring(count))
end
for _,order in ipairs({{'TurnStarted','TurnEnded'},{'TurnEnded','TurnStarted'}})do
 local r=run({BeforeEntryEvents=addInspector,Program=multiple(3),EndRequest=function(s)
  s.Emit(order[1],X);s.Emit(order[2],X)
 end})
 assert(not r.Error,r.Message or r.Error);assert(r.Ends==3 and r.Deleted==1)
end
for _,kind in ipairs({'duplicate','unpaired','action','classification','foreign-guid','wrong-actor'})do
 local r=run({BeforeEntryEvents=addInspector,Program=multiple(3),EndRequest=function(s,id)
  if kind=='duplicate'then s.Emit('TurnStarted',X);s.Emit('TurnStarted',X)
  elseif kind=='unpaired'then s.Emit('TurnStarted',X)
  elseif kind=='action'then s.Emit('UsingSpell',X,'Shout_Dash','Shout','None',7)
  elseif kind=='classification'then s.Actors[X].Fight=1;s.Emit('TurnStarted',X)
  elseif kind=='foreign-guid'then s.Actors[X].ItemCombatGuid=H;s.Emit('TurnStarted',X)
  else s.Emit('TurnEnded',id==H and N or H)end
 end})
 assert(r.Error and r.Ends==1,'invalid multi-handoff accepted: '..kind)
end
-- A validator refused the host late in the scenario, when the routine
-- budget of 32 lines was spent, and nothing said which field had changed.
do
 local r=run({Program=function(context,env,state)
  local clock=env.Ext.Require('Server/CombatTurnClock.lua').Create(context,context:CreateFixture(),{MaxHandoffs=8,TimeoutMs=30000,
   ValidateActors=function(v)if v.HostBefore and #v.Host.Statuses~=#v.HostBefore.Statuses then error('host state changed')end;return true end,
   ValidateActivity=function()return false end})
  local advances=0
  local function turn(token)
   advances=advances+1
   if advances==8 then state.Actors[H].ServerCharacter.StatusManager.Statuses={{StatusId='WET',StatusHandle=77,Owner=state.Actors[H]}}end
   clock:Advance(token,turn)
  end
  clock:Prepare(function()clock:Enter(turn)end)
 end})
 assert(r.Error and r.Message:find('host state changed',1,true),tostring(r.Message))
 local routine,named=0,{}
 for _,row in ipairs(r.Observations)do if row.Module=='CombatTurnClock'then
  if row.Phase=='host-baseline-difference'then named[#named+1]=row else routine=routine+1 end
 end end
 assert(routine>=32,'the case must spend the routine budget: '..routine)
 assert(#named>=1 and #named<=2,'the refused host was not published within its budget: '..#named)
 local statuses=named[1].Snapshot.Statuses
 assert(#statuses.Appeared==1 and statuses.Appeared[1]=='WET' and #statuses.Gone==0,'the new status is not named')
 -- The error that ends the run says it too: "some state changed" is not enough to act on.
 assert(r.Message:find('host changed: +WET',1,true),'the error does not name the change: '..r.Message)
end
-- BG3 marks both creatures of a fight in melee reach with FLANKED as soon as they are
-- enemies. A consumer that compares whole snapshots never sees it, and anything else still ends
-- the run. The mark of the finished fight holds the cleanup until it is gone.
for _,case in ipairs({{},{Foreign=true},{Lasting=true},{Baseline=true}})do
 local function mark(state,on)
  for _,id in ipairs({H,N})do
   local actor=state.Actors[id]
   if actor and actor.ServerCharacter then
    local kept={}
    for _,row in ipairs(actor.ServerCharacter.StatusManager.Statuses)do if row.StatusId~='FLANKED' and row.StatusId~='WET'then kept[#kept+1]=row end end
    if on then kept[#kept+1]={StatusId='FLANKED',StatusHandle=id==H and 77 or 78,Owner=actor}end
    if on and case.Foreign then kept[#kept+1]={StatusId='WET',StatusHandle=79,Owner=actor}end
    actor.ServerCharacter.StatusManager.Statuses=kept
   end
  end
 end
 local function equal(a,b)
  if type(a)~='table'or type(b)~='table'then return a==b end
  for k,v in pairs(a)do if not equal(v,b[k])then return false end end
  for k in pairs(b)do if a[k]==nil then return false end end
  return true
 end
 local r=run({Relation=function(state)mark(state,not case.Baseline)end,Program=function(context,env,state)
  if case.Baseline then mark(state,true)end
  local clock=env.Ext.Require('Server/CombatTurnClock.lua').Create(context,context:CreateFixture(),{MaxHandoffs=1,TimeoutMs=30000,
   ValidateActors=function(v)
    for _,role in ipairs({'Host','NPC'})do if v[role]and v[role..'Before']then assert(equal(v[role],v[role..'Before']),role..' differs')end end
    return true
   end,ValidateActivity=function()return false end})
  clock:Prepare(function()clock:Enter(function(first)clock:Advance(first,function(token)
   clock:Withdraw(token,function()if not case.Lasting then mark(state,false)end;context:Finish()end)
  end)end)end)
 end})
 if case.Foreign then assert(r.Error and r.Message:find('Host differs',1,true) and r.Message:find('host changed: +WET',1,true)
   and not r.Message:find('FLANKED',1,true),'a foreign status beside the mark: '..tostring(r.Message))
 elseif case.Baseline then assert(r.Error and r.Message:find('-FLANKED',1,true),'a baseline mark that left was hidden: '..tostring(r.Message))
 elseif case.Lasting then assert(r.Error=='cleanup-check' and not r.Message,'the lasting mark did not hold the cleanup: '..tostring(r.Error)..tostring(r.Message))
 else assert(not r.Error,'the melee mark ended the run: '..tostring(r.Message or r.Error))end
end
-- The host is given back some ticks after the cleanup asked for it: the check reads it again, and
-- one that stays different ends the run with the row that differs. The statuses that a passive renews
-- come back with new handles when the cleanup takes a lent passive away.
do
 local MI='EXAMPLE_FEAT_SPELL'
 local function equal(a,b)
  if type(a)~='table'or type(b)~='table'then return a==b end
  for k,v in pairs(a)do if not equal(v,b[k])then return false end end
  for k in pairs(b)do if a[k]==nil then return false end end
  return true
 end
 local function returning(change,answersFalse)
  return run({Program=function(context,env,state)
   local host=state.Actors[H]
   host.ServerCharacter.StatusManager.Statuses={{StatusId=MI,StatusHandle=40,Owner=host},{StatusId='WET',StatusHandle=41,Owner=host}}
   local clock=env.Ext.Require('Server/CombatTurnClock.lua').Create(context,context:CreateFixture(),{MaxHandoffs=1,TimeoutMs=30000,
    ValidateActors=function(v,phase)
     if phase=='after-cleanup'then
      local same=equal(v.Host,v.HostBefore)
      if answersFalse then return same end
      assert(same,'Host differs')
     end
     return true
    end,ValidateActivity=function()return false end})
   clock:Prepare(function()clock:Enter(function(first)clock:Advance(first,function(token)
    clock:Withdraw(token,function()change(state,host);context:Finish()end)
   end)end)end)
  end})
 end
 local function spend(back)return function(state,host)
  local row=host.ActionResources.Resources[BA][1];row.Amount=0
  if back then state.Later(back,function()row.Amount=1 end)end
 end end
 for _,answersFalse in ipairs({false,true})do
  local late=returning(spend(1500),answersFalse)
  assert(not late.Error and late.CheckWaited>=1500 and late.CheckWaited<2000,'a bonus action that came back late: '..tostring(late.CheckMessage or late.Error)..' '..tostring(late.CheckWaited))
  local lost=returning(spend(),answersFalse)
  assert(lost.Error=='cleanup-check' and lost.CheckWaited>=4000 and lost.CheckWaited<5000,'a bonus action that never came back passed: '..tostring(lost.Error)..' '..tostring(lost.CheckWaited))
  assert(lost.CheckMessage:find(answersFalse and 'did not return true' or 'Host differs',1,true)
   and lost.CheckMessage:find('host changed: Resources.'..BA..'.1.Amount 1 to 0',1,true),lost.CheckMessage)
 end
 local function statuses(...)local rows={...};return function(_,host)
  local list={};for i,row in ipairs(rows)do list[i]={StatusId=row[1],StatusHandle=row[2],Owner=host}end
  host.ServerCharacter.StatusManager.Statuses=list
 end end
 local again=returning(statuses({'WET',41},{MI,99}))
 assert(not again.Error and again.CheckWaited==0,'a renewed status: '..tostring(again.CheckMessage or again.Error))
 for label,change in pairs({gone=statuses({'WET',41}),doubled=statuses({MI,40},{'WET',41},{MI,99}),foreign=statuses({MI,99},{'WET',98}),new=statuses({MI,99},{'WET',41},{'BURNING',50})})do
  local bad=returning(change)
  assert(bad.Error=='cleanup-check' and bad.CheckMessage and bad.CheckMessage:find('Host differs',1,true),label..' status passed the cleanup')
 end
end
-- A status with Passives on the host makes BG3 publish the same rows again in the middle of the fight,
-- the new one beside the old one for a moment: no validator sees it. Another status,
-- a row that is lost and one that stays double are shown.
do
 local SPELL,CANTRIP='EXAMPLE_FEAT_SPELL','EXAMPLE_FEAT_CANTRIP'
 local function key(rows)local list={};for i,row in ipairs(rows)do list[i]=row.Id..'|'..row.Handle end;return table.concat(list,',')end
 local BASE={{SPELL,40},{'WET',41},{CANTRIP,42}}
 local function fighting(before,overlap,after,renewals)
  local checked=0
  local result=run({Program=function(context,env,state)
   local host=state.Actors[H]
   local function set(rows)
    local list={};for i,row in ipairs(rows)do list[i]={StatusId=row[1],StatusHandle=row[2],Owner=host}end
    host.ServerCharacter.StatusManager.Statuses=list
   end
   set(before)
   local clock=env.Ext.Require('Server/CombatTurnClock.lua').Create(context,context:CreateFixture(),{MaxHandoffs=2,TimeoutMs=30000,HostRenewals=renewals,
    ValidateActors=function(v)
     if v.HostBefore then checked=checked+1;assert(key(v.Host.Statuses)==key(v.HostBefore.Statuses),'Host differs')end
     return true
    end,ValidateActivity=function()return false end})
   clock:Prepare(function()clock:Enter(function(first)
    set(overlap)
    clock:Advance(first,function(second)
     set(after)
     clock:Advance(second,function(third)
      clock:Withdraw(third,function(report)
       assert(key(report.Snapshot.Host.Statuses)==key(report.HostBefore.Statuses),'the report shows the renewal')
       context:Finish()
      end)
     end)
    end)
   end)end)
  end})
  return result,checked
 end
 local new={{'WET',41},{SPELL,90},{CANTRIP,91}}
 local good,checked=fighting(BASE,{{SPELL,40},{'WET',41},{SPELL,90},{CANTRIP,91}},new)
 assert(not good.Error and checked>4,'renewed rows in the fight: '..tostring(good.Message or good.CheckMessage or good.Error))
 for label,rows in pairs({
  lost={{'WET',41},{CANTRIP,91}},
  renamed={{'WET',98},{SPELL,90},{CANTRIP,91}},
  foreign={{'WET',41},{SPELL,90},{CANTRIP,91},{'BURNING',92}},
  triple={{SPELL,40},{'WET',41},{SPELL,90},{SPELL,93},{CANTRIP,91}},
 })do
  local bad=fighting(BASE,rows,new)
  assert(bad.Error=='combat-clock-error' and tostring(bad.Message):find('Host differs',1,true),label..' row passed the fight: '..tostring(bad.Message))
 end
 local double=fighting(BASE,{{SPELL,40},{'WET',41},{SPELL,90},{CANTRIP,42}},{{SPELL,40},{'WET',41},{SPELL,90},{CANTRIP,42}})
 assert(double.Error,'a row that stays double passed the fight')
 -- A consumer with its own tracker asks for every renewal and sees it.
 local shown=fighting(BASE,new,new,true)
 assert(shown.Error=='combat-clock-error' and tostring(shown.Message):find('Host differs',1,true),'HostRenewals hid a renewal')
end
-- An end the consumer never requested also fails outside a handoff: on the
-- first turn, before any handoff, and on a later one, as when an NPC's AI
-- ends a turn the consumer still holds.
for _,n in ipairs({0,1})do
 local r=run({Program=multiple(3,function(s,_,advances,_,info)if advances==n then s.Emit('TurnEnded',info.Actor)end end)})
 assert(r.Error=='combat-clock-error' and tostring(r.Message):find('unrequested TurnEnded',1,true),
  'unrequested end accepted on turn '..(n+1)..': '..tostring(r.Message))
 assert(r.Ends==n,'EndTurn requested after the unrequested end on turn '..(n+1))
end
-- A host Shout may name the host itself as its cast target. The clock admits
-- only owned targets; the consumer's activity validator still authorizes it.
local function selfCast(target, deny)
 return function(context, env, state)
  local clock=env.Ext.Require('Server/CombatTurnClock.lua').Create(context,context:CreateFixture(),{
   ValidateActors=function()return true end,
   ValidateActivity=function(event)return not deny and event.Detail.NativeEvent=='SpellCastIsCasting' end})
  clock:Prepare(function()clock:Enter(function(token)
   local host=state.Actors[H]
   host.SpellCastIsCasting={Cast={SpellCastState={Caster=host,Targets={{Target=state.Actors[target] or {Uuid=target}}},
    SpellId={Prototype='Shout_Test',OriginatorPrototype='Shout_Test',SourceType='Spell',Source=H,ProgressionSource=C}},
    ServerSpellCastState={StoryActionId=5}}}
   state.Later(250,function()
    host.SpellCastIsCasting=nil
    if state.Closing then return end
    clock:Advance(token,function(next)clock:Withdraw(next,function()context:Finish()end)end)
   end)
  end)end)
 end
end
for _,target in ipairs({H,N})do
 local r=run({Program=selfCast(target)})
 assert(not r.Error,r.Message or r.Error);assert(r.Ends==1 and r.Withdrawals==1 and r.Deleted==1)
end
local foreignCastTarget=run({Program=selfCast(X)})
assert(foreignCastTarget.Error and foreignCastTarget.Message:find('cast target is not an owned actor',1,true),foreignCastTarget.Message)
local deniedSelfCast=run({Program=selfCast(H,true)})
assert(deniedSelfCast.Error and deniedSelfCast.Message:find('cast not authorized by consumer',1,true),deniedSelfCast.Message)
-- A cast at a point of the ground has no entity target: only the one that the
-- consumer registered for the actor of the current turn passes, once, at its own point.
local function groundCast(k)
 return function(context,env,state)
  local clock=env.Ext.Require('Server/CombatTurnClock.lua').Create(context,context:CreateFixture(),{
   ValidateActors=function()return true end,ValidatePosition=function()return true end,
   ValidateActivity=function(event)return not k.Deny and event.Detail.NativeEvent=='SpellCastIsCasting' end})
  clock:Prepare(function()clock:Enter(function(token)
   local host=state.Actors[H]
   local function cast(row)
    host.SpellCastIsCasting={Cast={SpellCastState={Caster=host,Targets=row,
     SpellId={Prototype=k.Spell or 'Target_Step',OriginatorPrototype='Target_Step',SourceType='Spell',Source=H,ProgressionSource=C}},
     ServerSpellCastState={StoryActionId=5}}}
   end
   if k.Busy then cast({{Target=host}})end
   if not k.Unregistered then clock:ExpectGroundCast(token,{Actor=k.Actor or H,Spell='Target_Step',Position=k.Registered or {4,1,0},Tolerance=k.Tolerance})end
   cast(k.Targets or {{Position=k.Point or {4.1,0.66,0.1}}})
   state.Later(250,function()
    host.SpellCastIsCasting=nil
    if state.Closing then return end
    if k.Twice then cast({{Position={4,1,0}}})end
    state.Later(100,function()
     host.SpellCastIsCasting=nil;if state.Closing then return end
     clock:Advance(token,function(next)clock:Withdraw(next,function()context:Finish()end)end)
    end)
   end)
  end)end)
 end
end
for _,k in ipairs({{},{Point={4.9,1,0},Tolerance=1}})do
 local r=run({Program=groundCast(k)});assert(not r.Error,r.Message or r.Error);assert(r.Withdrawals==1 and r.Deleted==1)
end
for _,case in ipairs({{{Unregistered=true},'cast ground target not registered'},{{Spell='Target_Other'},'cast ground target not registered'},
 {{Point={4.5,1,0}},'ground cast point 4.50 1.00 0.00 differs from the registered 4.00 1.00 0.00'},{{Point={4,2.5,0}},'differs from the registered'},
 {{Targets={{Target={Uuid=N}}}},'acquired an entity target'},{{Targets={{Position={4,1,0}},{Position={4,1,0}}}},'one cast at one point'},
 {{Twice=true},'one cast at one point'},{{Deny=true},'cast not authorized by consumer'},{{Actor=N},'actor of the current turn'},
 {{Registered={4,1}},'ground cast point required'},{{Tolerance=2},'invalid ground cast tolerance'},{{Busy=true},'cast'}})do
 local r=run({Program=groundCast(case[1])})
 assert(r.Error and tostring(r.Message):find(case[2],1,true),case[2]..' expected: '..tostring(r.Message))
end
for _,finishItem in ipairs({false,true})do
 local r=run({BeforeEntryEvents=addInspector,Program=multiple(3),SynchronousEnd=true,StartBeforeEnd=true,
  Install=function(s,env)
   local native=env.Osi.EndTurn
   env.Osi.EndTurn=function(id)
    native(id)
    s.Emit('TurnStarted',X);s.Cancel()
    if finishItem then s.Later(150,function()s.Emit('TurnEnded',X)end)end
   end
  end})
 assert(r.Error=='cancelled' and r.Ends==1)
 if finishItem then assert(r.Withdrawals==1 and r.Deleted==1,'completed round item did not permit cancellation drain')
 else assert(r.Withdrawals==0 and r.Deleted==0,'cleanup withdrew with an unsettled round item')end
end
-- A failure while the host's authorized cast still runs. Before its
-- failure-path drain the clock waits, bounded, for that same cast's terminal.
local SPELL,ACTION='Target_ExampleCast',303
local function castTurn(k)
 return function(context,env,state)
  local clock=env.Ext.Require('Server/CombatTurnClock.lua').Create(context,context:CreateFixture(),{MaxHandoffs=2,TimeoutMs=30000,NPCCasts=k.NPCCasts,
   ValidateActors=function(snapshot)
    if k.Reject and snapshot.Host.Casting and not state.Rejected then state.Rejected=true;error('injected mid-cast rejection')end
    if snapshot.Host.Casting then state.SawCasting=true end
    if k.RejectAfter and state.SawCasting and not snapshot.Host.Casting and not state.Rejected then state.Rejected=true;error('injected after-cast rejection')end
    return true
   end,
   ValidateActivity=function(event,turn)
    local d=event.Detail
    if k.Unauthorized and d.NativeEvent=='SpellCastIsCasting'then return false end
    return turn~=nil and turn.Actor==H and event.Actor==H and (d.NativeEvent=='SpellCastIsCasting' and d.Cast.SpellId.Prototype==SPELL
     or d.NativeEvent=='UsingSpell' and d.Spell==SPELL)
   end})
  local function cast(token)
   local host,npc=state.Actors[H],state.Actors[N]
   local id={Prototype=SPELL,OriginatorPrototype=SPELL,SourceType='Spell',Source='',ProgressionSource=''}
   local entity={SpellCastState={Caster=host,SpellId=id,Targets={{Target=npc}}},
    ServerSpellCastState={StoryActionId=(k.InitialZero or k.OnlyZero) and 0 or ACTION}}
   host.SpellCastIsCasting={Cast=entity}
   state.Later(10,function()
    if not k.OnlyZero then entity.ServerSpellCastState.StoryActionId=ACTION end
    state.Emit('UsingSpell',H,SPELL,'Target','None',ACTION)
   end)
   if not k.NoTerminal then state.Later(k.LateTerminal and 300 or 60,function()
    state.Emit(k.Failed and 'CastSpellFailed' or 'CastedSpell',H,SPELL,'Target','None',ACTION)
    if k.Repeated then state.Emit('CastedSpell',H,SPELL,'Target','None',ACTION)end
   end)end
   state.Later(300,function()
    if k.ForeignTerminal then state.Emit('CastedSpell',H,'Target_Foreign','Target','None',909)end
    if k.NPCTerminal then state.Emit('CastSpellFailed',N,SPELL,'Target','None',ACTION)end
    if k.Replaced then host.SpellCastIsCasting={Cast={SpellCastState=entity.SpellCastState,ServerSpellCastState={StoryActionId=ACTION}}}end
    if k.Retargeted then entity.SpellCastState.Targets={{Target=host}}end
    if k.ActionChanged then entity.ServerSpellCastState.StoryActionId=ACTION+1 end
    if k.NPCCasting then npc.SpellCastIsCasting={Cast={SpellCastState={Caster=npc,SpellId=id,Targets={{Target=host}}},ServerSpellCastState={StoryActionId=404}}}end
   end)
   if k.Cancel then state.Later(150,state.Cancel)end
   state.Later(400,function()
    if not k.Stuck and not k.Replaced then host.SpellCastIsCasting=nil end
    if k.Success then clock:Withdraw(token,function()context:Finish()end)end
   end)
  end
  clock:Prepare(function()clock:Enter(function(token,info)
   if info.Actor==H then cast(token)else clock:Advance(token,cast)end
  end)end)
 end
end
local function castRun(k)return run({NPCFirst=not k.HostFirst,Program=castTurn(k)})end
local function phases(r)
 local seen={};for _,row in ipairs(r.Observations)do if row.Module=='CombatTurnClock' and row.Phase then seen[row.Phase]=(seen[row.Phase]or 0)+1 end end
 return seen
end
local castSuccess=castRun({Success=true})
assert(not castSuccess.Error,castSuccess.Message or castSuccess.Error)
assert(castSuccess.Withdrawals==1 and castSuccess.Deleted==1 and not phases(castSuccess)['cast-terminal-wait'],'success path waited for a cast terminal')
for _,k in ipairs({{Reject=true},{Reject=true,LateTerminal=true},{Reject=true,Failed=true},{Reject=true,InitialZero=true},
 {Reject=true,OnlyZero=true,NoTerminal=true},{Cancel=true}})do
 local r=castRun(k)
 assert(r.Error and not r.Withheld and not r.BarrierError and not r.CleanupFailed,'mid-cast failure withheld cleanup: '..tostring(r.BarrierError or r.CleanupFailed or r.Error))
 assert(r.Ends==1 and r.Withdrawals==1 and r.Deleted==1,'mid-cast failure did not drain the owned combat')
 if k.Cancel then assert(r.Error=='cancelled')
 else assert(r.Error=='combat-clock-error' and r.Message:find('injected mid-cast rejection',1,true),'original error was replaced: '..tostring(r.Message))end
 local seen=phases(r);assert(seen['cast-terminal-wait']==1 and seen['cast-terminal-settled']==1,'cast terminal wait was not recorded')
 local counts={};for _,row in ipairs(r.Observations)do if row.Module=='CombatTurnClock' and row.Phase and row.Phase:match('^cast%-terminal%-')then counts[row.Phase]=row.Snapshot.Errors end end
 assert(type(counts['cast-terminal-wait'])=='number' and counts['cast-terminal-settled']==counts['cast-terminal-wait'],'cast wait diagnostics omitted the clock error count')
end
-- The cast already cleared with its own terminal: cleanup settles at once.
local afterCast=castRun({RejectAfter=true})
assert(afterCast.Error=='combat-clock-error' and afterCast.Message:find('injected after-cast rejection',1,true),tostring(afterCast.Message))
assert(not afterCast.Withheld and not afterCast.BarrierError and not afterCast.CleanupFailed,tostring(afterCast.BarrierError or afterCast.CleanupFailed))
assert(afterCast.Ends==1 and afterCast.Withdrawals==1 and afterCast.Deleted==1,'settled cast did not permit the drain')
local afterSeen=phases(afterCast);assert(afterSeen['cast-terminal-settled']==1 and not afterSeen['cast-terminal-wait'],'settled cast waited')
for _,row in ipairs({{'Stuck','cast terminal not observed within'},{'NoTerminal','cast terminal not observed within'},
 {'ForeignTerminal','foreign cast terminal during drain'},{'NPCTerminal','foreign cast terminal during drain'},
 {'Repeated','repeated cast terminal'},{'Retargeted','draining cast changed'},{'ActionChanged','draining cast changed'},
 {'Replaced','actor already casting outside current host turn'},{'NPCCasting','actor already casting outside current host turn'}})do
 local kind,reason=row[1],row[2]
 local r=castRun({Reject=true,[kind]=true})
 assert(r.Error and r.Withheld and r.Deleted==0,'unsafe mid-cast drain accepted: '..kind)
 assert(r.BarrierError and r.BarrierError:find(reason,1,true),kind..': '..tostring(r.BarrierError))
 assert(r.Message:find('injected mid-cast rejection',1,true),'original error was replaced: '..kind)
 if kind=='Stuck' or kind=='NoTerminal'then assert(r.Now-r.ClosedAt<5000,'cast terminal wait was not bounded by the clock')end
end
-- A cast that the consumer refuses fails the run and says which one it was. The cleanup waits for
-- its end, and is withheld only when it never ends.
for _,stuck in ipairs({false,true})do
 local r=castRun({Unauthorized=true,Stuck=stuck})
 assert(r.Error and r.Message:find('cast not authorized by consumer: '..SPELL..' of '..H..', turn 1 of '..H,1,true),tostring(r.Message))
 if stuck then assert(r.Withheld and r.Deleted==0 and r.BarrierError:find('actor already casting outside current host turn',1,true),tostring(r.BarrierError))
  assert(r.Now-r.ClosedAt<5000,'the wait for a refused cast was not bounded by the clock')
 else assert(not r.Withheld and not r.CleanupFailed and r.Withdrawals==1 and r.Deleted==1,'a refused cast withheld the cleanup: '..tostring(r.BarrierError))end
end
-- A failure in the first combat turn, before any handoff settles, still leaves
-- the combat and deletes the owned NPC once the cast ended.
local firstTurn=castRun({Reject=true,HostFirst=true})
assert(firstTurn.Error=='combat-clock-error' and firstTurn.Message:find('injected mid-cast rejection',1,true),tostring(firstTurn.Message))
assert(not firstTurn.Withheld and not firstTurn.BarrierError and not firstTurn.CleanupFailed,tostring(firstTurn.BarrierError or firstTurn.CleanupFailed))
assert(firstTurn.Ends==0 and firstTurn.Withdrawals==1 and firstTurn.Deleted==1 and phases(firstTurn)['cast-terminal-settled']==1)
-- A failed run leaves the world clean whatever BG3 did meanwhile, and the message says who did what.
-- The clock's NPC has 1 hit point: the spell of a consumer killed it, BG3 ended the fight by itself
-- while the host still cast, and the cleanup refused its own dead NPC for ever. An
-- action of BG3's AI in the NPC's turn did the same.
do
 local function abandoned(k)
  return run({NPCFirst=k.NPCFirst,Program=function(context,env,state)
   local clock=env.Ext.Require('Server/CombatTurnClock.lua').Create(context,context:CreateFixture(),{MaxHandoffs=2,TimeoutMs=30000,NPCCasts=true,
    ValidateActors=function(snapshot)
     -- A strict consumer: the NPC that the clock compares stays the one of the baseline.
     assert(not snapshot.NPCBefore or snapshot.NPC.Health[1]==snapshot.NPCBefore.Health[1],'the consumer was asked about a fallen NPC')
     return true
    end,ValidateActivity=function(event)return event.Actor==H end})
   local host=state.Actors[H]
   local function casting(id,spell)
    local a=state.Actors[id]
    a.SpellCastIsCasting={Cast={SpellCastState={Caster=a,Targets={{Target=state.Actors[N]}},
     SpellId={Prototype=spell,OriginatorPrototype=spell,SourceType='Spell',Source='',ProgressionSource=''}},ServerSpellCastState={StoryActionId=7}}}
   end
   local function endFight()
    if k.Persists then return end
    for _,id in ipairs({H,N})do local a=state.Actors[id];a.Combat=0;a.CombatParticipant=nil;a.TurnBased.IsInCombat_M=false;a.TurnBased.IsActiveCombatTurn=false end
    state.Pool=nil;state.Actors[N].ServerCharacter.StatusManager.Statuses={}
    if not k.NoLeft then state.Emit('LeftCombat',N,C);state.Emit('LeftCombat',H,C)end
    state.Emit('CombatEnded',C)
   end
   clock:Prepare(function()clock:Enter(function()
    if k.Slain then
     casting(H,'Target_Hurt')
     state.Later(300,function()local npc=state.Actors[N];npc.Health.Hp=0;npc.DeadFlag=1;npc.ServerCharacter.Dead=true;npc.Fight=0;npc.Position={9,0,9};endFight()
      state.Emit('StatusApplied',N,'DYING',H,7)end)
     state.Later(500,function()host.SpellCastIsCasting=nil;state.Emit('CastedSpell',H,'Target_Hurt','Target','None',7)end)
    elseif k.Fled then state.Later(200,endFight)
    else
     casting(N,'Shout_Dash');state.Later(10,function()state.Emit('UsingSpell',N,'Shout_Dash','Shout','None',7)end)
     state.Later(20,function()state.Emit('StatusApplied',N,'DASH',N,7)end)
     if not k.Endless then state.Later(900,function()state.Actors[N].SpellCastIsCasting=nil;state.Emit('CastedSpell',N,'Shout_Dash','Shout','None',7)end)end
    end
   end)end)
  end})
 end
 local slain=abandoned({Slain=true})
 assert(slain.Error=='combat-clock-error' and slain.Message:find('the NPC is at 0 of 20 hit points',1,true),tostring(slain.Message))
 assert(not slain.Withheld and not slain.CleanupFailed and slain.Deleted==1 and slain.Withdrawals==0,'a dead NPC withheld the cleanup: '..tostring(slain.BarrierError or slain.CleanupFailed))
 local fled=abandoned({Fled=true})
 assert(fled.Error and not fled.Withheld and not fled.CleanupFailed and fled.Deleted==1 and fled.Withdrawals==0,'a fight that BG3 ended withheld the cleanup: '..tostring(fled.BarrierError))
 for _,k in ipairs({{Slain=true,Persists=true},{Slain=true,NoLeft=true},{Fled=true,NoLeft=true}})do
  local r=abandoned(k);assert(r.Error and r.Withheld and r.Deleted==0,'the cleanup ran without evidence that the fight was over')
 end
 local acted=abandoned({NPCFirst=true})
 assert(acted.Error=='combat-clock-error' and acted.Message:find('cast not authorized by consumer: Shout_Dash of '..N..', turn 1 of '..N,1,true),tostring(acted.Message))
 local named=false;for _,row in ipairs(acted.Observations)do for _,text in ipairs(row.Errors or {})do named=named or text:find('unexpected action by '..N..': UsingSpell Shout_Dash',1,true)~=nil end end
 assert(named,'the refused action was not named')
 assert(not acted.Withheld and not acted.CleanupFailed and acted.Deleted==1 and acted.Withdrawals==1,'a cast of the AI withheld the cleanup: '..tostring(acted.BarrierError or acted.CleanupFailed))
 assert(phases(acted)['stray-cast-wait']==1,'the wait for the cast was not recorded')
 local endless=abandoned({NPCFirst=true,Endless=true})
 assert(endless.Withheld and endless.Deleted==0 and endless.BarrierError:find('actor already casting outside current host turn: '..N,1,true),tostring(endless.BarrierError))
end
-- NPCCasts opt-in: the owned NPC may cast on its own current turn token and,
-- before Enter, in the preparation window after Prepare. The consumer's
-- activity validator still authorizes each cast, and targets stay owned.
-- Opting in keeps the host's own path and every other window closed.
for _,k in ipairs({{NPCCasts=true,Success=true},{NPCCasts=true,Reject=true,NPCCasting=true}})do
 local r=castRun(k)
 if k.Success then assert(not r.Error and r.Deleted==1,'host cast changed under NPCCasts: '..tostring(r.Message))
 else assert(r.Withheld and r.BarrierError and r.BarrierError:find('actor already casting outside current host turn',1,true),'NPC cast on the host token: '..tostring(r.BarrierError))end
end
local NPC_SPELL,NPC_ACTION='Target_ExampleNPCCast',404
local function npcCastRun(k)
 -- SpawnCast: the owned NPC already casts while Prepare still runs, before
 -- the preparation window opens.
 local function spawnCast(s)
  local npc=s.Actors[N];s.Caster=N
  local id={Prototype=NPC_SPELL,OriginatorPrototype=NPC_SPELL,SourceType='Spell',Source='',ProgressionSource=''}
  npc.SpellCastIsCasting={Cast={SpellCastState={Caster=npc,SpellId=id,Targets={{Target=npc}}},ServerSpellCastState={StoryActionId=303}}}
 end
 return run({NPCFirst=k.NPCFirst,Spawn=k.SpawnCast and spawnCast or nil,Program=function(context,env,state)
  state.Turns={}
  local clock=env.Ext.Require('Server/CombatTurnClock.lua').Create(context,context:CreateFixture(),{MaxHandoffs=2,TimeoutMs=30000,NPCCasts=k.NPCCasts,
   ValidateActors=function(snapshot)
    if k.Reject and state.TurnCast and snapshot.NPC and snapshot.NPC.Casting and not state.Rejected then state.Rejected=true;error('injected NPC mid-cast rejection')end
    return true
   end,
   ValidateActivity=function(event,turn)
    local d=event.Detail
    if event.Actor~=state.Caster then return false end
    if d.NativeEvent=='SpellCastIsCasting'then state.Turns[#state.Turns+1]=turn and turn.Actor or 'none';return d.Cast.SpellId.Prototype==NPC_SPELL end
    return d.NativeEvent=='UsingSpell' and d.Spell==NPC_SPELL
   end})
  local function cast(caster,target,action,done)
   local actor=state.Actors[caster];state.Caster=caster
   local id={Prototype=NPC_SPELL,OriginatorPrototype=NPC_SPELL,SourceType='Spell',Source='',ProgressionSource=''}
   actor.SpellCastIsCasting={Cast={SpellCastState={Caster=actor,SpellId=id,Targets={{Target=state.Actors[target] or {Uuid=target}}}},
    ServerSpellCastState={StoryActionId=action}}}
   state.Later(10,function()state.Emit('UsingSpell',caster,NPC_SPELL,'Target','None',action)end)
   -- An NPC status callback captures both actors while the cast runs.
   state.Later(20,function()state.Emit('StatusApplied',N,'EXAMPLE_CAST_STATUS',caster,action)end)
   if not k.NoTerminal then state.Later(60,function()state.Emit('CastedSpell',caster,NPC_SPELL,'Target','None',action)end)end
   state.Later(300,function()
    if not k.Stuck then actor.SpellCastIsCasting=nil end
    -- Like RuntimeFixture's WaitUntil, a rejected operation reports its error.
    if done and not state.Closing then local ok,e=pcall(done);if not ok then context:Error('operation-error',e)end end
   end)
  end
  local function finish(token)clock:Withdraw(token,function()context:Finish()end)end
  local function npcTurn(token,info)
   state.TurnCast=true
   cast(k.TurnCaster or N,k.TurnTarget or H,NPC_ACTION,function()
    if info.Sequence==1 then clock:Advance(token,finish)else finish(token)end
   end)
  end
  local function enter()
   clock:Enter(function(token,info)
    if info.Actor==N then npcTurn(token,info)
    elseif k.OnHostToken then state.TurnCast=true;cast(N,H,NPC_ACTION,function()clock:Advance(token,finish)end)
    else clock:Advance(token,npcTurn)end
   end)
  end
  clock:Prepare(function()
   if not k.Prep then return enter()end
   cast(N,k.PrepTarget or N,303,not k.EnterEarly and enter or nil)
   if k.EnterEarly then state.Later(100,function()local ok,e=pcall(enter);if not ok then context:Error('entry-error',e)end end)end
  end)
 end})
end
for _,k in ipairs({{NPCCasts=true},{NPCCasts=true,NPCFirst=true},{NPCCasts=true,Prep=true},{NPCCasts=true,Prep=true,NPCFirst=true}})do
 local r=npcCastRun(k)
 assert(not r.Error,r.Message or r.Error);assert(r.Withdrawals==1 and r.Deleted==1,'NPC cast blocked the drain')
 assert(r.Turns[#r.Turns]==N,'NPC turn cast was not authorized with its own turn')
 if k.Prep then assert(r.Turns[1]=='none','preparation cast carried a turn')end
end
for _,row in ipairs({{{},'actor already casting outside current host turn'},{{Prep=true},'actor already casting outside current host turn'},
 {{NPCCasts=true,OnHostToken=true},'actor already casting outside current host turn'},
 {{NPCCasts=true,TurnCaster=H,TurnTarget=N},'actor already casting outside current host turn'},
 {{NPCCasts=true,TurnTarget=X},'cast target is not an owned actor'},{{NPCCasts=true,Prep=true,PrepTarget=X},'cast target is not an owned actor'},
 {{NPCCasts=true,Prep=true,EnterEarly=true},'entry while casting'},{{NPCCasts=1},'invalid NPC cast option'},
 {{NPCCasts=true,SpawnCast=true},'actor already casting outside current host turn'}})do
 local k,reason=row[1],row[2]
 local r=npcCastRun(k)
 assert(r.Error and tostring(r.Message):find(reason,1,true),'unsafe NPC cast accepted: '..tostring(r.Message))
 assert(not r.Assertions['combat-turns-no-unexpected-activity'])
 if k.EnterEarly then assert(not r.Withheld and r.Deleted==1 and r.Withdrawals==0,'early entry did not wait for the preparation cast')end
end
-- A failure during the NPC's own turn cast: cleanup waits, bounded, for that
-- cast's own terminal before draining, as it does for the host.
do
 local r=npcCastRun({NPCCasts=true,Reject=true})
 assert(r.Error=='combat-clock-error' and r.Message:find('injected NPC mid-cast rejection',1,true),tostring(r.Message))
 assert(not r.Withheld and not r.BarrierError and r.Withdrawals==1 and r.Deleted==1,'NPC mid-cast failure withheld cleanup: '..tostring(r.BarrierError))
 local settled;for _,row in ipairs(r.Observations)do if row.Module=='CombatTurnClock' and row.Phase=='cast-terminal-settled'then settled=row.Snapshot end end
 assert(settled and settled.Cast.Caster==N and settled.Terminal.Actor==N and settled.Terminal.Action==NPC_ACTION,'cleanup did not settle on the NPC terminal')
 local stuck=npcCastRun({NPCCasts=true,Reject=true,NoTerminal=true})
 assert(stuck.Withheld and stuck.BarrierError and stuck.BarrierError:find('cast terminal not observed within',1,true),tostring(stuck.BarrierError))
end
-- BG3 closes the turn of an NPC about 470 ms after its start although the cast asked for in it has just
-- begun: UsingSpell, the next TurnStarted, the TurnEnded of the NPC and only then CastedSpell.
-- That one cast is still the cast of its turn, and a run that fails there
-- still leaves the fight.
do
 local function outlasting(k)
  return run({StartBeforeEnd=true,BeforeEntryEvents=addInspector,EndDelay=function()return 100 end,Program=function(context,env,state)
   state.Judged={}
   local clock=env.Ext.Require('Server/CombatTurnClock.lua').Create(context,context:CreateFixture(),{MaxHandoffs=3,TimeoutMs=30000,
    NPCCasts=not k.NoOptIn or nil,NPCTurnEnd=true,
    ValidateActors=function(snapshot)
     if k.Fails and state.CurrentTurn==H and snapshot.NPC and snapshot.NPC.Casting and not state.Rejected then state.Rejected=true;error('injected late rejection')end
     return true
    end,
    ValidateActivity=function(event,turn)
     if event.Detail.NativeEvent=='SpellCastIsCasting'then state.Judged[#state.Judged+1]=turn and turn.Actor..turn.Sequence or 'none'end
     return event.Actor==N and (event.Detail.Spell or event.Detail.Cast.SpellId.Prototype)==NPC_SPELL
    end})
   local npc=state.Actors[N]
   local function casting(action,spell)
    npc=state.Actors[N]
    local id={Prototype=spell or NPC_SPELL,OriginatorPrototype=spell or NPC_SPELL,SourceType='Boost',Source='',ProgressionSource=''}
    npc.SpellCastIsCasting={Cast={SpellCastState={Caster=npc,SpellId=id,Targets={{Target=npc}}},ServerSpellCastState={StoryActionId=action}}}
   end
   local function over(action)npc.SpellCastIsCasting=nil;state.Emit('CastedSpell',N,NPC_SPELL,'Target','None',action)end
   local function route(token,info)
    if info.Actor==H then
     if not state.Asked then return clock:Advance(token,route)end
     return clock:Withdraw(token,function(report)state.Report=report;context:Finish()end)
    end
    state.Asked=true
    if not k.Late then state.Later(420,function()casting(245,k.Foreign and 'Shout_Dash');state.Emit('UsingSpell',N,k.Foreign and 'Shout_Dash' or NPC_SPELL,'Target','None',245)end)end
    -- The order of the log, with the turn of a scene item in between.
    state.Later(470,function()state.Emit('TurnStarted',X);state.NativeAITurnEnd(N);state.Emit('TurnEnded',X)end)
    if k.Late then state.Later(700,function()casting(245)end)end
    state.Later(1600,function()over(245)
     if k.Second then casting(246)
     elseif not state.Closing and not k.Eager then local ok,e=pcall(clock.Advance,clock,token,route);if not ok then context:Error('operation-error',e)end end
    end)
    if k.Eager then state.Later(800,function()local ok,e=pcall(clock.Advance,clock,token,route);if not ok then context:Error('operation-error',e)end end)end
    if k.Second then state.Later(2500,function()npc.SpellCastIsCasting=nil end)end
   end
   clock:Prepare(function()clock:Enter(route)end)
  end})
 end
 for _,k in ipairs({{},{Late=true}})do
  local r=outlasting(k)
  assert(not r.Error and r.Deleted==1 and r.Withdrawals==1 and r.Report.Outside and not r.Report.Invalid,'a cast that outlives the turn of its NPC failed: '..tostring(r.Message or r.Error))
  assert(#r.Judged>0,'the cast was not judged')
  for _,turn in ipairs(r.Judged)do assert(turn==N..2,'the cast was judged outside its own turn: '..turn)end
 end
 for _,row in ipairs({{{NoOptIn=true},'actor already casting outside current host turn: '..N},{{Foreign=true},'cast not authorized by consumer: Shout_Dash'},
  {{Second=true},'a second cast after BG3 closed its turn'},{{Eager=true},'actor already casting outside current host turn: '..N},
  {{Fails=true},'injected late rejection'}})do
  local r=outlasting(row[1])
  assert(r.Error and r.Message:find(row[2],1,true),'expected '..row[2]..', got '..tostring(r.Message))
  -- Both starts were refused while they were handed over, and the fight still ends.
  assert(not r.Withheld and not r.CleanupFailed and r.Withdrawals==1 and r.Deleted==1,row[2]..' withheld the cleanup: '..tostring(r.BarrierError or r.CleanupFailed))
 end
end
-- Concentration opt-in: a consumer may admit an actor's own concentration
-- with a Concentration validator. Without one,
-- any concentration other than the idle sentinel still fails. The validator
-- receives a copied description and must return true exactly.
local function concentrating(k)
 return run({Program=function(context,env,state)
  state.Seen={}
  local options={ValidateActors=function()return true end,ValidateActivity=function()return false end}
  if k.Validator==true then
   options.Concentration=function(value)
    state.Seen[#state.Seen+1]=copy(value);value.Targets[1].Target='mutated'
    if k.Throw then error('injected concentration rejection')end
    if k.Result~=nil then return k.Result end
    return true
   end
  elseif k.Validator~=nil then options.Concentration=k.Validator end
  local ok,clock=pcall(env.Ext.Require('Server/CombatTurnClock.lua').Create,context,context:CreateFixture(),options)
  if not ok then context:Error('create-error',clock);return end
  local host=state.Actors[H]
  if k.Idle then
   host.Concentration={Caster=host,SpellId={Prototype='',OriginatorPrototype='',SourceType='Sentinel',Source='',ProgressionSource=''},Targets={}}
  else
   host.Concentration={Caster=host,SpellId={Prototype='Shout_Test',OriginatorPrototype='Shout_Test',SourceType='Spell',Source=H,ProgressionSource=C},
    Targets=k.EmptyTargets and {} or {{Target=not k.NoTarget and host or nil,Status=not k.NoStatus and 31 or nil}}}
  end
  clock:Prepare(function()clock:Enter(function(token,info)
   local function finish(next)clock:Withdraw(next,function()context:Finish()end)end
   clock:Advance(token,finish)
  end)end)
 end})
end
do
 local admitted=concentrating({Validator=true})
 assert(not admitted.Error,admitted.Message or admitted.Error);assert(admitted.Withdrawals==1 and admitted.Deleted==1)
 assert(#admitted.Seen>0,'the concentration validator was not consulted')
 for _,value in ipairs(admitted.Seen)do
  assert(value.Actor==H and value.Caster==H and value.SpellId.Prototype=='Shout_Test' and value.SpellId.SourceType=='Spell'
   and #value.Targets==1 and value.Targets[1].Target==H and value.Targets[1].Status=='31','concentration description differs')
 end
 assert(admitted.Actors[H].Concentration.Targets[1].Target==admitted.Actors[H],'the validator received a live reference')
 -- A summoned anchor is held without a status: SE pushes the row's null
 -- ComponentHandle as nil. The row reaches the
 -- validator with its target and no Status, and the consumer decides.
 local statusless=concentrating({Validator=true,NoStatus=true})
 assert(not statusless.Error,statusless.Message or statusless.Error);assert(statusless.Withdrawals==1 and statusless.Deleted==1)
 assert(#statusless.Seen>0,'the concentration validator was not consulted for a statusless row')
 for _,value in ipairs(statusless.Seen)do
  assert(#value.Targets==1 and value.Targets[1].Target==H and value.Targets[1].Status==nil,'statusless concentration description differs')
 end
 local refused=concentrating({Validator=true,NoStatus=true,Result=false})
 assert(refused.Error and tostring(refused.Message):find('concentration not authorized by consumer',1,true),tostring(refused.Message))
 -- terminal-error carries only the last good capture, so the
 -- refused read is published with its targets' live status rows.
 local rejected={}
 for _,row in ipairs(refused.Observations)do if row.Module=='CombatTurnClock' and row.Phase=='concentration-rejected'then rejected[#rejected+1]=row.Snapshot end end
 assert(#rejected>=1 and #rejected<=2,'the refused concentration read was not published within its budget: '..#rejected)
 local first=rejected[1]
 assert(first.Accepted==true and first.Result=='false' and first.Concentration.Actor==H and first.Concentration.SpellId.Prototype=='Shout_Test'
  and #first.Concentration.Targets==1 and first.Concentration.Targets[1].Target==H and first.Live[1].Target==H
  and first.Live[1].State=='present' and type(first.Live[1].Rows)=='table','the refused concentration diagnostic differs')
 local thrown=concentrating({Validator=true,Throw=true})
 local raised;for _,row in ipairs(thrown.Observations)do if row.Module=='CombatTurnClock' and row.Phase=='concentration-rejected'then raised=row.Snapshot end end
 assert(raised and raised.Accepted==false and raised.Result:find('injected concentration rejection',1,true),'a throwing validator was not published')
 local unowned=concentrating({NoStatus=true})
 assert(unowned.Error and tostring(unowned.Message):find('actor already concentrating',1,true),tostring(unowned.Message))
 local idle=concentrating({Idle=true})
 assert(not idle.Error,'idle concentration needs no validator: '..tostring(idle.Message))
 for _,row in ipairs({{{},'actor already concentrating'},{{EmptyTargets=true},'actor already concentrating'},
  {{Validator=true,Result=false},'concentration not authorized by consumer'},
  {{Validator=true,Result=1},'concentration not authorized by consumer'},{{Validator=true,Throw=true},'injected concentration rejection'},
  {{Validator=true,NoTarget=true},'concentration target unavailable'}})do
  local k,reason=row[1],row[2]
  local r=concentrating(k)
  assert(r.Error and tostring(r.Message):find(reason,1,true),'unsafe concentration accepted: '..tostring(r.Message))
 end
 local invalid=concentrating({Validator='yes'})
 assert(invalid.Error=='create-error' and tostring(invalid.Message):find('invalid concentration validator',1,true),tostring(invalid.Message))
end
-- Three owned actors (Actors = 3): the host, the clock's NPC and one owned
-- actor of the consumer that Join registers between Prepare and Enter.
-- Two-actor consumers keep the default and every case above.
local E,P='55555555-2222-3333-4444-555555555555','66666666-2222-3333-4444-555555555555'
local ORDERS={{H,N,E},{H,E,N},{N,H,E},{N,E,H},{E,H,N},{E,N,H}}
local function trio(k)
 return function(context,env,state)
  local Clock=env.Ext.Require('Server/CombatTurnClock.lua')
  state.Delivered,state.Seen={},{}
  local options={Actors=k.Actors==nil and 3 or k.Actors,MaxHandoffs=k.Handoffs or 4,TimeoutMs=30000,Party=k.Party,NativeTurnEnd=k.Native,
   CastTarget=k.CastTarget,
   ValidateActors=function(v,phase)
    if v.Extras then state.Seen[#state.Seen+1]={Phase=phase,Extra=copy(v.Extras[E]),Before=v.ExtrasBefore and copy(v.ExtrasBefore[E])}end
    if k.ValidateActors then return k.ValidateActors(v,phase,state)end
    return true
   end,
   ValidateActivity=function(event,turn)if k.Activity then return k.Activity(event,turn,state)end;return false end}
  local ok,clock=pcall(Clock.Create,context,context:CreateFixture(),options)
  if not ok then context:Error('create-error',clock);return end
  state.Clock,state.Budget=clock,k.Advances or options.MaxHandoffs
  local advances=0
  local turn
  function state.Next(token)
   if advances<(k.Advances or options.MaxHandoffs)then advances=advances+1;clock:Advance(token,turn)
   else clock:Withdraw(token,function(report)state.Report=report;context:Finish()end)end
  end
  turn=function(token,info)
   state.Delivered[#state.Delivered+1]={Actor=info.Actor,Ordinal=info.ActorOrdinal,Sequence=info.Sequence}
   if k.OnTurn and k.OnTurn(state,clock,token,info,advances)==false then return end
   state.Next(token)
  end
  if k.EarlyJoin then
   local joined,err=pcall(clock.Join,clock,E,function()end)
   state.EarlyJoinError=not joined and tostring(err) or nil
  end
  clock:Prepare(function()
   if k.SkipJoin then clock:Enter(turn);return end
   if k.BeforeJoin then k.BeforeJoin(state,clock,env)end
   clock:Join(k.JoinId or E,function(snapshot)
    state.Joined=snapshot
    if k.SecondJoin then
     local again,err=pcall(clock.Join,clock,E,function()end);state.SecondJoinError=not again and tostring(err) or nil
    end
    clock:Enter(turn)
   end)
  end)
 end
end
local function trioRun(k,o)
 o=o or {};o.Extras=o.Extras or {E};o.Program=trio(k or {});o.MaxLoops=o.MaxLoops or 4000
 return run(o)
end
local function noExtraCalls(r)for _,call in ipairs(r.Calls)do assert(call.Actor~=E or call.Name=='EndTurn','the clock mutated the extra actor: '..call.Name)end end
-- Every initiative order of three: turns follow the observed order, each
-- actor's ordinal counts its own starts, and withdrawal drains all three.
for _,order in ipairs(ORDERS)do
 local r=trioRun({},{Order=order})
 assert(not r.Error,r.Message or r.Error)
 assert(r.Ends==4 and r.Withdrawals==1 and r.Deleted==1,'three-actor lifecycle did not complete')
 noExtraCalls(r)
 local counts={}
 for index,row in ipairs(r.Delivered)do
  assert(row.Actor==order[(index-1)%3+1],'turn out of initiative order')
  counts[row.Actor]=(counts[row.Actor] or 0)+1
  assert(row.Ordinal==counts[row.Actor] and row.Sequence==index,'ordinal or sequence differs')
 end
 assert(#r.Delivered==5 and r.Report.EndCount==4 and r.Report.EndRequested==4 and #r.Report.Handoffs==4)
 assert(r.Report.Extras and r.Report.Extras[1]==E and r.Report.NativeEnds==0 and r.Report.Left[E]==C,'extra missing from the report')
 assert(r.Actors[E].Combat==0 and r.Actors[E].Exists==1,'extra left in combat or deleted by the clock')
 assert(r.Joined.Actor==E and r.Joined.Faction==r.Actors[H].Faction,'join snapshot differs')
 local seen=false
 for _,row in ipairs(r.Seen)do if row.Extra and row.Before and row.Before.Actor==E then seen=true end end
 assert(seen,'the actor validator never received the extra and its baseline')
end
for _,option in ipairs({{StartBeforeEnd=true},{SynchronousEnd=true},{StartBeforeEnd=true,SynchronousEnd=true}})do
 option.Order={N,E,H}
 local r=trioRun({},option);assert(not r.Error,r.Message or r.Error);assert(r.Ends==4 and r.Deleted==1)
end
-- Withdrawal from the extra's own token, and the extra's own turn opened by
-- the engine while the clock withdraws from another actor's turn.
do
 local r=trioRun({Advances=2},{Order={H,N,E},Withdraw=function(s)s.Emit('TurnEnded',s.CurrentTurn)end})
 assert(not r.Error,r.Message or r.Error);assert(r.Delivered[3].Actor==E and r.Withdrawals==1 and r.Deleted==1)
 local opened=trioRun({Advances=1},{Order={H,N,E},Withdraw=function(s)
  s.Emit('TurnEnded',s.CurrentTurn);s.Emit('TurnStarted',E);s.Emit('TurnEnded',E)
 end})
 assert(not opened.Error,opened.Message or opened.Error);assert(#opened.Report.WithdrawalEvents==3)
 for _,kind in ipairs({'end-first','duplicate','host-start'})do
  local r2=trioRun({Advances=1},{Order={H,N,E},Withdraw=function(s)
   if kind=='end-first'then s.Emit('TurnEnded',E)
   elseif kind=='duplicate'then s.Emit('TurnStarted',E);s.Emit('TurnStarted',E)
   else s.Emit('TurnStarted',H)end
  end})
  assert(r2.Error,'invalid withdrawal callback of three actors accepted: '..kind)
 end
end
-- The cycle observed in the first round binds every later turn.
do
 local r=trioRun({Handoffs=5},{Order={H,N,E},NextActor=function(s,id,value)
  if s.Ends==5 and id==N then return H end
  return value
 end})
 assert(r.Error and tostring(r.Message):find('duplicate or unexpected next turn',1,true),tostring(r.Message))
 local repeated=trioRun({},{Order={H,N,E},NextActor=function(_,id,value)if id==H then return H end;return value end})
 assert(repeated.Error and repeated.Ends==1,'a repeated actor was accepted as the next turn')
end
-- The joined extra owns the first turn, its lash is still in flight when
-- the scenario fails, and its turn may end by itself before, during or after the exit.
for _,k in ipairs({{},{EndAt=350},{EndAt=350,StartFirst=true},{EndAt=450},{EndAt=450,StartFirst=true},{Stuck=true}})do
 local fail
 local program=trio({Native=function()return true end,Activity=function(event)return event.Actor==E end,OnTurn=function(state,_,_,info)
  assert(info.Actor==E and info.Sequence==1,'the extra did not own the first turn')
  local caster=state.Actors[E]
  caster.SpellCastIsCasting={Cast={SpellCastState={Caster=caster,SpellId={Prototype='Target_ExampleLash',OriginatorPrototype='Target_ExampleLash',
   SourceType='Spell',Source='',ProgressionSource=''},Targets={{Target=state.Actors[N]}}},ServerSpellCastState={StoryActionId=505}}}
  state.Later(10,function()state.Emit('StatusApplied',N,'EXAMPLE_LASH',E,505)end)
  state.Later(20,function()fail('injected-lash-error','injected branch failure')end)
  state.Later(60,function()state.Emit('CastedSpell',E,'Target_ExampleLash','Target','None',505)end)
  if not k.Stuck then state.Later(300,function()caster.SpellCastIsCasting=nil end)end
  if k.EndAt then state.Later(k.EndAt,function()
   if not state.Pool then return end
   if k.StartFirst then state.StartTurn(state.Successor(E));state.Later(20,function()state.Emit('TurnEnded',E)end);return end
   caster.TurnBased.IsActiveCombatTurn=false;state.Emit('TurnEnded',E)
   state.Later(30,function()if state.Pool then state.StartTurn(state.Successor(E))end end)
  end)end
  return false
 end})
 local r=run({Extras={E},Order={E,N,H},MaxLoops=4000,Program=function(context,env,state)
  fail=function(code,message)context:Error(code,message)end
  return program(context,env,state)
 end})
 local label='first turn lash '..tostring(k.EndAt)..(k.StartFirst and ' start first' or '')
 assert(r.Error=='injected-lash-error',label..': '..tostring(r.Message or r.Error))
 if k.Stuck then assert(r.Withheld and r.Withdrawals==0 and r.Deleted==0 and r.BarrierError:find('cast terminal not observed within',1,true),label..': '..tostring(r.BarrierError))
 else
  assert(not r.Withheld and not r.BarrierError and not r.CleanupFailed,label..': '..tostring(r.BarrierError or r.CleanupFailed or 'withheld'))
  assert(r.Ends==0 and r.Withdrawals==1 and r.Deleted==1,label..': the owned combat was not drained')
 end
end
-- A native end of the extra's turn: only with NativeTurnEnd returning true
-- exactly, never for the host or the NPC, and it counts as a handoff.
local function nativeEnd(s,first)
 s.Later(200,function()
  if s.CurrentTurn~=E or s.Closing then return end
  s.NativeEnds=(s.NativeEnds or 0)+1
  if first then s.StartTurn(s.Successor(E));s.Later(20,function()s.Emit('TurnEnded',E)end);return end
  s.Actors[E].TurnBased.IsActiveCombatTurn=false;s.Emit('TurnEnded',E)
  s.Later(30,function()s.StartTurn(s.Successor(E))end)
 end)
end
local function natives(k,o)
 o=o or {}
 local program=trio(k)
 o.Extras={E};o.MaxLoops=4000;o.Order=o.Order or {H,E,N}
 o.AfterTurnStarted=function(s,id)if id==E and not o.NoNativeEnd then nativeEnd(s,o.StartFirst)end end
 o.Program=function(context,env,state)
  state.Wait=function(ms,fn)state.Later(ms,function()if not state.Closing then fn()end end)end
  return program(context,env,state)
 end
 return run(o)
end
local function holdForNative(state,_,token,info)
 -- The last token withdraws at once; holding it would let a native end
 -- exceed the declared budget.
 if info.Actor~=E or #state.Delivered>state.Budget then return end
 state.NativeTurns=(state.NativeTurns or 0)+1
 state.Wait(300,function()state.Next(token)end)
 return false
end
for _,startFirst in ipairs({false,true})do
 for _,order in ipairs({{H,E,N},{E,N,H},{N,H,E}})do
  local r=natives({Native=function(event,info)return event.Actor==E and (info==nil or info.Actor==E)end,OnTurn=holdForNative},
   {Order=order,StartFirst=startFirst})
  assert(not r.Error,r.Message or r.Error)
  assert(r.NativeEnds>=1 and r.Report.NativeEnds==r.NativeEnds,'native end not reported')
  assert(r.Ends+r.NativeEnds==4 and r.Report.EndCount==4 and #r.Report.Handoffs==4,'native end not counted as a handoff')
  local native=0;for _,row in ipairs(r.Report.Handoffs)do if row.Native then native=native+1;assert(row.Actor==E)end end
  assert(native==r.NativeEnds,'native handoff not marked')
  noExtraCalls(r)
 end
end
for _,row in ipairs({{nil,'unrequested TurnEnded'},{function()return false end,'unrequested TurnEnded'},
 {function()return 1 end,'unrequested TurnEnded'},{function()error('injected native rejection')end,'injected native rejection'}})do
 local r=natives({Native=row[1],OnTurn=holdForNative},{})
 assert(r.Error and tostring(r.Message):find(row[2],1,true),'unsafe native end accepted: '..tostring(r.Message))
end
-- The host's and the NPC's unrequested ends still fail with a validator.
for _,who in ipairs({H,N})do
 local r=natives({Native=function()return true end,OnTurn=function(state,_,token,info)
  if info.Actor==who and not state.Ended then state.Ended=true;state.Later(50,function()state.Emit('TurnEnded',who)end)
   state.Wait(300,function()state.Next(token)end);return false end
 end},{NoNativeEnd=true})
 assert(r.Error and tostring(r.Message):find('unrequested TurnEnded',1,true),'unrequested end of '..who..' accepted: '..tostring(r.Message))
end
-- A native end beyond MaxHandoffs fails; a native end within it still lets
-- the consumer withdraw from the next turn.
do
 local over=natives({Handoffs=2,Native=function()return true end,OnTurn=function(state,_,token,info)
  if info.Actor~=E then return end
  state.Wait(300,function()state.Next(token)end);return false
 end},{Order={H,N,E}})
 assert(over.Error and tostring(over.Message):find('handoff budget exhausted',1,true),tostring(over.Message))
 local within=natives({Handoffs=2,Native=function()return true end,OnTurn=holdForNative},{Order={H,E,N}})
 assert(not within.Error,within.Message or within.Error);assert(within.Ends==1 and within.NativeEnds==1 and within.Withdrawals==1)
 local refused=natives({Handoffs=2,Native=function()return true end,OnTurn=function(state,clock,token,info)
  if info.Actor~=E and #state.Delivered>state.Budget then
   local called=false;assert(not pcall(clock.Advance,clock,token,function()called=true end));assert(not called)
   state.Refused=true;return
  end
  return holdForNative(state,clock,token,info)
 end},{Order={H,E,N}})
 assert(not refused.Error and refused.Refused,refused.Message or refused.Error)
 local withdrawEnded=natives({Native=function()return true end,OnTurn=function(state,clock,token,info)
  if info.Actor~=E or state.WithdrawEnded then return end
  state.WithdrawEnded='pending'
  state.Wait(300,function()
   local ok,err=pcall(clock.Withdraw,clock,token,function()end);state.WithdrawEnded=not ok and tostring(err) or 'accepted'
   state.Next(token)
  end)
  return false
 end},{Order={H,E,N}})
 assert(not withdrawEnded.Error,withdrawEnded.Message or withdrawEnded.Error)
 assert(withdrawEnded.WithdrawEnded and withdrawEnded.WithdrawEnded:find('turn token',1,true),tostring(withdrawEnded.WithdrawEnded))
end
-- The extra may fall to 0 HP and keep its turns; the host may not.
do
 local downed=trioRun({},{Order={H,E,N},EndRequest=function(s,id)if id==E then s.Actors[E].Health.Hp=0 end end})
 assert(not downed.Error,downed.Message or downed.Error)
 local zero=false;for _,row in ipairs(downed.Seen)do if row.Extra and row.Extra.Health[1]==0 then zero=true end end
 assert(zero,'the validator never saw the downed extra')
 local fought=trioRun({},{Order={H,E,N},EndRequest=function(s,id)if id==E then s.Actors[E].Health.Hp=0;s.Actors[E].Fight=0 end end})
 assert(not fought.Error,fought.Message or fought.Error)
 local standing=trioRun({},{Order={H,E,N},EndRequest=function(s,id)if id==E then s.Actors[E].Fight=0 end end})
 assert(standing.Error,'a standing extra that cannot fight was accepted')
 local host=trioRun({},{Order={H,E,N},EndRequest=function(s,id)if id==E then s.Actors[H].Health.Hp=0 end end})
 assert(host.Error and tostring(host.Message):find('invalid health shape',1,true),tostring(host.Message))
end
-- A dead extra may leave the combat before withdrawal; later turns skip it.
-- An extra that leaves alive fails.
do
 local function leave(dead)
  return function(s,id)
   if id~=E or s.Left then return end
   s.Left=true
   local a=s.Actors[E];if dead then a.DeadFlag=1;a.Health.Hp=0;a.ServerCharacter.Dead=true end
   a.Combat=0;a.CombatParticipant=nil;a.TurnBased.IsInCombat_M=false
   for i=#s.Pool.CombatState.Participants,1,-1 do if s.Pool.CombatState.Participants[i].Uuid==E then table.remove(s.Pool.CombatState.Participants,i)end end
   s.Emit('LeftCombat',E,C)
  end
 end
 local departed=trioRun({},{Order={H,E,N},EndRequest=leave(true)})
 assert(not departed.Error,departed.Message or departed.Error)
 assert(departed.Report.Departed[E]==C and departed.Withdrawals==1 and departed.Deleted==1)
 for index,row in ipairs(departed.Delivered)do if index>2 then assert(row.Actor~=E,'a departed extra received a turn')end end
 local alive=trioRun({},{Order={H,E,N},EndRequest=leave(false)})
 assert(alive.Error and tostring(alive.Message):find('unexpected or duplicate combat exit',1,true),tostring(alive.Message))
end
-- The extra's own cast on its own turn, authorized by the consumer; never on
-- another actor's turn.
do
 local function cast(onActor,authorize)
  return trioRun({Activity=function(event,turn)return authorize and event.Actor==E and turn and turn.Actor==E end,
   OnTurn=function(state,_,token,info)
    if info.Actor~=onActor or state.Cast then return end
    state.Cast=true
    local a=state.Actors[E]
    a.SpellCastIsCasting={Cast={SpellCastState={Caster=a,Targets={{Target=state.Actors[N]}},
     SpellId={Prototype='Target_Test',OriginatorPrototype='Target_Test',SourceType='Spell',Source=E,ProgressionSource=C}},
     ServerSpellCastState={StoryActionId=6}}}
    state.Later(200,function()a.SpellCastIsCasting=nil;if not state.Closing then state.Next(token)end end)
    return false
   end},{Order={H,E,N}})
 end
 local own=cast(E,true);assert(not own.Error,own.Message or own.Error);assert(own.Deleted==1)
 local denied=cast(E,false);assert(denied.Error and tostring(denied.Message):find('cast not authorized by consumer',1,true),tostring(denied.Message))
 local foreign=cast(H,true);assert(foreign.Error and tostring(foreign.Message):find('actor already casting outside current host turn',1,true),tostring(foreign.Message))
end
-- The extra keeps its identity, faction and control while it is tracked.
do
 local r=trioRun({},{Order={H,E,N},EndRequest=function(s,id)if id==E then s.Actors[E].Faction=NEUTRAL end end})
 assert(r.Error and tostring(r.Message):find('extra structural field changed: Faction',1,true),tostring(r.Message))
end
-- Join: after Prepare and before Enter, once, for a ready owned actor in the
-- host's faction; Enter refuses without it.
do
 local early=trioRun({EarlyJoin=true},{Order={H,N,E}})
 assert(not early.Error and early.EarlyJoinError and early.EarlyJoinError:find('join requires a prepared clock',1,true),tostring(early.EarlyJoinError))
 local second=trioRun({SecondJoin=true},{Order={H,N,E}})
 assert(not second.Error and second.SecondJoinError and second.SecondJoinError:find('no extra actor slot',1,true),tostring(second.SecondJoinError))
 local missing=trioRun({SkipJoin=true},{Order={H,N,E}})
 assert(missing.Error and tostring(missing.Message):find('extra actors not joined',1,true) and not missing.EnterCalls,tostring(missing.Message))
 for _,row in ipairs({{H,'extra actor already owned'},{N,'extra actor already owned'},{'77777777-2222-3333-4444-555555555555','extra actor missing'}})do
  local r=trioRun({JoinId=row[1]},{Order={H,N,E}})
  assert(r.Error and tostring(r.Message):find(row[2],1,true) and not r.EnterCalls,tostring(r.Message))
 end
 for _,field in ipairs({'faction','fight','join','player','dead','hp'})do
  local r=trioRun({BeforeJoin=function(state)
   local a=state.Actors[E]
   if field=='faction'then a.Faction=NEUTRAL elseif field=='fight'then a.Fight=0 elseif field=='join'then a.Join=0
   elseif field=='player'then a.Player=1 elseif field=='dead'then a.ServerCharacter.Dead=true else a.Health.Hp=0 end
  end},{Order={H,N,E}})
  assert(r.Error and tostring(r.Message):find('extra actor not ready',1,true) and not r.EnterCalls,'unready extra joined: '..field..' '..tostring(r.Message))
 end
 local two=trioRun({Actors=2},{Order={H,N,E}})
 assert(two.Error and tostring(two.Message):find('no extra actor slot',1,true),tostring(two.Message))
 -- An extra that the relation does not pull in stops the first turn.
 local out=trioRun({},{Order={H,N,E},ExtraStaysOut=true})
 assert(out.Error and tostring(out.Message):find('turn start without complete owned combat, not entered: extra '..E,1,true) and out.Ends==0,tostring(out.Message))
 -- The fight opened by itself without the host, who stood in a cloud
 -- of darkness. The failure names it, and the cleanup withdraws the NPC before it acts.
 assert(not out.Withheld and out.Withdrawals==1 and out.Deleted==1 and not out.CleanupFailed,'a fight without its extra was not left: '..tostring(out.BarrierError or out.CleanupFailed))
 for _,order in ipairs({{E,N},{N,E}})do for _,auto in ipairs({false,true})do
  local host=trioRun({},{Order=order,HostStaysOut=true,AutoEntry=auto,Obscured={[H]='HeavilyObscured',[E]='Clear',[N]='Clear'}})
  assert(host.Error and tostring(host.Message):find('turn start without complete owned combat, not entered: host HeavilyObscured',1,true) and host.Ends==0,tostring(host.Message))
  assert(not host.Withheld and host.Withdrawals==1 and host.Deleted==1 and not host.CleanupFailed,'a fight without the host was not left: '..tostring(host.BarrierError or host.CleanupFailed))
  assert(host.Actors[E].Combat==0 and host.Actors[H].Combat==0 and host.Relation==nil,'the fight without the host goes on')
 end end
end
for _,row in ipairs({{{Actors=4},'invalid actor count'},{{Actors=1},'invalid actor count'},{{Actors='3'},'invalid actor count'},
 {{Actors=2.5},'invalid actor count'},{{Actors=2,Native=function()return true end},'invalid native turn end validator'},
 {{Native='yes'},'invalid native turn end validator'},{{Party='ally'},'invalid party allies'},{{Party={H}},'the host cannot be a party ally'}})do
 local r=trioRun(row[1],{Order={H,N,E}})
 assert(r.Error=='create-error' and tostring(r.Message):find(row[2],1,true),'invalid option accepted: '..tostring(r.Message))
end
-- Owned party allies: the host's roster may list a declared ally, whose own
-- changes never alter the host's structure; an undeclared second player still
-- fails, and a declared ally must be gone or an NPC again after cleanup.
do
 local undeclared=trioRun({},{Order={H,N,E},PartyMembers={P}})
 assert(undeclared.Error and tostring(undeclared.Message):find('host must be sole Player in roster',1,true) and not undeclared.EnterCalls,tostring(undeclared.Message))
 local function release(s)s.Actors[P].Exists=0 end
 local declared=trioRun({Party={P}},{Order={H,N,E},PartyMembers={P},OnFinish=release,EndRequest=function(s,id)
  if id==E then s.Actors[P].PartyMember=false;s.Actors[P].DeadFlag=1 end
 end})
 assert(not declared.Error,declared.Message or declared.Error);assert(declared.Deleted==1)
 local npcAgain=trioRun({Party={P}},{Order={H,N,E},PartyMembers={P},OnFinish=function(s)s.Actors[P].Player=0;s.PartyMembers={}end})
 assert(not npcAgain.Error,npcAgain.Message or npcAgain.Error)
 local kept=trioRun({Party={P}},{Order={H,N,E},PartyMembers={P}})
 assert(kept.Error=='cleanup-check' and kept.CleanupFailed,'a declared ally that stayed a player passed cleanup: '..tostring(kept.Error))
 local twoActors=run({Program=function(context,env)
  local clock=env.Ext.Require('Server/CombatTurnClock.lua').Create(context,context:CreateFixture(),{Party={P},
   ValidateActors=function()return true end,ValidateActivity=function()return false end})
  clock:Prepare(function()clock:Enter(function(token)clock:Advance(token,function(next)clock:Withdraw(next,function()context:Finish()end)end)end)end)
 end,PartyMembers={P},OnFinish=release})
 assert(not twoActors.Error,twoActors.Message or twoActors.Error)
end
-- Natural handoffs are opt-in, NPC-only, and preserve the strict event ledger.
local function naturalHandoff(options)
 local k=options or {}
 return run({StartBeforeEnd=k.StartBeforeEnd,Program=function(context,env,state)
  local fixture=context:CreateFixture();local clock
  clock=env.Ext.Require('Server/CombatTurnClock.lua').Create(context,fixture,{
   MaxHandoffs=2,TimeoutMs=12000,ValidateActors=function(v)
    return true
   end,ValidateActivity=function()return false end})
  clock:Prepare(function()clock:Enter(function(token,info)
   assert(info.Actor==H)
   if k.OnHost then clock:AdvanceNatural(token,function()error('host natural turn accepted')end);return end
   clock:Advance(token,function(npcToken,npcInfo)
    assert(npcInfo.Actor==N)
    if not k.NoEnd then state.Later(80,function()
     if k.ForeignEnd then state.Emit('TurnEnded',H)else state.NativeAITurnEnd(N)end
    end)end
    clock:AdvanceNatural(npcToken,function(hostToken,hostInfo)
     assert(hostInfo.Actor==H)
     clock:Withdraw(hostToken,function(report)state.NaturalReport=report;context:Finish()end)
    end)
   end)
  end)end)
 end})
end
for _,early in ipairs({false,true})do
 local r=naturalHandoff({StartBeforeEnd=early});assert(not r.Error,r.Message or r.Error)
 assert(r.Ends==1 and r.Deleted==1 and r.Withdrawals==1,'natural handoff issued EndTurn or lost cleanup')
 assert(#r.NaturalReport.Handoffs==2 and r.NaturalReport.Handoffs[2].Natural==true,'natural handoff evidence missing')
end
local naturalHost=naturalHandoff({OnHost=true})
assert(naturalHost.Error and tostring(naturalHost.Message):find('natural advance requires the owned NPC',1,true),'host native advance accepted')
local naturalTimeout=naturalHandoff({NoEnd=true})
assert(naturalTimeout.Error and naturalTimeout.Ends==1 and not naturalTimeout.NaturalReport,'missing AI turn end was accepted')
local naturalForeign=naturalHandoff({ForeignEnd=true})
assert(naturalForeign.Error and not naturalForeign.NaturalReport,'foreign end was accepted during a natural handoff')
-- The NPC ended a turn that the consumer still held, and BG3 announced the
-- host's next start before that end. With NPCTurnEnd the consumer finishes its hold and
-- its Advance delivers the open turn; without it, or for the host, the end stays foreign.
local function heldNPC(k,o)
 o.Program=function(context,env,state)
  local clock=env.Ext.Require('Server/CombatTurnClock.lua').Create(context,context:CreateFixture(),{
   MaxHandoffs=k.Handoffs or 3,TimeoutMs=30000,NPCTurnEnd=k.Admit,ValidateActors=function()return true end,ValidateActivity=function()return false end})
  local advances=0
  local function turn(token,info)
   state.Sequences=(state.Sequences or 0)+1;assert(info.Sequence==state.Sequences,'turn delivered out of sequence')
   if advances==(k.Handoffs or 3)then clock:Withdraw(token,function(report)state.HeldReport=report;context:Finish()end);return end
   advances=advances+1
   if info.Actor==(k.Who or N) and not (k.Once and state.HeldOnce)then
    state.HeldOnce=true
    state.Later(80,function()
     if k.Who==H then state.Emit('TurnEnded',H);return end
     if k.Item then state.Emit('TurnStarted',X);state.Later(20,function()state.Emit('TurnEnded',X)end)end
     state.NativeAITurnEnd(N)
    end)
    state.Later(400,function()if not state.Closing then clock:Advance(token,turn)end end)
   else clock:Advance(token,turn)end
  end
  clock:Prepare(function()clock:Enter(turn)end)
 end
 return run(o)
end
for _,first in ipairs({false,true})do for _,npcFirst in ipairs({false,true})do for _,item in ipairs({false,true})do
 local r=heldNPC({Admit=true,Item=item},{StartBeforeEnd=first,NPCFirst=npcFirst,BeforeEntryEvents=item and addInspector or nil})
 assert(not r.Error,r.Message or r.Error)
 local held=npcFirst and 2 or 1
 assert(r.Ends==3-held and r.HeldReport.NativeEnds==held and r.HeldReport.EndCount==3 and #r.HeldReport.Handoffs==3 and r.Deleted==1,'an own NPC end was not counted as a handoff')
end end end
for _,row in ipairs({{{},'without requested end'},{{Who=H,Admit=true},'unrequested TurnEnded'}})do
 local r=heldNPC(row[1],{StartBeforeEnd=true})
 assert(r.Error and tostring(r.Message):find(row[2],1,true),'an unauthorized end was accepted: '..tostring(r.Message))
end
local overHeld=heldNPC({Admit=true,Handoffs=1},{StartBeforeEnd=true,NPCFirst=true})
assert(not overHeld.Error and overHeld.Ends==0 and overHeld.Deleted==1,overHeld.Message or overHeld.Error)
-- BG3 counts a boundary after it delivers its events, so a one turn status put in
-- the callback was gone at once. SettledTurns delivers the turn once the boundary is counted;
-- an NPC that ends its turn before that is still handed to the consumer, with TurnLasts false.
local function settledTurns(mode,o,ai)
 local started,delivered={},{}
 o.Program=function(context,env,state)
  env.Ext.Timer.MonotonicTime=function()return state.Now end
  env.Ext.Osiris.RegisterListener('TurnStarted',1,'after',function(who)
   if who==H or who==N then started[#started+1]={Who=who,At=env.Ext.Timer.MonotonicTime()} end
   if who==N and ai then state.Later(ai,function()if state.CurrentTurn==N and not state.Closing then state.NativeAITurnEnd(N)end end)end
  end)
  local clock=env.Ext.Require('Server/CombatTurnClock.lua').Create(context,context:CreateFixture(),{
   MaxHandoffs=2,TimeoutMs=30000,SettledTurns=mode,ValidateActors=function()return true end,ValidateActivity=function()return false end})
  local function turn(token,info)
   delivered[#delivered+1]={Who=info.Actor,At=env.Ext.Timer.MonotonicTime(),Lasts=clock:TurnLasts(token)}
   if #delivered==3 then clock:Withdraw(token,function()context:Finish()end);return end
   clock:Advance(token,turn)
   assert(clock:TurnLasts(token)==false,'a ceded turn still lasts')
  end
  clock:Prepare(function()clock:Enter(turn)end)
 end
 local r=run(o)
 assert(not r.Error,r.Message or r.Error);assert(#delivered==3 and r.Deleted==1)
 for index,row in ipairs(delivered)do
  local late=row.At-started[index].At
  assert(row.Who==started[index].Who,'a turn went to another actor')
  assert(late>=(row.Who==H and 600 or mode=='all' and 200 or 0) and (row.Who==H or mode=='all' or late<100),row.Who..' delivered after '..late)
  assert(row.Lasts==(row.Who==H or not ai),'TurnLasts misses the end of the NPC')
 end
end
for _,start in ipairs({false,true})do for _,npcFirst in ipairs({false,true})do
 settledTurns('host',{StartBeforeEnd=start,NPCFirst=npcFirst})
 settledTurns('all',{StartBeforeEnd=start,NPCFirst=npcFirst})
end end
settledTurns('all',{StartBeforeEnd=true},100);settledTurns('all',{},100)
for _,option in ipairs({{NPCTurnEnd=1},{SettledTurns=true}})do
local badOption=run({Program=function(context,env)
 option.ValidateActors,option.ValidateActivity=function()return true end,function()return false end
 local ok,err=pcall(env.Ext.Require('Server/CombatTurnClock.lua').Create,context,context:CreateFixture(),option)
 assert(not ok and tostring(err):find(option.NPCTurnEnd and 'invalid NPC turn end option' or 'invalid settled turns option',1,true));context:Finish()
end})
assert(not badOption.Error,badOption.Message or badOption.Error)
end
-- The example of README.md, as it is written there.
do
 local text=assert(io.open('README.md')):read('a')
 local body=assert(text:match('\nRun = (function%(context%)\n    local clock = .-\nend)\n```'),'README has no clock example')
 local readme=run({Program=function(ctx,env)
  env.Mods.BG3InGameHarness.CombatTurnClock=env.Ext.Require('Server/CombatTurnClock.lua')
  assert(load('return '..body,'README','t',env))()(ctx)
 end})
 assert(not readme.Error and readme.Ends==1 and readme.Deleted==1,readme.Message or readme.Error)
end
-- Only a mod that called Install before the session may create a clock.
do
 local env=setmetatable({Mods={BG3InGameHarness={EntityIdentity={}}},Ext={}},{__index=_G})
 local clock=assert(loadfile(CORE..'Server/CombatTurnClock.lua','t',env))()
 local ok,err=pcall(clock.Create,{},{},{ValidateActors=print,ValidateActivity=print})
 assert(not ok and tostring(err):find('call CombatTurnClock.Install() from the bootstrap of your mod',1,true),tostring(err))
end
print('Combat turn clock tests passed ('..cases..' cases; orchestration only)')
