import type { Addon, MetaItem } from "./types";

type Credits = NonNullable<MetaItem["detailCredits"]>;
type Credit = { name: string; folded: string; ids: string[] | null };
export type Performer = { name: string; key: string; verified?: boolean };
export type CastMatch = { item: MetaItem; people: Performer[]; genres: string[] };

// Keep identity evidence attached to the exact parsed credits, including a series whose episode
// list was replaced. It never travels in a library row, a sync document, markup or a route.
const evidence = new WeakMap<Credits, Credit[]>();
const providers = new WeakMap<Addon, number>();
let serial = 0;

const clean = (name: string) => name.normalize("NFC").trim().replace(/\s+/gu, " ");
const fold = (name: string) => clean(name).toLowerCase().replace(/[’‘]/gu, "'").replace(/[‐‑]/gu, "-");
const unknown = /^(?:unknown|uncredited|unnamed|anonymous|to be (?:announced|confirmed)|not (?:known|available|listed|applicable|credited|specified)|no (?:name|credit)|various|tba|tbd|n\/?a|null|none|undefined|cast|actor|actress|extra|guest|self)(?:\s|$)/i;
const acting = /^(?:acting|cast|actor|actress|voice(?: actor| actress| acting)?|performer)$/i;
const crew = /\b(?:director|directing|writer|writing|screenplay|producer|production|camera|cinematography|editor|editing|composer|music|sound|crew|stunts?|uncredited|archive footage)\b/i;
const personText = /^[\p{L}\p{M} .'’‘‐‑-]+$/u;
const full = (name: string) => name.split(" ").filter(part => (part.match(/\p{L}/gu)?.length ?? 0) >= 2).length >= 2;

const namespace = (id: string) => id.slice(0, id.lastIndexOf(":"));
function conflicts(ids: string[]) {
  return new Set(ids.map(namespace)).size !== ids.length;
}

function identity(row: Record<string, unknown>, provider?: Addon): string[] | null {
  const ids = new Set<string>();
  for (const key of ["imdb_id", "imdbId", "tmdb_id", "tmdbId", "person_id", "personId", "id"]) {
    const raw = row[key];
    if (raw == null) continue;
    if (typeof raw !== "string" && typeof raw !== "number") return null;
    const value = String(raw);
    if (/^(?:imdb:)?nm(?!0+$)\d{1,12}$/.test(value) && !key.startsWith("tmdb")) {
      ids.add("imdb:" + value.replace(/^imdb:/, ""));
    } else if (key.startsWith("imdb")) return null;
    else if (/^tmdb:(?:person:)?[1-9]\d{0,11}$/.test(value)) ids.add(value.replace("person:", ""));
    else if (/^[1-9]\d{0,11}$/.test(value)) {
      if (key.startsWith("tmdb")) ids.add("tmdb:" + value);
      else if (provider) {
        // Bare numbers are local to one installation. Never equate them across catalogues.
        if (!providers.has(provider)) providers.set(provider, ++serial);
        ids.add("local:" + providers.get(provider) + ":" + value);
      } else return null;
    } else return null;
  }
  return conflicts([...ids]) ? null : [...ids];
}

/** Called only by the bounded cast/actor parser, before the display list coalesces names. */
export function castEvidence(provider?: Addon) {
  const people: Credit[] = [];
  return {
    add(name: string, row?: Record<string, unknown>) {
      const folded = fold(name);
      if (!personText.test(folded) || unknown.test(folded) || /\bas\b/u.test(folded) || !/\p{L}/u.test(folded)) return;
      // A biography's usual department is only a fallback when the credit omits its own.
      const fields = row?.job != null || row?.department != null
        ? [row?.job, row?.department] : [row?.known_for_department, row?.knownForDepartment];
      for (const field of fields) {
        if (field != null && (typeof field !== "string" || !acting.test(field.trim()))) return;
      }
      if (row?.uncredited || row?.isCrew || row?.isActor === false) return;
      for (const field of [row?.role, row?.type, row?.creditType, row?.credit_type, row?.character]) {
        if (typeof field === "string" && crew.test(field)) return;
      }
      const ids = row ? identity(row, provider) : [];
      if (ids?.length || full(folded)) people.push({ name: clean(name), folded, ids });
      return ids;
    },
    attach(credits: Credits) { evidence.set(credits, people); },
  };
}

function genres(item: MetaItem) {
  const values = [...(item.genres ?? []).slice(0, 32), ...(item.links ?? []).slice(0, 128)
    .filter(link => link.category.toLowerCase() === "genre").map(link => link.name)];
  const labels = new Map<string, string>();
  for (const value of values.slice(0, 32)) {
    if (value.length > 48 || !/^[\p{L}\p{M} &'-]+$/u.test(value) || !value.trim() || unknown.test(value)) continue;
    labels.set(fold(value), clean(value));
  }
  return labels;
}

// A shared number in one namespace cannot overrule contradictory evidence in another.
export function sameIDs(a: string[], b: string[]) {
  return a.some(id => b.includes(id)) && !conflicts([...new Set([...a, ...b])]);
}

type Person = { name: string; ids: string[]; names: Set<string> };
function index(credits: Credit[]) {
  const cast: Person[] = [];
  const ambiguous = new Set<Person>();
  for (const { name, folded, ids } of credits) {
    if (!ids) continue;
    const found = cast.filter(p => p.names.has(folded) || p.ids.some(id => ids.includes(id)));
    const person = found[0] ?? { name, ids, names: new Set<string>() };
    if (!found.length) cast.push(person);
    if (person.ids.length && ids.length && person.names.has(folded) && !sameIDs(person.ids, ids)) ambiguous.add(person);
    person.names.add(folded);
    for (const alias of found.slice(1)) {
      cast.splice(cast.indexOf(alias), 1);
      if (ambiguous.has(alias)) ambiguous.add(person);
      alias.names.forEach(label => person.names.add(label));
    }
    person.ids = [...new Set([...ids, ...found.flatMap(p => p.ids)])];
    if (conflicts(person.ids)) ambiguous.add(person);
  }
  return cast.filter(person => !ambiguous.has(person));
}

/** A third title can disqualify an ambiguous name, never supply a missing ID on either side. */
export function matchCast(seed: MetaItem, items: MetaItem[]): CastMatch[] {
  const credits = (item: MetaItem) => item.detailCredits && evidence.get(item.detailCredits) || [];
  const known = new Map<string, string[] | null>();
  for (const item of [seed, ...items]) for (const { folded, ids } of credits(item)) {
    if (ids?.length === 0) continue;
    const previous = known.get(folded);
    known.set(folded, previous === undefined ? ids :
      previous && ids && sameIDs(previous, ids) ? [...new Set([...previous, ...ids])] : null);
  }
  const cast = index(credits(seed)), themes = genres(seed);
  const matches: CastMatch[] = [];
  for (const item of items) {
    const other = index(credits(item));
    const people: Performer[] = [];
    for (const person of cast) {
      const at = other.findIndex(candidate => person.ids.length && candidate.ids.length
        ? sameIDs(person.ids, candidate.ids)
        : [...person.names].some(name => full(name) && known.get(name) !== null && candidate.names.has(name)));
      if (at < 0) continue;
      const [match] = other.splice(at, 1);
      people.push({ name: person.name, key: person.ids[0] ?? "name:" + fold(person.name),
        verified: !!person.ids.length && !!match.ids.length });
    }
    if (!people.length) continue;
    const shared = genres(item);
    matches.push({ item, people, genres: [...themes].filter(([key]) => shared.has(key)).map(([, name]) => name).slice(0, 2) });
  }
  return matches.sort((a, b) => b.people.length - a.people.length);
}
