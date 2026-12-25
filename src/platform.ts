import type {
  Bg3TestArm,
  Bg3TestCommand,
  Bg3TestMode,
} from "./protocol.js";

export interface LaunchedGame {
  pid: number;
  startTimeTicks: string;
}

export type Bg3TestDisplayMode = "headless" | "visible";

export class Bg3TestTimeoutError extends Error {
  override readonly name = "Bg3TestTimeoutError";
}

export class Bg3TestInterruptedError extends Error {
  override readonly name = "Bg3TestInterruptedError";
}

/**
 * BG3 or the save folder left the state a session relies on: another save was
 * requested, a load happened outside the protocol or a save changed. A batch
 * never continues or relaunches after it.
 */
export class Bg3UnsafeStateError extends Error {
  override readonly name = "Bg3UnsafeStateError";
}

export interface Bg3TestPlatform {
  now(): Date;
  runId(): string;
  armRun(arm: Bg3TestArm): Promise<void>;
  archiveRunArtifacts(runId: string): Promise<void>;
  writeCommand(command: Bg3TestCommand): Promise<void>;
  launchGame(
    saveId: string | undefined,
    runId: string,
    mode: Bg3TestMode,
    display?: Bg3TestDisplayMode,
  ): Promise<LaunchedGame>;
  waitForClientReady?(
    runId: string,
    scenarioId: string,
    timeoutMs: number,
  ): Promise<void>;
  waitForModLoad(
    runId: string,
    scenarioId: string,
    mode: Bg3TestMode,
    timeoutMs: number,
  ): Promise<void>;
  validateNewSave?(runId: string, timeoutMs: number): Promise<string>;
  waitForSaveLoaded(
    saveId: string,
    launchedAt: Date,
    timeoutMs: number,
  ): Promise<void>;
  readResult(runId: string, timeoutMs: number): Promise<string>;
  terminateGame(processIdentity: LaunchedGame): Promise<void>;
  cleanupRun(runId: string): Promise<void>;
  /**
   * Recovers an expired run lock and the shared state it left, then releases
   * the lock without arming or launching. Returns a one-line summary.
   */
  recoverSharedState?(): Promise<string>;
  /**
   * Session batching. Archives the channel of a finished session run that is
   * not the last one, then removes that channel and its arm while BG3 stays up.
   */
  releaseSessionRun?(runId: string): Promise<void>;
  /**
   * Arms the next run of the live session launch and asks the server state of
   * the released run to reload the exact fixture save in game. Never launches.
   */
  armSessionRun?(arm: Bg3TestArm): Promise<void>;
  /** Waits until the in-game reload for this run loaded the exact fixture save. */
  waitForSessionReload?(runId: string, timeoutMs: number): Promise<void>;
  /** Writes the session summary under the work directory. */
  recordSession?(sessionId: string, record: Bg3SessionRecord): Promise<void>;
  writeOutput(line: string): void;
}

export type Bg3SessionRunStatus = "passed" | "failed" | "error" | "not-run";

export interface Bg3SessionRecord {
  schemaVersion: 1;
  sessionId: string;
  fixtureId: string;
  saveId: string;
  display: Bg3TestDisplayMode;
  launchRunId?: string;
  startedAt: string;
  completedAt: string;
  endReason: string;
  runs: {
    position: number;
    scenarioId: string;
    status: Bg3SessionRunStatus;
    runId?: string;
    errorCode?: string;
  }[];
}
