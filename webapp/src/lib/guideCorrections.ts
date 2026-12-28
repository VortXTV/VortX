import { httpUrl } from "./dom";
import { eventTag, localAgendaKey, nativeAgendaKey, type LiveGuideChannel, type LiveGuideProgramme, type LiveStorage } from "./liveGuide";
import type { LiveLineup, LiveViewer } from "./liveLineup";
import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { localRecommendationSlot } from "./profiles";
import { guideLanguage, preferredText, validXmlGuide, type XmlListing } from "./xmlGuide";

export type Listing = { list: LiveGuideProgramme[]; stationVerified: boolean; attributed: boolean; eventChannel: boolean };
export type Schedule = ({ state: "loaded"; at: number; failedAt?: number; corrected?: true } & Listing)
  | { state: "none"; at: number; limited?: true };
type Edit = { listing?: string; art?: string; minutes?: number };
export type GuideStation = { key: string; channel: LiveGuideChannel; source: string; label: string };
export type GuideSettings = {
  language: string; favourites: boolean; sources: Record<string, number>; stations: Record<string, Edit>; local: XmlListing[];
};

const MAX_LENGTH = 1_500_000;
const MAX_PROJECTED = 65536;
export const guideLimitNote = "Guide limit reached. Reduce the number of adjusted channels or use a smaller guide.";
const stationKey = (key: unknown): key is string => typeof key === "string" && /^[a-f0-9]{64}\.station\.[a-f0-9]{64}$/.test(key);
const isShift = (minutes: number) => Number.isInteger(minutes) && Math.abs(minutes) <= 720;
export const defaultGuide = (): GuideSettings => ({ language: "", favourites: false, sources: {}, stations: {}, local: [] });

function valid(value: GuideSettings): boolean {
  const object = (field: unknown) => !!field && typeof field === "object" && !Array.isArray(field);
  if (!object(value) || Object.keys(value).length !== 5 || typeof value.language !== "string" ||
      !guideLanguage(value.language) || typeof value.favourites !== "boolean" || !validXmlGuide(value.local) ||
      !object(value.sources) || !object(value.stations)) return false;
  const sources = Object.entries(value.sources), stations = Object.entries(value.stations);
  const listings = new Set(value.local.map(row => row.key));
  return sources.length <= 512 && stations.length <= 4096 &&
    sources.every(([key, minutes]) => (/^[0-9a-f]{64}$/.test(key) || (key === "xml" && listings.size > 0)) && isShift(minutes)) &&
    stations.every(([key, edit]) => stationKey(key) && object(edit) && Object.keys(edit).every(field =>
      (field === "listing" && edit.listing !== key && (stationKey(edit.listing) || listings.has(edit.listing!))) ||
      (field === "art" && stationKey(edit.art) && edit.art !== key) ||
      (field === "minutes" && isShift(edit.minutes!))));
}

/** Only explicit, uniquely visible programme sources can be linked. Edits never change
 * the station, the underlying provider listings, or a player's replay authority. */
export class GuideCorrections {
  readonly key: string;
  readonly stations = new Map<string, GuideStation>();
  readonly byChannel = new Map<LiveGuideChannel, GuideStation>();
  readonly admitted: () => boolean;
  settings = defaultGuide();
  private owner: string;
  private storage: LiveStorage;
  private raw?: string | null;
  private peek: (channel: LiveGuideChannel) => Schedule | undefined;
  private cache = new WeakMap<LiveGuideChannel, { input?: Schedule; result?: Schedule; count: number }>();
  private projected = 0;
  limited = false;
  private local = new Map<string, XmlListing>();
  private linked = new Map<LiveGuideChannel, LiveGuideChannel[]>();

  constructor(storage: LiveStorage, viewer: LiveViewer, generation: string, current: () => boolean,
    visible: LiveGuideChannel[], sources: Map<string, { lineup: LiveLineup }>, label: (c: LiveGuideChannel) => string,
    peek: (channel: LiveGuideChannel) => Schedule | undefined) {
    const slot = localRecommendationSlot(viewer.id);
    this.key = (viewer.nativeScope ? nativeAgendaKey(slot ?? "") : localAgendaKey(viewer.id, viewer.account, viewer.owner)) + ".guide";
    this.owner = canonicalJSONHashSync([this.key, generation], "guide-owner-v1");
    this.admitted = () => current() && slot !== null && (!viewer.nativeScope || !!slot) && localRecommendationSlot(viewer.id) === slot;
    this.peek = peek;
    this.storage = storage;
    try {
      if (!this.admitted()) return;
      const raw = storage.getItem(this.key);
      if (!this.admitted() || (raw?.length ?? 0) > MAX_LENGTH) return;
      if (raw !== null && raw !== "retired") {
        const data = JSON.parse(raw);
        if (typeof data?.owner !== "string" || !/^[a-f0-9]{64}$/.test(data.owner) || Object.keys(data).length !== 2 ||
            !valid(data.settings)) return;
        if (data.owner === this.owner) this.settings = data.settings;
      }
      this.raw = raw;
    } catch { return; }
    for (const row of this.settings.local) this.local.set(row.key, row);
    const seen = new Set<string>(), duplicates = new Set<string>();
    for (const c of visible) {
      if (seen.has(c.stationKey)) duplicates.add(c.stationKey);
      seen.add(c.stationKey);
    }
    for (const channel of visible) {
      const source = sources.get(channel.addonBase)?.lineup;
      if (!source?.editable || channel.ambiguousStation || duplicates.has(channel.stationKey) ||
          !channel.id || channel.id !== channel.id.trim() || /[\p{Cc}\p{Cf}\uD800-\uDFFF]|:\/\/|(?:token|api[_-]?key|password)=/iu.test(channel.id)) continue;
      const key = source.sourceDigest + "." + channel.stationKey;
      if (!stationKey(key)) continue;
      const station = { key, source: source.sourceDigest, channel, label: label(channel) };
      this.stations.set(key, station);
      this.byChannel.set(channel, station);
    }
    for (const [key, edit] of Object.entries(this.settings.stations)) {
      const from = this.stations.get(key), donor = edit.listing && this.stations.get(edit.listing);
      if (!from || !donor) continue;
      const targets = this.linked.get(donor.channel) ?? [];
      targets.push(from.channel);
      this.linked.set(donor.channel, targets);
    }
  }

  targets(donor: LiveGuideChannel): readonly LiveGuideChannel[] {
    return this.linked.get(donor) ?? [];
  }

  donor(channel: LiveGuideChannel): LiveGuideChannel | undefined {
    const row = this.byChannel.get(channel);
    return row && this.sourceOf(row, this.settings).donor?.channel;
  }

  get editable() { return this.raw !== undefined; }

  current(): boolean {
    try { return this.editable && this.admitted() && this.storage.getItem(this.key) === this.raw && this.admitted(); }
    catch { return false; }
  }

  /** A single listing can be linked to many stations. Count its cost for every
   * target, both before a save and when provider data arrives after the edit. */
  fits(settings: GuideSettings): boolean {
    let count = 0;
    for (const row of this.stations.values()) {
      const { local, donor, minutes } = this.sourceOf(row, settings);
      if (!local && !donor && !minutes) continue;
      const input = this.peek(donor?.channel ?? row.channel);
      count += local?.shows.length ?? (input?.state === "loaded" ? input.list.length : 0);
      if (count > MAX_PROJECTED) return false;
    }
    return true;
  }

  save(settings: GuideSettings): boolean {
    if (!valid(settings) || !this.fits(settings) || !this.current()) return false;
    const reset = !settings.favourites && !settings.language && !settings.local.length &&
      !Object.keys(settings.stations).length && !Object.keys(settings.sources).length;
    const raw = reset ? null : JSON.stringify({ owner: this.owner, settings });
    if ((raw?.length ?? 0) > MAX_LENGTH) return false;
    try {
      if (raw === null) this.storage.removeItem(this.key);
      else this.storage.setItem(this.key, raw);
      return this.storage.getItem(this.key) === raw && this.admitted();
    } catch { return false; }
  }

  artwork(channel: LiveGuideChannel, settings = this.settings): string {
    const station = this.byChannel.get(channel);
    const key = station && settings.stations[station.key]?.art;
    return (key && httpUrl(this.stations.get(key)?.channel.logo)) || httpUrl(channel.logo);
  }

  sourceOf(station: GuideStation, settings: GuideSettings) {
    const edit = settings.stations[station.key];
    const key = edit?.listing;
    const local = key?.startsWith("xml.") ? settings === this.settings ? this.local.get(key)
      : settings.local.find(row => row.key === key) : undefined;
    const mapped = key ? this.stations.get(key) : undefined;
    const donor = mapped && !mapped.channel.noSchedule ? mapped : undefined;
    // A retired mapping cannot carry offsets over to the fallback station.
    const source = local ? "xml" : donor?.source ?? (key ? "" : station.source);
    const minutes = source ? (settings.sources[source] ?? 0) + (edit?.minutes ?? 0) : 0;
    return { source, local, donor, minutes };
  }

  /** A mapping reads the original donor directly. A donor's edits never form a chain. */
  schedule(channel: LiveGuideChannel, settings = this.settings): Schedule | undefined {
    const station = this.byChannel.get(channel);
    if (!station) return this.peek(channel);
    const { local, donor, minutes } = this.sourceOf(station, settings);
    const input = local ? undefined : this.peek(donor?.channel ?? channel);
    const cached = settings === this.settings && this.cache.get(channel);
    if (cached) {
      if (cached.input === input && (local || donor || minutes)) return cached.result;
      this.projected -= cached.count;
      this.cache.delete(channel);
    }
    if (!local && !donor && !minutes) return input;
    if (donor && input?.state === "loaded" && !input.stationVerified) return { state: "none", at: input.at };
    const count = local?.shows.length ?? (input?.state === "loaded" ? input.list.length : 0);
    if (count + (settings === this.settings ? this.projected : 0) > MAX_PROJECTED) {
      if (settings === this.settings) this.limited = true;
      return { state: "none", limited: true, at: 0 };
    }
    const delta = minutes * 60000;
    const shifted = (row: LiveGuideProgramme): LiveGuideProgramme =>
      ({ ...row, start: row.start + delta, end: row.end + delta });
    let result: Schedule | undefined = input;
    if (local) {
      result = { state: "loaded", corrected: true, stationVerified: false, attributed: false, at: 0,
        eventChannel: local.names.some(([, name]) => eventTag({}, name) === true),
        list: local.shows.map((show, i) => shifted({ id: local.key + "." + i, start: show.start, end: show.end,
          event: show.event ?? eventTag({}, show.titles.map(([, title]) => title)),
          title: preferredText(show.titles, settings.language), overview: preferredText(show.descriptions, settings.language) })) };
    } else if (input?.state === "loaded") {
      result = { ...input, list: input.list.map(shifted), corrected: true, stationVerified: false, attributed: false,
        eventChannel: input.eventChannel || !!donor?.channel.eventChannel };
    }
    if (settings === this.settings) {
      this.projected += count;
      this.cache.set(channel, { input, result, count });
    }
    return result;
  }
}
