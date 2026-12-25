local harness = Ext.Require("Client/TestHarness.lua")
harness.RuntimeUI.TargetLabel = Ext.Require("HarnessTargetLabel.lua")
-- Answers a reaction window only for the armed runtime scenario that asked for it.
Ext.Require("Client/InterruptDecisionDriver.lua").Install(harness.RuntimeUI)
-- Reads or answers one native window for the armed runtime scenario that asked for it.
Ext.Require("Client/MessageBoxDriver.lua").Install(harness.RuntimeUI)
Ext.Require("Client/RollWindowDriver.lua").Install(harness.RuntimeUI)
Ext.Require("Client/ExamineReader.lua").Install(harness.RuntimeUI)
-- Each one acts only on requests of the server for the avatar of an armed new campaign.
Ext.Require("Client/IntroSkipDriver.lua").Install(harness.IntroUI)
Ext.Require("Client/IntroWakeUpDriver.lua").Install(harness.IntroUI)
Ext.Require("Client/IntroLineSkipDriver.lua").Install(harness.IntroLineSkipUI)
Mods.BG3InGameHarness.ClientHarness = harness
