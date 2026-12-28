import { recommendationCard, recommendationFacts } from "./familyPicker";
import { seriesEpisodes } from "./series";
import type { Addon, MetaItem } from "./types";
import { MAX_SEASON } from "./vortxLink";

type RecordFields = Record<string, unknown>;
const fields = (row: unknown) => row && typeof row === "object" && !Array.isArray(row) ? row as RecordFields : {};
const scalar = (value: unknown) => typeof value === "string" || typeof value === "number" ? value : null;
const cuts = ["edition", "editionName", "editionId", "cut", "cutName", "cutId", "version", "versionName", "variant"];
const videoFields = new Set(["defaultvideoid", "featuredvideoid", "videoid"]);
const alternate = ["alternateName", "alternateNames", "alternateTitle", "alternateTitles", "alternativeTitles",
  "originalTitle", "originalName", "alias", "aliases", "aka", "akas", "transliteration", "transliterations",
  "romanizedTitle", "romaji", "localizedTitle", "translatedTitle", "otherTitles"];
const origins = ["region", "regions", "country", "countries", "originCountry", "productionCountries", "countryOfOrigin"];
const fieldName = (key: string) => key.replace(/[\s_.-]/g, "").toLowerCase();
const names = new Set(alternate.map(fieldName));
const regions = new Set(origins.map(fieldName));
const editions = new Set(cuts.map(fieldName));

// The cursor, displayed refinements and Detail check must understand the same fields.
// Include typed links and the two common spellings of the protocol's hint container.
function searchFields(item: MetaItem, visit: (field: string, value: unknown, link?: unknown) => void) {
  const read = (field: string, value: unknown, link?: unknown) => {
    // Movie video IDs are evidence only. Never turn these fields into a new playback route.
    if (field === "videos" && item.type === "movie" && Array.isArray(value)) {
      for (const video of value) {
        const row = fields(video);
        read("videoid", scalar(video) ?? row.id ?? row.videoId ?? row.video_id, row);
      }
      return;
    }
    if (videoFields.has(field) && !(typeof value === "string" ? value.trim() : Number.isSafeInteger(value))) return;
    // A scalar plural is a count, not evidence of a particular numbered season.
    if (field !== "seasons" || Array.isArray(value)) visit(field, value, link);
  };
  for (const [key, value] of Object.entries(item)) {
    const field = fieldName(key);
    if (/^behaviou?rhints$/.test(field)) {
      for (const [name, hint] of Object.entries(fields(value))) read(fieldName(name), hint);
    } else read(field, value);
  }
  for (const link of item.links ?? []) read(fieldName(link.category), link.name, link);
}

function factValue(field: string, value: unknown) {
  const record = fields(value);
  return scalar(value) ?? (field === "seasons" ? scalar(seasonOf(value)) :
    scalar(record.title ?? record.name ?? record.iso_3166_1));
}

function editionID(value: unknown) {
  const entry = fields(value);
  return scalar(entry.editionId ?? entry.edition_id ?? entry.cutId ?? entry.cut_id ?? entry.id);
}

// A provider cursor counts raw rows but must still advance past a new edition of a known title.
// Only compare like routes within this catalogue. Never use a folded name as an identity.
export function searchPageKey(item: MetaItem): string {
  if (item.type !== "movie" && item.type !== "series") return JSON.stringify([item.type, item.id]);
  const key: unknown[] = [item.type, item.id, item.name];
  searchFields(item, (field, value) => {
    const edition = editions.has(field);
    if (!edition && !videoFields.has(field) && !regions.has(field) &&
        !/^(?:is)?(?:year|releaseyear|releaseinfo|released|releasedate|firstairdate|premiered|season|seasonnumber|seasons)$/.test(field)) return;
    const part = (v: unknown) => edition ? [factValue(field, v), editionID(v)] : factValue(field, v);
    key.push([field, Array.isArray(value) ? value.map(part) : part(value)]);
  });
  if (Array.isArray(item.videos)) key.push(item.videos.map(v => [scalar(v?.id), scalar(v?.season), scalar(v?.episode)]));
  return JSON.stringify(key);
}

export function foldTitle(value: string): string {
  // Preserve vowel signs and other meaningful marks in non-Latin scripts.
  return value.normalize("NFKD").replace(/(\p{Script=Latin})\p{M}+/gu, "$1").toLowerCase()
    .replace(/[^\p{L}\p{M}\p{N}]+/gu, " ").trim();
}

const personKey = (name: string) => typeof name === "string" && name.length <= 80 && /^[\p{L}\p{M} .’'-]+$/u.test(name)
  ? foldTitle(name) : "";

// Compare only the first mismatch and the suffix. No edit matrix or speculative provider reads.
function oneEdit(a: string[], b: string[]): boolean {
  if (a.length > b.length) return oneEdit(b, a);
  if (b.length - a.length > 1) return false;
  let i = 0;
  while (i < a.length && a[i] === b[i]) i++;
  if (a.length !== b.length) return a.slice(i).every((value, j) => value === b[i + 1 + j]);
  if (i === a.length) return false;
  if (a[i] === b[i + 1] && a[i + 1] === b[i]) i++;
  return a.slice(i + 1).every((value, j) => value === b[i + 1 + j]);
}

export function nearbyPerson(raw: string, candidates: Iterable<string>): string | undefined {
  const needle = personKey(raw);
  if ([...needle.replace(/ /g, "")].length < 5) return;
  const chars = [...needle];
  let winner: string | undefined, count = 0;
  for (const name of candidates) {
    // An unfinished scan cannot establish a unique winner.
    if (++count > 384) return;
    const key = personKey(name);
    if (key === needle) return;
    if ([...key.replace(/ /g, "")].length < 5 || !oneEdit(chars, [...key])) continue;
    if (winner && winner !== name) return;
    winner = name;
  }
  return winner;
}

function seasonOf(row: unknown): unknown {
  const value = fields(row);
  return typeof row === "number" ? row : value.season ?? value.seasonNumber ?? value.season_number ?? value.number;
}

export function searchFacts(item: MetaItem, safe: (value: string) => boolean) {
  if ((item.type !== "movie" && item.type !== "series") || !recommendationCard(item, item.type) ||
      !safe(item.name) || item.name.trim() === item.id.trim()) return;
  // Unreadable dates carry no facet value. Keep every independent visibility veto.
  const facts = recommendationFacts(item, true) ??
    recommendationFacts({ ...item, year: null, releaseYear: null, releaseInfo: null, releaseDate: null }, true);
  if (!facts) return;
  const aliases = new Set<string>(), countries = new Set<string>(), versions = new Set<string>();
  const seasons = new Set<string>(), episodes = new Map<string, string>();
  const explicitSeasons = new Set<string>();
  const evidence = new Map<string, string>(), identifiers = new Map<string, Set<string>>();
  function includeSeason(n: unknown, explicit = false) {
    if (typeof n === "string" && /^\d{1,4}$/.test(n)) n = Number(n);
    if (typeof n !== "number" || !Number.isInteger(n) || n < 0 || n > MAX_SEASON) return;
    seasons.add(String(n));
    if (explicit) explicitSeasons.add(String(n));
  }
  // Preserve the distinction between a numeric ID and an opaque string, and between
  // fields that can coexist on the same title (for example a cut and an edition).
  function remember(key: string, value: string | number) {
    const values = identifiers.get(key) ?? new Set<string>();
    values.add(JSON.stringify(value));
    identifiers.set(key, values);
  }
  function version(field: string, value: string | number) {
    const group = field.replace(/name$/, "");
    remember("edition/" + group, value);
    if (typeof value === "number" && Number.isInteger(value) && value >= 0 && value <= 9999 && safe(String(value))) {
      versions.add((group.startsWith("cut") ? "Cut " : "Edition ") + value);
    }
  }
  searchFields(item, (field, raw, link) => {
    if (link && !recommendationFacts(link, true)) return;
    if (videoFields.has(field)) {
      const id = scalar(raw);
      if (id != null) {
        remember("video", id);
        remember("video/" + field, id);
      }
      return;
    }
    if (item.type === "series" && /^(season|seasonnumber|seasons)$/.test(field)) {
      for (const part of Array.isArray(raw) ? raw : [raw]) {
        if (typeof part !== "object" || recommendationFacts(part)) includeSeason(factValue(field, part), field !== "seasons");
      }
      return;
    }
    const target = names.has(field) ? aliases : regions.has(field) ? countries : editions.has(field) ? versions : null;
    if (!target) return;
    for (const part of Array.isArray(raw) ? raw.slice(0, 32) : [raw]) {
      if (typeof part === "object" && !recommendationFacts(part)) continue;
      const value = factValue(field, part);
      if (target === versions) {
        const id = editionID(part);
        if (id != null) version(field.startsWith("cut") ? "cutid" : "editionid", id);
        if (value != null) version(field, value);
        if (field.endsWith("id")) continue; // The raw identifier is never display text.
      }
      if (typeof value !== "string" || value.length > 180) continue;
      for (const component of target === countries ? value.split(/[,|]/) : [value]) {
        const label = component.trim();
        if (!label || target.size >= 32 || (target === aliases && label === item.name) ||
            /[<>\uD800-\uDFFF]|(?:data|file|magnet):/iu.test(label) || !safe(label) ||
            (target === countries && (label.length > 48 || !/^[\p{L}\p{M} .’'-]+$/u.test(label)))) continue;
        target.add(label);
      }
    }
  });
  if (item.type === "series") {
    const videos = Array.isArray(item.videos) ? item.videos : [];
    const visible = new Set(videos.filter(v => recommendationFacts(v)).map(v => v.id));
    // Check numbering against the full inventory so a withheld duplicate cannot make an ID unique.
    for (const video of seriesEpisodes(item.id, videos, "original")) {
      if (!visible.has(video.id) || video.season == null || video.episode == null) continue;
      includeSeason(video.season);
      episodes.set(video.season + "/" + video.episode, video.id);
    }
  }
  const year = facts.year ? String(facts.year) : "";
  if (year) evidence.set("year", year);
  if (countries.size) evidence.set("region", JSON.stringify([...countries].sort()));
  if (seasons.size) evidence.set("season", JSON.stringify([...seasons].sort()));
  if (explicitSeasons.size) evidence.set("explicitSeason", JSON.stringify([...explicitSeasons].sort()));
  for (const [key, values] of identifiers) evidence.set(key, JSON.stringify([...values].sort()));
  for (const [number, id] of episodes) {
    evidence.set("episode/" + number, id);
    evidence.set("number/" + id, number);
  }
  const credits = item.detailCredits;
  const people = credits ? [...credits.cast.map(person => person.name), ...credits.directors, ...credits.writers].filter(safe) : [];
  return { item, aliases: [...aliases], versions: [...versions], people, episodes, evidence,
    type: item.type === "movie" ? "Movies" : "Series", year,
    region: [...countries], season: [...seasons].sort((a, b) => +a - +b),
    titles: [item.name, ...aliases].map(foldTitle) };
}

export type SearchFacts = NonNullable<ReturnType<typeof searchFacts>>;
export type Facet = "type" | "year" | "region" | "season";

// Different catalogues describe the same choice under different labels. Compare
// unmatched fields as a group after checking shared keys, so a shared edition
// alone cannot settle a disagreement between its cut and version labels.
const relatedFields = [
  ["edition/edition", "edition/cut", "edition/version", "edition/variant"],
  ["edition/editionid", "edition/cutid"],
];
function conflicts(a: Map<string, string>, b: Map<string, string>) {
  for (const [key, value] of b) if (a.has(key) && a.get(key) !== value) return true;
  for (const keys of relatedFields) {
    const left = keys.filter(key => a.has(key) && !b.has(key)).map(key => a.get(key));
    const right = keys.filter(key => b.has(key) && !a.has(key)).map(key => b.get(key));
    if (left.length && right.length && (left.some(v => !right.includes(v)) || right.some(v => !left.includes(v)))) return true;
  }
  return false;
}

// A sparse third result must not bridge two incompatible editions. Check the entire
// visible group, ignoring only peers the selected result positively distinguishes.
export function searchCompetition(source: SearchFacts, peers: SearchFacts[]) {
  const compatible = new Map<string, string>();
  let competing = false;
  for (const peer of peers) {
    if (peer.item.type !== source.item.type || peer.item.id !== source.item.id) continue;
    if (conflicts(source.evidence, peer.evidence)) {
      competing = true;
      continue;
    }
    if (conflicts(compatible, peer.evidence)) return "ambiguous";
    for (const [key, value] of peer.evidence) compatible.set(key, value);
  }
  return competing ? "competing" : "ordinary";
}

export interface SearchVisit {
  type: string;
  id: string;
  provider?: Addon;
  current(): boolean;
  accepts(meta: MetaItem): boolean;
}

/** A pressed edition can narrow the metadata read. It never chooses streams or changes any episode ID. */
export function searchVisit(source: SearchFacts, provider: Addon | undefined, current: () => boolean,
  safe: (value: string) => boolean, competingEdition = false): SearchVisit {
  const { id, type } = source.item;
  // An exact provider can return a thinner Detail page. Competing cuts or a different
  // metadata provider need the evidence that distinguished the selected result.
  const requireEvidence = !provider || competingEdition;
  return {
    id, type, provider, current,
    accepts(meta) {
      if (meta.id !== id || meta.type !== type) return false;
      const next = searchFacts(meta, safe);
      if (!next || (source.year && (requireEvidence || next.year) && source.year !== next.year) ||
          (requireEvidence && !source.titles.some(title => title && next.titles.includes(title))) ||
          source.season.some(value => !next.season.includes(value)) ||
          (source.region.length && (requireEvidence || next.region.length) && !source.region.some(value => next.region.includes(value)))) return false;
      for (const [key, value] of source.evidence) {
        // A full episode inventory may add seasons, but two explicit season declarations must agree.
        if (key === "explicitSeason" && !next.evidence.has(key)) continue;
        if ((key === "explicitSeason" || key.startsWith("edition/") || key === "video" || key.startsWith("video/")) &&
            next.evidence.get(key) !== value) return false;
      }
      for (const [number, videoId] of source.episodes) {
        if (next.episodes.get(number) !== videoId) return false;
      }
      return true;
    },
  };
}
