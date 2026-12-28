import { canonicalPlaybackIdentity, continueWatchingIdentityKeys } from "./continue-watching-dedupe";
import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { episodeHasAired, isSchedule, seriesEpisodes, sortedVideos } from "./series";
import type { MetaItem, Video } from "./types";
import { MAX_EPISODE, MAX_SEASON } from "./vortxLink";

export const mixLimit = 20;
export const mixModes = { ordered: "In order", shuffle: "Shuffle", unwatched: "Unwatched" };
type Episode = { season: number; episode: number };
export interface MixShow { key: string; mode: keyof typeof mixModes; last?: Episode }
export interface SeriesMix { name: string; shows: MixShow[]; after?: string }

export function mixName(value: unknown): value is string {
  return typeof value === "string" && !!value && value.trim() === value && value.length <= 60 &&
    !/[\u0000-\u001f\u007f\u202a-\u202e\u2066-\u2069\ud800-\udfff]|:\/\/|^magnet:/iu.test(value);
}

function validMix(mix: SeriesMix): boolean {
  if (!mixName(mix?.name) || !Array.isArray(mix.shows) || mix.shows.length < 2 || mix.shows.length > mixLimit ||
      Object.keys(mix).some(k => !["name", "shows", "after"].includes(k))) return false;
  const seen = new Set<string>();
  for (const show of mix.shows) {
    if (typeof show?.key !== "string" || !/^[a-f0-9]{64}$/.test(show.key) || seen.has(show.key) ||
        !Object.keys(mixModes).includes(show.mode) || Object.keys(show).some(k => !["key", "mode", "last"].includes(k))) return false;
    const row = show.last;
    if (row !== undefined && (!row || !Number.isInteger(row.season) || row.season < 1 || row.season > MAX_SEASON ||
        !Number.isInteger(row.episode) || row.episode < 1 || row.episode > MAX_EPISODE || Object.keys(row).length !== 2)) return false;
    seen.add(show.key);
  }
  return mix.after === undefined || seen.has(mix.after);
}

function validList(value: SeriesMix[]): boolean {
  return Array.isArray(value) && value.length <= mixLimit && value.every(validMix) &&
    new Set(value.map(m => m.name.toLowerCase())).size === value.length;
}

/** No title, video ID, poster, provider or playback data travels with the rotation. */
export function mixCollection(key: string, owns: () => boolean) {
  let raw: string | null, rows: SeriesMix[];
  try {
    if (!owns()) return null;
    raw = localStorage.getItem(key);
    if (raw && raw.length > 65536) return null;
    rows = raw === null ? [] : JSON.parse(raw);
    if (!validList(rows) || !owns()) return null;
  } catch { return null; }
  function current() {
    try { return owns() && localStorage.getItem(key) === raw && owns(); }
    catch { return false; }
  }
  return {
    current, get rows() { return rows; },
    save(next: SeriesMix[]): boolean {
      try {
        if (!validList(next)) return false;
        const data = next.length ? JSON.stringify(next) : null;
        if ((data && data.length > 65536) || !current()) return false;
        if (data === null) localStorage.removeItem(key);
        else localStorage.setItem(key, data);
        raw = data;
        if (!current()) return false;
        rows = next;
        return true;
      } catch { return false; }
    },
  };
}

/** Only exact, routeable titles. An alias of a series cannot occupy a second turn. */
export function mixCatalogue(verified: MetaItem[], saved: MetaItem[], enrolled: Set<string>,
  canonical?: (id: string) => string) {
  const titles = new Map<string, MetaItem>(), seen = new Set<string>();
  function add(item: MetaItem, existingOnly: boolean) {
    if (item.type !== "series" || isSchedule(item) || typeof item.name !== "string" || !item.name.trim() ||
        item.name.length > 512 || /[\u0000-\u001f\u007f\u202a-\u202e\u2066-\u2069\ud800-\udfff]|:\/\//u.test(item.name) ||
        typeof item.id !== "string" || !/^[A-Za-z0-9][A-Za-z0-9_.:-]{0,255}$/.test(item.id) ||
        /^(?:magnet|file|data|https?|stremio|vortx):|^tmdb:movie:/i.test(item.id)) return;
    const [identity] = continueWatchingIdentityKeys(item);
    if (!identity || canonicalPlaybackIdentity(item.id, "series") !== identity) return;
    const alias = canonical ? canonicalPlaybackIdentity(canonical(item.id), "series") : identity;
    if (!alias || seen.has(alias)) return;
    const key = canonicalJSONHashSync([item.id, item.name], "series-mix-show-v1");
    // Merged legacy rows alone never grant a new choice. An explicit enrollment can
    // survive relaunch only while the exact saved series is still in this Library.
    if (existingOnly && !enrolled.has(key)) return;
    seen.add(alias);
    titles.set(key, item);
  }
  verified.forEach(item => add(item, false));
  if (enrolled.size) saved.forEach(item => add(item, true));
  return titles;
}

/** Preview computes a choice without spending a turn. Redraw can start after a different show. */
export function rotation(mix: SeriesMix, after = mix.after) {
  const index = mix.shows.findIndex(show => show.key === after) + 1;
  return [...mix.shows.slice(index), ...mix.shows.slice(0, index)];
}

export function pickMixEpisode(meta: MetaItem, show: MixShow, completed: (ids: string[]) => ReadonlySet<string>,
  random = Math.random): (Video & Episode) | null {
  if (meta.type !== "series" || isSchedule(meta) || !Array.isArray(meta.videos) || meta.videos.length > 10000) return null;
  const episodes = sortedVideos(seriesEpisodes(meta.id, meta.videos, "alternate")).filter(
    (v): v is Video & Episode => !!v.season && !!v.episode && episodeHasAired(v));
  const last = show.last;
  if (show.mode === "shuffle") {
    const pool = last && episodes.length > 1
      ? episodes.filter(v => v.season !== last.season || v.episode !== last.episode) : episodes;
    return pool[Math.floor(random() * pool.length)] ?? null;
  }
  const done = show.mode === "unwatched" ? completed(episodes.map(v => v.id)) : null;
  const pool = done ? episodes.filter(v => !done.has(v.id)) : episodes;
  return pool.find(v => !last || v.season > last.season || (v.season === last.season && v.episode > last.episode)) ?? pool[0] ?? null;
}

export function playedMix(mix: SeriesMix, show: MixShow, video: Episode): SeriesMix {
  const last = { season: video.season, episode: video.episode };
  return { ...mix, after: show.key, shows: mix.shows.map(row => row === show ? { ...row, last } : row) };
}
