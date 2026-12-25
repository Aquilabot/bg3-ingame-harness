import { readFile } from "node:fs/promises";
import {
  BG3_CAMPAIGN_CLIENT_NOT_READY,
  BG3_CAMPAIGN_CLIENT_READY_TIMEOUT_MS,
  bg3CampaignCrashCode,
  bg3CampaignNeverStarted,
} from "./campaign-start.js";
import { describeBg3TestError } from "./errors.js";
import { launchRunTimeoutMs } from "./runtime-budget.js";
import {
  Bg3TestInterruptedError,
  Bg3TestTimeoutError,
  Bg3UnsafeStateError,
  type Bg3SessionRecord,
  type Bg3SessionReuse,
  type Bg3SessionRunStatus,
  type Bg3TestDisplayMode,
  type Bg3TestPlatform,
  type LaunchedGame,
} from "./platform.js";
import {
  BG3_MAX_SCENARIOS_PER_LOAD,
  BG3_SESSION_MAX_POSITION,
  BG3_TEST_PROTOCOL_VERSION,
  Bg3TestProtocolError,
  type Bg3TestArm,
  type Bg3TestCommand,
} from "./protocol.js";
import {
  Bg3FinalizationError,
  bg3DisplayFromArguments,
  interruptionMessage,
  reportBg3Result,
  runBg3Test,
  wireTarget,
} from "./runner.js";
import { bg3SessionKey, bg3SessionStart, type Bg3SessionStart } from "./session.js";
import type {
  Bg3TestScenario,
  Bg3TestScenarioCatalog,
} from "./scenario-catalog.js";

const MOD_LOAD_TIMEOUT_MS = 120_000;
// An in-game reload of the fixture took about 40 s on the author's machine, and a return to the main menu 9.5 s.
const RELOAD_TIMEOUT_MS = 240_000;
// The game answers within the 5 s it gives a world to settle; the platform stops waiting after 30 s.
const REUSE_TIMEOUT_MS = 60_000;
// Save loads in one BG3 process, the launch included, or campaigns created in it. Twenty is what the measured
// sessions reached: none died of its position, the 19th reload took as long as the first, and the process grew
// by 20 to 40 MB with each load, from 3.5 to about 4 GB. A scenario on a reused world loads nothing, so it is not counted.
// Campaigns keep the same limit. A return to the menu saves about 52 s over a launch, and a failed start costs
// about 100 s, so a lower limit would pay only if one start in two failed after a given position.
const DEFAULT_MAX_SESSION_RUNS = 20;
const MAX_SCENARIOS = 1_024;
const VALUE_FLAGS = new Set([
  "--scenarios",
  "--scenarios-file",
  "--display",
  "--max-session-runs",
]);
const BOOLEAN_FLAGS = new Set([
  "--continue-after-fail",
  "--relaunch-after-crash",
  "--campaign-sessions",
  "--fast-intro",
  "--reuse-world",
]);
// A campaign that did not start is no verdict, so its scenario goes once more, in a new launch.
const MAX_CAMPAIGN_STARTS = 2;
// In a row, without one scenario that reached its own verdict in between.
const MAX_RELAUNCHES = 3;
// Single launches that die one after another point at the machine, not at a scenario.
const MAX_CONSECUTIVE_SINGLE_CRASHES = 3;

// Error codes the harness itself writes when the run, its cleanup or the
// protocol around it went wrong. After one of them the world, the Lua state or
// the reload handshake cannot be trusted, so the session never continues. Any
// other error code was raised by the scenario after its cleanup completed. A
// cleanup that failed is not here: it leaves actors in a world that the next
// position replaces by reloading the fixed save or starting another campaign.
const UNSAFE_RESULT_CODES = new Set([
  "autosave-guard-lost",
  "autosave-guard-missing",
  "autosave-guard-unavailable",
  "checkpoint-write-failed",
  "command-timeout",
  "error-input-read-failed",
  "invalid-client-error",
  "invalid-command",
  "invalid-producer-closure",
  "invalid-reload-request",
  "invalid-save-intent-ack",
  "invalid-startup-error",
  "producer-close-poll-failed",
  "producer-close-timeout",
  "reload-ack-write-failed",
  "reload-arm-changed",
  "reload-call-failed",
  "run-active",
  "save-intent-poll-failed",
  "scenario-mode-mismatch",
  "scenario-save-policy-denied",
  "scenario-save-policy-mismatch",
  "server-finalization-write-failed",
  "server-ready-write-failed",
  "session-reload-unverified",
  "session-state-lost",
  "unknown-scenario",
]);

/** A failed or erroring run may be followed in the same session only when it ended cleanly. */
export function bg3ResultAllowsSessionToContinue(result: {
  status: "passed" | "failed" | "error";
  error?: { code: string };
}): boolean {
  if (result.status !== "error") return true;
  const code = result.error?.code;
  return code !== undefined &&
    !UNSAFE_RESULT_CODES.has(code) &&
    !code.startsWith("test-save-");
}

export interface Bg3SessionRunnerOptions {
  readTextFile?(filePath: string): Promise<string>;
}

interface Entry {
  readonly scenario: Bg3TestScenario;
  status?: Bg3SessionRunStatus;
  runId?: string;
  errorCode?: string;
  /** Campaigns of this scenario that never started. */
  failedStarts?: number;
}

type Unit =
  | { kind: "single"; entry: Entry }
  | { kind: "session"; start: Bg3SessionStart; entries: Entry[] };

interface UnitOutcome {
  /** The scenario did not pass; the batch stops unless a flag asks it to go on. */
  stop: boolean;
  interrupted: boolean;
  /** The launch died, for example BG3 exited, and its own finalization still completed. */
  crashed: boolean;
  /** The saves or the shared state may not be restored: the batch never continues. */
  unsafe: boolean;
  /** Its campaign did not start and the scenario may go once more. */
  repeat?: boolean;
}

interface SessionOutcome {
  endReason: string;
  interrupted: boolean;
  /** BG3 or the saves left the expected state, or shared state may not be restored. */
  unsafe: boolean;
  /** Entries without a verdict, in order: they never got a command, or did not pass on a reused world. */
  remaining: Entry[];
}

/** One position of a session that got its command. A scenario has a second one after a retry. */
interface Attempt {
  readonly scenarioId: string;
  readonly runId: string;
  /** Scenarios that had run on the load, when this one went on in its world. */
  readonly scenariosSinceLoad?: number;
  /** What the game undid in that world first. */
  readonly restored?: string;
  status?: Bg3SessionRunStatus;
  errorCode?: string;
  retried?: boolean;
}

/** The session used the loads or positions it may; the scenarios left need another launch, not a relaunch. */
const POSITIONS_USED = "max-session-runs";

/** The world in which a counted result was taken. */
function describeWorld(attempt: Attempt, campaign: boolean): string {
  if (campaign) return "new campaign";
  if (attempt.scenariosSinceLoad === undefined) return "fresh load";
  return `reused after ${attempt.scenariosSinceLoad} since the load${
    attempt.restored === undefined ? "" : `, restored ${attempt.restored}`}`;
}

class CampaignNotReadyError extends Error {
  override readonly name = "CampaignNotReadyError";
}

/** Counts a campaign that never started. Returns whether its scenario goes again; otherwise its run is an error. */
function repeatsFailedStart(entry: Entry, errorCode: string, platform: Bg3TestPlatform): boolean {
  entry.failedStarts = (entry.failedStarts ?? 0) + 1;
  if (entry.failedStarts < MAX_CAMPAIGN_STARTS) {
    delete entry.runId;
    platform.writeOutput(`RETRY ${entry.scenario.id}: its campaign never started (${errorCode}); the scenario was not judged and may go once more in another launch`);
    return true;
  }
  entry.status = "error";
  entry.errorCode = errorCode;
  platform.writeOutput(`ERROR ${errorCode}: the campaign of ${entry.scenario.id} did not start in ${entry.failedStarts} launches; the scenario was not judged`);
  return false;
}

class Bg3SessionUsageError extends Error {
  constructor(readonly code: string, message: string) {
    super(message);
  }
}

export function isBg3SessionBatchRequest(arguments_: readonly string[]): boolean {
  return arguments_.includes("--scenarios") || arguments_.includes("--scenarios-file");
}

function throwIfAborted(signal: AbortSignal | undefined): void {
  if (signal?.aborted === true) {
    throw new Bg3TestInterruptedError(interruptionMessage(signal));
  }
}

function parseSessionFlags(arguments_: readonly string[]): {
  ids?: string;
  file?: string;
  explicitDisplay?: Bg3TestDisplayMode;
  maxSessionRuns: number;
  continueAfterFail: boolean;
  relaunchAfterCrash: boolean;
  campaignSessions: boolean;
  fastIntro: boolean;
  reuseWorld: boolean;
} {
  const values = new Map<string, string>();
  const switches = new Set<string>();
  for (let index = 0; index < arguments_.length; index += 1) {
    const flag = arguments_[index] as string;
    if (BOOLEAN_FLAGS.has(flag)) {
      if (switches.has(flag)) {
        throw new Bg3SessionUsageError("invalid-arguments", `Use ${flag} at most once`);
      }
      switches.add(flag);
      continue;
    }
    if (!VALUE_FLAGS.has(flag)) {
      throw new Bg3SessionUsageError(
        "invalid-arguments",
        `Unsupported argument for a session batch: ${flag}`,
      );
    }
    if (values.has(flag)) {
      throw new Bg3SessionUsageError("invalid-arguments", `Use ${flag} at most once`);
    }
    const value = arguments_[index + 1];
    if (value === undefined || value.startsWith("--")) {
      throw new Bg3SessionUsageError("invalid-arguments", `${flag} requires a value`);
    }
    values.set(flag, value);
    index += 1;
  }
  if (values.has("--scenarios") === values.has("--scenarios-file")) {
    throw new Bg3SessionUsageError(
      "invalid-arguments",
      "Use exactly one of --scenarios or --scenarios-file",
    );
  }
  let explicitDisplay: Bg3TestDisplayMode | undefined;
  if (values.has("--display")) {
    try {
      explicitDisplay = bg3DisplayFromArguments(["--display", values.get("--display") as string]);
    } catch (error) {
      throw new Bg3SessionUsageError(
        "invalid-display",
        error instanceof Error ? error.message : String(error),
      );
    }
  }
  let maxSessionRuns = DEFAULT_MAX_SESSION_RUNS;
  const rawMax = values.get("--max-session-runs");
  if (rawMax !== undefined) {
    maxSessionRuns = /^[1-9][0-9]{0,2}$/.test(rawMax) ? Number(rawMax) : Number.NaN;
    if (!Number.isSafeInteger(maxSessionRuns) || maxSessionRuns > BG3_SESSION_MAX_POSITION) {
      throw new Bg3SessionUsageError(
        "invalid-arguments",
        `--max-session-runs must be an integer from 1 to ${BG3_SESSION_MAX_POSITION}`,
      );
    }
  }
  const ids = values.get("--scenarios");
  const file = values.get("--scenarios-file");
  return {
    ...(ids === undefined ? {} : { ids }),
    ...(file === undefined ? {} : { file }),
    ...(explicitDisplay === undefined ? {} : { explicitDisplay }),
    maxSessionRuns,
    continueAfterFail: switches.has("--continue-after-fail"),
    relaunchAfterCrash: switches.has("--relaunch-after-crash"),
    campaignSessions: switches.has("--campaign-sessions"),
    fastIntro: switches.has("--fast-intro"),
    reuseWorld: switches.has("--reuse-world"),
  };
}

function splitIds(text: string, separator: RegExp): string[] {
  return text
    .split(separator)
    .map((line) => line.replace(/#.*$/, "").trim())
    .filter((id) => id !== "");
}

/**
 * Scenarios with a session start and no native pointer are grouped by session
 * key, in order of first appearance, and split into sessions of at most
 * maxSessionRuns. Fixture sessions that reuse worlds are not split: only the
 * run tells how many loads they need. Every other scenario keeps its own launch
 * through the single-scenario path, and so does every campaign unless
 * campaignSessions asks for them to share one.
 */
export function planBg3SessionUnits(
  scenarios: readonly Bg3TestScenario[],
  maxSessionRuns: number,
  campaignSessions = false,
  reuseWorld = false,
): Unit[] {
  const units: Unit[] = [];
  const open = new Map<string, Extract<Unit, { kind: "session" }>>();
  for (const scenario of scenarios) {
    const entry: Entry = { scenario };
    const start = bg3SessionStart(scenario);
    const key = bg3SessionKey(scenario);
    if (
      start === undefined ||
      key === undefined ||
      (start.kind === "new-campaign" && !campaignSessions) ||
      scenario.pointer !== undefined
    ) {
      units.push({ kind: "single", entry });
      continue;
    }
    const existing = open.get(key);
    if (existing !== undefined && ((reuseWorld && start.kind === "fixture") || existing.entries.length < maxSessionRuns)) {
      existing.entries.push(entry);
      continue;
    }
    const unit = { kind: "session" as const, start, entries: [entry] };
    open.set(key, unit);
    units.push(unit);
  }
  return units;
}

function unitEntries(unit: Unit): Entry[] {
  return unit.kind === "single" ? [unit.entry] : unit.entries;
}

async function runSingle(
  entry: Entry,
  explicitDisplay: Bg3TestDisplayMode | undefined,
  fastIntro: boolean,
  platform: Bg3TestPlatform,
  catalog: Bg3TestScenarioCatalog,
  signal: AbortSignal | undefined,
): Promise<UnitOutcome> {
  platform.writeOutput(`SINGLE ${entry.scenario.id}`);
  let exitCode: number;
  let failedStart: string | undefined;
  try {
    exitCode = await runBg3Test(
      [
        "--scenario",
        entry.scenario.id,
        ...(explicitDisplay === undefined ? [] : ["--display", explicitDisplay]),
        // Pointer scenarios are single launches of a loaded save, without an intro.
        ...(fastIntro && entry.scenario.launch.kind === "character-creation" ? ["--fast-intro"] : []),
      ],
      platform,
      catalog,
      signal,
      (errorCode) => { failedStart = errorCode; },
    );
  } catch (error) {
    platform.writeOutput(`ERROR runtime: ${describeBg3TestError(error)}`);
    // runBg3Test rethrows the bare launch error only when it closed the game,
    // archived the run and released the shared state; any finalization error
    // arrives as a Bg3FinalizationError.
    const unsafe = error instanceof Bg3UnsafeStateError || error instanceof Bg3FinalizationError;
    entry.status = "error";
    entry.errorCode = unsafe ? "unsafe-state" : "runtime";
    return { stop: true, interrupted: false, crashed: !unsafe, unsafe };
  }
  if (exitCode === 0) {
    entry.status = "passed";
    return { stop: false, interrupted: false, crashed: false, unsafe: false };
  }
  if (failedStart !== undefined && exitCode !== 130) {
    const repeat = repeatsFailedStart(entry, failedStart, platform);
    return { stop: true, interrupted: false, crashed: true, unsafe: false, repeat };
  }
  entry.status = exitCode === 130 ? "error" : "failed";
  if (exitCode === 130) entry.errorCode = "interrupted";
  return { stop: true, interrupted: exitCode === 130, crashed: false, unsafe: false };
}

async function runSession(
  entries: readonly Entry[],
  start: Bg3SessionStart,
  display: Bg3TestDisplayMode,
  platform: Bg3TestPlatform,
  signal: AbortSignal | undefined,
  continueAfterFail: boolean,
  fastIntro: boolean,
  maxSessionRuns: number,
  reuseWorlds: boolean,
): Promise<SessionOutcome> {
  const campaign = start.kind === "new-campaign";
  const reuseWorld = reuseWorlds && !campaign;
  if (
    platform.releaseSessionRun === undefined ||
    platform.armSessionRun === undefined ||
    platform.waitForSessionReload === undefined ||
    (campaign && platform.waitForClientReady === undefined) ||
    (reuseWorld && platform.waitForSessionReuse === undefined)
  ) {
    throw new Error("BG3 platform cannot run session batches");
  }
  const releaseSessionRun = platform.releaseSessionRun.bind(platform);
  const armSessionRun = platform.armSessionRun.bind(platform);
  const waitForSessionReload = platform.waitForSessionReload.bind(platform);
  const waitForSessionReuse = async (runId: string, timeoutMs: number): Promise<Bg3SessionReuse> => {
    if (platform.waitForSessionReuse === undefined) throw new Error("BG3 platform cannot reuse a loaded world");
    return platform.waitForSessionReuse(runId, timeoutMs);
  };
  const startedAt = platform.now();
  let launched: LaunchedGame | undefined;
  let sessionId: string | undefined;
  let launchRunId: string | undefined;
  // The latest run whose arm was accepted. It owns what the session leaves for finalization.
  let finalRunId: string | undefined;
  let previousRunId: string | undefined;
  let endReason = "completed";
  let interrupted = false;
  let unsafe = false;
  let current: Entry | undefined;
  let attempt: Attempt | undefined;
  const queue = [...entries];
  const attempts: Attempt[] = [];
  // Fixture loads, or campaigns, of this launch.
  let loads = 0;
  // Scenarios that ran on the current load, and whether the last one may have left
  // its world as it was. The game knows how its cleanup ended and compares the world.
  let scenariosSinceLoad = 0;
  let clean = false;
  /** A run that did not pass on a reused world is no verdict: its scenario goes next, on its own load. */
  const retry = (entry: Entry, status: string): void => {
    if (attempt !== undefined) attempt.retried = true;
    delete entry.runId;
    queue.unshift(entry);
    clean = false;
    platform.writeOutput(`RETRY ${entry.scenario.id}: ${status} on a reused world; repeats after a reload`);
  };
  // A runtime run starts with its command. A campaign has its command before the
  // main menu exists, and starts once a client Lua state answers from that menu.
  // Before its start, a run can still have its turn in another launch.
  let started = false;

  try {
    while (queue.length > 0) {
      throwIfAborted(signal);
      const askReuse = reuseWorld && clean && scenariosSinceLoad < BG3_MAX_SCENARIOS_PER_LOAD;
      // A question at the limit may still end in a reload, so the limit can be passed by one load.
      if (loads > maxSessionRuns || (loads === maxSessionRuns && !askReuse) || attempts.length >= BG3_SESSION_MAX_POSITION) {
        endReason = POSITIONS_USED;
        break;
      }
      const entry = queue.shift() as Entry;
      current = entry;
      attempt = undefined;
      started = false;
      const scenario = entry.scenario;
      const position = attempts.length + 1;
      const runId = platform.runId();
      if (position === 1) {
        launchRunId = runId;
        sessionId = `session-${runId}`;
      }
      if (sessionId === undefined || launchRunId === undefined) {
        throw new Error("BG3 session has no launch run");
      }
      entry.runId = runId;
      platform.writeOutput(
        `SESSION ${sessionId} ${position}/${position + queue.length} ${scenario.id} ${runId}`,
      );
      const createdAt = platform.now();
      const timeoutMs = position === 1 ? launchRunTimeoutMs(scenario) : scenario.timeoutMs;
      const expiresAtEpochMs = createdAt.getTime() + timeoutMs;
      const arm: Bg3TestArm = {
        schemaVersion: BG3_TEST_PROTOCOL_VERSION,
        runId,
        scenarioId: scenario.id,
        ...wireTarget(scenario),
        createdAt: createdAt.toISOString(),
        expiresAt: new Date(expiresAtEpochMs).toISOString(),
        createdAtEpochMs: createdAt.getTime(),
        expiresAtEpochMs,
        timeoutMs,
        ...(campaign && fastIntro ? { fastIntro: true } : {}),
        session: {
          sessionId,
          position,
          launchRunId,
          ...(previousRunId === undefined ? {} : { previousRunId }),
          ...(reuseWorld ? { reuseWorld: true } : {}),
        },
      } as Bg3TestArm;
      const remaining = (phase: string): number => {
        const remainingMs = expiresAtEpochMs - platform.now().getTime();
        if (remainingMs <= 0) {
          throw new Bg3TestTimeoutError(
            `Timed out after ${timeoutMs} ms before ${phase}`,
          );
        }
        return remainingMs;
      };
      const createCommand = (): Bg3TestCommand => {
        const commandCreatedAt = platform.now();
        return {
          schemaVersion: BG3_TEST_PROTOCOL_VERSION,
          runId,
          scenarioId: scenario.id,
          ...wireTarget(scenario),
          createdAt: commandCreatedAt.toISOString(),
          expiresAt: new Date(expiresAtEpochMs).toISOString(),
          createdAtEpochMs: commandCreatedAt.getTime(),
          expiresAtEpochMs,
          timeoutMs: expiresAtEpochMs - commandCreatedAt.getTime(),
        };
      };

      let reusedAfter: number | undefined;
      let restored: string | undefined;
      if (position === 1) {
        await platform.cleanupRun(runId);
        await platform.armRun(arm);
        finalRunId = runId;
        throwIfAborted(signal);
        if (campaign) {
          await platform.writeCommand(createCommand());
          throwIfAborted(signal);
        }
        loads = 1;
        launched = await platform.launchGame(campaign ? undefined : start.saveId, runId, start.mode, display);
      } else {
        if (previousRunId === undefined) throw new Error("BG3 session lost its previous run");
        await releaseSessionRun(previousRunId);
        throwIfAborted(signal);
        await armSessionRun(
          arm,
          campaign ? createCommand() : undefined,
          askReuse ? scenariosSinceLoad : undefined,
        );
        finalRunId = runId;
        throwIfAborted(signal);
        if (askReuse) {
          const answer = await waitForSessionReuse(runId, Math.min(REUSE_TIMEOUT_MS, remaining("reusing the loaded world")));
          if (answer.restored !== undefined) {
            platform.writeOutput(`RESTORED world: position ${position}, before the last comparison: ${answer.restored}`);
          }
          if (answer.reused) {
            reusedAfter = scenariosSinceLoad;
            restored = answer.restored;
            platform.writeOutput(
              `PASS world-reused: position ${position} continues the loaded save (${scenariosSinceLoad} since the load)`,
            );
          } else {
            platform.writeOutput(`REFUSED world-reuse: position ${position} reloads the fixture: ${answer.difference}`);
          }
          throwIfAborted(signal);
        }
        if (reusedAfter === undefined) {
          await waitForSessionReload(
            runId,
            Math.min(RELOAD_TIMEOUT_MS, remaining(campaign ? "returning to the main menu" : "reloading the fixture save")),
          );
          scenariosSinceLoad = 0;
          loads += 1;
          platform.writeOutput(
            campaign
              ? `PASS menu-returned: the same BG3 reached the main menu for position ${position} in ${platform.now().getTime() - createdAt.getTime()} ms`
              : `PASS fixture-reloaded: ${start.saveId} reloaded in game for position ${position}`,
          );
        }
      }
      throwIfAborted(signal);
      await platform.waitForModLoad(
        runId,
        scenario.id,
        start.mode,
        Math.min(MOD_LOAD_TIMEOUT_MS, remaining("verifying required BG3 mods")),
      );
      platform.writeOutput("PASS mods-loaded: Required BG3 mods are loaded in order");
      throwIfAborted(signal);

      if (campaign) {
        const readyTimeoutMs = remaining("the character-creation client became ready");
        try {
          await platform.waitForClientReady?.(
            runId,
            scenario.id,
            Math.min(BG3_CAMPAIGN_CLIENT_READY_TIMEOUT_MS, readyTimeoutMs),
          );
        } catch (error) {
          if (error instanceof Bg3TestTimeoutError) throw new CampaignNotReadyError(error.message);
          throw error;
        }
      } else {
        if (position === 1) {
          await platform.waitForSaveLoaded(start.saveId, createdAt, remaining("verifying the loaded save"));
          throwIfAborted(signal);
        }
        remaining("sending the scenario command");
        await platform.writeCommand(createCommand());
      }
      started = true;
      attempt = {
        scenarioId: scenario.id,
        runId,
        ...(reusedAfter === undefined ? {} : { scenariosSinceLoad: reusedAfter }),
        ...(restored === undefined ? {} : { restored }),
      };
      attempts.push(attempt);
      scenariosSinceLoad += 1;
      const result = reportBg3Result(
        platform,
        scenario,
        await platform.readResult(runId, remaining("reading the scenario result")),
        arm,
      );
      attempt.status = result?.status ?? "error";
      const errorCode = result === undefined ? "invalid-result" : result.error?.code;
      if (errorCode !== undefined) attempt.errorCode = errorCode;
      previousRunId = runId;
      clean = result !== undefined && bg3ResultAllowsSessionToContinue(result);
      if (reusedAfter !== undefined && result?.status !== "passed") {
        retry(entry, attempt.status);
        current = undefined;
        if (result !== undefined && bg3ResultAllowsSessionToContinue(result)) continue;
        endReason = `retry-${attempt.status}:${errorCode ?? ""}`;
        break;
      }
      if (result === undefined) {
        entry.status = "error";
        entry.errorCode = "invalid-result";
        endReason = "invalid-result";
        break;
      }
      if (campaign && bg3CampaignNeverStarted(errorCode)) {
        // BG3 may still show the box that stopped it, so this process plays nothing else.
        if (repeatsFailedStart(entry, errorCode, platform)) {
          attempt.retried = true;
          queue.unshift(entry);
        }
        current = undefined;
        endReason = errorCode;
        break;
      }
      platform.writeOutput(`WORLD ${scenario.id}: ${describeWorld(attempt, campaign)}`);
      platform.writeOutput(`${result.status === "passed" ? "PASS" : "FAIL"} ${scenario.id}`);
      entry.status = result.status;
      if (result.error !== undefined) entry.errorCode = result.error.code;
      if (result.status !== "passed") {
        if (!continueAfterFail || !bg3ResultAllowsSessionToContinue(result)) {
          endReason = `scenario-${result.status}${result.error === undefined ? "" : `:${result.error.code}`}`;
          break;
        }
        platform.writeOutput(
          `CONTINUE ${scenario.id}: ${result.status} ended cleanly; the next position ${campaign ? "starts another campaign" : reuseWorld ? "asks for this world" : "reloads the fixture"}`,
        );
      }
      current = undefined;
    }
  } catch (error) {
    let code: string;
    const crashCode = campaign ? bg3CampaignCrashCode(error) : undefined;
    if (error instanceof Bg3UnsafeStateError) {
      unsafe = true;
      code = "unsafe-state";
      platform.writeOutput(`ERROR unsafe-state: ${error.message}`);
    } else if (error instanceof Bg3TestInterruptedError) {
      interrupted = true;
      code = "interrupted";
      platform.writeOutput(`ERROR interrupted: ${error.message}`);
    } else if (error instanceof CampaignNotReadyError) {
      code = BG3_CAMPAIGN_CLIENT_NOT_READY;
      platform.writeOutput(`ERROR ${code}: ${error.message}`);
    } else if (error instanceof Bg3TestTimeoutError) {
      code = "timeout";
      platform.writeOutput(`ERROR timeout: ${error.message}`);
    } else if (error instanceof Bg3TestProtocolError) {
      code = "invalid-protocol";
      platform.writeOutput(`ERROR invalid-protocol: ${error.message}`);
    } else {
      code = crashCode ?? "runtime";
      platform.writeOutput(`ERROR ${code}: ${describeBg3TestError(error)}`);
    }
    endReason = code;
    if (current !== undefined && error instanceof CampaignNotReadyError) {
      if (repeatsFailedStart(current, code, platform)) queue.unshift(current);
    } else if (current !== undefined && current.status === undefined) {
      if (!started || attempt === undefined) {
        // The scenario never ran.
        delete current.runId;
        queue.unshift(current);
      } else {
        attempt.status = "error";
        attempt.errorCode = code;
        if (crashCode !== undefined) {
          if (repeatsFailedStart(current, crashCode, platform)) {
            attempt.retried = true;
            queue.unshift(current);
          }
        } else if (attempt.scenariosSinceLoad === undefined) {
          current.status = "error";
          current.errorCode = code;
        } else if (interrupted || unsafe) {
          // The batch ends here, so nothing repeats the run that was no verdict.
          delete current.runId;
          queue.unshift(current);
        } else {
          retry(current, "error");
        }
      }
    }
  }

  // Finalize the launch exactly once: close the owned BG3, archive the last
  // run with the launch evidence, restore shared state and release the lock.
  const finalizationErrors: unknown[] = [];
  if (launched !== undefined) {
    try {
      await platform.terminateGame(launched);
    } catch (error) {
      finalizationErrors.push(error);
    }
  }
  if (finalRunId !== undefined) {
    try {
      await platform.archiveRunArtifacts(finalRunId);
    } catch (error) {
      finalizationErrors.push(error);
    }
    try {
      await platform.cleanupRun(finalRunId);
    } catch (error) {
      finalizationErrors.push(error);
    }
  }
  for (const error of finalizationErrors) {
    platform.writeOutput(`ERROR session-finalization: ${describeBg3TestError(error)}`);
  }
  if (finalizationErrors.length > 0) {
    unsafe = true;
    if (endReason === "completed") endReason = "finalization-failed";
  }
  if (sessionId !== undefined && platform.recordSession !== undefined) {
    const record: Bg3SessionRecord = {
      schemaVersion: 1,
      sessionId,
      ...(start.kind === "fixture" ? { fixtureId: start.fixtureId } : {}),
      saveId: start.saveId,
      display,
      ...(launchRunId === undefined ? {} : { launchRunId }),
      startedAt: startedAt.toISOString(),
      completedAt: platform.now().toISOString(),
      endReason,
      runs: [
        ...attempts.map((run, index) => ({
          position: index + 1,
          scenarioId: run.scenarioId,
          status: run.status ?? "error",
          runId: run.runId,
          ...(run.errorCode === undefined ? {} : { errorCode: run.errorCode }),
          ...(run.scenariosSinceLoad === undefined
            ? {}
            : { reused: true as const, scenariosSinceLoad: run.scenariosSinceLoad }),
          ...(run.restored === undefined ? {} : { restored: run.restored }),
          ...(run.retried === true ? { retried: true as const } : {}),
        })),
        ...queue.map((entry, index) => ({
          position: attempts.length + index + 1,
          scenarioId: entry.scenario.id,
          status: "not-run" as const,
        })),
      ],
    };
    try {
      await platform.recordSession(sessionId, record);
    } catch (error) {
      platform.writeOutput(`ERROR session-record: ${describeBg3TestError(error)}`);
    }
  }
  if (sessionId !== undefined) {
    platform.writeOutput(`SESSION-END ${sessionId}: ${endReason}`);
  }
  return {
    endReason,
    interrupted,
    unsafe,
    remaining: queue,
  };
}

/**
 * Runs `--scenarios a,b,c` or `--scenarios-file <path>`. Runtime scenarios that
 * share a fixture run in one BG3 launch and reload the fixture save in game
 * between scenarios. With --campaign-sessions, discarded campaigns with the same
 * mods share one too and return to the main menu between them. With --reuse-world,
 * a scenario that ended cleanly hands its loaded world to the next one when the game
 * finds it as the save left it, or can put it back exactly; a scenario that does not
 * pass there runs again on its own load, and only that result counts. A campaign that
 * never started ends its launch, and its scenario goes once more in the next one. The first
 * scenario that does not pass, or any crash, ends the batch; every scenario that
 * did not start is reported as NOT-RUN.
 */
export async function runBg3TestSessions(
  arguments_: readonly string[],
  platform: Bg3TestPlatform,
  catalog: Bg3TestScenarioCatalog,
  signal?: AbortSignal,
  options: Bg3SessionRunnerOptions = {},
): Promise<number> {
  let units: Unit[];
  let explicitDisplay: Bg3TestDisplayMode | undefined;
  let continueAfterFail = false;
  let relaunchAfterCrash = false;
  let reuseWorld = false;
  let fastIntro = false;
  let maxSessionRuns = DEFAULT_MAX_SESSION_RUNS;
  try {
    const flags = parseSessionFlags(arguments_);
    explicitDisplay = flags.explicitDisplay;
    continueAfterFail = flags.continueAfterFail;
    relaunchAfterCrash = flags.relaunchAfterCrash;
    reuseWorld = flags.reuseWorld;
    fastIntro = flags.fastIntro;
    maxSessionRuns = flags.maxSessionRuns;
    let ids: string[];
    if (flags.ids !== undefined) {
      ids = splitIds(flags.ids, /,/);
    } else {
      const readTextFile = options.readTextFile ?? (async (filePath: string) => readFile(filePath, "utf8"));
      let text: string;
      try {
        text = await readTextFile(flags.file as string);
      } catch (error) {
        throw new Bg3SessionUsageError(
          "invalid-arguments",
          `Cannot read ${flags.file as string}: ${error instanceof Error ? error.message : String(error)}`,
        );
      }
      ids = splitIds(text, /\r?\n/);
    }
    if (ids.length === 0) {
      throw new Bg3SessionUsageError("invalid-arguments", "The session batch names no scenario");
    }
    if (ids.length > MAX_SCENARIOS) {
      throw new Bg3SessionUsageError(
        "invalid-arguments",
        `A session batch accepts at most ${MAX_SCENARIOS} scenarios`,
      );
    }
    const scenarios = ids.map((id) => {
      const scenario = catalog.get(id);
      if (scenario === undefined) {
        throw new Bg3SessionUsageError("unknown-scenario", `Unknown BG3 test scenario: ${id}`);
      }
      if (scenario.pointer !== undefined && explicitDisplay === "headless") {
        throw new Bg3SessionUsageError(
          "invalid-display",
          `Native pointer scenario ${id} requires --display visible`,
        );
      }
      return scenario;
    });
    units = planBg3SessionUnits(scenarios, flags.maxSessionRuns, flags.campaignSessions, flags.reuseWorld);
  } catch (error) {
    if (error instanceof Bg3SessionUsageError) {
      platform.writeOutput(`ERROR ${error.code}: ${error.message}`);
      return 2;
    }
    throw error;
  }
  if (signal?.aborted === true) {
    platform.writeOutput(`ERROR interrupted: ${interruptionMessage(signal)}`);
    return 130;
  }
  const sessionDisplay = explicitDisplay ?? "headless";
  const launches = units.length;
  platform.writeOutput(
    `PLAN ${units.reduce((count, unit) => count + unitEntries(unit).length, 0)} scenarios in ${reuseWorld ? "at least " : ""}${launches} launches`,
  );

  let interrupted = false;
  let relaunches = 0;
  let singleCrashes = 0;
  batch: for (const unit of units) {
    if (unit.kind === "single") {
      let outcome = await runSingle(unit.entry, explicitDisplay, fastIntro, platform, catalog, signal);
      interrupted ||= outcome.interrupted;
      if (outcome.interrupted || outcome.unsafe) break;
      // A single run had its own launch, so neither a failure nor a crash there
      // leaves anything behind for the next unit. A crash needs the relaunch flag.
      if (outcome.crashed) {
        if (!relaunchAfterCrash) break;
        if (outcome.repeat === true) {
          outcome = await runSingle(unit.entry, explicitDisplay, fastIntro, platform, catalog, signal);
          interrupted ||= outcome.interrupted;
          if (outcome.interrupted || outcome.unsafe) break;
        }
      }
      if (outcome.crashed) {
        singleCrashes += 1;
        if (singleCrashes >= MAX_CONSECUTIVE_SINGLE_CRASHES) {
          platform.writeOutput(
            `ERROR relaunch-limit: ${MAX_CONSECUTIVE_SINGLE_CRASHES} single launches in a row died`,
          );
          break;
        }
        platform.writeOutput(`CONTINUE ${unit.entry.scenario.id}: its own launch died and was closed`);
        continue;
      }
      singleCrashes = 0;
      if (outcome.stop && !continueAfterFail && !relaunchAfterCrash) break;
      continue;
    }
    let pending: Entry[] = unit.entries;
    while (true) {
      const outcome = await runSession(
        pending, unit.start, sessionDisplay, platform, signal, continueAfterFail, fastIntro, maxSessionRuns, reuseWorld,
      );
      interrupted ||= outcome.interrupted;
      if (outcome.interrupted || outcome.unsafe) break batch;
      if (outcome.endReason === "completed") break;
      if (outcome.endReason === POSITIONS_USED) {
        platform.writeOutput(
          `NEXT-LAUNCH: ${outcome.remaining.length} scenarios are left and this launch used its ${maxSessionRuns} ${unit.start.kind === "fixture" ? "loads" : "campaigns"}`,
        );
        pending = outcome.remaining;
        continue;
      }
      if (!relaunchAfterCrash) break batch;
      if (outcome.remaining.length === 0) break;
      if (pending.some((entry) => entry.status === "passed" || entry.status === "failed")) relaunches = 0;
      if (relaunches >= MAX_RELAUNCHES) {
        platform.writeOutput(
          `ERROR relaunch-limit: ${MAX_RELAUNCHES} relaunches in a row without a verdict; ${outcome.remaining.length} scenarios are not run`,
        );
        break batch;
      }
      relaunches += 1;
      platform.writeOutput(
        `RELAUNCH ${relaunches}/${MAX_RELAUNCHES}: ${outcome.remaining.length} scenarios after ${outcome.endReason}`,
      );
      pending = outcome.remaining;
    }
  }

  const all = units.flatMap(unitEntries);
  const counts = { passed: 0, failed: 0, error: 0, "not-run": 0 };
  for (const entry of all) {
    const status = entry.status ?? "not-run";
    counts[status] += 1;
    if (status === "not-run") {
      platform.writeOutput(`NOT-RUN ${entry.scenario.id}: an earlier run ended the batch`);
    }
  }
  platform.writeOutput(
    `SUMMARY passed=${counts.passed} failed=${counts.failed} error=${counts.error} not-run=${counts["not-run"]}`,
  );
  if (interrupted) return 130;
  return counts.passed === all.length ? 0 : 1;
}
