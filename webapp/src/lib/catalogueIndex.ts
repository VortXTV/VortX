import { catalogueTimestamp } from "./discoverFilters";
import { providerName } from "./homeLayout";
import type { MetaItem } from "./types";

export const browseSelection = () => ({
  title: "", person: "", role: "", genre: "", initial: "", played: "", added: "", released: "",
});
export type BrowseSelection = ReturnType<typeof browseSelection>;

const fold = (text: string) => text.trim().replace(/\s+/gu, " ").normalize("NFKD")
  .replace(/(\p{L})\p{Diacritic}+/gu, "$1").normalize("NFC").toLowerCase();
const safe = (text: string) => text.length <= 160 && !!text.trim() &&
  !/[\p{Cc}\p{Cf}\uD800-\uDFFF]|:\/\/|www\.|(?:magnet|file|data):|(?:token|secret|auth|password|api[_-]?key)\s*[=:]/iu.test(text);

function displayLabel(raw: unknown) {
  if (typeof raw !== "string" || !safe(raw)) return "";
  const label = providerName(raw);
  return safe(label) ? label : "";
}

function agreedDate(row: Record<string, unknown>, keys: string[]) {
  const values = keys.filter(key => row[key] != null).map(key => catalogueTimestamp(row[key], "utc"));
  return values.length && values.every(value => value === values[0]) ? values[0] : null;
}

/** Only per-title provider flags are evidence. A missing history row, episode count or
 *  partial progress never says that a title is unwatched. Reading these facts imports nothing. */
function played(row: Record<string, unknown>) {
  const flags: unknown[] = [];
  for (const source of [row, row.userData, row.UserData]) {
    if (!source || typeof source !== "object" || Array.isArray(source)) continue;
    for (const key of ["played", "isPlayed", "watched", "isWatched", "Played"]) {
      const flag = (source as Record<string, unknown>)[key];
      if (flag != null) flags.push(flag);
    }
  }
  return typeof flags[0] === "boolean" && flags.every(flag => flag === flags[0])
    ? flags[0] ? "Played" : "Unwatched" : "Unknown";
}

/** Called with the exact catalogue card after the ordinary credit and link parser.
 *  No joins by title, character, untyped links, or data from a different catalogue. */
export function catalogueFacts(item: MetaItem, ownsWatch: boolean) {
  const row = item as unknown as Record<string, unknown>;
  const title = fold(displayLabel(item.name));
  const initial = /^\p{L}/u.exec(title)?.[0].toUpperCase() ?? "#";
  const labels = new Map<string, string>();
  for (const raw of [...(item.genres ?? []).slice(0, 32), ...(item.links ?? []).slice(0, 80)
      .filter(link => link.category?.toLowerCase() === "genre").map(link => link.name)]) {
    const genre = displayLabel(raw);
    if (genre.length > 48 || !/^[\p{L}\p{M}\p{N} &'’./+-]+$/u.test(genre)) continue;
    const key = fold(genre);
    if (!labels.has(key)) labels.set(key, genre.trim());
  }
  const credits = item.detailCredits;
  const people = (names: string[]) => names.map(displayLabel).filter(Boolean).map(fold);
  return {
    title, initial, genres: [...labels], played: ownsWatch ? played(row) : "Unknown",
    added: agreedDate(row, ["added", "addedAt", "added_at", "dateAdded", "date_added", "dateCreated", "DateCreated"]),
    released: agreedDate(row, ["released", "releaseDate", "release_date", "premiereDate", "PremiereDate", "firstAirDate", "first_air_date"]),
    credits: {
      Cast: people(credits?.cast.map(person => person.name) ?? []),
      Director: people(credits?.directors ?? []),
      Writer: people(credits?.writers ?? []),
    },
  };
}
export type CatalogueFacts = ReturnType<typeof catalogueFacts>;

export function groupChoices(rows: CatalogueFacts[]) {
  const names = new Map<string, string>();
  const initials = new Map<string, number>(), genres = new Map<string, number>();
  for (const { initial, genres: labels } of rows) {
    initials.set(initial, (initials.get(initial) ?? 0) + 1);
    for (const [key, label] of labels) {
      const name = names.get(key) ?? label;
      names.set(key, name);
      genres.set(name, (genres.get(name) ?? 0) + 1);
    }
  }
  return { initials, genres };
}

export function browseMatcher(selection: BrowseSelection, now = Date.now()) {
  const { role, initial, played, added, released } = selection;
  const title = fold(selection.title), name = fold(selection.person), genre = fold(selection.genre);
  const day = new Date(now);
  const start = Date.UTC(day.getUTCFullYear(), day.getUTCMonth(), day.getUTCDate() - 29);
  function date(filter: string, value: number | null) {
    if (!filter) return true;
    if (value === null) return filter === "Unknown";
    return filter === "Recent" && value >= start && value <= now;
  }
  return (row: CatalogueFacts) =>
    (!title || row.title.includes(title)) && (!initial || initial === row.initial) &&
    (!genre || row.genres.some(([value]) => value === genre)) &&
    (!played || played === row.played) && date(added, row.added) && date(released, row.released) &&
    ((!name && !role) || Object.entries(row.credits).some(([kind, people]) =>
      (!role || kind === role) && people.some(person => person.includes(name))));
}
