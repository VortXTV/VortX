import { captureMetadataScope } from "./addonOrder";
import { calendarPreferences, reconcileCalendar, releaseInstallation, releaseTitle, type ReleaseSlot } from "./episodeAlerts";
import { liveLocks } from "./liveLocks";
import { isolateDisplayText, plainDisplayText } from "./displayText";
import { object, releaseWithheld, withholdRelease } from "./liveMultiviewPolicy";
import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { episodeHasAired, isSchedule, seriesEpisodes } from "./series";
import { installedUrls, nativeWatchlistItems, savedPosterItems } from "./store";
import type { Addon, MetaItem, Video } from "./types";
import { sessionOwner } from "./vault";
import { historyId } from "./watchHistoryFile";

type Evidence = { at: number; tier: "HD" | "4K"; grant: string; source: string };
type Listing = {
  slot: ReleaseSlot; provider: string; id: string; type: string; kind: string; region?: string;
  name: string; description: string; video?: Pick<Video, "id" | "season" | "episode" | "title">;
};
export type Release = Listing & { day: string; providerName: string; proof?: Evidence };
type Group = { releases: Listing[]; detail: boolean; proof: Map<string, Evidence> };
type Fields = Record<string, unknown>;

// This index lives for one uninterrupted viewer and installation generation.
// Keep only fields needed by the calendar, never links, playable rows or artwork.
let generation: ReturnType<typeof captureMetadataScope>;
const groups = new Map<string, Group>();
const lifetime = 15 * 60_000;
const MAX_EVENTS = 4096;
let size = 0;
function current() {
  if (generation?.() && calendarPreferences()) return generation;
  generation = undefined;
  groups.clear();
  size = 0;
}

export function localDay(at: number) {
  const d = new Date(at);
  return [String(d.getFullYear()).padStart(4, "0"), String(d.getMonth() + 1).padStart(2, "0"),
    String(d.getDate()).padStart(2, "0")].join("-");
}

// Calendar arithmetic uses civil dates. UTC here indexes the grid only. Bare
// dates stay in their original column even when the viewer changes zones.
export function period(day: string, month: boolean, offset = 0) {
  const d = new Date(day + "T00:00:00Z");
  if (month) d.setUTCMonth(d.getUTCMonth() + offset, 1);
  else d.setUTCDate(d.getUTCDate() - (d.getUTCDay() + 6) % 7 + offset * 7);
  const start = d.getTime();
  const length = month ? new Date(Date.UTC(d.getUTCFullYear(), d.getUTCMonth() + 1, 0)).getUTCDate() : 7;
  return Array.from({ length }, (_, i) => new Date(start + i * 86_400_000).toISOString().slice(0, 10));
}

const safe = (value: unknown, max = 256) => typeof value === "string" && value.length <= max &&
  !/[\p{Cc}\p{Cf}\uD800-\uDFFF]|:\/\/|(?:token|api[_-]?key|password)=/iu.test(value) ? value.trim() : "";
const label = (value: unknown, max = 256) =>
  isolateDisplayText(safe(plainDisplayText(safe(value, max)), max));
const text = (value: unknown) => typeof value === "string" ? label(value.replace(/\s+/g, " "), 4096) : "";
const region = (row: Fields) => {
  const values = [row.releaseRegion, row.releaseCountry, row.release_region, row.release_country]
    .filter(value => value != null).map(value => safe(value, 2).toUpperCase());
  return values.every(value => value === values[0]) && /^[A-Z]{2}$/.test(values[0]) ? values[0] : undefined;
};
function when(row: Fields, keys: string[]): number | string | undefined {
  const values = keys.filter(key => row[key] != null).map(key => {
    const date = safe(row[key], 48);
    if (!date || !episodeHasAired({ id: "", released: date }, Infinity) ||
        /[+-](?:14:(?!00)|1[5-8]:)/.test(date)) return;
    return date.length === 10 ? date : Date.parse(date);
  });
  return values.every(value => value === values[0]) ? values[0] : undefined;
}

const stages: [string, string[]][] = [
  ["Theatrical", ["theatricalReleaseDate", "theatrical_release_date", "theatricalRelease"]],
  ["Digital", ["digitalReleaseDate", "digital_release_date"]],
  ["Physical", ["physicalReleaseDate", "physical_release_date"]],
  ["Home release", ["homeReleaseDate", "home_release_date", "homeRelease"]],
];

function validTitle({ id, type }: MetaItem) {
  if ((type !== "series" && type !== "movie") || !historyId(id)) return false;
  if (/^(?:imdb:|tt\d)/i.test(id)) return /^(?:imdb:)?tt(?!0+$)\d{1,10}$/i.test(id);
  if (/^(?:tmdb|tvdb):/i.test(id)) {
    const match = /^(?:tmdb|tvdb):(?:(movie|series|tv|show):)?[1-9]\d{0,9}$/i.exec(id);
    return !!match && (!match[1] || (match[1].toLowerCase() === "movie") === (type === "movie"));
  }
  return !/^(?:kitsu|anilist|mal|anidb):/i.test(id) || /^[a-z]+:[1-9]\d{0,9}$/i.test(id);
}

function consistent(item: MetaItem, fields: Fields, video?: Video) {
  if (fields !== (item as unknown as Fields) && releaseWithheld(fields)) return false;
  for (const row of [fields, fields.behaviorHints, fields.behavior_hints, fields.behaviourHints, fields.behaviour_hints]) {
    if (row == null) continue;
    if (typeof row !== "object" || Array.isArray(row)) return false;
    for (const [name, value] of Object.entries(row)) {
      const key = name.toLowerCase().replace(/[\s_.-]/g, "");
      if (/^(?:is)?trailer$/.test(key) && value !== false) return false;
      if (/^(?:seriesid|parentid|showid|metaid|titleid)$/.test(key) && value !== item.id) return false;
      if (video && ((/^(?:episodeid|videoid)$/.test(key) && value !== video.id) ||
          (/^season(?:number)?$/.test(key) && value !== video.season) ||
          (/^episode(?:number)?$/.test(key) && value !== video.episode))) return false;
    }
  }
  return true;
}

const mediaKey = (video?: Video) => video ? JSON.stringify([video.id, video.season, video.episode]) : "title";

function project(item: MetaItem, provider: string, installation: string, title: string, permits: (v: unknown) => boolean) {
  const releases: Listing[] = [];
  const { type, id } = item;
  const name = safe(item.name, 512);
  if (!name || !label(name, 512) || isSchedule(item) || !permits(item) || !consistent(item, item as unknown as Fields) || /^rumou?red$/i.test(safe((item as unknown as Fields).status))) return releases;
  if (type === "movie" && item.videos != null && (!Array.isArray(item.videos) ||
      item.videos.some(v => !v || isSchedule({ type, ...v }) || !permits(v) ||
        !consistent(item, v as unknown as Fields)))) return releases;
  const add = (kind: string, fields: Fields, keys: string[], video?: Video) => {
    const date = when(fields, keys);
    if (date === undefined) return;
    const territory = region(fields);
    const key = canonicalJSONHashSync([provider, title, kind, mediaKey(video), territory ?? null], "calendar-release-v1");
    const slot = { key, installation, title, when: date };
    const description = text(fields.overview) || text(fields.description) || text(item.description);
    releases.push({ slot, provider, type, id, kind, name, region: territory, description,
      video: video && { id: video.id, season: video.season, episode: video.episode, title: label(video.title || video.name) } });
  };
  const fields = item as unknown as Fields;
  const dates = ["released", "releaseDate", "release_date", ...(type === "series" ? ["first_air_date"] : [])];
  if (!dates.some(key => fields[key] != null)) dates.push("releaseInfo");
  add(type === "series" ? "Series premiere" : "Movie", fields, dates);
  if (type === "movie") {
    for (const [kind, keys] of stages) add(kind, fields, keys);
  } else if (Array.isArray(item.videos) && item.videos.length <= MAX_EVENTS) {
    const originals = new Map(item.videos.map(v => [v?.id, v]));
    for (const video of seriesEpisodes(id, item.videos, "original")) {
      const original = originals.get(video.id);
      if (!original || !video.season || !video.episode || !historyId(video.id) ||
          (video.id.includes(":") && video.id !== id + ":" + video.season + ":" + video.episode &&
            !(video.season === 1 && video.id === id + ":" + video.episode)) ||
          !consistent(item, original as unknown as Fields, video) ||
          isSchedule({ type, ...original }) || !permits(original)) continue;
      add("Episode", original as unknown as Fields, ["released"], video);
    }
  }
  return releases;
}

function providerKey(addon: Addon) {
  return canonicalJSONHashSync([addon.transportUrl, addon.manifest.id, addon.manifest.version ?? null], "release-provider-v1");
}

// Observe vetoes before catalogue deduplication. A sparse repeat can withdraw a
// slot even though it never produces a poster. Never learn a new date here.
export function retireReleases(addon: Addon, type: string, rows: readonly unknown[], envelope: unknown) {
  const denied = new Map<string, MetaItem>();
  const withdrawn = releaseWithheld(envelope);
  for (const raw of rows) {
    if (!object(raw) || raw.type !== type || typeof raw.id !== "string" ||
        (!withdrawn && !releaseWithheld(raw))) continue;
    const item = { type, id: raw.id, name: "" };
    if (validTitle(item)) {
      withholdRelease(item);
      denied.set(raw.id, item);
    }
  }
  if (denied.size) rememberReleases(addon, [...denied.values()]);
  return denied;
}

/** Called only from an admitted Home render or the original Detail response.
 * Sparse summaries cannot replace Detail. An explicit provider withdrawal
 * retires the whole title, including reminders from an earlier session. */
export function rememberReleases(addon: Addon, items: MetaItem[], detail = false) {
  if (!calendarPreferences() || !addon.manifest.id?.trim() || !items.some(item => item.type === "series" || item.type === "movie")) return;
  const grant = current() ?? (generation = captureMetadataScope());
  const locks = liveLocks();
  if (!grant?.(addon.transportUrl) || !locks.available) return;
  const permits = locks.forSource(addon);
  const provider = providerKey(addon), installation = releaseInstallation(addon.transportUrl);
  const updates = new Map<string, ReleaseSlot[] | null>(), previous = new Set<string>();
  for (const item of items) {
    if (!validTitle(item)) continue;
    const title = releaseTitle(item), key = provider + title;
    const prior = groups.get(key);
    const withdrawn = releaseWithheld(item);
    if (updates.get(title) === null || (prior?.detail && !detail && !withdrawn)) continue;
    const releases = withdrawn ? [] : project(item, provider, installation, title, permits);
    if (!releases.length && !prior && !detail && !withdrawn) continue;
    if (!locks.current() || !grant(addon.transportUrl)) return;
    if (prior) { size -= prior.releases.length; groups.delete(key); }
    if (prior && !detail) for (const row of prior.releases) previous.add(row.slot.key);
    updates.set(title, withdrawn ? null : releases.map(r => r.slot));
    if (!releases.length) continue;
    const proof = new Map<string, Evidence>();
    if (prior?.proof.size) for (const row of releases) {
      const media = mediaKey(row.video), known = prior.proof.get(media);
      if (known) proof.set(media, known);
    }
    groups.set(key, { releases, detail, proof });
    size += releases.length;
    while (size > MAX_EVENTS) {
      const first = groups.keys().next().value!;
      size -= groups.get(first)!.releases.length;
      groups.delete(first);
    }
  }
  if (locks.current() && grant(addon.transportUrl)) reconcileCalendar(installation, updates, detail, previous);
}

function enabledProviders() {
  return new Set(installedUrls("search").map(releaseInstallation));
}

export function calendarRows(addons: Addon[], now = Date.now()): Release[] {
  const grant = current();
  const locks = liveLocks();
  if (!grant || !locks.available) return [];
  const saved = [...savedPosterItems(sessionOwner().session?.account.id), ...nativeWatchlistItems()];
  const titles = new Set(saved.map(releaseTitle));
  const enabled = enabledProviders();
  const consent = calendarPreferences()?.quality;
  const rows: Release[] = [];
  const sources = new Map(addons.map((addon, i) => [providerKey(addon), { addon, i, permits: locks.forSource(addon) }]));
  for (const group of groups.values()) {
    for (const row of group.releases) {
      const source = sources.get(row.provider);
      if (!source || !titles.has(row.slot.title) || !enabled.has(row.slot.installation) ||
          !source.permits(row) || (row.video && !source.permits(row.video))) continue;
      const date = row.slot.when;
      const day = typeof date === "string" ? date : localDay(date);
      const providerName = (label(source.addon.manifest.name, 80) || "Add-on") + " · " + (source.i + 1);
      const id = mediaKey(row.video);
      const evidence = group.proof.get(id);
      if (evidence && (!consent || evidence.grant !== consent || now < evidence.at || now - evidence.at >= lifetime ||
          !enabled.has(evidence.source))) group.proof.delete(id);
      rows.push({ ...row, providerName, day, proof: group.proof.get(id) });
    }
  }
  const time = (r: Release) => typeof r.slot.when === "string" ? -Infinity : r.slot.when;
  return grant() && locks.current() ? rows.sort((a, b) =>
    a.day.localeCompare(b.day) || time(a) - time(b) || a.name.localeCompare(b.name)).map(row => ({ ...row, name: label(row.name, 512) })) : [];
}

/** Capture consent before playback. A later opt-in cannot authorize an earlier
 * play. Only the player's measured dimensions can supply this short-lived badge. */
export function captureReleaseQuality(addon: Addon, meta: MetaItem, episode?: Video) {
  const grant = current();
  if (!grant?.(addon.transportUrl)) return;
  const key = providerKey(addon) + releaseTitle(meta);
  const group = groups.get(key);
  const id = mediaKey(episode);
  if ((meta.type === "series") !== !!episode || !group?.detail ||
      !group.releases.some(row => mediaKey(row.video) === id)) return;
  const consent = calendarPreferences();
  if (!consent?.quality) return;
  const token = consent.quality;
  return (transport: string, outcome: { kind: "played" | "failed"; width?: number; height?: number }) => {
    if (!grant(transport) || !consent.current() || calendarPreferences()?.quality !== token ||
        groups.get(key) !== group || !enabledProviders().has(releaseInstallation(transport))) return;
    const source = releaseInstallation(transport);
    const old = group.proof.get(id);
    if (outcome.kind === "failed") {
      if (old?.source === source) group.proof.delete(id);
      return;
    }
    const { width = 0, height = 0 } = outcome;
    if (!Number.isInteger(width) || !Number.isInteger(height) || width > 16384 || height > 8640 || width < 1280 || height < 720) return;
    const tier = width >= 3840 && height >= 2160 ? "4K" : "HD";
    const at = Date.now();
    if (old?.grant === token && old.at <= at && at - old.at < lifetime && (old.tier === tier || old.tier === "4K")) return;
    group.proof.set(id, { at, source, tier, grant: token });
  };
}
