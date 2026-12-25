-- Answers the box of OpenMessageBoxYesNo, OpenMessageBoxChoice or OpenMessageBox that a scenario made
-- the mod open, and says what it showed. Only the box with exactly the text of the request is touched:
-- a button of any other one could load, save or delete a game, so an unknown box is described and left alone.
-- The page of the game (ls.DCMessageBox) lists one action per button, known by its bound event, and the
-- answer is the command of that action. The return to the menu presses the same command (MenuReturn.lua).
-- The events themselves, UIAccept and UICancel sent as logical inputs, did not press a button of a
-- standing box in the game, so there is no second way when the command fails.
-- Whenever it gives up it says which pages were open, with their contexts, and closes its own box.
local Reader = Ext.Require("Client/WindowReader.lua")
local Boxes = Ext.Require("Client/MessageBoxes.lua")
local Driver = {}
local CHANNEL = "HarnessMessageBox"
local POLL_MS = 100
-- Polls in which the box has to stand before it is answered, those that it may take to close, and
-- those without it that prove it gone.
local SETTLED, CLOSE, GONE = 5, 30, 5
local EVENTS = { yes = "UIAccept", no = "UICancel" }
local MAX_BUTTONS, MAX_NAMES = 6, 80
-- A driver that gives up closes its own box first. The reply has to arrive before the deadline.
local GRACE_MS, REPLY_MS = 3000, 1000
-- The element of the page that draws the question.
local QUESTION = "Message"

local function safeId(value, limit)
    return type(value) == "string" and #value > 0 and #value <= limit and value:match("^[%w][%w_.-]*$") ~= nil
end
local function squeezed(text)
    local plain = Reader.Plain(text)
    return plain and plain:gsub("%s+", "") or nil
end

function Driver.Install(ui)
    local channel = Ext.Net.CreateChannel(ModuleUUID, CHANNEL)
    local active, handled = nil, {}

    local function start(request)
        local report = { polls = 0, answered = false, closed = false }
        -- A sweep answers nothing: it only takes our own box away when one still stands.
        local state = { Seen = 0, Waited = 0, Failure = request.sweep == true and "swept" or nil }
        local function reply(failure)
            if state.Replied then return end
            state.Replied, active = true, nil
            pcall(function()
                Ext.IO.SaveFile("BG3InGameHarness/TestHarness/runs/" .. request.runId .. "/message-box-" .. request.stepId .. ".json",
                    Ext.Json.Stringify({ request = request, error = failure, report = report }))
            end)
            channel:SendToServer({ runId = request.runId, scenarioId = request.scenarioId, stepId = request.stepId, sequence = request.sequence,
                status = failure and "error" or "answered", error = failure, report = report })
        end
        -- The page that shows the box, for what its context does not tell.
        local function pageOf(pages)
            for _, page in ipairs(pages) do if page.ContextType == Boxes.Context then return page end end
        end
        -- The box that is open and whether it is ours. A text without a translation is read where it is drawn.
        local function look()
            local box = ui.FindContext(Boxes.Context)
            if box == nil then return nil, nil, false end
            local seen = Boxes.Describe(ui.Read or Reader.Read, box, false)
            if seen.text == nil or seen.text.text == "" then
                local page = pageOf(Reader.Pages(ui))
                local drawn = page and Reader.Scalar(Reader.Read(Reader.Element(page.Widget, QUESTION), "Text"))
                if drawn and drawn ~= "" then seen.text = { handle = seen.text and seen.text.handle, text = drawn, drawn = true } end
            end
            return box, seen, seen.text ~= nil and squeezed(seen.text.text) == squeezed(request.text)
        end
        local function button(box, event)
            local actions = Reader.Read(box, "Actions")
            for index = 1, MAX_BUTTONS do
                local found, action = pcall(function() return actions[index] end)
                if not found or action == nil then break end
                if tostring(Reader.Read(action, "BoundEvent")) == event then return action end
            end
        end
        local function press(box, event)
            local action = button(box, event)
            if action == nil then return "button-missing" end
            return Reader.Execute(Reader.Read(action, "ActionCommand"), Reader.Read(action, "ActionCommandParameter"))
        end
        -- What was open when the driver gave up.
        local function record(failure)
            state.Failure = failure
            local pages = Reader.Pages(ui)
            report.last = Reader.Names(pages)
            local box, page = ui.FindContext(Boxes.Context), pageOf(pages)
            if box ~= nil then report.standing = Boxes.Describe(ui.Read or Reader.Read, box, true) end
            if page ~= nil then report.tree = Reader.Tree(ui, page.Widget, MAX_NAMES) end
        end
        -- Answers No to our own box until it is gone. report.left tells the server that a box stays.
        local function tidy()
            local late = Reader.Now() >= request.deadline - REPLY_MS
            local box, seen, ours = look()
            if ours then
                state.Gone, state.Tidied = 0, (state.Tidied or 0) + 1
                if state.Tidied == 1 then report.tidied = press(box, EVENTS.no) or "pressed" end
            else state.Gone = (state.Gone or 0) + 1 end
            if not late and (state.Gone < GONE and (state.Tidied or 0) <= CLOSE) then return false end
            report.left = seen ~= nil
            if report.left then report.other = not ours and Boxes.Summary(seen) or report.other
            elseif report.answered or state.Tidied then report.closed = true end
            reply(state.Failure)
            return true
        end
        local function step()
            report.polls = report.polls + 1
            if state.Failure then return tidy() end
            local box, seen, ours = look()
            if report.answered then
                if not ours then report.closed = true; reply(); return true end
                state.Waited = state.Waited + 1
                if state.Waited > CLOSE then record("message-box-not-closed") end
                return
            end
            if seen ~= nil and not ours then report.other = Boxes.Summary(seen) end
            if not ours then state.Seen = 0; return end
            state.Seen = state.Seen + 1
            if state.Seen < SETTLED then return end
            report.box = seen
            local failure = press(box, EVENTS[request.answer])
            if failure ~= nil then record("message-box-answer-" .. failure .. ": " .. Boxes.Summary(seen)); return end
            report.answered = true
        end
        local loop = Reader.Loop(ui, request, POLL_MS, GRACE_MS, step, function(reason)
            local ok, done = pcall(function()
                if not state.Failure then
                    record(reason == "deadline" and (report.answered and "message-box-not-closed" or "message-box-never-shown") or reason)
                end
                return tidy()
            end)
            if not ok then report.left = true; reply(state.Failure .. " | " .. tostring(done):sub(1, 300)); return true end
            return done
        end)
        active = { Request = request, Loop = loop, Stop = function() loop.Stop("cancelled") end }
    end

    channel:SetHandler(function(request)
        if type(request) ~= "table" or not safeId(request.runId, 80) or not safeId(request.scenarioId, 100) or not safeId(request.stepId, 80)
            or type(request.sequence) ~= "number" or request.sequence < 1 or request.sequence % 1 ~= 0 then return end
        if request.cancel == true then
            if active and active.Request.runId == request.runId and active.Request.stepId == request.stepId then active.Stop() end
            return
        end
        if type(request.text) ~= "string" or #request.text == 0 or #request.text > 600 or EVENTS[request.answer] == nil
            or active ~= nil and not active.Loop.Closed or not ui.Authorize(request) then return end
        local key = request.runId .. ":" .. request.stepId
        if handled[key] then return end
        handled[key] = true
        start(request)
    end)
end

return Driver
