import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { liveLineupPrefix, type LiveGuideChannel, type LiveStorage } from "./liveGuide";
import type { LiveLineup, LiveViewer } from "./liveLineup";

type Playlist = { label: string; lineup: LiveLineup; supports(channel: LiveGuideChannel): boolean };
export type AlternativeStation = { key: string; channel: LiveGuideChannel; source: string; index: number };
type Pair = [string, string];
const MAX_LENGTH = 1_000_000;
const valid = (id: unknown): id is string => typeof id === "string" && /^[a-f0-9]{64}\.station\.[a-f0-9]{64}$/.test(id);

function decode(raw: string | null): Pair[] | undefined {
  if (raw === null) return [];
  if (raw.length > MAX_LENGTH) return;
  try {
    const pairs: unknown = JSON.parse(raw);
    if (!Array.isArray(pairs)) return;
    const seen = new Set<string>();
    for (const pair of pairs) {
      if (!Array.isArray(pair) || pair.length !== 2) return;
      const [a, b] = pair;
      if (!valid(a) || !valid(b) || a === b || seen.has(a + b) || seen.has(b + a)) return;
      seen.add(a + b);
    }
    return pairs;
  } catch { return; }
}

export function linearStation(type: string): boolean {
  return /^(?:tv|channel|channels|linear|iptv|live)$/i.test(type);
}

/** The first station in each pair is the primary. Neither identical names nor a shared
 *  backup imply another link. A pair stores only existing playlist and station digests. */
export class LiveAlternatives {
  readonly key: string;
  readonly editable: boolean;
  private raw?: string | null;
  private pairs: Pair[] = [];
  private endpoints: Set<string>;
  private storage: LiveStorage;
  private admitted: () => boolean;
  private retired = false;
  private playlists: Map<string, Playlist>;
  private build: () => AlternativeStation[];
  private indexed?: AlternativeStation[];
  private byKey = new Map<string, AlternativeStation>();
  private byChannel = new Map<LiveGuideChannel, AlternativeStation>();
  private links = new Map<AlternativeStation, Map<AlternativeStation, boolean>>();

  constructor(storage: LiveStorage, viewer: LiveViewer, admitted: () => boolean,
    visible: LiveGuideChannel[], playlists: Map<string, Playlist>, numbers: Map<string, number>) {
    this.storage = storage;
    this.admitted = admitted;
    this.playlists = playlists;
    this.key = liveLineupPrefix(viewer.id) + "alternatives." + canonicalJSONHashSync(
      [viewer.account ?? null, viewer.owner, viewer.nativeScope, viewer.binding ?? null], "live-alternatives-v1");
    let pairs: Pair[] | undefined;
    try {
      if (admitted()) {
        this.raw = storage.getItem(this.key);
        if (admitted()) pairs = decode(this.raw);
      }
    } catch { /* Device storage is optional. */ }
    this.editable = !!pairs;
    this.pairs = pairs ?? [];
    this.endpoints = new Set(this.pairs.flat());
    // The guide itself and ordinary unlinked playback need no second catalogue index.
    this.build = () => {
      const rows: AlternativeStation[] = [], duplicates = new Set<string>(), seen = new Set<string>();
      for (const ch of visible) {
        if (seen.has(ch.stationKey)) duplicates.add(ch.stationKey);
        seen.add(ch.stationKey);
      }
      for (const channel of visible) {
        const source = playlists.get(channel.addonBase);
        if (!source?.lineup.editable || !linearStation(channel.type) || channel.ambiguousStation ||
            !channel.id || channel.id !== channel.id.trim() || typeof channel.name !== "string" || !channel.name.trim() ||
            /[\uD800-\uDFFF]|:\/\/|(?:token|api[_-]?key|password)=/iu.test(channel.id) ||
            duplicates.has(channel.stationKey) || !source.supports(channel)) continue;
        const key = source.lineup.sourceDigest + "." + channel.stationKey;
        if (!valid(key)) continue;
        const n = numbers.get(channel.stationKey);
        const station = { key, channel, index: rows.length,
          source: source.label + (n ? " · Channel " + n : " · List position " + (rows.length + 1)) };
        this.byKey.set(key, station);
        this.byChannel.set(channel, station);
        rows.push(station);
      }
      const add = (from: AlternativeStation, to: AlternativeStation, primary: boolean) => {
        const links = this.links.get(from) ?? new Map<AlternativeStation, boolean>();
        links.set(to, primary);
        this.links.set(from, links);
      };
      for (const [a, b] of this.pairs) {
        const primary = this.byKey.get(a), backup = this.byKey.get(b);
        if (!primary || !backup) continue;
        add(primary, backup, false);
        add(backup, primary, true);
      }
      return rows;
    };
  }

  current(): boolean {
    if (this.retired || !this.editable) return false;
    try {
      if (this.admitted() && this.storage.getItem(this.key) === this.raw && this.admitted()) return true;
    } catch { /* A missing grant or newer draft retires this snapshot. */ }
    this.retired = true;
    return false;
  }

  get stations(): AlternativeStation[] {
    return this.current() ? this.indexed ??= this.build() : [];
  }

  /** A temporarily missing endpoint still rules out probing unrelated sources. */
  hasLink(channel: LiveGuideChannel): boolean {
    const playlist = this.playlists.get(channel.addonBase);
    return !!playlist && this.endpoints.has(playlist.lineup.sourceDigest + "." + channel.stationKey);
  }

  linkedStations(): Set<AlternativeStation> {
    return new Set(this.stations.length ? this.links.keys() : []);
  }

  private supported(row: AlternativeStation): boolean {
    return this.byKey.get(row.key) === row && !!this.playlists.get(row.channel.addonBase)?.supports(row.channel);
  }

  targets(channel: LiveGuideChannel): { row: AlternativeStation; primary: boolean }[] {
    if (!this.pairs.length || !this.stations.length) return [];
    const from = this.byChannel.get(channel);
    if (!from || !this.supported(from)) return [];
    return Array.from(this.links.get(from) ?? []).flatMap(([row, primary]) => this.supported(row) ? [{ row, primary }] : []);
  }

  connected(channel: LiveGuideChannel, target: LiveGuideChannel): boolean {
    if (!this.stations.length) return false;
    const from = this.byChannel.get(channel), to = this.byChannel.get(target);
    return !!from && !!to && !!this.links.get(from)?.has(to) && this.supported(from) && this.supported(to);
  }

  save(from: AlternativeStation, selected: Set<AlternativeStation>): boolean {
    if (!from || !this.current() || !this.supported(from)) return false;
    for (const row of this.links.get(from)?.keys() ?? []) if (!this.supported(row)) return false;
    const added = new Set(selected);
    for (const row of added) if (row === from || !this.supported(row)) return false;
    // A partially loaded or filtered list cannot erase links it did not display.
    const next = this.pairs.filter(([a, b]) => {
      const row = this.byKey.get(a === from.key ? b : b === from.key ? a : "");
      return !row || added.delete(row);
    });
    for (const row of added) next.push([from.key, row.key]);
    const value = next.length ? JSON.stringify(next) : null;
    if ((value?.length ?? 0) > MAX_LENGTH || !this.current()) return false;
    if (value === this.raw) return true;
    try {
      if (value === null) this.storage.removeItem(this.key);
      else this.storage.setItem(this.key, value);
      this.retired = true;
      return this.admitted() && this.storage.getItem(this.key) === value && this.admitted();
    } catch { return false; }
  }
}
