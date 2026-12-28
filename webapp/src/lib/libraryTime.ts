import type { ViewerHistory } from "./nativeSyncProjection";
import type { CWEntry } from "./store";
import type { MetaItem } from "./types";

/** Only accept whole, explicitly labelled movie lengths. A bare number or clock has ambiguous units. */
export function movieMinutes(item: MetaItem): number | null {
  return item.type === "movie" && !item.behaviorHints?.isLive ? labelledMinutes(item.runtime) : null;
}

export function labelledMinutes(value: unknown): number | null {
  if (typeof value !== "string" || value.length > 48) return null;
  const text = value.trim();
  const minutes = /^(\d{1,5})\s*m(?:in(?:ute)?s?)?$/i.exec(text);
  if (minutes) return Number(minutes[1]) || null;
  const hours = /^(\d{1,3})\s*h(?:r|our)?s?(?:\s*(\d{1,2})\s*m(?:in(?:ute)?s?)?)?$/i.exec(text);
  if (!hours || Number(hours[2] ?? 0) >= 60) return null;
  return Number(hours[1]) * 60 + Number(hours[2] ?? 0) || null;
}

export type LibraryTiming = (item: MetaItem) => { minutes: number; label: string } | null;

/** Use the viewer's already reconciled Continue Watching winners. Never carry a position from
 *  another cut, an episode alias, a similarly named title or an imported history file. */
export function libraryTiming(progress: readonly CWEntry[], native: ViewerHistory | null): LibraryTiming {
  const movies = new Map<string, CWEntry>(), episodes = new Map<string, CWEntry>();
  // The visible rail can retain conflicting provider metadata. Require the checked
  // history record for the exact native winner before borrowing its playback time.
  const pending = new Map<string, CWEntry>();
  function admit(row: CWEntry) {
    if (row.type === "movie" && row.id === row.resumeId) movies.set(row.id, row);
    if (row.type === "series" && row.resumeId.startsWith(row.id + ":")) episodes.set(row.id, row);
  }
  for (const row of progress) {
    if (row.nativeAccepted && native) pending.set(row.resumeId, row);
    else admit(row);
  }
  const replays = new Map<string, number>();
  if (native) {
    for (const row of native.entries) {
      const winner = pending.get(row.videoId);
      if (winner && !row.watched && row.metaId === winner.id && row.type === winner.type &&
          row.at * 1000 === winner.updatedAt && row.durationMs === Math.round(winner.duration * 1000) &&
          row.offsetMs === Math.round(winner.position * 1000)) admit(winner);
      if (!row.watched || row.type !== "movie" || row.metaId !== row.videoId || !(row.durationMs > 0)) continue;
      const removed = native.retired.get(native.canonical?.(row.metaId) ?? row.metaId) ?? 0;
      if (row.at > removed) replays.set(row.metaId, row.durationMs);
    }
  }
  return item => {
    if (item.behaviorHints?.isLive || (item.type !== "movie" && item.type !== "series")) return null;
    const film = item.type === "movie";
    const row = (film ? movies : episodes).get(item.id);
    const full = film ? replays.get(item.id) ?? (movieMinutes(item) ?? 0) * 60_000 : 0;
    if (row && Number.isFinite(row.position) && row.position > 0 && Number.isFinite(row.duration) && row.duration >= 0) {
      // Continue Watching exposes seconds on every platform. Restore millisecond precision
      // before subtracting so a fractional offset can't move an exact fit over the limit.
      const duration = row.duration ? Math.round(row.duration * 1000) : full;
      const left = duration - Math.round(row.position * 1000);
      if (Number.isSafeInteger(duration) && left > 0) {
        const minutes = Math.ceil(left / 60_000);
        if (film) return { minutes, label: minutes + " min left" };
        const episode = /^(\d{1,4})(?::(\d{1,4}))?$/.exec(row.resumeId.slice(item.id.length + 1));
        if (!episode) return null;
        const code = episode[2] ? "S" + episode[1] + "E" + episode[2] : "Ep " + episode[1];
        return { minutes, label: code + " · " + minutes + " min left" };
      }
    }
    const minutes = Math.ceil(full / 60_000);
    return minutes > 0 ? { minutes, label: minutes + " min" } : null;
  };
}
