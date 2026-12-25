-- Host status rows that CombatTurnClock consumers may not compare strictly
-- while their owned combat runs. Vanilla FIRST_ATTACK_TURN (Shared
-- Status_BOOST.txt, TickType EndTurn) is combat bookkeeping that the host of
-- a save may already carry. BG3 takes that instance away when the host reaches
-- its second turn, and a cast in the first turn may replace it with a new
-- handle. That
-- replacement may add the new instance before the old one leaves.
-- Renewed is yours to fill: the ids of the statuses that a passive of your host applies when it is
-- created, such as { MYMOD_FEAT_READY = true }. BG3 creates passives again in the middle of a fight,
-- and those rows come back with a new handle although nothing changed.
local HostStatuses = { Renewed = {} }
local FIRST_ATTACK = 'FIRST_ATTACK_TURN'
-- Distinct handles recorded per run. More churn than this fails.
local BUDGET = 8
-- Validations that may show the outgoing and the incoming instance together.
local OVERLAP = 16
-- The phase strings CombatTurnClock passes to ValidateActors, plus the
-- consumers' own 'withdrawn' for the clock's withdrawal report. The window
-- opens with the clock's entry and closes once it reports withdrawal and exit.
local WINDOW = { baseline = 1, preparing = 1, prepared = 1,
    entering = 2, turn = 2, advancing = 2, withdrawing = 2,
    drained = 3, withdrawn = 3, ['after-cleanup'] = 3 }
local function need(v, message) if not v then error('Combat host statuses: ' .. message) end return v end
local function copy(value)
    if type(value) ~= 'table' then return value end
    local result = {}; for k, v in pairs(value) do result[k] = copy(v) end; return result
end
local function split(rows)
    local others, matches = {}, {}
    for _, row in ipairs(rows) do
        if row.Id == FIRST_ATTACK then matches[#matches + 1] = row else others[#others + 1] = row end
    end
    return others, matches
end
-- Strip(current, before, phase, scenarioPhase) takes the copied host status
-- rows of one actor validation and returns the two lists to compare. Before
-- entry they keep FIRST_ATTACK_TURN, which must equal the baseline. Inside the
-- window both lose it: at most one instance, except while a replacement is in
-- progress, when the tracked instance and one new instance may coexist for a
-- bounded number of validations. Every distinct handle is recorded with the
-- moment it appeared, overlapped, disappeared or was replaced. After exit both
-- still lose it, but the instance must stay as the combat left it.
-- observe(name, record) receives first-attack-turn-expired, -replaced,
-- -appeared and -overlapped. History() returns a copy of the recorded handles.
function HostStatuses.FirstAttack(observe)
    local tracker, history, entries, state = {}, {}, {}, { Rank = 1 }
    local function moment(phase, scenarioPhase) return { Phase = scenarioPhase, ValidationPhase = phase } end
    local function record(entry, kind, phase, scenarioPhase, replacement)
        local value = moment(phase, scenarioPhase)
        if kind == 'expired' or kind == 'replaced' then entry.Ended = copy(value); entry.Ended.ReplacedBy = replacement
        elseif kind == 'overlapped' then entry.Overlapped = copy(value) end
        if observe then
            value.Handle = entry.Handle; value.ReplacedBy = replacement
            pcall(observe, 'first-attack-turn-' .. kind, value)
        end
    end
    local function add(handle, phase, scenarioPhase, baseline)
        need(not entries[handle], 'first attack turn handle reappeared')
        need(#history < BUDGET, 'first attack turn history exceeds budget')
        local entry = { Handle = handle, Baseline = baseline or nil, Seen = moment(phase, scenarioPhase) }
        history[#history + 1] = entry; entries[handle] = entry
        return entry
    end
    function tracker:Strip(current, before, phase, scenarioPhase)
        local rank = need(WINDOW[phase], 'unknown validation phase ' .. tostring(phase))
        need(rank >= state.Rank, 'validation phase ' .. phase .. ' out of order')
        state.Rank = rank
        local currentRows, currentMatches = split(current)
        local beforeRows, beforeMatches = split(before)
        need(#beforeMatches <= 1, 'duplicate baseline first attack turn')
        local baseline = beforeMatches[1] and beforeMatches[1].Handle
        if not state.Started then
            state.Started, state.Baseline, state.Handle = true, baseline, baseline
            if baseline then add(baseline, phase, scenarioPhase, true) end
        end
        need(baseline == state.Baseline, 'first attack turn baseline changed')
        local handles = {}
        for index, row in ipairs(currentMatches) do handles[index] = row.Handle end
        if rank ~= 2 then
            need(#handles <= 1, 'more than one first attack turn outside the combat window')
            need(state.Incoming == nil, 'more than one first attack turn unresolved at combat exit')
        end
        local handle = handles[1]
        if rank == 1 then
            need(handle == state.Handle, 'first attack turn changed before combat entry')
            return current, before
        end
        if rank == 3 then
            need(handle == state.Handle, 'first attack turn changed after combat exit')
            return currentRows, beforeRows
        end
        need(#handles <= 2, 'more than one first attack turn beyond a replacement')
        if #handles == 2 then
            -- A replacement in progress: the tracked instance and one new one.
            local old, new
            if handles[1] == state.Handle then old, new = handles[1], handles[2]
            elseif handles[2] == state.Handle then old, new = handles[2], handles[1] end
            need(old ~= nil, 'more than one first attack turn without the tracked instance')
            need(state.Incoming == nil or state.Incoming == new, 'more than one first attack turn changed during an overlap')
            if state.Incoming == nil then
                local entry = add(new, phase, scenarioPhase)
                record(entry, 'overlapped', phase, scenarioPhase)
                state.Incoming, state.Overlaps = new, 0
            end
            state.Overlaps = state.Overlaps + 1
            need(state.Overlaps <= OVERLAP, 'more than one first attack turn beyond the replacement overlap')
            return currentRows, beforeRows
        end
        if state.Incoming then
            -- The overlap resolves into the new instance, the old one or none.
            local old, new = entries[state.Handle], entries[state.Incoming]
            if handle == new.Handle then record(old, 'replaced', phase, scenarioPhase, handle)
            elseif handle == old.Handle then record(new, 'expired', phase, scenarioPhase)
            else
                need(handle == nil, 'first attack turn changed during an overlap')
                record(old, 'expired', phase, scenarioPhase); record(new, 'expired', phase, scenarioPhase)
            end
            state.Handle, state.Incoming = handle, nil
            return currentRows, beforeRows
        end
        if handle ~= state.Handle then
            local entry = handle and add(handle, phase, scenarioPhase)
            if state.Handle then
                record(entries[state.Handle], handle and 'replaced' or 'expired', phase, scenarioPhase, handle)
            else record(entry, 'appeared', phase, scenarioPhase) end
            state.Handle = handle
        end
        return currentRows, beforeRows
    end
    function tracker:History() return copy(history) end
    return tracker
end
-- Statuses that BG3 reapplies with a new handle when a passive is
-- recreated: a cast may recreate a passive whose OnCreate functors apply a
-- status again. The new instance may arrive before the old one leaves.
-- Reapplied(observe, ids) strips those Ids from both sides while each keeps one
-- instance, or, during a reapply, the tracked instance and one new instance for
-- at most OVERLAP validations. An Id that appears or disappears, any other
-- duplicate, and an overlap still open after combat exit fail. observe receives
-- host-status-reapplied and host-status-reapply-overlapped. History() lists
-- every handle change with its phases.
function HostStatuses.Reapplied(observe, ids)
    local tracker, history, wanted, state = {}, {}, {}, {}
    for _, id in ipairs(ids) do wanted[id] = true end
    local function pick(rows)
        local others, found = {}, {}
        for _, row in ipairs(rows) do
            if wanted[row.Id] then
                found[row.Id] = found[row.Id] or {}
                table.insert(found[row.Id], row.Handle)
            else others[#others + 1] = row end
        end
        return others, found
    end
    local function note(kind, entry)
        if observe then pcall(observe, 'host-status-' .. kind, copy(entry)) end
    end
    local function change(id, from, handle, phase, scenarioPhase, overlap)
        need(#history < 16, 'reapplied status history exceeds budget')
        local entry = { Id = id, Handle = handle, From = from, Phase = scenarioPhase, ValidationPhase = phase, Overlap = overlap or nil }
        history[#history + 1] = entry
        note(overlap and 'reapply-overlapped' or 'reapplied', entry)
        return entry
    end
    function tracker:Strip(current, before, phase, scenarioPhase)
        local rank = need(WINDOW[phase], 'unknown validation phase ' .. tostring(phase))
        local currentRows, now = pick(current)
        local beforeRows, base = pick(before)
        for id in pairs(wanted) do
            local handles, baseline = now[id] or {}, base[id] or {}
            need(#baseline <= 1, 'more than one ' .. id .. ' in the baseline')
            need((#handles == 0) == (#baseline == 0), id .. ' appeared or disappeared')
            local tracked = state[id] or { Handle = baseline[1] }
            state[id] = tracked
            if rank ~= 2 then need(tracked.Incoming == nil, id .. ' overlap unresolved at combat exit') end
            if #handles == 2 and rank == 2 then
                -- A reapply in progress: the tracked instance and one new one.
                local new
                if handles[1] == tracked.Handle then new = handles[2]
                elseif handles[2] == tracked.Handle then new = handles[1] end
                need(new ~= nil, 'more than one ' .. id .. ' without the tracked instance')
                need(tracked.Incoming == nil or tracked.Incoming.Handle == new, 'more than one ' .. id .. ' changed during an overlap')
                if tracked.Incoming == nil then
                    tracked.Incoming, tracked.Overlaps = change(id, tracked.Handle, new, phase, scenarioPhase, true), 0
                end
                tracked.Overlaps = tracked.Overlaps + 1
                need(tracked.Overlaps <= OVERLAP, 'more than one ' .. id .. ' beyond the reapply overlap')
            else
                need(#handles <= 1, 'more than one ' .. id)
                local handle = handles[1]
                if tracked.Incoming then
                    -- The overlap resolves into the new instance or the tracked one.
                    need(handle == tracked.Incoming.Handle or handle == tracked.Handle, id .. ' changed during an overlap')
                    tracked.Incoming.Resolved = { Handle = handle, Phase = scenarioPhase, ValidationPhase = phase }
                    tracked.Incoming = nil
                elseif handle ~= tracked.Handle then
                    change(id, tracked.Handle, handle, phase, scenarioPhase)
                end
                tracked.Handle = handle
            end
        end
        return currentRows, beforeRows
    end
    function tracker:History() return copy(history) end
    return tracker
end
-- What CombatTurnClock shows every validator: the host with the rows of `renewed` (a set of ids) as
-- they were in the baseline while BG3 only renews them. A status with Passives makes BG3 create the
-- passives of its bearer again, so a status of the scenario on the host is enough to renew those
-- rows, the new one beside the old one for a moment. What Reapplied refuses is shown as it is, from then on, and the consumer judges it.
function HostStatuses.Renewal(renewed)
    local ids, refused = {}, false
    for id in pairs(renewed) do ids[#ids + 1] = id end
    local tracker = HostStatuses.Reapplied(nil, ids)
    return { Steady = function(_, rows, before, phase)
        if refused then return rows end
        local ok, result = pcall(tracker.Strip, tracker, rows, before, phase, phase)
        if not ok then refused = true; return rows end
        for _, row in ipairs(before) do if renewed[row.Id] then result[#result + 1] = copy(row) end end
        table.sort(result, function(a, b) return a.Handle < b.Handle end)
        return result
    end }
end
return HostStatuses
