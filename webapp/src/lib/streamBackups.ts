import { hasArchive } from "./archiveSource";
import { streamRequestID, type StreamGroup, type fetchStreams } from "./addon";
import type { addonOrder } from "./addonOrder";
import type { Addon, MetaItem, Stream, Video } from "./types";
import { admittedGroups, type WatchedSource } from "./bingePick";
import { isSchedule, movieVideoID } from "./series";
import { applyStreamFilters, automaticQualityAllowed, continuityFacts, isWebReady, linkAvailability,
  qualityLabel, resolutionOf } from "./streamRanking";
import { getSettings } from "./settings";
import { captureSourceChecks, sourcePreferences } from "./sourcePreferences";
import { webReleaseMemory } from "./usenetReleaseMemory";

export interface BackupSearch {
  current: () => boolean;
  sufficient: () => boolean;
  load: (latest: StreamGroup[], current: () => boolean, signal?: AbortSignal) => Promise<StreamGroup[]>;
  busy?: boolean;
  retry?: boolean;
}

export interface StreamLookup {
  current: () => boolean;
  promise: Promise<StreamGroup[]>;
  more?: BackupSearch;
  watchedInstallation?: WatchedSource["installedAt"];
}

// This proof only decides whether to defer a request. Unknowns stay available for manual selection.
// For an episode, require its one exact marker in the filename and no conflicting label elsewhere.
function matchesFile(row: Stream, episode: Video | null, path: string) {
  const filename = row.behaviorHints?.filename ?? "";
  const text = [filename, row.name, row.title, row.description, path].join("\n");
  if (/(?:^|[^a-z])(?:sample|trailer|preview|extras?|bonus|episode|season|pack)(?![a-z])/i.test(text) ||
      /(?:^|\D)\d{1,2}x\d{1,3}(?!\d)|s\d+e\d+[ ._]*(?:[-+&]|to)[ ._]*(?:e|\d)|s\d+e\d+e\d/i.test(text)) return false;
  const marker = /s(\d+)e(\d+)(?![a-z0-9])/gi;
  const labels = [...text.matchAll(marker)];
  if (episode && (!Number.isSafeInteger(episode.episode) || !Number.isSafeInteger(episode.season) ||
      !filename.split(/[\\/]/).pop()?.match(marker))) return false;
  if (labels.some(m => !episode || Number(m[1]) !== episode.season || Number(m[2]) !== episode.episode)) return false;
  return !/(?:s\d+[ ._-]*e|(?:^|[^a-z])e[ ._-]*)\d/i.test(text.replace(marker, ""));
}

function enough(groups: StreamGroup[], needed: number, episode: Video | null, watched?: () => WatchedSource | null) {
  try {
    const settings = getSettings(), memory = webReleaseMemory.snapshot();
    const filtered = applyStreamFilters(groups, settings, sourcePreferences());
    const rows = filtered.map(({ transportUrl, addonName, streams }) => ({ base: transportUrl, addon: addonName, streams }));
    // A different installation, release, language or quality cannot stand in for the watched source.
    const candidates = watched ? admittedGroups(rows, watched(), memory, undefined, episode) : rows;
    const allowed = new Set(candidates.flatMap(group => group.streams));
    const paths = new Map<string, string | null>();
    for (const group of groups) for (const row of group.streams) {
      if (hasArchive(row) || !row.url) continue;
      const url = new URL(row.url);
      const path = decodeURIComponent(url.pathname), key = url.origin + path;
      const height = resolutionOf(row), facts = continuityFacts(row, episode, "incoming");
      const eligible = allowed.has(row) && height && height >= 720 &&
        (!settings.preferredQuality || height <= settings.preferredQuality) &&
        qualityLabel(row) !== "Other" && automaticQualityAllowed(row) && isWebReady(row) &&
        !row.infoHash && !row.externalUrl && !row.ytId && linkAvailability(row) === "Web link" &&
        facts?.tier === "direct" && memory.verdict(row) !== "dead" &&
        url.protocol === "https:" && !url.username && !url.password && /\.(?:mp4|webm|m3u8)$/i.test(path) &&
        matchesFile(row, episode, path);
      // Signed variants count only once. Conflicting evidence, even on a filtered duplicate,
      // leaves that path out of the threshold without removing anything from the source list.
      const proof = eligible ? JSON.stringify([height, facts.language, row.behaviorHints?.filename]) : null;
      paths.set(key, paths.has(key) && paths.get(key) !== proof ? null : proof);
    }
    return [...paths.values()].filter(Boolean).length >= needed;
  } catch { return false; }
}

function merge(order: Addon[], first: StreamGroup[], extra: StreamGroup[]) {
  const position = new Map(order.map((addon, index) => [addon.transportUrl, index]));
  const updated = new Map(first.map(group => [group.transportUrl, group]));
  for (const group of extra) updated.set(group.transportUrl, group);
  return [...updated.values()].sort((a, b) => position.get(a.transportUrl)! - position.get(b.transportUrl)!);
}

/** The default path still sends one parallel request per eligible installation. Conditional
 *  searches issue the second wave only on a current title and never touch a media URL. */
export function streamLookup(order: ReturnType<typeof addonOrder>, read: typeof fetchStreams, type: string, id: string,
  meta: MetaItem | null, episode: Video | null, live: boolean, current: () => boolean,
  watched?: () => WatchedSource | null): StreamLookup {
  const roles = order.backups;
  const activeOwner = () => current() && order.current();
  const hint = movieVideoID(type, id, meta, episode, live);
  const query = (providers: Addon[], valid: () => boolean, signal?: AbortSignal, watchedInstallation?: WatchedSource["installedAt"]) =>
    read(providers, type, id, { current: valid, movieVideoID: hint, signal, watchedInstallation });
  // Only a single wave can use the watched installation early. A configured backup
  // that cannot serve this episode does not turn a parallel search into two waves.
  const all = (allowEarly = true): StreamLookup => {
    const watchedInstallation = allowEarly && watched && episode?.id === id && type === "series" &&
      !live && meta && !isSchedule(meta) ? watched()?.installedAt : undefined;
    return { current: order.current, watchedInstallation, promise: query(order.addons, activeOwner, undefined, watchedInstallation) };
  };
  if (!roles?.selected.size || !meta || live || isSchedule(meta) ||
      (episode ? type !== "series" || episode.id !== id : type !== "movie" || meta.id !== id || meta.videos?.length)) return all();
  if (!roles.current()) return order.current() ? all(false) : { current: () => false, promise: Promise.resolve([]) };
  const active = order.addons.filter(addon => streamRequestID(addon, type, id, hint) !== undefined);
  const primary = active.filter(addon => !roles.selected.has(addon));
  const backups = active.filter(addon => roles.selected.has(addon));
  if (!primary.length || !backups.length) return all();
  const checks = captureSourceChecks();
  if (!order.current()) return { current: () => false, promise: Promise.resolve([]) };
  const request: StreamLookup = {
    current: roles.current,
    promise: query(primary, activeOwner).then(async groups => {
      if (!current() || !order.current()) return [];
      const sufficient = () => checks() && enough(groups, roles.needed, episode, watched) && checks();
      // Manual retries may have recovered a primary or backup since this wave was deferred.
      const load = async (latest: StreamGroup[], valid: () => boolean, signal?: AbortSignal) => {
        const ready = new Set(latest.filter(group => group.streams.length).map(group => group.transportUrl));
        const pending = backups.filter(addon => !ready.has(addon.transportUrl));
        return merge(active, latest, await query(pending, valid, signal));
      };
      if (sufficient() && roles.current()) {
        request.more = { current: roles.current, sufficient, load };
        return groups;
      }
      if (!current() || !order.current()) return [];
      // A complete search no longer depends on the optional backup preference.
      request.current = order.current;
      return load(groups, activeOwner);
    }),
  };
  return request;
}
