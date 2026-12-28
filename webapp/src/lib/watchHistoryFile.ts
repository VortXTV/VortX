/** Plain, portable history. No backup fields, account identity, artwork or source metadata. */
export interface HistoryEntry {
  type: "movie" | "series";
  metaId: string;
  videoId: string;
  title: string;
  watchedAt: string;
  watched: boolean;
  offsetMs: number;
  durationMs: number;
  timesWatched: number;
}

export const historyByteLimit = 16 * 1024 * 1024;
const entryLimit = 50_000;
const columns: (keyof HistoryEntry)[] = [
  "type", "metaId", "videoId", "title", "watchedAt", "watched", "offsetMs", "durationMs", "timesWatched",
];
const encoder = new TextEncoder();
const format = "vortx.watch-history";
function invalid(): never { throw new Error("Choose a valid VortX watch history file."); }
const scheme = /^(?:magnet|file|https?|data|stremiox|vortx)$/i;
export function episodeAddress(series: string, id: string): boolean {
  return historyId(series) && historyId(id) && id.startsWith(series + ":") &&
    /^(?:[1-9]\d{0,3}:)?[1-9]\d{0,4}$/.test(id.slice(series.length + 1));
}

export function historyId(value: unknown): value is string {
  if (typeof value !== "string" || !/^[A-Za-z0-9][A-Za-z0-9_.:-]{0,255}$/.test(value)) return false;
  const parts = value.split(":");
  return !scheme.test(parts[0]) && parts.every(part => !!part && part !== "prototype" &&
    !Object.prototype.hasOwnProperty.call(Object.prototype, part));
}

function displayTitle(value: string): boolean {
  const title = value.trim(), colon = title.indexOf(":");
  if (!title || title.includes("://")) return false;
  // A scheme-like prefix can be a genuine title, for example "Magnet: A Story".
  return colon < 0 || !scheme.test(title.slice(0, colon)) || /^ +[A-Za-z0-9]/.test(title.slice(colon + 1));
}

function timestamp(value: unknown, now: number): string {
  if (typeof value !== "string" || !/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,9})?Z$/.test(value)) invalid();
  const whole = value.slice(0, 19) + "Z";
  const time = Date.parse(whole);
  if (!Number.isFinite(time) || time <= 0 || time > now + 86_400_000 ||
      new Date(time).toISOString() !== whole.slice(0, -1) + ".000Z") invalid();
  return whole;
}

function count(value: unknown, max: number): number {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 0 && value <= max ? value : invalid();
}

export function historyEntry(value: unknown, now = Date.now()): HistoryEntry {
  if (!value || typeof value !== "object" || Array.isArray(value)) invalid();
  const row = value as Record<string, unknown>;
  const { type, metaId, videoId, title, watched } = row;
  if ((type !== "movie" && type !== "series") || !historyId(metaId) || !historyId(videoId) || typeof watched !== "boolean" ||
      typeof title !== "string" || !displayTitle(title) || /[\0\uD800-\uDFFF]/u.test(title) || encoder.encode(title).length > 1024) invalid();
  if (videoId !== metaId && (type !== "series" || !videoId.startsWith(metaId + ":") ||
      !/^\d+(?::\d+)?$/.test(videoId.slice(metaId.length + 1)))) invalid();
  const durationMs = count(row.durationMs, 31_536_000_000);
  const offsetMs = count(row.offsetMs, durationMs || 31_536_000_000);
  if (!watched && offsetMs === 0) invalid();
  const timesWatched = count(row.timesWatched, 1_000_000);
  return { type, metaId, videoId, title, watchedAt: timestamp(row.watchedAt, now), watched, offsetMs, durationMs,
    timesWatched: watched ? Math.max(1, timesWatched) : 0 };
}

/** One media kind per title and one parent per episode, including when the IDs use aliases. */
export function historyIdentityGuard() {
  const types = new Map<string, string>(), parents = new Map<string, string>();
  return (row: HistoryEntry, title = row.metaId, unit = row.videoId) => {
    if ((types.has(title) && types.get(title) !== row.type) ||
        (parents.has(unit) && parents.get(unit) !== title)) invalid();
    types.set(title, row.type);
    parents.set(unit, title);
  };
}

export function newerHistory(a: HistoryEntry, b: HistoryEntry): boolean {
  if (a.watchedAt !== b.watchedAt) return a.watchedAt > b.watchedAt;
  if (a.watched !== b.watched) return a.watched;
  if (a.offsetMs !== b.offsetMs) return a.offsetMs > b.offsetMs;
  return a.timesWatched > b.timesWatched;
}

const escapeCell = /^[\t\r\n]|^\s*['=+@-]/;
function csvCell(value: unknown): string {
  let text = String(value);
  if (escapeCell.test(text)) text = "'" + text;
  return /[",\r\n]/.test(text) ? '"' + text.replace(/"/g, '""') + '"' : text;
}

function* csvEntries(text: string): Generator<unknown> {
  let cursor = 0, header = true;
  while (cursor < text.length) {
    const cells: string[] = [];
    do {
      if (cells.length >= columns.length) invalid();
      let value = "";
      if (text[cursor] === '"') {
        cursor++;
        for (;;) {
          const end = text.indexOf('"', cursor);
          if (end < 0 || end - cursor > 1025) invalid();
          value += text.slice(cursor, end);
          cursor = end + 1;
          if (text[cursor] !== '"') break;
          if (value.length > 1024) invalid();
          value += '"';
          cursor++;
        }
      } else {
        const start = cursor;
        while (cursor < text.length && !",\r\n".includes(text[cursor])) {
          if (text[cursor] === '"' || cursor - start > 1024) invalid();
          cursor++;
        }
        value = text.slice(start, cursor);
      }
      if (value.startsWith("'") && escapeCell.test(value.slice(1))) value = value.slice(1);
      cells.push(value);
      if (text[cursor] !== ",") break;
      cursor++;
    } while (true);
    if (cells.length !== columns.length) invalid();
    if (cursor < text.length) {
      if (text[cursor] === "\r" && text[cursor + 1] === "\n") cursor++;
      if (text[cursor++] !== "\n") invalid();
    }
    if (header) {
      if (columns.some((name, i) => cells[i] !== name)) invalid();
      header = false;
      continue;
    }
    const [type, metaId, videoId, title, watchedAt, watched, offsetMs, durationMs, timesWatched] = cells;
    if (!["true", "false"].includes(watched) || [offsetMs, durationMs, timesWatched].some(value => !/^\d+$/.test(value))) invalid();
    yield { type, metaId, videoId, title, watchedAt, watched: watched === "true",
      offsetMs: Number(offsetMs), durationMs: Number(durationMs), timesWatched: Number(timesWatched) };
  }
  if (header) invalid();
}

function jsonFields(text: string, tracker = false): number {
  // JSON.parse silently folds duplicate keys and accepts rounded/exponent numbers. The
  // portable envelope has fixed-width rows. The Trakt array has optional members.
  // In both cases count separators outside strings, even for escaped duplicates.
  let fields = 0, depth = 0, rows = 1;
  const members = [0, 0, 0, 0, 0];
  for (let i = 0; i < text.length; i++) {
    const token = text[i];
    if (token === '"') {
      while (++i < text.length && text[i] !== '"') if (text[i] === "\\") i++;
    } else if (token === ":") {
      if (tracker && ++members[depth] > 7) invalid();
      fields++;
    } else if (token === "[" || token === "{") {
      if (tracker && (token === "[") !== (depth === 0)) invalid();
      if (++depth > (tracker ? 4 : 3)) invalid();
      members[depth] = 0;
    } else if (tracker && token === "," && depth === 1) {
      if (++rows > entryLimit) invalid();
    } else if (token === "]" || token === "}") {
      if (--depth < 0) invalid();
    } else if (token === "-" || token === "." ||
      ((token === "e" || token === "E") && /\d/.test(text[i - 1]))) invalid();
  }
  return fields;
}

function jsonEntries(text: string): unknown[] {
  const fields = jsonFields(text);
  const document = JSON.parse(text);
  if (document?.format !== format || document.version !== 1 || !Array.isArray(document.entries) ||
      fields !== 3 + columns.length * document.entries.length ||
      Object.keys(document).length !== 3 || document.entries.length > entryLimit) invalid();
  return document.entries;
}

/** Offline Trakt history v1. Accept the history response array only via the explicit
 * picker. No tracker IDs, credentials or ancillary metadata enter portable storage. */
export function readTraktHistory(input: Uint8Array) {
  if (input.byteLength > historyByteLimit) invalid();
  const text = new TextDecoder("utf-8", { fatal: true }).decode(input);
  let fields = jsonFields(text, true);
  const rows: unknown = JSON.parse(text);
  if (!Array.isArray(rows) || !rows.length || rows.length > entryLimit) invalid();
  function object(value: unknown, keys: string[]) {
    if (!value || typeof value !== "object" || Array.isArray(value)) invalid();
    for (const key of Object.keys(value)) {
      if (!keys.includes(key)) invalid();
      fields--;
    }
    return value as Record<string, unknown>;
  }
  function integer(value: unknown, min = 1, max = Number.MAX_SAFE_INTEGER) {
    if (value == null) return;
    const n = count(value, max);
    if (n < min) invalid();
    return n;
  }
  function tag(value: unknown) {
    if (typeof value !== "string" || !/^[a-z][a-z0-9_]{0,31}$/.test(value)) invalid();
    return value;
  }
  function media(value: unknown, episode = false) {
    if (value == null) return;
    const item = object(value, episode ? ["title", "ids", "season", "number"] : ["title", "ids", "year"]);
    if (!episode) integer(item.year, 0, 9999);
    const season = integer(item.season, 0, 9999), number = integer(item.number, 1, 99999);
    const title = item.title;
    if (title != null && (typeof title !== "string" || encoder.encode(title).length > 1024 ||
        /[\x00-\x1f\x7f-\x9f\u2028-\u202e\u2066-\u2069\ud800-\udfff]|[<>\\]|\/\/|www\.|(?:https?|magnet|file|data|javascript|mailto|vortx|stremiox):\S|\b(?:bearer\s+\S|(?:auth(?:orization)?|access|session|cookie|(?:(?:access|refresh|auth|id)[_-]?)?token|password|(?:client[_-]?)?secret|(?:api[_-]?)?key|credentials?)\s*[:=])|[a-z0-9_-]{32,}|\S+@\S+\.\S+/iu.test(title))) invalid();
    const ids = item.ids == null ? {} : object(item.ids, ["imdb", "trakt", "slug", "tmdb", "tvdb", "tvrage"]);
    for (const key of ["trakt", "tmdb", "tvdb", "tvrage"]) integer(ids[key]);
    if (ids.slug != null && (typeof ids.slug !== "string" || !/^[A-Za-z0-9_-]{1,256}$/.test(ids.slug))) invalid();
    const imdb = ids.imdb;
    if (imdb != null && imdb !== "" && (typeof imdb !== "string" || !/^tt[0-9]{6,12}$/.test(imdb))) invalid();
    return { title, season, number, imdb: imdb && /[1-9]/.test(imdb) ? imdb : undefined };
  }
  const units = new Map<string, HistoryEntry>(), check = historyIdentityGuard(), now = Date.now();
  const claims = new Map<number, string>(), counted = new Set<number>();
  const seconds = new Set<string>(), identified = new Set<string>();
  let duplicates = 0, unavailable = 0;
  for (const raw of rows) {
    const row = object(raw, ["id", "watched_at", "action", "type", "movie", "show", "episode"]);
    const id = integer(row.id), watchedAt = timestamp(row.watched_at, now), kind = tag(row.type);
    const movie = media(row.movie), show = media(row.show), episode = media(row.episode, true);
    if ((movie && (show || episode)) || (kind === "movie" && (show || episode)) || (kind === "episode" && movie)) invalid();
    // Unavailable rows still reserve their ID. Only storage rounds to whole seconds.
    if (id != null) {
      const fraction = String(row.watched_at).slice(20, -1).replace(/0+$/, "");
      const claim = [kind, movie?.imdb, show?.imdb, episode?.season, episode?.number, watchedAt, fraction].join("|");
      if (claims.has(id) && claims.get(id) !== claim) invalid();
      claims.set(id, claim);
    }
    const subject = kind === "movie" ? movie : kind === "episode" ? show : undefined;
    const title = subject?.title, metaId = subject?.imdb;
    if ((row.action != null && !["watch", "scrobble", "checkin"].includes(tag(row.action))) ||
        !metaId || !title?.trim() || title.trim() === metaId ||
        (kind === "episode" && (episode?.season == null || episode.number == null))) {
      unavailable++;
      continue;
    }
    const videoId = kind === "movie" ? metaId : metaId + ":" + episode!.season + ":" + episode!.number;
    const entry = historyEntry({ type: kind === "movie" ? "movie" : "series", metaId, videoId,
      title, watchedAt, watched: true, offsetMs: 0, durationMs: 0, timesWatched: 1 }, now);
    check(entry);
    // Count different identified events even in one second. An ID-less copy cannot
    // add a play to that second. Reusing an ID for another event is ambiguous.
    const second = videoId + "|" + watchedAt;
    if (id != null && counted.has(id)) { duplicates++; continue; }
    const distinct = !seconds.has(second) || (id != null && identified.has(second));
    seconds.add(second);
    if (id != null) { counted.add(id); identified.add(second); }
    if (!distinct) { duplicates++; continue; }
    const prior = units.get(videoId);
    const latest = prior && prior.watchedAt >= watchedAt ? prior : entry;
    units.set(videoId, { ...latest, timesWatched: (prior?.timesWatched ?? 0) + 1 });
  }
  if (fields !== 0) invalid();
  const entries = [...units.values()].sort((a, b) => a.watchedAt === b.watchedAt
    ? (a.videoId < b.videoId ? -1 : 1) : (a.watchedAt > b.watchedAt ? -1 : 1));
  return { entries, duplicates, unavailable };
}

export function readHistoryFile(input: Uint8Array) {
  if (input.byteLength > historyByteLimit) invalid();
  const text = new TextDecoder("utf-8", { fatal: true }).decode(input);
  const rows = text.trimStart().startsWith("{") ? jsonEntries(text) : csvEntries(text);
  const units = new Map<string, HistoryEntry>(), now = Date.now(), check = historyIdentityGuard();
  let count = 0;
  for (const raw of rows) {
    if (++count > entryLimit) invalid();
    const entry = historyEntry(raw, now);
    if (Object.keys(raw as object).length !== columns.length) invalid();
    check(entry);
    const prior = units.get(entry.videoId);
    if (!prior || newerHistory(entry, prior)) units.set(entry.videoId, entry);
  }
  if (!count) invalid();
  return { entries: [...units.values()], duplicates: count - units.size };
}

export function historyFile(rows: HistoryEntry[], kind: "csv" | "json"): string {
  if (!rows.length || rows.length > entryLimit) invalid();
  const now = Date.now(), check = historyIdentityGuard();
  const entries = rows.map(row => {
    const entry = historyEntry(row, now);
    check(entry);
    return entry;
  });
  const text = kind === "json" ? JSON.stringify({ format, version: 1, entries }) :
    [columns.join(","), ...entries.map(row => columns.map(key => csvCell(row[key])).join(",")), ""].join("\r\n");
  if (encoder.encode(text).length > historyByteLimit) invalid();
  return text;
}
