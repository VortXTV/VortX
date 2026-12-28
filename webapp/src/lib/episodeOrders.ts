import { reliableMetadata } from "./continueView";
import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { titleChoicesRetired } from "./profiles";
import { episodeHasAired } from "./series";
import type { Addon, MetaItem, Video } from "./types";
import { viewerLocal } from "./viewerLocal";
import { MAX_EPISODE, MAX_SEASON } from "./vortxLink";
import { historyId } from "./watchHistoryFile";

export const orderNames = { aired: "Aired", dvd: "DVD", absolute: "Absolute" };
export type Order = keyof typeof orderNames;
const orders = Object.keys(orderNames) as Order[];
type Fields = Record<string, unknown>;
type Place = { id: string; season: number; episode: number; released?: string };
export type EpisodeLink = { order: Order; provider: number[]; other: number[] };
type Saved = Record<string, { revision: string; links: EpisodeLink[] }>;
const maxRows = 10_000, maxBytes = 1_000_000;
const positive = (n: unknown, max: number): n is number => typeof n === "number" && Number.isSafeInteger(n) && n > 0 && n <= max;
const validSeason = (n: unknown): n is number => n === 0 || positive(n, MAX_SEASON);
const object = (value: unknown): value is Fields => !!value && typeof value === "object" && !Array.isArray(value);
const sort = (a: Place, b: Place) => a.season - b.season || a.episode - b.episode;
export const numberLabel = (place: Place) => place.season >= 0 ? "S" + place.season + "E" + place.episode : String(place.episode);

function sourceMatches(fields: Fields, source: Addon, order?: Order) {
  for (const row of [fields, fields.behaviorHints, fields.behavior_hints]) {
    if (row == null) continue;
    if (!object(row)) return false;
    for (const [key, value] of Object.entries(row)) {
      const name = key.replaceAll("_", "").toLowerCase();
      if (/^(?:provider|addon|source)(?:id)?$/.test(name) && value !== source.manifest.id) return false;
      // Manifest IDs can be shared by multiple configured installations. The exact
      // transport is the only installation identity this client can corroborate.
      if (/^(?:(?:provider|addon|source)?(?:installation|install|transport)(?:url|id)?|(?:provider|addon|source|manifest)url|addonbase(?:url)?)$/.test(name) &&
          value !== source.transportUrl) return false;
      if (/^(?:is)?(?:restricted|locked|trailer|blocked|hidden|deleted|retired|disabled|removed|unreleased|unaired|expired|denied)$/.test(name) &&
          value !== false) return false;
      if (/^(?:is)?(?:verified|allowed|enabled|accessible|visible)$/.test(name) && value !== true) return false;
      if (name === "mediatype" && value !== "series" && value !== "episode") return false;
      if (order && (name === "order" || name === "episodeorder") && value !== order) return false;
      const alias = /^(aired|dvd)(season|episode(?:number)?)$/.exec(name);
      if (!alias && name !== "absolutenumber") continue;
      const kind = (alias?.[1] ?? "absolute") as Order;
      if (order && order !== kind) return false;
      const place = alternate(kind, fields, !order);
      if (!place || value !== (alias?.[2] === "season" ? place.season : place.episode)) return false;
    }
  }
  return true;
}

// Missing coordinates mean no alternate record. Conflicting aliases, partial coordinates and
// decimal DVD numbers must never quietly become another episode's integer address.
function coordinate(row: Fields, names: string[]) {
  const values = names.filter(key => key in row).map(key => row[key]);
  return values.every(value => value === values[0]) ? values[0] : null;
}

function alternate(order: Order, row: Fields, inline: boolean): Place | null | undefined {
  const absolute = order === "absolute";
  const season = absolute ? -1 : inline ? coordinate(row, [order + "Season", order + "_season"]) : row.season;
  const episode = absolute ? coordinate(row, ["absoluteNumber", "absolute_number"]) :
    inline ? coordinate(row, [order + "Episode", order + "_episode", order + "EpisodeNumber", order + "_episode_number"]) : row.episode;
  if (inline && episode === undefined && (absolute || season === undefined)) return;
  if (!historyId(row.id) || !positive(episode, MAX_EPISODE) || !absolute && !validSeason(season) ||
      absolute && !inline && ("season" in row || "episode" in row)) return null;
  return { id: row.id, season: season as number, episode, released: row.released as string | undefined };
}

// The progress gate excludes specials. For review only, an explicit special flag
// confirms a listed season-zero record. All other evidence still has to agree.
function reliableEpisode(title: string, raw: Video, video: Video) {
  if (video.season !== 0) return reliableMetadata(title, raw, video);
  const copy = { ...raw } as Video & Fields;
  for (const key of ["behaviorHints", "behavior_hints"]) {
    if (object(copy[key])) copy[key] = { ...copy[key] };
  }
  let special: unknown;
  for (const layer of [copy, copy.behaviorHints, copy.behavior_hints]) {
    if (!object(layer)) continue;
    for (const [key, value] of Object.entries(layer)) {
      if (!/^(?:is_?)?special$/i.test(key)) continue;
      if (typeof value !== "boolean" || special !== undefined && value !== special) return false;
      special = value;
      delete layer[key];
    }
  }
  return reliableMetadata(title, copy, video);
}

function unique(rows: Place[]) {
  return new Set(rows.map(row => row.id.toLowerCase())).size === rows.length &&
    new Set(rows.map(numberLabel)).size === rows.length;
}

function ownedId(title: string, row: Place) {
  if (!historyId(row.id) || row.id.toLowerCase() === title.toLowerCase()) return false;
  if (row.id.includes(":")) return row.id === title + ":" + (row.season >= 0 ? row.season + ":" : "") + row.episode ||
    row.season === 1 && row.id === title + ":" + row.episode;
  return !/^(?:tt\d+|imdb|tmdb|tvdb|anilist|kitsu|mal|anidb)$/i.test(row.id);
}

function inventory(meta: MetaItem, videos: Video[], source: Addon, installed: Addon[],
  ambiguous: ReadonlySet<string>, live: WeakSet<Video>) {
  const { id, videos: raw } = meta;
  const { manifest, transportUrl } = source;
  if (meta.type !== "series" || !historyId(id) || !Array.isArray(raw) || !raw.length || raw.length > maxRows ||
      videos.length !== raw.length || ambiguous.size || !historyId(manifest?.id) || !/^https:\/\/\S+$/i.test(transportUrl) ||
      !installed.includes(source) || installed.filter(item => item.transportUrl === transportUrl).length !== 1 ||
      !reliableMetadata(id, meta) || !sourceMatches(meta as unknown as Fields, source)) return;
  const groups = (meta as MetaItem & { episodeOrders?: unknown }).episodeOrders;
  // Most listings supply only the provider order. Do not construct another copy of a
  // long catalogue, even transiently, unless the response declares an alternate.
  if (groups === undefined && !raw.some(row => object(row) && ("airedSeason" in row || "aired_season" in row ||
      "dvdSeason" in row || "dvd_season" in row || "absoluteNumber" in row || "absolute_number" in row))) return;
  const provider: (Video & Place)[] = [];
  const alternatives: Record<Order, Place[]> = { aired: [], dvd: [], absolute: [] };
  for (const [index, video] of videos.entries()) {
    const row = raw[index];
    if (!object(row) || !video || row.id !== video.id || row.season !== video.season || row.episode !== video.episode ||
        row.released !== video.released || !reliableEpisode(id, row, video) || !sourceMatches(row, source) ||
        live.has(video) || !episodeHasAired(video, Infinity)) return;
    if (!episodeHasAired(video)) continue;
    if (!validSeason(video.season) || !positive(video.episode, MAX_EPISODE) || !ownedId(id, video as Place)) return;
    provider.push(video as Video & Place);
    for (const order of orders) {
      const place = alternate(order, row, true);
      if (place === null) return;
      if (place) alternatives[order].push(place);
    }
  }
  if (!provider.length || !unique(provider)) return;
  provider.sort(sort);
  const identities = new Map(provider.map(v => [v.id.toLowerCase(), v.id]));
  // A future episode still owns its ID. A second listing cannot make that ID
  // available for a different provider episode.
  const allIds = new Set(videos.map(video => video.id.toLowerCase()));
  const declared = new Set<Order>();
  if (groups !== undefined) {
    if (!Array.isArray(groups) || groups.length > orders.length) return;
    for (const group of groups) {
      if (!object(group) || group.seriesId !== id ||
          !reliableMetadata(id, group as unknown as MetaItem) || !Array.isArray(group.videos) ||
          !group.videos.length || group.videos.length > maxRows) return;
      const order = group.order as Order;
      if (!orders.includes(order) || declared.has(order) || !sourceMatches(group, source, order)) return;
      declared.add(order);
      const rows: Place[] = [];
      for (const row of group.videos) {
        if (!object(row) || !sourceMatches(row, source, order)) return;
        const place = alternate(order, row, false);
        if (!place || !episodeHasAired(place)) return;
        const episode: Video = { ...row, id: place.id };
        if (!reliableEpisode(id, episode, episode)) return;
        const shared = identities.get(place.id.toLowerCase());
        if (shared ? place.id !== shared : allIds.has(place.id.toLowerCase()) || !ownedId(id, place)) return;
        rows.push(place);
      }
      const inline = alternatives[order];
      if (inline.length && JSON.stringify(inline.sort(sort)) !== JSON.stringify(rows.sort(sort))) return;
      alternatives[order] = rows;
    }
  }
  const available = orders.filter(order => alternatives[order].length);
  if (!available.length) return;
  for (const order of available) if (!unique(alternatives[order].sort(sort))) return;
  // Bind each ordinal to the complete, sorted pair of inventories. Display names and plot
  // text are deliberately absent. A changed installation, record or address invalidates it.
  const snapshot = JSON.stringify([id, meta.releaseInfo, manifest.id, transportUrl,
    provider.map(v => [v.id, v.season, v.episode, v.released]), alternatives]);
  const sourceName = typeof manifest.name === "string" && /^[\p{L}\p{N}][\p{L}\p{N} -]{0,39}$/u.test(manifest.name) &&
    !/(?:token|password|secret|key|[A-Za-z\d]{20})/i.test(manifest.name) ? manifest.name : "Metadata add-on";
  return { snapshot, provider, available, alternatives, identities,
    sourceName: sourceName + " · Add-on " + (installed.indexOf(source) + 1) };
}

function shape(link: EpisodeLink) {
  const valid = (side: number[]) => Array.isArray(side) && side.length && side.length <= maxRows &&
    side.every((n, i) => Number.isSafeInteger(n) && n >= 0 && n < maxRows && (!i || side[i - 1] < n));
  return object(link) && Object.keys(link).length === 3 && orders.includes(link.order) && valid(link.provider) &&
    valid(link.other) && (link.provider.length === 1 || link.other.length === 1);
}

function decode(text: string | null): Saved | null {
  if (text === null) return {};
  if (text.length > maxBytes) return null;
  try {
    const saved: Saved = JSON.parse(text);
    if (!object(saved)) return null;
    for (const [title, value] of Object.entries(saved)) {
      if (!/^[a-f0-9]{64}$/.test(title) || !object(value) || Object.keys(value).length !== 2 ||
          typeof value.revision !== "string" || !/^[a-f0-9]{64}$/.test(value.revision) ||
          !Array.isArray(value.links) || !value.links.length || !value.links.every(shape)) return null;
    }
    return saved;
  } catch { return null; }
}

/** Local presentation only. No IDs, provider routes, episode text or history in storage. */
export function episodeOrders(meta: MetaItem, videos: Video[], source: Addon, installed: Addon[],
  ambiguous: ReadonlySet<string>, live: WeakSet<Video>, admitted: () => boolean) {
  const viewer = viewerLocal("episode-links");
  if (!viewer || !admitted()) return;
  const { key } = viewer;
  const describe = () => inventory(meta, videos, source, installed, ambiguous, live);
  const data = describe();
  if (!data) return { unavailable: true as const };
  const { snapshot, provider, alternatives, available, identities, sourceName } = data;
  const title = canonicalJSONHashSync([key, viewer.slot, meta.id], "episode-links-title-v1");
  const revision = canonicalJSONHashSync([title, snapshot], "episode-links-inventory-v1");
  const indexes = new Map<Video, number>(provider.map((video, index) => [video, index]));
  const known = new Map(available.map(order => [order, new Set(alternatives[order].map(row => row.id))]));
  let raw: string | null;
  try { raw = localStorage.getItem(key); } catch { return; }
  const saved = decode(raw);
  const record = saved?.[title];
  let retired = false;
  function current() {
    try {
      if (!retired && !titleChoicesRetired(key) && localStorage.getItem(key) === raw && viewer!.current() && admitted()) {
        const now = describe();
        if (now?.snapshot === snapshot && now.provider.every((row, i) => provider[i] === row)) return true;
      }
    } catch { /* Refuse unreadable choices, stale viewers and replaced evidence. */ }
    retired = true;
    return false;
  }
  function agrees(link: EpisodeLink) {
    const rows = alternatives[link.order];
    if (!shape(link) || link.provider.some(n => !provider[n]) || link.other.some(n => !rows[n])) return false;
    // An explicit coordinate on this very record establishes its identity, never a
    // suggestion to pair it with another record or to silently add it to a group.
    const shared = link.provider.some(n => known.get(link.order)?.has(provider[n].id)) ||
      link.other.some(n => identities.has(rows[n].id.toLowerCase()));
    return !shared || link.provider.length === 1 && link.other.length === 1 &&
      provider[link.provider[0]].id === rows[link.other[0]].id;
  }
  const owners = new Map<string, EpisodeLink>();
  function index(links: EpisodeLink[]) {
    owners.clear();
    for (const link of links) {
      if (!agrees(link)) return false;
      for (const side of ["provider", "other"] as const) for (const n of link[side]) {
        const address = link.order + side + n;
        if (owners.has(address)) return false;
        owners.set(address, link);
      }
    }
    return true;
  }
  let stale = !!record && (record.revision !== revision || !index(record.links));
  if (stale) owners.clear();
  let links = !stale && record ? record.links : [];
  const owner = (order: Order, side: "provider" | "other", i: number) => retired ? undefined : owners.get(order + side + i);
  function label(video: Video) {
    const i = indexes.get(video);
    if (i === undefined || retired) return "";
    return available.flatMap(order => {
      const link = owner(order, "provider", i);
      return link ? [orderNames[order] + " " + link.other.map(n => numberLabel(alternatives[order][n])).join(", ")] : [];
    }).join(" · ");
  }
  function change(action: "add" | "remove" | "reset", link?: EpisodeLink) {
    if (!saved || !["add", "remove", "reset"].includes(action) || !current() || (stale && action !== "reset")) return false;
    if (action === "add" && (!link || !agrees(link) || link.provider.some(n => owner(link.order, "provider", n)) ||
        link.other.some(n => owner(link.order, "other", n)))) return false;
    if (action === "remove" && (!link || !links.includes(link))) return false;
    const next = action === "reset" ? [] : action === "remove" ? links.filter(item => item !== link) : [...links, link!];
    const result = { ...saved };
    if (next.length) result[title] = { revision, links: next };
    else delete result[title];
    try {
      const text = Object.keys(result).length ? JSON.stringify(result) : null;
      if ((text && text.length > maxBytes) || !current()) return false;
      if (text) localStorage.setItem(key, text);
      else localStorage.removeItem(key);
      raw = text;
      if (!current()) return false;
      stale = false;
      links = next;
      return index(links);
    } catch { return false; }
  }
  if (!current()) return;
  return { unavailable: false as const, sourceName, provider, alternatives, available, key, current, owner, agrees,
    change, label, get stale() { return stale; }, invalid: !saved, hasLinks: () => stale || links.length > 0 };
}

export type Numbering = NonNullable<ReturnType<typeof episodeOrders>>;
