import { reliableMetadata } from "./continueView";
import { canonicalPlaybackIdentity } from "./continue-watching-dedupe";
import { episodeHasAired, isSchedule, sortedVideos } from "./series";
import type { MetaItem, Video } from "./types";
import { episodeAddress } from "./watchHistoryFile";

/** Inspect the original inventory too. A malformed row discarded for navigation
 *  can still conflict with a saved identity or a season/episode address. */
export function flagEpisodeConflicts(series: string, raw: readonly Video[], videos: readonly Video[], ambiguous: Set<string>) {
  const seen = new Set<string>(), conflicts = new Set<string>();
  function count(key: string) {
    if (seen.has(key)) conflicts.add(key);
    seen.add(key);
  }
  for (const row of raw) {
    if (typeof row?.id === "string") {
      const key = "id:" + canonicalPlaybackIdentity(row.id, "series");
      count(key);
      // Retain contradictory provider evidence even though display rows strip hints.
      // Accept an exact coordinate, a single absolute number, or an opaque key.
      const encoded = row.id.includes(":");
      if (row.id === series || row.id !== row.id.trim() || !reliableMetadata(series, row, row) ||
          (encoded && row.id !== series + ":" + row.season + ":" + row.episode &&
            !(row.season === 1 && row.id === series + ":" + row.episode))) conflicts.add(key);
    }
    if (Number.isInteger(row?.season) && Number.isInteger(row?.episode)) count(row.season + ":" + row.episode);
  }
  for (const v of videos) {
    if (conflicts.has("id:" + canonicalPlaybackIdentity(v.id, "series")) || conflicts.has(v.season + ":" + v.episode)) {
      ambiguous.add(v.id);
    }
  }
}

export function prefixInventory(original: MetaItem, meta: MetaItem, videos: Video[], live: WeakSet<Video>,
  ambiguous: ReadonlySet<string>) {
  const { id: series, videos: raw } = meta;
  if (!Array.isArray(raw) || isSchedule(original) || isSchedule(meta)) return;
  const incomplete = raw.length !== videos.length;
  const eligible = new Map<string, Video>();
  for (const video of videos) {
    const { season, episode, id } = video;
    if (!season || !episode || live.has(video) || ambiguous.has(id) || !episodeAddress(series, id)) continue;
    // Match the provider's actual ID verbatim. Never invent an episode ID from a title or a part.
    if (id === series + ":" + season + ":" + episode || (season === 1 && id === series + ":" + episode)) eligible.set(id, video);
  }
  let chronological: Video[] | undefined;
  const released = (video: Video, now: number) => eligible.get(video.id) === video && !!video.released?.trim() && episodeHasAired(video, now);
  return {
    available: (video: Video) => released(video, Date.now()),
    accepts(id: string) {
      const video = eligible.get(id);
      return !!video && released(video, Date.now());
    },
    through(anchor: Video) {
      const now = Date.now();
      if (!released(anchor, now)) return null;
      let gaps = incomplete, season = 1, episode = 0;
      const ids: string[] = [];
      for (const row of chronological ??= sortedVideos(videos)) {
        if (row.season === 0) continue;
        if (!released(row, now)) { gaps = true; continue; }
        if (row.season === season ? row.episode !== episode + 1 : row.season !== season + 1 || row.episode !== 1 || !episode) gaps = true;
        season = row.season!;
        episode = row.episode!;
        ids.push(row.id);
        if (row === anchor) return { ids, gaps };
      }
      return null;
    },
  };
}
