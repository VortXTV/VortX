import { hasArchive } from "./archiveSource";
import { readProviderText } from "./responseBytes";
import { isSchedule } from "./series";
import type { Settings } from "./settings";
import { backendTrailerUrl, backendTrailerVideoUrl, userTrailerLang } from "./trailer";
import type { MetaItem } from "./types";

type Filters = Pick<Settings, "trailerAutoplayOrder" | "trailerAutoplayTeasersOnly">;
const advert = /\b(?:shorts?|vertical|reels?|tik\s*tok|social|promo(?:tional)?|tickets?|spot|commercial|advert(?:isement)?|book\s+now|now\s+playing)\b|\b9\s*[:x/]\s*16\b/i;
const imaxAdvert = (name: string) => /\bimax\b/i.test(name) && /\b(?:watch|see|experience|only|now)\b/i.test(name);

/** Keep undated videos after real dates in either direction. Date.parse alone normalises e.g. 31 February. */
function published(value: unknown): number | undefined {
  if (typeof value !== "string" || !/^\d{4}-\d\d-\d\d(?:T(?:[01]\d|2[0-3]):\d\d:\d\d(?:\.\d+)?(?:Z|[+-]\d\d:\d\d))?$/.test(value)) return;
  const time = Date.parse(value);
  if (Number.isFinite(time) && new Date(value.slice(0, 10)).toISOString().startsWith(value.slice(0, 10))) return time;
}

/** Explicit chronology spans languages. Break ties by chosen language, English, then provider order. */
export function selectAutoplayTrailer(rows: unknown[], prefs: Filters, lang: string): string | null {
  let best: { key: string; language: number; rank: number } | undefined;
  const { trailerAutoplayOrder: order, trailerAutoplayTeasersOnly: teasers } = prefs;
  for (const raw of rows) {
    if (!raw || typeof raw !== "object") continue;
    const row = raw as Record<string, unknown>;
    if (row.site !== "YouTube" || typeof row.key !== "string" || !/^[a-zA-Z0-9_-]{11}$/.test(row.key)) continue;
    if (row.type !== "Trailer" && row.type !== "Teaser") continue;
    const title = typeof row.name === "string" ? row.name : "";
    const name = teasers ? title.replaceAll("_", " ") : title;
    if ((teasers || order !== "any") && (advert.test(name) || imaxAdvert(name))) continue;
    if (teasers && (row.type !== "Trailer" || !/(?:^|[^\p{L}\p{N}])teaser(?![\p{L}\p{N}])/iu.test(name))) continue;
    const language = row.iso_639_1 === lang ? 0 : row.iso_639_1 === "en" ? 1 : 2;
    const time = published(row.published_at);
    const rank = order === "any" ? 0 : time === undefined ? Infinity : order === "oldest" ? time : -time;
    if (!best || rank < best.rank || (rank === best.rank && language < best.language)) {
      best = { key: row.key, language, rank };
    }
  }
  return best?.key ?? null;
}

/** The browser has no bundled TMDB credentials. Use only the configured read token on the fixed API origin. */
export async function autoplayTrailerUrl(
  item: MetaItem, prefs: Settings, signal: AbortSignal, current: () => boolean = () => true,
): Promise<string | null> {
  // Add-ons reserve "tv" for live channels. A numeric channel ID is not a series ID.
  if (isSchedule(item) || (item.type !== "movie" && item.type !== "series") || signal.aborted || !current()) return null;
  const type = item.type === "series" ? "tv" : "movie";
  const lang = userTrailerLang(prefs.audioLang, prefs.trailerLanguage);
  const imdb = /^tt\d{7,10}$/.test(item.id);
  const tmdb = /^(?:tmdb:(?:(movie|tv|series):)?)?([1-9]\d{0,9})$/.exec(item.id);
  if (tmdb?.[1] && (tmdb[1] === "movie") !== (type === "movie")) return null;
  const any = prefs.trailerAutoplayOrder === "any" && !prefs.trailerAutoplayTeasersOnly;
  if (any && (imdb || tmdb)) return backendTrailerUrl(item.id, item.type, lang);

  const token = typeof prefs.tmdbKey === "string" ? prefs.tmdbKey.trim() : "";
  if (token && (imdb || tmdb)) {
    const read = async (path: string) => {
      if (signal.aborted || !current()) return null;
      const response = await fetch("https://api.themoviedb.org/3/" + path, {
        headers: { Authorization: `Bearer ${token}` }, signal, redirect: "error", credentials: "omit", referrerPolicy: "no-referrer",
      });
      if (!response.ok || signal.aborted || !current()) return null;
      const data = JSON.parse(await readProviderText(response, signal));
      return !signal.aborted && current() ? data : null;
    };
    try {
      const id = tmdb ? Number(tmdb[2]) :
        (await read(`find/${item.id}?external_source=imdb_id`))?.[`${type}_results`]?.[0]?.id;
      if (!signal.aborted && Number.isSafeInteger(id) && id > 0) {
        const languages = [...new Set([lang, "en", "null"])].join(",");
        const videos = await read(`${type}/${id}/videos?include_video_language=${encodeURIComponent(languages)}`);
        const key = Array.isArray(videos?.results) && selectAutoplayTrailer(videos.results, prefs, lang);
        if (key && !signal.aborted) return backendTrailerVideoUrl(key);
      }
    } catch { /* The catalogue may already provide suitable, labelled trailers. */ }
  }
  // Add-on streams lack a verified TMDB category. Never infer one to satisfy Teasers only.
  if (prefs.trailerAutoplayTeasersOnly || signal.aborted || !Array.isArray(item.trailerStreams)) return null;
  const candidates = item.trailerStreams.flatMap(stream => {
    if (!stream || hasArchive(stream)) return [];
    const name = [stream.name, stream.title].filter(text => typeof text === "string").join(" ");
    if (!any && !/\b(?:trailer|teaser)\b/i.test(name)) return [];
    return [{ ...stream, key: stream.ytId, site: "YouTube", type: "Trailer", name }];
  });
  const key = selectAutoplayTrailer(candidates, prefs, lang);
  return key ? backendTrailerVideoUrl(key) : null;
}
