import { plainDisplayText, isolateDisplayText } from "./displayText";
import type { EpisodeShuffle } from "./episodeShuffle";
import type { SeasonSubtitles } from "./seasonSubtitles";
import type { hiddenRecommendations } from "./hiddenRecommendations";
import { filmKey, filmOrder } from "./filmOrder";
import { readProviderText } from "./responseBytes";
import { episodeHasAired, isSchedule, sortedVideos } from "./series";
import type { SourceRowFacts } from "./streamRanking";
import type { MetaItem, Stream, Video } from "./types";

export interface BrowseSource {
  addon: string;
  current: boolean;
  explain?: () => string;
  providerSlot?: number;
  release?: string | null;
  facts: () => SourceRowFacts;
  stream: Stream;
  select: (position: number) => boolean;
}

export interface PlayerBrowse {
  allowMiniPlayer?: boolean;
  item: MetaItem;
  releaseOrder?: boolean;
  watchedMovies?: () => ReadonlySet<string> | null;
  episode?: Video;
  shuffle?: EpisodeShuffle;
  seasonFiles?: SeasonSubtitles;
  timingAllowed?: () => boolean;
  current: () => boolean;
  compatibleOnly?: boolean;
  sources: (address?: string, compatibleOnly?: boolean) => BrowseSource[];
  episodes: () => Video[];
  /** Resolve the previous aired episode against the current listing at the time of the press. */
  previous?: () => Video | undefined;
  /** Only episode choices remain available while a different listing loads. */
  changingEpisode?: () => boolean;
  /** Reject a duplicate Next for this run without retiring the controls. */
  acceptNextPress?: (repairing: boolean) => boolean;
  spoilerSafe?: boolean;
  watched: (episodes: Video[]) => ReadonlySet<string>;
  related: () => Promise<MetaItem[]>;
  /** Synchronous snapshot of permitted local guides and already loaded Detail results. */
  postPlay?: () => Array<{ item: MetaItem; collection: boolean }>;
  recommendations?: ReturnType<typeof hiddenRecommendations>;
  play: (video: Video, stillPlaying?: () => boolean) => void;
  open: (item: MetaItem) => void;
  metadataKey: () => string;
}

export function episodePreview(raw?: string): string {
  const parts = plainDisplayText(raw).trim().split(/\s+/, 6);
  const words = Array.from(parts.slice(0, 5).join(" "));
  return isolateDisplayText(words.slice(0, 56).join("") + (parts.length > 5 || words.length > 56 ? "…" : ""));
}

export function browseIndex(videos: Video[], current?: Video) {
  // The detail page has already checked duplicate identifiers and ambiguous episode numbers.
  const episodes = sortedVideos(videos.filter(v => v.season !== undefined && v.episode !== undefined));
  const seasons = [...new Set(episodes.map(v => v.season!))];
  const at = episodes.findIndex(v => v === current);
  const next = at >= 0 ? episodes.findIndex((v, i) => i > at && episodeHasAired(v)) : -1;
  return { episodes, seasons, anchor: next >= 0 ? next : Math.max(0, at) };
}

// Provider descriptions are untrusted. Only mount display text, never an address, auth header, or route ID.
const unsafe = /[@?=\\]|(?:^|\s)\/(?=\S)|[a-z0-9.)_-]\/[\w%\/]|(?:magnet|data|file|https?|ftp):|\b(?:basic|bearer|password|passcode|pin|auth|user|key|code|id|login|session)(?=\b|[_0-9])|token|username|account|authorization|cookie|api[-_ ]?key|passkey|secret|credential|sessionid|[a-z0-9_-]{28,}|(?:[a-f0-9]{2}[:-]){4}|[\x00-\x08\x0B-\x1F\x7F\u202a-\u202e\u2066-\u2069]/iu;
const secretPrefix = /(?:^|[^\p{L}])(?:basic|bearer|password|passcode|pin|auth|user|key|code|id|login|session|(?:auth|access|refresh|api)?[-_ ]?token|username|account|authorization|cookie|api[-_ ]?key|passkey|secret|credentials?|session[-_ ]?id)\s*[:=]?\s*$/iu;

// Media pairs like English/Hindi and DV/HDR10+ are labels. Suppress addresses, credentials and route
// fragments without treating "Secret.Garden" as a secret or the add-on name "DebridAccount" as an account.
const address = /[@?\\]|\bwww\.|(?:magnet|data|file|https?|ftp):|(?:^|&)[\w.-]+\s*=|:\/\/|%2f|%3a|[a-z0-9_-]{28,}|(?:[a-f0-9]{2}[:-]){4}/iu;
const credential = /(?:^|[^\p{L}])(?:basic|bearer|pass(?:word|code|key)|(?:auth|access|refresh|api)?[-_ ]?token|username|authorization|cookie|api[-_ ]?key|credentials?|session[-_ ]?id)(?!\p{L})|\b(?:pin|auth|user|key|code|id|login|session|secret|account|sig(?:nature)?|expires|query)\s*[:=]/iu;

function hasLocation(line: string) {
  if (address.test(line)) return true;
  // Bound work per token, including on a long dotted release name.
  return line.includes("/") && line.split(/\s+/).some(word => {
    const slash = word.indexOf("/");
    if (slash < 0 || word === "/") return false;
    return !slash || slash !== word.lastIndexOf("/") || /(?:\.[a-z]{2,}|localhost|:\d{1,5})$/i.test(word.slice(0, slash));
  });
}

/** Keep the add-on's layout. Check decoded text before HTML escaping and before building spoken labels. */
export function sourceText(stream: Stream, withFile = false) {
  let skipNext = false;
  function field(raw: unknown) {
    return plainDisplayText(raw).split("\n").filter(line => {
      if (!line.trim()) return true;
      const skip = skipNext;
      skipNext = secretPrefix.test(line);
      return !skip && !skipNext && !hasLocation(line) && !credential.test(line);
    }).join("\n").trim();
  }
  const [name, title, description] = [stream.name, stream.title, stream.description].map(field);
  const label = name || title;
  const details = new Set([title, description]);
  details.delete(label);
  details.delete("");
  const text = [...details].join("\n");
  const file = withFile && !skipNext ? sourceLines([], stream.behaviorHints?.filename)[0] : undefined;
  return { label, description: text, file: file && file !== label && !text.split("\n").includes(file) ? file : undefined };
}

export function sourceLines(values: unknown[], filename?: string) {
  const lines = new Set<string>();
  let skipNext = false;
  for (let i = 0; i <= values.length; i++) {
    const literal = i === values.length;
    const value = literal ? filename : values[i];
    if (typeof value !== "string" || !value.trim()) continue;
    for (const raw of value.split(/\r\n?|\n|\u2028|\u2029/)) {
      const line = raw.trim();
      if (!line) continue;
      // Screen the original and the readable form before inserting trusted bidi controls.
      // Keep the cross-field credential guard even when the next value is the filename.
      const label = literal ? line : plainDisplayText(line).trim();
      const skip = skipNext;
      skipNext = secretPrefix.test(line) || secretPrefix.test(label);
      if (!skip && !skipNext && line.length <= 360 && label && label.length <= 360 &&
          !unsafe.test(line) && !unsafe.test(label)) lines.add(isolateDisplayText(label));
      if (lines.size === 12) return [...lines];
    }
  }
  return [...lines];
}

export function relatedTitles(item: MetaItem, choices: MetaItem[], exclude: readonly MetaItem[] = [], limit = 24) {
  const seen = new Set([filmKey(item), ...exclude.map(filmKey)]);
  return choices.filter(row => {
    if (!row || isSchedule(row) || row.type !== item.type || !row.name?.trim() || !row.id ||
        /[\u0000-\u001f\u007f\ud800-\udfff/\\?#@=]/u.test(row.id) || seen.has(filmKey(row))) return false;
    seen.add(filmKey(row));
    return true;
  }).slice(0, limit);
}

export type SeasonExtras = { images: Map<number, string>; ratings: Map<number, string> };
export type MovieGroup = { name: string; parts: MetaItem[]; active: string };
export function rating(value: unknown): string {
  if (typeof value !== "number" && !(typeof value === "string" && /^\d{1,2}(\.\d+)?$/.test(value))) return "";
  const n = Number(value);
  return n > 0 && n <= 10 ? n.toFixed(1) : "";
}

const art = (path: unknown, size = "w342") => typeof path === "string" && /^\/[a-zA-Z0-9_-]+\.(jpg|png|webp)$/.test(path)
  ? "https://image.tmdb.org/t/p/" + size + path : undefined;
const valid = (id: unknown): id is number => typeof id === "number" && Number.isSafeInteger(id) && id > 0;

export function movieGroup(data: unknown, current: number): MovieGroup | null {
  type Part = { id: number; title: string; release_date: string; poster_path: string; backdrop_path?: string; adult?: boolean };
  const metadata = data as { name?: unknown; parts?: Part[] } | null;
  if (!Array.isArray(metadata?.parts)) return null;
  const seen = new Set<number>();
  const parts = metadata.parts.filter(row => {
    if (!valid(row?.id) || seen.has(row.id) || row.adult || typeof row.title !== "string" || !row.title.trim() ||
        !row.release_date || !episodeHasAired({ id: String(row.id), released: row.release_date })) return false;
    seen.add(row.id);
    return true;
  }).sort((a,b) => a.release_date.localeCompare(b.release_date)).map(part => ({
    type: "movie", id: "tmdb:" + part.id, name: part.title, poster: art(part.poster_path), background: art(part.backdrop_path, "w500"),
  }));
  if (parts.length < 2 || !seen.has(current)) return null;
  return { parts, active: "tmdb:" + current,
    name: typeof metadata.name === "string" && metadata.name.trim() || "Collection" };
}

/** Only opened drawers use this optional metadata path. The detail catalogue stays usable without a token. */
export function browseCatalog(model: PlayerBrowse, signal: AbortSignal) {
  const token = () => {
    const value = model.metadataKey();
    return typeof value === "string" ? value.trim() : "";
  };
  const key = token();
  const movie = model.item.type === "movie", kind = movie ? "movie" : "tv";
  const same = () => !signal.aborted && model.current() && key === token();
  const read = async (path: string) => {
    if (!key || !same()) return null;
    try {
      const reply = await fetch("https://api.themoviedb.org/3/" + path, {
        headers: { Authorization: "Bearer " + key }, signal, redirect: "error", credentials: "omit", referrerPolicy: "no-referrer",
      });
      if (!same() || !reply.ok) return null;
      const body = JSON.parse(await readProviderText(reply, signal));
      return same() ? body : null;
    } catch { return null; }
  };
  const find = async () => {
    const id = model.item.id, direct = /^tmdb:(?:(movie|tv|series):)?([1-9]\d{0,9})$/.exec(id);
    if (direct && (!direct[1] || (direct[1] === "movie") === movie)) return Number(direct[2]);
    if (!/^tt\d{5,12}$/.test(id)) return null;
    const hits = (await read("find/" + id + "?external_source=imdb_id"))?.[kind + "_results"];
    return Array.isArray(hits) && hits.length === 1 && valid(hits[0]?.id) ? hits[0].id as number : null;
  };
  const guide = movie && same() ? filmOrder(model.item, model.releaseOrder, model.watchedMovies) : null;
  const id = guide ? Promise.resolve(null) : find();
  const info = id.then(n => n ? read(kind + "/" + n) : null);
  return {
    guide,
    async group() {
      if (guide) return same() ? guide : null;
      const n = await id, meta = await info;
      const collection = meta?.belongs_to_collection?.id;
      if (!movie || !n || meta?.id !== n || !valid(collection)) return null;
      const data = await read("collection/" + collection);
      return same() && data?.id === collection ? movieGroup(data, n) : null;
    },
    async resolve(item: MetaItem): Promise<MetaItem | null> {
      if (guide) return same() && item.type === "movie"
        ? guide.parts.find(part => part.id === item.id) ?? null : null;
      const number = /^tmdb:([1-9]\d{0,9})$/.exec(item.id)?.[1];
      if (!number) return null;
      const details = await read("movie/" + number + "/external_ids");
      if (!same() || details?.id !== Number(number)) return null;
      return /^tt\d{5,12}$/.test(details.imdb_id) ? { ...item, id: details.imdb_id } : item;
    },
    async posters() {
      const n = await id, meta = await info;
      const images = new Map<number, string>();
      if (!movie && n && same() && meta?.id === n && Array.isArray(meta.seasons)) {
        for (const season of meta.seasons) {
          const image = art(season?.poster_path);
          if (image && Number.isSafeInteger(season.season_number)) images.set(season.season_number, image);
        }
      }
      const background = !movie && n && same() && meta?.id === n ? art(meta.backdrop_path, "w500") : undefined;
      return { images, background };
    },
    async season(season: number) {
      const extras: SeasonExtras = { images: new Map(), ratings: new Map() };
      const n = await id;
      if (!n || movie || !Number.isSafeInteger(season) || season < 0) return extras;
      const data = await read("tv/" + n + "/season/" + season);
      if (!same() || data?.season_number !== season || !Array.isArray(data.episodes)) return extras;
      for (const episode of data.episodes) {
        if (!valid(episode?.episode_number) || episode.season_number !== season) continue;
        const image = art(episode.still_path, "w500"), score = rating(episode.vote_average);
        if (image) extras.images.set(episode.episode_number, image);
        if (score) extras.ratings.set(episode.episode_number, score);
      }
      return extras;
    },
  };
}
