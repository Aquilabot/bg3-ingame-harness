ModuleUUID = '41d551b8-e0c1-4c12-8a29-1be03b5f9054'
local ROOT = 'mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/'
local OBSERVER = '11111111-1111-4111-8111-111111111111'
local SOURCE = '22222222-2222-4222-8222-222222222222'
local TARGET = '33333333-3333-4333-8333-333333333333'
local RUN = '44444444-4444-4444-8444-444444444444'
local EVENT = '55555555-5555-4555-8555-555555555555'
local FOREIGN = '66666666-6666-4666-8666-666666666666'
local SECOND = '77777777-7777-4777-8777-777777777777'
local SPELL = 'Interrupt_EX_TEST_Acceptance'
local count = 0
local function test(name, body)
    body(); count = count + 1; print('PASS ' .. name)
end
local function setup(options)
    options = options or {}
    local time, timers, deferred, barriers, checkpoints, errors = 1000, {}, {}, {}, {}, {}
    local entities, rows, writes, artifacts, spellRows = {}, {}, {}, {}, {}
    -- The server answers through the client popup, so a request to the client is the only write.
    local handler, answered = nil, 0
    local channel = {SetHandler=function(_,f) handler=f end, SendToClient=function(_,message,user)
        if options.sendFailure or options.sendFailureSlot==message.slot then error('client send failed') end
        writes[#writes+1]={message.slot,message.decision,message=message,user=user}
    end}
    local interrupt = { InterruptData = { Interrupt = SPELL, Caster = OBSERVER } }
    entities.i = interrupt
    for _, id in ipairs({OBSERVER, SOURCE, TARGET, FOREIGN, SECOND}) do entities[id] = {Uuid={EntityUuid=id}} end
    local identity = {Canonical=function(value)
        if type(value)=='string' and value:match('^%x%x%x%x%x%x%x%x%-') then return value end
        return value and value.Uuid and value.Uuid.EntityUuid or nil
    end}
    local usage, functors, preferences = {}, {}, {}
    Mods = {BG3InGameHarness={EntityIdentity=identity,InterruptPreferences={OwnInterruptPattern='^Interrupt_EX_',Owned=function(id) return type(id)=='string' and id:match('^Interrupt_EX_[%w_]+$')~=nil end,Automatic=function(_,actor,id,owns)
        if options.noPreference then error('Native interrupt preferences unavailable') end
        assert(owns(actor)==true and owns(FOREIGN)==false)
        preferences[#preferences+1]={actor,id};return 2,{Before=3,After=2,Silenced={}}
    end}}}
    Ext = {
        Timer={ClockEpoch=function() return time/1000 end,
            WaitForRealtime=function(ms, callback) local t={at=time+ms, run=callback}; timers[#timers+1]=t; return t end,
            Cancel=function(timer) timer.cancelled=true end},
        Entity={Get=function(id) return entities[id] or id end, GetAllEntitiesWithComponent=function(name)
            if options.brokenRead then error('native read unavailable') end
            if name=='ServerInterruptDataSingleton' then return {{ServerInterruptDataSingleton={Events=rows}}} end
            if name=='ServerSpellCastInterrupt' then return spellRows end
            error('unexpected component '..name)
        end,OnCreateDeferred=function(name,f) assert(name=='ServerInterruptUsed');usage[#usage+1]=f end},
        Events={AfterExecuteFunctor={Subscribe=function(_,f) functors[#functors+1]=f end}},
        System=setmetatable({},{__index=function(_,key) error('server system '..key..' must stay untouched') end}),
        Net={CreateChannel=function(module,name) assert(module==ModuleUUID and name=='HarnessInterruptDecision'); return channel end},
        Json={Stringify=function(value) artifacts[#artifacts+1]=value;return '{}' end},
        IO={SaveFile=function() return true end,LoadFile=function() return '{}' end},
    }
    Osi = {Exists=function(id) return entities[id] and 1 or 0 end,
        IsPlayer=function(id) return (id==OBSERVER or id==options.player) and 1 or 0 end,
        GetReservedUserID=function() return options.unreserved and 0 or 1 end}
    local active=true
    local context = {BeforeCleanup=function(_,_,f) barriers[#barriers+1]=f end,
        Defer=function(_,f) deferred[#deferred+1]=f end,
        Checkpoint=function(self, phase, fields) dofile('lua-tests/fixtures/harness-context.lua').Checkpoint(self, phase, fields); checkpoints[#checkpoints+1]={phase,fields}; return active end,
        Error=function(_,code,message) errors[#errors+1]={code,message} end}
    local fixture={OwnsActor=function(_,id) return id~=FOREIGN and entities[id]~=nil end}
    local request={runId=RUN,scenarioId='example.interrupt-probe',stepId='window',sequence=1,
        observerUuid=OBSERVER,sourceUuid=SOURCE,targetUuid=TARGET,interruptId=SPELL,decision=options.decision or 'Use',deadline=5000,expiresAt=20000}
    local module=dofile(ROOT..'Server/InterruptProbe.lua')
    local result, triggers = nil, 0
    local function add(target, observer, handle, eventId)
        rows[#rows+1]={EventUuid=eventId or EVENT,Event={Event={Source=SOURCE,Target=target or TARGET,Event={field_0=0}},
            UndecidedInterrupts={[observer or OBSERVER]={handle or "i"}}}}
    end
    local function start(trigger)
        return module.Start(context,fixture,request,function() return active end,function()
            triggers=triggers+1; if trigger then trigger() else add() end
        end,function(value) if options.readyFailure then error('scenario callback failed') end;result=value end)
    end
    local function tick(ms)
        time=time+(ms or 50)
        local copy=timers;timers={}
        for _,t in ipairs(copy) do
            if not t.cancelled then
                if t.at<=time then t.run() else timers[#timers+1]=t end
            end
        end
    end
    local function reply(overrides,userId)
        answered=answered+1
        local message={};for k,v in pairs(assert(writes[answered],'nothing to answer').message) do message[k]=v end
        message.deadline,message.status,message.report=nil,'answered',{popupClosed=true}
        for k,v in pairs(overrides or {}) do message[k]=v end
        handler(message,userId or 1)
    end
    -- ServerInterruptUsed as SE hands it out: a map of interrupt entity to a map keyed by event.
    local function use(source,target,handle)
        assert(#usage==1,'one engine subscription')
        usage[1](nil,nil,{Interrupts={[handle or 'i']={[{Source=source or SOURCE,Target=target or TARGET}]={}}}})
    end
    -- One execution of the functors of a reaction. An answer to a roll changes the roll first and
    -- applies the statuses in a second pass; ServerInterruptUsed never names it.
    local function execute(overrides)
        assert(#functors==1,'one functor subscription')
        local params={Type='StatsFunctorContextType(Interrupt)',Originator={InterruptId=SPELL},Observer=OBSERVER,Source=SOURCE,Target=TARGET,
            OnlyAllowRollAdjustments=false}
        for k,v in pairs(overrides or {}) do params[k]=v end
        functors[1]({Params=params})
    end
    return {use=use,execute=execute,usage=usage,preferences=preferences,reply=reply,rewind=function() answered=answered-1 end,start=start,add=add,tick=tick,request=request,writes=writes,rows=rows,spellRows=spellRows,
        barriers=barriers,deferred=deferred,errors=errors,checkpoints=checkpoints,artifacts=artifacts,
        result=function() return result end,triggers=function() return triggers end,
        deactivate=function() active=false end,interrupt=interrupt,entities=entities,module=module}
end

test('requests one popup answer, then waits for its reply and the native drain',function()
    local s=setup();s.start();s.tick()
    assert(#s.writes==1 and s.writes[1][1]=='primary' and s.writes[1][2]=='Use' and s.writes[1].user==1)
    local m=s.writes[1].message
    assert(m.observerUuid==OBSERVER and m.targetUuid==TARGET and m.interruptId==SPELL and m.deadline==5000)
    assert(s.artifacts[#s.artifacts].phase=='answer-requested' and not s.artifacts[#s.artifacts].decisionSubmitted)
    s.rows[1]=nil;s.tick();assert(s.result()==nil,'a drained window without the popup reply is not an answer')
    s.add();s.reply();s.tick();assert(s.result()==nil and #s.writes==1,'an answered popup still needs the native drain')
    s.rows[1]=nil;s.tick()
    local r=s.result();assert(r and r.requestObserved and r.decisionSubmitted and r.resolved and r.eventUuid==EVENT)
    assert(r.observerUuid==OBSERVER and r.sourceUuid==SOURCE and r.targetUuid==TARGET)
    assert(s.barriers[1]()==true)
end)

test('an answer delay leaves the window open that long and no longer',function()
    local s=setup();s.request.answerDelayMs=600;s.start()
    for _=1,11 do s.tick() end;assert(#s.writes==0,'answered before a person could')
    s.tick();assert(#s.writes==1 and s.writes[1][2]=='Use')
    s.reply();s.rows[1]=nil;s.tick();assert(s.result().resolved)
    for _,bad in ipairs({-1,5001,0/0,'600'}) do local o=setup();o.request.answerDelayMs=bad;assert(not pcall(o.start) and o.triggers()==0) end
end)

test('declines by name',function()
    local s=setup({decision='Ignore'});s.start();s.tick();assert(s.writes[1][2]=='Ignore')
end)

test('a popup error fails the run once and its Use is never repeated',function()
    local s=setup();s.start();s.reply({status='error',error='reaction-popup-not-answered'})
    assert(#s.errors==1 and s.errors[1][2]:find('reaction%-popup%-not%-answered'))
    s.tick();assert(#s.writes==1 and s.artifacts[#s.artifacts].client.error=='reaction-popup-not-answered')
    assert(s.barriers[1]()==false and #s.writes==2 and s.writes[2][1]=='cleanup-1' and s.writes[2][2]=='Ignore')
    s.reply();s.rows[1]=nil;assert(s.barriers[1]()==true and #s.writes==2)
end)

test('replies from another user, step, target or decision are ignored',function()
    local s=setup();s.start()
    for _,bad in ipairs({{stepId='other'},{targetUuid=SECOND},{decision='Ignore'},{slot='secondary'},{status='maybe'}}) do
        s.reply(bad);s.rewind()
    end
    s.reply(nil,2);s.rewind();s.rows[1]=nil;s.tick();assert(s.result()==nil and #s.errors==0)
    s.reply();s.tick();assert(s.result())
end)

test('no-window observation is bounded and never submits a decision',function()
    local s=setup({decision='Observe'});s.start(function() end);s.tick(3999);assert(s.result()==nil)
    s.tick(1);assert(s.result().absence and not s.result().requestObserved and #s.writes==0)
end)

test('an automatic reaction needs the engine record of its use and opens no window',function()
    local s=setup({decision='Automatic'});s.start(function() end)
    assert(#s.preferences==1 and s.preferences[1][1]==OBSERVER and s.preferences[1][2]==SPELL)
    s.tick();assert(s.result()==nil,'nothing used yet')
    s.use();s.tick()
    local r=s.result();assert(r and r.used==true and r.resolved==true and r.decision=='Automatic')
    assert(r.requestObserved==false and #r.uses==1 and r.uses[1].source==SOURCE and r.preference.After==2)
    assert(#s.writes==0 and #s.errors==0 and s.barriers[1]()==true)
end)

test('a reaction to a roll or to a damage instance is known by the functors it executed',function()
    local s=setup({decision='Automatic'});s.start(function() end)
    s.execute({OnlyAllowRollAdjustments=true});s.tick();assert(s.result()==nil,'the statuses of the reaction do not exist yet')
    s.tick(150);s.execute();s.tick()
    local r=s.result();assert(r and r.used==true and r.resolved==true and r.decision=='Automatic' and #r.uses==1)
    assert(r.uses[1].reading=='functors' and r.uses[1].source==SOURCE and r.uses[1].target==TARGET and #s.errors==0)
    -- The creature that saves may be the Source of its own roll.
    local o=setup({decision='Automatic'});o.start(function() end);o.execute({Source=TARGET,Target=SOURCE});o.tick();assert(o.result().used)
end)

test('the functors of anything else are not the reaction',function()
    local s=setup({decision='Automatic'});s.start(function() end)
    for _,other in ipairs({{Type='StatsFunctorContextType(Attack)'},{Originator={InterruptId='Interrupt_EX_TEST_Other'}},
        {Originator={}},{Observer=SECOND},{Source=SECOND},{Target=SECOND}}) do s.execute(other) end
    s.tick();assert(s.result()==nil);s.tick(4000)
    assert(#s.errors==1 and s.errors[1][2]:find('did not use the automatic reaction',1,true))
    assert(#s.artifacts[#s.artifacts].uses==2,'a pair with a stranger is evidence only')
    -- A finished probe reads no more.
    local early=setup({decision='Automatic'});early.start(function() end);early.execute();early.tick();assert(early.result().used)
    early.execute();assert(#early.result().uses==1,'a finished probe kept reading')
    local asked=setup({decision='Ignore'});asked.start();assert(#asked.usage==0,'only an automatic request reads its use')
end)

test('a use of another source, target or observer is evidence and not the reaction',function()
    local s=setup({decision='Automatic'});s.start(function() end)
    s.entities.j={InterruptData={Interrupt=SPELL,Caster=SECOND}}
    s.entities.k={InterruptData={Interrupt='Interrupt_EX_TEST_Other',Caster=OBSERVER}}
    s.use(SECOND);s.use(nil,SECOND);s.use(nil,nil,'j');s.use(nil,nil,'k');s.tick();assert(s.result()==nil)
    s.tick(4000)
    assert(#s.errors==1 and s.errors[1][2]:find('did not use the automatic reaction',1,true))
    assert(#s.artifacts[#s.artifacts].uses==2)
end)

test('a use whose event names nobody counts, an unreadable record does not',function()
    local s=setup({decision='Automatic'});s.start(function() end)
    s.usage[1](nil,nil,{});s.tick();assert(s.result()==nil)
    s.usage[1](nil,nil,{Interrupts={i={[{}]={}}}});s.tick();assert(s.result().used)
    local o=setup({decision='Automatic'});o.start(function() end);o.usage[1](nil,nil,{});o.tick(4000)
    assert(o.errors[1][2]:find('usage unreadable',1,true))
end)

test('a question on an automatic preference fails and cleanup declines it',function()
    local s=setup({decision='Automatic'});s.start()
    s.tick();s.rows[1]=nil;s.tick();assert(#s.errors==0,'a passing state is no question')
    s.add();s.tick();s.tick(950);assert(#s.errors==0)
    s.tick(50);assert(#s.errors==1 and s.errors[1][2]:find('BG3 asks although',1,true) and #s.writes==0)
    assert(s.barriers[1]()==false and s.writes[1][2]=='Ignore')
    s.reply();s.rows[1]=nil;assert(s.barriers[1]()==true)
end)

test('an automatic request that cannot set its preference never triggers',function()
    local s=setup({decision='Automatic',noPreference=true});s.start()
    assert(s.triggers()==0 and #s.errors==1 and s.errors[1][2]:find('preferences unavailable',1,true) and s.barriers[1]()==true)
    for _,key in ipairs({'secondaryTargetUuid','answerDelayMs'}) do
        local o=setup({decision='Automatic'});o.request[key]=key=='answerDelayMs' and 100 or SECOND
        assert(not pcall(o.start) and o.triggers()==0)
    end
end)

test('observe records an unexpected own window and ignores it once',function()
    local s=setup({decision='Observe'});s.start();s.tick();assert(s.writes[1][2]=='Ignore')
    s.reply();s.rows[1]=nil;s.tick();assert(s.result().requestObserved and not s.result().absence)
end)

test('refuses foreign actors before the trigger',function()
    local s=setup();s.request.targetUuid=FOREIGN
    assert(not pcall(s.start));assert(s.triggers()==0 and #s.writes==0)
end)

test('refuses an actor without player reservation',function()
    local s=setup({unreserved=true});assert(not pcall(s.start));assert(s.triggers()==0)
end)

test('cannot take over an existing native window',function()
    local s=setup();s.add();assert(not pcall(s.start));assert(s.triggers()==0 and #s.writes==0)
end)

test('keeps other observers and endpoint mismatches untouched',function()
    local s=setup();s.start(function() s.add(FOREIGN) end);s.tick();assert(#s.writes==0)
    s.tick(4000);assert(#s.errors==1 and s.result()==nil)
end)

test('stale run cannot answer; cleanup declines what it left open',function()
    local s=setup();s.start(function() s.add();s.deactivate() end);s.tick();assert(#s.writes==0)
    assert(s.barriers[1]()==false and #s.writes==1 and s.writes[1][2]=='Ignore')
    assert(s.barriers[1]()==false and #s.writes==1,'one decline only')
    s.rows[1]=nil;assert(s.barriers[1]()==true)
end)

test('cleanup never replaces an answer that has already been requested',function()
    local s=setup();s.start();s.tick();assert(s.barriers[1]()==false and #s.writes==1)
    s.rows[1]=nil;assert(s.barriers[1]()==true)
end)

test('a cleanup decline never outlives the command that the client checks',function()
    local s=setup();s.start(function() s.add();s.deactivate() end);s.tick(4100)
    s.barriers[1]();assert(#s.writes==1 and s.writes[1].message.deadline==9600)
    s=setup();s.start(function() s.add();s.deactivate() end);s.tick(17000)
    s.barriers[1]();assert(#s.writes==1 and s.writes[1].message.deadline==20000)
    s=setup();s.start(function() s.add();s.deactivate() end);s.tick(19000)
    assert(s.barriers[1]()==false and #s.writes==0)
    for _,bad in ipairs({4999,0/0,'20000'}) do local o=setup();o.request.expiresAt=bad;assert(not pcall(o.start) and o.triggers()==0) end
end)

test('cleanup declines the window of every owned player, one at a time',function()
    -- The popup can hold one event for each owned player. Once only the observer's was
    -- declined, and the other one kept Force Turn Based until the cleanup was withheld.
    local s=setup({decision='Ignore',player=SECOND})
    s.entities.j={InterruptData={Interrupt=SPELL,Caster=SECOND}}
    s.start(function() s.add();s.add(SECOND,SECOND,'j',RUN) end)
    assert(#s.writes==1 and s.writes[1].message.observerUuid==OBSERVER)
    s.reply();table.remove(s.rows,1);s.tick();assert(s.result(),'the observer answered its own window')
    local settled,fault=s.barriers[1]();assert(settled==false and #s.writes==2)
    local m=s.writes[2].message
    assert(m.slot=='cleanup-1' and m.observerUuid==SECOND and m.interruptId==SPELL and m.decision=='Ignore')
    assert(s.barriers[1]()==false and #s.writes==2,'a decline in flight is awaited')
    s.reply();s.rows[1]=nil;settled,fault=s.barriers[1]()
    assert(settled==true and fault.Fault:find(SPELL..' observer='..SECOND,1,true),'the unanswered window passed unnoticed')
end)

test('a decline that did not take is asked again, the least asked window first',function()
    local s=setup();s.entities.i2={InterruptData={Interrupt=SPELL,Caster=OBSERVER}}
    s.start(function() s.add();s.add(nil,nil,'i2',RUN) end);assert(#s.errors==1)
    s.barriers[1]();assert(#s.writes==1)
    s.reply({status='error',error='reaction-popup-not-answered'});s.barriers[1]();assert(#s.writes==1)
    s.tick(500);s.barriers[1]();assert(#s.writes==2)
    -- No reply at all: the client's own deadline releases the next one.
    s.tick(4500);s.barriers[1]();assert(#s.writes==2);s.tick(500);s.barriers[1]();assert(#s.writes==3)
    local asked={};for _,row in ipairs(s.artifacts[#s.artifacts].declines) do asked[#asked+1]=row.interruptHandle end
    assert(table.concat(asked,',')=='i,i2,i')
    s.reply({},2);s.rows[1]=nil;s.rows[2]=nil;local settled,fault=s.barriers[1]();assert(settled==true and fault==nil)
end)

test('a window that a held cast opens during cleanup is declined and is no fault',function()
    local s=setup();s.start(function() end);s.tick(4000);assert(#s.errors==1)
    assert(s.barriers[1]()==true);s.add();assert(s.barriers[1]()==false and #s.writes==1 and s.writes[1][2]=='Ignore')
    s.reply();s.rows[1]=nil;local settled,fault=s.barriers[1]();assert(settled==true and fault==nil)
end)

test('an answer the client never confirms is awaited for a bounded time',function()
    local s=setup();s.request.deadline=15000;s.start();assert(#s.writes==1);s.deactivate()
    s.barriers[1]();s.tick(5900);s.barriers[1]();assert(#s.writes==1)
    s.tick(100);s.barriers[1]();assert(#s.writes==2 and s.writes[2][2]=='Ignore')
end)

test('an unreadable poll during cleanup is retried, not thrown',function()
    local s=setup();s.start(function() s.add();s.deactivate() end)
    s.spellRows[1]={ServerSpellCastInterrupt={Event=s.rows[1].Event}}
    local ok,settled=pcall(s.barriers[1]);assert(ok and settled==false)
    assert(s.artifacts[#s.artifacts].error:find('spell interrupt identity unavailable'))
    s.spellRows[1]=nil;s.rows[1]=nil;assert(s.barriers[1]()==true)
end)

test('ambiguous concurrent requests fail without answering either',function()
    local s=setup();s.entities.i2={InterruptData={Interrupt=SPELL,Caster=OBSERVER}}
    s.start(function() s.add();s.add(nil,nil,'i2') end);s.tick()
    assert(#s.errors==1 and #s.writes==0 and s.barriers[1]()==false)
end)

test('read failure cannot become successful absence',function()
    local s=setup({brokenRead=true,decision='Observe'});assert(not pcall(s.start))
    assert(s.triggers()==0 and s.result()==nil)
end)

test('expired request cannot trigger',function()
    local s=setup();s.request.deadline=1000;assert(not pcall(s.start));assert(s.triggers()==0)
end)

test('one active probe and one trigger per run',function()
    local s=setup();s.start();assert(not pcall(s.start));assert(s.triggers()==1)
end)

test('unknown observer window blocks the initial trigger and is declined at cleanup',function()
    local s=setup();s.interrupt.InterruptData.Interrupt='Interrupt_Other';s.add()
    assert(not pcall(s.start),'unknown native window must block arming');assert(s.triggers()==0)
    s=setup();s.start(function() s.interrupt.InterruptData.Interrupt='Interrupt_Other';s.add() end)
    assert(#s.writes==0 and s.barriers[1]()==false and #s.writes==1)
    assert(s.writes[1].message.interruptId=='Interrupt_Other' and s.writes[1][2]=='Ignore')
end)

test('ready callback failure reaches the harness error path',function()
    local s=setup({readyFailure=true});s.start();s.reply();s.rows[1]=nil;s.tick()
    assert(#s.errors==1 and s.errors[1][2]:find('scenario callback failed'))
end)

test('a throwing client send is never retried during cleanup',function()
    local s=setup({sendFailure=true});s.start();assert(#s.errors==1 and #s.writes==0)
    assert(s.barriers[1]()==false and #s.writes==0)
end)

test('late observer window after success is declined, and fails the run that passed',function()
    local s=setup();s.start();s.reply();s.rows[1]=nil;s.tick();assert(s.result())
    s.add();assert(s.barriers[1]()==false,'successful drain cannot authorize a later window')
    assert(s.artifacts[#s.artifacts].late==SPELL..' observer='..OBSERVER,'late window evidence missing')
    assert(#s.writes==2 and s.writes[2][2]=='Ignore')
    s.reply();s.rows[1]=nil;local settled,fault=s.barriers[1]()
    assert(settled==true and fault.Fault:find('unanswered native window at cleanup: '..SPELL,1,true))
end)

test('readonly drain handle gates player release and detects late requests',function()
    local s=setup();local handle=s.start();assert(handle and not handle:IsDrained())
    s.reply();s.rows[1]=nil;s.tick();assert(handle:IsDrained())
    s.add();assert(not handle:IsDrained())
    s.rows[1]=nil;s.spellRows[1]={ServerSpellCastInterrupt={Event={}}}
    local ok,drained=pcall(handle.IsDrained);assert(ok and drained==false,'an unreadable poll ended the wait')
end)

test('unknown native Caster mapping is preserved as discovery evidence without answering',function()
    local s=setup();s.interrupt.InterruptData.Caster=FOREIGN;s.start();s.tick(4000)
    assert(#s.writes==0 and #s.errors==1)
    local artifact=s.artifacts[#s.artifacts]
    assert(artifact.events[1] and artifact.events[1].casterUuid==FOREIGN,'native unknown shape was discarded')
end)

test('one native option mirrored across channels is answered only once',function()
    local s=setup();s.start(function()
        s.add();s.spellRows[1]={ServerSpellCastInterrupt={SpellCastGuid=RUN,Event=s.rows[1].Event}}
    end)
    assert(#s.errors==0 and #s.writes==1,'mirrored option was treated as two requests')
    s.rows[1]=nil;s.tick();assert(#s.errors==0 and #s.writes==1,'channel handoff changed identity')
    s.reply();s.spellRows[1]=nil;s.tick()
    assert(s.result().resolved and s.result().channels.singleton==EVENT and s.result().channels.spell==RUN)
end)

test('same native handle with inconsistent endpoint identities is rejected',function()
    local s=setup();s.start(function()
        s.add();s.spellRows[1]={ServerSpellCastInterrupt={SpellCastGuid=RUN,Event={Event={Source=SOURCE,Target=FOREIGN},
            UndecidedInterrupts={[OBSERVER]={'i'}}}}}
    end)
    assert(#s.errors==1 and #s.writes==0,'contradictory duplicated native option was answered')
end)

test('one authorized secondary target receives Ignore and both native windows must drain',function()
    local s=setup();s.request.secondaryTargetUuid=SECOND
    s.entities.i2={InterruptData={Interrupt=SPELL,Caster=OBSERVER}}
    s.start(function() s.add();s.add(SECOND,nil,'i2',RUN) end)
    assert(#s.errors==0 and #s.writes==2 and s.writes[1][2]=='Use' and s.writes[2][1]=='secondary' and s.writes[2][2]=='Ignore')
    s.reply();s.rows[1]=nil;s.rows[2]=nil;s.tick();assert(not s.result())
    s.reply();s.tick()
    local r=s.result();assert(r and r.resolved and r.secondary.requestObserved and r.secondary.decision=='Ignore')
    assert(r.secondary.decisionSubmitted and r.secondary.resolved and not r.secondary.absence)
end)

test('an absent secondary target keeps the bounded observation open after primary drain',function()
    local s=setup();s.request.secondaryTargetUuid=SECOND;s.start()
    s.reply();s.rows[1]=nil;s.tick();assert(not s.result(),'secondary observation ended early')
    s.tick(3950)
    assert(s.result().secondary.absence and not s.result().secondary.requestObserved and #s.writes==1)
end)

test('an earlier secondary window cannot spend the primary reaction',function()
    local s=setup();s.request.secondaryTargetUuid=SECOND
    s.entities.i2={InterruptData={Interrupt=SPELL,Caster=OBSERVER}}
    s.start(function() s.add(SECOND,nil,'i2',RUN) end)
    assert(#s.writes==1 and s.writes[1][1]=='secondary' and s.writes[1][2]=='Ignore')
    s.reply();s.rows[1]=nil;s.add();s.tick();assert(#s.writes==2 and s.writes[2][2]=='Use')
    s.reply();s.rows[1]=nil;s.tick();assert(s.result().resolved)
end)

test('secondary target must be distinct and owned',function()
    for _,actor in ipairs({FOREIGN,TARGET,SOURCE,OBSERVER}) do
        local s=setup();s.request.secondaryTargetUuid=actor
        assert(not pcall(s.start),'unauthorized secondary '..actor);assert(s.triggers()==0)
    end
end)

test('a spell entity that lost its component is stale, not an unreadable window',function()
    -- Every assertion had passed and this read alone withheld the cleanup.
    local s=setup();s.start();s.spellRows[1]={};s.tick();assert(#s.errors==0 and #s.writes==1)
    s.reply();s.rows[1]=nil;s.tick();assert(s.result() and s.result().resolved)
    assert(s.barriers[1]()==true,'an ended cast withheld cleanup')
    assert(s.artifacts[#s.artifacts].staleSpellEntities>0,'stale entities left no evidence')
    assert(#s.module.Windows(OBSERVER)==0)
end)

test('a stale spell entity does not hide a real leftover behind it',function()
    local s=setup();s.start();s.reply();s.rows[1]=nil;s.tick();assert(s.result())
    local event={Event={Source=SOURCE,Target=TARGET},UndecidedInterrupts={[OBSERVER]={'i'}}}
    s.spellRows[1]={};s.spellRows[2]={ServerSpellCastInterrupt={SpellCastGuid=RUN,Event=event}}
    assert(s.barriers[1]()==false and #s.module.Windows(OBSERVER)==1)
end)

test('one of our interrupts for another source or target fails at once and names itself',function()
    -- A reaction that opens with the attacker as its victim is a defect of the mechanic.
    local s=setup({decision='Ignore'});s.start(function() s.add(SECOND) end)
    assert(#s.errors==1 and #s.writes==0)
    local message=s.errors[1][2]
    assert(message:find('uncorrelated native interrupt remains on observer: '..SPELL,1,true)
        and message:find('target='..SECOND,1,true) and message:find('target='..TARGET,1,true),message)
    assert(s.barriers[1]()==false)
end)

test('a window of a foreign interrupt is recorded, never answered in the run and never closed over',function()
    local s=setup();s.entities.o={InterruptData={Interrupt='Interrupt_AttackOfOpportunity',Caster=OBSERVER}}
    s.start(function() s.add(SOURCE,nil,'o',RUN);s.add() end)
    assert(#s.errors==0 and #s.writes==1 and s.writes[1].message.interruptId==SPELL)
    s.reply();s.rows[2]=nil;s.tick();assert(s.result()==nil and #s.writes==1,'closed over a foreign window')
    s.rows[1]=nil;s.tick();assert(s.result().resolved and s.barriers[1]()==true)
    local seen=false;for _,row in ipairs(s.result().events) do seen=seen or row.interruptId=='Interrupt_AttackOfOpportunity' end
    assert(seen,'foreign window left no evidence')
end)

test('a foreign window that stays open fails at the deadline by name',function()
    local s=setup();s.entities.o={InterruptData={Interrupt='Interrupt_AttackOfOpportunity',Caster=OBSERVER}}
    s.start(function() s.add(SOURCE,nil,'o',RUN);s.add() end);s.reply();s.rows[2]=nil;s.tick(4000)
    assert(#s.errors==1 and s.errors[1][2]:find('foreign window open: Interrupt_AttackOfOpportunity',1,true))
    assert(#s.writes==1 and s.barriers[1]()==false and #s.writes==2 and s.writes[2][2]=='Ignore')
end)

test('a mismatched secondary option never receives an answer',function()
    local s=setup();s.request.secondaryTargetUuid=SECOND
    s.entities.i2={InterruptData={Interrupt='Interrupt_Other',Caster=OBSERVER}}
    s.start(function() s.add(SECOND,nil,'i2',RUN) end)
    s.tick(4000);assert(#s.writes==0 and #s.errors==1)
end)

test('duplicate handle associated with a second observer is rejected',function()
    local s=setup();s.start(function()
        s.add();s.spellRows[1]={ServerSpellCastInterrupt={SpellCastGuid=RUN,Event={Event={Source=SOURCE,Target=TARGET},
            UndecidedInterrupts={[FOREIGN]={'i'}}}}}
    end)
    assert(#s.errors==1 and #s.writes==0)
end)

test('delayed authorized secondary is ignored before the observation closes',function()
    local s=setup();s.request.secondaryTargetUuid=SECOND
    s.entities.i2={InterruptData={Interrupt=SPELL,Caster=OBSERVER}}
    s.start();s.reply();s.rows[1]=nil;s.tick();assert(not s.result())
    s.add(SECOND,nil,'i2',RUN);s.tick();assert(#s.writes==2 and s.writes[2][2]=='Ignore')
    s.reply();s.rows[1]=nil;s.tick();assert(s.result().secondary.resolved)
end)

test('secondary send failure is recorded and never retried',function()
    local s=setup({sendFailureSlot='secondary'});s.request.secondaryTargetUuid=SECOND
    s.entities.i2={InterruptData={Interrupt=SPELL,Caster=OBSERVER}}
    s.start(function() s.add();s.add(SECOND,nil,'i2',RUN) end)
    assert(#s.writes==1 and #s.errors==1 and s.barriers[1]()==false)
    local secondary=s.artifacts[#s.artifacts].secondary
    assert(secondary.requestObserved and secondary.decisionAttempted and not secondary.decisionSubmitted)
end)

test('cancellation declines both windows of a two target request in turn',function()
    local s=setup();s.request.secondaryTargetUuid=SECOND
    s.entities.i2={InterruptData={Interrupt=SPELL,Caster=OBSERVER}}
    s.start(function() s.add();s.add(SECOND,nil,'i2',RUN);s.deactivate() end)
    assert(#s.writes==0 and s.barriers[1]()==false)
    assert(#s.writes==1 and s.writes[1][2]=='Ignore','the popup takes one decline at a time')
    s.reply();s.rows[1]=nil;s.tick(500);assert(s.barriers[1]()==false and #s.writes==2 and s.writes[2][2]=='Ignore')
    s.rows[2]=nil;assert(s.barriers[1]())
end)

test('one option handle cannot disambiguate two simultaneous target identities',function()
    local s=setup();s.request.secondaryTargetUuid=SECOND
    s.start(function() s.add();s.add(SECOND,nil,'i',RUN) end)
    assert(#s.errors==1 and #s.writes==0)
end)

test('the window reader lists every own window, answers none and ignores other observers',function()
    local s=setup()
    s.entities.i2={InterruptData={Interrupt='Interrupt_EX_TEST_Other',Caster=OBSERVER}}
    s.entities.f={InterruptData={Interrupt=SPELL,Caster=FOREIGN}}
    assert(#s.module.Windows(OBSERVER)==0)
    s.add();s.add(SOURCE,nil,'i2',RUN);s.add(TARGET,FOREIGN,'f',SECOND)
    local windows=s.module.Windows(OBSERVER)
    assert(#windows==2 and #s.writes==0)
    local ids={};for _,w in ipairs(windows) do ids[w.interruptId]=w end
    assert(ids[SPELL].sourceUuid==SOURCE and ids[SPELL].targetUuid==TARGET and ids[SPELL].casterUuid==OBSERVER)
    assert(ids['Interrupt_EX_TEST_Other'].targetUuid==SOURCE)
    assert(not pcall(s.module.Windows,nil))
end)

test('the window reader surfaces unreadable native state',function()
    local s=setup({brokenRead=true});assert(not pcall(s.module.Windows,OBSERVER))
end)

print('interrupt acceptance: '..count..' tests passed')
