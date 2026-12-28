// Subtitle file text for the web player: read the bytes an add-on hands over within a size bound, decode
// them, tell the supported formats (SRT, WebVTT, ASS/SSA) apart from anything else, parse them into plain
// text cues for the timing tools, retime cue lists, and convert files to WebVTT for an app-attached
// <track>. Cue text is untrusted: a parsed cue holds plain text (a renderer must still write it as text),
// and WebVTT output escapes it, so nothing here is ever parsed as HTML. No DOM, so Node tests import it.

import type { FrameRatio } from "./subtitleTimingContract";
import { CUE_TIMELINE_MAX_MS, HAND_MAX_ABS_S, LINE_LIST_MAX_CUES, VIEWER_FILE_MAX_BYTES } from "./subtitleTimingContract";

export type SubtitleFormat = "srt" | "vtt" | "ass";

/** One cue: whole milliseconds and plain display text, its lines joined with "\n" and no markup. */
export type Cue = { readonly startMs: number; readonly endMs: number; readonly text: string };

interface CueCheck { complete: boolean }

export type ParsedSubtitle = { readonly format: SubtitleFormat; readonly cues: readonly Cue[] };

export { readCappedBytes } from "./responseBytes";

// ---- Decoding -----------------------------------------------------------------------------------------

/** Decode subtitle bytes. A byte order mark picks UTF-8 or UTF-16; a zero byte in either of the first two
 *  positions marks UTF-16 without one; otherwise strict UTF-8, falling back to Windows-1252 (what browsers
 *  decode for Latin-1). Null when the result holds NUL characters, which only binary data (an image, an
 *  archive) produces, or when UTF-16 without a mark does not decode. */
export function decodeSubtitleBytes(bytes: Uint8Array, report?: (encoding: string) => void): string | null {
  const utf8Mark = bytes[0] === 0xef && bytes[1] === 0xbb && bytes[2] === 0xbf;
  const leMark = bytes[0] === 0xff && bytes[1] === 0xfe;
  const beMark = bytes[0] === 0xfe && bytes[1] === 0xff;
  const skip = utf8Mark ? 3 : leMark || beMark ? 2 : 0;
  // An ASCII character with a zero high byte identifies unmarked UTF-16.
  let encoding = leMark || (bytes.length >= 4 && bytes[0] !== 0 && bytes[1] === 0) ? "UTF-16LE"
    : beMark || (bytes.length >= 4 && bytes[0] === 0 && bytes[1] !== 0) ? "UTF-16BE" : "UTF-8";
  let text: string;
  try {
    text = new TextDecoder(encoding, { fatal: !skip }).decode(bytes.subarray(skip));
  } catch {
    if (encoding !== "UTF-8") return null;
    text = new TextDecoder("windows-1252").decode(bytes);
    encoding = "Windows-1252 (assumed)";
  }
  report?.(encoding);
  return text.includes("\u0000") ? null : text;
}

// ---- Format ------------------------------------------------------------------------------------------

const SRT_TIMING_LINE = /^[ \t]*\d+:\d{2}:\d{2}[,.]\d{1,3}[ \t]*-->[ \t]*\d+:\d{2}:\d{2}[,.]\d{1,3}/;
const SRT_TIMING_ANYWHERE = new RegExp(SRT_TIMING_LINE.source, "m");
const SRT_TIMESTAMP = /(\d+):(\d{2}):(\d{2})[,.](\d{1,3})/g;
const VTT_TIMING_ANYWHERE = /^[ \t]*(?:\d+:)?\d{2}:\d{2}\.\d{3}[ \t]*-->/m;
const ASS_SECTION = /^\[(?:script info|events)\][ \t]*$/im;
const VTT_NAME = /\.vtt(?:[?#]|$)/i;

/** Which supported format `text` is, from its content alone (a file name or URL can lie), or null. A file
 *  that opens with markup (an HTML error page, an XML document) is never a subtitle, whatever it holds. */
export function subtitleFormat(text: string): SubtitleFormat | null {
  const head = withoutLeadingMark(text);
  if (head.startsWith("<")) return null;
  if (/^WEBVTT(?:[ \t\r\n]|$)/.test(head)) return "vtt";
  // A script heading quoted inside an earlier timed cue is part of that cue.
  const script = head.search(ASS_SECTION);
  const timing = head.search(SRT_TIMING_ANYWHERE);
  if (timing >= 0 && (script < 0 || timing < script)) return "srt";
  if (script >= 0) {
    const vtt = head.search(VTT_TIMING_ANYWHERE);
    if (vtt < 0 || script < vtt) return "ass";
  }
  return null;
}

function withoutLeadingMark(text: string): string {
  return text.replace(/^\uFEFF/, "").trimStart();
}

// ---- Parsing -----------------------------------------------------------------------------------------

/** Parse subtitle text into plain text cues sorted by start then end, or null when it is not SRT, WebVTT
 *  or ASS, holds NUL, is longer than the file bound, or has no usable cue. The content decides the format;
 *  `nameHint` (a file name or URL) only admits a WebVTT file that lacks its header, when the name ends in
 *  .vtt and the text has WebVTT timing lines. Cues that do not start at or after zero, end after they
 *  start, end within the cue timeline and keep some text are skipped. At most LINE_LIST_MAX_CUES are
 *  kept, the first ones in the file. */
export function parseSubtitle(text: string, nameHint?: string, check?: CueCheck): ParsedSubtitle | null {
  if (text.length > VIEWER_FILE_MAX_BYTES || text.includes("\u0000")) return null;
  const head = withoutLeadingMark(text);
  const format = subtitleFormat(head) ?? (headerlessVtt(head, nameHint) ? "vtt" : null);
  if (!format) return null;
  const lines = head.replace(/\r\n?/g, "\n");
  const found = format === "ass" ? assCues(lines, check) : blockCues(lines, check);
  return found.length ? { format, cues: [...found].sort((a, b) => a.startMs - b.startMs || a.endMs - b.endMs) } : null;
}

function headerlessVtt(head: string, nameHint: string | undefined): boolean {
  return nameHint !== undefined && VTT_NAME.test(nameHint) && !head.startsWith("<") && VTT_TIMING_ANYWHERE.test(head);
}

const VTT_METADATA_BLOCK = /^(?:WEBVTT|NOTE|STYLE|REGION)(?:[ \t]|$)/;

/** SRT and WebVTT share one block grammar: blocks separated by blank lines, an optional index or cue id,
 *  a timing line, then the cue text. WebVTT header, NOTE, STYLE and REGION blocks are skipped whole. */
function blockCues(text: string, check?: CueCheck): Cue[] {
  const found: Cue[] = [];
  for (const block of text.split(/\n[ \t]*\n/)) {
    if (!block.trim()) continue;
    if (found.length >= LINE_LIST_MAX_CUES) {
      if (check) check.complete = false;
      break;
    }
    const lines = block.split("\n");
    if (VTT_METADATA_BLOCK.test(lines[0].trim())) {
      if (check && lines.some(line => line.includes("-->") && cueTiming(line))) check.complete = false;
      continue;
    }
    const at = lines.findIndex((line) => line.includes("-->"));
    const timing = at < 0 ? null : cueTiming(lines[at], check);
    const cue = timing && validCue(timing.startMs, timing.endMs, plainCueText(lines.slice(at + 1)));
    // Playback may skip malformed blocks. Sidecars must never silently lose or merge them.
    if (check && (!cue || at > 1 ||
        lines.slice(at + 1).some(line => line.includes("-->") && cueTiming(line)))) check.complete = false;
    if (cue) found.push(cue);
  }
  return found;
}

const TIMESTAMP = /^(?:(\d+):)?(\d{1,2}):(\d{1,2})[,.](\d{1,3})$/;

/** "start --> end", where end may be followed by WebVTT cue settings. Hours are optional. */
function cueTiming(line: string, check?: CueCheck): { startMs: number; endMs: number } | null {
  const arrow = line.indexOf("-->");
  const startMs = timestampMs(line.slice(0, arrow), check);
  const endMs = timestampMs(line.slice(arrow + 3).trim().split(/[ \t]+/)[0], check);
  return startMs === null || endMs === null ? null : { startMs, endMs };
}

function timestampMs(value: string, check?: CueCheck): number | null {
  const match = TIMESTAMP.exec(value.trim());
  if (!match) return null;
  const [, hours = "0", minutes, seconds, fraction] = match;
  if (check && (+minutes >= 60 || +seconds >= 60)) check.complete = false;
  return ((Number(hours) * 60 + Number(minutes)) * 60 + Number(seconds)) * 1000 + Number(fraction.padEnd(3, "0"));
}

// A tag or block never spans another opener, so no start position scans past the next one: a long line of
// unclosed openers in an untrusted file is read in linear time, never once per opener.
const OVERRIDE_BLOCK = /\{\\[^{}]*\}/g;
const ASS_OVERRIDE = /\{[^{}]*\}/g;
const ENTITY = /&(amp|lt|gt|quot|apos|#39|nbsp|lrm|rlm);/g;
const ENTITY_TEXT: Readonly<Record<string, string>> = {
  amp: "&", lt: "<", gt: ">", quot: '"', apos: "'", "#39": "'", nbsp: " ", lrm: "\u200e", rlm: "\u200f",
};

/** SRT and WebVTT cue text as plain text: tags (<i>, <font>, <v Bob>, <c.x>, timestamps) and ASS-style
 *  override blocks ({\an8}) removed, then the common entities decoded in one pass, so "&lt;b&gt;" stays
 *  the literal text "<b>". Blank lines are dropped. */
export function plainCueText(lines: string[]): string {
  return lines
    .map((line) => withoutMarkupTags(line).replace(OVERRIDE_BLOCK, "").replace(ENTITY, (_, name: string) => ENTITY_TEXT[name]).trim())
    .filter((line) => line.length > 0)
    .join("\n");
}

/** SRT and WebVTT tags removed in one pass over the line: each ">" closes the nearest open "<" and drops it
 *  with everything after it. A tag split by another ("<i<b>>") goes too, the same result as removing
 *  "<...>" until nothing changes, without rescanning, so deep nesting in an untrusted file stays linear.
 *  A "<" that never closes stays as text. */
function withoutMarkupTags(line: string): string {
  const kept: string[] = [];
  const open: number[] = [];
  for (const ch of line) {
    if (ch === "<") {
      open.push(kept.length);
      kept.push(ch);
      continue;
    }
    const start = ch === ">" ? open.pop() : undefined;
    if (start === undefined) kept.push(ch);
    else kept.length = start;
  }
  return kept.join("");
}

function validCue(startMs: number, endMs: number, text: string): Cue | null {
  const timed = Number.isInteger(startMs) && Number.isInteger(endMs) && startMs >= 0 && endMs > startMs && endMs <= CUE_TIMELINE_MAX_MS;
  return timed && text.length > 0 ? { startMs, endMs, text } : null;
}

const ASS_DEFAULT_FIELDS = ["layer", "start", "end", "style", "name", "marginl", "marginr", "marginv", "effect", "text"];
const ASS_TIME = /^(\d+):(\d{1,2}):(\d{1,2})(?:[.,](\d{1,3}))?$/;

/** ASS/SSA: the Dialogue lines of the [Events] section, in the field order its Format line names. */
function assCues(text: string, check?: CueCheck): Cue[] {
  let fields = ASS_DEFAULT_FIELDS;
  let inEvents = false;
  const found: Cue[] = [];
  for (const raw of text.split("\n")) {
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
    if (found.length >= LINE_LIST_MAX_CUES) {
      if (check) check.complete = false;
      break;
    }
    const cue = assCue(entry[2], fields, check);
    if (check && !cue) check.complete = false;
    if (cue) found.push(cue);
  }
  return found;
}

/** One Dialogue value. Text is the last field and keeps its commas; override blocks ({...}) are dropped,
 *  \h is a space, \N and \n break lines. Everything else, "<" included, is literal text in ASS. */
function assCue(value: string, fields: string[], check?: CueCheck): Cue | null {
  const textAt = fields.indexOf("text");
  const parts = value.split(",");
  if (textAt !== fields.length - 1 || parts.length < fields.length) return null;
  const start = assTimeMs(parts[fields.indexOf("start")], check);
  const end = assTimeMs(parts[fields.indexOf("end")], check);
  if (start === null || end === null) return null;
  const text = parts
    .slice(textAt)
    .join(",")
    .replace(ASS_OVERRIDE, "")
    .replace(/\\h/g, " ")
    .split(/\\[Nn]/)
    .map((line) => line.trim())
    .filter((line) => line.length > 0)
    .join("\n");
  return validCue(start, end, text);
}

function assTimeMs(value: string | undefined, check?: CueCheck): number | null {
  const match = ASS_TIME.exec((value ?? "").trim());
  if (!match) return null;
  const [, hours, minutes, seconds, fraction = "0"] = match;
  if (check && (+minutes >= 60 || +seconds >= 60)) check.complete = false;
  return ((Number(hours) * 60 + Number(minutes)) * 60 + Number(seconds)) * 1000 + Number(fraction.padEnd(3, "0"));
}

// ---- Retiming ----------------------------------------------------------------------------------------

/** A new cue list timed as shown = cue x ratio + hand. The ratio maps both edges with one integer floor, so
 *  cues that touch keep touching (a 1 ms cue keeps 1 ms); the hand value, rounded to the 0.1 s grid, then
 *  moves both edges by exactly its tenths. A cue moved before zero keeps its times and simply never
 *  shows. Text, order and count are unchanged. Null (the whole choice refused) when an input cue does not
 *  start at or after zero and end after it starts, a retimed cue ends past CUE_TIMELINE_MAX_MS, or the
 *  hand value is not a number or lies past HAND_MAX_ABS_S. */
export function retimeCues(cues: readonly Cue[], ratio: FrameRatio | null, handSeconds: number): Cue[] | null {
  if (!Number.isFinite(handSeconds)) return null;
  const handTenths = Math.round(handSeconds * 10);
  if (Math.abs(handTenths) > HAND_MAX_ABS_S * 10) return null;
  const shiftMs = handTenths * 100;
  const retimed: Cue[] = [];
  for (const cue of cues) {
    if (!Number.isInteger(cue.startMs) || !Number.isInteger(cue.endMs) || cue.startMs < 0 || cue.endMs <= cue.startMs) return null;
    const startMs = ratio ? scaledMs(cue.startMs, ratio) : cue.startMs;
    const endMs = ratio ? Math.max(scaledMs(cue.endMs, ratio), startMs + 1) : cue.endMs;
    if (endMs > CUE_TIMELINE_MAX_MS) return null;
    retimed.push({ startMs: startMs + shiftMs, endMs: endMs + shiftMs, text: cue.text });
  }
  return retimed;
}

/** floor(ms x numerator / denominator) in integers: the product stays exact (under 2^53) for every time a
 *  cue within the timeline bound can hold, so no floating point rounding can move a cue by 1 ms. */
function scaledMs(ms: number, ratio: FrameRatio): number {
  const product = ms * ratio.numerator;
  return (product - (product % ratio.denominator)) / ratio.denominator;
}

// ---- WebVTT for an app-attached <track> --------------------------------------------------------------

/** WebVTT for a <track>, or null when `text` is not SRT, WebVTT or ASS, or holds no usable ASS cue. */
export function subtitleTextToVtt(text: string): string | null {
  switch (subtitleFormat(text)) {
    case "vtt":
      return withoutLeadingMark(text);
    case "srt":
      return srtToVtt(text);
    case "ass": {
      const parsed = parseSubtitle(text);
      return parsed ? cuesToVtt(parsed.cues) : null;
    }
    default:
      return null;
  }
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

/** Plain text cues as WebVTT: every line escaped, so no cue text can open markup or a second cue. */
export function cuesToVtt(cues: readonly Cue[]): string {
  const blocks = cues.map((cue) => `${vttTime(cue.startMs)} --> ${vttTime(cue.endMs)}\n${cue.text.split("\n").map(escapeCueText).join("\n")}`);
  return "WEBVTT\n\n" + blocks.join("\n\n") + "\n";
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
