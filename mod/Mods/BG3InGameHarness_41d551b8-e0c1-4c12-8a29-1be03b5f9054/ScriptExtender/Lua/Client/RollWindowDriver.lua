-- Takes one active roll to its end through the commands of the game's own windows, as a player
-- would: it moves the dialogue on until it offers the wanted answer, presses the roll window
-- until the die has stopped and then its Continue. No mouse and no key.
-- Sources: MainUI/GUI/Pages/ActiveRoll.xaml (UserTriggeredNextPhaseCommand takes the boxed
-- TrueValue, Continue runs ContinueCommand) and Dialogue.xaml, whose SelectorSkipCommand and
-- SelectAnswerCommand the intro drivers run as well.
--
-- Request: actorUuid (whose dialogue it is), answers (handles of the texts it may choose, the
-- wanted one first; each is chosen once) and dialogue (false for a roll outside a dialogue).
-- Without a listed answer on offer it takes the first one that BG3 marks as a roll.
-- The reply always comes, also at the deadline, with everything that was read.
local Reader = Ext.Require("Client/WindowReader.lua")
local Driver = {}
local CHANNEL = "HarnessRollWindow"
local POLL_MS = 100
-- A phase is read this many times before it is pressed, and pressed again this often.
local SETTLED, REPEAT = 4, 6
local PRESSES = 60
-- The window may stay open behind its Continue for this many polls.
local CLOSE_POLLS = 30
-- The reply has to reach the server before the deadline ends the step there.
local REPLY_MS = 1500
local FIELDS = { "RollState", "RollContext", "TargetNumber", "RolledNumber1", "RolledNumber2", "ResultNumber", "FinalResult",
    "Success", "SkippedRoll", "SkillOrAbility", "AbilityCheckText", "SkillOrAbilityResultText", "IsPureAbilityRoll", "IsTriggeredByScript",
    "CanRespondToCommands", "HasBoostsToAdd", "SelectedDialogueLine", "InspirationPoints", "ContextObjectCount" }
local BOOST = { "BoostType", "SourceType", "Name", "Description", "AdditionalValue", "AdvantageType", "TagReason" }

local function safeId(value, limit)
    return type(value) == "string" and #value > 0 and #value <= limit and value:match("^[%w][%w_.-]*$") ~= nil
end

function Driver.Install(ui)
    local channel = Ext.Net.CreateChannel(ModuleUUID, CHANNEL)
    local active, handled = nil, {}

    local function boosts(context, name)
        local rows = {}
        for _, value in ipairs(Reader.Rows(Reader.Read(context, name), 24)) do
            local row = Reader.Fields(value, { "IsAdvantage", "MinBonusValue", "MaxBonusValue" })
            local modifier = Reader.Read(value, "BoostModifier")
            for key, field in pairs(Reader.Fields(modifier, BOOST)) do row[key] = field end
            row.Source = Reader.Scalar(Reader.Path(modifier, "SourceVM", "Name"))
            row.Dice = Reader.Scalar(Reader.Path(modifier, "DiceTypeSet", "Amount"))
            rows[#rows + 1] = row
        end
        return rows
    end
    local function rollState(page) return tostring(Reader.Read(page.Context, "RollState")) end
    local function snapshot(page)
        local row = Reader.Fields(page.Context, FIELDS)
        row.RollState, row.Drawn = rollState(page), page.Visible
        row.Boosts, row.Selected = boosts(page.Context, "BoostModifierList"), boosts(page.Context, "SelectedBoostModifierList")
        return row
    end

    local function start(request)
        local report = { polls = 0, pages = {}, states = {}, presses = {}, lines = 0, answers = {}, chosen = {} }
        local state = { Taken = {}, Phase = nil, Seen = 0 }
        local loop
        local function evidence(status, failure)
            pcall(function()
                Ext.IO.SaveFile("BG3InGameHarness/TestHarness/runs/" .. request.runId .. "/roll-window-" .. request.stepId .. ".json",
                    Ext.Json.Stringify({ request = request, status = status, error = failure, report = report }))
            end)
        end
        local function reply(status, failure)
            if state.Replied then return end
            state.Replied, active = true, nil
            evidence(status, failure)
            channel:SendToServer({ runId = request.runId, scenarioId = request.scenarioId, stepId = request.stepId, sequence = request.sequence,
                status = status, error = failure, report = report })
        end
        -- The pages that are open, each time that they change.
        local function note(pages)
            local names = Reader.Names(pages)
            local key = table.concat(names, "|")
            if key ~= state.PageKey and #report.pages < 16 then
                state.PageKey = key
                report.pages[#report.pages + 1] = { poll = report.polls, open = names }
            end
        end
        local function press(name, act)
            if #report.presses >= PRESSES then error("roll-window-stuck") end
            local row = { poll = report.polls, phase = state.Phase, command = name }
            report.presses[#report.presses + 1] = row
            row.blocked = act()
            return row.blocked == nil
        end

        -- One poll of the roll window.
        local function roll(page)
            local phase = rollState(page)
            if phase ~= state.Phase then
                state.Phase, state.Seen = phase, 0
                if #report.states < 32 then
                    report.states[#report.states + 1] = snapshot(page)
                    report.states[#report.states].poll = report.polls
                end
                if report.tree == nil then report.tree = Reader.Tree(ui, page.Widget, 120) end
            end
            state.Seen = state.Seen + 1
            report.latest = snapshot(page)
            if state.Seen < SETTLED or (state.Seen - SETTLED) % REPEAT ~= 0 then return end
            if phase == "ResultReady" then
                if press("ContinueCommand", function() return Reader.Execute(Reader.Read(page.Context, "ContinueCommand")) end) then
                    state.Continued = state.Continued or report.polls
                    report.result = snapshot(page)
                end
            else
                press("UserTriggeredNextPhaseCommand", function()
                    local yes = Reader.Boolean(page.Widget, true)
                    if yes == nil then return "true-value-missing" end
                    return Reader.Execute(Reader.Read(page.Context, "UserTriggeredNextPhaseCommand"), yes)
                end)
            end
        end

        -- One poll of the dialogue in front of the roll.
        local function wanted(offered)
            for _, handle in ipairs(request.answers) do
                local text = Reader.Plain(Reader.Text(handle))
                if text and text ~= "" and not state.Taken[handle] then
                    for _, row in ipairs(offered) do
                        if row.Enabled ~= false and row.Text and (row.Text == text or row.Text:find(text, 1, true)) then return row, handle end
                    end
                end
            end
            for _, row in ipairs(offered) do if row.Enabled ~= false and row.IsRoll then return row, "roll" end end
        end
        local function talk(page)
            local character = Reader.Path(page.Context, "CurrentPlayer", "SelectedCharacter")
            if Reader.Uuid(Reader.Read(character, "EntityUUID")) ~= request.actorUuid then
                report.foreign = Reader.Uuid(Reader.Read(character, "EntityUUID")) or "unreadable"
                return
            end
            local dialogue = Reader.Path(character, "PlayerCharacterProperties", "ActiveDialogue")
            report.dialogue = Reader.Fields(dialogue, { "SpeakerName", "BodyText", "ShowAnswers", "DialogFileName", "CinematicContextText" })
            local answers = Reader.Read(dialogue, "ShowAnswers") == true and Reader.Rows(Reader.Read(dialogue, "Answers"), 16) or {}
            if #answers == 0 then
                state.Offered = 0
                if Reader.Execute(Reader.Read(page.Context, "SelectorSkipCommand")) == nil then report.lines = report.lines + 1 end
                return
            end
            state.Offered = (state.Offered or 0) + 1
            if state.Offered < SETTLED then return end
            local offered, texts = {}, {}
            for index, answer in ipairs(answers) do
                local row = { Object = answer, Text = Reader.Plain(Reader.Text(Reader.Read(answer, "BodyText"))), Enabled = Reader.Scalar(Reader.Read(answer, "Enabled")) }
                for _, tag in ipairs(Reader.Rows(Reader.Read(answer, "AnswerTags"), 8)) do
                    row.IsRoll = row.IsRoll or Reader.Read(tag, "IsRoll") == true
                end
                offered[index] = row
                texts[index] = { text = row.Text, enabled = row.Enabled, roll = row.IsRoll == true, index = Reader.Scalar(Reader.Read(answer, "AnswerIdx")) }
            end
            local row, handle = wanted(offered)
            if #report.answers < 12 then report.answers[#report.answers + 1] = { poll = report.polls, offered = texts, taken = handle } end
            if row == nil then error("roll-window-answer-not-offered") end
            local blocked = Reader.Execute(Reader.Read(page.Context, "SelectAnswerCommand"), row.Object)
            report.chosen[#report.chosen + 1] = { poll = report.polls, answer = handle, text = row.Text, blocked = blocked }
            if #report.chosen > 16 then error("roll-window-dialogue-loops") end
            state.Offered = 0
            if blocked == nil then state.Taken[handle] = true end
        end

        local function step()
            report.polls = report.polls + 1
            local pages = Reader.Pages(ui)
            note(pages)
            local page = Reader.Find(pages, "ActiveRoll", "gui::DCActiveRoll")
            -- A window that is not drawn may be what an earlier roll left behind. Until it changes, only a
            -- roll that was asked for before this step, and whose window still waits, is taken from it.
            if page and not page.Visible and state.Phase == nil then
                local phase = rollState(page)
                local mark = table.concat({ phase, tostring(Reader.Read(page.Context, "TargetNumber")), tostring(Reader.Read(page.Context, "SkillOrAbility")),
                    tostring(Reader.Read(page.Context, "SelectedDialogueLine")) }, "|")
                if state.Left == nil then state.Left = report.polls == 1 and mark or false end
                if mark == state.Left and (request.dialogue or phase == "ResultReady" or report.polls < 2 * SETTLED) then page = nil end
            end
            if state.Continued then
                -- Continue closes the window, or leaves it undrawn, or starts another phase of it.
                if page == nil or not page.Visible or rollState(page) ~= "ResultReady" then report.closed = true; reply("finished"); return true end
                if report.polls - state.Continued >= CLOSE_POLLS then report.closed = false; reply("finished"); return true end
            end
            if page then roll(page); return false end
            if state.Phase then
                -- The window went away without this Continue: BG3 or a person ended the roll.
                state.Gone = (state.Gone or 0) + 1
                if state.Gone >= SETTLED then report.closed = true; reply("finished"); return true end
                return false
            end
            if request.dialogue then
                local talking = Reader.Find(pages, "Dialogue", "gui::DCDialogue")
                if talking then talk(talking) end
            end
            return false
        end
        loop = Reader.Loop(ui, request, POLL_MS, REPLY_MS, step, function(reason)
            if reason == "deadline" then
                reason = state.Phase and "roll-window-not-finished" or #report.chosen > 0 and "roll-window-never-opened"
                    or request.dialogue and "roll-window-dialogue-not-answered" or "roll-window-never-opened"
                local pages = Reader.Pages(ui)
                report.last = Reader.Names(pages)
                local page = Reader.Find(pages, "ActiveRoll", "gui::DCActiveRoll") or Reader.Find(pages, "Dialogue", "gui::DCDialogue")
                report.left = page ~= nil and page.Name == "ActiveRoll" and page.Visible
                if page then report.tree, report.declared = Reader.Tree(ui, page.Widget, 120), Reader.Declared(page.Context, 120) end
            end
            reply("error", reason)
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
        if Reader.Uuid(request.actorUuid) ~= request.actorUuid or request.actorUuid == nil or type(request.dialogue) ~= "boolean"
            or type(request.answers) ~= "table" or #request.answers > 16 or active ~= nil and not active.Loop.Closed or not ui.Authorize(request) then return end
        for _, handle in ipairs(request.answers) do if type(handle) ~= "string" or not handle:match("^h[%xg]+$") or #handle > 60 then return end end
        local key = request.runId .. ":" .. request.stepId
        if handled[key] then return end
        handled[key] = true
        start(request)
    end)
end

return Driver
