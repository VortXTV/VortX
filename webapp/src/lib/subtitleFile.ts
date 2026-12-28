// A viewer's own subtitle file for the web player (design S6): picked in the Subtitles menu or dropped on the
// player. The file is read once into memory within VIEWER_FILE_MAX_BYTES (its declared size is checked before
// any byte is read), its content decides the format (SRT, WebVTT, ASS or SSA; anything else is refused),
// its bytes are decoded with a fallback, and it becomes plain text cues plus a WebVTT built from them, so the
// file's own markup and styling never reach the browser. Its key is the file kind and a hash of its bytes, so
// the same file always finds its saved timing whatever it is called, and its name is never part of the key.
// No DOM and no network: the player attaches the result; nothing here sends or stores anything.

import { cuesToVtt, decodeSubtitleBytes, parseSubtitle, type Cue, type SubtitleFormat } from "./subtitleCues";
import { SUBTITLE_KEY_PREFIXES, VIEWER_FILE_MAX_BYTES } from "./subtitleTimingContract";

/** What the player needs from a picked or dropped file (a browser File has all three). */
export interface SubtitleFileInput {
  readonly name: string;
  readonly size: number;
  arrayBuffer(): Promise<ArrayBuffer>;
}

/** A file ready to attach: what an app subtitle holds before it has a track, plus the WebVTT for the track. */
export interface OwnSubtitleFile {
  /** "file:" and the SHA-256 of the bytes; without Web Crypto, a key for this play only (never saved). */
  readonly key: string;
  /** The language of an own file is not known. */
  readonly lang: string;
  /** The file name as plain text, bounded, or the format when the name has nothing to show. */
  readonly label: string;
  readonly cues: readonly Cue[];
  readonly vtt: string;
}

// A saved key, a track label or an add-on cannot confer the right to export text.
// Only the exact in-memory object returned by a local file read carries this evidence.
const picked = new WeakMap<OwnSubtitleFile, Readonly<{ format: string; encoding: string; issue: string }>>();
export function pickedSubtitle(file: OwnSubtitleFile) { return picked.get(file); }

export type SubtitleFileResult =
  | { readonly ok: true; readonly sub: OwnSubtitleFile }
  | { readonly ok: false; readonly reason: "unreadable" | "tooBig" };

/** The longest label kept from a file name, in UTF-16 code units. */
const FILE_LABEL_MAX_CHARS = 80;
/** C0 and C1 controls and the bidirectional marks, embeddings, overrides and isolates: none belongs in a label. */
const LABEL_CONTROLS = /[\u0000-\u001f\u007f-\u009f\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]/g;

const UNREADABLE: SubtitleFileResult = Object.freeze({ ok: false, reason: "unreadable" });
const TOO_BIG: SubtitleFileResult = Object.freeze({ ok: false, reason: "tooBig" });

/** Keys for files read where the page has no Web Crypto: "#" keeps them out of the saved key alphabet. */
let sessionOnlyKeys = 0;

/** Read one picked or dropped file. Too big: its declared size, or the bytes read, past VIEWER_FILE_MAX_BYTES
 *  (a declared size over the bound is refused before any byte is read). Unreadable: an odd declared size, a
 *  read that fails, an empty file, bytes that are not text (an archive or a picture), or text that is not
 *  SRT, WebVTT, ASS or SSA with at least one usable cue. */
export async function readSubtitleFile(file: SubtitleFileInput, signal?: AbortSignal): Promise<SubtitleFileResult> {
  if (signal?.aborted || !(file.size >= 0)) return UNREADABLE;
  if (file.size > VIEWER_FILE_MAX_BYTES) return TOO_BIG;
  let bytes: Uint8Array<ArrayBuffer>;
  try {
    bytes = new Uint8Array(await file.arrayBuffer());
  } catch {
    return UNREADABLE;
  }
  if (bytes.byteLength > VIEWER_FILE_MAX_BYTES) return TOO_BIG;
  if (signal?.aborted || bytes.byteLength === 0) return UNREADABLE;
  let encoding = "";
  const check = { complete: true };
  const text = decodeSubtitleBytes(bytes, value => { encoding = value; });
  const parsed = text === null ? null : parseSubtitle(text, file.name, check);
  if (!parsed || !text) return UNREADABLE;
  const issue = !encoding.startsWith("UTF-") || /[\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f-\u009f\ufffd]/.test(text)
    ? "Check the encoding and reopen a clean UTF-8 file to export."
    : !check.complete || bytes.length !== file.size ? "Check missing or invalid cue times before exporting." : "";
  parsed.cues.forEach(Object.freeze);
  Object.freeze(parsed.cues);
  const key = await ownFileKey(bytes);
  if (signal?.aborted) return UNREADABLE;
  const sub: OwnSubtitleFile = Object.freeze({
    key,
    lang: "",
    label: fileLabel(file.name, parsed.format),
    cues: parsed.cues,
    vtt: cuesToVtt(parsed.cues),
  });
  picked.set(sub, Object.freeze({ format: parsed.format.toUpperCase(), encoding, issue }));
  return Object.freeze({ ok: true, sub });
}

/** "file:" and the SHA-256 of the bytes in hex. Without Web Crypto (an insecure page), a key that lasts for this
 *  page only and that the timing store refuses, so the file plays and its timing is kept for this play only. */
async function ownFileKey(bytes: Uint8Array<ArrayBuffer>): Promise<string> {
  const subtle = globalThis.crypto?.subtle;
  if (subtle) {
    try {
      const digest = new Uint8Array(await subtle.digest("SHA-256", bytes));
      return SUBTITLE_KEY_PREFIXES.file + Array.from(digest, (byte) => byte.toString(16).padStart(2, "0")).join("");
    } catch {
      // Fall through to a key for this page only.
    }
  }
  sessionOnlyKeys += 1;
  return `${SUBTITLE_KEY_PREFIXES.file}#${sessionOnlyKeys}`;
}

/** The file name as one line of plain text: whitespace runs become one space, controls and direction marks
 *  are removed, and it is cut to FILE_LABEL_MAX_CHARS without splitting a character. When nothing is left, the
 *  format ("SRT", "VTT" or "ASS"). Markup characters stay: the menu writes labels through escapeHtml. */
function fileLabel(name: string, format: SubtitleFormat): string {
  const clean = String(name)
    .replace(LABEL_CONTROLS, (char) => (/\s/.test(char) ? " " : ""))
    .replace(/\s+/g, " ")
    .trim();
  let label = "";
  for (const char of clean) {
    if (label.length + char.length > FILE_LABEL_MAX_CHARS) break;
    label += char;
  }
  return label.trimEnd() || format.toUpperCase();
}
