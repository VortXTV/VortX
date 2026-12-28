import { episodeCoordinates } from "./historyStats";
import { localAgendaKey, nativeAgendaKey } from "./liveGuide";
import { clearLiveTime, liveTimeKeys, openLiveTime } from "./liveWatchTime";
import { canonicalPlaybackIdentity } from "./continue-watching-dedupe";
import { canonicalJSONHashSync, newProfileEditEventID } from "./nativeProfileEvents";
import type { HistoryPlayback, ViewerHistory } from "./nativeSyncProjection";
import { canDisplaySavedPosters, captureSessionOwnership, sessionOwner } from "./vault";
import { episodeAddress, historyEntry, historyFile, historyIdentityGuard, newerHistory, readHistoryFile, readTraktHistory, type HistoryEntry } from "./watchHistoryFile";

// Neither a browser backup nor an account document carries this optional local collection.
const prefix = (account?: string) =>
  "vortx.history.v1." + canonicalJSONHashSync(account?.toLowerCase() ?? null, "history-account-v1") + ".";
const slot = (id: string, binding?: string) =>
  (binding ? "native." : "local.") + canonicalJSONHashSync([id, binding ?? null], "history-viewer-v1");
const recording = ".record";
const marked = ".marked";
// A manual decision has no playback clock, duration or play count. Keep it outside
// the portable file, under the same viewer, lock, consent and deletion lifecycle.
const markLimit = 50_000, markSize = 2_000_000;
type EpisodeMark = [series: string, video: string];
const decisionKey = (value: string) => canonicalPlaybackIdentity(value, "series") ?? value;
let generation = 0;
// An import is not a play. Retain only ends the recording viewer confirmed in this session.
let recent: { key: string; epoch: number; revision: number; ends: Map<string, HistoryPlayback> } | undefined;

export function confirmedMovieIds(source: ViewerHistory): Set<string> {
  const films = new Set<string>();
  const gone = (id: string, title?: string) => source.retired.get(source.canonical?.(id, title) ?? id) ?? 0;
  for (const row of source.entries) {
    if (row.type === "movie" && row.watched && row.at > Math.max(gone(row.metaId), gone(row.videoId, row.metaId))) {
      films.add(row.metaId);
    }
  }
  return films;
}
if (typeof window !== "undefined") {
  window.addEventListener("vortx:profile-changed", () => { generation++; recent = undefined; });
  window.addEventListener("storage", ({ key }) => {
    if (recent && (key === null || key === recent.key || key === recent.key + recording)) recent = undefined;
    if (key === null || key === "vortx.web.profiles.v1" || key?.startsWith("vortx.web.activeProfile.v1")) generation++;
  });
}

export function forgetAccountHistory(account: string, roster?: { id: string; binding: string }[],
  movieSlots?: (string | undefined)[]): void {
  if (!roster || movieSlots) retireMovieCounts(account, movieSlots);
  // When sync accepts a new roster, retire deleted or rebound slots only for this account.
  const base = prefix(account) + (roster ? "native." : "");
  const keep = new Set(roster?.map(row => prefix(account) + slot(row.id, row.binding)));
  if (recent?.key.startsWith(base) && !keep.has(recent.key)) recent = undefined;
  try {
    for (let index = localStorage.length - 1; index >= 0; index--) {
      const key = localStorage.key(index);
      if (key?.startsWith(base) && !keep.has(key.replace(/\.(?:record|marked)$/, ""))) localStorage.removeItem(key);
    }
  } catch { /* A missing or mismatched binding never authorises an old record. */ }
}

export function forgetLocalHistory(id: string): void {
  recent = undefined;
  const { session, revision } = sessionOwner();
  if (!canDisplaySavedPosters(revision)) return;
  const key = prefix(session?.account.id) + slot(id);
  forgetMovieCounts(movieCountKey(session?.account.id, id));
  try {
    localStorage.removeItem(key);
    localStorage.removeItem(key + recording);
    localStorage.removeItem(key + marked);
    for (let i = localStorage.length - 1; i >= 0; i--) {
      const name = localStorage.key(i);
      if (name?.startsWith(key + ".owner.")) localStorage.removeItem(name);
    }
  }
  catch { /* A deleted profile cannot be selected. */ }
}

type Viewer = { id: string; owner: boolean; binding?: string };
const unavailable = (): never => { throw new Error("Reopen Watch history for the current profile."); };

export function historyArchive(
  id: string, binding: string | undefined, resolve: (account?: string) => Viewer | null,
  snapshot: (completedOnly?: boolean) => ViewerHistory | null, mounted: () => boolean,
  movieSlot?: () => string | null,
) {
  const { session, mode, revision } = sessionOwner();
  const account = session?.account.id;
  const selected = resolve(account);
  if (!selected || selected.id !== id || selected.binding !== binding || mode === "blocked" ||
      !canDisplaySavedPosters(revision)) return null;
  const owner = selected.owner, epoch = generation;
  const liveKeys = (slot: string) => liveTimeKeys(binding ? nativeAgendaKey(slot) : localAgendaKey(id, account, owner));
  const owns = session ? captureSessionOwnership(session) : () => mode === "guest" && canDisplaySavedPosters(revision);
  // A legacy synchronised main can change while the browser's local owner ID stays the same.
  // Partition those collections without deleting another viewer's imports on a roster change.
  const legacyViewer = () => session && !binding ? movieSlot?.() : undefined;
  const main = legacyViewer();
  if (main === null) return null;
  const key = prefix(account) + slot(id, binding) + (main ? ".owner." + main : "");
  let stale = false;
  function current() {
    const live = resolve(account);
    if (!mounted() || !live || live.id !== id || live.binding !== binding || live.owner !== owner ||
        epoch !== generation || !canDisplaySavedPosters(revision) || main !== legacyViewer()) stale = true;
    return !stale;
  }
  function guard() { if (!current()) unavailable(); }
  function raw() {
    guard();
    const text = localStorage.getItem(key);
    guard();
    return text;
  }
  function enabled() {
    guard();
    const value = localStorage.getItem(key + recording) === "1";
    guard();
    return value;
  }
  async function write<T>(body: () => T): Promise<T> {
    guard();
    if (!globalThis.navigator?.locks) unavailable();
    const controller = new AbortController();
    const timeout = setTimeout(() => controller.abort(), 5000);
    try {
      const result = await navigator.locks.request(key, { mode: "exclusive", signal: controller.signal }, () => {
        guard();
        if (!owns()) unavailable();
        return body();
      });
      guard();
      return result;
    } finally {
      clearTimeout(timeout);
      // This tab gets no storage event, even after an erase or a partial write.
      if (typeof window !== "undefined") window.dispatchEvent?.(new Event("vortx:history-changed"));
    }
  }
  function plan(incoming: HistoryEntry[] = [], completion?: HistoryEntry, through?: string, tracker = false) {
    const previous = raw();
    const saved = previous === null ? [] : readHistoryFile(new TextEncoder().encode(previous)).entries;
    const source = snapshot() ?? unavailable();
    const all = new Map<string, HistoryEntry>();
    const accepted = new Map<string, HistoryEntry>();
    const canonical = source.canonical ?? ((id: string) => id);
    const unitOf = (row: Pick<HistoryEntry, "metaId" | "videoId">) => canonical(row.videoId, row.metaId);
    const completing = completion && unitOf(completion), check = historyIdentityGuard();
    let skipped = source.skipped ?? 0, plays = 0;
    // Calendar reads alone compare episode coordinates. Portable import and
    // export preserve exact provider IDs, including their original padding.
    const resets = through && source.retiredEpisodeParents ? new Map<string, number>() : undefined;
    const episodeKey = (title: string, suffix: string) => title + "\u001f" + episodeCoordinates(suffix);
    if (resets && source.retiredEpisodeParents) {
      for (const [unit, title] of source.retiredEpisodeParents) {
        const key = episodeKey(title, unit.slice(title.length + 1));
        resets.set(key, Math.max(resets.get(key) ?? 0, source.retired.get(unit) ?? 0));
      }
    }
    function retired(row: HistoryEntry) {
      const title = canonical(row.metaId);
      const reset = resets && row.type === "series" && row.videoId !== row.metaId
        ? resets.get(episodeKey(title, row.videoId.slice(row.metaId.length + 1))) : undefined;
      const at = Math.max(source.retired.get(unitOf(row)) ?? 0, source.retired.get(title) ?? 0, reset ?? 0);
      return at > 0 && Date.parse(row.watchedAt) <= at * 1000;
    }
    function take(row: HistoryEntry) {
      // Portable files tolerate modest clock skew. A future update cannot yet
      // count for a calendar day or replace an earlier, dated record in Stats.
      if (through && row.watchedAt > through) { skipped++; return; }
      const unit = unitOf(row), existing = all.get(unit);
      if (unit === completing && row.watched) plays = Math.max(plays, row.timesWatched);
      check(row, canonical(row.metaId), unit);
      if (existing && !newerHistory(row, existing)) return;
      all.set(unit, row);
      return unit;
    }
    // A tracker event has no runtime and its count covers only this file.
    // Protect profile evidence by unit before trying to export its display title.
    const tracked = tracker ? new Map<string, {
      latest: number; runtimeAt: number; durationMs: number; timesWatched: number;
    }>() : undefined;
    if (tracked) for (const row of incoming) {
      const unit = unitOf(row);
      if (tracked.has(unit)) unavailable();
      check(row, canonical(row.metaId), unit);
      tracked.set(unit, { latest: 0, runtimeAt: 0, durationMs: 0, timesWatched: 0 });
    }
    function protect(row: HistoryEntry | HistoryPlayback, at: number) {
      if (!tracked || !Number.isFinite(at)) return;
      const unit = unitOf(row), evidence = tracked.get(unit);
      if (!evidence || at <= Math.max(source.retired.get(unit) ?? 0, source.retired.get(canonical(row.metaId)) ?? 0)) return;
      evidence.latest = Math.max(evidence.latest, at);
      if (at > evidence.runtimeAt && Number.isSafeInteger(row.durationMs) && row.durationMs > 0 && row.durationMs <= 31_536_000_000) {
        evidence.runtimeAt = at;
        evidence.durationMs = row.durationMs;
      }
      if (row.watched && Number.isSafeInteger(row.timesWatched) && row.timesWatched <= 1_000_000) {
        evidence.timesWatched = Math.max(evidence.timesWatched, row.timesWatched);
      }
    }
    // A newer browser resume can win the display without becoming durable. Preserve
    // imported rows independently until explicitly retired or replaced by an accepted edit.
    const local = saved.filter(row => !retired(row));
    for (const row of local) {
      if (tracked) protect(row, Date.parse(row.watchedAt) / 1000);
      take(row);
    }
    for (const row of source.entries) {
      if (tracked) protect(row, row.at);
      let entry: HistoryEntry;
      try {
        const watchedAt = new Date(row.at * 1000).toISOString();
        entry = historyEntry({ ...row, watchedAt, title: row.title.trim() || row.metaId });
      } catch { skipped++; continue; }
      // Unsupported records can be skipped. Conflicting valid identities must abort the merge.
      if (!retired(entry)) take(entry);
    }
    if (completion && completing) {
      const prior = all.get(completing);
      if (!prior?.watched || prior.watchedAt !== completion.watchedAt) {
        incoming = [{ ...completion, timesWatched: Math.min(1_000_000, plays + 1) }];
      }
    }
    let incomingPlays = 0;
    for (const row of incoming) {
      if (retired(row)) continue;
      const prior = tracked?.get(unitOf(row));
      if (prior && prior.latest * 1000 >= Date.parse(row.watchedAt)) continue;
      const merged = prior ? { ...row, durationMs: row.durationMs || prior.durationMs,
        timesWatched: Math.max(row.timesWatched, prior.timesWatched) } : row;
      const unit = take(merged);
      if (unit) {
        accepted.set(unit, merged);
        if (prior) incomingPlays += row.timesWatched;
      }
    }
    guard();
    return { previous, all, local, skipped, accepted, unitOf, source, incomingPlays };
  }
  function manualMarks() {
    guard();
    const text = localStorage.getItem(key + marked);
    guard();
    if (text === null) return { text, rows: [] as EpisodeMark[] };
    if (text.length > markSize) unavailable();
    const rows: EpisodeMark[] = JSON.parse(text);
    if (!Array.isArray(rows) || rows.length > markLimit || !rows.every(row =>
      Array.isArray(row) && row.length === 2 && episodeAddress(row[0], row[1]))) unavailable();
    return { text, rows };
  }
  function save(next: ReturnType<typeof plan>) {
    const kept = next.local.filter(row => !next.accepted.has(next.unitOf(row)));
    const text = historyFile([...kept, ...next.accepted.values()], "json");
    if (raw() !== next.previous || !owns()) unavailable();
    guard();
    localStorage.setItem(key, text);
    if (raw() !== text) unavailable();
  }
  // The portable file can include imports. Only the current viewer's accepted,
  // recorded ends and the received projection can establish actual playback.
  function confirmed(): ViewerHistory {
    guard();
    const source = snapshot(true) ?? unavailable();
    const ends = recent?.key === key && recent.epoch === epoch && recent.revision === revision && enabled()
      ? recent?.ends : undefined;
    guard();
    return ends ? { ...source, entries: [...source.entries, ...ends.values()] } : source;
  }
  return {
    current, enabled, confirmed,
    openStats() {
      // The viewer slot checks local restrictions and shared parents. It does
      // not require or read the separate movie-count grant.
      const slot = movieSlot?.();
      if (slot == null || (session && (!(session.dataKey instanceof Uint8Array) || session.dataKey.length !== 32))) return null;
      // A temporary authority outage hides the snapshot. Check that grant
      // first so it cannot permanently retire an otherwise unchanged viewer.
      const admitted = () => movieSlot?.() === slot && current() && owns();
      if (!admitted()) return null;
      return {
        current: admitted,
        liveTime() {
          const stamp = canonicalJSONHashSync([key, owner, slot, session ? Array.from(session.dataKey) : null], "live-time-viewer-v1");
          return openLiveTime(liveKeys(slot), stamp, admitted, newProfileEditEventID);
        },
        read() {
          if (!admitted()) unavailable();
          const through = new Date().toISOString().slice(0, 19) + "Z";
          const { all, skipped, source } = plan([], undefined, through);
          if (!admitted()) unavailable();
          return { entries: [...all.values()], skipped, canonical: source.canonical };
        },
      };
    },
    movieCounts() {
      const slot = movieSlot?.();
      if (slot == null || !current() || !owns() ||
          (session && (!(session.dataKey instanceof Uint8Array) || session.dataKey.length !== 32))) return null;
      const source = snapshot(true);
      if (!source) return null;
      const viewer = canonicalJSONHashSync([key, owner, slot, session ? Array.from(session.dataKey) : null], "movie-counter-v1");
      return movieCountSnapshot(movieCountKey(account, id, binding ? slot : undefined), viewer,
        () => current() && owns() && movieSlot?.() === slot, source);
    },
    watchedMovies: () => confirmedMovieIds(confirmed()),
    markedEpisodes(series: string) {
      const result = new Set<string>();
      const { rows } = manualMarks();
      if (!rows.length) return result;
      const source = snapshot(true) ?? unavailable();
      const canonical = source.canonical ?? ((value: string) => value);
      const retired = new Set([...source.retired.keys()].map(decisionKey));
      if (!retired.has(decisionKey(canonical(series)))) {
        for (const [title, video] of rows) {
          if (title === series && !retired.has(decisionKey(canonical(video, title)))) result.add(video);
        }
      }
      guard();
      return result;
    },
    previewUnmark(series: string, video: string, eligible: () => boolean) {
      const { text, rows } = manualMarks();
      const kept = rows.filter(([parent, id]) => parent !== series || id !== video);
      const currentMark = () => eligible() && this.markedEpisodes(series).has(video);
      if (!episodeAddress(series, video) || kept.length !== rows.length - 1 || !currentMark()) unavailable();
      let pending = true;
      return { count: 1, async confirm() {
        if (!pending) unavailable();
        pending = false;
        await write(() => {
          if (!currentMark() || localStorage.getItem(key + marked) !== text || !owns()) unavailable();
          guard();
          const value = kept.length ? JSON.stringify(kept) : null;
          if (value === null) localStorage.removeItem(key + marked);
          else localStorage.setItem(key + marked, value);
          if (localStorage.getItem(key + marked) !== value) unavailable();
        });
      } };
    },
    previewMarks(series: string, candidates: () => readonly string[]) {
      function prepare() {
        if (!enabled()) unavailable();
        const { rows, text } = manualMarks();
        const { previous, all, source } = plan();
        const canonical = source.canonical ?? ((value: string) => value);
        const parent = decisionKey(canonical(series));
        const existing = new Set([...all.keys(), ...source.retired.keys()].map(decisionKey));
        // Even if a received record cannot be exported (e.g. its display title),
        // its known identity still protects that viewer decision.
        for (const row of source.entries) existing.add(decisionKey(canonical(row.videoId, row.metaId)));
        for (const [title, video] of rows) existing.add(decisionKey(canonical(video, title)));
        const ids = candidates();
        if (ids.length > markLimit) unavailable();
        const start = rows.length;
        for (const video of ids) {
          if (!episodeAddress(series, video)) unavailable();
          const unit = decisionKey(canonical(video, series));
          if (existing.has(parent) || existing.has(unit)) continue;
          existing.add(unit);
          rows.push([series, video]);
        }
        const next = JSON.stringify(rows);
        if (rows.length > markLimit || next.length > markSize || !enabled()) unavailable();
        return { text, previous, next, count: rows.length - start };
      }
      const preview = prepare();
      let pending = true;
      return { count: preview.count, async confirm() {
        if (!pending || !preview.count) unavailable();
        pending = false;
        await write(() => {
          const latest = prepare();
          if (latest.text !== preview.text || latest.previous !== preview.previous || latest.next !== preview.next ||
              raw() !== latest.previous || localStorage.getItem(key + marked) !== latest.text || !enabled() || !owns()) unavailable();
          guard();
          localStorage.setItem(key + marked, latest.next);
          if (localStorage.getItem(key + marked) !== latest.next) unavailable();
        });
      } };
    },
    read() {
      const { all, skipped } = plan();
      const entries = [...all.values()].sort((a, b) => b.watchedAt.localeCompare(a.watchedAt) || a.videoId.localeCompare(b.videoId));
      return { entries, skipped, recording: enabled() };
    },
    preview(bytes: Uint8Array, source: "vortx" | "trakt" = "vortx") {
      guard();
      const tracker = source === "trakt";
      const { entries, duplicates, unavailable: skipped } = tracker
        ? readTraktHistory(bytes) : { ...readHistoryFile(bytes), unavailable: 0 };
      const prepare = () => plan(entries, undefined, undefined, tracker);
      const { previous, accepted, incomingPlays: plays } = prepare();
      let pending = true;
      return { accepted: accepted.size, plays, duplicates, skipped, unchanged: entries.length - accepted.size,
        ignored: skipped + duplicates + entries.length - accepted.size,
        async confirm() {
          if (!pending || !accepted.size) unavailable();
          pending = false;
          await write(() => {
            const next = prepare();
            if (next.previous !== previous || next.accepted.size !== accepted.size || next.incomingPlays !== plays) unavailable();
            for (const [unit, row] of accepted) {
              const reviewed = next.accepted.get(unit);
              if (reviewed === row) continue;
              // Tracker merges copy the same immutable file row, changing only these two fields.
              if (!tracker || !reviewed || reviewed.videoId !== row.videoId ||
                  reviewed.durationMs !== row.durationMs || reviewed.timesWatched !== row.timesWatched) unavailable();
            }
            save(next);
          });
        } };
    },
    async record(on: boolean) {
      await write(() => {
        if (on) localStorage.setItem(key + recording, "1");
        else localStorage.removeItem(key + recording);
        if (enabled() !== on) unavailable();
        if (!on && recent?.key === key) recent = undefined;
      });
    },
    async complete(entry: HistoryEntry, admitted: () => boolean) {
      if (!enabled()) return;
      await write(() => {
        if (!enabled() || !admitted()) return;
        const next = plan([], historyEntry(entry));
        if (next.accepted.size && enabled() && admitted()) {
          save(next);
          if (entry.watched && current() && admitted()) {
            if (recent?.key !== key || recent.epoch !== epoch || recent.revision !== revision) {
              recent = { key, revision, epoch, ends: new Map() };
            }
            const { type, metaId, videoId, title } = entry;
            const unit = JSON.stringify([type, videoId]);
            recent.ends.delete(unit);
            if (recent.ends.size >= 256) recent.ends.delete(recent.ends.keys().next().value!);
            recent.ends.set(unit, { type, metaId, videoId, title, watched: true,
              at: Math.floor(Date.parse(entry.watchedAt) / 1000), offsetMs: 0, durationMs: 0, timesWatched: 1 });
          }
        }
      });
    },
    async clear() {
      const before = raw(), priorMarks = localStorage.getItem(key + marked);
      await write(() => {
        if (before !== raw() || priorMarks !== localStorage.getItem(key + marked)) unavailable();
        const slot = movieSlot?.();
        if (slot != null) {
          if (!clearLiveTime(liveKeys(slot))) unavailable();
          guard();
          const counter = movieCountKey(account, id, binding ? slot : undefined);
          forgetMovieCounts(counter);
          window.dispatchEvent(new Event("vortx:movie-counts"));
          if (localStorage.getItem(counter) !== null) unavailable();
          guard();
        }
        if (before !== raw() || priorMarks !== localStorage.getItem(key + marked)) unavailable();
        localStorage.removeItem(key + marked);
        localStorage.removeItem(key + recording);
        localStorage.removeItem(key);
        if (recent?.key === key) recent = undefined;
        if (enabled() || raw() !== null || localStorage.getItem(key + marked) !== null) unavailable();
      });
    },
  };
}

// The portable file and received totals can include imports or manual marks. A separately
// consented device count contains no titles, source IDs, play dates or transferable history.
const limit = 1024;
const revoked = new Set<string>();
const moviePrefix = (account?: string) =>
  "vortx.web.movie-counts." + canonicalJSONHashSync(account?.toLowerCase() ?? null, "movie-account-v1") + ".";

export function movieCountKey(account: string | undefined, id: string, nativeSlot?: string) {
  return moviePrefix(account) + (nativeSlot ? "native." : "local.") +
    canonicalJSONHashSync(nativeSlot ?? id, "movie-viewer-v1") + ".rewatches";
}

// Only a deliberate settings action writes the permission. Each grant owns a different data
// key, so even a concurrent film end cannot turn it back on or replace a later grant's rows.
function countRoot(key: string) {
  const separator = key.indexOf(".rewatches.");
  return separator < 0 ? key : key.slice(0, separator + ".rewatches".length);
}

export function movieCountKeys(account: string | undefined, id: string) {
  const key = movieCountKey(account, id);
  try { return [key, ...countFiles(key)]; }
  catch { return [key]; }
}

function countFiles(key: string) {
  const keys: string[] = [];
  for (let i = 0; i < localStorage.length; i++) {
    const name = localStorage.key(i);
    if (name?.startsWith(key + ".")) keys.push(name);
  }
  return keys;
}

function forgetMovieCounts(key: string) {
  revoked.add(key);
  try {
    localStorage.removeItem(key);
    for (const file of countFiles(key)) localStorage.removeItem(file);
    if (localStorage.getItem(key) === null) revoked.delete(key);
  } catch {
    try { localStorage.setItem(key, "retired"); } catch { /* Remain revoked in this window. */ }
  }
}

/** A shared viewer must also retire when a parent is replaced or restricted. */
function retireMovieCounts(account: string, slots?: (string | undefined)[]) {
  const base = moviePrefix(account) + (slots ? "native." : "");
  const keep = new Set(slots?.filter(Boolean).map(slot => movieCountKey(account, "", slot)));
  try {
    const stale = new Set<string>();
    for (let i = 0; i < localStorage.length; i++) {
      const key = localStorage.key(i);
      if (!key?.startsWith(base)) continue;
      const root = countRoot(key);
      if (!keep.has(root) || revoked.has(root)) stale.add(root);
    }
    for (const key of stale) forgetMovieCounts(key);
  } catch { /* Every read still verifies the current viewer and vault generation. */ }
}

function movieCountSnapshot(key: string, owner: string, current: () => boolean, source: ViewerHistory) {
  try {
    if (!current()) return null;
    const raw = localStorage.getItem(key);
    if (!current() || (raw && raw.length > 256)) return null;
    const value = raw === null || raw === "retired" ? null : JSON.parse(raw);
    if (raw !== null && raw !== "retired" && (typeof value?.owner !== "string" || !/^[a-f0-9]{64}$/.test(value.owner) ||
        typeof value.grant !== "string" || !/^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/i.test(value.grant) ||
        Object.keys(value).length !== 2)) return null;
    const on = value?.owner === owner && !revoked.has(key);
    const file = on ? key + "." + value.grant + ".rewatches" : "";
    const data = on ? localStorage.getItem(file) : null;
    if (!current() || (data && data.length > 100000) || (on && localStorage.getItem(key) !== raw)) return null;
    const entries = data === null ? [] : JSON.parse(data);
    if (!Array.isArray(entries) || entries.length > limit) return null;
    const rows = new Map<string, number>();
    for (const row of entries) {
      if (!Array.isArray(row) || row.length !== 2 || typeof row[0] !== "string" || !/^[a-f0-9]{64}$/.test(row[0]) ||
          !Number.isSafeInteger(row[1]) || row[1] < 1 || row[1] > 1_000_000 || rows.has(row[0])) return null;
      rows.set(row[0], row[1]);
    }
    const identity = (id: string) => {
      const reset = source.retired.get(source.canonical?.(id) ?? id) ?? 0;
      return canonicalJSONHashSync([owner, id, reset], "local-movie-v1");
    };
    const admitted = () => current() && localStorage.getItem(key) === raw && current();
    function setEnabled(enabled: boolean) {
      if (on === enabled) return false;
      try {
        if (!admitted()) return false;
        if (!enabled) {
          forgetMovieCounts(key);
          return localStorage.getItem(key) === null && !revoked.has(key) && current();
        }
        const text = JSON.stringify({ owner, grant: newProfileEditEventID() });
        localStorage.setItem(key, text);
        if (localStorage.getItem(key) !== text || !current()) return false;
        revoked.delete(key);
        return true;
      } catch { return false; }
      finally { window.dispatchEvent(new Event("vortx:movie-counts")); }
    }
    return {
      on, current, grant: on ? value.grant as string : null,
      permitted() {
        try { return on && !revoked.has(key) && admitted(); }
        catch { return false; }
      },
      count: (id: string) => rows.size && id.length <= 256 ? rows.get(identity(id)) ?? 0 : 0,
      setEnabled,
      finish(id: string) {
        if (!on || !current()) return;
        // Reuse the file's exact movie ID validation without reading or promoting any of its rows.
        const now = Date.now();
        if (now <= (source.retired.get(source.canonical?.(id) ?? id) ?? 0) * 1000) return;
        historyEntry({ type: "movie", metaId: id, videoId: id, title: id, watched: true,
          watchedAt: new Date(now).toISOString(), offsetMs: 0, durationMs: 0, timesWatched: 1 }, now);
        const unit = identity(id), next = new Map(rows);
        next.delete(unit);
        if (next.size === limit) next.delete(next.keys().next().value!);
        next.set(unit, Math.min(1_000_000, (rows.get(unit) ?? 0) + 1));
        try {
          if (!admitted() || revoked.has(key) || localStorage.getItem(file) !== data) return;
          localStorage.setItem(file, JSON.stringify([...next]));
          if (localStorage.getItem(key) !== raw || revoked.has(key)) localStorage.removeItem(file);
        } catch { /* A full or unavailable store never grants permission. */ }
        finally { window.dispatchEvent(new Event("vortx:movie-counts")); }
      },
    };
  } catch { return null; }
}
