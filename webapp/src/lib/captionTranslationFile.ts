import { verifiedCaptionFile } from "./captionTranslation";
import { readSubtitleFile } from "./subtitleFile";

// Keep parsing, decoding and integrity checks away from the player thread.
// The worker receives only the single file requested by this viewer.
self.onmessage = async ({ data }: MessageEvent<File>) => {
  const result = await readSubtitleFile(data);
  self.postMessage(result.ok && verifiedCaptionFile(result.sub) ? result.sub.cues : null);
};
