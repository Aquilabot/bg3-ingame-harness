import type {
  Bg3MenuReturnObservation,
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
  /**
   * Asks the finished discarded campaign of a menuReturnProbe arm to return to the main menu and to open the
   * creation screen of another one, and reports each stage as the game proves it. It never saves or closes BG3.
   */
  probeMenuReturn?(
    runId: string,
    scenarioId: string,
    timeoutMs: number,
    onStage: (observation: Bg3MenuReturnObservation) => void,
  ): Promise<void>;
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
   * Arms the next run of the live session launch and asks the released run to
   * go back to the session start: reload the exact fixture save, or leave its
   * discarded campaign for the main menu. Only a campaign takes its command
   * here, because the main menu reads it. Never launches.
   *
   * With scenariosSinceLoad it asks instead whether this run may go on in the
   * loaded world, where that many scenarios already ran; waitForSessionReuse
   * reads the answer.
   */
  armSessionRun?(arm: Bg3TestArm, command?: Bg3TestCommand, scenariosSinceLoad?: number): Promise<void>;
  /**
   * Waits for the answer to that question. After a refusal it already asked for
   * the reload, so waitForSessionReload follows.
   */
  waitForSessionReuse?(runId: string, timeoutMs: number): Promise<Bg3SessionReuse>;
  /** Waits until the exact fixture save was reloaded for this run, or the main menu read its arm. */
  waitForSessionReload?(runId: string, timeoutMs: number): Promise<void>;
  /** Writes the session summary under the work directory. */
  recordSession?(sessionId: string, record: Bg3SessionRecord): Promise<void>;
  writeOutput(line: string): void;
}

/** `restored` names what the game undid in the world before its last comparison. */
export type Bg3SessionReuse = ({ reused: true } | { reused: false; difference: string }) & { restored?: string };

export type Bg3SessionRunStatus = "passed" | "failed" | "error" | "not-run";

export interface Bg3SessionRecord {
  schemaVersion: 1;
  sessionId: string;
  /** Absent for a session of new campaigns. */
  fixtureId?: string;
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
    /** The run went on in the world that scenariosSinceLoad scenarios had already used. */
    reused?: true;
    scenariosSinceLoad?: number;
    /** What the game undid in that world before this run went on in it. */
    restored?: string;
    /** No verdict: it did not pass on a reused world, or its campaign never started. The scenario went again. */
    retried?: true;
  }[];
}
