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
}

/** A lookup presents only a label and a guarded route action. It never prepares a stream. */
export interface LiveChannelLookup {
  (step: -1 | 1): { label: string; open(): void } | undefined;
  /** The route alone is never authority to query a provider. */
  accepts?: (stationKey: string, transport: string) => boolean;
  allowsSharedSources?: boolean;
  confirmPlayback?: () => void;
  programme?: (source: string, now: number) => LiveGuideProgramme | null | undefined;
}

export interface LiveGuideProgramme {
  id: string;
  title: string;
  start: number;
  end: number;
  overview?: string;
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

/** Unique channels from each live catalog's items, in catalog order. */
export function channelsFrom(groups: { addonBase: string; items: MetaItem[] }[]): LiveGuideChannel[] {
  const seen = new Set<string>();
  const result: LiveGuideChannel[] = [];
  const legacy = new Map<string, LiveGuideChannel>();
  for (const group of groups) {
    for (const item of group.items) {
      if (typeof item.type !== "string" || typeof item.id !== "string") continue;
      const key = JSON.stringify([group.addonBase, item.type, item.id]);
      if (seen.has(key)) continue;
      seen.add(key);
      const stationKey = "station." + canonicalJSONHashSync(key);
      const channel: LiveGuideChannel = { id: item.id, type: item.type, name: item.name ?? "",
        logo: item.logo ?? item.poster, addonBase: group.addonBase, stationKey };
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

/** Programmes from a channel's `videos`, in start order; each ends where the next begins, the last runs an hour. */
export function programmes(videos: Video[] | undefined): LiveGuideProgramme[] {
  if (!Array.isArray(videos)) return [];
  const dated = videos
    .map((video) => ({ video, start: video && typeof video.released === "string" ? Date.parse(video.released) : NaN }))
    .filter((entry) => Number.isFinite(entry.start))
    .sort((a, b) => a.start - b.start);
  return dated.map(({ video, start }, index) => {
    const next = dated.slice(index + 1).find((entry) => entry.start > start)?.start;
    const title = ((video.title ?? "").trim() || (video.name ?? "").trim());
    const overview = (video.overview ?? "").trim();
    return {
      id: video.id || `p${index}`,
      title: title || "Programme",
      start,
      end: next ?? start + DEFAULT_PROGRAMME_MS,
      ...(overview ? { overview } : {}),
    };
  });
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

/** Each channel's place in the list, from 1, until a service sends real numbers. */
export const LiveChannelNumbers = {
  numbers(channels: readonly { type: string; id: string }[]): Map<string, number> {
    const result = new Map<string, number>();
    channels.forEach((channel, index) => {
      if (!result.has(keyOf(channel))) result.set(keyOf(channel), index + 1);
    });
    return result;
  },

  channel<T>(number: number, channels: readonly T[]): T | null {
    return Number.isInteger(number) && number >= 1 && number <= channels.length ? channels[number - 1] : null;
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

  type(entry: LiveNumberState, digit: number, now: number, channelCount: number): { entry: LiveNumberState; ready: number | null } {
    if (!Number.isInteger(digit) || digit < 0 || digit > 9) return { entry, ready: null };
    const digits = (entry.digits.length >= LiveNumberEntry.MAX_DIGITS ? "" : entry.digits) + String(digit);
    const next = { digits, lastTyped: now };
    const number = Number(digits);
    const ready = digits.length >= LiveNumberEntry.MAX_DIGITS || number * 10 > channelCount;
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
  title: string;
  start: number;
  end: number;
}

/** Reminders show as a banner from two minutes before the programme until it ends; at most 50, soonest first. */
export const LiveReminderPolicy = {
  LEAD_TIME_MS: 120_000,
  LIMIT: 50,

  id(reminder: { channelKey: string; start: number }): string {
    return reminderId(reminder.channelKey, reminder.start);
  },

  /** Only a programme that has not started yet can have a reminder. */
  canRemind(programme: { start: number }, now: number): boolean {
    return programme.start > now;
  },

  toggled(reminder: LiveReminder, list: readonly LiveReminder[], now: number): LiveReminder[] {
    const current = LiveReminderPolicy.pruned(list, now);
    const id = LiveReminderPolicy.id(reminder);
    if (current.some((r) => LiveReminderPolicy.id(r) === id)) return current.filter((r) => LiveReminderPolicy.id(r) !== id);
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
      channel: r.channelKey, channelName: r.channelName, title: r.title,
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
      const { channel, channelName, title, start, end } = item as Record<string, unknown>;
      if (typeof channel !== "string" || !channel || typeof start !== "number" || typeof end !== "number") return [];
      return [{
        channelKey: channel,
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

/** Removes every profile's Live TV memory from this browser: sign-out, and another account adopting it. */
export function purgeAllLiveMemory(): void {
  const storage = browserStorage();
  const owned: string[] = [];
  try {
    for (let index = 0; storage && index < storage.length; index++) {
      const key = storage.key(index);
      if (key?.startsWith(LIVE_KEY_PREFIX)) owned.push(key);
    }
  } catch {
    // Storage unavailable: nothing could be kept there.
  }
  for (const key of owned) {
    try {
      storage?.removeItem(key);
    } catch {
      // Storage disabled: nothing more can be removed now.
    }
  }
  forgotten();
}

/** Removes a deleted profile's favourites, recent channels and reminders from this browser. */
export function forgetLiveProfile(profileId: string): void {
  const storage = browserStorage();
  for (const base of [LIVE_FAVOURITES_KEY, LIVE_RECENTS_KEY, LIVE_REMINDERS_KEY]) {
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

  constructor(storage: LiveStorage, profileId: string, now = Date.now()) {
    this.storage = storage;
    this.profileId = profileId;
    this.load(now);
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
    return this.reminders.some((r) => LiveReminderPolicy.id(r) === id);
  }

  toggleReminder(reminder: LiveReminder, now = Date.now()): void {
    this.current(now);
    this.saveReminders(LiveReminderPolicy.toggled(reminder, this.reminders, now));
  }

  dismissReminder(reminder: LiveReminder): void {
    this.current();
    const id = LiveReminderPolicy.id(reminder);
    this.saveReminders(this.reminders.filter((r) => LiveReminderPolicy.id(r) !== id));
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
    const channel = resolve(reminder.channelKey);
    if (channel === null || channel === undefined) return null;
    this.dismissReminder(reminder);
    return channel;
  }

  /** Reads the memory again first when it was forgotten since, so a change never writes the old lists back. */
  private current(now = Date.now()): void {
    if (this.readAt !== forgottenCount) this.load(now);
  }

  private saveReminders(list: LiveReminder[]): void {
    this.reminders = list;
    this.write(LIVE_REMINDERS_KEY, list.length ? LiveReminderPolicy.encode(list) : null);
    this.changed();
  }

  private load(now: number): void {
    this.readAt = forgottenCount;
    this.favourites = this.readList(LIVE_FAVOURITES_KEY);
    this.recents = this.readList(LIVE_RECENTS_KEY);
    const stored = LiveReminderPolicy.decode(this.read(LIVE_REMINDERS_KEY));
    this.reminders = LiveReminderPolicy.pruned(stored, now);
    if (this.reminders.length !== stored.length) {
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
    } catch {
      // Storage refused (private browsing or a full quota): the change still holds for this visit.
    }
  }

  private changed(): void {
    for (const listener of [...this.listeners]) listener();
  }
}
