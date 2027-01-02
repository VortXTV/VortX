import type { MetaItem, Video } from "./types";
import { isLiveType } from "./liveGuide";
import { MAX_EPISODE, MAX_SEASON } from "./vortxLink";

// Series helpers, a direct port of the earlier desktop UI's season/episode handling (which itself
// mirrors DetailView.swift's CoreSeasonedEpisodes). A series shows a season selector + episode list;
// a movie shows streams directly.

/** A series with no listed episodes still needs an episode before it can play. */
export function isSeries(type: string): boolean {
  return type === "series";
}

/** A programme schedule is not another inventory of this series. */
type ScheduleFlags = {
  isLive?: unknown; live?: unknown; scheduled?: unknown; isScheduled?: unknown; hasScheduledVideos?: unknown;
  is_live?: unknown; is_scheduled?: unknown; has_scheduled_videos?: unknown;
};
export function isSchedule(item: ScheduleFlags & {
  id?: unknown; type?: unknown; behaviorHints?: ScheduleFlags & { defaultVideoId?: unknown; featuredVideoId?: unknown };
}): boolean {
  const hints = item.behaviorHints;
  // Some catalogues flag the episode calendar on every IMDb series, even finished ones.
  const calendar = hints?.hasScheduledVideos === true && item.type === "series" && typeof item.id === "string" &&
    /^tt[0-9]{6,10}$/.test(item.id) && hints.defaultVideoId == null && hints.featuredVideoId == null;
  const flagged = (row?: ScheduleFlags, ignoreCalendar = false) => !!(row?.isLive || row?.live || row?.scheduled || row?.isScheduled ||
    (!ignoreCalendar && row?.hasScheduledVideos) || row?.is_live || row?.is_scheduled || row?.has_scheduled_videos);
  return (typeof item.type === "string" && isLiveType(item.type)) || flagged(item) || flagged(hints, calendar);
}

/** A movie's add-on request may use an IMDb video ID while the catalog and progress keep their own ID. */
export function movieVideoID(type: string, id: string, meta: MetaItem | null, episode: Video | null, live: boolean): string | undefined {
  if (live || episode || type !== "movie" || meta?.type !== type || meta.id !== id || isSchedule(meta) ||
      !/^(?:tmdb:(?:movie:)?|kitsu:|anilist:|anidb:|mal:)[1-9][0-9]{0,9}$/.test(id)) return;
  const hint = meta.behaviorHints?.defaultVideoId;
  if (typeof hint !== "string" || !/^tt(?!0+$)[0-9]{1,10}$/.test(hint)) return;
  if (meta.videos != null) {
    if (!Array.isArray(meta.videos) || meta.videos.length > 1) return;
    const [video] = meta.videos;
    if (meta.videos.length && (video?.id !== hint || video.season != null || video.episode != null || isSchedule({type, ...video}))) return;
  }
  return hint;
}

export function matchesSeries(original: MetaItem, other: MetaItem): boolean {
  if (other.type !== "series" || other.id !== original.id || isSchedule(other)) return false;
  const first = original.releaseInfo?.trim(), second = other.releaseInfo?.trim();
  if (!first || !second) return true;
  const year = (s: string) => Number(/^(\d{4})(?!\d)/.exec(s)?.[1]);
  return year(first) > 0 && year(first) === year(second);
}

// Preserve uncertainty on the projected row without copying an arbitrary provider object
// into display metadata or preventing a viewer from opening this episode explicitly.
const invalidReleaseDates = new WeakSet<Video>();

/** Missing dates remain compatible with older catalogues. A supplied date must be unambiguous. */
export function episodeHasAired(video: Video, now = Date.now()): boolean {
  if (invalidReleaseDates.has(video)) return false;
  if (video.released == null) return true;
  if (typeof video.released !== "string") return false;
  const raw = video.released.trim();
  if (!raw) return true;
  if (raw.length > 48 || !/^\d{4}-\d\d-\d\d(?:T(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.\d{1,9})?(?:Z|[+-](?:(?:0\d|1[0-7]):[0-5]\d|18:00)))?$/.test(raw)) return false;
  const day = raw.slice(0, 10);
  const utc = Date.parse(day + "T00:00:00Z");
  // Date.parse normalizes some impossible days into the following month.
  if (!Number.isFinite(utc) || !new Date(utc).toISOString().startsWith(day)) return false;
  return (raw.length === 10 ? utc : Date.parse(raw)) <= now;
}

/** Project just the episode identity and display fields. A second listing is never a source of streams. */
export function seriesEpisodes(seriesId: string, videos: unknown, source: "original" | "alternate",
  liveEpisodes?: WeakSet<Video>): Video[] {
  if (!Array.isArray(videos)) return [];
  const episodes: Video[] = [];
  const ids = new Map<string, number>(), numbers = new Map<string, number>();
  for (const row of videos) {
    if (!row || typeof row !== "object") continue;
    const { id, season, episode } = row;
    if (typeof id !== "string" || !id || id === seriesId || id.trim() !== id ||
        /[\u0000-\u001f\u007f\ud800-\udfff]|:\/\//u.test(id)) continue;
    // Even a malformed duplicate makes a previously usable id unsafe to route.
    ids.set(id, (ids.get(id) ?? 0) + 1);
    if (season !== undefined && (!Number.isInteger(season) || season < 0 || season > MAX_SEASON)) continue;
    if (episode !== undefined && (!Number.isInteger(episode) || episode < 1 || episode > MAX_EPISODE)) continue;
    const complete = season !== undefined && episode !== undefined;
    if (!complete && (source === "alternate" || (season === undefined && episode === undefined))) continue;
    const number = `${season}:${episode}`;
    if (complete) numbers.set(number, (numbers.get(number) ?? 0) + 1);
    // An opaque episode id is fine. A second add-on's known title id is not an episode handle.
    const named = /^(?:(?:imdb:)?tt\d+|tmdb:(?:(?:movie|tv|series|show):)?\d+|(?:kitsu|anilist|mal|anidb):\d+)(?::(.*))?$/i.exec(id);
    if (named && (source === "alternate" || (complete && /^\d+:\d+$/.test(named[1]))) && id !== `${seriesId}:${number}`) continue;
    if (source === "alternate") {
      if (/[\\/?#]|^magnet:/i.test(id)) continue;
      if (isSchedule(row) || (typeof row.released === "string" && Date.parse(row.released) > Date.now())) continue;
    }
    const video: Video = { id, season, episode };
    if (row.released != null && typeof row.released !== "string") invalidReleaseDates.add(video);
    // Keep a live marker on this exact projected episode without adding fields to saved metadata.
    if (source === "original" && isSchedule(row)) liveEpisodes?.add(video);
    for (const key of ["title", "name", "released", "overview", "description"] as const) {
      if (typeof row[key] === "string") video[key] = row[key];
    }
    if (source === "original" && (row.isSeriesFinale === true || row.seriesFinale === true ||
        row.episode_type === "series_finale")) video.seriesFinale = true;
    if (source === "original" && typeof row.thumbnail === "string") video.thumbnail = row.thumbnail;
    const score = row.rating ?? row.imdbRating ?? row.vote_average;
    if (source === "original" && (typeof score === "number" || (typeof score === "string" && /^\d{1,2}(\.\d+)?$/.test(score))) &&
        Number(score) > 0 && Number(score) <= 10) video.rating = Number(score);
    episodes.push(video);
  }
  // Keep unaffected neighbours, but never guess a link target from conflicting rows.
  return episodes.filter(v => ids.get(v.id) === 1 &&
    (v.season === undefined || v.episode === undefined || numbers.get(`${v.season}:${v.episode}`) === 1));
}

/** Videos sorted season-then-episode-then-id, the canonical episode order. */
export function sortedVideos(videos: Video[]): Video[] {
  return [...videos].sort((a, b) => {
    const sa = a.season ?? 0;
    const sb = b.season ?? 0;
    if (sa !== sb) return sa - sb;
    const ea = a.episode ?? 0;
    const eb = b.episode ?? 0;
    if (ea !== eb) return ea - eb;
    return a.id < b.id ? -1 : a.id > b.id ? 1 : 0;
  });
}

/** The distinct season numbers present, ascending (0 = Specials). */
export function seasonsOf(videos: Video[]): number[] {
  return Array.from(new Set(videos.map((v) => v.season ?? 0))).sort((a, b) => a - b);
}

/** Episodes in one season, in episode order. */
export function episodesForSeason(videos: Video[], season: number): Video[] {
  return sortedVideos(videos.filter((v) => (v.season ?? 0) === season));
}

/** The season to land on: first non-special season, else the first season present. */
export function defaultSeason(seasons: number[]): number {
  return seasons.find((s) => s > 0) ?? seasons[0] ?? 1;
}
