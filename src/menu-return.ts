import { Bg3TestTimeoutError } from "./platform.js";
import {
  BG3_MENU_RETURN_STAGES,
  Bg3TestProtocolError,
  parseBg3MenuReturnObservation,
  type Bg3MenuReturnObservation,
  type Bg3TestArm,
} from "./protocol.js";

export interface MenuReturnReader {
  /** Raw contents of one run artifact, or undefined while the game has not written it. */
  read(name: string): Promise<string | undefined>;
  /** Throws when the owned BG3 process is gone. */
  assertRunning(message: string): Promise<void>;
  wait(): Promise<void>;
  now(): number;
}

/** Follows the stages of one menu return in order. The game proves each stage by writing its own file. */
export async function followMenuReturn(
  arm: Pick<Bg3TestArm, "runId" | "scenarioId">,
  reader: MenuReturnReader,
  timeoutMs: number,
  onStage: (observation: Bg3MenuReturnObservation) => void,
): Promise<void> {
  const startedAt = reader.now();
  // The game writes in place. Contents that cannot be parsed are fatal only when they stay the same.
  const unreadable = new Map<string, string>();
  const observe = async (stage: Bg3MenuReturnObservation["stage"]) => {
    const contents = await reader.read(`menu-return-${stage}.json`);
    if (contents === undefined || contents === "") return undefined;
    try {
      return parseBg3MenuReturnObservation(contents, arm, stage);
    } catch (error) {
      if (unreadable.get(stage) === contents) throw error;
      unreadable.set(stage, contents);
      return undefined;
    }
  };
  for (const stage of BG3_MENU_RETURN_STAGES) {
    while (true) {
      const failure = await observe("error");
      if (failure !== undefined) {
        throw new Bg3TestProtocolError(`Menu return failed before ${stage}: ${JSON.stringify(failure.details)}`);
      }
      const observation = await observe(stage);
      if (observation !== undefined) {
        onStage(observation);
        break;
      }
      await reader.assertRunning(`BG3 exited before the menu return stage ${stage}`);
      if (reader.now() - startedAt >= timeoutMs) {
        throw new Bg3TestTimeoutError(`Timed out after ${timeoutMs} ms waiting for the menu return stage ${stage}`);
      }
      await reader.wait();
    }
  }
}
