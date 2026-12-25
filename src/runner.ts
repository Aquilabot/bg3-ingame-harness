import {
  Bg3TestInterruptedError,
  Bg3TestTimeoutError,
  type Bg3TestPlatform,
  type Bg3TestDisplayMode,
} from "./platform.js";
import {
  BG3_TEST_PROTOCOL_VERSION,
  Bg3TestProtocolError,
  parseBg3TestResult,
  type Bg3TestArm,
  type Bg3TestCommand,
  type Bg3TestResult,
} from "./protocol.js";
import {
  BG3_CAMPAIGN_CLIENT_NOT_READY,
  BG3_CAMPAIGN_CLIENT_READY_TIMEOUT_MS,
  bg3CampaignCrashCode,
  bg3CampaignNeverStarted,
} from "./campaign-start.js";
import { describeBg3TestError } from "./errors.js";
import { isBg3SessionBatchRequest, runBg3TestSessions } from "./session-runner.js";
import {
  isBg3CreationSavePolicy,
  scenarioMode,
  scenarioSaveId,
  type Bg3TestScenario,
  type Bg3TestScenarioCatalog,
} from "./scenario-catalog.js";
import { launchRunTimeoutMs } from "./runtime-budget.js";

const modLoadTimeoutMs = 120_000;
const saveArtifactValidationTimeoutMs = 5_000;
// Unload and main menu took about 15 s together when they were measured, and a creation screen about 25 s.
const menuReturnTimeoutMs = 180_000;

export function bg3DisplayFromArguments(arguments_: readonly string[], defaultDisplay: Bg3TestDisplayMode = "headless"): Bg3TestDisplayMode {
  const flags = arguments_.filter((argument) => argument === "--display" || argument.startsWith("--display="));
  if (flags.length === 0) return defaultDisplay;
  if (flags.length !== 1 || flags[0] !== "--display") {
    throw new Error("Use --display headless or --display visible exactly once");
  }
  const value = arguments_[arguments_.indexOf("--display") + 1];
  if (value !== "headless" && value !== "visible") {
    throw new Error(`Invalid BG3 display mode: ${value ?? "<missing>"}`);
  }
  return value;
}

function switchFromArguments(arguments_: readonly string[], name: string): boolean {
  const flags = arguments_.filter((argument) => argument === name || argument.startsWith(`${name}=`));
  if (flags.length > 1 || (flags.length === 1 && flags[0] !== name)) {
    throw new Error(`Use ${name} at most once and without a value`);
  }
  return flags.length === 1;
}

/** Optional behaviour of a new campaign. A loaded save has no intro, and only a discarded campaign may be left. */
function creationSwitches(
  arguments_: readonly string[],
  scenario: Bg3TestScenario,
): Pick<Bg3TestArm, "fastIntro" | "menuReturnProbe"> {
  const fastIntro = switchFromArguments(arguments_, "--fast-intro");
  const menuReturnProbe = switchFromArguments(arguments_, "--probe-menu-return");
  if (fastIntro && scenario.launch.kind !== "character-creation") {
    throw new Error("--fast-intro needs a character-creation scenario");
  }
  if (menuReturnProbe && scenario.savePolicy !== "discard-campaign") {
    throw new Error("--probe-menu-return needs a character-creation scenario that discards its campaign");
  }
  return { ...(fastIntro ? { fastIntro } : {}), ...(menuReturnProbe ? { menuReturnProbe } : {}) };
}

/** Prints each proven stage. A stage that is not reached fails the probe; a dead or unsafe BG3 still throws. */
async function runMenuReturnProbe(
  platform: Bg3TestPlatform,
  arm: Bg3TestArm,
): Promise<boolean> {
  if (platform.probeMenuReturn === undefined) throw new Error("BG3 platform cannot probe the menu return");
  const requestedAt = platform.now().getTime();
  try {
    await platform.probeMenuReturn(
      arm.runId,
      arm.scenarioId,
      Math.min(menuReturnTimeoutMs, arm.expiresAtEpochMs - requestedAt),
      ({ stage, details }) => platform.writeOutput(
        `PASS menu-return-${stage}: ${platform.now().getTime() - requestedAt} ms ${JSON.stringify(details)}`,
      ),
    );
    return true;
  } catch (error) {
    if (!(error instanceof Bg3TestTimeoutError) && !(error instanceof Bg3TestProtocolError)) throw error;
    platform.writeOutput(`FAIL menu-return: ${error.message}`);
    return false;
  }
}

export function interruptionMessage(signal: AbortSignal): string {
  return typeof signal.reason === "string" && signal.reason !== ""
    ? `BG3 test interrupted by ${signal.reason}`
    : "BG3 test interrupted";
}

function throwIfAborted(signal: AbortSignal | undefined): void {
  if (signal?.aborted === true) {
    throw new Bg3TestInterruptedError(interruptionMessage(signal));
  }
}

export function assertionDetails(assertion: {
  expected?: string;
  actual?: string;
}): string {
  const values = [
    assertion.expected === undefined
      ? undefined
      : `expected ${JSON.stringify(assertion.expected)}`,
    assertion.actual === undefined
      ? undefined
      : `actual ${JSON.stringify(assertion.actual)}`,
  ].filter((value): value is string => value !== undefined);
  return values.length === 0 ? "" : ` (${values.join(", ")})`;
}

/**
 * Parses a result, prints its assertion, error and time lines, and returns it.
 * Returns undefined after printing why the result cannot be accepted.
 */
export function reportBg3Result(
  platform: Pick<Bg3TestPlatform, "writeOutput">,
  scenario: Bg3TestScenario,
  raw: string,
  arm: Pick<Bg3TestArm, "runId" | "createdAtEpochMs" | "expiresAtEpochMs">,
): Bg3TestResult | undefined {
  let result: Bg3TestResult;
  try {
    result = parseBg3TestResult(raw, {
      runId: arm.runId,
      scenarioId: scenario.id,
      createdAtEpochMs: arm.createdAtEpochMs,
      expiresAtEpochMs: arm.expiresAtEpochMs,
    });
  } catch (error) {
    if (error instanceof Bg3TestProtocolError) {
      platform.writeOutput(`ERROR invalid-result: ${error.message}`);
      return undefined;
    }
    throw error;
  }

  if (result.status === "passed") {
    const assertionIds = new Set(
      result.assertions.map((assertion) => assertion.id),
    );
    const missingAssertionIds = scenario.requiredAssertionIds.filter(
      (assertionId) => !assertionIds.has(assertionId),
    );
    if (missingAssertionIds.length > 0) {
      platform.writeOutput(
        `ERROR invalid-result: Passing result is missing required assertions: ${missingAssertionIds.join(", ")}`,
      );
      return undefined;
    }
  }

  for (const assertion of result.assertions) {
    platform.writeOutput(
      `${assertion.passed ? "PASS" : "FAIL"} ${assertion.id}: ${assertion.message}${assertionDetails(assertion)}`,
    );
  }
  if (result.error !== undefined) {
    platform.writeOutput(`ERROR ${result.error.code}: ${result.error.message}`);
  }
  platform.writeOutput(
    `TIME ${scenario.id}: ${result.durationMs ?? result.completedAtEpochMs - result.startedAtEpochMs} ms`,
  );
  return result;
}

function scenarioFromArguments(
  arguments_: readonly string[],
  catalog: Bg3TestScenarioCatalog,
): Bg3TestScenario {
  const scenarioIndex = arguments_.indexOf("--scenario");
  const scenarioId =
    scenarioIndex >= 0 ? arguments_[scenarioIndex + 1] : undefined;
  const scenario = scenarioId === undefined
    ? undefined
    : catalog.get(scenarioId);
  if (scenario === undefined) {
    throw new Error(`Unknown BG3 test scenario: ${scenarioId ?? "<missing>"}`);
  }
  return scenario;
}

export function wireTarget(scenario: Bg3TestScenario) {
  if (scenario.launch.kind === "runtime") {
    if (scenario.savePolicy !== "never") {
      throw new Error(`Runtime scenario ${scenario.id} has an unsafe save policy`);
    }
    return {
      mode: "runtime" as const,
      saveId: scenario.launch.fixture.saveId,
      savePolicy: scenario.savePolicy,
      requiredAssertionIds: scenario.requiredAssertionIds,
    };
  }
  if (!isBg3CreationSavePolicy(scenario.savePolicy)) {
    throw new Error(
      `Character-creation scenario ${scenario.id} has an unsafe save policy`,
    );
  }
  return {
    mode: "character-creation" as const,
    saveId: "__new_campaign__" as const,
    savePolicy: scenario.savePolicy,
    requiredAssertionIds: scenario.requiredAssertionIds,
    creationPlan: scenario.launch.creationPlan,
  };
}

/** The run's own finalization failed, so BG3, the saves or the shared state may not be restored. */
export class Bg3FinalizationError extends AggregateError {
  override readonly name = "Bg3FinalizationError";
}

function throwFinalizationErrors(
  primaryError: unknown,
  finalizationErrors: readonly unknown[],
): void {
  if (primaryError !== undefined && finalizationErrors.length > 0) {
    throw new Bg3FinalizationError(
      [primaryError, ...finalizationErrors],
      "BG3 test failed and run finalization also failed",
    );
  }
  if (primaryError !== undefined) throw primaryError;
  if (finalizationErrors.length === 1) {
    const [error] = finalizationErrors;
    throw new Bg3FinalizationError(
      finalizationErrors,
      `BG3 run finalization failed: ${error instanceof Error ? error.message : String(error)}`,
    );
  }
  if (finalizationErrors.length > 1) {
    throw new Bg3FinalizationError(
      finalizationErrors,
      "Multiple BG3 run finalization operations failed",
    );
  }
}

async function recoverBg3SharedState(
  arguments_: readonly string[],
  platform: Bg3TestPlatform,
  signal?: AbortSignal,
): Promise<number> {
  if (arguments_.length !== 1) {
    platform.writeOutput("ERROR invalid-arguments: --recover takes no other arguments");
    return 2;
  }
  if (signal?.aborted === true) {
    platform.writeOutput(`ERROR interrupted: ${interruptionMessage(signal)}`);
    return 130;
  }
  if (platform.recoverSharedState === undefined) {
    platform.writeOutput("ERROR recover-failed: BG3 platform cannot recover shared state");
    return 1;
  }
  try {
    platform.writeOutput(`PASS recover: ${await platform.recoverSharedState()}`);
    return 0;
  } catch (error) {
    platform.writeOutput(`ERROR recover-failed: ${describeBg3TestError(error)}`);
    return 1;
  }
}

export async function runBg3Test(
  arguments_: readonly string[],
  platform: Bg3TestPlatform,
  catalog: Bg3TestScenarioCatalog,
  signal?: AbortSignal,
  /** Told the error code when the campaign never started, so the exit code 1 is no verdict of the scenario. */
  onNeverStarted?: (errorCode: string) => void,
): Promise<number> {
  // Recovery only: no scenario, no arm, no launch.
  if (arguments_.includes("--recover")) {
    return recoverBg3SharedState(arguments_, platform, signal);
  }
  if (isBg3SessionBatchRequest(arguments_)) {
    return runBg3TestSessions(arguments_, platform, catalog, signal);
  }
  let scenario: Bg3TestScenario;
  try {
    scenario = scenarioFromArguments(arguments_, catalog);
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    platform.writeOutput(`ERROR unknown-scenario: ${message}`);
    return 2;
  }

  const saveIndex = arguments_.indexOf("--save");
  let display: Bg3TestDisplayMode;
  try {
    const needsPointer = scenario.pointer !== undefined;
    display = bg3DisplayFromArguments(arguments_, needsPointer ? "visible" : "headless");
    if (needsPointer && display !== "visible") throw new Error("Native pointer scenarios require --display visible");
  } catch (error) {
    platform.writeOutput(`ERROR invalid-display: ${error instanceof Error ? error.message : String(error)}`);
    return 2;
  }
  let switches: ReturnType<typeof creationSwitches>;
  try {
    switches = creationSwitches(arguments_, scenario);
  } catch (error) {
    platform.writeOutput(`ERROR invalid-arguments: ${error instanceof Error ? error.message : String(error)}`);
    return 2;
  }
  const catalogSaveId = scenarioSaveId(scenario);
  const requestedSaveId = saveIndex >= 0
    ? arguments_[saveIndex + 1]
    : catalogSaveId;
  const saveAllowed = scenario.launch.kind === "runtime"
    ? requestedSaveId === catalogSaveId
    : saveIndex < 0 && requestedSaveId === catalogSaveId;
  if (requestedSaveId === undefined || !saveAllowed) {
    platform.writeOutput(
      `ERROR save-not-allowed: Save is not allowed for automated tests: ${requestedSaveId ?? "<missing>"}`,
    );
    return 2;
  }
  if (signal?.aborted === true) {
    platform.writeOutput(`ERROR interrupted: ${interruptionMessage(signal)}`);
    return 130;
  }

  const runId = platform.runId();
  const launchRequestedAt = platform.now();
  const timeoutMs = launchRunTimeoutMs(scenario);
  const armExpiresAtEpochMs = launchRequestedAt.getTime() + timeoutMs;
  const arm: Bg3TestArm = {
    schemaVersion: BG3_TEST_PROTOCOL_VERSION,
    runId,
    scenarioId: scenario.id,
    ...wireTarget(scenario),
    createdAt: launchRequestedAt.toISOString(),
    expiresAt: new Date(armExpiresAtEpochMs).toISOString(),
    createdAtEpochMs: launchRequestedAt.getTime(),
    expiresAtEpochMs: armExpiresAtEpochMs,
    timeoutMs,
    ...switches,
  };

  let launchedGame: Awaited<ReturnType<Bg3TestPlatform["launchGame"]>> | undefined;
  let armed = false;
  let shouldArchive = false;
  let exitCode: number | undefined;
  let primaryError: unknown;

  const execute = async (): Promise<number> => {
    let resultTimeoutMs = 0;
    await platform.cleanupRun(runId);
    await platform.armRun(arm);
    armed = true;
    throwIfAborted(signal);

    if (scenario.launch.kind === "character-creation") {
      const commandCreatedAt = platform.now();
      const commandTimeoutMs = armExpiresAtEpochMs - commandCreatedAt.getTime();
      if (commandTimeoutMs <= 0) {
        throw new Bg3TestTimeoutError(
          `Timed out after ${timeoutMs} ms before sending the scenario command`,
        );
      }
      const command: Bg3TestCommand = {
        schemaVersion: BG3_TEST_PROTOCOL_VERSION,
        runId,
        scenarioId: scenario.id,
        ...wireTarget(scenario),
        createdAt: commandCreatedAt.toISOString(),
        expiresAt: new Date(armExpiresAtEpochMs).toISOString(),
        createdAtEpochMs: commandCreatedAt.getTime(),
        expiresAtEpochMs: armExpiresAtEpochMs,
        timeoutMs: commandTimeoutMs,
      };
      await platform.writeCommand(command);
      throwIfAborted(signal);
      launchedGame = await platform.launchGame(
        undefined,
        runId,
        scenarioMode(scenario),
        display,
      );
    } else {
      launchedGame = await platform.launchGame(
        requestedSaveId,
        runId,
        scenarioMode(scenario),
        display,
      );
    }

    throwIfAborted(signal);
    const modLoadRemainingMs = armExpiresAtEpochMs - platform.now().getTime();
    if (modLoadRemainingMs <= 0) {
      throw new Bg3TestTimeoutError(
        `Timed out after ${timeoutMs} ms before verifying required BG3 mods`,
      );
    }
    try {
      await platform.waitForModLoad(
        runId,
        scenario.id,
        scenarioMode(scenario),
        Math.min(modLoadTimeoutMs, modLoadRemainingMs),
      );
    } catch (error) {
      if (error instanceof Bg3TestProtocolError) {
        shouldArchive = true;
        platform.writeOutput(`ERROR invalid-mod-load: ${error.message}`);
        return 1;
      }
      throw error;
    }
    platform.writeOutput("PASS mods-loaded: Required BG3 mods are loaded in order");
    throwIfAborted(signal);

    if (scenario.launch.kind === "character-creation") {
      const readyTimeoutMs = armExpiresAtEpochMs - platform.now().getTime();
      if (readyTimeoutMs <= 0) {
        throw new Bg3TestTimeoutError(
          `Timed out after ${timeoutMs} ms before the character-creation client became ready`,
        );
      }
      if (platform.waitForClientReady === undefined) {
        throw new Error(
          "BG3 platform cannot observe character-creation client readiness",
        );
      }
      try {
        await platform.waitForClientReady(
          runId,
          scenario.id,
          Math.min(BG3_CAMPAIGN_CLIENT_READY_TIMEOUT_MS, readyTimeoutMs),
        );
      } catch (error) {
        if (error instanceof Bg3TestTimeoutError) onNeverStarted?.(BG3_CAMPAIGN_CLIENT_NOT_READY);
        throw error;
      }
      resultTimeoutMs = armExpiresAtEpochMs - platform.now().getTime();
      if (resultTimeoutMs <= 0) {
        throw new Bg3TestTimeoutError(
          `Timed out after ${timeoutMs} ms before reading the scenario result`,
        );
      }
    } else {
      const loadStartedAt = platform.now();
      const loadTimeoutMs = armExpiresAtEpochMs - loadStartedAt.getTime();
      if (loadTimeoutMs <= 0) {
        throw new Bg3TestTimeoutError(
          `Timed out after ${timeoutMs} ms before verifying the loaded save`,
        );
      }
      await platform.waitForSaveLoaded(
        requestedSaveId,
        launchRequestedAt,
        loadTimeoutMs,
      );
      throwIfAborted(signal);
      const commandCreatedAt = platform.now();
      const commandTimeoutMs = armExpiresAtEpochMs - commandCreatedAt.getTime();
      if (commandTimeoutMs <= 0) {
        throw new Bg3TestTimeoutError(
          `Timed out after ${timeoutMs} ms before sending the scenario command`,
        );
      }
      const command: Bg3TestCommand = {
        schemaVersion: BG3_TEST_PROTOCOL_VERSION,
        runId,
        scenarioId: scenario.id,
        ...wireTarget(scenario),
        createdAt: commandCreatedAt.toISOString(),
        expiresAt: new Date(armExpiresAtEpochMs).toISOString(),
        createdAtEpochMs: commandCreatedAt.getTime(),
        expiresAtEpochMs: armExpiresAtEpochMs,
        timeoutMs: commandTimeoutMs,
      };
      await platform.writeCommand(command);
      resultTimeoutMs = commandTimeoutMs;
    }

    let rawResult: string;
    try {
      rawResult = await platform.readResult(runId, resultTimeoutMs);
    } catch (error) {
      if (error instanceof Bg3TestProtocolError) {
        shouldArchive = true;
        platform.writeOutput(`ERROR invalid-result: ${error.message}`);
        return 1;
      }
      const crashCode = scenario.launch.kind === "character-creation" ? bg3CampaignCrashCode(error) : undefined;
      if (crashCode !== undefined) {
        shouldArchive = true;
        platform.writeOutput(`NOT-STARTED ${scenario.id}: ${crashCode}; the scenario was not judged: ${describeBg3TestError(error)}`);
        onNeverStarted?.(crashCode);
        return 1;
      }
      throw error;
    }
    const result = reportBg3Result(platform, scenario, rawResult, arm);
    shouldArchive = true;
    if (result === undefined) return 1;
    if (
      scenario.launch.kind === "character-creation" &&
      scenario.savePolicy === "create-test-fixture" &&
      result.status === "passed"
    ) {
      if (platform.validateNewSave === undefined) {
        throw new Error("BG3 platform cannot validate a newly created save");
      }
      const saveTimeoutMs = Math.max(
        saveArtifactValidationTimeoutMs,
        armExpiresAtEpochMs - platform.now().getTime(),
      );
      const newSaveId = await platform.validateNewSave(runId, saveTimeoutMs);
      platform.writeOutput(`SAVE ${newSaveId}`);
    }
    if (scenario.launch.kind === "character-creation" && bg3CampaignNeverStarted(result.error?.code)) {
      platform.writeOutput(`NOT-STARTED ${scenario.id}: ${result.error?.code}; the scenario was not judged`);
      onNeverStarted?.(result.error?.code as string);
      return 1;
    }
    platform.writeOutput(
      `${result.status === "passed" ? "PASS" : "FAIL"} ${scenario.id}`,
    );
    if (arm.menuReturnProbe === true && !(await runMenuReturnProbe(platform, arm))) return 1;
    return result.status === "passed" ? 0 : 1;
  };

  try {
    exitCode = await execute();
  } catch (error) {
    if (armed) shouldArchive = true;
    if (error instanceof Bg3TestInterruptedError) {
      platform.writeOutput(`ERROR interrupted: ${error.message}`);
      exitCode = 130;
    } else if (error instanceof Bg3TestTimeoutError) {
      platform.writeOutput(`ERROR timeout: ${error.message}`);
      exitCode = 1;
    } else {
      primaryError = error;
    }
  }

  const finalizationErrors: unknown[] = [];
  if (launchedGame !== undefined) {
    try {
      await platform.terminateGame(launchedGame);
    } catch (error) {
      shouldArchive = armed;
      finalizationErrors.push(error);
    }
  }
  if (armed && shouldArchive) {
    try {
      await platform.archiveRunArtifacts(runId);
    } catch (error) {
      finalizationErrors.push(error);
    }
  }
  try {
    await platform.cleanupRun(runId);
  } catch (error) {
    finalizationErrors.push(error);
  }

  throwFinalizationErrors(primaryError, finalizationErrors);
  if (exitCode === undefined) {
    throw new Error("BG3 test finished without an exit code");
  }
  return exitCode;
}
