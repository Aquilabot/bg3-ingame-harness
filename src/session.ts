import { Bg3TestTimeoutError, Bg3UnsafeStateError } from "./platform.js";
import type { Bg3SaveLoadCount } from "./network-log.js";
import {
  BG3_NEW_CAMPAIGN_SAVE_ID,
  BG3_TEST_PROTOCOL_VERSION,
  parseBg3AutosaveGuard,
  parseBg3SessionReloadAck,
  parseBg3SessionReloadError,
  parseBg3SessionReuseAnswer,
  parseBg3TestResult,
  validateBg3SessionTarget,
  type Bg3SessionReloadRequest,
  type Bg3SessionReuseAnswer,
  type Bg3TestArm,
  type Bg3TestCommand,
} from "./protocol.js";
import type { Bg3TestScenario } from "./scenario-catalog.js";

/**
 * Where every run of one session starts. A session is one BG3 launch, and all
 * its runs share this start and the mod list. Before each run after the first,
 * the game goes back to the start by itself: it reloads the fixture save, or it
 * leaves the discarded campaign for the main menu, where another one starts.
 */
export type Bg3SessionStart =
  | {
      kind: "fixture";
      mode: "runtime";
      savePolicy: "never";
      fixtureId: string;
      saveId: string;
      expectedLsvSha256: string;
    }
  | {
      kind: "new-campaign";
      mode: "character-creation";
      savePolicy: "discard-campaign";
      /** Names no save. BG3 never loads one in this session. */
      saveId: typeof BG3_NEW_CAMPAIGN_SAVE_ID;
    };

/** The start of a scenario that may share its launch, or undefined when it needs its own. */
export function bg3SessionStart(scenario: Bg3TestScenario): Bg3SessionStart | undefined {
  if (scenario.launch.kind === "runtime") {
    const { id, saveId, expectedLsvSha256 } = scenario.launch.fixture;
    return { kind: "fixture", mode: "runtime", savePolicy: "never", fixtureId: id, saveId, expectedLsvSha256 };
  }
  if (scenario.savePolicy !== "discard-campaign") return undefined;
  return {
    kind: "new-campaign",
    mode: "character-creation",
    savePolicy: "discard-campaign",
    saveId: BG3_NEW_CAMPAIGN_SAVE_ID,
  };
}

/** Save loads that the launch or one return to the session start adds: one of the fixture, none for a campaign. */
export function bg3SessionLoadStep(start: Bg3SessionStart): number {
  return start.kind === "fixture" ? 1 : 0;
}

/** Two scenarios may share a launch only when this key exists and is equal: same start, same mods, same order. */
export function bg3SessionKey(scenario: Bg3TestScenario): string | undefined {
  const start = bg3SessionStart(scenario);
  if (start === undefined) return undefined;
  return JSON.stringify([
    start,
    scenario.requiredMods.ordered.map((mod) => mod.uuid.toLowerCase()),
    scenario.requiredMods.present.map((mod) => mod.uuid.toLowerCase()).sort(),
  ]);
}

/** The run a session is about to leave. Its channel was already released. */
export interface Bg3SessionCursor {
  sessionId: string;
  launchRunId: string;
  runId: string;
  position: number;
  start: Bg3SessionStart;
  /** Save loads this launch has completed. A run on a reused world adds none, so it is not the position. */
  loads: number;
}

/**
 * Everything the next-run arm transaction touches. The node platform wires
 * these to the owned BG3 process, the save folder, the network logs, the run
 * lock and the harness channel; tests wire them to fakes.
 */
export interface Bg3SessionArmPorts {
  /** Same PID and start time as the launch, and no crash dump since it. */
  assertGameAlive(): Promise<void>;
  /** The owned BG3 is the only BG3 process. */
  assertOnlyOwnedGame(): Promise<void>;
  /** No save changed since the launch snapshot. */
  assertSavesUnchanged(): Promise<void>;
  /** The fixture folder holds one .lsv with the catalog SHA-256. */
  assertFixtureHash(): Promise<void>;
  /** Save loads recorded in the network logs this launch created. */
  countLoads(): Promise<Bg3SaveLoadCount>;
  /** Grows the run lock quarantine; never shrinks it and never changes its owner. */
  extendLock(quarantineUntilEpochMs: number): Promise<void>;
  /** Re-arms the compositor rule watchdog for the new deadline, same owner. */
  renewDisplay(arm: Bg3TestArm): Promise<void>;
  createChannel(runId: string): Promise<void>;
  writeCommand(command: Bg3TestCommand): Promise<void>;
  writeArm(arm: Bg3TestArm): Promise<void>;
  writeReloadRequest(request: Bg3SessionReloadRequest): Promise<void>;
  /** Removes arm.json only while it still names this run. */
  removeArm(runId: string): Promise<void>;
  removeChannel(runId: string): Promise<void>;
}

export function assertBg3SessionLoadsSettled(
  count: Bg3SaveLoadCount,
  { start, loads: expectedLoads }: Pick<Bg3SessionCursor, "start" | "loads">,
  phase: string,
): void {
  const { saveId } = start;
  if (count.unexpectedSaveId !== undefined) {
    throw new Bg3UnsafeStateError(
      `BG3 requested unexpected save ${count.unexpectedSaveId} ${phase}; only ${saveId} is allowed`,
    );
  }
  if (count.requests > expectedLoads) {
    throw new Bg3UnsafeStateError(
      `BG3 recorded ${count.requests} save load requests ${phase}; expected exactly ${expectedLoads} of ${saveId}`,
    );
  }
  if (
    count.requests !== expectedLoads ||
    count.completed !== expectedLoads ||
    (expectedLoads > 0 && !count.lastCompleted)
  ) {
    throw new Error(
      `BG3 recorded ${count.requests} save load requests and ${count.completed} completed loads ${phase}; expected exactly ${expectedLoads} of ${saveId}`,
    );
  }
}

/**
 * Arms the next run of a live session in place. Every check runs before any
 * write, and the reload request is written last: the in-game harness goes back
 * to the session start only after the new arm is in place. A campaign reads its
 * command in the main menu, so its command is written before its arm. A failure
 * after the channel exists removes what this call wrote, so the previous run
 * stays the final one.
 */
export async function armBg3SessionRunInPlace(
  arm: Bg3TestArm,
  cursor: Bg3SessionCursor,
  quarantineUntilEpochMs: number,
  requestedAtEpochMs: number,
  ports: Bg3SessionArmPorts,
  command?: Bg3TestCommand,
): Promise<void> {
  validateBg3SessionTarget(arm);
  const session = arm.session;
  if (
    session === undefined ||
    arm.mode !== cursor.start.mode ||
    arm.savePolicy !== cursor.start.savePolicy ||
    session.sessionId !== cursor.sessionId ||
    session.launchRunId !== cursor.launchRunId ||
    session.position !== cursor.position + 1 ||
    session.previousRunId !== cursor.runId ||
    arm.saveId !== cursor.start.saveId ||
    arm.runId === cursor.runId
  ) {
    throw new Error(`Refusing to arm ${arm.runId}: it does not continue session run ${cursor.runId}`);
  }
  if (
    !Number.isSafeInteger(requestedAtEpochMs) ||
    requestedAtEpochMs < arm.createdAtEpochMs ||
    requestedAtEpochMs >= arm.expiresAtEpochMs
  ) {
    throw new Error(`Refusing to arm ${arm.runId} outside its own window`);
  }
  if (cursor.start.kind === "new-campaign" ? command?.runId !== arm.runId : command !== undefined) {
    throw new Error(`Refusing to arm ${arm.runId}: only a campaign takes its own command together with its arm`);
  }

  await ports.assertGameAlive();
  await ports.assertOnlyOwnedGame();
  await ports.assertSavesUnchanged();
  if (cursor.start.kind === "fixture") await ports.assertFixtureHash();
  assertBg3SessionLoadsSettled(
    await ports.countLoads(),
    cursor,
    `before arming session position ${session.position}`,
  );
  await ports.extendLock(quarantineUntilEpochMs);
  await ports.renewDisplay(arm);

  await ports.createChannel(arm.runId);
  let armWritten = false;
  try {
    if (command !== undefined) await ports.writeCommand(command);
    await ports.writeArm(arm);
    armWritten = true;
    // Re-check right before the trigger: nothing may have loaded or changed
    // while the arm was being written.
    await ports.assertGameAlive();
    assertBg3SessionLoadsSettled(
      await ports.countLoads(),
      cursor,
      `before requesting session position ${session.position}`,
    );
    await ports.writeReloadRequest({
      schemaVersion: BG3_TEST_PROTOCOL_VERSION,
      runId: arm.runId,
      scenarioId: arm.scenarioId,
      sessionId: session.sessionId,
      previousRunId: cursor.runId,
      saveId: arm.saveId,
      requestedAtEpochMs,
    });
  } catch (error) {
    const rollbackErrors: unknown[] = [];
    if (armWritten) {
      try {
        await ports.removeArm(arm.runId);
      } catch (rollbackError) {
        rollbackErrors.push(rollbackError);
      }
    }
    try {
      await ports.removeChannel(arm.runId);
    } catch (rollbackError) {
      rollbackErrors.push(rollbackError);
    }
    if (rollbackErrors.length > 0) {
      throw new AggregateError(
        [error, ...rollbackErrors],
        `Arming session run ${arm.runId} failed and its partial arm could not be removed`,
      );
    }
    throw error;
  }
}

/**
 * Waits until the client of a finished campaign stopped writing. The server of a
 * discarded campaign does not wait for it before the result, and its last write
 * would bring back a channel that the runner is removing.
 */
export async function waitForBg3CampaignClient(options: {
  runId: string;
  timeoutMs: number;
  pollMs: number;
  now(): number;
  sleep(durationMs: number): Promise<void>;
  assertGameAlive(): Promise<void>;
  readArtifact(name: string): Promise<string | undefined>;
}): Promise<void> {
  const deadline = options.now() + options.timeoutMs;
  for (;;) {
    await options.assertGameAlive();
    // A client that failed wrote its error instead and ended there.
    for (const name of ["client-closed.json", "client-error.json"]) {
      if (await options.readArtifact(name) !== undefined) return;
    }
    if (options.now() >= deadline) {
      throw new Bg3TestTimeoutError(
        `The client of ${options.runId} did not close its finished campaign within ${options.timeoutMs} ms`,
      );
    }
    await options.sleep(options.pollMs);
  }
}

export interface Bg3SessionReloadWaitOptions {
  arm: Bg3TestArm;
  start: Bg3SessionStart;
  /** Save loads this launch completed before the request. */
  loads: number;
  timeoutMs: number;
  /** How long the previous run may take to acknowledge. */
  acknowledgementTimeoutMs: number;
  pollMs: number;
  now(): number;
  sleep(durationMs: number): Promise<void>;
  assertGameAlive(): Promise<void>;
  readArtifact(name: string): Promise<string | undefined>;
  countLoads(): Promise<Bg3SaveLoadCount>;
}

/**
 * Waits until the game went back to the session start for one run. The previous
 * run acknowledges the request first. A fixture then shows exactly one more load
 * request in the network logs, and that load reaches a running client. A
 * campaign loads nothing: the autosave guard in the channel of this run proves
 * that a new client Lua state read this arm with the autosaves closed. Any other
 * save, an extra load, a reported error or a premature result ends the wait.
 */
export async function waitForBg3SessionReload(
  options: Bg3SessionReloadWaitOptions,
): Promise<void> {
  const { arm, start } = options;
  const session = arm.session;
  if (session === undefined || session.previousRunId === undefined || session.position < 2) {
    throw new Error(`Run ${arm.runId} is not a reloaded session run`);
  }
  const expectedLoads = options.loads + bg3SessionLoadStep(start);
  const expected = {
    runId: arm.runId,
    scenarioId: arm.scenarioId,
    createdAtEpochMs: arm.createdAtEpochMs,
    expiresAtEpochMs: arm.expiresAtEpochMs,
  };
  const startedAt = options.now();
  const deadline = startedAt + options.timeoutMs;
  let acknowledged = false;
  do {
    await options.assertGameAlive();
    const reloadError = await options.readArtifact("reload-error.json");
    if (reloadError !== undefined) {
      const parsed = parseBg3SessionReloadError(reloadError, expected);
      throw new Error(
        `In-game ${start.kind === "fixture" ? "fixture reload" : "menu return"} failed for ${arm.runId}: ${parsed.error.code}: ${parsed.error.message}`,
      );
    }
    const result = await options.readArtifact("result.json");
    if (result !== undefined) {
      const parsed = parseBg3TestResult(result, expected);
      throw new Error(
        `BG3 finished ${arm.runId} before its reload was verified: ${parsed.error?.code ?? parsed.status}`,
      );
    }
    if (start.kind === "new-campaign") {
      const startupError = await options.readArtifact("startup-error.json");
      if (startupError !== undefined) {
        const parsed = parseBg3TestResult(startupError, expected);
        throw new Error(
          `The main menu failed for ${arm.runId}: ${parsed.error?.code ?? parsed.status}: ${parsed.error?.message ?? ""}`,
        );
      }
    }
    // Look for the arrival before reading the acknowledgement: the previous run
    // writes it before it leaves, so an arrival seen here implies it exists.
    const count = await options.countLoads();
    if (count.unexpectedSaveId !== undefined) {
      throw new Bg3UnsafeStateError(
        `BG3 requested unexpected save ${count.unexpectedSaveId} during the reload for ${arm.runId}`,
      );
    }
    if (count.requests > expectedLoads) {
      throw new Bg3UnsafeStateError(
        `BG3 recorded ${count.requests} save load requests during the reload for ${arm.runId}; expected ${expectedLoads}`,
      );
    }
    let arrived: boolean;
    if (start.kind === "fixture") {
      arrived = count.requests === expectedLoads && count.completed === expectedLoads && count.lastCompleted;
    } else {
      const guard = await options.readArtifact("autosave-guard.json");
      if (guard !== undefined) parseBg3AutosaveGuard(guard, expected);
      arrived = guard !== undefined;
    }
    if (!acknowledged) {
      const ack = await options.readArtifact("reload-requested.json");
      if (ack !== undefined) {
        parseBg3SessionReloadAck(ack, {
          ...expected,
          sessionId: session.sessionId,
          previousRunId: session.previousRunId,
          saveId: arm.saveId,
        });
        acknowledged = true;
      } else if (expectedLoads > 0 && count.requests === expectedLoads) {
        throw new Bg3UnsafeStateError(`BG3 loaded a save for ${arm.runId} before the reload was acknowledged`);
      } else if (arrived) {
        throw new Error(`BG3 reached the main menu for ${arm.runId} before the return was acknowledged`);
      } else if (options.now() - startedAt >= options.acknowledgementTimeoutMs) {
        throw new Bg3TestTimeoutError(
          `The in-game harness did not acknowledge the reload for ${arm.runId} within ${options.acknowledgementTimeoutMs} ms`,
        );
      }
    }
    if (acknowledged && arrived) return;
    await options.sleep(options.pollMs);
  } while (options.now() < deadline);
  throw new Bg3TestTimeoutError(
    `Timed out after ${options.timeoutMs} ms waiting for ${start.kind === "fixture" ? `the in-game reload of ${arm.saveId}` : "the main menu"} for ${arm.runId}`,
  );
}

export interface Bg3SessionReuseWaitOptions
  extends Omit<Bg3SessionReloadWaitOptions, "acknowledgementTimeoutMs"> {
  /** Scenarios that already ran on this load. The server counts them too. */
  scenariosSinceLoad: number;
  /** Asks the same previous run for the ordinary reload after its refusal. */
  requestReload(): Promise<void>;
}

/**
 * Waits for the answer to a world reuse. "reused" means that the same server Lua
 * state admitted this run in the world it had loaded. After "refused" the reload
 * was already requested, and the caller waits for it as for any other. A load of
 * any save in between is unsafe: nobody asked for one.
 */
export async function waitForBg3SessionReuse(
  options: Bg3SessionReuseWaitOptions,
): Promise<Bg3SessionReuseAnswer> {
  const { arm, start, loads } = options;
  const session = arm.session;
  if (
    session?.previousRunId === undefined ||
    session.position < 2 ||
    session.reuseWorld !== true ||
    start.kind !== "fixture"
  ) {
    throw new Error(`Run ${arm.runId} cannot go on in a loaded world`);
  }
  const expected = {
    runId: arm.runId,
    scenarioId: arm.scenarioId,
    createdAtEpochMs: arm.createdAtEpochMs,
    expiresAtEpochMs: arm.expiresAtEpochMs,
  };
  const deadline = options.now() + options.timeoutMs;
  for (;;) {
    await options.assertGameAlive();
    const reuseError = await options.readArtifact("reload-error.json");
    if (reuseError !== undefined) {
      const parsed = parseBg3SessionReloadError(reuseError, expected);
      throw new Error(`In-game world reuse failed for ${arm.runId}: ${parsed.error.code}: ${parsed.error.message}`);
    }
    const result = await options.readArtifact("result.json");
    if (result !== undefined) {
      const parsed = parseBg3TestResult(result, expected);
      throw new Error(
        `BG3 finished ${arm.runId} before its command was sent: ${parsed.error?.code ?? parsed.status}`,
      );
    }
    const raw = await options.readArtifact("reuse-answer.json");
    const answer = raw === undefined ? undefined : parseBg3SessionReuseAnswer(raw, {
      ...expected,
      sessionId: session.sessionId,
      previousRunId: session.previousRunId,
      saveId: arm.saveId,
      scenariosSinceLoad: options.scenariosSinceLoad,
    });
    // Counted after the answer was read, so no load before it goes unseen.
    assertBg3SessionLoadsSettled(await options.countLoads(), { start, loads }, `while ${arm.runId} reuses the world`);
    if (answer !== undefined) {
      if (answer.status === "refused") await options.requestReload();
      return answer;
    }
    if (options.now() >= deadline) {
      throw new Bg3TestTimeoutError(
        `The in-game harness did not answer the world reuse for ${arm.runId} within ${options.timeoutMs} ms`,
      );
    }
    await options.sleep(options.pollMs);
  }
}
