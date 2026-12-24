import type { Stream, Video } from "./types";
import type { StreamGroup } from "./addon";
import { continuityFacts, pickPreferred, resolutionOf, type RankedGroup } from "./streamRanking";
import type { ReleaseSnapshot } from "./usenetReleaseMemory";
import { decodedFloor, lines } from "./sourceStall";

// Private to this visit. Compare the installation itself, never the displayed add-on name.
// Neither its configured address nor a media URL belongs in a saved pin or a diagnostic.
export interface WatchedSource {
  readonly installedAt: (base: string) => boolean;
  readonly sameMedia: (candidate: Stream) => boolean;
  readonly release: string;
  readonly language: string;
  readonly tier: "direct" | "cached";
  readonly floor: number;
  readonly height: number;
}

/** The exact selected row must belong to one installation. Its advertised picture only
 *  pre-filters this episode's alternatives. Only a played frame can anchor the next episode. */
export function sourceAnchor(groups: readonly StreamGroup[], stream: Stream, preference: string, episode?: Video | null): WatchedSource | null {
  const rows = groups.filter(group => group.streams.includes(stream));
  const base = rows[0]?.transportUrl;
  if (!base?.trim() || rows.length !== 1 || groups.filter(group => group.transportUrl === base).length !== 1) return null;
  const release = stream.behaviorHints?.bingeGroup;
  const facts = continuityFacts(stream, episode);
  const floor = resolutionOf(stream);
  if (!facts || !floor || typeof release !== "string" || !release.trim()) return null;
  const preferred = preference.trim().toLowerCase().split(/[-_]/)[0];
  if (preferred && preferred !== facts.language) return null;
  return {
    installedAt: candidate => candidate === base,
    sameMedia: candidate => stream.url === candidate.url || sameFile(stream, candidate),
    release, ...facts, floor, height: 0,
  };
}

/** Retain actual lines separately from the label class: two 1080p releases may
 *  have different cropped heights. A viewer's new choice starts a fresh floor. */
export function reanchor(anchor: WatchedSource | null, width: number, height: number,
  previous: WatchedSource | null = null): WatchedSource | null {
  if (!anchor || !Number.isSafeInteger(width) || !Number.isSafeInteger(height) || width <= 0 || height <= 0) return null;
  return {
    ...anchor,
    floor: Math.max(previous?.floor ?? 0, decodedFloor(width, height) ?? 0, height),
    height: Math.max(previous?.height ?? 0, height),
  };
}

function sameFile(selected: Stream, candidate: Stream): boolean {
  const hash = selected.infoHash;
  return typeof hash === "string" && /^[a-f0-9]{40}$/i.test(hash) && typeof candidate.infoHash === "string" &&
    hash.toLowerCase() === candidate.infoHash.toLowerCase() && Number.isSafeInteger(selected.fileIdx) &&
    selected.fileIdx! >= 0 && selected.fileIdx === candidate.fileIdx;
}

/** Check every row before ranking or deduplicating URLs. Only a same-episode
 *  retry requires the identical file. An episode transition uses the next listing. */
export function admittedGroups(groups: readonly RankedGroup[], watched: WatchedSource | null,
  releases: ReleaseSnapshot, retry?: Stream, episode?: Video | null): RankedGroup[] {
  if (!watched || (!retry && !watched.height)) return [];
  const installed = groups.filter(group => watched.installedAt(group.base));
  if (installed.length !== 1) return [];
  const group = installed[0];
  const streams = group.streams.filter(stream => {
    if (stream.behaviorHints?.bingeGroup !== watched.release || releases.verdict(stream) === "dead") return false;
    if (retry ? !sameFile(retry, stream) : watched.sameMedia(stream)) return false;
    const facts = continuityFacts(stream, episode);
    return facts?.language === watched.language && facts.tier === watched.tier &&
      lines(resolutionOf(stream)) >= watched.floor;
  });
  return streams.length ? [{ ...group, streams }] : [];
}

export function bingePick(
  groups: readonly RankedGroup[],
  watched: WatchedSource | null,
  maxRes: number,
  sourceOrder: readonly unknown[] | undefined,
  releases: ReleaseSnapshot,
  preferKeywords: string,
  episode?: Video | null,
): Stream | undefined {
  if (!watched) return undefined;
  const pool = admittedGroups(groups, watched, releases, undefined, episode);
  const cap = maxRes > 0 ? Math.max(lines(maxRes), watched.floor) : 0;
  return pickPreferred(pool, cap, sourceOrder, releases, preferKeywords);
}

/** A metered transition stops both early media loading and automatic playback. */
export function allowAutomaticPlayback(): boolean {
  if (typeof navigator === "undefined") return true;
  const link = (navigator as Navigator & { connection?: { saveData?: boolean; type?: string } }).connection;
  return navigator.onLine !== false && !link?.saveData && link?.type !== "cellular";
}
