import { expect, it } from "vitest";
import {
  findBg3LaunchReaper,
  terminateOwnedBg3CrashReporters,
} from "../src/crash-reporter.js";
import type { Bg3ProcessIdentityReader } from "../src/process-identity.js";

const game = { pid: 123, startTimeTicks: "1100" };
const reaper = { pid: 100, startTimeTicks: "800" };
const appEnvironment = "USER=test\0SteamAppId=1086940\0";
const reaperCommand = "/home/test/.local/share/Steam/ubuntu12_32/reaper\0SteamLaunch\0AppId=1086940\0--\0/steam/launch-wrapper\0";
const reporterCommand = "CrashReporter.exe\0C:\\users\\steamuser\\AppData\\Local\\Temp\\\\OsiExtMiniDump.dmp\0";
const missing = () => Object.assign(new Error("ENOENT"), { code: "ENOENT" });

function procStat(pid: number, command: string, parentPid: number, startTimeTicks: string, state = "S"): string {
  const fields = Array<string>(20).fill("0");
  fields[0] = state; fields[1] = String(parentPid); fields[19] = startTimeTicks;
  return `${pid} (${command}) ${fields.join(" ")}\n`;
}

function fixture() {
  const files = new Map<string, string>();
  const reads = new Map<string, number>();
  const hooks = { read: (_file: string, _count: number) => {} };
  const add = (pid: number, command: string, parentPid: number, startTimeTicks: string, cmdline: string, environ = "") => {
    files.set(`/proc/${pid}/stat`, procStat(pid, command, parentPid, startTimeTicks));
    files.set(`/proc/${pid}/cmdline`, cmdline);
    files.set(`/proc/${pid}/environ`, environ);
  };
  const remove = (pid: number) => {
    for (const name of ["stat", "cmdline", "environ"]) files.delete(`/proc/${pid}/${name}`);
  };
  add(1, "systemd", 0, "1", "/sbin/init\0");
  add(50, "steam", 1, "500", "/home/test/.local/share/Steam/ubuntu12_32/steam\0");
  add(reaper.pid, "reaper", 50, reaper.startTimeTicks, reaperCommand, appEnvironment);
  add(110, "python3", reaper.pid, "1001", "python3\0/proton\0waitforexitandrun\0", appEnvironment);
  add(game.pid, "bg3_dx11.exe", 110, game.startTimeTicks, "Z:\\game\\bin\\bg3_dx11.exe\0", appEnvironment);
  // Reparented to the reaper, which is the subreaper of this launch.
  add(200, "CrashReporter.e", reaper.pid, "1200", reporterCommand, appEnvironment);
  // Another launch's reporter, under another reaper.
  add(400, "reaper", 50, "700", reaperCommand, appEnvironment);
  add(300, "CrashReporter.e", 400, "1300", reporterCommand, appEnvironment);
  // Same reaper, but started before this launch's BG3.
  add(500, "CrashReporter.e", reaper.pid, "900", reporterCommand, appEnvironment);
  // Same reaper, but without the BG3 AppID.
  add(600, "CrashReporter.e", reaper.pid, "1250", reporterCommand, "USER=test\0");
  const reader: Bg3ProcessIdentityReader = {
    async readText(file) {
      const count = (reads.get(file) ?? 0) + 1;
      reads.set(file, count);
      hooks.read(file, count);
      const contents = files.get(file);
      if (contents === undefined) throw missing();
      return contents;
    },
    async listDirectory(directory) {
      expect(directory).toBe("/proc");
      return [...new Set([...files.keys()].map((file) => file.split("/")[2]!)), "self", "cpuinfo"];
    },
  };
  const signals: string[] = [];
  return { files, hooks, reader, signals, add, remove };
}

const immediately = async (predicate: () => Promise<boolean>) => predicate();

it("finds the Steam reaper above the owned BG3 through intermediate launch processes", async () => {
  const f = fixture();
  await expect(findBg3LaunchReaper(game, f.reader)).resolves.toEqual(reaper);
});

it("finds no reaper for a changed BG3 identity, a reused parent PID or a launch without one", async () => {
  const f = fixture();
  await expect(findBg3LaunchReaper({ pid: game.pid, startTimeTicks: "1" }, f.reader)).resolves.toBeUndefined();
  f.add(110, "python3", reaper.pid, "1150", "python3\0");
  await expect(findBg3LaunchReaper(game, f.reader)).resolves.toBeUndefined();
  f.add(110, "python3", 1, "1001", "python3\0");
  await expect(findBg3LaunchReaper(game, f.reader)).resolves.toBeUndefined();
});

it("closes only the CrashReporter that descends from this launch's reaper", async () => {
  const f = fixture();
  const closed = await terminateOwnedBg3CrashReporters({
    reaper, game, reader: f.reader, waitUntil: immediately,
    signal: (pid, value) => { f.signals.push(`${pid}:${value}`); f.remove(pid); },
  });
  expect(closed).toEqual([200]);
  expect(f.signals).toEqual(["200:SIGTERM"]);
  for (const pid of [300, 500, 600]) expect(f.files.has(`/proc/${pid}/stat`)).toBe(true);
});

it("escalates to SIGKILL after re-reading the reporter identity", async () => {
  const f = fixture();
  const closed = await terminateOwnedBg3CrashReporters({
    reaper, game, reader: f.reader, waitUntil: immediately,
    signal: (pid, value) => {
      f.signals.push(`${pid}:${value}`);
      if (value === "SIGKILL") f.files.set(`/proc/${pid}/stat`, procStat(pid, "CrashReporter.e", reaper.pid, "1200", "Z"));
    },
  });
  expect(closed).toEqual([200]);
  expect(f.signals).toEqual(["200:SIGTERM", "200:SIGKILL"]);
});

it("fails when the owned reporter survives SIGKILL", async () => {
  const f = fixture();
  await expect(terminateOwnedBg3CrashReporters({
    reaper, game, reader: f.reader, waitUntil: immediately,
    signal: (pid, value) => { f.signals.push(`${pid}:${value}`); },
  })).rejects.toThrow("CrashReporter PID 200 did not exit after SIGKILL");
});

it("signals nothing when the recorded reaper PID now belongs to another process", async () => {
  const f = fixture();
  f.add(reaper.pid, "reaper", 50, "801", reaperCommand, appEnvironment);
  await expect(terminateOwnedBg3CrashReporters({
    reaper, game, reader: f.reader, waitUntil: immediately,
    signal: (pid, value) => { f.signals.push(`${pid}:${value}`); },
  })).resolves.toEqual([]);
  expect(f.signals).toEqual([]);
});

it("does not signal a reporter PID reused between discovery and the signal", async () => {
  const f = fixture();
  f.hooks.read = (file, count) => {
    if (file === "/proc/200/stat" && count === 3) {
      f.files.set(file, procStat(200, "CrashReporter.e", reaper.pid, "1999"));
    }
  };
  await expect(terminateOwnedBg3CrashReporters({
    reaper, game, reader: f.reader, waitUntil: immediately,
    signal: (pid, value) => { f.signals.push(`${pid}:${value}`); },
  })).resolves.toEqual([]);
  expect(f.signals).toEqual([]);
});

it("closes the dxdiag of this launch and leaves its CrashReporter when only dxdiag is asked for", async () => {
  const f = fixture();
  const command = "dxdiag.exe /dontskip /whql:off /64bit /x ../bin\\dxdiag.xml   ";
  f.add(210, "dxdiag.exe", reaper.pid, "1210", command.replaceAll(" /", "\0/"), appEnvironment);
  f.add(310, "dxdiag.exe", 400, "1310", command.replaceAll(" /", "\0/"), appEnvironment);
  const closed = await terminateOwnedBg3CrashReporters({
    reaper, game, reader: f.reader, waitUntil: immediately, helpers: ["dxdiag.exe"],
    signal: (pid, value) => { f.signals.push(`${pid}:${value}`); f.remove(pid); },
  });
  expect(closed).toEqual([210]);
  for (const pid of [200, 310]) expect(f.files.has(`/proc/${pid}/stat`)).toBe(true);
});
