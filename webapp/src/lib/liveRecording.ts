import type { Loader, LoaderCallbacks, LoaderConfiguration, LoaderContext } from "hls.js";
import { recordingHeaders } from "./liveGuide";
import { directAddress } from "./playerReceiver";
import { readCappedBytes } from "./responseBytes";

export const SEGMENT_LIMIT = 16 * 1024 * 1024;
const PLAYLIST_LIMIT = 256 * 1024;
const PLAYLIST_TYPES = new Set(["application/vnd.apple.mpegurl", "application/x-mpegurl", "audio/mpegurl", "audio/x-mpegurl"]);
type Segment = { seq: number; duration: number; url: string; start?: number };
export type LocalPart = { seq: number; duration: number; data: Uint8Array; start?: number };
export type RecordingWindow = (start?: number, end?: number) => boolean;

function requireMedia(ok: unknown): asserts ok {
  if (!ok) throw new Error("Live recording unavailable");
}

// Limit this path to simple, public-looking station paths. Never replay a configured
// playlist address, URL parameter, cross-origin segment or opaque account path.
function simplePath(path: string): boolean {
  const parts = path.slice(1).split("/");
  if (parts.length !== 1 && (parts.length !== 2 || !/^(?:live|hls|tv|channels?|streams?|media|segments?)$/i.test(parts[0]))) return false;
  return parts.every(part => /^[A-Za-z0-9_-][A-Za-z0-9._-]{0,39}$/.test(part) &&
    !part.includes("..") && !/(?:^|[._-])(?:auth|token|key|pass(?:word)?|sig|secret|session|user)(?:[._-]|$)/i.test(part) &&
    !/[a-z0-9]{24}/i.test(part));
}

export function recordingAddress(url: string): boolean {
  return directAddress(url) === url && url.endsWith(".m3u8") && simplePath(new URL(url).pathname);
}

/** Only a media playlist with whole, unencrypted, independently addressed transport
 * segments is supported. Unknown directives, including future key formats, fail closed. */
export function parseLive(text: string, url: string) {
  requireMedia(recordingAddress(url) && text.length <= PLAYLIST_LIMIT && !/[^\x20-\x7e\r\n]/.test(text));
  const lines = text.split(/\r?\n/);
  requireMedia(lines.shift() === "#EXTM3U");
  const segments: Segment[] = [], used = new Set<string>();
  let target = 0, sequence = -1, duration = 0;
  let clock: number | undefined, stamped = false;
  for (const line of lines) {
    if (!line) continue;
    if (/^#EXT-X-TARGETDURATION:[1-9]\d?$/.test(line)) {
      requireMedia(!target && !duration && !segments.length);
      target = Number(line.split(":")[1]);
      requireMedia(target <= 30);
    } else if (/^#EXT-X-MEDIA-SEQUENCE:\d+$/.test(line)) {
      requireMedia(sequence === -1 && !duration && !segments.length);
      sequence = Number(line.split(":")[1]);
    } else if (/^#EXTINF:\d+(?:\.\d{1,6})?,$/.test(line)) {
      requireMedia(!duration && sequence >= 0);
      duration = Number(line.slice(8, -1));
      requireMedia(duration >= 0.5 && Math.round(duration) <= target);
    } else if (line.startsWith("#EXT-X-PROGRAM-DATE-TIME:")) {
      const raw = line.slice("#EXT-X-PROGRAM-DATE-TIME:".length), time = Date.parse(raw);
      requireMedia(!stamped && /^\d{4}-\d\d-\d\dT(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.\d+)?(?:Z|[+-]\d\d:\d\d)$/.test(raw) &&
        Number.isFinite(time) && new Date(raw.slice(0, 10)).toISOString().startsWith(raw.slice(0, 10)) &&
        (clock === undefined || Math.abs(time - clock) <= 100));
      stamped = true;
      clock = time;
    } else if (/^#EXT-X-(?:VERSION:[1-7]|INDEPENDENT-SEGMENTS)$/.test(line)) {
      continue;
    } else {
      requireMedia(duration && segments.length < 1024 && Number.isSafeInteger(sequence) && line.endsWith(".ts") &&
        !line.startsWith("//") && !/[\s?#%\\@]|\.\.?\//.test(line));
      const address = new URL(line, url);
      requireMedia(address.origin === new URL(url).origin && simplePath(address.pathname) && !used.has(address.href));
      used.add(address.href);
      segments.push({ seq: sequence++, duration, url: address.href, ...(clock === undefined ? {} : { start: clock }) });
      if (clock !== undefined) clock += duration * 1000;
      stamped = false;
      duration = 0;
    }
  }
  requireMedia(segments.length && !duration && !stamped);
  return { target, segments };
}

// Accept a single clear programme. A sync byte and a .ts suffix alone do not
// establish a usable video stream. Check PSI bounds and CRC, prohibit conditional
// access descriptors, and check both transport and PES scrambling indicators.
export function clearTransport(data: Uint8Array): boolean {
  if (!data.length || data.length % 188 || data.length > SEGMENT_LIMIT) return false;
  const word = (at: number) => data[at] * 256 + data[at + 1];
  const descriptors = (at: number, end: number) => {
    while (at + 2 <= end) {
      if (data[at] === 9) return false;
      at += 2 + data[at + 1];
    }
    return at === end;
  };
  let map = -1, programme = -1, picture = false;
  const streams = new Map<number, boolean>();
  for (let i = 0; i < data.length; i += 188) {
    const pid = word(i + 1) & 8191, flags = data[i + 3], start = data[i + 1] & 64;
    if (data[i] !== 0x47 || data[i + 1] & 128 || flags & 192 || !(flags & 48) || pid === 1) return false;
    let at = i + 4;
    if (flags & 32) at += 1 + data[at];
    if (at > i + 188 || (!(flags & 16) && at !== i + 188)) return false;
    if (!(flags & 16) || pid === 8191 || pid === 17) continue; // null packets or service description
    if (at === i + 188) return false;
    if (pid === 0 || pid === map) {
      if (!start || data[at++] !== 0) return false;
      const end = at + 3 + (word(at + 1) & 4095);
      if (end > i + 188 || end < at + 16 || !(data[at + 5] & 1) || word(at + 6)) return false;
      let crc = -1;
      for (let n = at; n < end; n++) {
        crc ^= data[n] << 24;
        for (let bit = 0; bit < 8; bit++) crc = (crc << 1) ^ (crc >>> 31 ? 0x04c11db7 : 0);
      }
      if (crc || (end < i + 188 && data[end] !== 255)) return false;
      if (pid === 0) {
        const next = word(at + 10) & 8191;
        if (data[at] || end !== at + 16 || !word(at + 8) || next < 32 || next === 8191 ||
            (map >= 0 && (map !== next || programme !== word(at + 8)))) return false;
        map = next;
        programme = word(at + 8);
      } else {
        if (data[at] !== 2 || word(at + 3) !== programme) return false;
        let cursor = at + 12 + (word(at + 10) & 4095);
        if (cursor > end - 4 || !descriptors(at + 12, cursor)) return false;
        streams.clear();
        while (cursor < end - 4) {
          const type = data[cursor], stream = word(cursor + 1) & 8191;
          const next = cursor + 5 + (word(cursor + 3) & 4095);
          if (next > end - 4 || !descriptors(cursor + 5, next) || stream === map || stream < 32 ||
              stream === 8191 || streams.has(stream) || ![3, 4, 15, 27, 36].includes(type)) return false;
          streams.set(stream, type === 27 || type === 36);
          cursor = next;
        }
        if (![...streams.values()].includes(true)) return false;
      }
    } else {
      if (!streams.has(pid)) return false;
      if (!start) continue;
      if (at + 9 > i + 188 || word(at) || data[at + 2] !== 1 || (data[at + 6] & 0xf0) !== 0x80) return false;
      if (streams.get(pid)) {
        if ((data[at + 3] & 0xf0) !== 0xe0) return false;
        picture = true;
      }
    }
  }
  return picture;
}

export class LiveReader {
  private url: string;
  private signal: AbortSignal;
  private current: () => boolean;
  private permitted: RecordingWindow;
  private last = -1;
  private changed = 0;
  private target = 0;
  private seen = new Map<number, Segment>();

  constructor(url: string, signal: AbortSignal, current: () => boolean, permitted: RecordingWindow = () => true) {
    requireMedia(recordingAddress(url));
    this.url = url;
    this.signal = signal;
    this.current = current;
    this.permitted = permitted;
  }

  private check() { requireMedia(!this.signal.aborted && this.current()); }

  private async read(url: string, playlist: boolean) {
    this.check();
    const gate = new AbortController(), cancel = () => gate.abort();
    this.signal.addEventListener("abort", cancel, { once: true });
    const timeout = setTimeout(cancel, 15_000);
    try {
      const response = await fetch(url, { credentials: "omit", redirect: "error", cache: "no-store",
        referrerPolicy: "no-referrer", signal: gate.signal });
      const mime = response.headers.get("content-type")?.split(";")[0].trim().toLowerCase();
      const supported = playlist ? !!mime && PLAYLIST_TYPES.has(mime) : mime === "video/mp2t";
      if (!supported || response.status !== 200 || response.redirected || response.url !== url || response.type.startsWith("opaque") ||
          response.headers.has("location") ||
          response.headers.has("content-range") || !recordingHeaders(key => response.headers.get(key)) ||
          gate.signal.aborted || !this.current()) {
        void response.body?.cancel().catch(() => {});
        throw new Error("Incomplete media");
      }
      const bytes = await readCappedBytes(response, playlist ? PLAYLIST_LIMIT : SEGMENT_LIMIT, gate.signal);
      this.check();
      requireMedia(bytes?.length && !gate.signal.aborted);
      return bytes;
    } finally {
      clearTimeout(timeout);
      this.signal.removeEventListener("abort", cancel);
    }
  }

  async poll(accept: (part: LocalPart, target: number, loadMs: number) => Promise<void>): Promise<number> {
    const bytes = await this.read(this.url, true);
    const { segments, target } = parseLive(new TextDecoder("utf-8", { fatal: true }).decode(bytes), this.url);
    const edge = segments[segments.length - 1];
    requireMedia((!this.target || this.target === target) && edge.seq >= this.last && Date.now() >= this.changed);
    this.target = target;
    const previous = new Map([...this.seen].map(([seq, row]) => [row.url, seq]));
    for (const row of segments) {
      const old = this.seen.get(row.seq);
      requireMedia((!old || (old.url === row.url && old.duration === row.duration &&
        (old.start === undefined || row.start === undefined || Math.abs(old.start - row.start) <= 100))) &&
        (!previous.has(row.url) || previous.get(row.url) === row.seq));
    }
    // Start at the live edge. Do not download the provider's prior programme window.
    for (const row of this.last < 0 ? [edge] : segments) {
      if (row.seq <= this.last) continue;
      requireMedia(this.last < 0 || row.seq === this.last + 1);
      const end = row.start === undefined ? undefined : row.start + row.duration * 1000;
      requireMedia(this.permitted(row.start, end));
      const start = performance.now();
      const data = await this.read(row.url, false);
      const loadMs = performance.now() - start;
      this.check();
      requireMedia(this.permitted(row.start, end) && clearTransport(data));
      await accept({ seq: row.seq, duration: row.duration, start: row.start, data }, target, loadMs);
      this.check();
      this.last = row.seq;
      this.changed = Date.now();
    }
    for (const row of segments) this.seen.set(row.seq, row);
    for (const seq of this.seen.keys()) if (seq < this.last - 4095) this.seen.delete(seq);
    requireMedia(Date.now() - this.changed <= Math.max(10_000, target * 3000));
    return target;
  }
}

/** The rolling window never enters persistent storage. */
export class LiveRing {
  readonly parts: LocalPart[] = [];
  seconds = 0;
  bytes = 0;
  private maxSeconds: number;
  private maxBytes: number;

  constructor(seconds = 1800, bytes = 512 * 1024 * 1024) {
    this.maxSeconds = seconds;
    this.maxBytes = bytes;
  }

  push(part: LocalPart): void {
    const last = this.parts[this.parts.length - 1];
    requireMedia((!last || part.seq === last.seq + 1) && part.data.length <= this.maxBytes &&
      part.duration > 0 && part.duration <= this.maxSeconds);
    this.parts.push(part);
    this.seconds += part.duration;
    this.bytes += part.data.length;
    while (this.seconds > this.maxSeconds || this.bytes > this.maxBytes) {
      const retired = this.parts.shift()!;
      this.seconds -= retired.duration;
      this.bytes -= retired.data.length;
    }
  }

  read(seq: number) { return this.parts[seq - this.parts[0]?.seq]?.data; }
  clear() { this.parts.length = this.bytes = this.seconds = 0; }
}

export function replayPlaylist(parts: Pick<LocalPart, "seq" | "duration">[], target: number, live: boolean) {
  requireMedia(parts.length);
  return "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:" + target + "\n#EXT-X-MEDIA-SEQUENCE:" + parts[0].seq + "\n" +
    parts.map(p => "#EXTINF:" + p.duration + ",\nlocal-" + p.seq + ".ts\n").join("") + (live ? "" : "#EXT-X-ENDLIST\n");
}

/** hls.js loads the same in-memory timeline for delayed live playback and saved
 * programmes. No URL from this synthetic playlist can fall through to a network loader. */
export function recordingLoader(url: string, playlist: () => string,
  read: (seq: number) => Promise<Uint8Array | undefined>, current: () => boolean) {
  return class RecordingLoader implements Loader<LoaderContext> {
    context: LoaderContext | null = null;
    stats = { aborted: false, loaded: 0, total: 0, retry: 0, chunkCount: 0, bwEstimate: 0,
      loading: { start: 0, first: 0, end: 0 }, parsing: { start: 0, end: 0 }, buffering: { start: 0, first: 0, end: 0 } };
    abort() { if (!this.stats.loading.end) this.stats.aborted = true; }
    destroy() { this.abort(); this.context = null; }
    load(context: LoaderContext, _config: LoaderConfiguration, callbacks: LoaderCallbacks<LoaderContext>) {
      this.context = context;
      const stats = this.stats;
      stats.loading.start = performance.now();
      void Promise.resolve().then(async () => {
        requireMedia(current() && !stats.aborted);
        let data: string | ArrayBuffer;
        if ((context.type === "manifest" || context.type === "level") && context.url === url) data = playlist();
        else {
          const name = /local-(\d+)\.ts$/.exec(context.url)?.[0];
          requireMedia(context.type === "media-fragment" && name && context.url === new URL(name, url).href);
          const bytes = await read(Number(name.slice(6, -3)));
          requireMedia(bytes?.length);
          data = bytes.slice().buffer; // playback may transfer the buffer to its worker
        }
        requireMedia(current() && !stats.aborted);
        stats.loading.first = stats.loading.end = performance.now();
        stats.loaded = stats.total = typeof data === "string" ? data.length : data.byteLength;
        stats.chunkCount = 1;
        callbacks.onProgress?.(stats, context, data, null);
        if (!stats.aborted && current()) callbacks.onSuccess({ data, url: context.url, code: 200 }, stats, context, null);
      }).catch(() => {
        if (!stats.aborted) callbacks.onError({ code: 0, text: "Recording unavailable" }, context, null, stats);
      });
    }
  };
}
