import { canonicalPlaybackIdentity } from "./continue-watching-dedupe";
import { canonicalJSONHashSync } from "./nativeProfileEvents";
import type { HistoryPlayback, ViewerHistory } from "./nativeSyncProjection";
import { canDisplaySavedPosters, captureSessionOwnership, sessionOwner } from "./vault";
import { episodeAddress, historyEntry, historyFile, historyIdentityGuard, newerHistory, readHistoryFile, type HistoryEntry } from "./watchHistoryFile";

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

export function forgetAccountHistory(account: string, roster?: { id: string; binding: string }[]): void {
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
  try { localStorage.removeItem(key); localStorage.removeItem(key + recording); localStorage.removeItem(key + marked); }
  catch { /* A deleted profile cannot be selected. */ }
}

type Viewer = { id: string; owner: boolean; binding?: string };
const unavailable = (): never => { throw new Error("Reopen Watch history for the current profile."); };

export function historyArchive(
  id: string, binding: string | undefined, resolve: (account?: string) => Viewer | null,
  snapshot: (completedOnly?: boolean) => ViewerHistory | null, mounted: () => boolean,
) {
  const { session, mode, revision } = sessionOwner();
  const account = session?.account.id;
  const selected = resolve(account);
  if (!selected || selected.id !== id || selected.binding !== binding || mode === "blocked" ||
      !canDisplaySavedPosters(revision)) return null;
  const owner = selected.owner, epoch = generation;
  const owns = session ? captureSessionOwnership(session) : () => mode === "guest" && canDisplaySavedPosters(revision);
  const key = prefix(account) + slot(id, binding);
  let stale = false;
  function current() {
    const live = resolve(account);
    if (!mounted() || !live || live.id !== id || live.binding !== binding || live.owner !== owner ||
        epoch !== generation || !canDisplaySavedPosters(revision)) stale = true;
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
    } finally { clearTimeout(timeout); }
  }
  function plan(incoming: HistoryEntry[] = [], completion?: HistoryEntry) {
    const previous = raw();
    const saved = previous === null ? [] : readHistoryFile(new TextEncoder().encode(previous)).entries;
    const source = snapshot() ?? unavailable();
    const all = new Map<string, HistoryEntry>();
    const accepted = new Map<string, HistoryEntry>();
    const canonical = source.canonical ?? ((id: string) => id);
    const unitOf = (row: HistoryEntry) => canonical(row.videoId, row.metaId);
    const completing = completion && unitOf(completion), check = historyIdentityGuard();
    let skipped = source.skipped ?? 0, plays = 0;
    function retired(row: HistoryEntry) {
      const at = Math.max(source.retired.get(unitOf(row)) ?? 0, source.retired.get(canonical(row.metaId)) ?? 0);
      return at > 0 && Date.parse(row.watchedAt) <= at * 1000;
    }
    function take(row: HistoryEntry) {
      const unit = unitOf(row), existing = all.get(unit);
      if (unit === completing && row.watched) plays = Math.max(plays, row.timesWatched);
      check(row, canonical(row.metaId), unit);
      if (existing && !newerHistory(row, existing)) return;
      all.set(unit, row);
      return unit;
    }
    // A newer browser resume can win the display without becoming durable. Preserve
    // imported rows independently until explicitly retired or replaced by an accepted edit.
    const local = saved.filter(row => !retired(row));
    for (const row of local) take(row);
    for (const row of source.entries) {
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
    for (const row of incoming) {
      if (retired(row)) continue;
      const unit = take(row);
      if (unit) accepted.set(unit, row);
    }
    guard();
    return { previous, all, local, skipped, accepted, unitOf, source };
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
    preview(bytes: Uint8Array) {
      guard();
      const { entries, duplicates } = readHistoryFile(bytes);
      const { previous, accepted } = plan(entries);
      let pending = true;
      return { accepted: accepted.size, ignored: duplicates + entries.length - accepted.size,
        async confirm() {
          if (!pending || !accepted.size) unavailable();
          pending = false;
          await write(() => {
            const next = plan(entries);
            if (next.previous !== previous || next.accepted.size !== accepted.size) unavailable();
            for (const [unit, row] of accepted) if (next.accepted.get(unit) !== row) unavailable();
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
        localStorage.removeItem(key + marked);
        localStorage.removeItem(key + recording);
        localStorage.removeItem(key);
        if (recent?.key === key) recent = undefined;
        if (enabled() || raw() !== null || localStorage.getItem(key + marked) !== null) unavailable();
      });
    },
  };
}
