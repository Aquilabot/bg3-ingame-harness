-- Returns a finished campaign that is discarded to the main menu inside one BG3 process. A campaign session uses it
-- between two scenarios, and an arm with menuReturnProbe proves it alone. Once the runner asked for it, opens the
-- in-game menu, executes its MainMenuCommand and accepts that one confirmation. The startup bridge, loaded again with
-- the next Lua state, drives the menu that follows. It never saves and never names a save.
local MenuReturn = {
    PollMs = 250,
    InputIntervalMs = 1500,
    MaxMenuInputs = 8,
    TimeoutMs = 45000,
    -- Ten measured returns opened the menu and reached its confirmation in 0.77 to 0.80 s. A box that is still up after this long,
    -- before the menu opened, belongs to the campaign or to BG3 and does not leave by itself.
    BoxPatienceMs = 10000,
    -- GameMenu.xaml and GameMenu_c.xaml bind their main menu button to this DataContext command.
    Menus = { GameMenu = true, GameMenu_c = true },
    Command = "MainMenuCommand",
    -- "Main Menu", the title handle of the confirmation this command opens.
    Title = "hcd513626gb5dag4f11gbb01gf07ec2826423",
    -- MessageBox.xaml binds each button to its action's BoundEvent and ActionCommand.
    AcceptEvent = "UIAccept"
}

function MenuReturn.Start(ui)
    local state = { Inputs = 0, Reason = "menu-not-found" }
    local function openMenu()
        local names = {}
        for _, widget in ipairs(ui.Widgets()) do
            local name = tostring(ui.Read(widget, "Name"))
            if #names < 12 then names[#names + 1] = name end
            if MenuReturn.Menus[name] and ui.Read(widget, "IsVisible") == true then return widget end
        end
        state.WidgetNames = table.concat(names, ",")
        return nil
    end
    -- One action per button. The accept button is known by its bound event, never by its position.
    local function readBox(box)
        local accept, described, count = nil, {}, 0
        local actions = ui.Read(box, "Actions")
        for index = 1, 4 do
            local read, action = pcall(function() return actions[index] end)
            if not read or action == nil then break end
            count = index
            local event = tostring(ui.Read(action, "BoundEvent"))
            described[index] = event .. "=" .. tostring(ui.Read(action, "Name"))
            if event == MenuReturn.AcceptEvent then
                if accept then return nil, table.concat(described, ";"), "message-box-ambiguous" end
                accept = action
            end
        end
        return accept, table.concat(described, ";"), count == 0 and "message-box-without-actions" or "message-box-without-accept"
    end
    local function details(extra)
        local value = { inputs = state.Inputs, reason = state.Reason, widgets = state.WidgetNames, box = state.Box,
            boxTitle = state.BoxTitle, messageBox = state.MessageBox, elapsedMs = ui.Now() - state.StartedAt }
        for key, item in pairs(extra or {}) do value[key] = item end
        return value
    end
    local function fail(code)
        state.Done = true
        ui.Report("error", details({ code = code }))
    end
    -- Every Noesis read and command of this return runs here, inside the UI update.
    local function step()
        state.Queued = false
        if state.Done or ui.TearingDown() then return end
        local box = ui.FindContext("ls.DCMessageBox")
        if not state.CommandExecuted then
            if box ~= nil then
                -- Nobody asked for this box, so it is described and left alone.
                state.Reason = "message-box-before-command"
                if state.BoxSeenAt == nil then
                    state.BoxSeenAt, state.MessageBox = ui.Now(), ui.Describe(box)
                elseif ui.Now() - state.BoxSeenAt >= MenuReturn.BoxPatienceMs then
                    fail(state.Reason)
                end
                return
            end
            state.BoxSeenAt, state.MessageBox = nil, nil
            local menu = openMenu()
            state.WantsMenu = menu == nil
            if menu == nil then state.Reason = "menu-not-found"; return end
            local executed, reason = ui.Execute(ui.Read(ui.Read(menu, "DataContext"), MenuReturn.Command))
            state.CommandExecuted, state.Reason = executed, executed and "awaiting-confirmation" or reason
            return
        end
        if box == nil then return end
        state.BoxTitle = tostring(ui.Read(box, "TitleProperty")):sub(1, 200)
        local accept, described, problem = readBox(box)
        state.Box = described:sub(1, 400)
        if state.BoxTitle ~= MenuReturn.Title then
            state.MessageBox = ui.Describe(box)
            return fail("message-box-unexpected")
        end
        if accept == nil then return fail(problem) end
        -- The run that asked may have been withdrawn since the timer checked it.
        if ui.Expired() then state.Done = true; return end
        -- Written first: the unload that follows destroys this Lua state.
        if not ui.Report("confirming", details()) then return fail("evidence-write-failed") end
        state.Done = true
        local executed, reason = ui.Execute(ui.Read(accept, "ActionCommand"), ui.Read(accept, "ActionCommandParameter"))
        if not executed then fail("confirmation-" .. reason) end
    end
    local poll
    poll = function()
        if state.Done or ui.Expired() then return end
        -- The creation automation watches the autosaves until its run ends; from there on this loop does. A loss before
        -- the request stays on record, because that campaign may have been saved.
        local ended = ui.Ended()
        if ended and not ui.AutoSaveSuppressed() then state.GuardLost = true end
        if ended and state.StartedAt == nil then
            local requested, problem = ui.Requested()
            if requested or problem then state.StartedAt = ui.Now() end
            if problem then return fail(problem) end
        end
        if state.StartedAt ~= nil then
            if state.GuardLost then return fail("autosave-guard-lost") end
            if ui.Now() - state.StartedAt >= MenuReturn.TimeoutMs then return fail("menu-return-timeout") end
            if not state.Queued then
                state.Queued = true
                if not ui.Dispatch(function()
                    local ran, failure = pcall(step)
                    if not ran and not state.Done then state.Reason = tostring(failure):sub(1, 400); fail("ui-step-error") end
                end) then return fail("ui-dispatch-unavailable") end
            end
            -- The engine input queue belongs to the main thread, so the timer injects.
            if state.WantsMenu and not state.Done and state.Inputs < MenuReturn.MaxMenuInputs
                and (state.LastInputAt == nil or ui.Now() - state.LastInputAt >= MenuReturn.InputIntervalMs) then
                state.Inputs, state.LastInputAt, state.WantsMenu = state.Inputs + 1, ui.Now(), false
                ui.OpenMenu(state.Inputs)
            end
        end
        Ext.Timer.WaitForRealtime(MenuReturn.PollMs, poll)
    end
    Ext.Timer.WaitForRealtime(MenuReturn.PollMs, poll)
end
return MenuReturn
