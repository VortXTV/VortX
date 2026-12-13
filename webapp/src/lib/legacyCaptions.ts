import { plainCueText, type Cue } from "./subtitleCues";
import { LINE_LIST_MAX_CUES, VIEWER_FILE_MAX_BYTES } from "./subtitleTimingContract";

// Visual-order files already have their letters laid out left to right. Only a viewer can tell
// these apart from ordinary logical text. Never infer the need for a repair from the language.
const RTL = /(?=\p{L})[\p{Script=Arabic}\p{Script=Hebrew}]/u;
const directional = /[\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]|&[lr]rm;/;
const mirrored: Record<string, string> = { "(": ")", ")": "(", "[": "]", "]": "[", "{": "}", "}": "{", "«": "»", "»": "«" };
const token = /<[^<>\n]{1,128}>|&(?:amp|lt|gt|quot|apos|#39|nbsp);|\p{Regional_Indicator}{2}|.\p{M}*\p{Emoji_Modifier}?(?:\u200d\p{Extended_Pictographic}\p{M}*\p{Emoji_Modifier}?)*/gu;
type Style = { open: string; close: string };
type Glyph = { value: string; styles: Style[] };

export function hasRtl(cues: readonly Cue[]): boolean {
  return cues.some(c => RTL.test(c.text));
}

// Keep marks with their base, formatting with its glyphs, and a Latin name or number sequence
// in reading order. A signed phone number or time can contain spaces, parentheses and punctuation.
function logicalLine(line: string): string {
  if (!RTL.test(line)) return line;
  const glyphs: Glyph[] = [];
  let styles: Style[] = [];
  for (const [value] of line.matchAll(token)) {
    if (value.startsWith("</")) {
      if (styles[styles.length - 1]?.close !== value) return line;
      styles = styles.slice(0, -1);
    } else if (value.startsWith("<")) {
      const tag = /^<(b|i|u|c)(?:\.[\w-]+)*>$/.exec(value);
      if (!tag || styles.length >= 8) return line; // karaoke timestamps, unknown or broken markup
      styles = [...styles, { open: value, close: "</" + tag[1] + ">" }];
    } else {
      if (value === "&" || value === ">") return line;
      glyphs.push({ value, styles });
    }
  }
  if (styles.length) return line;
  const ordered: Glyph[] = [];
  const punctuation = (glyph: Glyph) => ordered.push({ ...glyph, value: mirrored[glyph.value] ?? glyph.value });
  for (let i = glyphs.length - 1; i >= 0;) {
    if (RTL.test(glyphs[i].value)) { ordered.push(glyphs[i--]); continue; }
    // One non-RTL run. Its outer punctuation belongs to the surrounding RTL sentence.
    const end = i;
    while (i >= 0 && !RTL.test(glyphs[i].value)) i--;
    let a = i + 1, b = end;
    while (a <= b && !/[\p{L}\p{N}]/u.test(glyphs[a].value)) a++;
    while (b >= a && !/[\p{L}\p{N}]/u.test(glyphs[b].value)) b--;
    if (a <= b) {
      const numericStart = /\p{N}/u.test(glyphs[a].value), numericEnd = /\p{N}/u.test(glyphs[b].value);
      // Keep both sides of a group such as (F1) or (123) 456. A bracket paired across
      // Arabic or Hebrew belongs to the surrounding sentence and must still mirror.
      const openings: number[] = [];
      for (let j = i + 1; j <= end; j++) {
        const ch = glyphs[j].value;
        const left = openings[openings.length - 1];
        if ("([{«".includes(ch)) openings.push(j);
        else if (left !== undefined && mirrored[glyphs[left].value] === ch) {
          openings.pop();
          if (left < b && j > a) {
            a = Math.min(a, left);
            b = Math.max(b, j);
          }
        }
      }
      const prefix = numericStart ? /^[+#−\p{Sc}-]$/u : /^[+#$]$/;
      while (a > i + 1 && prefix.test(glyphs[a - 1].value)) a--;
      if (numericEnd) {
        while (b < end && /^[%٪‰\p{Sc}]$/u.test(glyphs[b + 1].value)) b++;
      }
    }
    for (let j = end; j > b; j--) punctuation(glyphs[j]);
    for (let j = a; j <= b; j++) ordered.push(glyphs[j]);
    for (let j = a - 1; j > i; j--) punctuation(glyphs[j]);
  }
  let out = "";
  for (const glyph of [...ordered, { value: "", styles: [] }]) {
    let shared = 0;
    while (shared < styles.length && styles[shared] === glyph.styles[shared]) shared++;
    for (let j = styles.length - 1; j >= shared; j--) out += styles[j].close;
    styles = glyph.styles;
    for (let j = shared; j < styles.length; j++) out += styles[j].open;
    out += glyph.value;
  }
  return out;
}

// TextTrackCueList is live. A reload may replace even one cue without changing the list or its length.
export function captureLegacyTarget(track: TextTrack) {
  const list = track.cues;
  if (!list?.length || list.length > LINE_LIST_MAX_CUES) return null;
  const identities = Array.from(list);
  return {
    track, list,
    current: () => track.cues === list && list.length === identities.length &&
      identities.every((cue, index) => list[index] === cue),
  };
}

/** Only the text of this app-owned track changes. Keep the browser's cue objects, IDs, layout,
 *  timestamps and styles, and always undo from originals instead of attempting a second reversal. */
export function repairLegacyCaptions(target: NonNullable<ReturnType<typeof captureLegacyTarget>>, original: readonly Cue[]) {
  const { list } = target;
  if (!target.current() || list.length !== original.length) return null;
  const cues = [...original];
  const edits: { cue: VTTCue; before: string; after: string }[] = [];
  let size = 0;
  for (let i = 0; i < list.length; i++) {
    const cue = list[i] as VTTCue;
    const before = cue?.text;
    if (typeof before !== "string" || (size += before.length) > VIEWER_FILE_MAX_BYTES) return null;
    if (before.length > 4096 || !RTL.test(before) || directional.test(before)) continue;
    if (plainCueText(before.split("\n")) !== original[i].text) return null;
    const after = before.replace(/[^\r\n\u2028\u2029]+/gu, logicalLine);
    if (after === before) continue;
    edits.push({ cue, before, after });
    cues[i] = { ...original[i], text: plainCueText(after.split("\n")) };
  }
  if (!edits.length) return null;
  // A browser can silently refuse a setter, or throw on one cue after accepting others.
  // Keep a failed manual edit retryable. On teardown recover every writable original.
  function write(target: "before" | "after", rollback: boolean): boolean {
    let complete = true;
    for (const edit of edits) {
      try {
        if (edit.cue.text !== edit[target]) edit.cue.text = edit[target];
        if (edit.cue.text === edit[target]) continue;
      } catch { /* A retired cue can be read-only. */ }
      complete = false;
      if (rollback) {
        write(target === "after" ? "before" : "after", false);
        break;
      }
    }
    return complete;
  }
  if (!write("after", true)) return null;
  return { target, cues, restore: (retryable = false) => write("before", retryable) };
}
