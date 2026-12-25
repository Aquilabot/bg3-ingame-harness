import { readFile } from "node:fs/promises";
import { describeBg3TestError } from "./errors.js";
import {
  Bg3TestInterruptedError,
  Bg3TestTimeoutError,
  Bg3UnsafeStateError,
  type Bg3SessionRecord,
  type Bg3SessionRunStatus,
  type Bg3TestDisplayMode,
  type Bg3TestPlatform,
  type LaunchedGame,
} from "./platform.js";
import {
  BG3_SESSION_MAX_POSITION,
  BG3_TEST_PROTOCOL_VERSION,
  Bg3TestProtocolError,
  type Bg3TestArm,
  type Bg3TestCommand,
} from "./protocol.js";
import {
  bg3DisplayFromArguments,
  interruptionMessage,
  reportBg3Result,
  runBg3Test,
  wireTarget,
} from "./runner.js";
import type {
  Bg3RuntimeFixture,
  Bg3TestScenario,
  Bg3TestScenarioCatalog,
} from "./scenario-catalog.js";

const MOD_LOAD_TIMEOUT_MS = 120_000;
// An in-game reload of the fixture took about 40 s on the author's machine.
const RELOAD_TIMEOUT_MS = 240_000;
const DEFAULT_MAX_SESSION_RUNS = 20;
const MAX_SCENARIOS = 1_024;
const VALUE_FLAGS = new Set([
  "--scenarios",
  "--scenarios-file",
  "--display",
  "--max-session-runs",
]);
const BOOLEAN_FLAGS = new Set(["--continue-after-fail", "--relaunch-after-crash"]);
const MAX_RELAUNCHES = 3;

// Error codes the harness itself writes when the run, its cleanup or the
// protocol around it went wrong. After one of them the world, the Lua state or
// the reload handshake cannot be trusted, so the session never continues. Any
// other error code was raised by the scenario after its cleanup completed.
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
  "scenario-cleanup-barrier-error",
  "scenario-cleanup-error",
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
}

type RuntimeScenario = Extract<Bg3TestScenario, { savePolicy: "never" }>;

type Unit =
  | { kind: "single"; entry: Entry }
  | { kind: "session"; fixture: Bg3RuntimeFixture; entries: Entry[] };

interface UnitOutcome {
  /** Stop the batch: a scenario did not pass, the run was interrupted or shared state may be unsafe. */
  stop: boolean;
  interrupted: boolean;
}

interface SessionOutcome {
  endReason: string;
  interrupted: boolean;
  /** BG3 or the saves left the expected state, or shared state may not be restored. */
  unsafe: boolean;
  /** Entries that never got a command, in order. */
  remaining: Entry[];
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
  };
}

function splitIds(text: string, separator: RegExp): string[] {
  return text
    .split(separator)
    .map((line) => line.replace(/#.*$/, "").trim())
    .filter((id) => id !== "");
}

/** Two runtime scenarios share a launch only when this key is equal. */
function fixtureKey(fixture: Bg3RuntimeFixture): string {
  const ordered = fixture.requiredMods.ordered.map((mod) => mod.uuid.toLowerCase()).join(",");
  const present = fixture.requiredMods.present.map((mod) => mod.uuid.toLowerCase()).sort().join(",");
  return [fixture.id, fixture.saveId, fixture.expectedLsvSha256, ordered, present].join("\u0000");
}

/**
 * Runtime scenarios that never save and need no native pointer are grouped by
 * fixture identity, in order of first appearance, and split into sessions of at
 * most maxSessionRuns. Character-creation and pointer scenarios keep one launch
 * each through the single-scenario path.
 */
export function planBg3SessionUnits(
  scenarios: readonly Bg3TestScenario[],
  maxSessionRuns: number,
): Unit[] {
  const units: Unit[] = [];
  const open = new Map<string, Extract<Unit, { kind: "session" }>>();
  for (const scenario of scenarios) {
    const entry: Entry = { scenario };
    if (
      scenario.launch.kind !== "runtime" ||
      scenario.savePolicy !== "never" ||
      scenario.pointer !== undefined
    ) {
      units.push({ kind: "single", entry });
      continue;
    }
    const key = fixtureKey(scenario.launch.fixture);
    const existing = open.get(key);
    if (existing !== undefined && existing.entries.length < maxSessionRuns) {
      existing.entries.push(entry);
      continue;
    }
    const unit = { kind: "session" as const, fixture: scenario.launch.fixture, entries: [entry] };
    open.set(key, unit);
    units.push(unit);
  }
  return units;
}

function unitEntries(unit: Unit): Entry[] {
  return unit.kind === "single" ? [unit.entry] : unit.entries;
}

function runtimeScenario(entry: Entry): RuntimeScenario {
  const scenario = entry.scenario;
  if (scenario.launch.kind !== "runtime" || scenario.savePolicy !== "never") {
    throw new Error(`Scenario ${scenario.id} cannot join a runtime session`);
  }
  return scenario as RuntimeScenario;
}

async function runSingle(
  entry: Entry,
  explicitDisplay: Bg3TestDisplayMode | undefined,
  platform: Bg3TestPlatform,
  catalog: Bg3TestScenarioCatalog,
  signal: AbortSignal | undefined,
): Promise<UnitOutcome> {
  platform.writeOutput(`SINGLE ${entry.scenario.id}`);
  let exitCode: number;
  try {
    exitCode = await runBg3Test(
      [
        "--scenario",
        entry.scenario.id,
        ...(explicitDisplay === undefined ? [] : ["--display", explicitDisplay]),
      ],
      platform,
      catalog,
      signal,
    );
  } catch (error) {
    platform.writeOutput(`ERROR runtime: ${describeBg3TestError(error)}`);
    entry.status = "error";
    entry.errorCode = "runtime";
    return { stop: true, interrupted: false };
  }
  if (exitCode === 0) {
    entry.status = "passed";
    return { stop: false, interrupted: false };
  }
  entry.status = exitCode === 130 ? "error" : "failed";
  if (exitCode === 130) entry.errorCode = "interrupted";
  return { stop: true, interrupted: exitCode === 130 };
}

async function runSession(
  entries: readonly Entry[],
  fixture: Bg3RuntimeFixture,
  display: Bg3TestDisplayMode,
  platform: Bg3TestPlatform,
  signal: AbortSignal | undefined,
  continueAfterFail: boolean,
): Promise<SessionOutcome> {
  if (
    platform.releaseSessionRun === undefined ||
    platform.armSessionRun === undefined ||
    platform.waitForSessionReload === undefined
  ) {
    throw new Error("BG3 platform cannot run session batches");
  }
  const releaseSessionRun = platform.releaseSessionRun.bind(platform);
  const armSessionRun = platform.armSessionRun.bind(platform);
  const waitForSessionReload = platform.waitForSessionReload.bind(platform);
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
  // A run counts as started once its command is written; before that it can
  // still run in another launch.
  let commandWritten = false;

  try {
    for (const [index, entry] of entries.entries()) {
      throwIfAborted(signal);
      current = entry;
      commandWritten = false;
      const scenario = runtimeScenario(entry);
      const position = index + 1;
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
        `SESSION ${sessionId} ${position}/${entries.length} ${scenario.id} ${runId}`,
      );
      const createdAt = platform.now();
      const expiresAtEpochMs = createdAt.getTime() + scenario.timeoutMs;
      const arm: Bg3TestArm = {
        schemaVersion: BG3_TEST_PROTOCOL_VERSION,
        runId,
        scenarioId: scenario.id,
        ...wireTarget(scenario),
        createdAt: createdAt.toISOString(),
        expiresAt: new Date(expiresAtEpochMs).toISOString(),
        createdAtEpochMs: createdAt.getTime(),
        expiresAtEpochMs,
        timeoutMs: scenario.timeoutMs,
        session: {
          sessionId,
          position,
          launchRunId,
          ...(previousRunId === undefined ? {} : { previousRunId }),
        },
      } as Bg3TestArm;
      const remaining = (phase: string): number => {
        const remainingMs = expiresAtEpochMs - platform.now().getTime();
        if (remainingMs <= 0) {
          throw new Bg3TestTimeoutError(
            `Timed out after ${scenario.timeoutMs} ms before ${phase}`,
          );
        }
        return remainingMs;
      };

      if (position === 1) {
        await platform.cleanupRun(runId);
        await platform.armRun(arm);
        finalRunId = runId;
        throwIfAborted(signal);
        launched = await platform.launchGame(fixture.saveId, runId, "runtime", display);
        throwIfAborted(signal);
        await platform.waitForModLoad(
          runId,
          scenario.id,
          "runtime",
          Math.min(MOD_LOAD_TIMEOUT_MS, remaining("verifying required BG3 mods")),
        );
        platform.writeOutput("PASS mods-loaded: Required BG3 mods are loaded in order");
        throwIfAborted(signal);
        await platform.waitForSaveLoaded(
          fixture.saveId,
          createdAt,
          remaining("verifying the loaded save"),
        );
      } else {
        if (previousRunId === undefined) throw new Error("BG3 session lost its previous run");
        await releaseSessionRun(previousRunId);
        throwIfAborted(signal);
        await armSessionRun(arm);
        finalRunId = runId;
        throwIfAborted(signal);
        await waitForSessionReload(
          runId,
          Math.min(RELOAD_TIMEOUT_MS, remaining("reloading the fixture save")),
        );
        platform.writeOutput(`PASS fixture-reloaded: ${fixture.saveId} reloaded in game for position ${position}`);
        throwIfAborted(signal);
        await platform.waitForModLoad(
          runId,
          scenario.id,
          "runtime",
          Math.min(MOD_LOAD_TIMEOUT_MS, remaining("verifying required BG3 mods")),
        );
        platform.writeOutput("PASS mods-loaded: Required BG3 mods are loaded in order");
      }
      throwIfAborted(signal);

      const commandCreatedAt = platform.now();
      const commandTimeoutMs = remaining("sending the scenario command");
      const command: Bg3TestCommand = {
        schemaVersion: BG3_TEST_PROTOCOL_VERSION,
        runId,
        scenarioId: scenario.id,
        ...wireTarget(scenario),
        createdAt: commandCreatedAt.toISOString(),
        expiresAt: new Date(expiresAtEpochMs).toISOString(),
        createdAtEpochMs: commandCreatedAt.getTime(),
        expiresAtEpochMs,
        timeoutMs: commandTimeoutMs,
      };
      await platform.writeCommand(command);
      commandWritten = true;
      const result = reportBg3Result(
        platform,
        scenario,
        await platform.readResult(runId, commandTimeoutMs),
        arm,
      );
      if (result === undefined) {
        entry.status = "error";
        entry.errorCode = "invalid-result";
        endReason = "invalid-result";
        break;
      }
      platform.writeOutput(`${result.status === "passed" ? "PASS" : "FAIL"} ${scenario.id}`);
      entry.status = result.status;
      if (result.error !== undefined) entry.errorCode = result.error.code;
      if (result.status !== "passed") {
        if (!continueAfterFail || !bg3ResultAllowsSessionToContinue(result)) {
          endReason = `scenario-${result.status}${result.error === undefined ? "" : `:${result.error.code}`}`;
          break;
        }
        platform.writeOutput(
          `CONTINUE ${scenario.id}: ${result.status} ended cleanly; the next position reloads the fixture`,
        );
      }
      previousRunId = runId;
      current = undefined;
    }
  } catch (error) {
    let code: string;
    if (error instanceof Bg3UnsafeStateError) {
      unsafe = true;
      code = "unsafe-state";
      platform.writeOutput(`ERROR unsafe-state: ${error.message}`);
    } else if (error instanceof Bg3TestInterruptedError) {
      interrupted = true;
      code = "interrupted";
      platform.writeOutput(`ERROR interrupted: ${error.message}`);
    } else if (error instanceof Bg3TestTimeoutError) {
      code = "timeout";
      platform.writeOutput(`ERROR timeout: ${error.message}`);
    } else if (error instanceof Bg3TestProtocolError) {
      code = "invalid-protocol";
      platform.writeOutput(`ERROR invalid-protocol: ${error.message}`);
    } else {
      code = "runtime";
      platform.writeOutput(`ERROR runtime: ${describeBg3TestError(error)}`);
    }
    endReason = code;
    if (current !== undefined && current.status === undefined) {
      if (commandWritten) {
        current.status = "error";
        current.errorCode = code;
      } else {
        // No command reached BG3, so the scenario never ran.
        delete current.runId;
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
      fixtureId: fixture.id,
      saveId: fixture.saveId,
      display,
      ...(launchRunId === undefined ? {} : { launchRunId }),
      startedAt: startedAt.toISOString(),
      completedAt: platform.now().toISOString(),
      endReason,
      runs: entries.map((entry, index) => ({
        position: index + 1,
        scenarioId: entry.scenario.id,
        status: entry.status ?? "not-run",
        ...(entry.status === undefined || entry.runId === undefined ? {} : { runId: entry.runId }),
        ...(entry.errorCode === undefined ? {} : { errorCode: entry.errorCode }),
      })),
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
    remaining: entries.filter((entry) => entry.status === undefined),
  };
}

/**
 * Runs `--scenarios a,b,c` or `--scenarios-file <path>`. Runtime scenarios that
 * share a fixture run in one BG3 launch and reload the fixture save in game
 * between scenarios. The first scenario that does not pass, or any crash, ends
 * the batch; every scenario that did not start is reported as NOT-RUN.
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
  try {
    const flags = parseSessionFlags(arguments_);
    explicitDisplay = flags.explicitDisplay;
    continueAfterFail = flags.continueAfterFail;
    relaunchAfterCrash = flags.relaunchAfterCrash;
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
    units = planBg3SessionUnits(scenarios, flags.maxSessionRuns);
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
    `PLAN ${units.reduce((count, unit) => count + unitEntries(unit).length, 0)} scenarios in ${launches} launches`,
  );

  let interrupted = false;
  let relaunches = 0;
  batch: for (const unit of units) {
    if (unit.kind === "single") {
      const outcome = await runSingle(unit.entry, explicitDisplay, platform, catalog, signal);
      interrupted ||= outcome.interrupted;
      // A single run had its own launch, so a failure there leaves nothing
      // behind for the next unit; a thrown finalization error or an
      // interruption still stops the batch.
      const fatal = outcome.interrupted || unit.entry.errorCode === "runtime";
      if (fatal || (outcome.stop && !continueAfterFail && !relaunchAfterCrash)) break;
      continue;
    }
    let pending: Entry[] = unit.entries;
    while (true) {
      const outcome = await runSession(
        pending, unit.fixture, sessionDisplay, platform, signal, continueAfterFail,
      );
      interrupted ||= outcome.interrupted;
      if (outcome.interrupted || outcome.unsafe) break batch;
      if (outcome.endReason === "completed") break;
      if (!relaunchAfterCrash) break batch;
      if (outcome.remaining.length === 0) break;
      if (relaunches >= MAX_RELAUNCHES) {
        platform.writeOutput(
          `ERROR relaunch-limit: ${MAX_RELAUNCHES} relaunches used; ${outcome.remaining.length} scenarios are not run`,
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
