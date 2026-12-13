// A deliberately small ZIP32 subset for subtitle responses. No extraction, range requests or
// filename-based format guessing. A bad member invalidates the whole reply before tracks attach.
const MIB = 1_048_576;
const MAX_ENTRIES = 32;
const MAX_ARCHIVE = 4 * MIB;
const MAX_EXPANSION = 100;

function check(ok: unknown): asserts ok {
  if (!ok) throw new Error("Unsupported subtitle archive");
}

export function zipSignature(data: Uint8Array): boolean {
  return data[0] === 0x50 && data[1] === 0x4b && (data[2] === 3 || data[2] === 5 || data[2] === 7);
}

const crcTable = Uint32Array.from({ length: 256 }, (_, i) => {
  let n = i;
  for (let bit = 0; bit < 8; bit++) n = (n >>> 1) ^ (n & 1 ? 0xedb88320 : 0);
  return n;
});

function crc32(bytes: Uint8Array): number {
  let n = -1;
  for (const byte of bytes) n = (n >>> 8) ^ crcTable[(n ^ byte) & 255];
  return ~n >>> 0;
}

async function inflate(data: Uint8Array, size: number, signal: AbortSignal): Promise<Uint8Array> {
  // Bound both each push into the browser's inflater and its actual output. A false directory
  // size must never turn into an unbounded read, even if the first chunk overruns it.
  let cursor = 0, used = 0;
  const input = new ReadableStream<Uint8Array<ArrayBuffer>>({
    pull(controller) {
      if (cursor >= data.length) controller.close();
      else controller.enqueue(data.slice(cursor, cursor += 512));
    },
  });
  const reader = input.pipeThrough(new DecompressionStream("deflate-raw"), { signal }).getReader();
  const output = new Uint8Array(size);
  try {
    while (true) {
      const { done, value } = await reader.read();
      check(!signal.aborted);
      if (done) break;
      check(value.length <= size - used);
      output.set(value, used);
      used += value.length;
    }
    check(used === size);
    return output;
  } finally {
    await reader.cancel().catch(() => undefined);
  }
}

function safeName(bytes: Uint8Array): string {
  check(bytes.length && bytes.length <= 240);
  const name = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(bytes).normalize("NFKC");
  check(!/[\p{Cc}\p{Cf}\\:%<>?*"|]/u.test(name));
  for (const part of name.replace(/\/$/, "").split("/")) {
    check(part && part.trim() === part && !part.endsWith(".") && !/^(con|prn|aux|nul|com\d|lpt\d)(\.|$)/i.test(part));
  }
  return name;
}

export interface SubtitleMember {
  name: string;
  bytes: Uint8Array;
  checksum: number;
}

export async function readSubtitleArchive(data: Uint8Array, signal: AbortSignal): Promise<SubtitleMember[]> {
  check(!signal.aborted && data.length >= 22 && data.length <= MAX_ARCHIVE);
  const view = new DataView(data.buffer, data.byteOffset, data.length);
  const u16 = (at: number) => view.getUint16(at, true);
  const u32 = (at: number) => view.getUint32(at, true);
  const extra = (at: number, length: number) => {
    const end = at + length;
    while (at < end) {
      // Only timestamps and Unix uid/gid. In particular no ZIP64 or alternate pathname.
      check(at + 4 <= end && [0x5455, 0x7875, 0x000a].includes(u16(at)));
      at += 4 + u16(at + 2);
    }
    check(at === end);
    return end;
  };
  const end = data.length - 22;
  check(u32(end) === 0x06054b50 && u32(end + 4) === 0 && u16(end + 20) === 0);
  const count = u16(end + 10), central = u32(end + 16);
  check(count > 0 && count <= MAX_ENTRIES && count === u16(end + 8) && central + u32(end + 12) === end);
  let at = central, local = 0, total = 0;
  const names = new Set<string>();
  const members: SubtitleMember[] = [];
  for (let i = 0; i < count; i++) {
    check(!signal.aborted && at + 46 <= end && u32(at) === 0x02014b50 && u16(at + 34) === 0);
    const flags = u16(at + 8), method = u16(at + 10), checksum = u32(at + 16);
    const packed = u32(at + 20), size = u32(at + 24), length = u16(at + 28);
    total += size;
    check(size <= MIB && total <= MAX_ARCHIVE && size <= MAX_EXPANSION * packed);
    check((method === 0 || method === 8) && (flags & ~(method === 8 ? 0x80e : 0x808)) === 0);
    const raw = data.subarray(at + 46, at + 46 + length);
    const name = safeName(raw), key = name.toLowerCase().replace(/\/$/, "");
    check(!names.has(key));
    names.add(key);
    const directory = name.endsWith("/"), type = u32(at + 38) >>> 28;
    check(type === 0 || type === (directory ? 4 : 8));
    check(directory ? size === 0 : size > 0 && /\.(srt|vtt|ass|ssa)$/i.test(name));

    // Require ordered, contiguous records. The two names, methods, sizes and CRCs must agree.
    check(u32(at + 42) === local && local + 30 <= central && u32(local) === 0x04034b50);
    check(u16(local + 6) === flags && u16(local + 8) === method && u16(local + 26) === length);
    check(raw.every((b, j) => b === data[local + 30 + j]));
    const start = extra(local + 30 + length, u16(local + 28));
    const payloadEnd = start + packed;
    check(payloadEnd <= central);
    const matches = (p: number) => u32(p) === checksum && u32(p + 4) === packed && u32(p + 8) === size;
    if (flags & 8) {
      check(matches(local + 14) || data.subarray(local + 14, local + 26).every(b => b === 0));
      const descriptor = payloadEnd + (u32(payloadEnd) === 0x08074b50 ? 4 : 0);
      check(descriptor + 12 <= central && matches(descriptor));
      local = descriptor + 12;
    } else {
      check(matches(local + 14));
      local = payloadEnd;
    }
    at = extra(at + 46 + length, u16(at + 30)) + u16(at + 32);
    check(at <= end);
    const payload = data.subarray(start, payloadEnd);
    const bytes = method === 0 ? payload : await inflate(payload, size, signal);
    check(bytes.length === size && crc32(bytes) === checksum && !zipSignature(bytes));
    if (!directory) members.push({ name, bytes, checksum });
  }
  check(local === central && at === end && members.length > 0);
  return members;
}

export interface SubtitleEpisode { season?: number; episode?: number }

/** A name can disprove a match, confirm it, or leave it for the viewer. Never use the title or
 *  the archive's ordinal as episode evidence. Require positive evidence in the file itself. */
export function memberMatch(
  name: string, episode: SubtitleEpisode | undefined, language: string, base: (tag: string) => string,
): "match" | "choose" | "exclude" {
  const stem = name.slice(0, name.lastIndexOf(".")).toLowerCase();
  const basename = stem.slice(stem.lastIndexOf("/") + 1);
  const season = episode?.season, number = episode?.episode;
  let episodeKnown = !episode;
  let afterEpisode = "";
  for (const part of stem.split("/")) {
    for (const m of part.matchAll(/(?:s(?:eason)?[ ._-]*(\d{1,3})[ ._-]*e(?:p(?:isode)?)?[ ._-]*(\d{1,4})|(?:^|\D)(\d{1,3})x(\d{1,4}))(?=\D|$)/g)) {
      if (!episode || (season !== undefined && +(m[1] ?? m[3]) !== season) ||
          (number !== undefined && +(m[2] ?? m[4]) !== number)) return "exclude";
      const tail = part.slice(m.index + m[0].length);
      if (part === basename) {
        episodeKnown = Number.isInteger(season) && Number.isInteger(number);
        afterEpisode ||= tail;
      }
      if (/^[ ._-]+(?:\d{3,4}[pi]|\d{3,4}x\d{3,4}|[48]k|(?:8|10|12)-?bit)\b/.test(tail)) continue;
      if (/^(?:[ ._]+\d|[ ._]*(?:e(?:p(?:isode)?)?|[+&-]|and|to)[ ._-]*(?:e(?:p(?:isode)?)?[ ._-]*)?\d)/.test(tail)) return "exclude";
    }
    for (const m of part.matchAll(/(?:^|[^a-z0-9])(?:s(?:eason)?[ ._-]*(\d{1,3})|e(?:p(?:isode)?)?[ ._-]*(\d{1,4}))(?=\D|$)/g)) {
      if (!episode || (m[1] && season !== undefined && +m[1] !== season) ||
          (m[2] && number !== undefined && +m[2] !== number)) return "exclude";
    }
  }
  const wanted = base(language);
  if (!wanted || wanted === "und" || wanted === "unknown") return "choose";
  // A title word alone is not a language tag. Accept a language directory or a filename
  // suffix, including regional tags, and require all recognised suffixes to agree.
  const recognised = (lang: string) => lang === wanted || /^(en|es|fr|de|it|pt|ru|ja|ko|zh|hi|ar)$/.test(lang);
  const tags = stem.split("/").slice(0, -1)
    .filter(part => /^[a-z]+(?:[-_](?:[a-z]{2}|latn|hans|hant))?$/.test(part)).map(base);
  const words = (value: string) => value.split(/[^a-z0-9]+/).filter(Boolean);
  const suffix = words(basename);
  while (suffix.length) {
    const token = suffix.pop()!;
    if (/^(forced|sdh|cc|us|gb|ca|br|mx|au|latn|hans|hant)$/.test(token) && token !== wanted) continue;
    if (!recognised(base(token))) break;
    tags.push(base(token));
  }
  // An earlier conflicting tag can disprove a suffix (en.cutA.fr), but a matching
  // word in the episode title never proves the language on its own.
  const earlier = words(afterEpisode).map(base);
  if ([...tags, ...earlier].some(lang => recognised(lang) && lang !== wanted)) return "exclude";
  return episodeKnown && tags.includes(wanted) ? "match" : "choose";
}
