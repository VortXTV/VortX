// Saved hand timing for the web player (design 5.9 and S5, task W3). One record per title or episode
// (resumeId) and subtitle file (subtitle key), kept in the active profile's device-local storage under
// SUBTITLE_TIMING_STORE_KEY through the scoped key scheme in store.ts: the owner, each local profile and each
// account profile slot read only their own records. At most WEB_MEMORY_MAX_ENTRIES per profile, oldest saved
// first out. Not synced and not in a backup (store.ts BACKUP_KEYS does not list it). A deleted local profile's
// value is removed by profiles.ts deleteProfile; a profile switch removes nothing. Every saved timing on the
// browser goes at the account boundary (purgeAllSubtitleTiming, called by account.ts): the owner uses the base
// key in every account, so the next account would otherwise read the previous account's timing.
//
// Only what the timing machine needs is stored: the hand value, its base, and a clock for eviction. A subtitle
// key is a kind prefix and a hash or id (design 5.9), and timingKey refuses anything else, so no subtitle
// address, file name or text can ever be written here. Storage is untrusted: every entry is checked on read,
// and one that does not read back is treated as no record and dropped at the next save.

import type { HandBaseKind, TimingRecord } from "./subtitleTiming";
import { profileLocalKey } from "./store";
import {
  HAND_MAX_ABS_S,
  SUBTITLE_KEY_PREFIXES,
  SUBTITLE_TIMING_STORE_KEY,
  WEB_MEMORY_MAX_ENTRIES,
  frameRatioById,
} from "./subtitleTimingContract";

const RESUME_ID_MAX_CHARS = 512;
const SUBTITLE_ID_MAX_CHARS = 200;
const HAND_MAX_TENTHS = HAND_MAX_ABS_S * 10;
/** A kind prefix, then a hash or id of letters, digits and . _ : ~ - (no slash, space or bar). */
const SUBTITLE_KEY = new RegExp(
  `^(?:${Object.values(SUBTITLE_KEY_PREFIXES).join("|")})[A-Za-z0-9._:~-]{1,${SUBTITLE_ID_MAX_CHARS}}$`,
);
const BASE_KINDS: ReadonlySet<string> = new Set<HandBaseKind>(["none", "ratio", "automatic"]);

type SavedRecord = { readonly record: TimingRecord; readonly updated: number };

/** The record key for one subtitle file on one title or episode, or null when either part is not usable:
 *  an empty or overlong resumeId, or a subtitle key that is not a known kind prefix plus a hash or id. */
export function timingKey(resumeId: string, subtitleKey: string): string | null {
  if (typeof resumeId !== "string" || resumeId.length === 0 || resumeId.length > RESUME_ID_MAX_CHARS) return null;
  if (typeof subtitleKey !== "string" || !SUBTITLE_KEY.test(subtitleKey)) return null;
  return `${encodeURIComponent(resumeId)}|${subtitleKey}`;
}

/** The saved timing for `key` in the active profile, or null (no record, a record that does not read back, or
 *  a profile whose data is unavailable). Carries the five record fields; the eviction clock stays here. */
export function loadTiming(key: string | null): TimingRecord | null {
  if (!isTimingKey(key)) return null;
  const storageKey = profileLocalKey(SUBTITLE_TIMING_STORE_KEY);
  if (storageKey === null) return null;
  return readStore(storageKey).get(key)?.record ?? null;
}

/** Save the timing for `key` in the active profile and stamp it with the clock, or forget it with null. A
 *  record the timing machine could not apply as written (a hand value past the bound, an unknown base or
 *  ratio, a ratio on another base) is refused and the saved one is kept. The hand value is kept on the 0.1 s
 *  grid. Storage that is full or disabled leaves the timing working for this load only. */
export function saveTiming(key: string | null, record: TimingRecord | null): void {
  if (!isTimingKey(key)) return;
  const next = record === null ? null : normalized(record);
  if (record !== null && next === null) return;
  const storageKey = profileLocalKey(SUBTITLE_TIMING_STORE_KEY);
  if (storageKey === null) return;
  const records = readStore(storageKey);
  if (next === null) {
    records.delete(key);
  } else {
    records.set(key, { record: next, updated: stamp(records) });
    evictOldest(records);
  }
  writeStore(storageKey, records);
}

/** Remove every saved timing on this browser: the owner's, every local profile's and every account profile
 *  slot's (design 5.9 account purge). For sign-out and adoption by a different account only; a relaunch that
 *  restores the session, the same account signing in again and a profile switch keep them. Storage that refuses
 *  leaves what it holds. */
export function purgeAllSubtitleTiming(): void {
  const owned: string[] = [];
  try {
    for (let index = 0; index < localStorage.length; index++) {
      const key = localStorage.key(index);
      if (key === SUBTITLE_TIMING_STORE_KEY || key?.startsWith(`${SUBTITLE_TIMING_STORE_KEY}.`)) owned.push(key);
    }
  } catch {
    return;
  }
  for (const key of owned) {
    try {
      localStorage.removeItem(key);
    } catch {
      // Storage disabled: nothing more can be removed now.
    }
  }
}

// ---- Validation ---------------------------------------------------------------------------------------

function isPlainObject(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function isBaseKind(value: unknown): value is HandBaseKind {
  return typeof value === "string" && BASE_KINDS.has(value);
}

/** True only for a key timingKey makes, in its one canonical form. */
function isTimingKey(key: unknown): key is string {
  if (typeof key !== "string") return false;
  const bar = key.indexOf("|");
  if (bar <= 0) return false;
  let resumeId: string;
  try {
    resumeId = decodeURIComponent(key.slice(0, bar));
  } catch {
    return false;
  }
  return timingKey(resumeId, key.slice(bar + 1)) === key;
}

/** The record as the store keeps it (hand value on the grid, whole milliseconds, no -0), or null when the
 *  timing machine could not apply it as written. */
function normalized(value: unknown): TimingRecord | null {
  if (!isPlainObject(value)) return null;
  const { handSeconds, baseKind, baseShiftMs, folded } = value;
  const ratioId = value.ratioId ?? null;
  if (typeof handSeconds !== "number" || !Number.isFinite(handSeconds)) return null;
  const tenths = Math.round(handSeconds * 10);
  if (Math.abs(tenths) > HAND_MAX_TENTHS) return null;
  if (!isBaseKind(baseKind) || typeof folded !== "boolean") return null;
  if (typeof baseShiftMs !== "number" || !Number.isFinite(baseShiftMs)) return null;
  const shiftMs = Math.round(baseShiftMs);
  if (!Number.isSafeInteger(shiftMs)) return null;
  const ratio = typeof ratioId === "string" ? frameRatioById(ratioId) : null;
  if (baseKind === "ratio" ? ratio === null : ratioId !== null) return null;
  return Object.freeze({
    handSeconds: tenths === 0 ? 0 : tenths / 10,
    baseKind,
    ratioId: ratio?.id ?? null,
    baseShiftMs: shiftMs === 0 ? 0 : shiftMs,
    folded,
  });
}

/** One stored entry, or null. Stricter than a save: the shift and the clock must already be whole numbers. */
function readEntry(value: unknown): SavedRecord | null {
  if (!isPlainObject(value)) return null;
  const { updated, baseShiftMs } = value;
  if (typeof updated !== "number" || !Number.isSafeInteger(updated) || updated < 0) return null;
  if (typeof baseShiftMs !== "number" || !Number.isSafeInteger(baseShiftMs)) return null;
  const record = normalized(value);
  return record === null ? null : { record, updated };
}

// ---- Storage ------------------------------------------------------------------------------------------

/** Every entry of the profile's store that reads back; a missing or malformed store reads as empty. */
function readStore(storageKey: string): Map<string, SavedRecord> {
  const records = new Map<string, SavedRecord>();
  let parsed: unknown = null;
  try {
    parsed = JSON.parse(localStorage.getItem(storageKey) ?? "null");
  } catch {
    return records;
  }
  if (!isPlainObject(parsed) || !isPlainObject(parsed.records)) return records;
  for (const [key, value] of Object.entries(parsed.records)) {
    if (!isTimingKey(key)) continue;
    const entry = readEntry(value);
    if (entry !== null) records.set(key, entry);
  }
  return records;
}

/** The clock for a new save: now, but always later than every saved record, so the record just saved is
 *  never the one evicted even when the clock stands still or moved back. */
function stamp(records: ReadonlyMap<string, SavedRecord>): number {
  let newest = -1;
  for (const { updated } of records.values()) newest = Math.max(newest, updated);
  return Math.max(Math.floor(Date.now()), newest + 1);
}

/** Drop the least recently saved records past WEB_MEMORY_MAX_ENTRIES (ties by key, for a stable order). */
function evictOldest(records: Map<string, SavedRecord>): void {
  const overflow = records.size - WEB_MEMORY_MAX_ENTRIES;
  if (overflow <= 0) return;
  const oldest = [...records.entries()]
    .sort(([leftKey, left], [rightKey, right]) => left.updated - right.updated || (leftKey < rightKey ? -1 : 1))
    .slice(0, overflow);
  for (const [key] of oldest) records.delete(key);
}

function writeStore(storageKey: string, records: ReadonlyMap<string, SavedRecord>): void {
  const out: Record<string, TimingRecord & { readonly updated: number }> = {};
  for (const [key, { record, updated }] of records) out[key] = { ...record, updated };
  try {
    if (records.size === 0) localStorage.removeItem(storageKey);
    else localStorage.setItem(storageKey, JSON.stringify({ records: out }));
  } catch {
    // Storage disabled or full: the timing still applies for this load.
  }
}
