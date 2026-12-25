-- Asks the host with each kind of box of BG3, answers it as the player would and shows the arguments of
-- the event that closes it. The host stands and is controlled, so the event names the asked character.
-- For a character that the player does not control it would not: see MessageBoxAnswers in the README.
local STEPS = {
    { Id = "yes-heard", Event = "MessageBoxYesNoClosed", Answer = "yes", Value = 1,
        Open = function(actor, text) Osi.OpenMessageBoxYesNo(actor, text) end },
    { Id = "no-heard", Event = "MessageBoxYesNoClosed", Answer = "no", Value = 0,
        Open = function(actor, text) Osi.OpenMessageBoxYesNo(actor, text) end },
    { Id = "choice-heard", Event = "MessageBoxChoiceClosed", Answer = "yes", Value = "First",
        Open = function(actor, text) Osi.OpenMessageBoxChoice(actor, text, "First", "Second") end },
    { Id = "one-button-heard", Event = "MessageBoxClosed", Answer = "yes",
        Open = function(actor, text) Osi.OpenMessageBox(actor, text) end }
}
-- What an answer may take from the client to Osiris after its box is gone.
local HEARD_MS, POLL_MS = 2000, 100
local heard = nil

for event, arity in pairs({ MessageBoxYesNoClosed = 3, MessageBoxChoiceClosed = 3, MessageBoxClosed = 2 }) do
    Ext.Osiris.RegisterListener(event, arity, "after", function(actor, message, value)
        if heard ~= nil then heard[#heard + 1] = { Event = event, Actor = actor, Message = message, Value = value } end
    end)
end

local function describe(event, actor, message, value)
    return string.format("%s(%s, %q, %s %s)", event, tostring(actor), tostring(message), type(value), tostring(value))
end

local function runScenario(context)
    local canonical = Mods.BG3InGameHarness.EntityIdentity.Canonical
    local host = canonical(Osi.GetHostCharacter())
    heard = {}
    context:Defer(function() heard = nil end)

    local function step(index)
        local row = STEPS[index]
        if row == nil then context:Finish(); return end
        -- A text of its own: BG3 drops a box whose text already stands.
        local text = "Harness example " .. index .. " of " .. #STEPS .. ": nothing depends on this answer."
        local function judge(failure)
            local shown, matches = {}, 0
            for _, event in ipairs(heard) do
                shown[#shown + 1] = describe(event.Event, event.Actor, event.Message, event.Value)
                if event.Event == row.Event and canonical(event.Actor) == host and event.Message == text and event.Value == row.Value then
                    matches = matches + 1
                end
            end
            context:Assert(row.Id, failure == nil and matches == 1 and #heard == 1, "The box closed with one event that carries the answer",
                describe(row.Event, host, text, row.Value), (failure and failure .. " | " or "") .. table.concat(shown, "; "))
            step(index + 1)
        end
        heard = {}
        row.Open(host, text)
        context:DriveClientWindow("message-box", row.Id, { text = text, answer = row.Answer, timeoutMs = 20000 }, function(_, failure)
            local waited = 0
            local function wait()
                if heard == nil then return end
                if failure ~= nil or #heard > 0 or waited >= HEARD_MS then judge(failure); return end
                waited = waited + POLL_MS
                Ext.Timer.WaitForRealtime(POLL_MS, wait)
            end
            wait()
        end)
    end
    step(1)
end

Mods.BG3InGameHarness.TestHarness.RegisterScenario({
    Id = "example.message-box-answers",
    Mode = "runtime",
    SavePolicy = "never",
    Run = runScenario
})
