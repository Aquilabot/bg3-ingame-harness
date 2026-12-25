import { open, readFile, type FileHandle } from "node:fs/promises";
import path from "node:path";

/** Where a native crash happened, read from the exception and module streams of its minidump. */
export interface Bg3CrashFault {
  /** File name of the module that holds the faulting instruction. */
  module: string;
  /** Link time of that module, to compare with the file on disk. */
  moduleTimestamp: number;
  rva: number;
  code: number;
  /** Only for an access violation. */
  access?: { kind: "read" | "write" | "execute"; address: bigint };
}

export interface Bg3NativeCrash {
  dump: string;
  fault?: Bg3CrashFault;
  /** See matchesLevelMapRace. */
  levelMapRace: boolean;
}

export class Bg3NativeCrashError extends Error {
  override readonly name = "Bg3NativeCrashError";
  constructor(message: string, readonly crash: Bg3NativeCrash) {
    super(`${message}: ${crash.dump}${crash.fault === undefined ? "" : ` (${describeBg3CrashFault(crash.fault)})`}`);
  }
}

const MODULE_LIST_STREAM = 4;
const EXCEPTION_STREAM = 6;
const MODULE_BYTES = 108;
const ACCESS_VIOLATION = 0xc0000005;
const ACCESS_KINDS = new Map<bigint, "read" | "write" | "execute">([[0n, "read"], [1n, "write"], [8n, "execute"]]);

/** Undefined for a dump that is cut short, is no minidump or faulted outside every module. */
export function parseBg3CrashFault(dump: Buffer): Bg3CrashFault | undefined {
  try {
    if (dump.toString("latin1", 0, 4) !== "MDMP") return undefined;
    const streams = new Map<number, number>();
    const directory = dump.readUInt32LE(12);
    for (let index = 0; index < dump.readUInt32LE(8); index += 1) {
      const entry = directory + 12 * index;
      const kind = dump.readUInt32LE(entry);
      if (!streams.has(kind)) streams.set(kind, dump.readUInt32LE(entry + 8));
    }
    const exception = streams.get(EXCEPTION_STREAM);
    const modules = streams.get(MODULE_LIST_STREAM);
    if (exception === undefined || modules === undefined) return undefined;
    // The record follows the thread id and its padding: code, flags, nested record, address, count, padding, parameters.
    const record = exception + 8;
    const code = dump.readUInt32LE(record);
    const address = dump.readBigUInt64LE(record + 16);
    const kind = code === ACCESS_VIOLATION && dump.readUInt32LE(record + 24) >= 2
      ? ACCESS_KINDS.get(dump.readBigUInt64LE(record + 32))
      : undefined;
    for (let index = 0; index < dump.readUInt32LE(modules); index += 1) {
      const entry = modules + 4 + MODULE_BYTES * index;
      const base = dump.readBigUInt64LE(entry);
      if (address < base || address >= base + BigInt(dump.readUInt32LE(entry + 8))) continue;
      const name = dump.readUInt32LE(entry + 20);
      const file = dump.toString("utf16le", name + 4, name + 4 + dump.readUInt32LE(name));
      return {
        module: path.win32.basename(file),
        moduleTimestamp: dump.readUInt32LE(entry + 16),
        rva: Number(address - base),
        code,
        ...(kind === undefined ? {} : { access: { kind, address: dump.readBigUInt64LE(record + 40) } }),
      };
    }
    return undefined;
  } catch (error) {
    if (error instanceof RangeError) return undefined;
    throw error;
  }
}

export function describeBg3CrashFault(fault: Bg3CrashFault): string {
  const cause = fault.access === undefined
    ? `exception 0x${fault.code.toString(16)}`
    : `${fault.access.kind} of 0x${fault.access.address.toString(16)}`;
  return `${cause} at ${fault.module}+0x${fault.rva.toString(16)}`;
}

/*
 * A race of BG3 itself, seen in 2 of 366 campaigns of the private project (BG3 4.1.1.7854485). The two dumps have the
 * same fault, and the cause below is read in the executable.
 *
 * The client loads Levels/<level>/WorldMap/*.lsf in the background when it hears that a level was loaded, and it hears
 * its queued events only in the states Menu, Paused, Running and Lobby. A mod that skips the tutorial asks for the next
 * level while the client still prepares the first one, so the client hears both levels in its first update of the
 * second. The loader has one slot and does not cancel the batch that it holds: when the files of the first level finish
 * just as the batch of the second is stored and used, they clear its slot, and the function below reads through null.
 * No code of a mod is on that path. A campaign that plays the tutorial hears one level at a time.
 */
const LEVEL_MAP_RACE_FAULT_OFFSET = 0x15;
const LEVEL_MAP_RACE_ADDRESS = 0x18n;
// The start of the function, up to the faulting `mov rax, [r8+18h]`. It occurs once in bg3.exe and once in bg3_dx11.exe
// of that version, so the code is compared, not an address that every patch of the game moves.
const LEVEL_MAP_RACE_CODE = Buffer.from("488954241053" + "4883ec20" + "488bda" + "4c8b02" + "410f0d4818" + "498b4018", "hex");

async function readAt(file: FileHandle, position: number, bytes: number): Promise<Buffer> {
  const buffer = Buffer.alloc(bytes);
  const { bytesRead } = await file.read(buffer, 0, bytes, position);
  return buffer.subarray(0, bytesRead);
}

/** Whether BG3 died in that race. Any doubt answers false, and the crash stays an error of its run. */
export async function matchesLevelMapRace(fault: Bg3CrashFault, binDirectory: string): Promise<boolean> {
  if (!/^bg3(?:_dx11)?\.exe$/i.test(fault.module) || fault.access?.kind !== "read" ||
    fault.access.address !== LEVEL_MAP_RACE_ADDRESS) return false;
  let file: FileHandle | undefined;
  try {
    file = await open(path.join(binDirectory, fault.module), "r");
    const header = await readAt(file, 0, 4096);
    const pe = header.readUInt32LE(0x3c);
    if (header.readUInt32LE(pe + 8) !== fault.moduleTimestamp) return false;
    const sections = pe + 24 + header.readUInt16LE(pe + 20);
    const start = fault.rva - LEVEL_MAP_RACE_FAULT_OFFSET;
    for (let index = 0; index < header.readUInt16LE(pe + 6); index += 1) {
      const section = sections + 40 * index;
      const address = header.readUInt32LE(section + 12);
      if (start < address || start >= address + header.readUInt32LE(section + 16)) continue;
      const code = await readAt(file, header.readUInt32LE(section + 20) + start - address, LEVEL_MAP_RACE_CODE.length);
      return code.equals(LEVEL_MAP_RACE_CODE);
    }
    return false;
  } catch (error) {
    if (error instanceof RangeError || (error as NodeJS.ErrnoException).code !== undefined) return false;
    throw error;
  } finally {
    await file?.close();
  }
}

export async function readBg3NativeCrash(dumpPath: string, binDirectory: string): Promise<Bg3NativeCrash> {
  // A dump that cannot be read is still named, and the error of the exit keeps its own words.
  const contents = await readFile(dumpPath).catch(() => undefined);
  const fault = contents === undefined ? undefined : parseBg3CrashFault(contents);
  return {
    dump: path.basename(dumpPath),
    ...(fault === undefined ? {} : { fault }),
    levelMapRace: fault !== undefined && await matchesLevelMapRace(fault, binDirectory),
  };
}
