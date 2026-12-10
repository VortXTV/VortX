import type { Stream } from "./types";

// What this browser remembers about usenet releases an add-on serves as direct links: a link that could not
// be loaded at all (dead, for 30 days) and a link that played (for 14 days). The ranker lists known-dead rows
// last and labels both kinds; nothing is ever hidden. The browser cannot open NZB rows itself, so only the
// add-on's direct usenet links are remembered here.
//
// Per profile and per browser, never synced. Only digests are saved: a link can carry an indexer or add-on
// key, so neither the link nor its host is ever written.

export type UsenetVerdict = "dead" | "played";

export const RELEASE_STORE_KEY = "vortx.web.usenetReleases.v1";
export const DEAD_LIFETIME_MS = 30 * 86_400_000;
export const PLAYED_LIFETIME_MS = 14 * 86_400_000;
/** How many links are kept, newest first. */
export const RELEASE_CAPACITY = 400;

/** The subset of Web Storage the memory uses. */
export interface ReleaseStorage {
  getItem(key: string): string | null;
  setItem(key: string, value: string): void;
  removeItem(key: string): void;
}

/** A captured view the ranker reads. */
export interface ReleaseSnapshot {
  readonly isEmpty: boolean;
  verdict(stream: Stream): UsenetVerdict | null;
}

/** One browser's memory for the active profile. */
export interface ReleaseMemory {
  snapshot(): ReleaseSnapshot;
  /** The link could not be loaded at all. */
  recordDead(stream: Stream): void;
  /** The link played: a dead verdict for it no longer holds. */
  recordPlayed(stream: Stream): void;
  forgetAll(): void;
}

/** One remembered link: d(ead) or p(layed), and when. */
interface SavedVerdict {
  v: "d" | "p";
  at: number;
}

export const EMPTY_RELEASES: ReleaseSnapshot = { isEmpty: true, verdict: () => null };

const USENET_MARK = /(?<![a-z0-9])(?:usenet|nzb|newznab|easynews)(?![a-z0-9])/;

/** A direct HTTP(S) link an add-on serves from usenet (its name or title says so). */
export function isUsenetDirect(stream: Stream): boolean {
  if (!stream.url || !/^https?:\/\//i.test(stream.url)) return false;
  const text = [stream.name, stream.title, stream.description, stream.behaviorHints?.filename]
    .filter(Boolean)
    .join(" ")
    .toLowerCase();
  return USENET_MARK.test(text);
}

/** The saved form of a link: two independent 32-bit FNV-1a digests, never the link itself. */
export function linkKey(url: string): string {
  let a = 0x811c9dc5;
  let b = 0x01000193 ^ url.length;
  for (let i = 0; i < url.length; i++) {
    const code = url.charCodeAt(i);
    a = Math.imul(a ^ code, 0x01000193) >>> 0;
    b = Math.imul(b ^ code ^ (i & 0xff), 0x5bd1e995) >>> 0;
  }
  return a.toString(16).padStart(8, "0") + b.toString(16).padStart(8, "0");
}

/**
 * Whether a media element error means the link could not be loaded at all. A network failure always does; a
 * "source not supported" answer does only for a source the browser should be able to play, so an MKV or HEVC
 * release the browser cannot decode is never called dead. A decode error happens after the release was
 * found, and an abort is the viewer's.
 */
export function deadFromMediaError(code: number, webReady: boolean): boolean {
  if (code === 2) return true;
  return code === 4 && webReady;
}

function isLive(record: SavedVerdict, now: number): boolean {
  return now - record.at < (record.v === "d" ? DEAD_LIFETIME_MS : PLAYED_LIFETIME_MS);
}

function parse(raw: string | null): { [key: string]: SavedVerdict } {
  if (!raw) return {};
  try {
    const value: unknown = JSON.parse(raw);
    if (!value || typeof value !== "object" || Array.isArray(value)) return {};
    const out: { [key: string]: SavedVerdict } = {};
    for (const [key, entry] of Object.entries(value as { [key: string]: unknown })) {
      const record = entry as Partial<SavedVerdict> | null;
      if (!/^[0-9a-f]{16}$/.test(key) || !record || (record.v !== "d" && record.v !== "p")) continue;
      if (typeof record.at !== "number" || !Number.isFinite(record.at)) continue;
      out[key] = { v: record.v, at: record.at };
    }
    return out;
  } catch {
    return {};
  }
}

/** One memory over a storage, a profile scope and a clock. Storage failures read as an empty memory. */
export function createReleaseMemory(
  storage: () => ReleaseStorage | null,
  scope: () => string,
  now: () => number,
): ReleaseMemory {
  const keyFor = (): string => {
    const current = scope();
    return current ? `${RELEASE_STORE_KEY}.${encodeURIComponent(current)}` : RELEASE_STORE_KEY;
  };
  let cache: { key: string; raw: string | null; records: { [key: string]: SavedVerdict } } | null = null;

  function read(): { [key: string]: SavedVerdict } {
    try {
      const key = keyFor();
      const raw = storage()?.getItem(key) ?? null;
      if (!cache || cache.key !== key || cache.raw !== raw) cache = { key, raw, records: parse(raw) };
      return cache.records;
    } catch {
      return {};
    }
  }

  function write(records: { [key: string]: SavedVerdict }): void {
    try {
      const at = now();
      const kept = Object.entries(records)
        .filter(([, record]) => isLive(record, at))
        .sort((x, y) => y[1].at - x[1].at)
        .slice(0, RELEASE_CAPACITY);
      const key = keyFor();
      if (!kept.length) storage()?.removeItem(key);
      else storage()?.setItem(key, JSON.stringify(Object.fromEntries(kept)));
    } catch {
      // Private browsing or a full quota: the memory simply stays as it was.
    }
  }

  function record(stream: Stream, verdict: "d" | "p"): void {
    if (!isUsenetDirect(stream) || !stream.url) return;
    write({ ...read(), [linkKey(stream.url)]: { v: verdict, at: now() } });
  }

  return {
    snapshot(): ReleaseSnapshot {
      const records = read();
      const at = now();
      const isEmpty = Object.keys(records).length === 0;
      return {
        isEmpty,
        verdict(stream: Stream): UsenetVerdict | null {
          if (isEmpty || !isUsenetDirect(stream) || !stream.url) return null;
          const found = records[linkKey(stream.url)];
          if (!found || !isLive(found, at)) return null;
          return found.v === "d" ? "dead" : "played";
        },
      };
    },
    recordDead(stream: Stream): void {
      record(stream, "d");
    },
    recordPlayed(stream: Stream): void {
      record(stream, "p");
    },
    forgetAll(): void {
      write({});
    },
  };
}

let scopeOf: () => string = () => "";

/** The app shell supplies the active profile's storage scope. */
export function setReleaseScope(scope: () => string): void {
  scopeOf = scope;
}

function browserStorage(): ReleaseStorage | null {
  try {
    return typeof localStorage === "undefined" ? null : localStorage;
  } catch {
    return null;
  }
}

/** This browser's memory for the active profile. */
export const webReleaseMemory: ReleaseMemory = createReleaseMemory(browserStorage, () => scopeOf(), () => Date.now());
