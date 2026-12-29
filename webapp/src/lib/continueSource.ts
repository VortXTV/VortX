import type { StreamGroup } from "./addon";
import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { directPath } from "./sourceShortlist";
import { cwSource } from "./store";
import { linkAvailability, resolutionOf, sourceExpired, statedAudio } from "./streamRanking";
import type { Stream } from "./types";

// Compare freshly returned rows. Neither a configured add-on address nor a signed
// playback URL is a reusable credential in Continue Watching.
export { cwSource };

function fileKey(base: string, row: Stream): string | undefined {
  if (row.infoHash !== undefined && (typeof row.infoHash !== "string" || /^0+$/.test(row.infoHash))) return;
  const path = directPath(row);
  if (!path || !row.url?.startsWith("https://") || row.url.includes("#") || /[\\\p{Cc}]/u.test(path)) return;
  const link = new URL(row.url);
  // An expired signature is no longer a second way to open this file.
  if (sourceExpired(link)) return;
  if (/%(?:25|2f|5c|23|3f)/i.test(link.pathname) || /(?:^|\/)(?:redirect|resolve|proxy)(?:[./]|$)/i.test(path)) return;
  const seen = new Set<string>();
  for (const [key, value] of link.searchParams) {
    const expiry = /^(?:e|expires?|exp|expiry)$/i.test(key);
    const field = expiry ? "expiry" : key.toLowerCase();
    if (seen.has(field) || (expiry ? !/^[1-9](?:\d{9}|\d{12})$/.test(value)
      : !/^(?:sig|signature|token)$/i.test(key) || !/^[a-z0-9_-]{1,2048}={0,2}$/i.test(value))) return;
    seen.add(field);
  }
  const { filename, videoHash, videoSize, bingeGroup } = row.behaviorHints ?? {};
  if (videoSize !== undefined && (!Number.isSafeInteger(videoSize) || videoSize <= 0)) return;
  if (videoHash !== undefined && (typeof videoHash !== "string" || !/^(?!0+$)[a-f0-9]{16}$/i.test(videoHash))) return;
  const leaf = path.slice(path.lastIndexOf("/") + 1);
  if (!leaf || (filename && /[\\/\r\n]/.test(filename))) return;
  // A changed route requires independent file evidence. A name alone cannot
  // move a generic /play endpoint to another host or a different member.
  const named = !!filename && /\.(?:mp4|m4v|webm|mov)$/i.test(filename);
  const stable = row.infoHash || videoHash || (named && (videoSize || /^torrentio\|[a-f0-9]{40}$/i.test(bingeGroup ?? "")));
  if (named && leaf !== filename && /\.(?:mp4|m4v|webm|mov)$/i.test(leaf) &&
      !/^(?:\d+|[a-f0-9]{16,64})\./i.test(leaf)) return;
  if (!stable && !/\.(?:mp4|m4v|webm|mov)$/i.test(leaf)) return;
  const route = stable ? null : link.origin + link.pathname;
  return canonicalJSONHashSync(JSON.stringify([base, route, row.infoHash?.toLowerCase(), row.fileIdx, filename,
    videoHash?.toLowerCase(), videoSize, bingeGroup, row.name, linkAvailability(row), resolutionOf(row),
    [...statedAudio(row)].sort()]), "continue-source-file-v1");
}

// Count against the original reply before a filter or a ranking choice hides a duplicate.
export function playedFile(groups: StreamGroup[], row: Stream): string | undefined {
  const owners = groups.filter(group => group.streams.includes(row));
  if (owners.length !== 1 || owners[0].incompleteIdentity) return;
  const { transportUrl, streams } = owners[0];
  const key = fileKey(transportUrl, row);
  if (!key || groups.filter(group => group.transportUrl === transportUrl).length !== 1 ||
      groups.flatMap(group => group.streams).filter(other => other.url === row.url).length !== 1 ||
      streams.some(other => other !== row && fileKey(transportUrl, other) === key)) return;
  return key;
}

export function preferredFile(groups: StreamGroup[], key: string, allowed: (row: Stream) => boolean) {
  const matches = groups.flatMap(group => group.streams.filter(row => fileKey(group.transportUrl, row) === key));
  const row = matches[0];
  return matches.length === 1 && allowed(row) && playedFile(groups, row) === key ? row : undefined;
}
