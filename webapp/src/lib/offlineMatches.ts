import { knownAiredEpisodes } from "./continueView";
import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { videoTitle, type OfflineItem } from "./offlineInventory";
import { isSchedule } from "./series";
import { browserLibraryItems, libraryText, nativeWatchlistItems, savedPosterItems } from "./store";
import { sessionOwner } from "./vault";
import { historyId } from "./watchHistoryFile";

type Choice = { key: string; name: string };
export type OfflineTitle = Choice & { episodes?: Choice[] };

/** Only use this viewer's visible saved titles. Persist an opaque reference to
 * the exact metadata, never the catalogue ID, its label or an episode list.
 * A filename, even an exact title match, is not evidence of identity. */
export function offlineTitles(items: readonly OfflineItem[] = []): OfflineTitle[] {
  const entries = new Map<string, OfflineTitle | null>();
  const enrolled = new Set(items.flatMap(item => item.removed || !item.match ? [] : [item.match.current, item.match.undo]));
  const verified = [...savedPosterItems(sessionOwner().session?.account.id), ...nativeWatchlistItems()];
  // Older browser lists can contain saves from several accounts. They only
  // corroborate an existing exact match (including its single undo target).
  const rows = enrolled.size ? [...verified, ...browserLibraryItems()] : verified;
  for (const [index, row] of rows.entries()) {
    const { id, type, name } = row;
    if ((type !== "movie" && type !== "series") || !historyId(id) || isSchedule(row) ||
        !libraryText(name) || name === id || videoTitle(name, "movie") !== name) continue;
    const identity = type + "/" + id;
    const year = typeof row.releaseInfo === "string" && /^\d{4}\b/.exec(row.releaseInfo)?.[0];
    const display = name + (year ? " (" + year + ")" : "") + (type === "movie" ? " · Movie" : " · Series");
    if (entries.has(identity)) {
      if (index < verified.length && entries.get(identity)?.name !== display) entries.set(identity, null);
      continue;
    }
    const key = canonicalJSONHashSync([type, id, display], "offline-title-v1");
    const title: OfflineTitle = { key, name: display };
    if (type === "series") title.episodes = knownAiredEpisodes(row).map(unit => {
      const [part, episode] = unit.id.slice(id.length + 1).split(":");
      return { key: canonicalJSONHashSync([key, unit.id, unit.at], "offline-episode-v1"),
        name: episode ? "S" + part + " E" + episode : "S1 E" + part };
    });
    if (index >= verified.length) {
      if (title.episodes) title.episodes = title.episodes.filter(row => enrolled.has(row.key));
      if (!title.episodes?.length && !enrolled.has(key)) continue;
    }
    entries.set(identity, title);
  }
  const titles = [...entries.values()].filter((row): row is OfflineTitle => !!row)
    .sort((a, b) => a.name.localeCompare(b.name) || a.key.localeCompare(b.key));
  let edition = 0;
  for (const [i, title] of titles.entries()) {
    if (title.name === titles[i + 1]?.name || edition) {
      const more = title.name === titles[i + 1]?.name;
      title.name += " · Edition " + (++edition);
      if (!more) edition = 0;
    }
  }
  return titles;
}

export function matchLabels(titles: OfflineTitle[]) {
  const labels = new Map<string, string>();
  for (const title of titles) {
    if (!title.episodes) labels.set(title.key, title.name);
    else for (const episode of title.episodes) labels.set(episode.key, title.name + " · " + episode.name);
  }
  return labels;
}
