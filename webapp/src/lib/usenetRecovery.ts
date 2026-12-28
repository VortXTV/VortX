import type { StreamGroup } from "./addon";
import type { WatchedSource } from "./bingePick";
import { automaticQualityAllowed, continuityFacts, isWebReady, qualityLabel, resolutionOf } from "./streamRanking";
import type { Stream, Video } from "./types";
import { isUsenetDirect } from "./usenetReleaseMemory";

// Retry history stays in memory for this play.
const MAX_RETRIES = 3;
const fields = new Set(["url", "name", "title", "description", "behaviorHints", "infoHash", "fileIdx"]);
const hints = new Set(["filename", "bingeGroup", "notWebReady", "videoHash", "videoSize"]);

/** A different route needs matching file evidence in addition to the release label.
 *  With only a filename, permit renewed signatures on the same route and file selectors. */
function evidence(row: Stream, episode: Video | null) {
  if (!isUsenetDirect(row) || !row.url || !isWebReady(row) || !automaticQualityAllowed(row) || qualityLabel(row) === "Other" ||
      Object.keys(row).some(key => !fields.has(key)) || !row.behaviorHints ||
      Object.keys(row.behaviorHints).some(key => !hints.has(key))) return null;
  const { filename, videoSize, videoHash } = row.behaviorHints as typeof row.behaviorHints & { videoSize?: number; videoHash?: string };
  const indexed = row.infoHash !== undefined || row.fileIdx !== undefined;
  if (indexed && (!row.infoHash || !/^[a-f0-9]{40}$/i.test(row.infoHash) || /^0+$/.test(row.infoHash) ||
      !Number.isSafeInteger(row.fileIdx) || row.fileIdx! < 0)) return null;
  if (videoSize !== undefined && (!Number.isSafeInteger(videoSize) || videoSize <= 0)) return null;
  if (videoHash !== undefined && (typeof videoHash !== "string" || !/^[a-f0-9]{16}$/i.test(videoHash) || /^0+$/.test(videoHash))) return null;
  try {
    const link = new URL(row.url);
    const path = decodeURIComponent(link.pathname);
    if (link.protocol !== "https:" || link.username || link.password || link.hash ||
        /\.(?:nzb|torrent|m3u8?|mpd|rar|zip|7z)(?:$|\/)/i.test(path)) return null;
    const file = filename ?? path.split("/").pop();
    if (!indexed && (!file || !/^[^\\/\r\n]+\.(?:mp4|m4v|webm|mov)$/i.test(file))) return null;
    const text = [row.name, row.title, row.description, file, path].join("\n");
    if (/(?:^|[^a-z])(?:sample|trailer|preview|extras?|bonus)(?![a-z])/i.test(text)) return null;
    if (episode) {
      if (!Number.isSafeInteger(episode.season) || !Number.isSafeInteger(episode.episode) ||
          (!indexed && !/(?:s\d+e\d+|\d{1,3}x\d{1,4})(?!\d)/i.test(file ?? ""))) return null;
    } else if (/s\d+e\d+|(?:^|\D)\d{1,3}x\d{1,4}(?!\d)/i.test(text)) return null;
    const facts = continuityFacts(row, episode);
    if (!facts) return null;
    link.searchParams.sort();
    const address = link.href;
    for (const key of [...link.searchParams.keys()]) {
      if (/^(?:token|expires?|signature|sig|policy|key-pair-id|x-amz-(?:date|expires|signature|security-token))$/i.test(key)) link.searchParams.delete(key);
    }
    const strong = indexed || !!videoHash || !!videoSize;
    // A query may select a different file or audio track, even when the hints were copied.
    const identity = JSON.stringify([row.infoHash?.toLowerCase(), row.fileIdx, indexed ? filename : file, videoSize,
      videoHash?.toLowerCase(), strong ? link.search : link.href, row.behaviorHints.bingeGroup, facts.language, facts.tier]);
    return { identity, route: link.href, address };
  } catch { return null; }
}

export interface UsenetRecovery {
  current: () => boolean;
  next: (floor: number, signal: AbortSignal, mounted: () => boolean) => Promise<string | null>;
}

export function usenetRecovery(input: {
  selected: Stream;
  anchor: WatchedSource;
  episode: Video | null;
  groups: StreamGroup[];
  current: () => boolean;
  ranked: (groups: StreamGroup[]) => Stream[];
  refresh?: (current: () => boolean, signal: AbortSignal) => Promise<StreamGroup[]>;
  accept: (row: Stream, url: string) => void;
}): UsenetRecovery | undefined {
  const { selected, anchor, episode } = input;
  const original = evidence(selected, episode);
  if (!original) return;
  const selection = () => JSON.stringify([episode?.id, episode?.season, episode?.episode, selected]);
  const initial = selection();
  let active = selected, activeReceipt = JSON.stringify(selected);
  const current = () => input.current() && selection() === initial && JSON.stringify(active) === activeReceipt;
  const tried = new Set([original.address]);
  const routes = new Set([original.route]);
  let { groups, refresh } = input;
  let busy = false;
  const pick = (floor: number) => {
    const installed = groups.filter(group => anchor.installedAt(group.transportUrl));
    if (installed.length !== 1) return;
    for (const row of input.ranked(installed)) {
      if (!row.url || (resolutionOf(row) ?? 0) < Math.max(anchor.floor, floor)) continue;
      const proof = evidence(row, episode);
      if (proof && proof.identity === original.identity && !tried.has(proof.address) && !routes.has(proof.route)) {
        return { row, url: row.url, proof };
      }
    }
  };
  return {
    current,
    async next(floor, signal, mounted) {
      const valid = () => !signal.aborted && mounted() && current();
      if (busy || tried.size - 1 >= MAX_RETRIES || !valid()) return null;
      busy = true;
      try {
        let target = pick(floor);
        if (!target && refresh && valid()) {
          const read = refresh;
          refresh = undefined;
          groups = await read(valid, signal);
          if (!valid()) return null;
          // A newly signed address may repair a stale route, but no exact URL is tried twice.
          routes.clear();
          target = pick(floor);
        }
        if (!target || !valid()) return null;
        tried.add(target.proof.address);
        routes.add(target.proof.route);
        active = target.row;
        activeReceipt = JSON.stringify(active);
        input.accept(target.row, target.url);
        return target.url;
      } finally { busy = false; }
    },
  };
}
