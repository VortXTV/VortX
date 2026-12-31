import type { StreamGroup } from "./addon";
import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { fileNamespace } from "./bingePick";
import { directPath } from "./sourceShortlist";
import { cwSource } from "./store";
import { isWebReady, linkAvailability, matchesFileQuery, providerEpisodeFile, releaseClassScore, resolutionOf, sourceExpired, statedAudio } from "./streamRanking";
import type { Stream, Video } from "./types";

// Compare freshly returned rows. Neither a configured add-on address nor a signed
// playback URL is a reusable credential in Continue Watching.
export { cwSource };

const providerKey = (base: string) => canonicalJSONHashSync(base, "continue-source-installation-v1");

// An optional installation digest lets a restart put the provider in the first
// batch. It only affects scheduling. The original file proof is still required.
export function rememberProvider(file: string, base: string, release?: string): string {
  return file + ":" + providerKey(base) + (release ? ":" + release : "");
}

export function resumeProvider(key: string) {
  const provider = key.split(":")[1];
  return provider ? (base: string) => providerKey(base) === provider : undefined;
}

// Only a known, explicitly indexed resolver member can renew. An
// arbitrary redirect path or another service cannot stand in for it.
function resolverRoute(path: string, videoHash?: string) {
  const route = /^(\/resolve\/(?:torbox|realdebrid|alldebrid|premiumize|debridlink)\/[\w.=-]+\/)([a-f0-9]{40})(\/(?:null|\d{1,10})\/\d{1,10}\/)[^/]+$/i.exec(path);
  if (!route || /^0+$/.test(route[2])) return;
  // Only a separately verified video hash plus the file key's exact name
  // and size may bridge a pack change. Both member selectors must agree.
  return route[1] + (videoHash ? "file-" + videoHash.toLowerCase() : route[2].toLowerCase()) + route[3];
}

function fileKey(base: string, row: Stream, episode: Video | null, at = Date.now(), renewing: boolean | "mounted" | "reopen" = false): string | undefined {
  if (row.infoHash !== undefined && (typeof row.infoHash !== "string" || /^0+$/.test(row.infoHash))) return;
  const path = directPath(row, episode);
  if (!path || !row.url?.startsWith("https://") || row.url.includes("#") || /[\\\p{Cc}]/u.test(path)) return;
  const link = new URL(row.url);
  // An expired signature is no longer a second way to open this file.
  if (!matchesFileQuery(link, episode, "signed") || sourceExpired(link, at, episode)) return;
  if (/%(?:25|2f|5c|23|3f)/i.test(link.pathname) || /(?:^|\/)redirect(?:[./]|$)/i.test(path)) return;
  const proxy = /(?:^|\/)proxy(?:[./]|$)/i.test(path);
  if (proxy && ((!renewing && !isWebReady(row)) || !/^\/api\/v1\/proxy\/[eu]\.[\w=-]+\.[\w=-]+\/[^/]+$/.test(path))) return;
  const { filename, videoHash, videoSize, bingeGroup } = row.behaviorHints ?? {};
  if (videoSize !== undefined && (!Number.isSafeInteger(videoSize) || videoSize <= 0)) return;
  if (videoHash !== undefined && (typeof videoHash !== "string" || !/^(?!0+$)[a-f0-9]{16}$/i.test(videoHash))) return;
  const resolver = /(?:^|\/)resolve(?:[./]|$)/i.test(path);
  const member = resolver ? resolverRoute(path, videoHash) : undefined;
  if (resolver && (!renewing || !member || !videoSize || path.slice(path.lastIndexOf("/") + 1) !== filename ||
      link.pathname.slice(0, link.pathname.lastIndexOf("/")) !== path.slice(0, path.lastIndexOf("/")))) return;
  const leaf = path.slice(path.lastIndexOf("/") + 1);
  if (!leaf || (filename && /[\\/\r\n]/.test(filename))) return;
  // A changed route requires independent file evidence. A name alone cannot
  // move a generic /play endpoint to another host or a different member.
  // A measured decoder can prove a container the initial picker cannot.
  // A proxy stays on the same host and route, with a verified file name and
  // size. A measured-only container or resolver cannot seed Continue Watching.
  // "reopen" compares named files on the original host and delivery route.
  // It can only authorise another read of the exact address already playing.
  const bound = proxy || (renewing && (renewing === "reopen" || resolver || !isWebReady(row)));
  const mountedOnly = bound && (renewing === "mounted" || renewing === "reopen");
  if (bound && ((!videoSize && !mountedOnly) || !filename || leaf !== filename ||
      !/\.(?:mp4|m4v|webm|mov|mkv)$/i.test(filename))) return;
  const named = bound || !!filename && /\.(?:mp4|m4v|webm|mov)$/i.test(filename);
  const stable = row.infoHash || videoHash || (named && (videoSize || /^torrentio\|[a-f0-9]{40}$/i.test(bingeGroup ?? "")));
  if (named && leaf !== filename && /\.(?:mp4|m4v|webm|mov)$/i.test(leaf) &&
      !/^(?:\d+|[a-f0-9]{16,64})\./i.test(leaf)) return;
  if (!stable && !mountedOnly && !/\.(?:mp4|m4v|webm|mov)$/i.test(leaf)) return;
  const route = bound ? [link.origin, proxy ? "proxy" : member ? member :
    path.startsWith("/api/v1/debrid/playback/") ? "playback" : "direct"] :
    stable ? null : link.origin + link.pathname;
  return canonicalJSONHashSync(JSON.stringify([base, route, row.infoHash?.toLowerCase(), row.fileIdx, filename,
    videoHash?.toLowerCase(), videoSize, bingeGroup, row.name, linkAvailability(row), resolutionOf(row),
    [...statedAudio(row)].sort()]), "continue-source-file-v1");
}

// Resume may prefer a matching mirror, never use it to renew a playing
// file. The digest already binds the group, height, size, name and audio.
function namedMirror(row: Stream, episode: Video | null): boolean {
  const { filename, videoSize, bingeGroup } = row.behaviorHints ?? {};
  return !!videoSize && typeof bingeGroup === "string" && !!bingeGroup.trim() && !!filename && !!resolutionOf(row) &&
    !!releaseClassScore({ name: filename }) && !!directPath(row, episode)?.endsWith("/" + filename);
}

// Count against the original reply before a filter or a ranking choice hides a duplicate.
export function playedFile(groups: StreamGroup[], row: Stream, episode: Video | null, at = Date.now(), renewing = false): string | undefined {
  const owners = groups.filter(group => group.streams.includes(row));
  if (owners.length !== 1 || owners[0].incompleteIdentity) return;
  const { transportUrl, streams } = owners[0];
  const key = fileKey(transportUrl, row, episode, at, renewing);
  if (!key || groups.filter(group => group.transportUrl === transportUrl).length !== 1 ||
      groups.flatMap(group => group.streams).filter(other => other.url === row.url).length !== 1 ||
      streams.some(other => other !== row && fileKey(transportUrl, other, episode, at, renewing) === key &&
        (renewing || !namedMirror(row, episode)))) return;
  return key;
}

export function preferredFile(groups: StreamGroup[], key: string, episode: Video | null, allowed: (row: Stream) => boolean, renewing = false) {
  key = key.split(":")[0];
  const now = Date.now();
  const matches = groups.flatMap(group => group.streams.filter(row => fileKey(group.transportUrl, row, episode, now, renewing) === key));
  if (matches.length > 1 && (renewing || !matches.every(row => namedMirror(row, episode)))) return;
  const row = matches.find(allowed);
  return row && playedFile(groups, row, episode, now, renewing) === key ? row : undefined;
}

/** A retry may change the address, never the named edition. Compare
 *  versions only within a credited release. Without a group or credit
 *  require the same complete leaf, quality, codec and reported size. */
export function directRelease(row: Stream, episode: Video | null, title: string, year?: string) {
  const path = directPath(row, episode);
  const file = row.behaviorHints?.filename;
  if (!path || typeof file !== "string" || !file || !path.endsWith("/" + file) || row.infoHash || row.fileIdx !== undefined ||
      !fileKey("", row, episode, Date.now(), "mounted") || releaseClassScore({ name: file }) <= 0 ||
      !resolutionOf({ name: file }) || !/\.(?:mp4|m4v|webm|mov|mkv)$/i.test(file)) return;
  const credit = /-(?!(?:dl|rip|ray|hdr|sdr|uhd|avc|hevc|av1|atmos|aac|[hx]26[45])\.)[a-z0-9][a-z0-9_]{1,39}\.[a-z0-9]+$/i.test(file);
  const words = (text: string) => text.normalize("NFKD").replace(/[\u0300-\u036f'\u2019]/g, "").replace(/&/g, " and ")
    .toLowerCase().replace(/[^\p{L}\p{N}]+/gu, " ").trim();
  const name = words(title), leaf = words(file);
  if (!name || !leaf.startsWith(name + " ")) return;
  // Read a year only after the complete title (including e.g. Space: 1999).
  const catalogue = typeof year === "string" && year.match(/(?:19|20)\d\d/)?.[0];
  const rest = leaf.slice(name.length + 1);
  const dated = /^(?:19|20)\d\d(?= )/.exec(rest)?.[0];
  if (dated && catalogue && dated !== catalogue) return;
  const marker = dated ? rest.slice(5) : rest;
  if (episode) {
    const number = /^s(\d+)e(\d+)\b/.exec(marker);
    if (!number || +number[1] !== episode.season || +number[2] !== episode.episode) return;
  } else if (!dated) return;
  const headings = new Set([name, leaf]);
  if (dated) headings.add(name + " " + dated);
  if (episode) headings.add(name + " " + rest.split(" ", dated ? 2 : 1).join(" "));
  let unusual = false;
  for (const field of [row.title, row.description]) {
    if (field != null && typeof field !== "string") return;
    for (const text of field?.split(/[\r\n]/) ?? []) {
      const line = text.replace(file, " ");
      const said = words(line);
      if (!said || headings.has(said) || said === words(row.name ?? "")) continue;
      // A provider can add size, quality, source and audio lines to an exact
      // named file. A second member, transport or edition is not decoration.
      if (/\.(?:mp4|m4v|webm|mov|mkv|avi)\b|\b(?:p2p|torrent|magnet|uncached|download|commentary)\b/i.test(line) ||
          /\[(?:rd|ad|pm|tb|dl|oc|ed|st|db|pp|putio)[+⚡]?\]/i.test(line) ||
          /\b(?:teasers?|featurettes?|making of|behind the scenes|deleted scenes?|interviews?|(?:audio descriptions?|descriptive audio) only)\b/.test(said)) return;
      const suffix = (" " + said + " ").split(" " + name + " ")[1]?.trim();
      const claim = /^(?:19|20)\d\d\b/.exec(suffix ?? "")?.[0];
      if (/^(?:\d{1,2}|[ivx]{1,5})(?: (?:19|20)\d\d)?$/.test(suffix ?? "") ||
          (claim && (dated || catalogue) && claim !== (dated || catalogue)) ||
          /^(?:uk|us|usa|au|ca|nz|in|jp|kr|fr|de|es|br|it)\b/.test(suffix ?? "")) return;
      if (suffix === undefined && !/^(?:audio|size|quality|source)\s*[:=]/i.test(line.trim()) &&
          /^.*\p{L}.* (?:19|20)\d\d\b/u.test(said)) unusual = true;
    }
  }
  const link = new URL(row.url!);
  const route = path.startsWith("/api/v1/proxy/") ? "proxy" : path.startsWith("/api/v1/debrid/playback/") ? "playback" :
    resolverRoute(path) ?? "direct";
  // An opaque routing component is not a title. Any explicit film heading
  // naming a second year or media file is contradictory evidence.
  if (!episode) for (const folder of path.split("/").slice(0, -1)) {
    if (/(?:^|\W)(?:19|20)\d\d(?:\W|$)|\.(?:mp4|m4v|webm|mov|mkv)$/i.test(folder) && !headings.has(words(folder))) return;
  }
  const group = row.behaviorHints?.bingeGroup;
  if (group !== undefined && typeof group !== "string") return;
  const exact = !group?.trim() || !credit;
  if (exact && (!row.behaviorHints?.videoSize || !/(?:^|[ ._-])(?:[hx]\.?26[45]|hevc|avc|av1)\b/i.test(file))) return;
  const release = exact ? file : file.replace(/([._])v\d+(?=[._](?:[hx]\.?26[45]|hevc|av1)\b)/i, "$1v").toLowerCase();
  const key = JSON.stringify([link.origin, route, (group && fileNamespace(group)) ?? group, release,
    exact ? row.behaviorHints?.videoSize : null, row.name, linkAvailability(row)]);
  return { key, languages: statedAudio(row, true), unusual };
}

// This is only a local preference, never a credential or evidence for a
// running player. Keep the installation, named edition and stated audio
// together if a later listing changes size or rotates its per-file group.
export function resumeRelease(base: string, row: Stream, episode: Video | null, title: string, year?: string) {
  const release = directRelease(row, episode, title, year);
  if (release && !release.unusual && release.languages.size) {
    return canonicalJSONHashSync([base, release.key, row.behaviorHints?.filename, [...release.languages].sort()], "continue-source-release-v1");
  }
}

export function canonicalAddress(address: string) {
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
  const mountedKey = key ?? fileKey(base, selected, episode, started, "mounted");
  if (!mountedKey) return;
  // A confirmed web file can move across CDN hosts on the same delivery
  // route. The file key above and the unique reply still have to agree.
  const delivery = (row: Stream) => episode && row.url ? providerEpisodeFile(row, new URL(row.url), episode, true) : undefined;
  const original = delivery(selected);
  const sameDelivery = (row: Stream) => {
    const fresh = delivery(row);
    if (original?.webKind && fresh?.webKind && original.webKind !== fresh.webKind) return false;
    return (!original?.masked && !fresh?.masked) || (original?.movable && fresh?.movable) || original?.route === fresh?.route;
  };
  let mountedUrl = selected.url;
  const used = new Set([canonicalAddress(mountedUrl)]);
  const selection = JSON.stringify(selected);
  let replacement: { row: Stream; receipt: string } | undefined;
  let prior: { url: string; row: typeof replacement } | undefined;
  let requested = false, pending = false, unchanged = false, unavailable = false, retainedOnly = false;
  // Identical repeats cannot authorise a replacement. Every declaration of
  // the mounted address must still agree before it can be reopened in place.
  const listed = (group: StreamGroup, url: string, at: number) => {
    const copies = group.streams.filter(row => row.url === url);
    return !group.incompleteIdentity && !!copies.length && copies.every(row =>
      fileKey(base, row, episode, at, "mounted") === mountedKey && input.allowed([group], row));
  };
  const current = () => input.current() && groups.includes(owner) && owner.transportUrl === base &&
    owner.streams.includes(selected) && JSON.stringify(selected) === selection &&
    (!replacement || JSON.stringify(replacement.row) === replacement.receipt);
  return {
    current,
    measuredOnly: !key || key !== fileKey(base, selected, episode, started),
    unavailable: () => unavailable,
    retryNow: () => unchanged,
    expired: () => sourceExpired(new URL(mountedUrl), Date.now(), episode),
    // An unanswered first read may retry its exact listed address. This
    // permits neither a new signature nor a return to a retired selection.
    opening(url: string) {
      const address = canonicalAddress(url);
      return !requested && !pending && selected.url === url && mountedUrl === url && current() &&
        !groups.some(group => (group !== owner && group.transportUrl === base) || group.streams.some(row =>
          row.url && (group !== owner || row.url !== url) && canonicalAddress(row.url) === address)) &&
        listed(owner, url, Date.now());
    },
    // A transient connection loss can leave the installed file unchanged.
    // An unreachable provider gives no new file identity or permission to switch.
    reopen(url: string) {
      if ((!unchanged && !unavailable && !retainedOnly) || pending || mountedUrl !== url || !current() || sourceExpired(new URL(url), Date.now(), episode)) return false;
      unchanged = unavailable = retainedOnly = false;
      return true;
    },
    // Only the player can confirm sustained playback on the most recent
    // address. An immediate second failure shares the first attempt's budget.
    rearm(url: string) {
      if (!pending && url === mountedUrl && current()) {
        unchanged = unavailable = retainedOnly = false;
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
      if (!(floor > 0) || !Number.isFinite(floor) || (resolution !== null && resolution < floor)) return null;
      const renewable = key && playedFile(groups, selected, episode, started, true) === key;
      if (!renewable && (groups.some(group => group !== owner && (group.transportUrl === base ||
          group.streams.some(other => other.url === selected.url))) || !listed(owner, selected.url!, started))) return null;
      let reply: StreamGroup[];
      pending = true;
      try { reply = await input.refresh(base, signal, active); }
      finally { pending = false; }
      if (!active() || reply.length !== 1 || reply[0].transportUrl !== base || reply[0].incompleteIdentity) return null;
      const { streams, issue } = reply[0];
      if (!streams.length || issue) {
        // Only transport failures from fetchStreams qualify. A successful empty
        // listing, denial, cancellation or malformed reply is not an outage.
        unavailable = !streams.length && (issue === "Could not reach this add-on" ||
          issue === "Request timed out" || /^HTTP (?:408|5\d\d)$/.test(issue ?? ""));
        return null;
      }
      const fresh = [{ ...reply[0], streams: reply[0].streams.filter(row => row.url &&
        !used.has(canonicalAddress(row.url))) }];
      const row = renewable ? preferredFile(fresh, key, episode,
        candidate => sameDelivery(candidate) && input.allowed(fresh, candidate), true) : undefined;
      if (!active()) return null;
      if (!row?.url) {
        const now = Date.now();
        unchanged = listed(reply[0], mountedUrl, now);
        // A missing size or a repeated original row can make a rotated URL
        // ineligible. Never mount it. If the same named member is still
        // listed, permit a delayed read of the actual, unexpired original.
        const originalAddress = canonicalAddress(mountedUrl);
        if (!unchanged && originalAddress && (!renewable || !selected.behaviorHints?.videoSize) && mountedUrl === selected.url &&
            !streams.some(row => row.url && canonicalAddress(row.url) === originalAddress)) {
          const witness = fileKey(base, selected, episode, now, "reopen");
          const matches = (row: Stream) => fileKey(base, row, episode, now, "reopen") === witness &&
            sameDelivery(row) && input.allowed(reply, row);
          const copy = witness ? streams.find(matches) : undefined;
          if (copy?.url) {
            const address = canonicalAddress(copy.url);
            retainedOnly = !!address && streams.every(row => !row.url || canonicalAddress(row.url) !== address || matches(row));
          }
        }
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
