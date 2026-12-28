import type { OfflineViewer } from "./offlineViewer";

// Only this device has the files. No provider, player URL or account identifier
// belongs to the inventory. A separate store keeps progress updates inexpensive.
export interface OfflineItem {
  id: string;
  title: string;
  bytes: number;
  duration: number;
  position: number;
  savedAt: number;
  unavailable?: true;
}
interface Copy extends Omit<OfflineItem, "position"> { file: Blob; scope: string }
const uuid = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/;
const validId = /^[a-f0-9]{64}$/;
const failed = (): never => { throw new Error("unavailable"); };
function check(signal?: AbortSignal) {
  if (signal?.aborted) throw new DOMException("Cancelled", "AbortError");
}

export function videoTitle(raw: string): string {
  if (typeof raw !== "string" || raw.length > 160 || /[\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069<>@/\\?#=%&]/.test(raw) ||
      /(?:\b(?:bearer|token|secret|password|auth(?:orization)?|(?:set-)?cookie(?=\s*:)|api[-_]?key)\b|\b(?:www\.|[a-z0-9-]+\.(?:com|net|org|tv|io|app|invalid)\b)|\b[a-z][\w+.-]*:\S|[\w-]{25,}|[\w-]{6,}\.[\w-]{6,}\.[\w-]{6,})/i.test(raw)) return "Offline video";
  // Basic can also be part of a film title. Check for a credential pair
  // before adding a season label, and when reopening an already labelled row.
  for (const match of raw.matchAll(/\bbasic\s+([a-z0-9+_-]{2,})/gi)) {
    try {
      if (atob(match[1]).includes(":")) return "Offline video";
    } catch { /* An ordinary word can follow Basic. */ }
  }
  return raw.trim().replace(/\s+/g, " ") || "Offline video";
}

/** Exact public media paths only. Never turn a general add-on or proxy URL into a download. */
export function publicVideo(raw: string): boolean {
  try {
    const url = new URL(raw);
    return url.protocol === "https:" && url.origin === location.origin && !url.port &&
      raw === url.origin + url.pathname && /^[a-z0-9.-]+\.[a-z]{2,}$/i.test(url.hostname) &&
      !/\.(?:local|localhost|internal|lan|onion|arpa)$/i.test(url.hostname) &&
      /^\/(?:(?:public|assets|media|videos)\/)?[a-z0-9][a-z0-9._-]{0,95}\.(?:mp4|m4v)$/i.test(url.pathname) &&
      !/(?:token|auth|secret|password|key|signature|[a-z0-9]{24,})/i.test(url.pathname);
  } catch { return false; }
}

export async function freeSpace(): Promise<number | null> {
  try {
    const { quota, usage } = await navigator.storage.estimate();
    return typeof quota === "number" && typeof usage === "number" && Number.isSafeInteger(quota) &&
      Number.isSafeInteger(usage) && usage >= 0 && usage <= quota ? quota - usage : null;
  } catch { return null; }
}
async function capacity(bytes: number) {
  if (!Number.isSafeInteger(bytes) || bytes <= 0) failed();
  const space = await freeSpace();
  if (space !== null && space < bytes) throw new DOMException("Insufficient space", "QuotaExceededError");
}

/** The user's Save press is the only caller. Browser HTTP caches and credentials
 *  do not participate. Incomplete requests are cancelled before leaving the view. */
export async function readPublicVideo(raw: string, current: () => boolean, signal: AbortSignal) {
  const guard = () => { check(signal); if (!current() || !publicVideo(raw)) failed(); };
  guard();
  const response = await fetch(raw, { credentials: "omit", mode: "same-origin", redirect: "error",
    cache: "no-store", referrerPolicy: "no-referrer", signal });
  try {
    guard();
    const length = response.headers.get("content-length");
    if (response.status !== 200 || response.type !== "basic" || response.redirected || response.url !== raw ||
        response.headers.has("content-range") || response.headers.has("content-encoding") ||
        !/^video\/(?:mp4|x-m4v)(?:;|$)/i.test(response.headers.get("content-type") ?? "") ||
        !length || !/^\d+$/.test(length)) failed();
    await capacity(Number(length));
    guard();
    const file = await response.blob();
    guard();
    if (file.size !== Number(length)) failed();
    return file;
  } catch (error) {
    try { await response.body?.cancel(); } catch { /* Already consumed or cancelled. */ }
    throw error;
  }
}

/** Require a complete, standalone, non-fragmented MP4 with self-contained
 *  references. Inspect the index before allowing even a local video element to
 *  load it. Read only box headers and the bounded index, never decode the payload as text. */
export async function checkMP4(file: Blob, signal: AbortSignal) {
  let index = false, media = false, count = 0;
  for (let start = 0; start < file.size;) {
    check(signal);
    const head = new DataView(await file.slice(start, start + 16).arrayBuffer());
    if (head.byteLength < 8 || ++count > 128) failed();
    const type = String.fromCharCode(...new Uint8Array(head.buffer, 4, 4));
    const extended = head.getUint32(0) === 1;
    const size = extended ? Number(head.getBigUint64(8)) : head.getUint32(0);
    const prefix = extended ? 16 : 8;
    if (!Number.isSafeInteger(size) || size < prefix || size > file.size - start ||
        (!start ? type !== "ftyp" : !["free", "wide", "skip", "moov", "mdat"].includes(type))) failed();
    if (type === "ftyp" || type === "moov") {
      if (size > 32 * 1024 * 1024) failed();
      const text = new TextDecoder("latin1").decode(await file.slice(start + prefix, start + size).arrayBuffer());
      if (/encv|enca|pssh|sinf|schm|tenc|drms|drmi|senc|saiz|saio|cmov|mvex|urn |alis|rdrf|rmra|https?:\/\/|file:\/\//i.test(text)) failed();
      if (type === "moov") {
        if (index || !text.includes("vide") || !text.includes("stbl") || !text.includes("stsd") ||
            !/avc1|avc3|hvc1|hev1|av01|vp09/.test(text) || !text.includes("dref") ||
            !text.includes("url ") || /url (?!\0\0\0\x01)/.test(text)) failed();
        index = true;
      }
    }
    if (type === "mdat" && size > prefix) media = true;
    start += size;
  }
  check(signal);
  if (!index || !media) failed();
}

// Digest fixed-size blocks to bound peak memory, including for feature-length films.
async function fingerprint(file: Blob, guard: () => void) {
  const block = 4 * 1024 * 1024;
  const hashes = new Uint8Array(Math.ceil(file.size / block) * 32);
  for (let start = 0; start < file.size; start += block) {
    guard();
    const bytes = await file.slice(start, start + block).arrayBuffer();
    if (bytes.byteLength !== Math.min(block, file.size - start)) failed();
    hashes.set(new Uint8Array(await crypto.subtle.digest("SHA-256", bytes)), start / block * 32);
  }
  guard();
  return Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256", hashes)),
    byte => byte.toString(16).padStart(2, "0")).join("");
}

type Picture = Pick<HTMLVideoElement, "duration" | "videoWidth" | "videoHeight">;
async function playable(file: Blob, signal: AbortSignal, observed?: Picture) {
  const video = document.createElement("video");
  const url = URL.createObjectURL(file);
  video.muted = true;
  video.playsInline = true;
  video.disableRemotePlayback = true;
  video.disablePictureInPicture = true;
  video.preload = "auto";
  let timer = 0;
  let stop: () => void;
  try {
    return await new Promise<number>((resolve, reject) => {
      stop = () => reject(new Error("unsupported"));
      for (const event of ["encrypted", "waitingforkey", "webkitneedkey", "error"]) video.addEventListener(event, stop);
      signal.addEventListener("abort", stop, { once: true });
      timer = window.setTimeout(stop, 20000);
      video.onloadeddata = () => {
        const matches = !observed || (Math.abs(observed.duration - video.duration) < 0.25 &&
          observed.videoWidth === video.videoWidth && observed.videoHeight === video.videoHeight);
        if (matches && !signal.aborted && !video.mediaKeys && video.videoWidth > 0 && video.videoHeight > 0 &&
            Number.isFinite(video.duration) && video.duration > 0) resolve(video.duration);
        else stop();
      };
      video.src = url;
    });
  } finally {
    clearTimeout(timer);
    signal.removeEventListener("abort", stop!);
    video.onloadeddata = null;
    video.removeAttribute("src");
    video.load();
    URL.revokeObjectURL(url);
  }
}

const position = (value: number, duration: number) =>
  Number.isFinite(value) && value > 0 && value < duration ? value : 0;

export function offlineInventory(viewer: OfflineViewer) {
  const { key, scope } = viewer;
  // A newly created slot is never inferred from the profile ID. A stale tab
  // cannot follow a deleted and recreated viewer into its new directory.
  let slot = localStorage.getItem(key);
  function guard(signal?: AbortSignal) {
    check(signal);
    if (!viewer.current() || (slot !== null && !uuid.test(slot)) || localStorage.getItem(key) !== slot) failed();
  }
  function transaction<T>(write: boolean, body: (files: IDBObjectStore, places: IDBObjectStore,
    done: (value: T) => void) => void, signal?: AbortSignal): Promise<T> {
    guard(signal);
    if (!slot) failed();
    return new Promise((resolve, reject) => {
      const request = indexedDB.open(key + "." + slot, 1);
      let retired = false;
      let tx: IDBTransaction | undefined;
      const stop = () => {
        retired = true;
        try { tx?.abort(); } catch { /* Already complete. */ }
        reject(new Error("cancelled"));
      };
      const cleanup = () => signal?.removeEventListener("abort", stop);
      signal?.addEventListener("abort", stop, { once: true });
      request.onblocked = () => { cleanup(); stop(); };
      request.onerror = () => { cleanup(); reject(request.error); };
      request.onupgradeneeded = () => {
        try {
          guard(signal);
          if (retired) failed();
          request.result.createObjectStore("files", {keyPath: "id"});
          request.result.createObjectStore("places");
        } catch { request.transaction?.abort(); }
      };
      request.onsuccess = () => {
        const db = request.result;
        try {
          guard(signal);
          if (retired) failed();
          const active = tx = db.transaction(["files", "places"], write ? "readwrite" : "readonly");
          let value: T;
          active.oncomplete = () => {
            cleanup();
            try { guard(signal); resolve(value); } catch (error) { reject(error); }
          };
          active.onabort = () => { cleanup(); reject(active.error ?? new Error("unavailable")); };
          body(active.objectStore("files"), active.objectStore("places"), result => { value = result; });
        } catch (error) {
          cleanup();
          try { tx?.abort(); } catch { /* No outstanding transaction. */ }
          reject(error);
        } finally { db.close(); }
      };
    });
  }
  function receipt(row: Copy, place: number, listing = false): OfflineItem {
    const {id, title, bytes, duration, savedAt} = row;
    if (row.scope !== scope || typeof id !== "string" || !validId.test(id)) failed();
    if (videoTitle(title) !== title ||
        !(row.file instanceof Blob) || row.file.size !== bytes || row.file.type !== "video/mp4" ||
        !Number.isSafeInteger(bytes) || bytes <= 0 || !Number.isFinite(duration) || duration <= 0 ||
        !Number.isSafeInteger(savedAt) || !Number.isFinite(new Date(savedAt).getTime())) {
      if (!listing) failed();
      return { id, title: "Unavailable video", bytes: row.file instanceof Blob ? row.file.size : 0,
        duration: 0, savedAt: 0, position: 0, unavailable: true };
    }
    return {id, title, bytes, duration, savedAt, position: position(place, duration)};
  }

  return {
    async list(): Promise<OfflineItem[]> {
      guard();
      if (!slot) return [];
      const rows = await transaction<[Copy, number][]>(false, (files, places, done) => {
        const result: [Copy, number][] = [];
        const cursor = files.openCursor();
        cursor.onsuccess = () => {
          const row = cursor.result;
          if (!row) return done(result);
          const read = places.get(row.primaryKey);
          read.onsuccess = () => { result.push([row.value, read.result]); row.continue(); };
        };
      });
      guard();
      return rows.map(([file, place]) => receipt(file, place, true)).sort((a, b) => b.savedAt - a.savedAt);
    },
    async save(input: Blob, label: string, start: number, signal: AbortSignal, observed?: Picture) {
      const live = () => guard(signal);
      live();
      if (!(input instanceof Blob) || !/^(?:video\/(?:mp4|x-m4v))?$/i.test(input.type)) failed();
      await capacity(input.size);
      live();
      // Do not structured-clone a File: that also saves its original name.
      const file = input.slice(0, input.size, "video/mp4");
      await checkMP4(file, signal);
      live();
      const duration = await playable(file, signal, observed);
      const id = await fingerprint(file, live);
      live();
      const copy: Copy = {scope, id, file, bytes:file.size, title:videoTitle(label), duration, savedAt:Date.now()};
      if (slot === null) {
        const next = crypto.randomUUID();
        localStorage.setItem(key, next);
        slot = next;
      }
      await transaction<void>(true, (files, places) => {
        files.put(copy);
        places.put(position(start, duration), id);
      }, signal);
      live();
      return receipt(copy, start);
    },
    async open(id: string, signal: AbortSignal) {
      guard(signal);
      if (!validId.test(id)) failed();
      const [row, place] = await transaction<[Copy, number]>(false, (files, places, done) => {
        const copy = files.get(id), seek = places.get(id);
        seek.onsuccess = () => done([copy.result, seek.result]);
      }, signal);
      const item = receipt(row, place);
      if (item.id !== id || await fingerprint(row.file, () => guard(signal)) !== id) failed();
      await checkMP4(row.file, signal);
      guard(signal);
      return {item, file:row.file};
    },
    async resume(item: OfflineItem, seconds: number) {
      const {id, duration} = item;
      if (!validId.test(id)) failed();
      return transaction<void>(true, (files, places) => {
        const present = files.getKey(id);
        present.onsuccess = () => {
          if (present.result && viewer.current()) places.put(position(seconds, duration), id);
        };
      });
    },
    async remove(id: string) {
      if (!validId.test(id)) failed();
      return transaction<void>(true, (files, places) => { files.delete(id); places.delete(id); });
    },
    async clear() {
      guard();
      if (slot) await transaction<void>(true, (files, places) => { files.clear(); places.clear(); });
    },
  };
}
