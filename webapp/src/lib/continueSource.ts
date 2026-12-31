import type { StreamGroup } from "./addon";
import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { directPath } from "./sourceShortlist";
import { cwSource } from "./store";
import { isWebReady, linkAvailability, matchesFileQuery, providerEpisodeFile, resolutionOf, sourceExpired, statedAudio } from "./streamRanking";
import type { Stream, Video } from "./types";

// Compare freshly returned rows. Neither a configured add-on address nor a signed
// playback URL is a reusable credential in Continue Watching.
export { cwSource };

const providerKey = (base: string) => canonicalJSONHashSync(base, "continue-source-installation-v1");

// An optional installation digest lets a restart put the provider in the first
// batch. It only affects scheduling. The original file proof is still required.
export function rememberProvider(file: string, base: string): string {
  return file + ":" + providerKey(base);
}

export function resumeProvider(key: string) {
  const provider = key.split(":")[1];
  return provider ? (base: string) => providerKey(base) === provider : undefined;
}

function fileKey(base: string, row: Stream, episode: Video | null, at = Date.now(), renewing = false): string | undefined {
  if (row.infoHash !== undefined && (typeof row.infoHash !== "string" || /^0+$/.test(row.infoHash))) return;
  const path = directPath(row);
  if (!path || !row.url?.startsWith("https://") || row.url.includes("#") || /[\\\p{Cc}]/u.test(path)) return;
  const link = new URL(row.url);
  // An expired signature is no longer a second way to open this file.
  if (!matchesFileQuery(link, episode, "signed") || sourceExpired(link, at, episode)) return;
  if (/%(?:25|2f|5c|23|3f)/i.test(link.pathname) || /(?:^|\/)(?:redirect|resolve)(?:[./]|$)/i.test(path)) return;
  const proxy = /(?:^|\/)proxy(?:[./]|$)/i.test(path);
  if (proxy && (!renewing || !/^\/api\/v1\/proxy\/[eu]\.[\w=-]+\.[\w=-]+\/[^/]+$/.test(path))) return;
  const { filename, videoHash, videoSize, bingeGroup } = row.behaviorHints ?? {};
  if (videoSize !== undefined && (!Number.isSafeInteger(videoSize) || videoSize <= 0)) return;
  if (videoHash !== undefined && (typeof videoHash !== "string" || !/^(?!0+$)[a-f0-9]{16}$/i.test(videoHash))) return;
  const leaf = path.slice(path.lastIndexOf("/") + 1);
  if (!leaf || (filename && /[\\/\r\n]/.test(filename))) return;
  // A changed route requires independent file evidence. A name alone cannot
  // move a generic /play endpoint to another host or a different member.
  // A measured decoder can prove a container the initial picker cannot.
  // Keep these renewals on the same host and delivery type with independent
  // name and size evidence. Never issue this identity for Continue Watching.
  const activeOnly = renewing && (proxy || !isWebReady(row));
  if (activeOnly && (!videoSize || !filename || leaf !== filename ||
      !/\.(?:mp4|m4v|webm|mov|mkv)$/i.test(filename))) return;
  const named = activeOnly || !!filename && /\.(?:mp4|m4v|webm|mov)$/i.test(filename);
  const stable = row.infoHash || videoHash || (named && (videoSize || /^torrentio\|[a-f0-9]{40}$/i.test(bingeGroup ?? "")));
  if (named && leaf !== filename && /\.(?:mp4|m4v|webm|mov)$/i.test(leaf) &&
      !/^(?:\d+|[a-f0-9]{16,64})\./i.test(leaf)) return;
  if (!stable && !/\.(?:mp4|m4v|webm|mov)$/i.test(leaf)) return;
  const route = activeOnly ? [link.origin, proxy ? "proxy" : path.startsWith("/api/v1/debrid/playback/") ? "playback" : "direct"] :
    stable ? null : link.origin + link.pathname;
  return canonicalJSONHashSync(JSON.stringify([base, route, row.infoHash?.toLowerCase(), row.fileIdx, filename,
    videoHash?.toLowerCase(), videoSize, bingeGroup, row.name, linkAvailability(row), resolutionOf(row),
    [...statedAudio(row)].sort()]), "continue-source-file-v1");
}

// Count against the original reply before a filter or a ranking choice hides a duplicate.
export function playedFile(groups: StreamGroup[], row: Stream, episode: Video | null, at = Date.now(), renewing = false): string | undefined {
  const owners = groups.filter(group => group.streams.includes(row));
  if (owners.length !== 1 || owners[0].incompleteIdentity) return;
  const { transportUrl, streams } = owners[0];
  const key = fileKey(transportUrl, row, episode, at, renewing);
  if (!key || groups.filter(group => group.transportUrl === transportUrl).length !== 1 ||
      groups.flatMap(group => group.streams).filter(other => other.url === row.url).length !== 1 ||
      streams.some(other => other !== row && fileKey(transportUrl, other, episode, at, renewing) === key)) return;
  return key;
}

export function preferredFile(groups: StreamGroup[], key: string, episode: Video | null, allowed: (row: Stream) => boolean, renewing = false) {
  key = key.split(":")[0];
  const now = Date.now();
  const matches = groups.flatMap(group => group.streams.filter(row => fileKey(group.transportUrl, row, episode, now, renewing) === key));
  const row = matches[0];
  return matches.length === 1 && allowed(row) && playedFile(groups, row, episode, now, renewing) === key ? row : undefined;
}

function canonicalAddress(address: string) {
  try {
    const url = new URL(address);
    url.searchParams.sort();
    return url.href;
  } catch { return; }
}

/** Retain only one mounted file in memory. A fresh listing may contain both the
 *  failed URL and its replacement. Inspect the whole reply before applying filters. */
export function directFileRecovery(input: {
  selected: Stream;
  episode: Video | null;
  groups: StreamGroup[];
  current: () => boolean;
  refresh: (base: string, signal: AbortSignal, current: () => boolean) => Promise<StreamGroup[]>;
  allowed: (groups: StreamGroup[], row: Stream) => boolean;
  accept: (row: Stream, url: string) => void;
}) {
  const { selected, groups, episode } = input;
  const owner = groups.find(group => group.streams.includes(selected));
  const resolution = resolutionOf(selected);
  if (!owner?.transportUrl || !selected.url || (!episode && !resolution)) return;
  const base = owner.transportUrl;
  const started = Date.now();
  const key = fileKey(base, selected, episode, started, true);
  if (!key) return;
  // A known provider's code is not a chapter label. A fresh code still
  // belongs to the same installation, origin and delivery route.
  const delivery = (row: Stream) => episode && row.url ? providerEpisodeFile(row, new URL(row.url), episode) : undefined;
  const original = delivery(selected);
  const sameDelivery = (row: Stream) => {
    const fresh = delivery(row);
    return (!original?.masked && !fresh?.masked) || original?.route === fresh?.route;
  };
  let mountedUrl = selected.url;
  const used = new Set([canonicalAddress(mountedUrl)]);
  const selection = JSON.stringify(selected);
  let replacement: { row: Stream; receipt: string } | undefined;
  let prior: { url: string; row: typeof replacement } | undefined;
  let requested = false, pending = false, unchanged = false;
  const current = () => input.current() && groups.includes(owner) && owner.transportUrl === base &&
    owner.streams.includes(selected) && JSON.stringify(selected) === selection &&
    (!replacement || JSON.stringify(replacement.row) === replacement.receipt);
  return {
    current,
    measuredOnly: key !== fileKey(base, selected, episode, started),
    expired: () => sourceExpired(new URL(mountedUrl), Date.now(), episode),
    // A transient connection loss can leave the installed file unchanged.
    // Spend this one return only on the exact address the listing confirmed.
    reopen(url: string) {
      if (!unchanged || pending || mountedUrl !== url || !current() || sourceExpired(new URL(url), Date.now(), episode)) return false;
      unchanged = false;
      return true;
    },
    // Only the player can confirm sustained playback on the most recent
    // address. An immediate second failure shares the first attempt's budget.
    rearm(url: string) {
      if (!pending && url === mountedUrl && current()) {
        unchanged = false;
        prior = undefined;
        requested = false;
      }
    },
    // The player may have held this reply while paused. A seek can make it
    // obsolete before it reaches the element. Keep the used signature spent.
    discard(url: string) {
      if (!prior || pending || mountedUrl !== url || !current()) return;
      mountedUrl = prior.url;
      replacement = prior.row;
      prior = undefined;
    },
    confirmed: (row: Stream) => replacement?.row === row && current() ? key : undefined,
    async next(floor: number, signal: AbortSignal, mounted: () => boolean) {
      const active = () => !signal.aborted && mounted() && current();
      if (requested || !active()) return null;
      requested = true;
      // Check uniqueness at the original press. The signed URL may since have expired.
      if (!(floor > 0) || !Number.isFinite(floor) || (resolution !== null && resolution < floor) ||
          playedFile(groups, selected, episode, started, true) !== key) return null;
      let reply: StreamGroup[];
      pending = true;
      try { reply = await input.refresh(base, signal, active); }
      finally { pending = false; }
      if (!active() || reply.length !== 1 || reply[0].transportUrl !== base) return null;
      const fresh = [{ ...reply[0], streams: reply[0].streams.filter(row => row.url &&
        !used.has(canonicalAddress(row.url))) }];
      const row = preferredFile(fresh, key, episode, candidate => sameDelivery(candidate) && input.allowed(fresh, candidate), true);
      if (!active()) return null;
      if (!row?.url) {
        unchanged = !!preferredFile(reply, key, episode, candidate => candidate.url === mountedUrl && input.allowed(reply, candidate), true);
        return null;
      }
      // A re-ordered signature must not disguise an address already attributed to a different file.
      const target = canonicalAddress(row.url);
      if (!target || [...groups, ...reply].some(group => group.streams.some(other =>
          other !== row && other.url && canonicalAddress(other.url) === target))) return null;
      prior = { url: mountedUrl, row: replacement };
      replacement = { row, receipt: JSON.stringify(row) };
      mountedUrl = row.url;
      used.add(target);
      input.accept(row, row.url);
      return row.url;
    },
  };
}
