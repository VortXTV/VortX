import { readCappedBytes } from "./responseBytes";
import { onSessionAuthority } from "./vault";
import { viewerLocal, viewerStorageChanged } from "./viewerLocal";
import type { MetaItem, Stream, Video } from "./types";

/** A viewer may allow one HTTPS origin for this tab and profile. The add-on,
 *  account, local backups and the downloaded WebVTT cannot choose a server. */
export function previewOrigin(raw: string): string | undefined {
  if (raw.length > 270) return;
  const parts = /^https:\/\/([a-zA-Z0-9.-]+)(?::([1-9]\d{0,4}))?\/?$/.exec(raw);
  if (!parts || Number(parts[2]) > 65535) return;
  const host = parts[1].toLowerCase();
  if (host.length > 253 || !/\.[a-z]{2,}$/.test(host) || /\.(?:localhost|local|internal|lan|home|onion|arpa)$/.test(host) ||
      !host.split(".").every(label => /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label))) return;
  try { return new URL(raw).origin; } catch { return; }
}

interface Grant {
  origin: string;
  current(): boolean;
  cancel: AbortController;
  // Only one verified, compressed sheet per grant. Never keep decoded images between plays.
  sheet?: { key: string; bytes: Uint8Array; index: NonNullable<ReturnType<typeof parseIndex>> };
}
let grant: Grant | undefined;
function revoke() {
  const old = grant;
  grant = undefined;
  if (old) { old.sheet = undefined; old.cancel.abort(); }
}
function permission() {
  if (grant && !grant.current()) revoke();
  return grant;
}

export function previewEditor(id: string, binding?: string) {
  // The same adult-only selection gate guards local picture previews.
  const owner = viewerLocal("saved-moments");
  if (!globalThis.crypto?.subtle || !owner || owner.id !== id || owner.binding !== binding) return;
  const initial = permission();
  return {
    enabled: !!initial,
    allow(raw: string) {
      const origin = previewOrigin(raw);
      if (!origin || initial || grant || !owner.current()) return false;
      const cancel = new AbortController();
      grant = { origin, current: owner.current, cancel };
      const storage = (event: StorageEvent) => { if (viewerStorageChanged(event)) revoke(); };
      const invalidate = () => { if (grant?.cancel === cancel) grant.sheet = undefined; };
      const off = onSessionAuthority(revoke);
      window.addEventListener("vortx:addons-changed", invalidate);
      window.addEventListener("vortx:profile-changed", revoke);
      window.addEventListener("pagehide", revoke);
      window.addEventListener("storage", storage);
      cancel.signal.addEventListener("abort", () => {
        off();
        window.removeEventListener("vortx:addons-changed", invalidate);
        window.removeEventListener("vortx:profile-changed", revoke);
        window.removeEventListener("pagehide", revoke);
        window.removeEventListener("storage", storage);
      }, { once: true });
      return true;
    },
    stop() {
      if (!initial || initial !== grant) return false;
      revoke();
      return true;
    },
  };
}

/** Apple VORTX-EDITION-V1 direct-file identity. Compare digests locally. Only
 *  the public title and exact episode numbers ever become path components. */
export function previewTarget(item: MetaItem, ep: Video | undefined, row: Stream) {
  const { id, type } = item;
  const { url, behaviorHints: hints } = row;
  const { videoHash, videoSize } = hints ?? {};
  if (!/^tt\d{7,10}$/.test(id) || !url || row.infoHash !== undefined || row.fileIdx !== undefined ||
      typeof videoHash !== "string" || !/^[\da-f]{16}$/i.test(videoHash) || /^0+$/.test(videoHash) ||
      typeof videoSize !== "number" || !Number.isSafeInteger(videoSize) || videoSize < 1) return;
  try {
    const address = new URL(url);
    if (!/^https?:$/.test(address.protocol) || address.username || address.password ||
        /\.(?:m3u8?|mpd)$/i.test(address.pathname)) return;
  } catch { return; }
  const { season, episode } = ep ?? {};
  let path: string;
  if (type === "movie" && !ep) path = "/movie/" + id;
  else if (type === "series" && ep && season !== undefined && episode !== undefined &&
      Number.isInteger(season) && season >= 0 && season <= 9999 &&
      Number.isInteger(episode) && episode > 0 && episode <= 99999 && ep.id === `${id}:${season}:${episode}`) {
    path = `/series/${id}/${season}/${episode}`;
  } else return;
  return {
    path,
    movie: type === "movie",
    edition: `video:${videoHash.toLowerCase()}:${videoSize}`,
    current: () => item.type === type && item.id === id && row.url === url &&
      (!ep || (ep.season === season && ep.episode === episode && ep.id === `${id}:${season}:${episode}`)) &&
      row.behaviorHints?.videoHash === videoHash && row.behaviorHints.videoSize === videoSize,
  };
}
export type PreviewTarget = NonNullable<ReturnType<typeof previewTarget>>;

async function digest(bytes: Uint8Array) {
  const result = await crypto.subtle.digest("SHA-256", bytes as BufferSource);
  return Array.from(new Uint8Array(result), n => n.toString(16).padStart(2, "0")).join("");
}

const stamp = /^(\d{2}):([0-5]\d):([0-5]\d)\.(\d{3})$/;
function milliseconds(time: string) {
  const match = stamp.exec(time);
  return match ? (+match[1] * 3600 + +match[2] * 60 + +match[3]) * 1000 + +match[4] : NaN;
}

/** Compare against the original sheet, never the last player that reused it. No cue or seek time is rescaled. */
export function matchesPreviewDuration(original: number, mounted: number, movie: boolean): boolean {
  return original >= 1 && original <= 86400 && mounted >= 1 && mounted <= 86400 &&
    Math.abs(original - mounted) <= (movie ? 300 : 150);
}

// Accept the exact web/Apple two-file format. Coordinates are data only. Even
// a perfectly valid VTT pointing to a different JPEG cannot start another read.
function parseIndex(bytes: Uint8Array, name: string, edition: string, duration: number, movie: boolean) {
  const raw = new TextDecoder("utf-8", { fatal: true }).decode(bytes).replace(/\r\n/g, "\n");
  const blocks = raw.trimEnd().split("\n\n", 403);
  if (blocks.length < 4 || blocks.length > 402 || blocks[0] !== "WEBVTT") return;
  const note = /^NOTE VORTX-EDITION-V1 ([\da-f]{64}) ([\da-f]{64})$/.exec(blocks[1]);
  if (!note || note[1] !== edition) return;
  const prefix = name + ".jpg#xywh=";
  const cues: { start: number; end: number; x: number; y: number }[] = [];
  let width = 0, height = 0, cols = 0, last = 0;
  for (const block of blocks.slice(2)) {
    const [range, tile, extra] = block.split("\n");
    if (extra !== undefined || range.length !== 29 || !tile?.startsWith(prefix)) return;
    const [start, end] = range.split(" --> ").map(milliseconds);
    if (start !== last || !(end > start)) return;
    const coords = /^(\d{1,4}),(\d{1,4}),(\d{1,4}),(\d{1,4})$/.exec(tile.substring(prefix.length));
    if (!coords) return;
    const [, x, y, w, h] = coords.map(Number);
    if (!w || w > 640 || !h || h > 360 || (width && (width !== w || height !== h))) return;
    width = w;
    height = h;
    cols = Math.max(cols, Math.floor(x / w) + 1);
    cues.push({ start, end, x, y });
    last = end;
  }
  const pixelsWide = cols * width, pixelsHigh = Math.ceil(cues.length / cols) * height;
  if (!matchesPreviewDuration(last / 1000, duration, movie) || pixelsWide > 8192 || pixelsHigh > 8192 ||
      pixelsWide * pixelsHigh > 400 * 320 * 180 ||
      cues.some(({ x, y }, i) => x !== (i % cols) * width || y !== Math.floor(i / cols) * height)) return;
  return { cues, width, height, pixelsWide, pixelsHigh, sha: note[2], duration: last / 1000 };
}

// Probe SOF dimensions before allocating decoded pixels. Reject EXIF orientation,
// alternate frame encodings and malformed segment lengths rather than guessing.
function jpegMatches(bytes: Uint8Array, width: number, height: number) {
  const word = (at: number) => (bytes[at] << 8) | bytes[at + 1];
  if (bytes.length < 16 || word(0) !== 0xffd8 || word(bytes.length - 2) !== 0xffd9) return false;
  let found = false;
  for (let at = 2; at + 4 < bytes.length;) {
    if (bytes[at++] !== 255) return false;
    while (bytes[at] === 255) at++;
    const marker = bytes[at++], size = word(at);
    if (size < 2 || at + size > bytes.length - 2) return false;
    if (marker === 0xda) return found;
    if (marker === 0xe1 && word(at + 2) === 0x4578) return false;
    if (marker >= 0xc0 && marker <= 0xcf && marker !== 0xc4) {
      if (found || ![0xc0, 0xc1, 0xc2].includes(marker) || size < 11 ||
          word(at + 3) !== height || word(at + 5) !== width) return false;
      found = true;
    }
    at += size;
  }
  return false;
}

async function read(url: string, mime: string, limit: number, signal: AbortSignal) {
  const res = await fetch(url, {
    method: "GET", mode: "cors", credentials: "omit", cache: "no-store", redirect: "error",
    referrerPolicy: "no-referrer", headers: { Accept: mime }, signal,
  });
  const length = res.headers.get("content-length");
  if (res.status !== 200 || res.redirected || res.url !== url || res.headers.has("content-range") ||
      res.headers.get("content-type")?.split(";")[0].trim().toLowerCase() !== mime ||
      (res.headers.get("content-encoding") ?? "identity").toLowerCase() !== "identity" ||
      (length !== null && (!/^\d+$/.test(length) || Number(length) > limit))) {
    void res.body?.cancel().catch(() => undefined);
    return;
  }
  const bytes = await readCappedBytes(res, limit, signal);
  if (bytes && (length === null || bytes.length === Number(length))) return bytes;
}

// Older TV browsers can decode a local blob even without ImageBitmap. Never
// assign a network address to an image element or attach it to the page.
async function decode(bytes: Uint8Array, signal: AbortSignal) {
  const blob = new Blob([bytes as BlobPart], { type: "image/jpeg" });
  if (typeof createImageBitmap === "function") {
    const image = await createImageBitmap(blob);
    return { image, width: image.width, height: image.height, close: () => image.close() };
  }
  const image = new Image();
  const url = URL.createObjectURL(blob);
  const close = () => image.removeAttribute("src");
  try {
    await new Promise<void>((resolve, reject) => {
      const fail = () => reject(new Error("Image unavailable"));
      image.onload = () => resolve();
      image.onerror = fail;
      signal.addEventListener("abort", fail, { once: true });
      image.src = url;
    });
    return { image, width: image.naturalWidth, height: image.naturalHeight, close };
  } finally {
    image.onload = image.onerror = null;
    URL.revokeObjectURL(url);
    if (signal.aborted) close();
  }
}

type Link = EventTarget & { type?: string };
const connection = () => (navigator as Navigator & { connection?: Link }).connection;

/** Created on hover or scrub, at most once per mounted file. A miss stays local.
 *  Network, decoder or policy failures never affect playback or local captures. */
export function hostedFrames(target: PreviewTarget, duration: number, current: () => boolean,
  repaint: () => void, hide: () => void, position: () => number | undefined, allowedTile: (start: number, end: number) => boolean,
  key: string | undefined, mountedDuration: () => number, cacheOnly = false) {
  const allowed = permission();
  if (!allowed || !target.current() || !Number.isFinite(duration) || duration < 1 ||
      duration > 86400 || !globalThis.crypto?.subtle) return;
  const saved = key && allowed.sheet?.key === key && matchesPreviewDuration(allowed.sheet.index.duration, duration, target.movie)
    ? allowed.sheet : undefined;
  const link = connection();
  const online = () => navigator.onLine !== false && link?.type !== "none";
  if (!saved && (cacheOnly || !online())) return;
  const controller = new AbortController(), signal = controller.signal;
  let image: Awaited<ReturnType<typeof decode>> | undefined;
  let index: ReturnType<typeof parseIndex>;
  const valid = () => !signal.aborted && (!index || matchesPreviewDuration(index.duration, mountedDuration(), target.movie)) &&
    allowed === permission() && current() && target.current();
  function changed() { if (!online()) dispose(); }
  function stopWatchingNetwork() {
    window.removeEventListener("offline", dispose);
    link?.removeEventListener?.("change", changed);
  }
  function dispose() {
    if (signal.aborted) return;
    clearTimeout(timer);
    controller.abort();
    allowed?.cancel.signal.removeEventListener("abort", dispose);
    stopWatchingNetwork();
    window.removeEventListener("vortx:addons-changed", dispose);
    if (image) { image.close(); image = undefined; hide(); }
  }
  allowed.cancel.signal.addEventListener("abort", dispose);
  window.addEventListener("vortx:addons-changed", dispose);
  const timer = setTimeout(dispose, 6000);
  const base = allowed.origin + target.path;
  function cueAt(time: number) {
    if (!index || !Number.isFinite(time) || time < 0 || time >= mountedDuration()) return;
    // Cues are contiguous from zero. Beyond the last one keep its image,
    // but check the whole interval to the pointer for hidden scenes.
    const cue = index.cues.find(tile => time * 1000 < tile.end) ?? index.cues[index.cues.length - 1];
    const end = time * 1000 < cue.end ? cue.end / 1000 : time + 0.001;
    if (allowedTile(cue.start / 1000, end)) return cue;
  }
  // Every asynchronous stage belongs to the current hover or drag, not its first timestamp.
  function needed() {
    const time = position();
    return time !== undefined && time >= 0 && time < mountedDuration() && valid() &&
      (index ? !!cueAt(time) : allowedTile(time, time + 0.001));
  }
  async function download() {
    window.addEventListener("offline", dispose);
    link?.addEventListener?.("change", changed);
    const edition = await digest(new TextEncoder().encode(target.edition));
    if (!online() || !needed()) return;
    // This server has one index per title or episode, with no duration in the path.
    const text = await read(base + ".vtt", "text/vtt", 256 * 1024, signal);
    if (!text || !online() || !needed()) return;
    index = parseIndex(text, target.path.split("/").pop()!, edition, duration, target.movie);
    if (!index || !needed()) return;
    const bytes = await read(base + ".jpg", "image/jpeg", 3 * 1024 * 1024, signal);
    stopWatchingNetwork();
    if (!bytes || !needed() || !jpegMatches(bytes, index.pixelsWide, index.pixelsHigh) ||
        await digest(bytes) !== index.sha || !needed()) return;
    return { index, bytes };
  }
  async function load() {
    const verified = saved ?? await download();
    if (!verified) return;
    index = verified.index;
    if (!needed()) return;
    const bitmap = await decode(verified.bytes, signal);
    if (!needed() || bitmap.width !== index.pixelsWide || bitmap.height !== index.pixelsHigh) {
      bitmap.close();
      return;
    }
    if (key && allowed && !saved) allowed.sheet = { key, ...verified };
    image = bitmap;
    repaint();
  }
  void load().catch(() => undefined).finally(() => { clearTimeout(timer); if (!image) dispose(); });
  return {
    decodingSaved: () => !!saved && !image && !signal.aborted,
    ready: () => !!image,
    tile(time: number) {
      if (!index || !image) return;
      if (!valid()) { dispose(); return; }
      const cue = cueAt(time);
      if (cue) return { image: image.image, x: cue.x, y: cue.y, width: index.width, height: index.height,
        start: cue.start / 1000, end: cue.end / 1000 };
    },
    dispose,
  };
}
