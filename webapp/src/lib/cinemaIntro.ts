import { movieMinutes } from "./libraryTime";
import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { rating } from "./playerBrowse";
import { isSchedule } from "./series";
import { backendTrailerUrl } from "./trailer";
import type { MetaItem } from "./types";
import { sessionOwner } from "./vault";
import { viewerLocal } from "./viewerLocal";

const defaults = { enabled: false, ratings: true, facts: true, trailer: false };
type Choices = typeof defaults;
const switches = new Map<string, keyof Choices>([
  ["toggle-cinema-intro", "enabled"], ["cinema-ratings", "ratings"], ["cinema-facts", "facts"], ["cinema-trailer", "trailer"],
]);

/** Only four switches and a viewer digest. No title, source, viewing record or account setting. */
export function cinemaPreferences() {
  try {
    const viewer = viewerLocal("cinema-intro");
    if (!viewer) return;
    const { session } = sessionOwner();
    if (session && (!(session.dataKey instanceof Uint8Array) || session.dataKey.length !== 32)) return;
    const owner = canonicalJSONHashSync([viewer.key, viewer.slot, session ? Array.from(session.dataKey) : null], "cinema-owner-v1");
    const raw = localStorage.getItem(viewer.key);
    if (!viewer.current() || (raw && raw.length > 256)) return;
    let choices = defaults;
    if (raw !== null && !(viewer.binding && raw === "retired")) {
      const stored = JSON.parse(raw);
      if (typeof stored?.owner !== "string" || !/^[0-9a-f]{64}$/.test(stored.owner) || Object.keys(stored).length !== 5 ||
          !Object.keys(defaults).every(key => typeof stored[key] === "boolean")) return;
      if (stored.owner === owner) choices = stored;
    }
    const current = () => {
      try { return viewer.current() && localStorage.getItem(viewer.key) === raw && viewer.current(); }
      catch { return false; }
    };
    return {
      id: viewer.id, binding: viewer.binding, choices, current,
      toggle(action: string) {
        const name = switches.get(action);
        if (!name || (name !== "enabled" && !choices.enabled) || !current()) return false;
        const next = JSON.stringify({ ...choices, [name]: !choices[name], owner });
        try {
          localStorage.setItem(viewer.key, next);
          return viewer.current() && localStorage.getItem(viewer.key) === next && viewer.current();
        } catch { return false; }
      },
    };
  } catch { return; }
}

export type CinemaCard = { title: string; lines: string[] };

export function cinemaFilm(meta: MetaItem) {
  if (meta.type !== "movie" || isSchedule(meta)) return false;
  const videos = meta.videos;
  if (videos == null || (Array.isArray(videos) && !videos.length)) return true;
  if (!Array.isArray(videos) || videos.length !== 1) return false;
  const [video] = videos;
  return !!video && typeof video.id === "string" && !!video.id.trim() && video.season == null && video.episode == null &&
    (video.id === meta.id || video.id === meta.behaviorHints?.defaultVideoId) && !isSchedule({ type: meta.type, ...video });
}

function certificate(meta: MetaItem) {
  const raw = meta as unknown as Record<string, unknown>;
  const candidates = [raw.certification, raw.certificate, raw.mpaa, raw.ageRating];
  if (meta.links && meta.links.length <= 256) {
    for (const link of meta.links) {
      if (!/^(certificate|certification|mpaa|age rating)$/i.test(link.category)) continue;
      const row = link as unknown as Record<string, unknown>;
      if ((row.titleId !== undefined && row.titleId !== meta.id) || (row.videoId !== undefined && row.videoId !== meta.id) ||
          row.episodeId !== undefined || row.episode !== undefined || row.season !== undefined) continue;
      candidates.push(link.name);
    }
  }
  const codes = new Set(candidates.filter((code): code is string => typeof code === "string" &&
    /^(?:G|PG|PG-13|R|NC-17|U|12A?|15|18|R18)$/i.test(code)).map(code => code.toUpperCase()));
  return codes.size === 1 ? [...codes][0] : undefined;
}

/** Use only structured fields of the selected film. Never quote an add-on's prose or infer an age rating. */
export function cinemaCards(meta: MetaItem, prefs: Choices, imdb: number | undefined, advisory?: string) {
  const cards: CinemaCard[] = [];
  if (prefs.ratings) {
    const code = certificate(meta);
    const score = rating(imdb) || rating(meta.imdbRating);
    const lines: string[] = [];
    if (code) lines.push("Certificate · " + code);
    if (score) lines.push("IMDb · " + score + " / 10");
    if (advisory) lines.push(advisory);
    if (lines.length) cards.push({ title: "Ratings and guidance", lines });
  }
  if (prefs.facts) {
    const mins = movieMinutes(meta);
    const lines: string[] = [];
    if (typeof meta.releaseInfo === "string" && /^(?:18[89]|19\d|20\d)\d$/.test(meta.releaseInfo)) {
      lines.push("Release year · " + meta.releaseInfo);
    }
    if (mins && mins <= 1440) lines.push("Running time · " + mins + " min");
    if (lines.length) cards.push({ title: "Film facts", lines });
  }
  return cards;
}

/** Reuse only Detail's already available full-trailer route. Never resolve another video or use an embed. */
export function cinemaTrailer(meta: MetaItem, resolved: string | null, language: string) {
  if (!resolved || !/^(?:tt\d{7,10}|(?:tmdb:(?:movie:)?)?[1-9]\d{0,9})$/.test(meta.id)) return;
  if (resolved === backendTrailerUrl(meta.id, "movie", language)) return resolved;
}
