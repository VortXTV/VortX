import { canonicalPlaybackIdentity } from "./continue-watching-dedupe";
import { filmAliases, filmOrder } from "./filmOrder";
import type { PickList } from "./hiddenRecommendations";
import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { localRecommendationSlot } from "./profiles";
import { sessionOwner } from "./vault";
import type { ViewerHistory } from "./nativeSyncProjection";
import { relatedTitles } from "./playerBrowse";
import { episodeHasAired, isSchedule, sortedVideos } from "./series";
import { openWatchHistory } from "./store";
import type { MetaItem, Video } from "./types";
import { viewerLocal } from "./viewerLocal";
import { historyId } from "./watchHistoryFile";

/** Local to one viewer and device. A queued switch press cannot grant a new viewer consent. */
export function postPlaySetting(id: string, binding?: string) {
  try {
    const viewer = viewerLocal("post-play");
    if (!viewer || viewer.id !== id || viewer.binding !== binding) return null;
    const { session } = sessionOwner();
    const slot = localRecommendationSlot(id);
    if (slot === null || (session && (!(session.dataKey instanceof Uint8Array) || session.dataKey.length !== 32))) return null;
    const owner = canonicalJSONHashSync([viewer.key, slot, session ? Array.from(session.dataKey) : null], "post-play-viewer-v1");
    const raw = localStorage.getItem(viewer.key);
    if (!viewer.current()) return null;
    // A missing preference uses the default. Persist an explicit opt-out for this viewer.
    const enabled = raw === null || raw === owner;
    const current = () => viewer.current() && localStorage.getItem(viewer.key) === raw && viewer.current();
    return {
      enabled,
      permitted() {
        try { return enabled && current(); } catch { return false; }
      },
      toggle() {
        try {
          if (!current()) return false;
          const next = enabled ? "off." + owner : owner;
          localStorage.setItem(viewer.key, next);
          return viewer.current() && localStorage.getItem(viewer.key) === next && viewer.current();
        } catch { return false; }
      },
    };
  } catch { return null; }
}

/** Only admitted playback, never portable imports or a shared browser's legacy progress. */
export function postPlayHistory(id: string, binding?: string) {
  try { return openWatchHistory(id, binding)?.confirmed() ?? null; }
  catch { return null; }
}

// A season ending, a closed year range, or simply running out of rows proves nothing on its own.
function seriesEnded(item: MetaItem, episode: Video | undefined, completed: ReadonlySet<string>): boolean {
  const meta = item as MetaItem & { status?: unknown; in_production?: unknown; next_episode_to_air?: unknown;
    number_of_episodes?: unknown; number_of_seasons?: unknown; last_episode_to_air?: { season_number?: unknown; episode_number?: unknown } };
  if (!episode?.season || !episode.episode || !item.videos || meta.in_production || meta.next_episode_to_air ||
      (meta.status != null && (typeof meta.status !== "string" || meta.status.trim().toLowerCase() !== "ended")) ||
      (!episode.seriesFinale && (!meta.status || (meta.number_of_episodes == null && !meta.last_episode_to_air)))) return false;
  const videos = sortedVideos(item.videos.filter(video => video.season !== 0));
  if (videos[videos.length - 1] !== episode ||
      (meta.number_of_episodes != null && meta.number_of_episodes !== videos.length) ||
      (meta.number_of_seasons != null && meta.number_of_seasons !== episode.season) ||
      (meta.last_episode_to_air != null && (meta.last_episode_to_air.episode_number !== episode.episode ||
        meta.last_episode_to_air.season_number !== episode.season))) return false;
  return videos.every((video, index) => {
    const previous = videos[index - 1];
    if (!video.season || !video.episode || !video.released?.trim() || !episodeHasAired(video) ||
        (video !== episode && (video.seriesFinale || !completed.has(video.id)))) return false;
    if (!previous) return video.season === 1 && video.episode === 1;
    return previous.season === video.season ? previous.episode! + 1 === video.episode :
      previous.season! + 1 === video.season && video.episode === 1;
  });
}

function aliases(type: string, id: string): string[] {
  const film = filmAliases({ type, id, name: "" });
  if (film.length > 1) return film;
  const imdb = /^(?:imdb:)?(tt\d+)$/.exec(id);
  if (imdb) return [imdb[1], "imdb:" + imdb[1]];
  const tmdb = /^tmdb:(?:(movie|tv|series|show):)?([1-9]\d*)$/.exec(id);
  return tmdb ? (type === "movie" ? ["tmdb:", "tmdb:movie:"] : ["tmdb:", "tmdb:series:", "tmdb:tv:", "tmdb:show:"])
    .map(prefix => prefix + tmdb[2]) : film;
}

function titleRoute({ id, type }: MetaItem) {
  if (!historyId(id) || /^(?:imdb:)?tt\d+:/i.test(id)) return false;
  if (!id.startsWith("tmdb:")) return true;
  return type === "movie" ? /^tmdb:(?:movie:)?[1-9]\d*$/.test(id) : /^tmdb:(?:(?:tv|series|show):)?[1-9]\d*$/.test(id);
}

function released(item: MetaItem) {
  const fields = item as MetaItem & { adult?: unknown; released?: unknown; release_date?: unknown };
  const date = fields.released ?? fields.release_date;
  return !fields.adult && (!date || typeof date === "string" && episodeHasAired({ id: item.id, released: date })) &&
    Number(/^(\d{4})/.exec(item.releaseInfo ?? "")?.[1] ?? 0) <= new Date().getUTCFullYear();
}

/** No inference of "unwatched" from absence. Filter recorded decisions and label only the source of a pick. */
export function postPlayPicks(item: MetaItem, episode: Video | undefined, related: MetaItem[],
  history: ViewerHistory | null, hidden: Pick<PickList, "has"> | null, releaseOrder = false,
  relatedIds?: (id: string) => string[]) {
  if (!history || !hidden || history.skipped || isSchedule(item) || !titleRoute(item) ||
      !(item.type === "movie" && !episode || item.type === "series" && episode)) return [];
  const completed = new Set<string>();
  const canonical = history.canonical ?? ((id: string) => id);
  const key = (id: string) => canonicalPlaybackIdentity(canonical(id), item.type);
  // Only the admitted catalogue can join two different namespaces for the same title.
  const identities = (id: string) => new Set([id, ...(relatedIds?.(id) ?? [])].flatMap(value => aliases(item.type, value)));
  const seen = new Set(Array.from(identities(item.id), key));
  for (const row of history.entries) {
    if (row.type !== item.type || !row.watched || row.at <= Math.max(history.retired.get(canonical(row.metaId)) ?? 0,
        history.retired.get(canonical(row.videoId, row.metaId)) ?? 0)) continue;
    if (row.type === "series" && row.metaId === item.id) completed.add(row.videoId);
    for (const alias of aliases(row.type, row.metaId)) seen.add(key(alias));
  }
  if (episode && !seriesEnded(item, episode, completed)) return [];
  const choices: { item: MetaItem; collection: boolean }[] = [];
  const offer = (row: MetaItem, collection: boolean) => {
    if (!titleRoute(row) || !released(row) || !row.name?.trim() || row.name.length > 180 ||
        /[\p{Cc}\p{Cf}]|:\/\/|(?:magnet|file|data):|(?:token|password|auth|key)=/iu.test(row.name)) return false;
    const ids = Array.from(identities(row.id));
    if (ids.some(id => seen.has(key(id)) || hidden.has({ ...row, id }))) return false;
    for (const id of ids) seen.add(key(id));
    choices.push({ item: row, collection });
    return true;
  };
  const guide = filmOrder(item, releaseOrder);
  if (guide) {
    const at = guide.parts.findIndex(part => part.id === guide.active);
    if (at >= 0) guide.parts.slice(at + 1).some(part => offer(part, true));
    for (const part of guide.parts) for (const alias of identities(part.id)) seen.add(key(alias));
  }
  for (const row of relatedTitles(item, related, guide?.parts)) {
    offer(row, false);
    if (choices.length === 3) break;
  }
  return choices;
}
