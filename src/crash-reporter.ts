import { readFile, readdir } from "node:fs/promises";
import type { LaunchedGame } from "./platform.js";
import { environmentHasAppId, type Bg3ProcessIdentityReader } from "./process-identity.js";

const MAX_ANCESTRY_DEPTH = 64;
const CRASH_REPORTER_TERMINATE_TIMEOUT_MS = 5_000;
const CRASH_REPORTER_KILL_TIMEOUT_MS = 5_000;

const procReader: Bg3ProcessIdentityReader = {
  readText: (file) => readFile(file, "utf8"),
  listDirectory: (directory) => readdir(directory),
};

/** Script Extender starts CrashReporter after a crash. BG3 starts dxdiag at every launch to describe the machine. */
export type Bg3LaunchHelper = "crashreporter.exe" | "dxdiag.exe";

export interface Bg3CrashReporterTerminationOptions {
  /** The helpers to close, CrashReporter alone by default. */
  helpers?: readonly Bg3LaunchHelper[];
  /** The `reaper SteamLaunch AppId=1086940` recorded while the owned BG3 was alive. */
  reaper: LaunchedGame;
  /** The BG3 process this run launched and whose crash was detected. */
  game: LaunchedGame;
  waitUntil(predicate: () => Promise<boolean>, timeoutMs: number): Promise<boolean>;
  reader?: Bg3ProcessIdentityReader;
  signal?(pid: number, signal: NodeJS.Signals): void;
}

interface ProcessStat {
  state: string;
  parentPid: number;
  startTimeTicks: string;
}

function disappeared(error: unknown): boolean {
  return error instanceof Error && "code" in error
    && ["EACCES", "ENOENT", "EPERM", "ESRCH"].includes(String(error.code));
}

async function readStat(pid: number, reader: Bg3ProcessIdentityReader): Promise<ProcessStat | undefined> {
  try {
    const stat = await reader.readText(`/proc/${pid}/stat`);
    const commandEnd = stat.lastIndexOf(")");
    if (commandEnd < 0 || !stat.startsWith(`${pid} (`)) return undefined;
    const fields = stat.slice(commandEnd + 1).trim().split(/\s+/);
    const state = fields[0], parent = fields[1], startTimeTicks = fields[19];
    if (state === undefined || !/^[A-Za-z]$/.test(state) || parent === undefined || !/^[0-9]+$/.test(parent)
      || startTimeTicks === undefined || !/^[0-9]+$/.test(startTimeTicks)) return undefined;
    return { state, parentPid: Number(parent), startTimeTicks };
  } catch (error) {
    if (disappeared(error)) return undefined;
    throw error;
  }
}

async function readArguments(pid: number, reader: Bg3ProcessIdentityReader): Promise<string[] | undefined> {
  try {
    return (await reader.readText(`/proc/${pid}/cmdline`)).split("\0").filter((value) => value !== "");
  } catch (error) {
    if (disappeared(error)) return undefined;
    throw error;
  }
}

function executableName(value: string | undefined): string {
  return value?.split(/[\\/]/).at(-1) ?? "";
}

function isLaunchReaper(arguments_: readonly string[]): boolean {
  return executableName(arguments_[0]) === "reaper"
    && arguments_[1] === "SteamLaunch"
    && arguments_.includes("AppId=1086940");
}

function isHelper(arguments_: readonly string[], helpers: readonly Bg3LaunchHelper[]): boolean {
  // Wine pads the command line of some processes with spaces.
  const name = executableName(arguments_[0]).trim().toLowerCase();
  return helpers.some((helper) => helper === name);
}

function startedNoLaterThan(left: string, right: string): boolean {
  return BigInt(left) <= BigInt(right);
}

/**
 * Finds the Steam reaper above the owned BG3 process. Read it while BG3 is alive:
 * after a crash the chain from BG3 is gone and nothing else proves ownership.
 */
export async function findBg3LaunchReaper(
  game: LaunchedGame,
  reader: Bg3ProcessIdentityReader = procReader,
): Promise<LaunchedGame | undefined> {
  let child = await readStat(game.pid, reader);
  if (child?.startTimeTicks !== game.startTimeTicks) return undefined;
  for (let depth = 0; depth < MAX_ANCESTRY_DEPTH && child.parentPid > 1; depth += 1) {
    const pid = child.parentPid;
    const parent = await readStat(pid, reader);
    // A parent starts before its child. Anything else is a reused PID.
    if (parent === undefined || !startedNoLaterThan(parent.startTimeTicks, child.startTimeTicks)) return undefined;
    const arguments_ = await readArguments(pid, reader);
    if (arguments_ !== undefined && isLaunchReaper(arguments_)) {
      const confirmed = await readStat(pid, reader);
      return confirmed?.startTimeTicks === parent.startTimeTicks ? { pid, startTimeTicks: parent.startTimeTicks } : undefined;
    }
    child = parent;
  }
  return undefined;
}

async function descendsFrom(
  stat: ProcessStat,
  ancestor: LaunchedGame,
  reader: Bg3ProcessIdentityReader,
): Promise<boolean> {
  let child = stat;
  for (let depth = 0; depth < MAX_ANCESTRY_DEPTH && child.parentPid > 1; depth += 1) {
    const parent = await readStat(child.parentPid, reader);
    if (parent === undefined || !startedNoLaterThan(parent.startTimeTicks, child.startTimeTicks)) return false;
    if (child.parentPid === ancestor.pid) return parent.startTimeTicks === ancestor.startTimeTicks;
    child = parent;
  }
  return false;
}

async function ownedCrashReporter(
  pid: number,
  options: Bg3CrashReporterTerminationOptions,
  reader: Bg3ProcessIdentityReader,
): Promise<LaunchedGame | undefined> {
  const arguments_ = await readArguments(pid, reader);
  if (arguments_ === undefined || !isHelper(arguments_, options.helpers ?? ["crashreporter.exe"])) return undefined;
  const stat = await readStat(pid, reader);
  if (stat === undefined || !startedNoLaterThan(options.game.startTimeTicks, stat.startTimeTicks)) return undefined;
  try {
    if (!environmentHasAppId(await reader.readText(`/proc/${pid}/environ`))) return undefined;
  } catch (error) {
    if (disappeared(error)) return undefined;
    throw error;
  }
  if (!await descendsFrom(stat, options.reaper, reader)) return undefined;
  const confirmed = await readStat(pid, reader);
  return confirmed?.startTimeTicks === stat.startTimeTicks ? { pid, startTimeTicks: stat.startTimeTicks } : undefined;
}

/** Lists the helper processes that provably belong to this launch. */
export async function findOwnedBg3CrashReporters(
  options: Bg3CrashReporterTerminationOptions,
): Promise<LaunchedGame[]> {
  const reader = options.reader ?? procReader;
  if ((await readStat(options.reaper.pid, reader))?.startTimeTicks !== options.reaper.startTimeTicks) return [];
  const owned: LaunchedGame[] = [];
  for (const entry of await reader.listDirectory("/proc")) {
    if (!/^[1-9][0-9]*$/.test(entry)) continue;
    const pid = Number(entry);
    if (!Number.isSafeInteger(pid) || pid === options.reaper.pid || pid === options.game.pid) continue;
    const reporter = await ownedCrashReporter(pid, options, reader);
    if (reporter !== undefined) owned.push(reporter);
  }
  return owned;
}

/**
 * Closes the CrashReporter or the hung dxdiag that the owned BG3 left behind. Either keeps
 * the Steam AppID session open, so Steam Cloud could otherwise never be restored. Returns
 * the PIDs that were closed.
 */
export async function terminateOwnedBg3CrashReporters(
  options: Bg3CrashReporterTerminationOptions,
): Promise<number[]> {
  const reader = options.reader ?? procReader;
  const signal = options.signal ?? ((pid, value) => { process.kill(pid, value); });
  const gone = (reporter: LaunchedGame) => async () => {
    const current = await readStat(reporter.pid, reader);
    return current?.startTimeTicks !== reporter.startTimeTicks || ["Z", "X", "x"].includes(current.state);
  };
  const send = async (reporter: LaunchedGame, value: NodeJS.Signals): Promise<boolean> => {
    // Re-read the identity right before every signal; a reused PID is never signalled.
    const current = await ownedCrashReporter(reporter.pid, options, reader);
    if (current?.startTimeTicks !== reporter.startTimeTicks) return false;
    try {
      signal(reporter.pid, value);
    } catch (error) {
      if (error instanceof Error && "code" in error && error.code === "ESRCH") return false;
      throw error;
    }
    return true;
  };
  const terminated: number[] = [];
  for (const reporter of await findOwnedBg3CrashReporters(options)) {
    if (!await send(reporter, "SIGTERM")) continue;
    if (!await options.waitUntil(gone(reporter), CRASH_REPORTER_TERMINATE_TIMEOUT_MS)) {
      if (await send(reporter, "SIGKILL")
        && !await options.waitUntil(gone(reporter), CRASH_REPORTER_KILL_TIMEOUT_MS)) {
        throw new Error(`BG3 CrashReporter PID ${reporter.pid} did not exit after SIGKILL`);
      }
    }
    terminated.push(reporter.pid);
  }
  return terminated;
}
