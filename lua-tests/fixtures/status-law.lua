-- Which application of a status acts, as the executable of BG3 4.1.1.7854485 decides it. For the double
-- of the world in an offline test: copy this file next to it.
-- BG3 puts every status asked for since its last update in the list of the creature before the first
-- of them takes effect, whether Osiris or a functor asked. Then, for a creature and whatever the source:
--   StackType Ignore      a row of the same StatusId stays and the new one is dropped.
--   StackType Overwrite   the new one takes the place of the row, which never acts if it had not begun.
--   StackType Additive    the row that is there gets longer, and the new one never acts while it lives.
--   StackType Deactivate  the row goes, and the new one with it.
--   StackId               of the rows of one tick with one StackId, one priority and one duration, the
--                         first acts. Otherwise the one that begins ends a row with no more time left than
--                         it or without end, and never acts next to a longer one.
--   neither               every application is a row of its own and acts.
-- A status of zero duration is a row too: it lived for 45 to 90 ms or for 480 to 545 ms in the game, so
-- Additive also swallows what is asked for 100 ms later.
-- Osiris hears StatusApplied for each row that enters the list, also for one that never acts. What
-- Ignore, Additive and Deactivate drop never enters it.
local Law = { INSTANT_MS = 545, TICK_MS = 1 }

-- options: Now() in milliseconds, and Field(status, field), which answers the text of StackType, StackId
-- and StackPriority of a status, or nil.
function Law.New(options)
    local now, rows, law = options.Now, {}, {}
    local function value(id, name) local found = options.Field(id, name); return found ~= '' and found or nil end
    local function alive(row)
        return row.Seconds < 0 or now() < row.At + (row.Seconds == 0 and Law.INSTANT_MS or row.Seconds * 1000)
    end
    -- Seconds left, as BG3 keeps them: below zero for a row without end, zero for an instant one.
    local function left(row) return row.Seconds <= 0 and row.Seconds or row.Seconds - (now() - row.At) / 1000 end
    -- Whether `row` begins next to `other`, which then ends. The answer no means that `row` never acts.
    local function begins(row, other)
        if row.Priority ~= other.Priority then return row.Priority > other.Priority end
        return left(other) <= left(row)
    end
    -- One application of `status` on `target` for `seconds` (0 instant, below 0 without end). Returns
    -- whether it acts, so that the double runs its functors, whether Osiris hears StatusApplied, and the
    -- list of the rows that it ends, each with Status and Source. A row that it ends in its own tick never
    -- acts in the game, but the double already said that it did: the caller takes its effect back.
    function law:Acts(target, status, seconds, source)
        local kept, ended, acts, told = {}, {}, true, true
        local new = { Status = status, Seconds = seconds, Source = source, At = now(),
            Stack = value(status, 'StackId'), Priority = tonumber(value(status, 'StackPriority')) or 0 }
        local kind = value(status, 'StackType')
        for _, row in ipairs(rows[target] or {}) do if alive(row) then kept[#kept + 1] = row end end
        rows[target] = kept
        for index = #kept, 1, -1 do
            local row, gone = kept[index], false
            local together = now() - row.At < Law.TICK_MS
            if row.Status == status and kind == 'Ignore' then acts, told = false, false
            elseif row.Status == status and kind == 'Additive' then
                acts, told = false, false
                row.Seconds = row.Seconds < 0 and row.Seconds or row.Seconds + math.max(seconds, 0)
            elseif row.Status == status and kind == 'Deactivate' then acts, told, gone = false, false, true
            -- Of two in one tick the last acts. One of them acts either way, and the double has already
            -- run the functors of the first, so that one stays.
            elseif row.Status == status and kind == 'Overwrite' then if together then acts = false else gone = true end
            elseif new.Stack ~= nil and new.Stack == row.Stack then
                -- The first of one tick begins first, and meets the second in the list.
                if together then gone = not begins(row, new); acts = acts and gone
                elseif begins(new, row) then gone = true
                else acts = false end
            end
            if gone then ended[#ended + 1] = row; table.remove(kept, index) end
        end
        if acts then kept[#kept + 1] = new end
        return acts, told, ended
    end
    -- The double took the status off by itself.
    function law:Removed(target, status)
        for index = #(rows[target] or {}), 1, -1 do if rows[target][index].Status == status then table.remove(rows[target], index) end end
    end
    return law
end
return Law
