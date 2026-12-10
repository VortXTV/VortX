// Subtitle file text for the web player: read the bytes an add-on hands over within a size bound, decode
// them, tell the supported formats (SRT, WebVTT, ASS/SSA) apart from anything else, and convert them to
// WebVTT for an app-attached <track>. Cue text is untrusted: it is only ever written as WebVTT cue text,
// which the browser renders as text, never into HTML. No imports and no DOM, so Node tests import it
// directly.

/** Largest subtitle file the web player reads (VIEWER_FILE_MAX_BYTES in the shared timing contract). */
export const VIEWER_FILE_MAX_BYTES = 8_388_608;

export type SubtitleFormat = "srt" | "vtt" | "ass";

/** Read a response body, or null once it is larger than `maxBytes`: a declared length over the bound is
 *  refused without reading, and a streamed body is cancelled as soon as it passes the bound. */
export async function readCappedBytes(res: Response, maxBytes: number): Promise<Uint8Array | null> {
  const declared = Number(res.headers.get("content-length") ?? "");
  if (Number.isFinite(declared) && declared > maxBytes) {
    void res.body?.cancel().catch(() => undefined);
    return null;
  }
  const reader = res.body?.getReader();
  if (!reader) {
    const whole = new Uint8Array(await res.arrayBuffer());
    return whole.byteLength > maxBytes ? null : whole;
  }
  const chunks: Uint8Array[] = [];
  let total = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    total += value.byteLength;
    if (total > maxBytes) {
      void reader.cancel().catch(() => undefined);
      return null;
    }
    chunks.push(value);
  }
  const bytes = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return bytes;
}

/** Decode subtitle bytes. A byte order mark picks UTF-8 or UTF-16; otherwise strict UTF-8, falling back
 *  to Windows-1252 (what browsers decode for Latin-1). Null when the result holds NUL characters, which
 *  only binary data (an image, an archive) produces. */
export function decodeSubtitleBytes(bytes: Uint8Array): string | null {
  const text = decodeWithByteOrderMark(bytes) ?? decodeUtf8OrLatin1(bytes);
  return text.includes("\u0000") ? null : text;
}

function decodeWithByteOrderMark(bytes: Uint8Array): string | null {
  if (bytes[0] === 0xef && bytes[1] === 0xbb && bytes[2] === 0xbf) return new TextDecoder("utf-8").decode(bytes.subarray(3));
  if (bytes[0] === 0xff && bytes[1] === 0xfe) return new TextDecoder("utf-16le").decode(bytes.subarray(2));
  if (bytes[0] === 0xfe && bytes[1] === 0xff) return new TextDecoder("utf-16be").decode(bytes.subarray(2));
  return null;
}

function decodeUtf8OrLatin1(bytes: Uint8Array): string {
  try {
    return new TextDecoder("utf-8", { fatal: true }).decode(bytes);
  } catch {
    return new TextDecoder("windows-1252").decode(bytes);
  }
}

const SRT_TIMING_LINE = /^[ \t]*\d+:\d{2}:\d{2}[,.]\d{1,3}[ \t]*-->[ \t]*\d+:\d{2}:\d{2}[,.]\d{1,3}/;
const SRT_TIMING_ANYWHERE = new RegExp(SRT_TIMING_LINE.source, "m");
const SRT_TIMESTAMP = /(\d+):(\d{2}):(\d{2})[,.](\d{1,3})/g;
const ASS_SECTION = /^\[(?:script info|events)\][ \t]*$/im;

/** Which supported format `text` is, from its content alone (a file name or URL can lie), or null. */
export function subtitleFormat(text: string): SubtitleFormat | null {
  const head = withoutLeadingMark(text);
  if (/^WEBVTT(?:[ \t\r\n]|$)/.test(head)) return "vtt";
  if (ASS_SECTION.test(head)) return "ass";
  if (SRT_TIMING_ANYWHERE.test(head)) return "srt";
  return null;
}

/** WebVTT for a <track>, or null when `text` is not SRT, WebVTT or ASS, or holds no usable ASS cue. */
export function subtitleTextToVtt(text: string): string | null {
  switch (subtitleFormat(text)) {
    case "vtt":
      return withoutLeadingMark(text);
    case "srt":
      return srtToVtt(text);
    case "ass":
      return assToVtt(text);
    default:
      return null;
  }
}

function withoutLeadingMark(text: string): string {
  return text.replace(/^﻿/, "").trimStart();
}

/** SRT to WebVTT: the header, normalised line breaks, and dotted two-digit-hour times on timing lines. */
function srtToVtt(srt: string): string {
  const lines = withoutLeadingMark(srt).split(/\r\n|\r|\n/);
  const body = lines.map((line) => (SRT_TIMING_LINE.test(line) ? line.replace(SRT_TIMESTAMP, srtTimestampToVtt) : line));
  return "WEBVTT\n\n" + body.join("\n");
}

function srtTimestampToVtt(_match: string, hours: string, minutes: string, seconds: string, fraction: string): string {
  return `${hours.padStart(2, "0")}:${minutes}:${seconds}.${fraction.padEnd(3, "0")}`;
}

const ASS_DEFAULT_FIELDS = ["layer", "start", "end", "style", "name", "marginl", "marginr", "marginv", "effect", "text"];
const ASS_TIME = /^(\d+):(\d{1,2}):(\d{1,2})(?:[.,](\d{1,3}))?$/;

/** ASS/SSA dialogue lines to WebVTT cues as plain text: override blocks dropped, line breaks kept. */
function assToVtt(text: string): string | null {
  let fields = ASS_DEFAULT_FIELDS;
  let inEvents = false;
  const cues: string[] = [];
  for (const raw of text.split(/\r\n|\r|\n/)) {
    const line = raw.trim();
    if (line.startsWith("[")) {
      inEvents = /^\[events\]$/i.test(line);
      continue;
    }
    const entry = inEvents ? /^(format|dialogue)\s*:\s*(.*)$/i.exec(line) : null;
    if (!entry) continue;
    if (entry[1].toLowerCase() === "format") {
      fields = entry[2].split(",").map((field) => field.trim().toLowerCase());
      continue;
    }
    const cue = assCue(entry[2], fields);
    if (cue) cues.push(cue);
  }
  return cues.length ? "WEBVTT\n\n" + cues.join("\n\n") + "\n" : null;
}

function assCue(value: string, fields: string[]): string | null {
  const textAt = fields.indexOf("text");
  const parts = value.split(",");
  if (textAt !== fields.length - 1 || parts.length < fields.length) return null;
  const start = assTimeMs(parts[fields.indexOf("start")]);
  const end = assTimeMs(parts[fields.indexOf("end")]);
  if (start === null || end === null || end <= start) return null;
  const lines = parts
    .slice(textAt)
    .join(",")
    .replace(/\{[^}]*\}/g, "")
    .replace(/\\h/g, " ")
    .split(/\\[Nn]/)
    .map((line) => escapeCueText(line.trim()))
    .filter((line) => line.length > 0);
  return lines.length ? `${vttTime(start)} --> ${vttTime(end)}\n${lines.join("\n")}` : null;
}

function assTimeMs(value: string | undefined): number | null {
  const match = ASS_TIME.exec((value ?? "").trim());
  if (!match) return null;
  const [, hours, minutes, seconds, fraction = "0"] = match;
  return ((Number(hours) * 60 + Number(minutes)) * 60 + Number(seconds)) * 1000 + Number(fraction.padEnd(3, "0"));
}

function vttTime(ms: number): string {
  const pad = (value: number, width: number) => String(value).padStart(width, "0");
  const hours = Math.floor(ms / 3_600_000);
  const minutes = Math.floor(ms / 60_000) % 60;
  const seconds = Math.floor(ms / 1000) % 60;
  return `${pad(hours, 2)}:${pad(minutes, 2)}:${pad(seconds, 2)}.${pad(ms % 1000, 3)}`;
}

/** WebVTT cue text escaping: markup characters become entities, so "-->" or a tag in a line stays text. */
function escapeCueText(line: string): string {
  return line.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
}
