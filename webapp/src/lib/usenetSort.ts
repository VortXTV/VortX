import { isSchedule } from "./series";
import type { SourceRow } from "./sourcePaging";
import { linkAvailability, sizeForSort, sourceExpired } from "./streamRanking";
import type { Stream } from "./types";
import { isUsenetDirect, type ReleaseSnapshot } from "./usenetReleaseMemory";

export const usenetOrders = [
  { id: "original", title: "Original" }, { id: "largest", title: "Largest" },
  { id: "smallest", title: "Smallest" }, { id: "availability", title: "Availability" },
  { id: "status", title: "Status" },
] as const;
export type UsenetOrder = typeof usenetOrders[number]["id"];

// Only the direct links the add-on already returned. Never resolve an NZB or inspect a media file.
function directLink(row: Stream): URL | undefined {
  if (!isUsenetDirect(row) || row.ytId || row.externalUrl || "nzbUrl" in row || "nzbUrls" in row ||
      isSchedule(row as Parameters<typeof isSchedule>[0])) return;
  try {
    const url = new URL(row.url!);
    if (!url.username && !url.password && !/\.(?:nzb|torrent)(?:$|\/)/i.test(decodeURIComponent(url.pathname))) return url;
  } catch { /* A malformed address cannot establish a direct link. */ }
}

export function hasUsenetLinks(rows: readonly SourceRow[]): boolean {
  return rows.some(row => directLink(row.stream));
}

/** Reorder only Usenet slots within the viewer's chosen section. Every row retains
 *  its original installation, stream index and click-time checks. */
export function orderUsenetRows(rows: SourceRow[], order: UsenetOrder, memory: ReleaseSnapshot,
  protectedSource: (stream: Stream) => boolean): SourceRow[] {
  if (order === "original") return rows;
  const now = Date.now();
  const slots: number[] = [];
  const news: { row: SourceRow; key: number; position: number }[] = [];
  for (const [position, row] of rows.entries()) {
    const stream = row.stream, url = directLink(stream);
    if (!url) continue;
    let key: number;
    if (order === "largest" || order === "smallest") {
      const bytes = stream.behaviorHints?.videoSize;
      const size = sizeForSort(stream) ||
        (bytes && Number.isSafeInteger(bytes) && bytes > 0 && bytes <= 10_000_000_000_000 ? bytes / 1024 ** 3 : 0);
      key = !size ? Infinity : order === "largest" ? -size : size;
    } else {
      const status = memory.verdict(stream);
      const refused = protectedSource(stream) || sourceExpired(url, now) || status === "dead";
      // An instant marker is a provider report only. Playback history is separate.
      const first = order === "availability" ? linkAvailability(stream) === "Instant per add-on" : status === "played";
      key = refused ? 2 : first ? 0 : 1;
    }
    slots.push(position);
    news.push({ row, key, position });
  }
  if (news.length < 2) return rows;
  const result = rows.slice();
  news.sort((a, b) => a.key - b.key || a.position - b.position);
  slots.forEach((slot, i) => { result[slot] = news[i].row; });
  return result;
}
