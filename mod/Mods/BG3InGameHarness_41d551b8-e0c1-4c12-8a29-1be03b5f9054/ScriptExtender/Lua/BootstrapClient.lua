local harness = Ext.Require("Client/TestHarness.lua")
harness.RuntimeUI.TargetLabel = Ext.Require("HarnessTargetLabel.lua")
-- Answers a reaction window only for the armed runtime scenario that asked for it.
Ext.Require("Client/InterruptDecisionDriver.lua").Install(harness.RuntimeUI)
Mods.BG3InGameHarness.ClientHarness = harness
