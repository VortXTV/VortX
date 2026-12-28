import type { HistoryPlayback, ViewerHistory } from "./nativeSyncProjection";
import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { episodeHasAired, isSchedule, sortedVideos } from "./series";
import type { CWEntry } from "./store";
import type { MetaItem, Video } from "./types";
import { episodeAddress, historyId } from "./watchHistoryFile";

export const finishModes = ["all", "30", "60", "120", "idle"] as const;
export const primaryActions = ["play", "details", "sources"] as const;
export const rowFields = ["art", "badges", "labels"] as const;
export interface ContinueOptions {
  mode: typeof finishModes[number];
  action: typeof primaryActions[number];
  latest: boolean;
  art: boolean;
  badges: boolean;
  labels: boolean;
}

export function continueOptions(value?: Partial<ContinueOptions>): ContinueOptions {
  return {
    mode: value?.mode && finishModes.includes(value.mode) ? value.mode : "all",
    action: value?.action && primaryActions.includes(value.action) ? value.action : "play",
    latest: value?.latest === true,
    art: value?.art !== false,
    badges: value?.badges !== false,
    labels: value?.labels !== false,
  };
}

const day = 86_400_000;
type Episode = { id: string; at: number };
const listings = new Map<string, { current: () => boolean; episodes: Episode[]; title?: string; year?: string }>();

export function retireContinueEpisodes() { listings.clear(); }

const titleKey = (meta: MetaItem) => typeof meta.name === "string" && meta.name.length <= 160 &&
  !/[\ud800-\udfff]/u.test(meta.name) ? canonicalJSONHashSync([meta.id, meta.name], "offline-series-v1") : undefined;
const releaseYear = (meta: MetaItem) => typeof meta.releaseInfo === "string" ? /^\d{4}\b/.exec(meta.releaseInfo)?.[0] : undefined;

/** Only positively checked Details rows can be offered by the offline editor. */
export function knownAiredEpisodes(series: MetaItem): Episode[] {
  const listing = listings.get(series.id);
  if (!listing) return [];
  if (!listing.current()) { listings.delete(series.id); return []; }
  const year = releaseYear(series);
  if (!listing.title || listing.title !== titleKey(series) || (year && listing.year && year !== listing.year)) return [];
  const now = Date.now();
  return listing.episodes.filter(row => row.at <= now).map(row => ({ ...row }));
}

/** Detail strips provider hints from display rows. A veto in either copy still applies,
 *  including to episodes other than the partially watched one. */
export function reliableMetadata(series: string, raw: Video | MetaItem, row?: Video): boolean {
  if (isSchedule(raw as Parameters<typeof isSchedule>[0])) return false;
  const source = raw as (Video | MetaItem) & Record<string, unknown>;
  for (const facts of [source, source.behaviorHints, source.behavior_hints]) {
    if (facts == null) continue;
    if (typeof facts !== "object" || Array.isArray(facts)) return false;
    for (const [name, value] of Object.entries(facts)) {
      switch (name.replaceAll("_", "").toLowerCase()) {
        case "seriesid": case "parentid": case "metaid": case "showid": case "titleid":
          if (value !== series) return false;
          break;
        case "id": case "episodeid": case "videoid":
          if (value !== (row?.id ?? series)) return false;
          break;
        case "season": case "seasonnumber":
          if (value !== row?.season) return false;
          break;
        case "episode": case "episodenumber":
          if (value !== row?.episode) return false;
          break;
        case "isreleased": case "isavailable": case "available": case "hasaired": case "complete": case "iscomplete":
          if (value !== true) return false;
          break;
        case "ispart": case "isspecial": case "special": case "istrailer": case "islive": case "live":
        case "scheduled": case "isscheduled": case "hasscheduledvideos": case "withdrawn": case "iswithdrawn":
        case "hasmore": case "partial": case "ispartial": case "incomplete": case "isincomplete":
        case "private": case "isprivate": case "unavailable": case "isunavailable":
          if (value !== false) return false;
          break;
        case "part": case "partid": case "partnumber":
          if (value != null) return false;
          break;
        case "type":
          if (value !== "series" && (!row || value !== "episode")) return false;
          break;
      }
    }
  }
  return true;
}

export function continueInventoryAvailable(meta: MetaItem): boolean {
  return meta.type === "series" && reliableMetadata(meta.id, meta);
}

/** A bounded, in-memory projection of the original Details response. The metadata grant
 *  expires on viewer or installation change. Never retain artwork, links or provider fields. */
export function rememberContinueEpisodes(id: string, raw: Video[] | undefined, listed: readonly Video[],
  ambiguous: ReadonlySet<string> | undefined, current: (() => boolean) | undefined, live?: WeakSet<Video>, meta?: MetaItem) {
  listings.delete(id);
  if (!current?.() || !Array.isArray(raw) || !listed.length || raw.length !== listed.length ||
      listed.length > 10_000 || ambiguous?.size || !historyId(id)) return;
  for (const [index, row] of listed.entries()) {
    const original = raw[index];
    if (!original || !row || live?.has(row) || original.id !== row.id || original.season !== row.season ||
        original.episode !== row.episode || original.released !== row.released || !reliableMetadata(id, original, row)) return;
  }
  const episodes: Episode[] = [];
  let season = 1, episode = 0;
  for (const row of sortedVideos([...listed])) {
    if (row.season === 0) continue;
    if (!row.season || !row.episode || !episodeAddress(id, row.id) ||
        (row.id !== id + ":" + row.season + ":" + row.episode && !(row.season === 1 && row.id === id + ":" + row.episode)) ||
        isSchedule(row as Parameters<typeof isSchedule>[0]) || typeof row.released !== "string" || !row.released.trim() ||
        !episodeHasAired(row, Infinity) || /[+-](?:14:(?!00)|1[5-8]:)/.test(row.released)) return;
    // A skipped episode or season leaves the size of the inventory unknown.
    if (row.season === season ? row.episode !== episode + 1 :
      !episode || row.season !== season + 1 || row.episode !== 1) return;
    season = row.season;
    episode = row.episode;
    episodes.push({ id: row.id, at: Date.parse(row.released.trim()) });
  }
  if (!episodes.length) return;
  let size = episodes.length;
  for (const entry of listings.values()) size += entry.episodes.length;
  for (const [key, entry] of listings) {
    if (listings.size < 40 && size <= 20_000) break;
    size -= entry.episodes.length;
    listings.delete(key);
  }
  const source = meta?.type === "series" && meta.id === id ?
    { title: titleKey(meta), year: releaseYear(meta) } : {};
  listings.set(id, { current, episodes, ...source });
}

export interface ContinueFacts {
  minutes?: number;
  idleDays?: number;
  episode?: string;
  lastAir?: number;
  remaining?: number;
  nextAir?: number;
  days?: number;
}

function remainingMinutes(row: CWEntry) {
  if (!Number.isFinite(row.position) || !Number.isFinite(row.duration) ||
      row.position <= 0 || row.duration <= row.position || (!row.nativeAccepted && row.position / row.duration >= 0.95)) return;
  const duration = Math.round(row.duration * 1000), offset = Math.round(row.position * 1000);
  if (Number.isSafeInteger(duration) && offset > 0 && duration > offset) return Math.ceil((duration - offset) / 60_000);
}

/** Filter the folded Continue Watching winners without changing their playback identity or order.
 *  The only clocks here are the active play and explicitly dated episodes in an admitted listing. */
export function continueRows(progress: readonly CWEntry[], preferences: Partial<ContinueOptions> | undefined,
  history: ViewerHistory | null, completed: (series: string, ids: string[]) => ReadonlySet<string> | "limited" | null,
  now = Date.now(), permitted: (row: CWEntry) => boolean = () => true) {
  const options = continueOptions(preferences), { mode } = options;
  const rows: CWEntry[] = [], unknown: CWEntry[] = [];
  const facts = new Map<CWEntry, ContinueFacts>();
  const pending = new Map<string, CWEntry>(), verified = new Set<CWEntry>();
  const recorded = new Map<string, Map<string, HistoryPlayback>>();
  let wake = Infinity;
  for (const row of progress) if (row.nativeAccepted) pending.set(row.resumeId, row);
  if (history && (listings.size || pending.size)) {
    const gone = (id: string, parent?: string) => history.retired.get(history.canonical?.(id, parent) ?? id) ?? 0;
    for (const play of history.entries) {
      if (play.at <= Math.max(gone(play.metaId), gone(play.videoId, play.metaId))) continue;
      const winner = pending.get(play.videoId);
      if (winner && !play.watched && play.type === winner.type && play.metaId === winner.id &&
          play.at * 1000 === winner.updatedAt && play.offsetMs === Math.round(winner.position * 1000) &&
          play.durationMs === Math.round(winner.duration * 1000)) verified.add(winner);
      if (play.type === "series" && listings.has(play.metaId)) {
        const plays = recorded.get(play.metaId) ?? new Map<string, HistoryPlayback>();
        const prior = plays.get(play.videoId);
        if (!prior || play.at > prior.at || (play.at === prior.at && !play.watched)) plays.set(play.videoId, play);
        recorded.set(play.metaId, plays);
      }
    }
  }
  for (const row of progress) {
    const info: ContinueFacts = {};
    facts.set(row, info);
    const series = row.type === "series" && episodeAddress(row.id, row.resumeId);
    const movie = row.type === "movie" && historyId(row.id) && row.id === row.resumeId;
    if ((movie || series) && !isSchedule(row) && permitted(row) && (!row.nativeAccepted || verified.has(row))) {
      info.minutes = remainingMinutes(row);
      if (Number.isSafeInteger(row.updatedAt) && row.updatedAt > 0 && row.updatedAt <= now) {
        info.idleDays = Math.floor((now - row.updatedAt) / day);
        if (mode === "idle") wake = Math.min(wake, row.updatedAt + Math.max(30, info.idleDays + 1) * day);
      }
      if (series) {
        const [part, ep] = row.resumeId.slice(row.id.length + 1).split(":");
        info.episode = ep ? "S" + part + "E" + ep : "Ep " + part;
        const listing = listings.get(row.id);
        if (listing && !listing.current()) listings.delete(row.id);
        else if (listing?.episodes.some(e => e.id === row.resumeId && e.at <= now)) {
          const aired = listing.episodes.filter(e => e.at <= now);
          const ids = new Set(aired.map(e => e.id));
          const plays = recorded.get(row.id);
          // A contiguous prefix can still be incomplete. History for a missing episode
          // contradicts both the count and the dates. Retired history has no such authority.
          const consistent = !plays || [...plays.keys()].every(id => ids.has(id));
          const done = consistent && history && !history.skipped ? completed(row.id, [...ids]) : null;
          const complete = done && done !== "limited" && [...done].every(id => ids.has(id));
          if (complete) info.remaining = aired.filter(e => e.id === row.resumeId ||
            (!done.has(e.id) && !plays?.get(e.id)?.watched)).length;
          if (consistent && (!history || history.skipped || done === "limited" || complete)) for (const { at } of listing.episodes) {
            if (at <= now) info.lastAir = Math.max(info.lastAir ?? -Infinity, at);
            else info.nextAir = Math.min(info.nextAir ?? Infinity, at);
          }
          if (info.nextAir !== undefined) {
            info.days = Math.ceil((info.nextAir - now) / day);
            wake = Math.min(wake, info.nextAir - (info.days - 1) * day);
          }
        }
      }
    }
    if (mode === "all") rows.push(row);
    else if ((mode === "idle" ? info.idleDays : info.minutes) === undefined) unknown.push(row);
    else if (mode === "idle" ? info.idleDays! >= 30 : info.minutes! <= Number(mode)) rows.push(row);
  }
  if (options.latest) {
    const air = (row: CWEntry) => facts.get(row)?.lastAir ?? -Infinity;
    rows.sort((a, b) => air(b) - air(a));
    unknown.sort((a, b) => air(b) - air(a));
  }
  return { options, rows, unknown, facts, wake };
}

export type ContinueView = ReturnType<typeof continueRows>;
