import { Bg3NativeCrashError } from "./crash-dump.js";

/**
 * How long the client may take to answer from the main menu once the mods are loaded. It answered within 24 s in the
 * 162 campaigns that were measured on one PC.
 */
export const BG3_CAMPAIGN_CLIENT_READY_TIMEOUT_MS = 90_000;

/** The client never answered from the main menu. The runner gives this code; the rest come from the game. */
export const BG3_CAMPAIGN_CLIENT_NOT_READY = "campaign-client-not-ready";

/** BG3 died in its own race as the campaign entered the world; see matchesLevelMapRace. The runner gives this code. */
export const BG3_CAMPAIGN_LEVEL_MAP_RACE = "campaign-level-map-race";

// Written by the creation automation of Client/TestHarness.lua and by the startup bridge. They say that the harness or
// BG3 stopped on the way to the world, so the scenario was not judged. An error about a choice of the scenario, such
// as a background that is not offered, is its own verdict and is not here.
const NEVER_STARTED_CODES = new Set([
  BG3_CAMPAIGN_CLIENT_NOT_READY,
  BG3_CAMPAIGN_LEVEL_MAP_RACE,
  "campaign-start-message-box",
  "campaign-start-stalled",
  "movie-skip-timeout",
  "ui-defer-stalled",
]);

/** True for the error of a campaign that never started. It is no verdict of the scenario that asked for it. */
export function bg3CampaignNeverStarted(errorCode: string | undefined): errorCode is string {
  return errorCode !== undefined && NEVER_STARTED_CODES.has(errorCode);
}

/**
 * The code of a crash of BG3 itself in a campaign, which says nothing about its scenario. It was seen only as the
 * campaign entered the world; the moment is not checked.
 */
export function bg3CampaignCrashCode(error: unknown): string | undefined {
  return error instanceof Bg3NativeCrashError && error.crash.levelMapRace ? BG3_CAMPAIGN_LEVEL_MAP_RACE : undefined;
}
