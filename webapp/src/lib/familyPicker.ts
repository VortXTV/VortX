import { plainDisplayText } from "./displayText";
import { movieAliases } from "./filmOrder";
import { episodeHasAired, isSchedule, movieVideoID } from "./series";
import { movieMinutes } from "./libraryTime";
import type { MetaItem } from "./types";

// One Discover selection, including repeats. Never walk an unbounded provider list to fill a quota.
export const familyLimit = 192;
export const familyMoods = [
  { key: "any", label: "No preference", genres: [] },
  { key: "upbeat", label: "Upbeat", genres: ["Comedy", "Family"] },
  { key: "adventurous", label: "Adventurous", genres: ["Action", "Adventure"] },
  { key: "suspenseful", label: "Suspenseful", genres: ["Mystery", "Thriller"] },
  { key: "heartfelt", label: "Heartfelt", genres: ["Drama", "Romance"] },
] as const;

export interface FamilyVote {
  likes: string[];
  avoids: string[];
  age: number | null;
  minutes: number | null;
  era: "any" | "recent" | "earlier";
  mood?: (typeof familyMoods)[number]["key"];
}
interface FamilyTitle {
  id: string;
  type: string;
  name: string;
  genres: string[];
  year: number | null;
  age: number | null;
  rating: string | null;
  minutes: number | null;
}

type Row = Record<string, unknown>;
const record = (value: unknown): value is Row => !!value && typeof value === "object" && !Array.isArray(value);
const clean = (value: unknown, length: number): value is string =>
  typeof value === "string" && value.length <= length && !!value.trim() &&
  !/[\u0000-\u001f\u007f-\u009f\u202a-\u202e\u2066-\u2069\ud800-\udfff]|:\/\/|www\.|(?:magnet|data|file):|(?:token|password|secret|api[_-]?key|auth)\s*[=:]/iu.test(value);

const linkCategory = (value: string) => value.toLowerCase().replace(/[\s_.-]/g, "");
const denied = new Set(["adult", "adultcontent", "adultonly", "nsfw", "sensitive", "hidden", "dismissed",
  "explicit", "explicitcontent", "spoiler", "spoilers", "hasspoilers", "containsspoilers",
  "restricted", "private", "live", "livestream", "livechannel", "livetv", "scheduled", "hasscheduledvideos", "blocked", "upcoming", "unreleased",
  "unavailable", "regionblocked", "geoblocked", "personalized", "personalised", "personal", "regionrestricted",
  "georestricted", "blockedinregion", "hiddenfromrecommendations", "regionunavailable", "unavailableinregion"]);
const positive = new Set(["available", "visible", "regionallowed", "regionavailable", "availableinregion",
  "geoavailable", "geoallowed", "availableincountry", "countryavailable"]);
// Fail closed for unfamiliar restriction fields, including market lists this client cannot resolve.
const unresolved = /adult|nsfw|sensitive|familysafe|^live|blocked|restrict|hidden|dismissed|private|unavailable|availability|maturityceiling/;
const market = /^(?:geo|region|country|market)(?:fenc|lock|allow|deny|access|visib|availab|exclud)|(?:allowed|denied|excluded|available|visible|limited)(?:in|to)?(?:regions?|countries|country|markets?)/;
const ageKeys = new Set(["certification", "mpaa", "mpaarating", "rated", "agerating", "contentrating", "maturityrating",
  "minimumage", "minage", "maturity", "maturitylevel", "agecertification", "agelimit", "agerequirement", "ageclassification", "parentalrating"]);
const sensitive = /(?:^|[^a-z])(?:adult|xxx|nsfw|erotic[as]?|porn(?:ography)?|hentai|18\+|[rx][ -]?18\+?|18a|nc[ -]?17|tv[ -]?ma)(?:$|[^a-z])/i;
const restrictedText = (value: string) => sensitive.test(value) || /(?:^|[^a-z])(?:explicit|spoilers?)(?:$|[^a-z])/i.test(value);

const sensitiveLabel = (value: string) => restrictedText(value) || restrictedText(plainDisplayText(value));

// Apply one policy to provider fields, hints and typed links. Neither a favourable field nor
// a cosmetic variation in another key can hide a conflicting restriction.
// A calendar can retain a valid future date for a later rollover. It still
// rejects titles explicitly flagged as upcoming or unreleased.
type Evidence = { ages: unknown[]; years: number[]; days: string[]; announced: boolean | "calendar" };
const releaseFields = new Set(["year", "releaseyear", "releaseinfo", "released", "releasedate", "firstairdate", "premiered"]);
function admitsField(key: string, value: unknown, facts: Evidence, link: boolean): boolean {
  const flag = key.replace(/^is/, "");
  const text = link && typeof value === "string" && value.length <= 16 ? value.trim().toLowerCase() : "";
  // A confirmed future premiere can appear in Discover's Announced filter only.
  if (facts.announced === true && (flag === "upcoming" || flag === "unreleased") && value === true) return true;
  if (denied.has(flag)) return value === false || value === 0 || /^(no|false|0)$/.test(text);
  if (positive.has(flag)) return value === true || /^(yes|true|1)$/.test(text);
  if (unresolved.test(flag) || market.test(flag)) return false;
  if (releaseFields.has(flag) && value != null && value !== "") {
    if (flag === "released" && (typeof value === "boolean" || /^(yes|no|true|false)$/i.test(text))) {
      return value === true || /^(yes|true)$/.test(text);
    }
    if (typeof value !== "string" && typeof value !== "number") return false;
    const date = String(value).trim();
    if (!date) return true;
    if (date.length > 48 || !/^(?:18|19|20)\d\d\b/.test(date)) return false;
    if (/^\d{4}-\d\d-/.test(date)) {
      if (!episodeHasAired({ id: "", released: date }, facts.announced ? Infinity : Date.now())) return false;
      facts.days.push(date.slice(0, 10));
    }
    const year = Number(date.slice(0, 4));
    if (!facts.announced && year > new Date().getUTCFullYear()) return false;
    facts.years.push(year);
  }
  if (/^genres?$/.test(key)) {
    const labels = Array.isArray(value) ? value : [value];
    if (labels.length > 32 || labels.some(label => typeof label !== "string" || label.length > 48 || sensitiveLabel(label))) return false;
  }
  if (/^(?:keywords?|tags?)$/.test(key)) {
    const labels = Array.isArray(value) ? value : [value];
    if (labels.length > 128 || labels.some(label => {
      const text = record(label) ? label.name : label;
      return typeof text !== "string" || text.length > 256 || sensitiveLabel(text);
    })) return false;
  }
  if (ageKeys.has(key) || (key === "rating" && typeof value === "string" && /[a-z+]/i.test(value) &&
      certificate(value) !== null)) facts.ages.push(value);
  if (ageKeys.has(key) || key === "rating") {
    if (typeof value === "number" && value >= 18 || typeof value === "string" && /^(?:1[89]|[2-9]\d)\+?$/.test(value.trim())) return false;
    if (typeof value === "string" && (value.length > 48 || [value, plainDisplayText(value)].some(label =>
      sensitive.test(label) || /^(?:X|(?:1[89]|[2-9]\d)\+?)$/i.test(label.trim()) ||
      (key !== "rating" && certificate(label) === 18)))) return false;
  }
  return true;
}

function familyVisible(value: unknown, facts: Evidence, nested = false, label = false): boolean {
  if (!record(value)) return false;
  let count = 0;
  for (const key in value) {
    if (!Object.prototype.hasOwnProperty.call(value, key)) continue;
    if (++count > 160 || key.length > 96) return false;
    const field = linkCategory(key);
    const raw = value[key];
    if (field === "behaviorhints" || field === "behaviourhints") {
      if (raw != null && (nested || !familyVisible(raw, facts, true, label))) return false;
    } else if (field === "links" && raw != null) {
      if (label || !Array.isArray(raw) || raw.length > 80) return false;
      for (const link of raw) {
        if (!record(link)) continue;
        if (!familyVisible(link, facts, nested, true)) return false;
        if (typeof link.category !== "string") continue;
        if (link.category.length > 48 || !admitsField(linkCategory(link.category), link.name, facts, true)) return false;
      }
    } else if (!admitsField(field, raw, facts, false)) return false;
    if (/^(?:keywords?|tags?)$/.test(field)) {
      for (const tag of Array.isArray(raw) ? raw : [raw]) {
        if (record(tag) && (label || !familyVisible(tag, facts, nested, true))) return false;
      }
    }
  }
  return true;
}

const privateFeed = /(?:^|[^a-z])(?:my|your|our|watch ?(?:history|list|later)|continue ?watching|recently ?(?:watched|played|viewed)|recommend(?:ations?|ed) ?for|for ?you|because ?you|private|personal(?:i[sz]ed)?)(?:$|[^a-z])/i;
const compactFeed = /(?:^|[^a-z])(?:my|your|our)(?:lists?|favou?rites?|library|downloads?|watchlist|history|saved|recommendations?|movies?|series|shows?)(?:$|[^a-z])/i;
export function familySource(source: { id: string; name?: string }, purpose: "picks" | "index" = "picks"): boolean {
  return !!recommendationFacts(source) && [source.id, source.name, plainDisplayText(source.name)].every(value => value == null ||
    (typeof value === "string" && value.length <= 256 && !restrictedText(value) &&
      (purpose === "index" || !privateFeed.test(value.replace(/[\s_.:/-]+/g, " ")) && !compactFeed.test(value))));
}
// These are ordered certificate choices, never a conversion from audience scores or genre names.
const certificates = new Map([["G", 0], ["U", 0], ["TV-G", 0], ["TV-Y", 0], ["TV-Y7", 7],
  ["PG", 10], ["TV-PG", 10], ["12A", 12], ["PG-13", 13], ["TV-14", 14], ["R", 17]]);

function certificate(value: unknown): number | null {
  if (Number.isInteger(value) && Number(value) >= 0 && Number(value) <= 18) return Number(value);
  if (typeof value !== "string" || value.length > 16) return null;
  const label = value.trim().toUpperCase();
  const age = /^(1[0-8]|[0-9])\+?$/.exec(label);
  return age ? Number(age[1]) : certificates.get(label) ?? null;
}

function agreed(values: (number | null)[]): number | null {
  return values.length && values.every(n => n === values[0]) ? values[0] : null;
}

type Facts = { age: number | null; rating: string | null; year: number | null; day: string | null };

export function recommendationFacts(row: unknown, announced: Evidence["announced"] = false): Facts | null {
  const facts: Evidence = { ages: [], years: [], days: [], announced };
  if (!record(row) || isSchedule(row) || !familyVisible(row, facts) ||
      (typeof row.name === "string" && (sensitive.test(row.name) || sensitive.test(plainDisplayText(row.name))))) return null;
  const ages = facts.ages.map(certificate);
  if (new Set(ages).size > 1 || new Set(facts.years).size > 1 || new Set(facts.days).size > 1) return null;
  const age = ages[0] ?? null;
  return { age, rating: age === null ? null : String(facts.ages[0]).trim().toUpperCase(),
    year: facts.years[0] ?? null, day: facts.days[0] ?? null };
}

const alternate = ["alternateName", "alternateNames", "alternateTitle", "alternateTitles", "alternativeTitles",
  "originalTitle", "originalName", "alias", "aliases", "aka", "akas", "transliteration", "transliterations",
  "romanizedTitle", "romaji", "localizedTitle", "translatedTitle", "otherTitles"];
const origins = ["region", "regions", "country", "countries", "originCountry", "productionCountries", "countryOfOrigin"];
// Search and credits vet individual labels. A hidden actor, alias or country
// does not hide the other labels. Age, visibility and release vetoes still apply
// to the entire title. Recommendations check every field, including links.
export const alternateNames: ReadonlySet<string> = new Set(alternate.map(linkCategory));
export const originFields: ReadonlySet<string> = new Set(origins.map(linkCategory));
const separateLabel = (key: string) => alternateNames.has(key) || originFields.has(key) ||
  /^(?:cast|actors?|gueststars?|guests?|directors?|writers?)$/.test(key);
export function presentationFacts(row: unknown) {
  if (!record(row) || !Array.isArray(row.links) || row.links.length > 80) return recommendationFacts(row, true);
  const links = row.links.filter(link => !(record(link) && typeof link.category === "string" &&
    link.category.length <= 48 && separateLabel(linkCategory(link.category)) && !recommendationFacts(link, true)));
  return recommendationFacts({ ...row, links }, true);
}

// Preserve provider routes verbatim. Only typed IDs, verified video hints and the offline
// film index can join titles. A scheduled row can still veto a verified alias.
function aliases(item: MetaItem) {
  const { id, type } = item;
  const ids = new Set([id]);
  const video = movieVideoID(type, id, { type, id, name: "", videos: item.videos,
    behaviorHints: { defaultVideoId: item.behaviorHints?.defaultVideoId } }, null, false);
  if (video) ids.add(video);
  for (const key of ids) {
    const imdb = /^(?:imdb:)?(tt\d+)$/.exec(key);
    if (imdb) { ids.add(imdb[1]); ids.add("imdb:" + imdb[1]); }
    const provider = /^(tmdb|tvdb):(?:(movie|tv|series|show):)?([1-9]\d{0,11})$/.exec(key);
    if (provider && (!provider[2] || (provider[2] === "movie") === (type === "movie"))) {
      const labels = type === "movie" ? ["", "movie:"] : ["", "series:", "show:", "tv:"];
      for (const label of labels) ids.add(provider[1] + ":" + label + provider[3]);
    }
    if (type === "movie") for (const alias of movieAliases(key)) ids.add(alias);
  }
  return ids;
}

type Group = { ids: Set<string>; blocked: boolean; age: number | null; year: number | null; day: string | null };

/** Join before deduplication. A later duplicate can bridge two previously separate groups. */
export function recommendationIndex() {
  const byId = new Map<string, Group>();
  function observe(item: MetaItem, facts: Facts | null) {
    const ids = aliases(item);
    const groups = new Set<Group>();
    for (const id of ids) {
      const known = byId.get(id);
      if (known) groups.add(known);
    }
    const group: Group = { ids, blocked: !facts, age: facts?.age ?? null, year: facts?.year ?? null, day: facts?.day ?? null };
    for (const known of groups) {
      group.blocked ||= known.blocked ||
        (group.age !== null && known.age !== null && group.age !== known.age) ||
        (group.year !== null && known.year !== null && group.year !== known.year) ||
        (group.day !== null && known.day !== null && group.day !== known.day);
      group.age ??= known.age;
      group.year ??= known.year;
      group.day ??= known.day;
      for (const id of known.ids) ids.add(id);
    }
    // Never let a run of contradictory movie hints amplify a single card into unbounded lookups.
    if (ids.size > 64) {
      group.blocked = true;
      // Keep every ID vetoed, without copying an ever-growing alias chain on each repeat.
      group.ids = new Set();
    }
    for (const id of ids) byId.set(id, group);
    return ids;
  }
  return { observe, group: (id: string) => byId.get(id) };
}

export function recommendationCard(row: unknown, type: string): row is MetaItem {
  return record(row) && row.type === type && clean(row.id, 256) && clean(row.name, 180);
}

function candidate(row: Row, type: string, facts: Facts | null): FamilyTitle | null {
  if (!facts || !recommendationCard(row, type) || row.name.trim() === row.id.trim() ||
      (row.genres != null && (!Array.isArray(row.genres) || row.genres.length > 32))) return null;
  const genres = new Set<string>();
  const genre = (value: unknown) => {
    if (!clean(value, 48) || sensitive.test(value)) return false;
    for (const part of value.toLowerCase().replace(/[‐‑‒–—]/g, "-").split(/&amp;|[,|/&+;]|\band\b/)) {
      const label = part.trim();
      if (!label) return false;
      genres.add(/^(?:sci|science)[ -]?fi(?:ction)?$/.test(label) ? "sci-fi" : label);
    }
    return true;
  };
  if (Array.isArray(row.genres) && !row.genres.every(genre)) return null;
  if (row.genre != null && !genre(row.genre)) return null;
  const lengths: (number | null)[] = [];
  function length(value: unknown) {
    lengths.push(typeof value === "string" ? movieMinutes({ type: "movie", id: "", name: "", runtime: value }) : null);
  }
  const episode = type === "series";
  let episodeLength = false;
  for (const key of episode ? ["episodeRuntime", "episodeDuration", "runtime", "duration"] : ["runtime", "duration"]) {
    const before = lengths.length;
    if (key in row) length(row[key]);
    for (const [unit, scale] of [["Minutes", 1], ["Seconds", 60], ["Ms", 60000]] as const) {
      if (!(key + unit in row)) continue;
      const value = row[key + unit];
      lengths.push(typeof value === "number" && Number.isSafeInteger(value) && value > 0 && value % scale === 0
        ? value / scale : null);
    }
    if (key.startsWith("episode") && lengths.length > before) episodeLength = true;
  }
  if (Array.isArray(row.links)) for (const link of row.links) {
    if (!record(link) || typeof link.category !== "string" || link.category.length > 48) continue;
    const category = linkCategory(link.category);
    if (/^genres?$/.test(category) && !genre(link.name)) return null;
    if (/^(runtime|duration)$/.test(category)) length(link.name);
    if (episode && /^episode(runtime|duration)$/.test(category)) { episodeLength = true; length(link.name); }
  }
  const { age, rating, year } = facts;
  return { id: row.id, name: row.name.trim(), type, genres: [...genres].sort(), age, year, rating,
    minutes: episode && !episodeLength ? null : agreed(lengths) };
}

/** The pool never grows after the first 192 rows. Loaded pages can still withdraw an option. */
export function familyCatalog(type: string) {
  const index = recommendationIndex();
  const titles: FamilyTitle[] = [];
  const seen = new Map<string, FamilyTitle>();
  let count = 0, retired = false;
  function append(rows: readonly unknown[], loaded = false): boolean {
    if (retired || (type !== "movie" && type !== "series")) return false;
    // Only the byte-bounded Discover response supplies late evidence. Bound it separately
    // from candidate work and withdraw the picker if a complete check is no longer possible.
    const take = loaded ? rows.length : Math.min(rows.length, Math.max(0, familyLimit - count));
    if (count + take > 1024) { retired = true; return true; }
    for (let i = 0; i < take; i++, count++) {
      const row = rows[i];
      if (!record(row) || row.type !== type || !clean(row.id, 256)) continue;
      const facts = recommendationFacts(row);
      const title = candidate(row, type, facts);
      const previous = seen.get(row.id);
      const conflict = previous && JSON.stringify(previous) !== JSON.stringify(title);
      index.observe(row as unknown as MetaItem, title && !conflict ? facts : null);
      if (!title || previous) continue;
      seen.set(row.id, title);
      if (count < familyLimit) titles.push(title);
    }
    return take > 0;
  }
  return {
    append,
    titles(excluded: (item: MetaItem) => boolean): FamilyTitle[] {
      if (retired) return [];
      const visited = new Set<Group>();
      return titles.filter(title => {
        const group = index.group(title.id)!;
        if (group.blocked || visited.has(group)) return false;
        visited.add(group);
        for (const id of group.ids) {
          if (excluded({ type, id, name: title.name })) return false;
          const other = seen.get(id);
          if (other && (title.age !== other.age || title.year !== other.year || title.minutes !== other.minutes ||
              JSON.stringify(title.genres) !== JSON.stringify(other.genres))) return false;
        }
        return true;
      });
    },
  };
}

/** Keep everyone's hard limits. Rank by the least satisfied person, then the next, with
 * catalogue order for ties. Selecting more genres never awards a larger share of the vote. */
export function rankFamily(pool: FamilyTitle[], votes: FamilyVote[], relax = false) {
  if (votes.length < 2 || votes.length > 6 || votes.some(vote =>
    (vote.age !== null && (!Number.isInteger(vote.age) || vote.age < 0 || vote.age > 18)) ||
    (vote.minutes !== null && (!Number.isSafeInteger(vote.minutes) || vote.minutes < 1)))) return [];
  const picks = [];
  for (const title of pool.slice(0, familyLimit)) {
    const has = (genre: string) => title.genres.includes(genre.toLowerCase());
    if (votes.some(vote => (vote.age !== null && (title.age === null || title.age > vote.age)) ||
      (vote.minutes !== null && (title.minutes === null || title.minutes > vote.minutes)) ||
      (vote.avoids.length && (!title.genres.length || vote.avoids.some(has))) ||
      (!relax && vote.likes.length && !vote.likes.some(has)))) continue;
    const scores: number[] = [];
    let moodVotes = 0;
    const matches = votes.map(vote => {
      const liked = vote.likes.filter(has);
      const era = vote.era !== "any" && title.year !== null && (vote.era === "recent") === (title.year >= 2010);
      const topics = Number(!!vote.likes.length) + Number(vote.era !== "any");
      if (topics) scores.push((Number(!!liked.length) + Number(era)) / topics);
      if (era) liked.push(vote.era === "recent" ? "2010 or later" : "Before 2010");
      const mood = familyMoods.find(choice => choice.key === vote.mood);
      const tag = mood?.genres.find(has);
      if (mood && tag) {
        moodVotes++;
        liked.push(mood.label + " · " + tag);
      }
      return liked;
    });
    picks.push({ title, matches, moodVotes, scores: scores.sort((a, b) => a - b) });
  }
  return picks.sort((a, b) => {
    for (let i = 0; i < a.scores.length; i++) {
      if (a.scores[i] !== b.scores[i]) return b.scores[i] - a.scores[i];
    }
    return b.moodVotes - a.moodVotes;
  });
}
