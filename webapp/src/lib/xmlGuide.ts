import { eventTag } from "./liveGuide";
import { canonicalJSONHashSync } from "./nativeProfileEvents";

type Texts = [language: string, text: string][];
type Show = { start: number; end: number; titles: Texts; descriptions: Texts; event?: boolean };
export type XmlListing = { key: string; names: Texts; shows: Show[] };
const MAX_BYTES = 1024 * 1024, MAX_CHANNELS = 512, MAX_SHOWS = 8192;
const bad = (): never => { throw new Error("Unsupported XMLTV guide"); };

export const guideLanguage = (value: string) => /^(?:[a-z]{2,3}(?:-[a-z0-9]{2,8}){0,3})?$/i.test(value);
export function preferredText(texts: Texts, language: string): string {
  const exact = language.toLowerCase(), base = exact.split("-")[0];
  return (exact && (texts.find(([lang]) => lang === exact) ?? texts.find(([lang]) => lang.split("-")[0] === base))?.[1])
    || texts[0]?.[1] || "";
}

function texts(value: unknown, limit: number): value is Texts {
  return Array.isArray(value) && value.length <= 16 && value.every(row =>
    Array.isArray(row) && row.length === 2 && typeof row[0] === "string" && guideLanguage(row[0]) &&
    typeof row[1] === "string" && !!row[1].trim() && row[1].length <= limit &&
    !/[\p{Cc}\u202a-\u202e\u2066-\u2069\uD800-\uDFFF]|:\/\/|(?:magnet|data|file|javascript):|(?:auth|token|api[_-]?key|password)=/iu.test(row[1]));
}

/** Recheck a stored import with the same limits. No path, provider ID, link, or markup is retained. */
export function validXmlGuide(rows: unknown): rows is XmlListing[] {
  let count = 0;
  const seen = new Set<string>();
  return Array.isArray(rows) && rows.length <= MAX_CHANNELS && rows.every(row => {
    if (!row || Object.keys(row).length !== 3 || typeof row.key !== "string" || !/^xml\.[a-f0-9]{64}$/.test(row.key) ||
        seen.has(row.key) || !texts(row.names, 160) || !row.names.length || !Array.isArray(row.shows) || !row.shows.length) return false;
    seen.add(row.key);
    let previous = -Infinity;
    return row.shows.every((show: Show) => {
      if (!show || ++count > MAX_SHOWS || Object.keys(show).length !== (typeof show.event === "boolean" ? 5 : 4) ||
          !Number.isSafeInteger(show.start) ||
          !Number.isSafeInteger(show.end) || show.start < previous || show.end <= show.start ||
          show.start < -30610224000000 || show.end > 253402300799999 || !texts(show.titles, 256) ||
          !show.titles.length || !texts(show.descriptions, 2048)) return false;
      previous = show.start;
      return true;
    });
  });
}

// No wall-clock guess on either side of a DST change. Reject rolled-over dates and offsets.
function instant(raw: string): number {
  const parts = /^([1-9]\d{3})(\d\d)(\d\d)([01]\d|2[0-3])([0-5]\d)([0-5]\d)\s*(?:UTC|GMT|Z|([+-])(\d\d)(\d\d))$/.exec(raw);
  if (!parts) return bad();
  const [, y, m, d, h, min, s, sign, hours = "0", minutes = "0"] = parts;
  const offset = 60 * Number(hours) + Number(minutes);
  const date = new Date(Date.UTC(+y, +m - 1, +d, +h, +min, +s));
  if (+minutes > 59 || offset > 840 || date.getUTCMonth() !== +m - 1 || date.getUTCDate() !== +d) return bad();
  return date.getTime() - (sign === "-" ? -offset : offset) * 60_000;
}

const entities: Record<string, string> = { amp: "&", lt: "<", gt: ">", quot: '"', apos: "'" };
function decode(text: string): string {
  return text.replace(/&(?:(amp|lt|gt|quot|apos|#\d{1,7}|#x[a-fA-F0-9]{1,6});)?/g, (_, name?: string) => {
    if (!name) return bad();
    if (name[0] !== "#") return entities[name];
    const point = name[1] === "x" ? parseInt(name.slice(2), 16) : Number(name.slice(1));
    return point <= 0x10ffff && (point >= 32 || [9, 10, 13].includes(point)) &&
      !(point >= 0xd800 && point <= 0xdfff) && point !== 0xfffe && point !== 0xffff ? String.fromCodePoint(point) : bad();
  });
}

/** A bounded XMLTV subset. Read text and timing fields directly, without a document,
 * resolving external identifiers or ever handing provider markup to the browser. */
export function parseXmlGuide(xml: string): XmlListing[] {
  if (xml.length > MAX_BYTES || new TextEncoder().encode(xml).length > MAX_BYTES ||
      /[\x00-\x08\x0b\x0c\x0e-\x1f\ufffe\uffff\uD800-\uDFFF]/u.test(xml)) return bad();
  const channels = new Map<string, XmlListing>();
  const copies = new Set<string>();
  const stack: { name: string; at: number; attrs: Map<string, string>; text: string }[] = [];
  const tag = /<(\/?)([a-zA-Z_][\w.-]{0,63})/y;
  const attr = /\s+([a-zA-Z_][\w.-]{0,63})\s*=\s*(?:"([^"<]{0,2048})"|'([^'<]{0,2048})')/y;
  const end = /\s*(\/?)>/y;
  const declaration = /^\uFEFF?<\?xml\s+version=(["'])1\.0\1(?:\s+encoding=(["'])utf-8\2)?(?:\s+standalone=(["'])(?:yes|no)\3)?\s*\?>/i;
  let pos = declaration.exec(xml)?.[0].length ?? 0, root = false, tags = 0, programmes = 0;
  let listing: XmlListing | undefined, show: Show | undefined;
  const close = () => {
    const entry = stack.pop();
    if (!entry) return bad();
    const { name, attrs, text } = entry;
    if (stack.length === 2 && listing) {
      // Keep the same category evidence as a provider schedule, including an explicit news veto.
      // The local record needs only the classification, never the original category string.
      if (show && name === "category" && show.event !== false) {
        const event = eventTag({}, text);
        if (event !== undefined) show.event = event;
      }
      const target = show ? name === "title" ? show.titles : name === "desc" ? show.descriptions : null
        : name === "display-name" ? listing.names : null;
      if (target && text.trim()) target.push([(attrs.get("lang") ?? "").toLowerCase(), text.trim().replace(/\s+/g, " ")]);
    } else if (stack.length === 1) {
      if (listing && show) {
        // Even an ignored field can distinguish two programmes. Prove the complete row repeats.
        const key = xml.slice(entry.at, pos);
        if (!copies.has(key)) listing.shows.push(show);
        copies.add(key);
      }
      listing = undefined;
      show = undefined;
    }
  };
  while (pos < xml.length) {
    const top = stack[stack.length - 1];
    if (xml.startsWith("<!--", pos)) {
      const stop = xml.indexOf("--", pos + 4);
      if (stop < 0 || xml[stop + 2] !== ">") return bad();
      pos = stop + 3;
      continue;
    }
    if (xml[pos] !== "<" || xml.startsWith("<![CDATA[", pos)) {
      const literal = xml[pos] === "<";
      const stop = literal ? xml.indexOf("]]>", pos + 9) : xml.indexOf("<", pos);
      if (literal && (!top || stop < 0)) return bad();
      const content = literal ? xml.slice(pos + 9, stop) : xml.slice(pos, stop < 0 ? xml.length : stop);
      if (!literal && content.includes("]]>")) return bad();
      const value = literal ? content : decode(content);
      if (stack.length < 3 && value.trim()) return bad();
      if (stack.length === 3) top.text += value;
      pos = stop < 0 ? xml.length : stop + (literal ? 3 : 0);
      continue;
    }
    const at = pos;
    tag.lastIndex = pos;
    const match = tag.exec(xml);
    if (!match || ++tags > 65536) return bad();
    const [, closing, name] = match;
    pos = tag.lastIndex;
    const attrs = new Map<string, string>();
    while (!closing) {
      attr.lastIndex = pos;
      const field = attr.exec(xml);
      if (!field) break;
      if (attrs.size >= 24 || attrs.has(field[1])) return bad();
      attrs.set(field[1], decode(field[2] ?? field[3]));
      pos = attr.lastIndex;
    }
    end.lastIndex = pos;
    const done = end.exec(xml);
    if (!done) return bad();
    pos = end.lastIndex;
    if (closing) {
      if (done[1] || name !== top?.name) return bad();
      close();
      continue;
    }
    if (stack.length >= 16 || (stack.length === 3 && ["title", "desc", "display-name", "category"].includes(top.name))) return bad();
    if (!top) {
      if (root || name !== "tv") return bad();
      root = true;
    } else if (stack.length === 1) {
      const id = attrs.get(name === "channel" ? "id" : "channel");
      if (!id || id.trim() !== id || id.length > 256) return bad();
      if (name === "channel") {
        if (channels.has(id) || channels.size >= MAX_CHANNELS) return bad();
        listing = { key: "xml." + canonicalJSONHashSync(id, "xmltv-channel-v1"), names: [], shows: [] };
        channels.set(id, listing);
      } else if (name === "programme") {
        listing = channels.get(id);
        if (!listing || ++programmes > MAX_SHOWS) return bad();
        show = { start: instant(attrs.get("start") ?? ""), end: instant(attrs.get("stop") ?? ""), titles: [], descriptions: [] };
      } else return bad();
    } else if (["channel", "programme", "tv"].includes(name)) return bad();
    stack.push({ name, at, attrs, text: "" });
    if (done[1]) close();
  }
  const rows = [...channels.values()].filter(row => row.shows.length);
  for (const row of rows) row.shows.sort((a, b) => a.start - b.start);
  return root && !stack.length && rows.length && validXmlGuide(rows) ? rows : bad();
}

export async function readGuideFile(file: File): Promise<XmlListing[]> {
  if (!Number.isSafeInteger(file.size) || file.size <= 0 || file.size > MAX_BYTES) return bad();
  const bytes = await file.arrayBuffer();
  if (bytes.byteLength !== file.size) return bad();
  return parseXmlGuide(new TextDecoder("utf-8", { fatal: true }).decode(bytes));
}
