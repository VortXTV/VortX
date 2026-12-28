// The Live TV guide and memory for the web client, ported from Apple (LiveGuide.swift, LiveTVPreferences.swift) and
// Android (LiveGuide.kt, LiveTVPreferences.kt) with the same rules, limits and storage keys. No DOM here, so
// liveGuide.test.mjs runs it under plain node.
//
// The guide: channels down the side, a few hours of programmes across, built from the schedule each live channel's
// add-on publishes in its meta (`videos`, one per programme, `released` = start).
//
// The memory, per profile and on this device only: favourite channels, the last ten channels opened (and so the
// previous channel), and reminders that show as a banner in the app (never a browser notification). The owner
// profile uses the same key in every account, so sign-out and another account adopting the browser forget it all
// (account.ts), and a deleted profile's memory goes with it (profiles.ts).

import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { readStrictJson } from "./themeJson";
import { hideStation, stationAllowed } from "./liveMultiviewPolicy";
import type Hls from "hls.js";
import type { MetaItem, Video } from "./types";

/** Add-ons label live content in several ways; exact tokens, any case (Apple `LiveTypes`). */
export const LIVE_TYPES: ReadonlySet<string> = new Set([
  "tv", "channel", "channels", "events", "event", "sport", "sports", "live", "linear", "iptv",
]);

export function isLiveType(type: string | undefined): boolean {
  return !!type && LIVE_TYPES.has(type.toLowerCase());
}

export interface LiveGuideChannel {
  id: string;
  type: string;
  name: string;
  logo?: string;
  /** The add-on's manifest address, so the guide can ask that add-on for the channel's schedule. */
  addonBase: string;
  /** Opaque station identity. Only an unambiguous listing has a legacy alias. */
  stationKey: string;
  legacyKey?: string;
  providerNumbers?: number[];
  /** A station can occur in several groups of the same installed playlist. */
  groups?: Map<string, { name: string; logo?: string; eventChannel: boolean }>;
  eventChannel?: boolean;
  /** Conflicting names in one group cannot establish a unique backup. */
  ambiguousStation?: boolean;
  noSchedule?: boolean;
  recordingDenied?: boolean;
}

export type LiveAlternative = { key: string; label: string; detail: string; primary: boolean; open(): boolean };

/** A lookup presents only a label and a guarded route action. It never prepares a stream. */
export interface LiveChannelLookup {
  (step: -1 | 1): { label: string; open(): void } | undefined;
  /** The route alone is never authority to query a provider. */
  accepts?: (stationKey: string, transport: string) => boolean;
  allowsSharedSources?: boolean;
  alternatives?: () => LiveAlternative[];
  confirmPlayback?: () => void;
  stationMeta?: (source: string, meta: import("./types").MetaItem) => void;
  panel?: (source: string, playing: () => boolean) => import("./liveStation").LiveStationPanel | undefined;
  watchTime?: (source: string) => import("./liveWatchTime").LiveTimeSink | undefined;
  recording?: (source: string) => import("./liveRecorder").RecordingStation | undefined;
  programme?: (source: string, now: number) => LiveGuideProgramme | null | undefined;
}

export interface LiveGuideProgramme {
  id: string;
  title: string;
  start: number;
  end: number;
  overview?: string;
  estimatedEnd?: boolean;
  ambiguousStart?: boolean;
  /** A complete repeated provider record. Keep the raw slot for permission checks. */
  repeated?: true;
  event?: boolean;
  /** An empty list means incomplete or conflicting provider fields. Never fill it from the title. */
  teams?: string[];
  league?: string;
  occurrence?: { stationKey: string; event: string };
  seriesKey?: string;
  repeat?: boolean;
  recordingDenied?: boolean;
}

// Retain explicit catalogue references only for the original provider row.
// An edited projection or a restored reminder is never a programme identity.
type CatalogueRefs = Record<string, string | number | undefined>;
const programmeLinks = new WeakMap<LiveGuideProgramme, CatalogueRefs>();
export function programmeRefs(row: LiveGuideProgramme) { return programmeLinks.get(row); }

function catalogueRefs(fields: Record<string, unknown>): CatalogueRefs | undefined {
  const refs: CatalogueRefs = {};
  for (const group of [fields, fields.behaviorHints, fields.behavior_hints, fields.rights, fields.permissions]) {
    if (group == null) continue;
    if (typeof group !== "object" || Array.isArray(group)) return;
    for (const [key, value] of Object.entries(group)) {
      const name = key.toLowerCase().replace(/[_-]/g, "");
      if (!/^(?:(?:movie|episode|video|series|show|parent|title|meta|imdb|tmdb|tvdb)id|(?:season|episode)(?:number)?)$/.test(name)) continue;
      if ((typeof value !== "string" && typeof value !== "number") ||
          (typeof value === "string" && value.length > 256) || (name in refs && refs[name] !== value)) return;
      refs[name] = value;
    }
  }
  return refs;
}

export interface LiveGuideWindow {
  start: number;
  end: number;
}

export interface LiveGuideCell {
  programme: LiveGuideProgramme;
  x: number;
  width: number;
}

export type LiveGuideSegment = { kind: "gap"; width: number } | { kind: "cell"; cell: LiveGuideCell };

const MINUTE_MS = 60_000;
const HALF_HOUR_MS = 30 * MINUTE_MS;
export const DEFAULT_PROGRAMME_MS = 60 * MINUTE_MS;
export const MIN_CELL_WIDTH = 24;

/** A channel's identity across the list, the guide and the memory. */
export function channelKey(type: string, id: string): string {
  return `${type}|${id}`;
}

export function keyOf(channel: { type: string; id: string; stationKey?: string }): string {
  return channel.stationKey ?? channelKey(channel.type, channel.id);
}

export function isOn(programme: LiveGuideProgramme, now: number): boolean {
  return programme.start <= now && now < programme.end;
}

/** The last programme's estimated length never authorises a restart. */
export function restartProgramme(list: LiveGuideProgramme[], channelID: string, now: number): LiveGuideProgramme | undefined {
  const current = list.filter(row => isOn(row, now));
  const show = current[0];
  if (current.length !== 1 || typeof show.id !== "string" || !show.id || show.id.trim() !== show.id ||
      show.id === channelID || show.id.toLowerCase() === "null" || show.start <= 0 || show.start % 1000 !== 0 ||
      show.end % 1000 !== 0 || list.filter(row => row.id === show.id).length !== 1 ||
      list.filter(row => row.start === show.end).length !== 1) return;
  return show;
}

export function restartOffset(show: LiveGuideProgramme, first: number, edge: number, now: number): number | undefined {
  if (![first, edge, now].every(Number.isFinite) || !isOn(show, now) || first <= 0 || first > show.start ||
      edge - show.start < 1000 || now < edge || now - edge > 30_000) return;
  return (show.start - first) / 1000;
}

/** Read only the media element that already has access. A playlist time alone cannot prove a seek. */
export function liveDVR(video: HTMLVideoElement, hls: Hls | null, show: LiveGuideProgramme | null, now: number):
  { restart: number | undefined; live: number } | undefined {
  const ranges = video.seekable;
  if (video.readyState < 2 || video.seeking || video.ended || video.error || video.mediaKeys ||
      (video.remote && video.remote.state !== "disconnected") ||
      (video as HTMLVideoElement & { webkitCurrentPlaybackTargetIsWireless?: boolean }).webkitCurrentPlaybackTargetIsWireless ||
      ranges?.length !== 1) return;
  let first = ranges.start(0);
  let edge = ranges.end(0);
  let origin: number;
  if (hls) {
    const details = hls.latestLevelDetails;
    if (!details?.live || !details.fragments.length) return;
    const head = details.fragments[0];
    if (head.programDateTime == null) return;
    origin = head.programDateTime - head.start * 1000;
    let cursor = head.start;
    for (const fragment of details.fragments) {
      if (fragment.cc !== head.cc || fragment.gap || fragment.encrypted || fragment.programDateTime == null ||
          !Number.isFinite(fragment.programDateTime) || !(fragment.duration > 0) ||
          Math.abs(fragment.start - cursor) > 0.1 ||
          Math.abs(fragment.programDateTime - origin - fragment.start * 1000) > 100) return;
      cursor = fragment.start + fragment.duration;
    }
    first = Math.max(first, head.start);
    edge = Math.min(edge, cursor);
  } else {
    const start = (video as HTMLVideoElement & { getStartDate?(): Date }).getStartDate?.();
    if (video.duration !== Infinity || !start) return;
    origin = start.getTime();
  }
  const last = origin + edge * 1000;
  const live = hls?.liveSyncPosition ?? edge - 3;
  if (![origin, first, edge, now, live, video.currentTime].every(Number.isFinite) ||
      first < 0 || live < first || live >= edge || now < last || now - last > 30_000 ||
      video.currentTime < first || video.currentTime > edge) return;
  const offset = show ? restartOffset(show, origin + first * 1000, last, now) : undefined;
  return { restart: offset === undefined ? undefined : first + offset, live };
}

/** Fold accents for local search. Neither the query nor provider fields are ever search requests. */
export function guideText(text: string): string {
  // Fold common Latin accents, preserving vowel signs and voicing marks in other scripts.
  return text.normalize("NFD").replace(/[\u0300-\u036f]/g, "").normalize("NFC").toLowerCase().trim();
}

export const matchupDelimiter = /\s+v(?:s)?\.?\s+/i;

// Only titles and explicit categories are signals. An overview can mention a match in passing.
const eventWords = /\b(?:sports?|esports?|deportes?|desporto|sportivi|sportif|sportarten|football|futbol|futebol|fussball|fußball|calcio|soccer|cricket|rugby|tennis|basketball|baseball|golf|hockey|boxing|motorsport|grand prix|formula 1|premier league|champions league|world cup|nba|nfl|nhl|olympics|concerts?|live events?|eventos en vivo|evenements en direct)\b|体育|體育|スポーツ|رياضة|खेल/u;
const bulletin = /\b(?:news|headlines|bulletin|noticias|notizie|nachrichten|actualites|highlights|roundup)\b|新闻|新聞|ニュース/u;

// Explicit news categories veto the station or another positive tag, in either order.
// With no evidence on a programme, the station may supply its category.
export function eventTag(row: object, ...labels: unknown[]): boolean | undefined {
  const data = row as Record<string, unknown>;
  let match: boolean | undefined;
  for (const field of [data.category, data.categories, data.genre, data.genres, data["group-title"], data.type, ...labels]) {
    if (field == null) continue;
    for (const value of Array.isArray(field) ? field : [field]) {
      if (typeof value !== "string") continue;
      const label = guideText(value);
      if (bulletin.test(label)) return false;
      if (eventWords.test(label) || /^events?$/.test(label)) match = true;
    }
  }
  return match;
}

export function hasEventTag(item: MetaItem, category?: string): boolean {
  const genres = Array.isArray(item.links) ? item.links.filter(link => typeof link?.category === "string" &&
    link.category.toLowerCase() === "genre").map(link => link.name) : [];
  return eventTag(item, category, item.name, genres) === true;
}

/** Check only exposed response headers. Missing headers never confer rights. */
export function recordingHeaders(read: (key: string) => string | null): boolean {
  try {
    for (const key of ["X-Max-Connections", "X-Max-Streams", "X-Max-Concurrent-Streams", "X-Stream-Limit"]) {
      const limit = read(key);
      if (limit !== null && (!/^\d+$/.test(limit) || !Number.isSafeInteger(Number(limit)) || Number(limit) < 1)) return false;
    }
    for (const key of ["X-No-Record", "X-No-Recording", "X-No-Capture", "X-No-DVR", "X-No-Time-Shift", "X-No-Timeshift",
      "X-No-Playback", "X-DRM", "X-Encrypted", "X-Protected", "X-Copy-Protected", "X-Blocked", "X-Restricted",
      "X-Hidden", "X-Private", "X-Geo-Blocked", "X-Region-Blocked"]) {
      const value = read(key);
      if (value !== null && value.trim().toLowerCase() !== "false") return false;
    }
    return ["X-Recordable", "X-Allow-Recording", "X-Allow-Record", "X-Can-Record", "X-Recording-Allowed", "X-Allow-Capture",
      "X-Can-Capture", "X-Capture-Allowed", "X-Allow-DVR", "X-DVR-Allowed", "X-Allow-Time-Shift", "X-Allow-Timeshift",
      "X-Allow-Playback", "X-Playback-Allowed", "X-Visible", "X-Available"].every(key => {
      const value = read(key);
      return value === null || value.trim().toLowerCase() === "true";
    });
  } catch { return false; }
}

// Preserve refusals on the exact projected object without adding provider fields or storing URLs and headers.
const refusals = new WeakSet<object>();
export function refuseRecording(row: object) { refusals.add(row); }

export function recordingMetadataDenied(text: string, headers: Headers, redirected: boolean): boolean {
  return redirected || !recordingHeaders(key => headers.get(key)) || readStrictJson(text, 12) === undefined;
}

/** Rights metadata can only veto capture. It never grants permission. */
export function recordingDenied(value: unknown): boolean {
  function denied(fields: unknown, depth: number): boolean {
    if (!fields || typeof fields !== "object" || Array.isArray(fields) || depth > 3 || refusals.has(fields)) return true;
    for (const [name, flag] of Object.entries(fields)) {
      const key = name.toLowerCase().replace(/[-_]/g, "");
      if (/^(?:behaviou?rhints|rights|permissions|limits|userinfo)$/.test(key)) {
        if (denied(flag, depth + 1)) return true;
      } else if (/^(?:max(?:imum)?(?:simultaneous|concurrent)?(?:streams|connections|playbacks|decoders)|(?:concurrent|simultaneous)?(?:stream|connection|decoder)limit|concurrentstreams)$/.test(key)) {
        const n = typeof flag === "string" && /^\d+$/.test(flag) ? Number(flag) : flag;
        if (typeof n !== "number" || !Number.isSafeInteger(n) || n < 1) return true;
      } else if (/^(?:is|has)?(?:drm(?:protected)?|(?:copy)?protected|encrypted|private|blocked|notwebready|restricted|hidden|geoblocked|regionblocked|georestricted|regionrestricted)$/.test(key)) {
        if (flag !== false) return true;
      } else if (/^(?:is)?(?:available|visible|availableinregion|allowed)$/.test(key)) {
        if (flag !== true) return true;
      } else if (/^(?:(?:allowed|available|blocked|denied|restricted|excluded)?(?:regions|countries|territories)|(?:geo|region|country)(?:restrictions?|allowlist|blocklist|whitelist|blacklist))$/.test(key)) {
        return true; // No trusted viewer location to evaluate a territorial grant.
      } else if (/^(?:no|disable|disallow)(?:record|recording|timeshift|dvr|capture|playback)$/.test(key)) {
        if (flag !== false) return true;
      } else if (/^(?:is|allow|can)?(?:recordable|record|recording|timeshift|dvr|capture|play|playable|playback|drmfree)(?:allowed|enabled)?$/.test(key)) {
        if (flag !== true) return true;
      } else if (/^(?:contentprotection|keysystems?|widevine|fairplay|playready|clearkey|pssh|licen[cs]eurl)$/.test(key)) return true;
    }
    return false;
  }
  return denied(value, 0);
}

/** Both forms can decline a schedule. Neither grants a metadata request on its own. */
export function scheduleDisabled(item: MetaItem): boolean {
  return item.behaviorHints?.hasScheduledVideos === false ||
    ("hasScheduledVideos" in item && item.hasScheduledVideos === false);
}

interface GuideGroup {
  addonBase: string;
  items: MetaItem[];
  category?: string;
  groupName?: string;
  hasSchedule?: (item: MetaItem) => boolean;
}

export function liveGroupNames(item: MetaItem, fallback?: string): string[] {
  const data = item as unknown as Record<string, unknown>;
  for (const field of [data["group-title"], data.group, data.groups, data.category, data.categories,
    data.genre, item.genres, fallback]) {
    const labels = (Array.isArray(field) ? field : [field]).flatMap(value =>
      typeof value === "string" && value.trim() && !/[\uD800-\uDFFF]/u.test(value) ? [value.trim().normalize()] : []);
    if (labels.length) return labels;
  }
  return [""];
}

/** Unique channels from each live catalog's items, in catalog order. */
export function channelsFrom(groups: GuideGroup[], existing: readonly LiveGuideChannel[] = []): LiveGuideChannel[] {
  const seen = new Map<string, LiveGuideChannel>();
  const result: LiveGuideChannel[] = [];
  const legacy = new Map<string, LiveGuideChannel>();
  for (const original of existing) {
    const copy = { ...original, groups: new Map(original.groups) };
    seen.set(JSON.stringify([copy.addonBase, copy.type, copy.id]), copy);
    result.push(copy);
    legacy.set(channelKey(copy.type, copy.id), copy);
  }
  for (const group of groups) {
    for (const item of group.items) {
      if (typeof item.type !== "string" || !isLiveType(item.type) || typeof item.id !== "string") continue;
      const key = JSON.stringify([group.addonBase, item.type, item.id]);
      const eventChannel = hasEventTag(item, group.category);
      const denyCapture = recordingDenied(item);
      const noSchedule = scheduleDisabled(item) || group.hasSchedule?.(item) === false;
      // Only explicit numeric metadata is evidence. Never parse names, IDs, or the manifest URL.
      const claims = [item.channelNumber, item["tvg-chno"]].flatMap(value => {
        const n = typeof value === "string" && /^[0-9]{1,4}$/.test(value) ? Number(value) : value;
        return typeof n === "number" && Number.isInteger(n) && n >= 1 && n <= 9999 ? [n] : [];
      });
      const earlier = seen.get(key);
      const labels = liveGroupNames(item, group.groupName);
      const presentation = { name: item.name ?? "", logo: item.logo ?? item.poster, eventChannel };
      if (earlier) {
        for (const label of labels) {
          const prior = earlier.groups?.get(label);
          if (prior && prior.name !== presentation.name) earlier.ambiguousStation = true;
          if (!prior) earlier.groups?.set(label, presentation);
          else if (eventChannel && !prior.eventChannel) earlier.groups?.set(label, { ...prior, eventChannel });
        }
        if (eventChannel) earlier.eventChannel = true;
        if (noSchedule) earlier.noSchedule = true;
        if (denyCapture) earlier.recordingDenied = true;
        if (claims.length) earlier.providerNumbers = [...new Set([...(earlier.providerNumbers ?? []), ...claims])];
        continue;
      }
      const stationKey = "station." + canonicalJSONHashSync(key);
      const channel: LiveGuideChannel = { id: item.id, type: item.type, name: item.name ?? "",
        logo: presentation.logo, addonBase: group.addonBase, stationKey, groups: new Map(labels.map(label => [label, presentation])) };
      if (eventChannel) channel.eventChannel = true;
      if (noSchedule) channel.noSchedule = true;
      if (denyCapture) channel.recordingDenied = true;
      if (claims.length) channel.providerNumbers = [...new Set(claims)];
      seen.set(key, channel);
      const oldKey = channelKey(item.type, item.id);
      const prior = legacy.get(oldKey);
      if (prior) delete prior.legacyKey;
      else {
        legacy.set(oldKey, channel);
        channel.legacyKey = oldKey;
      }
      result.push(channel);
    }
  }
  return result;
}

// Date.parse may roll an impossible local date into the following month.
// Validate the raw day, independent of the offset, before displaying any airing.
function validDay(raw: string): boolean {
  const date = raw.slice(0, 10);
  const day = new Date(date);
  return Number.isFinite(day.getTime()) && day.toISOString().startsWith(date);
}

function validReminderTime(raw: string | undefined): boolean {
  return !!raw && /^\d{4}-\d\d-\d\dT(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.0+)?(?:Z|[+-]\d\d:\d\d)$/.test(raw) && validDay(raw);
}

function publishedStart(raw: unknown): number {
  // A date by itself would invent a midnight start. Never infer the provider's time zone.
  if (typeof raw !== "string" ||
      !/^\d{4}-\d\d-\d\d[T ](?:[01]\d|2[0-3]):[0-5]\d(?::[0-5]\d(?:\.\d+)?)?(?:Z|[+-]\d\d:?\d\d)$/i.test(raw) ||
      !validDay(raw)) return NaN;
  return Date.parse(raw);
}

/** Tied programmes share the next distinct start. The final group runs for an estimated hour. */
export function programmes(videos: Video[] | undefined, station?: LiveGuideChannel): LiveGuideProgramme[] {
  if (!Array.isArray(videos)) return [];
  const dated = videos
    .map(video => ({ video, start: publishedStart(video?.released) }))
    .filter((entry) => Number.isFinite(entry.start))
    .sort((a, b) => a.start - b.start);
  const text = (value: unknown) => typeof value === "string" ? value.trim() : "";
  const ids = new Map<string, number>(), slots = new Map<number, number>();
  // An undated duplicate is ambiguous too. Manual slots also use the persisted whole-second clock.
  if (station) for (const v of videos) if (typeof v?.id === "string") ids.set(v.id, (ids.get(v.id) ?? 0) + 1);
  for (const { start } of dated) {
    const second = Math.round(start / 1000);
    slots.set(second, (slots.get(second) ?? 0) + 1);
  }
  let next = 0;
  const records = new Set<string>();
  return dated.map(({ video, start }, index) => {
    // The cursor only advances, even when a provider repeats a start many times.
    while (next < dated.length && dated[next].start <= start) next++;
    const overview = text(video.overview) || text(video.description);
    const title = text(video.title) || text(video.name);
    // Keep only explicitly published names. The title and synopsis are never metadata.
    const fields = video as unknown as Record<string, unknown>;
    const label = (field: unknown) => {
      const name = text(field && typeof field === "object" && "name" in field ? field.name : field);
      return name.length <= 80 && /\p{L}/u.test(name) && !/[\p{Cc}\p{Cf}\uD800-\uDFFF]|:\/\/|(?:token|api[_-]?key|password)=/iu.test(name)
        ? name : "";
    };
    const participants = "teams" in fields || "homeTeam" in fields || "awayTeam" in fields;
    const names = "teams" in fields ? fields.teams : [fields.homeTeam, fields.awayTeam];
    const teams = Array.isArray(names) && names.length === 2 ? names.map(label) : [];
    const pair = teams.length === 2 && teams.every(Boolean) && teams[0] !== teams[1] &&
      (!("homeTeam" in fields) || label(fields.homeTeam) === teams[0]) &&
      (!("awayTeam" in fields) || label(fields.awayTeam) === teams[1]);
    const league = label(fields.league) || label(fields.competition);
    // A literal matchup can be listed on a general channel. Explicit bulletins
    // still take precedence, and title fragments never become provider fields.
    const sides = title.length <= 512 ? title.split(matchupDelimiter) : [];
    const matchup = sides.length === 2 && sides.every(side => /\p{L}/u.test(side));
    const event = eventTag(video, title, league) ?? (pair || league || matchup ? true : undefined);
    const id = text(video.id);
    // Equal times and labels alone cannot prove two broadcasts are a single programme.
    const exact = id && id === video.id && id !== station?.id && id.toLowerCase() !== "null" && title &&
      slots.get(Math.round(start / 1000))! > 1 ? JSON.stringify(video) : undefined;
    const repeated = exact && records.has(exact);
    if (exact) records.add(exact);
    const occurrence = station?.stationKey && station.id && station.addonBase && id && id === video.id &&
      id !== station.id && id.toLowerCase() !== "null" && title && !/^(programme|null)$/i.test(title) &&
      ids.get(id) === 1 && slots.get(Math.round(start / 1000)) === 1 &&
      validReminderTime(video.released) && (next === dated.length || validReminderTime(dated[next].video.released))
      ? { stationKey: station.stationKey, event: canonicalJSONHashSync([station.stationKey, id]) } : undefined;
    const series = text(fields.seriesId);
    const seriesKey = occurrence && series && series === fields.seriesId && series.length <= 256 &&
      !/[\p{Cc}\p{Cf}\uD800-\uDFFF]|:\/\//u.test(series) && series !== station?.id && series.toLowerCase() !== "null"
      ? canonicalJSONHashSync([occurrence.stationKey, series], "recorded-series-v1") : undefined;
    const repeat = [fields.rerun, fields.isRepeat, fields.isRerun, fields.repeat]
      .some(value => value !== undefined && value !== false);
    const programme: LiveGuideProgramme = {
      ...(recordingDenied(video) ? { recordingDenied: true } : {}),
      ...(seriesKey ? { seriesKey } : {}),
      ...(repeat ? { repeat } : {}),
      id: typeof video.id === "string" && video.id ? video.id : `p${index}`,
      title: title || "Programme",
      ...(event !== undefined ? { event } : {}),
      ...(participants ? { teams: pair ? teams : [] } : {}),
      ...(league ? { league } : {}),
      ...(next === dated.length ? { estimatedEnd: true } : {}),
      ...(slots.get(Math.round(start / 1000)) !== 1 ? { ambiguousStart: true } : {}),
      ...(occurrence ? { occurrence } : {}),
      ...(repeated ? { repeated: true as const } : {}),
      start,
      end: dated[next]?.start ?? start + DEFAULT_PROGRAMME_MS,
      ...(overview ? { overview } : {}),
    };
    if (occurrence) {
      const refs = catalogueRefs(fields);
      if (refs) programmeLinks.set(programme, refs);
    }
    if (station && !stationAllowed(video)) hideStation(programme);
    return programme;
  });
}

/** A missing ID prevents scheduling, never a refusal. Keep denials separately
 * from guide freshness. A missing boundary cannot prove that a veto ended. */
export function recordingVeto(videos: Video[] | undefined, list?: LiveGuideProgramme[]) {
  if (!Array.isArray(videos)) return () => false;
  const denied = videos.filter(recordingDenied);
  if (!denied.length) return () => false;
  if (denied.some(video => !Number.isFinite(publishedStart(video?.released)))) return () => true;
  const rows = (list ?? programmes(videos)).filter(row => row.recordingDenied);
  // An undated live window cannot prove which side of a refusal it belongs to.
  return (start?: number, end?: number) => start === undefined ||
    rows.some(row => row.start < (end ?? start + 1) && (row.estimatedEnd || row.end > start));
}

/** The window the guide opens on: from the current half hour, `hours` long. */
export function guideWindow(now: number, hours: number): LiveGuideWindow {
  const start = Math.floor(now / HALF_HOUR_MS) * HALF_HOUR_MS;
  return { start, end: start + hours * 2 * HALF_HOUR_MS };
}

export function shiftedWindow(window: LiveGuideWindow, halfHours: number): LiveGuideWindow {
  return { start: window.start + halfHours * HALF_HOUR_MS, end: window.end + halfHours * HALF_HOUR_MS };
}

/** The programmes overlapping `window`, clipped to it and laid out at `unitsPerMinute`; slivers are dropped. */
export function cells(list: LiveGuideProgramme[], window: LiveGuideWindow, unitsPerMinute: number,
  minWidth = MIN_CELL_WIDTH): LiveGuideCell[] {
  const result: LiveGuideCell[] = [];
  for (const programme of list) {
    const start = Math.max(programme.start, window.start);
    const end = Math.min(programme.end, window.end);
    if (end <= start) continue;
    const width = ((end - start) / MINUTE_MS) * unitsPerMinute;
    if (width < minWidth) continue;
    result.push({ programme, x: ((start - window.start) / MINUTE_MS) * unitsPerMinute, width });
  }
  return result;
}

/** A row left to right: empty time as gaps, programmes as cells. */
export function segments(list: LiveGuideCell[]): LiveGuideSegment[] {
  const result: LiveGuideSegment[] = [];
  let cursor = 0;
  for (const cell of [...list].sort((a, b) => a.x - b.x)) {
    if (cell.x + cell.width <= cursor) continue;
    const start = Math.max(cell.x, cursor);
    if (start - cursor > 0.5) result.push({ kind: "gap", width: start - cursor });
    result.push({ kind: "cell", cell: { ...cell, x: start, width: cell.x + cell.width - start } });
    cursor = cell.x + cell.width;
  }
  return result;
}

/** Half-hour marks inside the window, for the time ruler. */
export function marks(window: LiveGuideWindow): number[] {
  const result: number[] = [];
  for (let time = window.start; time < window.end; time += HALF_HOUR_MS) result.push(time);
  return result;
}

/** `<add-on>/meta/<type>/<id>.json` beside the manifest, or null when the address is not a manifest URL. */
export function metaUrl(channel: Pick<LiveGuideChannel, "type" | "id" | "addonBase">): string | null {
  const suffix = "manifest.json";
  if (!channel.addonBase.endsWith(`/${suffix}`)) return null;
  const base = channel.addonBase.slice(0, -suffix.length);
  return `${base}meta/${pathSegment(channel.type)}/${pathSegment(channel.id)}.json`;
}

function pathSegment(raw: string): string {
  return encodeURIComponent(raw).replace(/%3A/gi, ":").replace(/%40/gi, "@");
}

// ---- Favourites and recents ---------------------------------------------------------------------------------------

export const LiveLibraryPolicy = {
  RECENT_LIMIT: 10,
  FAVOURITE_LIMIT: 500,

  /** Adds the channel to the end of the favourites, or takes it out if it is already there. */
  toggled(key: string, favourites: readonly string[]): string[] {
    if (favourites.includes(key)) return favourites.filter((k) => k !== key);
    return [...favourites, key].slice(-LiveLibraryPolicy.FAVOURITE_LIMIT);
  },

  /** The channel moves to the front of the recents, which keep the last ten. */
  opened(key: string, recents: readonly string[]): string[] {
    return [key, ...recents.filter((k) => k !== key)].slice(0, LiveLibraryPolicy.RECENT_LIMIT);
  },

  /** The channel before the one opened last, so opening it flips between the two. */
  previous(recents: readonly string[]): string | null {
    return recents.length >= 2 ? recents[1] : null;
  },

  /** The channels for these keys that are listed right now, in the keys' order. */
  channels<T extends { type: string; id: string; legacyKey?: string }>(keys: readonly string[], channels: readonly T[]): T[] {
    const byKey = new Map<string, T>();
    for (const channel of channels) {
      if (!byKey.has(keyOf(channel))) byKey.set(keyOf(channel), channel);
      if (channel.legacyKey) byKey.set(channel.legacyKey, channel);
    }
    return [...new Set(keys.flatMap(key => byKey.get(key) ?? []))];
  },
};

// ---- Channel numbers ----------------------------------------------------------------------------------------------

type NumberedStation = Pick<LiveGuideChannel, "type" | "id"> &
    Partial<Pick<LiveGuideChannel, "stationKey" | "addonBase" | "providerNumbers">>;
const stationDigest = /^station\.[a-f0-9]{64}$/;
const numberLimit = 9999;

/** Build both directions once per full listing. Disputed numbers never select the first claimant.
 * Inactive reservations never become playback targets. Reclaim them only when the keypad is full. */
function numberLineup<T extends NumberedStation>(channels: readonly T[], previous = new Map<string, number>(),
  favourites: readonly string[] = [], shortcuts: ReadonlyMap<string, number> = new Map()) {
  const rows = new Map<string, T>();
  const claims = new Map<number, string>();
  const disputed = new Set<number>();
  const offered = new Map<string, number>();
  for (const row of channels) {
    const key = keyOf(row);
    if (!rows.has(key)) rows.set(key, row);
    if (!row.addonBase || !stationDigest.test(key)) continue;
    for (const n of row.providerNumbers ?? []) {
      if (!Number.isInteger(n) || n < 1 || n > numberLimit) continue;
      const earlier = offered.get(key);
      if (earlier !== undefined && earlier !== n) { disputed.add(earlier); disputed.add(n); }
      if (claims.has(n) && claims.get(n) !== key) disputed.add(n);
      offered.set(key, n);
      claims.set(n, key);
    }
  }
  // An explicit local shortcut outranks an automatic reservation. A late provider
  // claim on the same number makes that key unusable until the conflict is solved.
  const local = new Map<string, number>();
  for (const [key, n] of shortcuts) {
    if (!stationDigest.test(key) || !Number.isInteger(n) || n < 1 || n > numberLimit) continue;
    if (claims.has(n) && claims.get(n) !== key) disputed.add(n);
    claims.set(n, key);
    if (rows.has(key)) local.set(key, n);
  }
  const reserved = new Map<string, number>();
  const used = new Set(claims.keys());
  for (const [n, key] of claims) if (!disputed.has(n) && rows.has(key)) reserved.set(key, n);
  for (const [key, n] of local) if (!disputed.has(n)) reserved.set(key, n);
  function keep(key: string) {
    const n = previous.get(key);
    if (n !== undefined && !used.has(n) && !reserved.has(key)) {
      reserved.set(key, n);
      used.add(n);
    }
  }
  for (const key of rows.keys()) keep(key);
  const spare = numberLimit - used.size - (rows.size - reserved.size);
  const capacity = reserved.size + Math.max(0, spare);
  for (const key of [...favourites, ...previous.keys()]) {
    if (reserved.size >= capacity) break;
    if (!rows.has(key)) keep(key);
  }
  const byKey = new Map<string, number>();
  const byNumber = new Map<number, T>();
  const prefixes = new Set<number>();
  let cursor = 1, position = 0;
  for (const [key, row] of rows) {
    position++;
    let n = reserved.get(key);
    if (n === undefined) {
      while (cursor <= numberLimit && used.has(cursor)) cursor++;
      if (cursor > numberLimit) continue;
      n = position <= numberLimit && !used.has(position) ? position : cursor;
      used.add(n);
      if (row.addonBase && stationDigest.test(key)) reserved.set(key, n);
    }
    byKey.set(key, n);
    byNumber.set(n, row);
    for (let p = Math.floor(n / 10); p; p = Math.floor(p / 10)) prefixes.add(p);
  }
  return { byKey, byNumber, prefixes, reserved, conflict: disputed.size > 0 };
}

export const LiveChannelNumbers = {
  lineup: numberLineup,
  numbers<T extends NumberedStation>(channels: readonly T[]): Map<string, number> {
    return numberLineup(channels).byKey;
  },

  channel<T extends NumberedStation>(number: number, channels: readonly T[]): T | null {
    return numberLineup(channels).byNumber.get(number) ?? null;
  },
};

export interface LiveNumberState {
  readonly digits: string;
  readonly lastTyped: number | null;
}

/**
 * The digits typed so far. A number is ready as soon as no longer number could exist (or at four digits);
 * otherwise it waits for a pause of TIMEOUT_MS. A fifth digit starts a new number.
 */
export const LiveNumberEntry = {
  TIMEOUT_MS: 1_500,
  MAX_DIGITS: 4,
  empty: { digits: "", lastTyped: null } as LiveNumberState,

  type(entry: LiveNumberState, digit: number, now: number, channelCount: number, prefixes?: ReadonlySet<number>): { entry: LiveNumberState; ready: number | null } {
    if (!Number.isInteger(digit) || digit < 0 || digit > 9) return { entry, ready: null };
    const digits = (entry.digits.length >= LiveNumberEntry.MAX_DIGITS ? "" : entry.digits) + String(digit);
    const next = { digits, lastTyped: now };
    const number = Number(digits);
    const ready = digits.length >= LiveNumberEntry.MAX_DIGITS ||
      (prefixes ? number !== 0 && !prefixes.has(number) : number * 10 > channelCount);
    return { entry: next, ready: ready ? number : null };
  },

  deleteLast(entry: LiveNumberState): LiveNumberState {
    if (!entry.digits) return entry;
    const digits = entry.digits.slice(0, -1);
    return { digits, lastTyped: digits ? entry.lastTyped : null };
  },

  number(entry: LiveNumberState): number | null {
    return entry.digits ? Number(entry.digits) : null;
  },

  isDue(entry: LiveNumberState, now: number): boolean {
    return !!entry.digits && entry.lastTyped !== null && now - entry.lastTyped >= LiveNumberEntry.TIMEOUT_MS;
  },
};

// ---- Reminders ----------------------------------------------------------------------------------------------------

export interface LiveReminder {
  channelKey: string;
  channelName: string;
  event?: string;
  title: string;
  start: number;
  end: number;
}

/** Reminders show as a banner from two minutes before the programme until it ends; at most 50, soonest first. */
export const LiveReminderPolicy = {
  LEAD_TIME_MS: 120_000,
  LIMIT: 50,

  id(reminder: { channelKey: string; start: number; event?: string }): string {
    return reminder.event ? reminder.channelKey + "@" + reminder.event : reminderId(reminder.channelKey, reminder.start);
  },

  slot(candidate: LiveReminder, list: readonly LiveReminder[]): "set" | "ambiguous" | "free" {
    let found = false;
    for (const saved of list) {
      if (saved.channelKey !== candidate.channelKey) continue;
      if (Math.round(saved.start / 1000) !== Math.round(candidate.start / 1000)) {
        if (candidate.event && saved.event === candidate.event) return "ambiguous";
        continue;
      }
      if (found || (candidate.event && saved.event && candidate.event !== saved.event)) return "ambiguous";
      found = true;
    }
    return found ? "set" : "free";
  },

  forProgramme(channel: LiveGuideChannel, row: LiveGuideProgramme, list: readonly LiveReminder[]): LiveReminder | undefined {
    if (row.ambiguousStart || (row.occurrence && row.occurrence.stationKey !== channel.stationKey)) return;
    const sameTime = list.filter(r => (r.channelKey === channel.stationKey || r.channelKey === channel.legacyKey) &&
      Math.round(r.start / 1000) === Math.round(row.start / 1000));
    if (sameTime.length > 1) return;
    const key = sameTime[0]?.channelKey ?? channel.stationKey;
    // The profile-wide reminder outlives a private station edit. Resolve its
    // label from the current eligible listing only, never from the saved entry.
    const candidate = { channelKey: key, channelName: "", title: row.title, start: row.start, end: row.end,
      ...(key === channel.stationKey && row.occurrence ? { event: row.occurrence.event } : {}) };
    return LiveReminderPolicy.slot(candidate, list) === "ambiguous" ? undefined : candidate;
  },

  /** A guide can omit an airing without cancelling it. A recycled ID, conflicting saved slot
   *  or repeat cannot establish which reminder the viewer meant to move. */
  reconciled(list: readonly LiveReminder[], channel: LiveGuideChannel,
             rows: readonly LiveGuideProgramme[], now: number): LiveReminder[] {
    if (!list.some(r => r.channelKey === channel.stationKey && r.event)) return [...list];
    const events = new Map<string, LiveGuideProgramme[]>(), slots = new Map<number, number>();
    for (const row of rows) {
      const second = Math.round(row.start / 1000);
      slots.set(second, (slots.get(second) ?? 0) + 1);
      if (row.occurrence?.stationKey !== channel.stationKey) continue;
      const event = row.occurrence.event;
      const group = events.get(event) ?? [];
      group.push(row);
      events.set(event, group);
    }
    const updated = list.flatMap((saved): LiveReminder[] => {
      if (!saved.event || saved.channelKey !== channel.stationKey) return [saved];
      // Match cold-load pruning before a provider can reuse yesterday's event ID.
      if (!(saved.end > now)) return [];
      if (list.filter(r => r.channelKey === saved.channelKey && r.event === saved.event).length !== 1) return [saved];
      const matches = events.get(saved.event);
      if (!matches || matches.length !== 1) return [saved];
      const [row] = matches;
      const second = Math.round(row.start / 1000);
      if (!(row.end > row.start) || row.title !== saved.title || slots.get(second) !== 1 ||
          list.some(other => other !== saved && (other.channelKey === channel.stationKey || other.channelKey === channel.legacyKey) &&
            Math.round(other.start / 1000) === second)) return [saved];
      if (row.end <= now) return [];
      return row.start === saved.start && row.end === saved.end ? [saved] : [{ ...saved, start: row.start, end: row.end }];
    });
    return updated.length === list.length && updated.every((r, index) => list[index] === r)
      ? updated : updated.sort((a, b) => a.start - b.start);
  },

  /** Only a programme that has not started yet can have a reminder. */
  canRemind(programme: { start: number }, now: number): boolean {
    return programme.start > now;
  },

  toggled(reminder: LiveReminder, list: readonly LiveReminder[], now: number): LiveReminder[] {
    const current = LiveReminderPolicy.pruned(list, now);
    const slot = LiveReminderPolicy.slot(reminder, current);
    if (slot === "ambiguous") return current;
    if (slot === "set") return current.filter(r => r.channelKey !== reminder.channelKey ||
      Math.round(r.start / 1000) !== Math.round(reminder.start / 1000));
    return [...current, reminder].sort((a, b) => a.start - b.start).slice(0, LiveReminderPolicy.LIMIT);
  },

  pruned(list: readonly LiveReminder[], now: number): LiveReminder[] {
    return list.filter((r) => r.end > now);
  },

  due(list: readonly LiveReminder[], now: number): LiveReminder[] {
    return list.filter((r) => r.start - LiveReminderPolicy.LEAD_TIME_MS <= now && now < r.end).sort((a, b) => a.start - b.start);
  },

  /** When the next reminder falls due, so the page can wake for it. */
  nextWake(list: readonly LiveReminder[], now: number): number | null {
    const upcoming = list.map((r) => r.start - LiveReminderPolicy.LEAD_TIME_MS).filter((t) => t > now);
    return upcoming.length ? Math.min(...upcoming) : null;
  },

  /** Stored with whole seconds and the same field names as Apple and Android. */
  encode(list: readonly LiveReminder[]): string {
    return JSON.stringify(list.map((r) => ({
      channel: r.channelKey, channelName: stationDigest.test(r.channelKey) ? "" : r.channelName, title: r.title,
      ...(r.event ? { event: r.event } : {}),
      start: Math.round(r.start / 1000), end: Math.round(r.end / 1000),
    })));
  },

  decode(text: string | null | undefined): LiveReminder[] {
    if (!text) return [];
    let parsed: unknown;
    try {
      parsed = JSON.parse(text);
    } catch {
      return [];
    }
    if (!Array.isArray(parsed)) return [];
    return parsed.flatMap((item): LiveReminder[] => {
      if (!item || typeof item !== "object") return [];
      const { channel, channelName, title, start, end, event } = item as Record<string, unknown>;
      if (typeof channel !== "string" || !channel || typeof start !== "number" || typeof end !== "number") return [];
      if (event !== undefined && (typeof event !== "string" || !/^[0-9a-f]{64}$/.test(event) ||
          !/^station\.[0-9a-f]{64}$/.test(channel))) return [];
      return [{
        channelKey: channel,
        ...(typeof event === "string" ? { event } : {}),
        channelName: typeof channelName === "string" ? channelName : "",
        title: typeof title === "string" ? title : "",
        start: Math.round(start * 1000),
        end: Math.round(end * 1000),
      }];
    });
  },
};

export function reminderId(key: string, start: number): string {
  return `${key}@${Math.round(start / 1000)}`;
}

// ---- The per-profile store ----------------------------------------------------------------------------------------

/** `localStorage` or a stand-in. Every call may throw (private browsing, a full quota); the store copes. */
export interface LiveStorage {
  getItem(key: string): string | null;
  setItem(key: string, value: string): void;
  removeItem(key: string): void;
}

export const LIVE_FAVOURITES_KEY = "vortx.live.favorites";
export const LIVE_RECENTS_KEY = "vortx.live.recents";
export const LIVE_REMINDERS_KEY = "vortx.live.reminders";
const LIVE_NUMBERS_KEY = "vortx.live.numbers";
/** Every Live TV key on this browser starts with this, for every profile. */
export const LIVE_KEY_PREFIX = "vortx.live.";

// Bumped each time the memory is forgotten, so a store that read it earlier reads it again before showing or
// changing anything, and never writes another account's or a deleted profile's lists back.
let forgottenCount = 0;
const purgeListeners = new Set<() => void>();

/** Called after Live TV memory was forgotten, so a page showing it can read it again. */
export function onLiveMemoryPurged(listener: () => void): () => void {
  purgeListeners.add(listener);
  return () => purgeListeners.delete(listener);
}

function forgotten(): void {
  forgottenCount += 1;
  for (const listener of [...purgeListeners]) {
    try {
      listener();
    } catch {
      // A page that went away: the memory is still forgotten.
    }
  }
}

function browserStorage(): Storage | null {
  try {
    return globalThis.localStorage ?? null;
  } catch {
    return null;
  }
}

// Keep unstamped pointers purgeable, but never use them to reopen a recording.
export const recordingPointer = (value: string) =>
  /^(vortx\.live\.recordings\.[a-f0-9]{32})(?:\.([a-f0-9]{64}))?$/.exec(value);

/** Each database has a random, device-local name. Forget the pointer synchronously
 * on a profile purge even if the browser cannot finish deleting the files yet. */
export function removeLiveSlot(key: string): void {
  const storage = browserStorage();
  if (!storage) throw new Error("Storage unavailable");
  if (key.startsWith(LIVE_KEY_PREFIX) && key.endsWith(".recordings")) {
    try {
      const name = recordingPointer(storage.getItem(key) ?? "")?.[1];
      if (name) indexedDB.deleteDatabase(name);
    } catch { /* Continue with retirement of the address. */ }
  }
  storage.removeItem(key);
}

function purgeLivePrefix(prefix: string): void {
  const storage = browserStorage();
  const owned: string[] = [];
  try {
    for (let index = 0; storage && index < storage.length; index++) {
      const key = storage.key(index);
      if (key?.startsWith(prefix)) owned.push(key);
    }
  } catch {
    // Storage unavailable: nothing could be kept there.
  }
  for (const key of owned) {
    try {
      removeLiveSlot(key);
    } catch {
      // Storage disabled: nothing more can be removed now.
    }
  }
}

/** Removes every profile's Live TV memory from this browser: sign-out, and another account adopting it. */
export function purgeAllLiveMemory(): void {
  purgeLivePrefix(LIVE_KEY_PREFIX);
  forgotten();
}

export function liveLineupPrefix(profileId: string): string {
  return LIVE_KEY_PREFIX + "lineup.v1." + canonicalJSONHashSync(profileId, "live-lineup-profile-v1") + ".";
}

/** Keep agenda records within the Live purge boundary. Native slots already encode
 * the account, profile binding and every shared parent. */
export const nativeAgendaKey = (slot: string) => LIVE_KEY_PREFIX + "agenda." + slot;
export function localAgendaKey(id: string, account: string | undefined, owner: boolean): string {
  return liveLineupPrefix(id) + "agenda." + canonicalJSONHashSync([account ?? null, owner], "agenda-viewer-v1");
}

/** Removes only the deleted profile's Live TV memory, across all its playlists. */
export function forgetLiveProfile(profileId: string): void {
  const storage = browserStorage();
  try { purgeLivePrefix(liveLineupPrefix(profileId)); }
  catch { /* An invalid profile ID could never hold a playlist. */ }
  for (const base of [LIVE_FAVOURITES_KEY, LIVE_RECENTS_KEY, LIVE_REMINDERS_KEY, LIVE_NUMBERS_KEY]) {
    try {
      storage?.removeItem(`${base}.${profileId}`);
    } catch {
      // Storage unavailable: nothing was kept there.
    }
  }
  forgotten();
}

/** The active profile's Live TV memory, kept under keys that end with the profile's id. */
export class LivePrefs {
  favourites: string[] = [];
  recents: string[] = [];
  reminders: LiveReminder[] = [];
  profileId: string;
  private readonly storage: LiveStorage;
  private listeners = new Set<() => void>();
  private readAt = forgottenCount;
  private reminderEpoch = Symbol();
  private reminderSnapshot: string | null = null;

  get reminderBinding(): symbol { return this.reminderEpoch; }

  constructor(storage: LiveStorage, profileId: string, now = Date.now()) {
    this.storage = storage;
    this.profileId = profileId;
    this.load(now);
  }

  private assignments?: { owner: string; rows: Map<string, number> };

  numbering(channels: readonly LiveGuideChannel[], binding: symbol, account: string | null = null) {
    const admitted = () => this.readAt === forgottenCount && binding === this.reminderEpoch;
    if (!admitted()) return numberLineup<LiveGuideChannel>([]);
    const owner = canonicalJSONHashSync([account, this.profileId], "live-number-owner-v1");
    if (this.assignments?.owner !== owner) {
      const rows = new Map<string, number>();
      const raw = this.read(LIVE_NUMBERS_KEY);
      try {
        const saved = raw && raw.length <= 900_000 ? JSON.parse(raw) : null;
        if (saved?.owner === owner && Array.isArray(saved.rows) && saved.rows.length <= numberLimit) {
          for (const row of saved.rows) {
            if (!Array.isArray(row) || row.length !== 2) continue;
            const [key, n] = row;
            if (typeof key === "string" && stationDigest.test(key) && Number.isInteger(n) && n > 0 && n <= numberLimit)
              rows.set(key, n);
          }
        }
      } catch { /* Discard unreadable, device-local reservations. */ }
      if (!admitted()) return numberLineup<LiveGuideChannel>([]);
      this.assignments = { owner, rows };
    }
    const previous = this.assignments.rows;
    const result = numberLineup(channels, previous, this.favourites);
    if (previous.size !== result.reserved.size || [...result.reserved].some(([k,n]) => previous.get(k) !== n)) {
      this.assignments = { owner, rows: result.reserved };
      this.write(LIVE_NUMBERS_KEY, JSON.stringify({ owner, rows: [...result.reserved] }));
    }
    return result;
  }

  clearRecents(): boolean {
    if (this.readAt !== forgottenCount) return false;
    try {
      const key = this.key(LIVE_RECENTS_KEY);
      this.storage.removeItem(key);
      if (this.storage.getItem(key) !== null) return false;
      this.recents = [];
      return true;
    } catch { return false; }
  }

  /** A recent button cannot survive a purge or a change in a different tab. */
  confirmedRecents(): string[] {
    if (this.readAt !== forgottenCount) return [];
    const current = this.readList(LIVE_RECENTS_KEY);
    return current.length <= LiveLibraryPolicy.RECENT_LIMIT && current.length === this.recents.length &&
      current.every((id, i) => this.recents[i] === id) ? current : [];
  }

  get previousKey(): string | null {
    return LiveLibraryPolicy.previous(this.recents);
  }

  /** Switches to another profile's memory, and reads it again when it was forgotten since it was read. */
  bind(profileId: string, now = Date.now()): void {
    if (profileId === this.profileId && this.readAt === forgottenCount) return;
    this.profileId = profileId;
    this.load(now);
    this.changed();
  }

  /** Reads the memory again when it was forgotten since (sign-out, another account, a deleted profile). */
  refresh(now = Date.now()): void {
    this.bind(this.profileId, now);
  }

  subscribe(listener: () => void): () => void {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  }

  isFavourite(key: string): boolean {
    return this.favourites.includes(key);
  }

  /** A transfer can span several installations. Never evict a favourite or write
   * over a selection made in another tab between preview and confirmation. */
  favouriteTransfer() {
    const profile = this.profileId, original = this.favourites;
    const key = this.key(LIVE_FAVOURITES_KEY);
    const stamp = JSON.stringify(original);
    const current = () => {
      try {
        const raw = this.storage.getItem(key);
        return (raw === stamp || (raw === null && !original.length)) && this.readAt === forgottenCount &&
          profile === this.profileId && this.favourites === original && JSON.stringify(original) === stamp;
      } catch { return false; }
    };
    return { current, append: (ids: string[], admitted: () => boolean): boolean => {
      const next = [...original, ...ids];
      if (!current() || !admitted() || next.length > LiveLibraryPolicy.FAVOURITE_LIMIT ||
          new Set(next).size !== next.length || !ids.every(id => stationDigest.test(id))) return false;
      if (!ids.length) return true;
      try {
        const raw = JSON.stringify(next);
        this.storage.setItem(key, raw);
        if (this.storage.getItem(key) !== raw || !admitted() || this.readAt !== forgottenCount ||
            profile !== this.profileId || original !== this.favourites) return false;
        this.favourites = next;
        this.changed();
        return true;
      } catch { return false; }
    } };
  }

  toggleFavourite(key: string, legacyKey?: string): void {
    this.current();
    this.favourites = legacyKey && this.favourites.includes(legacyKey)
      ? this.favourites.filter(value => value !== key && value !== legacyKey)
      : LiveLibraryPolicy.toggled(key, this.favourites);
    this.write(LIVE_FAVOURITES_KEY, this.favourites.length ? JSON.stringify(this.favourites) : null);
    this.changed();
  }

  /** Remember a confirmed station visit for this viewer. */
  recordOpened(key: string, legacyKey?: string): void {
    this.current();
    const recents = LiveLibraryPolicy.opened(key, this.recents.filter(k => k !== legacyKey));
    if (recents.join("\n") === this.recents.join("\n")) return;
    this.recents = recents;
    this.write(LIVE_RECENTS_KEY, JSON.stringify(recents));
    this.changed();
  }

  hasReminder(key: string, start: number): boolean {
    const id = reminderId(key, start);
    return this.reminders.some((r) => reminderId(r.channelKey, r.start) === id);
  }

  reconcile(channel: LiveGuideChannel, rows: readonly LiveGuideProgramme[], binding: symbol, now = Date.now()): void {
    if (binding !== this.reminderEpoch || this.readAt !== forgottenCount) return;
    if (!this.reminders.some(r => r.channelKey === channel.stationKey && r.event)) return;
    // A different tab may already have dismissed or replaced this reminder. Retire
    // outstanding reads and display the newer selection without writing it back.
    let stored: string | null;
    try { stored = this.storage.getItem(this.key(LIVE_REMINDERS_KEY)); }
    catch { return; }
    if (stored !== this.reminderSnapshot) {
      this.reminderEpoch = Symbol();
      this.reminderSnapshot = stored;
      this.reminders = LiveReminderPolicy.pruned(LiveReminderPolicy.decode(stored), now);
      this.changed();
      return;
    }
    const updated = LiveReminderPolicy.reconciled(this.reminders, channel, rows, now);
    if (updated.length === this.reminders.length && updated.every((r, index) => this.reminders[index] === r)) return;
    this.saveReminders(updated);
  }

  // A second surface may still be showing the previous state of the guide.
  // Recheck the exact saved slot and generation before changing it.
  toggleListedReminder(candidate: LiveReminder, selected: boolean, binding: symbol, now: number): boolean {
    if (this.readAt !== forgottenCount || this.reminderEpoch !== binding || !candidate.event ||
        !LiveReminderPolicy.canRemind(candidate, now)) return false;
    const current = LiveReminderPolicy.pruned(this.reminders, now);
    if (LiveReminderPolicy.slot(candidate, current) !== (selected ? "set" : "free") ||
        (!selected && current.length >= LiveReminderPolicy.LIMIT)) return false;
    try {
      const key = this.key(LIVE_REMINDERS_KEY);
      if (this.storage.getItem(key) !== this.reminderSnapshot) return false;
      const next = LiveReminderPolicy.toggled(candidate, current, now);
      const text = next.length ? LiveReminderPolicy.encode(next) : null;
      if (text === null) this.storage.removeItem(key); else this.storage.setItem(key, text);
      if (this.storage.getItem(key) !== text || this.readAt !== forgottenCount || binding !== this.reminderEpoch) return false;
      this.reminders = next;
      this.reminderSnapshot = text;
      this.changed();
      return true;
    } catch { return false; }
  }

  toggleReminder(reminder: LiveReminder, now = Date.now()): void {
    this.current(now);
    this.saveReminders(LiveReminderPolicy.toggled(reminder, this.reminders, now));
  }

  dismissReminder(reminder: LiveReminder): void {
    this.current();
    const current = this.currentReminder(reminder);
    if (current) this.saveReminders(this.reminders.filter(r => r !== current));
  }

  dueReminders(now = Date.now()): LiveReminder[] {
    return LiveReminderPolicy.due(this.reminders, now);
  }

  /**
   * Watch on a reminder's banner: the reminder's channel, found by `resolve` among the channels listed right now.
   * Only a channel that is found uses the reminder up; one that is not (its catalog is still loading, or its add-on
   * was removed) opens nothing and keeps the reminder.
   */
  watchReminder<T>(reminder: LiveReminder, resolve: (key: string) => T | null | undefined): T | null {
    this.current();
    if (!this.currentReminder(reminder)) return null;
    const channel = resolve(reminder.channelKey);
    if (channel === null || channel === undefined) return null;
    this.dismissReminder(reminder);
    return channel;
  }

  /** Reads the memory again first when it was forgotten since, so a change never writes the old lists back. */
  private current(now = Date.now()): void {
    if (this.readAt !== forgottenCount) this.load(now);
  }

  private currentReminder(reminder: LiveReminder): LiveReminder | undefined {
    return this.reminders.find(r => r.channelKey === reminder.channelKey && r.event === reminder.event &&
      r.start === reminder.start && r.end === reminder.end && r.title === reminder.title && r.channelName === reminder.channelName);
  }

  private saveReminders(list: LiveReminder[]): void {
    this.reminders = list;
    this.write(LIVE_REMINDERS_KEY, list.length ? LiveReminderPolicy.encode(list) : null);
    this.changed();
  }

  private load(now: number): void {
    this.readAt = forgottenCount;
    this.reminderEpoch = Symbol();
    this.assignments = undefined;
    this.favourites = this.readList(LIVE_FAVOURITES_KEY);
    this.recents = this.readList(LIVE_RECENTS_KEY);
    this.reminderSnapshot = this.read(LIVE_REMINDERS_KEY);
    const stored = LiveReminderPolicy.decode(this.reminderSnapshot);
    // Discard names written by an earlier station editor without losing the
    // airing or letting a later reconciliation write the private label back.
    let cleared = false;
    for (const row of stored) if (row.channelName && stationDigest.test(row.channelKey)) {
      row.channelName = "";
      cleared = true;
    }
    this.reminders = LiveReminderPolicy.pruned(stored, now);
    if (cleared || this.reminders.length !== stored.length) {
      this.write(LIVE_REMINDERS_KEY, this.reminders.length ? LiveReminderPolicy.encode(this.reminders) : null);
    }
  }

  private readList(base: string): string[] {
    const text = this.read(base);
    if (!text) return [];
    try {
      const parsed: unknown = JSON.parse(text);
      return Array.isArray(parsed) ? parsed.filter((k): k is string => typeof k === "string" && k.length > 0) : [];
    } catch {
      return [];
    }
  }

  private key(base: string): string {
    return `${base}.${this.profileId}`;
  }

  private read(base: string): string | null {
    try {
      return this.storage.getItem(this.key(base));
    } catch {
      return null;
    }
  }

  private write(base: string, value: string | null): void {
    try {
      if (value === null) this.storage.removeItem(this.key(base));
      else this.storage.setItem(this.key(base), value);
      if (base === LIVE_REMINDERS_KEY) this.reminderSnapshot = value;
    } catch {
      // Storage refused (private browsing or a full quota): the change still holds for this visit.
    }
  }

  private changed(): void {
    for (const listener of [...this.listeners]) listener();
  }
}
