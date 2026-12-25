import { Bg3TestTimeoutError, Bg3UnsafeStateError } from "./platform.js";
import type { Bg3SaveLoadCount } from "./network-log.js";
import {
  BG3_TEST_PROTOCOL_VERSION,
  parseBg3SessionReloadAck,
  parseBg3SessionReloadError,
  parseBg3TestResult,
  validateBg3SessionTarget,
  type Bg3SessionReloadRequest,
  type Bg3TestArm,
} from "./protocol.js";

/** The run a session is about to leave. Its channel was already released. */
export interface Bg3SessionCursor {
  sessionId: string;
  launchRunId: string;
  runId: string;
  position: number;
  saveId: string;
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
  writeArm(arm: Bg3TestArm): Promise<void>;
  writeReloadRequest(request: Bg3SessionReloadRequest): Promise<void>;
  /** Removes arm.json only while it still names this run. */
  removeArm(runId: string): Promise<void>;
  removeChannel(runId: string): Promise<void>;
}

export function assertBg3SessionLoadsSettled(
  count: Bg3SaveLoadCount,
  saveId: string,
  expectedLoads: number,
  phase: string,
): void {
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
    !count.lastCompleted
  ) {
    throw new Error(
      `BG3 recorded ${count.requests} save load requests and ${count.completed} completed loads ${phase}; expected exactly ${expectedLoads} of ${saveId}`,
    );
  }
}

/**
 * Arms the next run of a live session in place. Every check runs before any
 * write, and the reload request is written last: the in-game harness reloads
 * only after the new arm is in place. A failure after the channel exists
 * removes what this call wrote, so the previous run stays the final one.
 */
export async function armBg3SessionRunInPlace(
  arm: Bg3TestArm,
  cursor: Bg3SessionCursor,
  quarantineUntilEpochMs: number,
  requestedAtEpochMs: number,
  ports: Bg3SessionArmPorts,
): Promise<void> {
  validateBg3SessionTarget(arm);
  const session = arm.session;
  if (
    session === undefined ||
    arm.mode !== "runtime" ||
    arm.savePolicy !== "never" ||
    session.sessionId !== cursor.sessionId ||
    session.launchRunId !== cursor.launchRunId ||
    session.position !== cursor.position + 1 ||
    session.previousRunId !== cursor.runId ||
    arm.saveId !== cursor.saveId ||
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

  await ports.assertGameAlive();
  await ports.assertOnlyOwnedGame();
  await ports.assertSavesUnchanged();
  await ports.assertFixtureHash();
  assertBg3SessionLoadsSettled(
    await ports.countLoads(),
    cursor.saveId,
    cursor.position,
    `before arming session position ${session.position}`,
  );
  await ports.extendLock(quarantineUntilEpochMs);
  await ports.renewDisplay(arm);

  await ports.createChannel(arm.runId);
  let armWritten = false;
  try {
    await ports.writeArm(arm);
    armWritten = true;
    // Re-check right before the trigger: nothing may have loaded or changed
    // while the arm was being written.
    await ports.assertGameAlive();
    assertBg3SessionLoadsSettled(
      await ports.countLoads(),
      cursor.saveId,
      cursor.position,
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

export interface Bg3SessionReloadWaitOptions {
  arm: Bg3TestArm;
  timeoutMs: number;
  /** How long the previous run's server state may take to acknowledge. */
  acknowledgementTimeoutMs: number;
  pollMs: number;
  now(): number;
  sleep(durationMs: number): Promise<void>;
  assertGameAlive(): Promise<void>;
  readArtifact(name: string): Promise<string | undefined>;
  countLoads(): Promise<Bg3SaveLoadCount>;
}

/**
 * Waits for the in-game reload of one session run: the previous server state
 * acknowledges the request, then the network logs show exactly one more load
 * request, for the fixture, and that load reaches a running client. Any other
 * save, an extra load, a reload error or a premature result ends the wait.
 */
export async function waitForBg3SessionReload(
  options: Bg3SessionReloadWaitOptions,
): Promise<void> {
  const { arm } = options;
  const session = arm.session;
  if (session === undefined || session.previousRunId === undefined || session.position < 2) {
    throw new Error(`Run ${arm.runId} is not a reloaded session run`);
  }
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
        `In-game fixture reload failed for ${arm.runId}: ${parsed.error.code}: ${parsed.error.message}`,
      );
    }
    const result = await options.readArtifact("result.json");
    if (result !== undefined) {
      const parsed = parseBg3TestResult(result, expected);
      throw new Error(
        `BG3 finished ${arm.runId} before its reload was verified: ${parsed.error?.code ?? parsed.status}`,
      );
    }
    // Count before reading the acknowledgement: the server writes it before it
    // calls the reload, so a load seen here implies the acknowledgement exists.
    const count = await options.countLoads();
    if (count.unexpectedSaveId !== undefined) {
      throw new Bg3UnsafeStateError(
        `BG3 requested unexpected save ${count.unexpectedSaveId} during the reload for ${arm.runId}`,
      );
    }
    if (count.requests > session.position) {
      throw new Bg3UnsafeStateError(
        `BG3 recorded ${count.requests} save load requests during the reload for ${arm.runId}; expected ${session.position}`,
      );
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
      } else if (count.requests === session.position) {
        throw new Bg3UnsafeStateError(`BG3 loaded a save for ${arm.runId} before the reload was acknowledged`);
      } else if (options.now() - startedAt >= options.acknowledgementTimeoutMs) {
        throw new Bg3TestTimeoutError(
          `The in-game harness did not acknowledge the reload for ${arm.runId} within ${options.acknowledgementTimeoutMs} ms`,
        );
      }
    }
    if (
      acknowledged &&
      count.requests === session.position &&
      count.completed === session.position &&
      count.lastCompleted
    ) {
      return;
    }
    await options.sleep(options.pollMs);
  } while (options.now() < deadline);
  throw new Bg3TestTimeoutError(
    `Timed out after ${options.timeoutMs} ms waiting for the in-game reload of ${arm.saveId} for ${arm.runId}`,
  );
}
