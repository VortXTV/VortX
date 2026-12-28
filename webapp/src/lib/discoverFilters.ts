import { labelledMinutes } from "./libraryTime";
import { episodeHasAired, isSchedule } from "./series";
import type { MetaItem } from "./types";

export const statuses = ["Returning", "Ended", "Canceled", "In production", "Planned", "Pilot"];
export const stages = ["Announced", "Theatrical", "Home release"];
export const blankFilters = () => ({
  all: "", any: "", exclude: "", genre: "", minVotes: "", minRating: "",
  minYear: "", maxYear: "", minMinutes: "", maxMinutes: "", stage: "", status: "",
});
export type DiscoverFilters = ReturnType<typeof blankFilters>;

const fold = (text: string) => text.normalize("NFKC").trim().replace(/\s+/gu, " ").toLowerCase();
const score = /^(?:[0-9](?:\.\d)?|10(?:\.0)?)$/;
const count = /^(?:\d{1,16}|[1-9]\d{0,2}(?:,\d{3}){1,5})$/;

function votes(value: unknown) {
  if (typeof value === "string" && count.test(value.trim())) value = Number(value.replace(/,/g, ""));
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 0 ? value : null;
}

function stated(value: unknown, options: string[]) {
  if (typeof value !== "string" || value.length > 48) return null;
  const label = fold(value).replace(/[_-]/g, " ");
  if (options === statuses) {
    if (label === "returning series") return "Returning";
    if (label === "cancelled") return "Canceled";
  } else {
    if (["digital", "physical", "home video", "home"].includes(label)) return "Home release";
    if (["in theaters", "in theatres", "theatrical release"].includes(label)) return "Theatrical";
  }
  return options.find(option => option.toLowerCase() === label) ?? null;
}

// A bounded ISO instant with an explicit offset or a calendar day in this viewer's zone.
// Invalid supplied dates cannot silently disappear in favour of another alias.
function timestamp(value: unknown): number {
  if (typeof value !== "string") return NaN;
  const raw = value.trim();
  if (!raw || !episodeHasAired({ id: "", released: raw }, Infinity) || /[+-](?:14:(?!00)|1[5-8]:)/.test(raw)) return NaN;
  return Date.parse(raw.length === 10 ? raw + "T00:00:00" : raw);
}

function movieStage(source: Record<string, unknown>, now: number) {
  const dates = (keys: string[]): number | undefined => {
    const values = keys.filter(key => source[key] != null).map(key => timestamp(source[key]));
    return values.every(value => value === values[0]) ? values[0] : NaN;
  };
  const publicDate = dates(["released", "releaseDate", "release_date"]);
  const cinema = dates(["theatricalReleaseDate", "theatrical_release_date", "theatricalRelease"]);
  const digital = dates(["digitalReleaseDate", "digital_release_date"]);
  const physical = dates(["physicalReleaseDate", "physical_release_date"]);
  const generalHome = dates(["homeReleaseDate", "home_release_date", "homeRelease"]);
  const home = [generalHome, digital, physical].filter(time => time !== undefined);
  const times = [publicDate, cinema, ...home].filter(time => time !== undefined);
  const reached = (time?: number) => time !== undefined && time <= now;
  const upcoming = (time?: number) => time !== undefined && time > now;
  const next = Math.min(...times.filter(upcoming));
  const invalid = { stage: null, next: Infinity, timeline: null };
  const status = typeof source.status === "string" ? fold(source.status).replace(/[_-]/g, " ") : "";
  if (["canceled", "cancelled", "rumored", "rumoured"].includes(status) ||
      times.some(time => !Number.isFinite(time)) || (cinema !== undefined && home.some(time => time < cinema)))
    return invalid;
  const raw = [source.releaseStage, source.release_stage].filter(value => value != null);
  if (stated(status, stages)) raw.push(status);
  const labels = raw.map(value => stated(value, stages));
  if (labels.some(label => !label || label !== labels[0])) return invalid;
  // A repeat may agree about today and the next transition while disagreeing about
  // a later channel. Compare all normalized dates and the claims governing them.
  const pending = ["planned", "in production", "post production"].includes(status);
  const channels = new Set(raw.map(value => typeof value === "string" ? fold(value) : ""));
  const timeline = [publicDate, cinema, generalHome, digital, physical, labels[0],
    pending, status === "released", channels.has("digital"), channels.has("physical")];
  const unknown = { stage: null, next, timeline };
  // A future premiere can confirm an announcement. Once it passes, only a stated
  // channel establishes a release. Digital and physical dates need not coincide.
  const stage = labels[0] ?? (home.some(reached) ? "Home release" : reached(cinema) ? "Theatrical" :
    times.some(upcoming) ? "Announced" : null);
  if (stage === "Announced") {
    if (status === "released" || times.some(reached)) return unknown;
  } else if (stage) {
    if (pending || upcoming(publicDate) || upcoming(cinema) ||
        (stage === "Home release" ? home.length && !home.some(reached) : home.some(reached)) ||
        (channels.has("digital") && upcoming(digital)) || (channels.has("physical") && upcoming(physical))) return unknown;
  }
  return { stage, next: stage ? next : Infinity, timeline };
}

// Only the selected card's own, explicitly labelled facts qualify. In particular, releaseInfo
// and episode schedules are not evidence of a release window, streaming availability or renewal.
export function discoverFacts(item: MetaItem, now = Date.now()) {
  const source = item as unknown as Record<string, unknown>;
  function agreed<T>(keys: string[], parse: (value: unknown) => T | null) {
    const known = keys.filter(key => source[key] != null).map(key => parse(source[key]));
    return known.length && known.every(value => value === known[0]) ? known[0] : null;
  }
  // Some catalogs mark a movie or series as a live listing on the card instead of in hints.
  const scheduled = isSchedule(item);
  const series = item.type === "series";
  const status = series ? agreed(["status", "seriesStatus", "series_status"], raw => stated(raw, statuses)) : null;
  const { stage, next, timeline } = series ? { stage: null, next: Infinity, timeline: null } : movieStage(source, now);
  const year = /^(\d{4})(?:\s*[-–—]\s*(\d{4})?)?$/.exec(typeof item.releaseInfo === "string" ? item.releaseInfo.trim() : "");
  const start = year && (!year[2] || year[2] >= year[1]) && (series || year[0] === year[1]) ? Number(year[1]) : null;
  const rating = typeof item.imdbRating === "string" ? item.imdbRating.trim() : "";
  const genres = (Array.isArray(item.genres) ? item.genres : []).filter(value => typeof value === "string" && value.trim()).slice(0, 3).map(fold);
  // Same text fields as the local preview. Never serialize the provider object or match a URL,
  // link, playback hint, opaque ID or an unshown credit, genre or episode.
  const fields = [fold(item.name), typeof item.description === "string" ? fold(item.description) : "", ...genres];
  return { type: scheduled ? "" : item.type, status, stage, next, timeline, genres, fields, start,
    minutes: labelledMinutes(item.runtime), rating: score.test(rating) ? Number(rating) : null,
    votes: agreed(["imdbVotes", "imdb_votes", "votes", "voteCount", "vote_count"], votes) };
}
type Facts = ReturnType<typeof discoverFacts>;

export function compileFilters(input: DiscoverFilters, type: string) {
  const values = blankFilters();
  const keys = Object.keys(values) as (keyof DiscoverFilters)[];
  if (!input || Object.keys(input).length !== keys.length || keys.some(key => typeof input[key] !== "string" ||
      input[key].length > 240 || /[\p{Cc}\p{Cf}\uD800-\uDFFF]/u.test(input[key]))) return { error: "Check the filter fields." };
  for (const key of keys) values[key] = input[key].trim();
  for (const key of ["all", "any", "exclude"] as const) {
    if (!values[key]) continue;
    const terms = [...new Set(fold(values[key]).split(",").map(term => term.trim()))];
    if (terms.length > 12 || terms.some(term => !term || term.length > 60) || terms.join(", ").length > 240)
      return { error: "Use up to 12 phrases per field, separated by commas. Each can be up to 60 characters." };
    values[key] = terms.join(", ");
  }
  const { genre, minVotes, minRating, minYear, maxYear, minMinutes, maxMinutes, stage, status } = values;
  if (genre.length > 60) return { error: "Use one genre of up to 60 characters." };
  if (minVotes && (!/^\d+$/.test(minVotes) || votes(minVotes) === null)) return { error: "Minimum votes must be a whole number." };
  if (minRating && !score.test(minRating)) return { error: "Use a rating from 0 to 10, with up to one decimal place." };
  if ([minYear, maxYear].some(year => year && !/^[1-9]\d{3}$/.test(year)) || (minYear && maxYear && minYear > maxYear))
    return { error: "Enter four-digit years in ascending order." };
  if ([minMinutes, maxMinutes].some(n => n && !/^[1-9]\d{0,4}$/.test(n)) ||
      (minMinutes && maxMinutes && +minMinutes > +maxMinutes)) return { error: "Enter positive whole minutes in ascending order." };
  if ((stage && (type !== "movie" || !stages.includes(stage))) ||
      (status && (type !== "series" || !statuses.includes(status)))) return { error: "Choose a listed status or release stage." };
  const list = (text: string) => text ? text.split(", ") : [];
  const all = list(values.all), any = list(values.any), exclude = list(values.exclude);
  const exactGenre = fold(genre);
  const within = (fact: number | null, low: string, high = "") =>
    (!low && !high) || (fact !== null && (!low || fact >= +low) && (!high || fact <= +high));
  function matches(item: Facts): boolean {
    const includes = (term: string) => item.fields.some(field => field.includes(term));
    return item.type === type && (!status || status === item.status) && (!stage || stage === item.stage) &&
      within(item.votes, minVotes) && within(item.rating, minRating) && within(item.start, minYear, maxYear) &&
      within(item.minutes, minMinutes, maxMinutes) && (!exactGenre || item.genres.includes(exactGenre)) &&
      all.every(includes) && (!any.length || any.some(includes)) && !exclude.some(includes);
  }
  return { values, matches, active: Object.values(values).some(Boolean) };
}

/** Uniform among alternatives. No retry loop when there is only one match. */
export function chooseTitle<T>(items: T[], previous: T | undefined, random = Math.random): T | undefined {
  if (items.length < 2) return items[0];
  const skip = previous === undefined ? -1 : items.indexOf(previous);
  const index = Math.floor(random() * (items.length - Number(skip >= 0)));
  return items[skip >= 0 && index >= skip ? index + 1 : index];
}
