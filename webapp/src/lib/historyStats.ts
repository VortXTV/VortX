import type { HistoryEntry } from "./watchHistoryFile";

type HistorySnapshot = {
  entries: HistoryEntry[];
  skipped: number;
  canonical?: (id: string) => string;
};

export function episodeCoordinates(address: string) {
  return address.replace(/(^|:)0+(?=\d)/g, "$1");
}

/** The archive already selected one valid record per canonical unit. Index
 * references to those rows only. A mark, a playhead and a runtime cannot tell
 * us how many sessions took place or how long someone actually watched. */
export function historyStats({ entries, skipped, canonical }: HistorySnapshot) {
  const days = new Map<string, HistoryEntry[]>(), groups = new Map<string, HistoryEntry[]>();
  const periods = new Map<string, number>();
  const key = (row: HistoryEntry) => canonical?.(row.metaId) ?? row.metaId;
  const dayMarks = new Map<string, number>();
  let marks = 0, episodes = 0;
  const add = (groups: Map<string, HistoryEntry[]>, id: string, row: HistoryEntry) => {
    const group = groups.get(id);
    if (group) group.push(row);
    else groups.set(id, [row]);
  };
  // ISO dates are whole seconds in UTC. Avoid parsing or formatting dates per
  // item, including when a large received log is opened on a TV.
  for (const row of entries.slice().sort((a, b) => a.watchedAt === b.watchedAt ? 0 : a.watchedAt > b.watchedAt ? -1 : 1)) {
    const day = row.watchedAt.slice(0, 10);
    add(days, day, row);
    add(groups, key(row), row);
    if (row.watched) { marks++; dayMarks.set(day, (dayMarks.get(day) ?? 0) + 1); }
  }
  // Portable records keep their exact IDs. Zero padding and aliases do not
  // create another episode or imply any of the preceding episodes were seen.
  for (const rows of groups.values()) {
    if (rows[0].type !== "series") continue;
    const addresses = new Set<string>();
    for (const row of rows) {
      if (row.videoId === row.metaId) continue;
      addresses.add(episodeCoordinates(row.videoId.slice(row.metaId.length + 1)));
    }
    episodes += addresses.size;
  }
  for (const [day, rows] of days) {
    for (const period of [day.slice(0, 4), day.slice(0, 7)]) {
      periods.set(period, (periods.get(period) ?? 0) + rows.length);
    }
  }
  return {
    records: entries.length, marks, episodes, days, dayMarks, periods, skipped,
    titles: [...groups.values()], titleFor: (row: HistoryEntry) => groups.get(key(row))!,
  };
}

export function episodeLabel(row: HistoryEntry): string {
  if (row.type === "movie") return "Movie";
  if (row.videoId === row.metaId) return "Series";
  // The parent can itself contain numbers and colons. Absolute episode
  // numbers carry no season. Keep the address exact, including specials.
  const [first, second] = row.videoId.slice(row.metaId.length + 1).split(":");
  return second === undefined ? "Episode " + first : "Season " + first + " · Episode " + second;
}

export function searchText(value: string): string {
  return value.normalize("NFD").replace(/[\u0300-\u036f]/g, "").toLocaleLowerCase().trim();
}

/** Parse an address once per query. S1E1 must not select S1E10 or S10E1. */
export function episodeFilter(term: string) {
  const address = /^(?:s(?:eason)?\s*(\d+)\s*)?(?:e(?:pisode)?\s*(\d+))?$/.exec(term);
  if (!address) return (row: HistoryEntry) => row.watchedAt.slice(0, 10).includes(term) || searchText(episodeLabel(row)).includes(term);
  const digits = (value: string) => value.replace(/^0+(?=\d)/, "");
  const season = address[1] && digits(address[1]), episode = address[2] && digits(address[2]);
  return (row: HistoryEntry) => {
    if (row.type !== "series" || row.videoId === row.metaId) return false;
    const [first, second] = row.videoId.slice(row.metaId.length + 1).split(":");
    return (!season || (second !== undefined && digits(first) === season)) && (!episode || digits(second ?? first) === episode);
  };
}
