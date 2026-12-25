import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import {
  Bg3NativeCrashError,
  parseBg3CrashFault,
  readBg3NativeCrash,
} from "../src/crash-dump.js";
import { bg3CampaignCrashCode } from "../src/campaign-start.js";
import { prepareBg3EngineLogArchive } from "../src/engine-logs.js";

const BASE = 0x1_4000_0000n;
const TIMESTAMP = 0x6afdb17e;
const FUNCTION_RVA = 0x1230;
// The start of the function in bg3.exe and bg3_dx11.exe 4.1.1.7854485.
const RACE_CODE = Buffer.from("4889542410534883ec20488bda4c8b02410f0d4818498b4018", "hex");

interface DumpOptions { module?: string; rva?: number; operation?: bigint; address?: bigint; timestamp?: number }

/** A minidump with the two streams that the runner reads, as BG3 writes them. */
function minidump({ module = "bg3_dx11.exe", rva = FUNCTION_RVA + 0x15, operation = 0n, address = 0x18n, timestamp = TIMESTAMP }: DumpOptions = {}): Buffer {
  const name = Buffer.from(`Z:\\game\\bin\\${module}`, "utf16le");
  const dump = Buffer.alloc(0x400);
  dump.write("MDMP", "latin1");
  dump.writeUInt32LE(2, 8);
  dump.writeUInt32LE(0x20, 12);
  [[4, 112, 0x40], [6, 168, 0x100]].forEach((stream, index) => {
    stream.forEach((value, field) => dump.writeUInt32LE(value, 0x20 + 12 * index + 4 * field));
  });
  dump.writeUInt32LE(1, 0x40);
  dump.writeBigUInt64LE(BASE, 0x44);
  dump.writeUInt32LE(0x10_0000, 0x4c);
  dump.writeUInt32LE(timestamp, 0x54);
  dump.writeUInt32LE(0x200, 0x58);
  dump.writeUInt32LE(864, 0x100);
  dump.writeUInt32LE(0xc0000005, 0x108);
  dump.writeBigUInt64LE(BASE + BigInt(rva), 0x118);
  dump.writeUInt32LE(2, 0x120);
  dump.writeBigUInt64LE(operation, 0x128);
  dump.writeBigUInt64LE(address, 0x130);
  dump.writeUInt32LE(name.length, 0x200);
  name.copy(dump, 0x204);
  return dump;
}

function executable(code: Buffer): Buffer {
  const file = Buffer.alloc(0x2000);
  file.writeUInt32LE(0x80, 0x3c);
  file.writeUInt16LE(1, 0x86);
  file.writeUInt32LE(TIMESTAMP, 0x88);
  file.writeUInt16LE(0xf0, 0x94);
  const section = 0x80 + 24 + 0xf0;
  file.writeUInt32LE(0x1000, section + 12);
  file.writeUInt32LE(0x1000, section + 16);
  file.writeUInt32LE(0x600, section + 20);
  code.copy(file, 0x600 + FUNCTION_RVA - 0x1000);
  return file;
}

describe("native crash of a launch", () => {
  let root: string;
  let bin: string;
  beforeEach(async () => {
    root = await mkdtemp(path.join(os.tmpdir(), "bg3-crash-dump-"));
    bin = path.join(root, "bin");
    await mkdir(bin);
    await writeFile(path.join(bin, "bg3_dx11.exe"), executable(RACE_CODE));
  });
  afterEach(async () => { await rm(root, { recursive: true, force: true }); });

  const read = async (dump: Buffer) => {
    const file = path.join(bin, "CrashDump - a.dmp");
    await writeFile(file, dump);
    return readBg3NativeCrash(file, bin);
  };

  it("names the instruction and the address that it could not read", async () => {
    const crash = await read(minidump());
    expect(crash.levelMapRace).toBe(true);
    const error = new Bg3NativeCrashError("BG3 exited before the Server result was available", crash);
    expect(error.message).toBe(
      "BG3 exited before the Server result was available: CrashDump - a.dmp (read of 0x18 at bg3_dx11.exe+0x1245)",
    );
    expect(bg3CampaignCrashCode(error)).toBe("campaign-level-map-race");
  });

  it.each<[string, DumpOptions]>([
    ["another instruction", { rva: FUNCTION_RVA + 0x40 }],
    ["another address", { address: 0x78n }],
    ["a write", { operation: 1n }],
    ["another build of BG3", { timestamp: TIMESTAMP + 1 }],
    ["another module", { module: "BG3ScriptExtender.dll" }],
  ])("keeps a crash with %s as an error of its run", async (_label, options) => {
    const crash = await read(minidump(options));
    expect(crash.fault).toBeDefined();
    expect(crash.levelMapRace).toBe(false);
    expect(bg3CampaignCrashCode(new Bg3NativeCrashError("BG3 exited", crash))).toBeUndefined();
  });

  it("does not trust a missing executable or a dump that is cut short", async () => {
    const whole = minidump();
    for (const length of [0, 4, 0x30, 0x60, 0x110]) expect(parseBg3CrashFault(whole.subarray(0, length))).toBeUndefined();
    await rm(path.join(bin, "bg3_dx11.exe"));
    expect((await read(whole)).levelMapRace).toBe(false);
  });

  it("reads the dump of a BG3 that is gone while a thread still writes it", async () => {
    const archive = await prepareBg3EngineLogArchive(root, path.join(root, "Larian Studios", "Baldur's Gate 3"));
    await expect(archive.nativeCrash()).resolves.toBeUndefined();
    const file = path.join(bin, "CrashDump - late.dmp");
    await writeFile(file, "");
    const late = setTimeout(() => { void writeFile(file, minidump()); }, 100);
    try {
      expect(await archive.nativeCrash()).toMatchObject({ dump: "CrashDump - late.dmp", levelMapRace: true });
    } finally {
      clearTimeout(late);
    }
  });
});
