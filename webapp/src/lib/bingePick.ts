import type { Stream } from "./types";
import { isTorrent, pickPreferred, resolutionOf, type RankedGroup } from "./streamRanking";
import type { ReleaseSnapshot } from "./usenetReleaseMemory";
import { lines } from "./sourceStall";

// The next episode's automatic pick on the web, the owner's binge rule: it never leaves the add-on and release being
// watched for a P2P torrent or a lower picture. The watched release leads, then the watched add-on, then any other
// source; that order is a preference, not a filter. What qualifies at all is the filter: after an instant (non P2P)
// source no raw torrent, and with a known watched picture no source labelled below it, nor an unlabelled one, which
// cannot prove its picture, unless it is the watched release itself. With nothing qualifying, nothing starts on its
// own. A port of the Apple app's ChosenReleaseContinuityPolicy and SeriesSourceSticky.recordWatchedClass, kept for
// the visit to the title's page rather than per profile.

/** The source being watched, as the next episode's pick follows it. */
export interface WatchedSource {
  /** The add-on's transport url (a ranked group's base), or null when unknown. */
  readonly base: string | null;
  /** The add-on's own same-release id (behaviorHints.bingeGroup), or null when it sets none. */
  readonly release: string | null;
  /** Whether it played from a raw P2P torrent. After an instant source the next episode never does. */
  readonly p2p: boolean;
  /** The picture watched, in lines (2160, 1080, ...): no later episode starts below it on its own. Null: none known. */
  readonly floor: number | null;
}

/** A source as it was seen playing: its add-on and release, its class, its label and its decoded picture. */
export interface SeenSource {
  readonly base: string | null;
  readonly release: string | null;
  readonly p2p: boolean;
  /** Its labelled resolution, or null. */
  readonly label: number | null;
  /** Its decoded picture's resolution (sourceStall.decodedFloor), or null when unknown. */
  readonly decoded: number | null;
}

/** Whether `stream` in the add-on `base` is the watched release: the watched add-on's row in its release. */
function isWatchedRelease(base: string, stream: Stream, watched: WatchedSource): boolean {
  return watched.base !== null && base === watched.base && watched.release !== null &&
    stream.behaviorHints?.bingeGroup === watched.release;
}

/** Whether the next episode may start on `stream` (in the add-on `base`) on its own. */
function admits(base: string, stream: Stream, watched: WatchedSource): boolean {
  if (!watched.p2p && isTorrent(stream)) return false;
  if (watched.floor === null) return true;
  const label = resolutionOf(stream);
  if (label === null) return isWatchedRelease(base, stream, watched);
  return lines(label) >= lines(watched.floor);
}

/** The groups with only the sources the next episode may start on by itself; an add-on left empty goes. */
export function admittedGroups(groups: readonly RankedGroup[], watched: WatchedSource | null): RankedGroup[] {
  if (!watched) return groups.slice();
  return groups
    .map((group) => ({ ...group, streams: group.streams.filter((stream) => admits(group.base, stream, watched)) }))
    .filter((group) => group.streams.length > 0);
}

/** The next episode's automatic pick: from the first of the watched release, the watched add-on and every source
 *  that has a qualifying source not known dead (else the first that has any), the usual pick (preferred quality,
 *  web ready, ranked). A preferred quality cap below the picture watched is lifted to it. With nothing watched yet
 *  it is the usual pick; with nothing qualifying, undefined. */
export function bingePick(
  groups: readonly RankedGroup[],
  watched: WatchedSource | null,
  maxRes: number,
  sourceOrder: readonly unknown[] | undefined,
  releases: ReleaseSnapshot,
  preferKeywords: string,
): Stream | undefined {
  if (!watched) return pickPreferred(groups.slice(), maxRes, sourceOrder, releases, preferKeywords);
  const rows = admittedGroups(groups, watched).flatMap((group) => group.streams.map((stream) => ({ base: group.base, stream })));
  const pools = [
    rows.filter((row) => isWatchedRelease(row.base, row.stream, watched)),
    rows.filter((row) => watched.base !== null && row.base === watched.base),
    rows,
  ]
    .map((pool) => pool.map((row) => row.stream))
    .filter((pool) => pool.length > 0);
  const pool = pools.find((candidates) => candidates.some((stream) => releases.verdict(stream) !== "dead")) ?? pools[0];
  if (!pool) return undefined;
  const floor = lines(watched.floor);
  const cap = maxRes > 0 && floor > 0 && lines(maxRes) < floor ? floor : maxRes;
  return pickPreferred([{ base: "", addon: "", streams: pool }], cap, sourceOrder, releases, preferKeywords);
}

const known = (resolution: number | null): number | null => (resolution !== null && resolution > 0 ? resolution : null);

/** The lower of `resolution` and an optional cap, by lines. */
function lower(resolution: number, cap: number | null): number {
  return cap !== null && lines(cap) < lines(resolution) ? cap : resolution;
}

/** An automatic new anchor's floor: its decoded picture capped at its label; with no known picture, the watched
 *  floor capped at its label, or its label alone when nothing was watched yet. */
function anchoredFloor(decoded: number | null, label: number | null, watched: number | null): number | null {
  if (decoded !== null) return lower(decoded, label);
  return watched === null ? label : lower(watched, label);
}

/** Whether a seen source's class is kept: an automatic pick never turns an instant series into a P2P one. */
function keepsClass(observedP2P: boolean, prev: WatchedSource | null, explicit: boolean): boolean {
  return explicit || prev === null || prev.p2p || !observedP2P;
}

/** The source watched after `seen` played its first frame. A source from another add-on or release re-anchors the
 *  add-on, release, class and floor to it, so the binge follows what is on screen. A viewer's pick (`explicit`)
 *  takes its decoded picture as the floor, its label when that is unknown. An automatic one takes its picture capped
 *  at its label, and on the anchored source may raise the floor up to its label but never lower it. A source with no
 *  known add-on moves nothing but the class, and the floor only when the viewer picked it. */
export function reanchor(prev: WatchedSource | null, seen: SeenSource, explicit: boolean): WatchedSource {
  const decoded = known(seen.decoded);
  const label = known(seen.label);
  const base = seen.base || null;
  const release = seen.release || null;
  const current: WatchedSource = prev ?? { base: null, release: null, p2p: seen.p2p, floor: null };
  const p2p = keepsClass(seen.p2p, prev, explicit) ? seen.p2p : current.p2p;
  const reanchors = base !== null &&
    (current.base !== base || (current.release !== null && current.release !== release));
  if (reanchors) {
    return { base, release, p2p, floor: explicit ? decoded ?? label : anchoredFloor(decoded, label, current.floor) };
  }
  const sameSource = base !== null;
  const learned = sameSource && current.release === null ? release : current.release;
  const watchedPicture = explicit ? decoded : decoded === null ? null : lower(decoded, label);
  const raises = (explicit || sameSource) && watchedPicture !== null &&
    (explicit || lines(watchedPicture) > lines(current.floor));
  return { base: current.base, release: learned, p2p, floor: raises ? watchedPicture : current.floor };
}
