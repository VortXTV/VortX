import { hasArchive } from "./archiveSource";
import type { Stream } from "./types";

// What this browser remembers about usenet releases an add-on serves as direct links: a link that could not
// be loaded twice (dead, for 30 days) and a link that played (for 14 days). The ranker lists known-dead rows
// last and labels both kinds; nothing is ever hidden. The browser cannot open NZB rows itself, so only the
// add-on's direct usenet links are remembered here.
//
// A browser cannot tell a missing release from a passing outage as well as the engine can, so one failure is
// only noted (for a day, never shown) and a second one while that note lasts marks the link dead. A network
// error or an offline browser never counts (see countsAgainstLink), and the settings can forget it all.
//
// Per account, per profile and per browser, never synced (releaseScope), and forgotten for every account when
// one signs out (forgetEveryReleaseScope). Only digests are saved: a link can carry an indexer or add-on key,
// so neither the link nor its host nor the account id is ever written.

export type UsenetVerdict = "dead" | "played";

export const RELEASE_STORE_KEY = "vortx.web.usenetReleases.v1";
export const DEAD_LIFETIME_MS = 30 * 86_400_000;
export const PLAYED_LIFETIME_MS = 14 * 86_400_000;
/** How long a first failure is noted: a second failure of the same link within it marks the link dead. */
export const FIRST_FAILURE_LIFETIME_MS = 86_400_000;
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
  /** The link could not be loaded (see countsAgainstLink). The second such failure in a day marks it dead. */
  recordFailure(stream: Stream): void;
  /** The link is dead now. */
  recordDead(stream: Stream): void;
  /** The link played: a dead verdict or a first failure for it no longer holds. */
  recordPlayed(stream: Stream): void;
  /** How many links are remembered as dead or played, for the settings. */
  rememberedCount(): number;
  forgetAll(): void;
}

/** One remembered link: d(ead), p(layed) or f(ailed once), and when. */
interface SavedVerdict {
  v: "d" | "p" | "f";
  at: number;
}

export const EMPTY_RELEASES: ReleaseSnapshot = { isEmpty: true, verdict: () => null };

const USENET_MARK = /(?<![a-z0-9])(?:usenet|nzb|newznab|easynews)(?![a-z0-9])/;

/** A direct HTTP(S) link an add-on serves from usenet (its name or title says so). */
export function isUsenetDirect(stream: Stream): boolean {
  if (hasArchive(stream) || !stream.url || !/^https?:\/\//i.test(stream.url)) return false;
  const text = [stream.name, stream.title, stream.description, stream.behaviorHints?.filename]
    .filter(Boolean)
    .join(" ")
    .toLowerCase();
  return USENET_MARK.test(text) || text.includes("📰");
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
 * Whether a media element error counts against the link. Only "source not supported" (code 4) can mean the
 * link could not be loaded at all, and only for a source the browser should be able to play (an MKV or HEVC
 * release it cannot decode is never called dead) while the browser is online. A network error (code 2) comes
 * after the link was found usable, so it is a stall or a drop; a decode error (3) happens after the release
 * was found, and an abort (1) is the viewer's.
 */
export function countsAgainstLink(code: number, webReady: boolean, online: boolean): boolean {
  return code === 4 && webReady && online;
}

/** False only when the browser says it is offline. */
export function browserOnline(): boolean {
  return typeof navigator === "undefined" || navigator.onLine !== false;
}

function lifetime(record: SavedVerdict): number {
  if (record.v === "d") return DEAD_LIFETIME_MS;
  return record.v === "p" ? PLAYED_LIFETIME_MS : FIRST_FAILURE_LIFETIME_MS;
}

function isLive(record: SavedVerdict, now: number): boolean {
  return now - record.at < lifetime(record);
}

function parse(raw: string | null): { [key: string]: SavedVerdict } {
  if (!raw) return {};
  try {
    const value: unknown = JSON.parse(raw);
    if (!value || typeof value !== "object" || Array.isArray(value)) return {};
    const out: { [key: string]: SavedVerdict } = {};
    for (const [key, entry] of Object.entries(value as { [key: string]: unknown })) {
      const record = entry as Partial<SavedVerdict> | null;
      if (!/^[0-9a-f]{16}$/.test(key) || !record || (record.v !== "d" && record.v !== "p" && record.v !== "f")) continue;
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

  function record(stream: Stream, verdict: (previous: SavedVerdict | undefined, at: number) => "d" | "p" | "f"): void {
    if (!isUsenetDirect(stream) || !stream.url) return;
    const records = read();
    const key = linkKey(stream.url);
    const at = now();
    const previous = records[key] && isLive(records[key], at) ? records[key] : undefined;
    write({ ...records, [key]: { v: verdict(previous, at), at } });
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
          if (!found || found.v === "f" || !isLive(found, at)) return null;
          return found.v === "d" ? "dead" : "played";
        },
      };
    },
    recordFailure(stream: Stream): void {
      record(stream, (previous) => (previous?.v === "f" || previous?.v === "d" ? "d" : "f"));
    },
    recordDead(stream: Stream): void {
      record(stream, () => "d");
    },
    recordPlayed(stream: Stream): void {
      record(stream, () => "p");
    },
    rememberedCount(): number {
      const at = now();
      return Object.values(read()).filter((saved) => saved.v !== "f" && isLive(saved, at)).length;
    },
    forgetAll(): void {
      write({});
    },
  };
}

let scopeOf: () => string = () => "";
let accountOf: string | null = null;

/** The app shell supplies the active profile's storage scope. */
export function setReleaseScope(scope: () => string): void {
  scopeOf = scope;
}

/**
 * The app shell reports the signed-in account (null: signed out). The memory is kept per account
 * (releaseScope), and leaving an account forgets what this browser remembers for every account and profile.
 */
export function setReleaseAccount(accountId: string | null): void {
  if (accountOf && accountOf !== accountId) forgetEveryReleaseScope();
  accountOf = accountId;
}

/**
 * The storage scope of one account's profile, so two accounts' owner profiles (both "") never share what this
 * browser remembers. The account id is digested, never written. The signed-out owner keeps the original key.
 */
export function releaseScope(accountId: string | null | undefined, profileScope: string): string {
  if (!accountId) return profileScope;
  const account = `a${linkKey(accountId)}`;
  return profileScope ? `${account}.${profileScope}` : account;
}

/** The part of Web Storage that lists its keys. */
export interface ListedStorage {
  readonly length: number;
  key(index: number): string | null;
  removeItem(key: string): void;
}

/** Signing out: what this browser remembers about usenet releases goes for every account and profile. */
export function forgetEveryReleaseScope(storage: ListedStorage | null = browserStorage() as ListedStorage | null): void {
  try {
    if (!storage) return;
    const keys: string[] = [];
    for (let index = 0; index < storage.length; index++) {
      const key = storage.key(index);
      if (key === RELEASE_STORE_KEY || key?.startsWith(`${RELEASE_STORE_KEY}.`)) keys.push(key);
    }
    for (const key of keys) storage.removeItem(key);
  } catch {
    // Private browsing: nothing was kept.
  }
}

function browserStorage(): ReleaseStorage | null {
  try {
    return typeof localStorage === "undefined" ? null : localStorage;
  } catch {
    return null;
  }
}

/** This browser's memory for the active account and profile. */
export const webReleaseMemory: ReleaseMemory = createReleaseMemory(browserStorage, () => releaseScope(accountOf, scopeOf()),
  () => Date.now());
