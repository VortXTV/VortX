import type { OfflineViewer } from "./offlineViewer";
import { readTransfer } from "./playbackMeters";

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
  expected?: number;
  removed?: true;
  match?: { current: string | null; undo?: string | null };
}
interface Copy extends Omit<OfflineItem, "position" | "match"> { file: Blob; scope: string }
export type OfflineReview = import("./managedMedia").MediaReview | { state: "Changed"; verified: 0 };
const uuid = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/;
const validId = /^[a-f0-9]{64}$/;
// Keep the association separate from both the original Blob and its resume
// position. The entire store already follows this viewer's private file slot.
const linkKey = (id: string) => "match." + id;
function association(match: OfflineItem["match"]) {
  const key = (v: unknown) => v === null || (typeof v === "string" && validId.test(v));
  if (!match || !key(match.current) || (match.undo !== undefined && !key(match.undo))) return {};
  return { match: match.undo === undefined ? { current: match.current } : { current: match.current, undo: match.undo } };
}
const failed = (): never => { throw new Error("unavailable"); };
function check(signal?: AbortSignal) {
  if (signal?.aborted) throw new DOMException("Cancelled", "AbortError");
}

export function videoTitle(raw: string, kind: "offline" | "movie" = "offline"): string {
  const fallback = kind === "movie" ? "Movie" : "Offline video";
  if (typeof raw !== "string" || raw.length > 160 || /[\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069<>@/\\=%]/.test(raw) ||
      /(?:\b(?:www\.|[a-z0-9-]+\.(?:com|net|org|tv|io|app|invalid)\b)|\b[a-z][\w+.-]*:\S|[\w-]{25,}|[\w-]{6,}\.[\w-]{6,}\.[\w-]{6,})/i.test(raw)) return fallback;
  // Catalogues include real names like “The Secret Garden” and “Anna & the King”.
  // File labels use the stricter rule, including unqualified field names and query punctuation.
  if (kind === "offline" ? /[?#&]|\b(?:bearer|token|secret|password|auth(?:orization)?|(?:set-)?cookie(?=\s*:)|api[-_]?key)\b/i.test(raw)
      : /\b(?:bearer|token|password|auth(?:orization)?|api[-_]?key)\b|\b(?:(?:set-)?cookie|secret|signature|session[-_]?id)\s*:|[?&#]\w+[=:]|&(?:#\w+|sol|colon|equals);/i.test(raw)) return fallback;
  // Basic can also be part of a film title. Check for a credential pair
  // before adding a season label, and when reopening an already labelled row.
  for (const match of raw.matchAll(/\bbasic\s+([a-z0-9+_-]{2,})/gi)) {
    try {
      if (atob(match[1]).includes(":")) return fallback;
    } catch { /* An ordinary word can follow Basic. */ }
  }
  return raw.trim().replace(/\s+/g, " ") || fallback;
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
export async function readPublicVideo(raw: string, current: () => boolean, signal: AbortSignal,
  progress?: (percent: number, rate: string) => void) {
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
    const file = progress ? await readTransfer(response, Number(length), signal, (received, rate) => {
      guard();
      progress(Math.floor(100 * received / Number(length)), rate);
    }) : await response.blob();
    guard();
    if (file.size !== Number(length)) failed();
    return file;
  } catch (error) {
    try { await response.body?.cancel(); } catch { /* Already consumed or cancelled. */ }
    throw error;
  }
}

/** Require a complete, standalone, non-fragmented MP4 with self-contained
 *  references. Inspect the index before allowing even a local media element to
 *  load it. Read only box headers and the bounded index, never decode the payload as text. */
export async function checkMP4(file: Blob, signal: AbortSignal, kind: "video" | "audio" = "video") {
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
        const matches = kind === "audio" ? !text.includes("vide") && text.includes("soun") && /mp4a|alac/.test(text) :
          text.includes("vide") && /avc1|avc3|hvc1|hev1|av01|vp09/.test(text);
        if (index || !matches || !text.includes("stbl") || !text.includes("stsd") || !text.includes("dref") ||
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
      // The probe can only load the local object created for this copy.
      const local = new URL(url);
      if (local.protocol !== "blob:" || !local.href.startsWith("blob:" + location.origin + "/") ||
          local.search || local.hash) return stop();
      video.src = local.href;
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
  function receipt(row: Copy, place: number, listing = false, link?: OfflineItem["match"]): OfflineItem {
    const {id, title, bytes, duration, savedAt} = row;
    if (row.scope !== scope || typeof id !== "string" || !validId.test(id) ||
        ("removed" in row && row.removed !== true) || (!listing && row.removed)) failed();
    const removed = row.removed ? { removed: true as const } : {};
    if (videoTitle(title) !== title ||
        !(row.file instanceof Blob) || row.file.size !== bytes || row.file.type !== "video/mp4" ||
        !Number.isSafeInteger(bytes) || bytes <= 0 || !Number.isFinite(duration) || duration <= 0 ||
        !Number.isSafeInteger(savedAt) || !Number.isFinite(new Date(savedAt).getTime())) {
      if (!listing) failed();
      return { id, title: videoTitle(title), bytes: row.file instanceof Blob ? row.file.size : 0,
        duration: 0, savedAt: Number.isSafeInteger(savedAt) ? savedAt : 0, position: 0, unavailable: true,
        expected: Number.isSafeInteger(bytes) && bytes > 0 ? bytes : 0, ...removed, ...association(link) };
    }
    return {id, title, bytes, duration, savedAt, position: position(place, duration), ...removed, ...association(link)};
  }

  function readCopy(id: string, signal: AbortSignal, listing = false) {
    guard(signal);
    if (!validId.test(id)) failed();
    return transaction<{ item: OfflineItem; file: Blob }>(false, (files, places, done) => {
      const copy = files.get(id), seek = places.get(id), link = places.get(linkKey(id));
      link.onsuccess = () => {
        try {
          const row: Copy = copy.result;
          const item = receipt(row, seek.result, listing, link.result);
          if (item.id !== id) failed();
          done({ item, file: row.file });
        } catch { files.transaction.abort(); }
      };
    }, signal);
  }

  // Re-read the exact selected receipt in the same transaction as the edit.
  function edit(files: IDBObjectStore, places: IDBObjectStore, item: OfflineItem, signal: AbortSignal | undefined,
    change: (row: Copy) => void) {
    const copy = files.get(item.id), seek = places.get(item.id), link = places.get(linkKey(item.id));
    link.onsuccess = () => {
      try {
        guard(signal);
        const row: Copy = copy.result;
        if (JSON.stringify(receipt(row, seek.result, true, link.result)) !== JSON.stringify(item)) failed();
        change(row);
      } catch { files.transaction.abort(); }
    };
  }

  async function reviewCopy(item: OfflineItem, signal: AbortSignal) {
    if (item.removed) failed();
    const actual = await readCopy(item.id, signal, true);
    guard(signal);
    if (JSON.stringify(actual.item) !== JSON.stringify(item)) failed();
    if (item.unavailable) return item.bytes ? "Incomplete" : "Missing";
    const id = await fingerprint(actual.file, () => guard(signal));
    guard(signal);
    if (id !== item.id) return "Changed";
    await checkMP4(actual.file, signal);
    guard(signal);
    return "Verified";
  }

  async function prepare(input: Blob, signal: AbortSignal, observed?: Picture) {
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
    return { file, id, duration };
  }

  // The slot is opaque. One shared lock covers a local reader until playback
  // or verification stops. Fail closed on cleanup if cross-tab locks are absent.
  function exclusive<T>(work: () => Promise<T>) {
    guard();
    if (!slot || !navigator.locks?.request) failed();
    return navigator.locks.request("offline." + slot, { mode: "exclusive", ifAvailable: true }, lock => {
      if (!lock) failed();
      return work();
    });
  }

  return {
    canManage: typeof navigator.locks?.request === "function",
    async protect(signal: AbortSignal) {
      guard(signal);
      if (!slot) failed();
      if (!navigator.locks?.request) return async () => {};
      return new Promise<() => Promise<void>>((resolve, reject) => {
        const held = navigator.locks.request("offline." + slot, { mode: "shared", ifAvailable: true }, lock => {
          guard(signal);
          if (!lock) failed();
          return new Promise<void>(release => {
            signal.addEventListener("abort", () => release(), { once: true });
            resolve(() => held);
          });
        });
        void held.catch(reject);
      });
    },
    async list(includeRemoved = false): Promise<OfflineItem[]> {
      guard();
      if (!slot) return [];
      const rows = await transaction<OfflineItem[]>(false, (files, places, done) => {
        const result: OfflineItem[] = [];
        const cursor = files.openCursor();
        cursor.onsuccess = () => {
          const row = cursor.result;
          if (!row) return done(result);
          const read = places.get(row.primaryKey), link = places.get(linkKey(String(row.primaryKey)));
          link.onsuccess = () => {
            try {
              if (row.value.id !== row.primaryKey) failed();
              result.push(receipt(row.value, read.result, true, link.result));
              row.continue();
            } catch { files.transaction.abort(); }
          };
        };
      });
      guard();
      return rows.filter(row => includeRemoved || !row.removed)
        .sort((a, b) => b.savedAt - a.savedAt);
    },
    async save(input: Blob, label: string, start: number, signal: AbortSignal, observed?: Picture) {
      const live = () => guard(signal);
      const { file, id, duration } = await prepare(input, signal, observed);
      live();
      const copy: Copy = {scope, id, file, bytes:file.size, title:videoTitle(label), duration, savedAt:Date.now()};
      if (slot === null) {
        const next = crypto.randomUUID();
        localStorage.setItem(key, next);
        slot = next;
      }
      const write = () => transaction<OfflineItem>(true, (files, places, done) => {
        const previous = files.get(id), seek = places.get(id), link = places.get(linkKey(id));
        link.onsuccess = () => {
          try {
            live();
            if (previous.result) {
              if (!navigator.locks?.request || previous.result.scope !== scope || previous.result.removed) failed();
              done(receipt(copy, seek.result, false, link.result));
            } else {
              places.delete(linkKey(id));
              places.put(position(start, duration), id);
              done(receipt(copy, start));
            }
            files.put(copy);
          } catch { files.transaction.abort(); }
        };
      }, signal);
      const item = await (typeof navigator.locks?.request === "function" ? exclusive(write) : write());
      live();
      return item;
    },
    async open(id: string, signal: AbortSignal) {
      const opened = await readCopy(id, signal);
      if (await fingerprint(opened.file, () => guard(signal)) !== id) failed();
      await checkMP4(opened.file, signal);
      guard(signal);
      return opened;
    },
    reviewCopy,
    async relink(item: OfflineItem, choice: string | null, valid: (key: string) => boolean, signal: AbortSignal) {
      const current = item.match?.current ?? null;
      const next = choice === "undo" ? item.match?.undo : choice;
      if (next === undefined || next === current || (next !== null && !validId.test(next))) failed();
      await exclusive(async () => {
        if (await reviewCopy(item, signal) !== "Verified") failed();
        await transaction<void>(true, (files, places) => edit(files, places, item, signal, () => {
          // A listing can be replaced during a long fingerprint check.
          if (next && !valid(next)) failed();
          guard(signal);
          if (choice === "undo" && !next) places.delete(linkKey(item.id));
          else places.put(choice === "undo" ? { current: next } : { current: next, undo: current }, linkKey(item.id));
        }), signal);
      });
    },
    async reconnect(item: OfflineItem, input: File, signal: AbortSignal) {
      guard(signal);
      if (item.removed || !validId.test(item.id) || !/\.(?:mp4|m4v)$/i.test(input.name)) failed();
      const { file, id, duration } = await prepare(input, signal);
      if (id !== item.id) failed();
      await exclusive(async () => {
        if (await reviewCopy(item, signal) === "Verified") failed();
        await transaction<void>(true, (files, places) => edit(files, places, item, signal, row => {
          const restored: Copy = { scope, id, file, bytes: file.size, duration,
            title: videoTitle(row.title), savedAt: Date.now() };
          files.put(restored);
        }), signal);
      });
    },
    async inspect(item: OfflineItem, signal: AbortSignal): Promise<OfflineReview> {
      guard(signal);
      if (item.removed) failed();
      try {
        const state = await reviewCopy(item, signal);
        if (state === "Verified") return { state: "Complete", verified: item.bytes };
        return { state: state === "Incomplete" ? "Partial" : state, verified: 0 };
      } catch {
        guard(signal);
        return { state: "Unchecked", verified: 0 };
      }
    },
    async resume(item: OfflineItem, seconds: number) {
      const {id, duration} = item;
      if (!validId.test(id)) failed();
      return transaction<void>(true, (files, places) => {
        const present = files.get(id);
        present.onsuccess = () => {
          if (present.result?.scope === scope && !present.result.removed && present.result.savedAt === item.savedAt &&
              viewer.current()) places.put(position(seconds, duration), id);
        };
      });
    },
    async manage(items: OfflineItem[], action: "remove" | "restore" | "purge", signal?: AbortSignal) {
      guard(signal);
      if (!items.length || !["remove", "restore", "purge"].includes(action) ||
          items.some(row => !validId.test(row.id) || !!row.removed !== (action !== "remove"))) failed();
      // Compare the exact confirmed rows in the same transaction. A later save
      // or a changed position invalidates the request, including Remove all.
      await exclusive(() => transaction<void>(true, (files, places) => {
        for (const item of items) edit(files, places, item, signal, row => {
          if (action === "purge") { files.delete(item.id); places.delete(item.id); places.delete(linkKey(item.id)); }
          else {
            if (action === "restore") delete row.removed;
            else row.removed = true;
            files.put(row);
          }
        });
      }, signal));
    },
  };
}
