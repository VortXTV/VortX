import { pickedSubtitle, type OwnSubtitleFile } from "./subtitleFile";
import type { Cue } from "./subtitleCues";
import { LINE_LIST_MAX_CUES } from "./subtitleTimingContract";

export type LanguagePair = { sourceLanguage: string; targetLanguage: string };
type NativeSession = {
  translate(text: string, options: { signal: AbortSignal }): Promise<string>;
  destroy(): void;
};
export type CaptionTranslator = {
  availability(pair: LanguagePair): Promise<string>;
  create(options: LanguagePair & { signal: AbortSignal }): Promise<NativeSession>;
};

const unsafe = /[\u0000-\u0009\u000b-\u001f\u007f-\u009f\ufffd\ud800-\udfff]/u;
const valid = (text: string) => typeof text === "string" && text.length <= 4096 && !!text.trim() && !unsafe.test(text);

const verified = new WeakSet<OwnSubtitleFile>();
export function verifiedCaptionFile(file: OwnSubtitleFile): boolean {
  if (verified.has(file)) return true;
  if (pickedSubtitle(file)?.issue !== "" || !file.cues.length || file.cues.length > LINE_LIST_MAX_CUES) return false;
  let count = 0;
  for (const cue of file.cues) {
    count += cue.text.length;
    if (count > 524288 || !valid(cue.text) || cue.endMs - cue.startMs > 120000) return false;
  }
  verified.add(file);
  return true;
}

/** Never request a language pack. Treat even an installed pair reported as downloadable as unavailable. */
export async function translateCaptions(native: CaptionTranslator, file: OwnSubtitleFile, pair: LanguagePair,
                                        signal: AbortSignal, current: () => boolean,
                                        activation: Pick<UserActivation, "isActive">): Promise<Cue[]> {
  function check() {
    if (signal.aborted || !current()) throw new DOMException("Cancelled", "AbortError");
  }
  check();
  if (!verifiedCaptionFile(file) || pair.sourceLanguage === pair.targetLanguage) throw Error();
  // A language pack may be removed after the check. Never give create() a transient gesture
  // that could authorize a model download, even if the platform changes its answer.
  for (let n = 0; activation.isActive && n < 100; n++) {
    await new Promise(resolve => setTimeout(resolve, 100));
    check();
  }
  if (activation.isActive !== false || await native.availability(pair) !== "available" ||
      activation.isActive !== false) throw Error();
  check();
  const session = await native.create({ ...pair, signal });
  try {
    const cues: Cue[] = [];
    let size = 0;
    for (const cue of file.cues) {
      check();
      // The browser does the model work asynchronously. Keep only one native request in flight.
      const text = await session.translate(cue.text, { signal });
      check();
      if (text === "") continue;
      if (!valid(text) || (size += text.length) > 1048576) throw Error();
      cues.push({ startMs: cue.startMs, endMs: cue.endMs, text });
    }
    if (!cues.length) throw Error();
    return cues;
  } finally {
    session.destroy();
  }
}
