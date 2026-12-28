import guides from "./filmOrders.json" with { type: "json" };
import { isSchedule } from "./series";
import type { MetaItem } from "./types";

// One offline index for details, the player and recommendation deduplication.
// TMDB's TV and movie IDs overlap. Never infer membership from titles or a bare number.
const byID = new Map(guides.flatMap(guide => guide.films.flatMap(film =>
  [film.imdb, "tmdb:" + film.tmdb, "tmdb:movie:" + film.tmdb].map(id => [id, { guide, film }] as const))));

export function filmKey(item: MetaItem) {
  return item.type === "movie" ? byID.get(item.id)?.film.imdb ?? item.id : item.id;
}

/** The offline guide is also evidence when a recommendation uses a different provider ID. */
export function movieAliases(id: string) {
  const film = byID.get(id)?.film;
  return film ? [film.imdb, "tmdb:" + film.tmdb, "tmdb:movie:" + film.tmdb] : [];
}

/** Check the same title across a guide's IMDb and both TMDB routes. */
export function filmAliases(item: MetaItem): string[] {
  const match = item.type === "movie" && byID.get(item.id.replace(/^imdb:(?=tt)/, ""));
  if (!match) return [item.id];
  const { imdb, tmdb } = match.film;
  return [imdb, "imdb:" + imdb, "tmdb:" + tmdb, "tmdb:movie:" + tmdb];
}

type MovieMarks = ReadonlySet<string> | null;
export function filmOrder(item: MetaItem, release = false, marks?: MovieMarks | (() => MovieMarks)) {
  const match = item.type === "movie" && !isSchedule(item) && byID.get(item.id);
  if (!match) return null;
  const films = release ? match.guide.films : [...match.guide.films].sort((a,b) => a.story - b.story);
  const parts: MetaItem[] = films.map(film => ({
    id: film.imdb, type: "movie", name: film.title, releaseInfo: String(film.year),
    poster: "https://images.metahub.space/poster/medium/" + film.imdb + "/img",
  }));
  const watched = typeof marks === "function" ? marks() : marks;
  const completed = watched ? new Set(films.filter(film =>
    watched.has(film.imdb) || watched.has("tmdb:" + film.tmdb) || watched.has("tmdb:movie:" + film.tmdb)
  ).map(film => film.imdb)) : null;
  return { name: match.guide.name, active: match.film.imdb, parts, completed };
}
