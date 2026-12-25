export interface Bg3SaveLoadInspection {
  loaded: boolean;
  unexpectedSaveId?: string;
}

export function inspectBg3SaveLoad(
  contents: string,
  expectedSaveId: string,
): Bg3SaveLoadInspection {
  const lines = contents.split(/\r?\n/);
  const requestedSaveIds = lines
    .map(
      (line) =>
        line.match(
          /ServerLoadProtocol: Load savegame request: ([^\r\n]+)/,
        )?.[1],
    )
    .filter((value): value is string => value !== undefined)
    .map((value) => value.trim());
  const unexpectedSaveId = requestedSaveIds.find(
    (requestedSaveId) => requestedSaveId !== expectedSaveId,
  );
  if (unexpectedSaveId !== undefined) {
    return { loaded: false, unexpectedSaveId };
  }

  let phase = 0;
  for (const line of lines) {
    if (
      line.includes(
        `ServerLoadProtocol: Load savegame request: ${expectedSaveId}`,
      )
    ) {
      phase = 1;
      continue;
    }
    if (phase === 1 && line.includes("ServerLoadProtocol: Level Starting")) {
      phase = 2;
      continue;
    }
    if (
      phase === 2 &&
      line.includes("SERVER STATE SWAP - from: Sync, to: Running")
    ) {
      phase = 3;
      continue;
    }
    if (
      phase === 3 &&
      /CLIENT STATE SWAP - from: [^,\r\n]+, to: Running/.test(line)
    ) {
      return { loaded: true };
    }
  }

  return { loaded: false };
}

export interface Bg3SaveLoadCount {
  /** Every `Load savegame request` line, in order. */
  requests: number;
  /** Requests for the expected save whose load reached a running client before the next request. */
  completed: number;
  /** True when the last request is for the expected save and its load reached a running client. */
  lastCompleted: boolean;
  unexpectedSaveId?: string;
}

const LOAD_REQUEST_PATTERN = /ServerLoadProtocol: Load savegame request: ([^\r\n]+)/;

/**
 * Counts save loads in one network log. A session reloads its fixture in the
 * same process, so the log of one launch holds one request per session run.
 * Any request for another save is reported, never counted.
 */
export function countBg3SaveLoads(
  contents: string,
  expectedSaveId: string,
): Bg3SaveLoadCount {
  let requests = 0;
  let completed = 0;
  let phase = -1;
  let unexpectedSaveId: string | undefined;
  for (const line of contents.split(/\r?\n/)) {
    const requested = line.match(LOAD_REQUEST_PATTERN)?.[1]?.trim();
    if (requested !== undefined) {
      requests += 1;
      if (requested !== expectedSaveId) {
        unexpectedSaveId ??= requested;
        phase = -1;
      } else {
        phase = 0;
      }
      continue;
    }
    if (phase === 0 && line.includes("ServerLoadProtocol: Level Starting")) {
      phase = 1;
    } else if (phase === 1 && line.includes("SERVER STATE SWAP - from: Sync, to: Running")) {
      phase = 2;
    } else if (phase === 2 && /CLIENT STATE SWAP - from: [^,\r\n]+, to: Running/.test(line)) {
      phase = 3;
      completed += 1;
    }
  }
  return {
    requests,
    completed,
    lastCompleted: phase === 3,
    ...(unexpectedSaveId === undefined ? {} : { unexpectedSaveId }),
  };
}
