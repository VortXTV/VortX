import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { liveLineupPrefix } from "./liveGuide";
import type { LiveGuideChannel, LiveStorage } from "./liveGuide";

export type LiveViewer = { account?: string; id: string; nativeScope: string; binding?: string; owner: boolean };
export type LiveGroup = { key: string; name: string; label: string; channels: LiveGuideChannel[] };
const groupKey = /^[a-f0-9]{64}$/;
const stationKey = /^station\.[a-f0-9]{64}$/;
const MAX_LENGTH = 2_500_000;

function defaults() {
  return { hidden: new Set<string>(), stations: new Set<string>(), known: null as Set<string> | null,
    order: [] as string[], within: new Map<string, string[]>() };
}
type Choices = ReturnType<typeof defaults>;

function encode(prefs: Choices): string | null {
  const { hidden, stations, known, order, within } = prefs;
  if (!hidden.size && !stations.size && !known && !order.length && !within.size) return null;
  return JSON.stringify({ hidden: [...hidden], stations: [...stations], known: known && [...known], order, within: [...within] });
}

function decode(raw: string | null): Choices | undefined {
  if (raw === null) return defaults();
  if (raw.length > MAX_LENGTH) return;
  const valid = (ids: unknown, format: RegExp): ids is string[] => Array.isArray(ids) &&
    ids.every(id => typeof id === "string" && format.test(id)) && new Set(ids).size === ids.length;
  try {
    const saved = JSON.parse(raw);
    if (!saved || Object.keys(saved).length !== 5 || !valid(saved.hidden, groupKey) || !valid(saved.stations, stationKey) ||
        (saved.known !== null && !valid(saved.known, groupKey)) || !valid(saved.order, groupKey) || !Array.isArray(saved.within)) return;
    const within = new Map<string, string[]>();
    for (const entry of saved.within) {
      if (!Array.isArray(entry) || entry.length !== 2 || typeof entry[0] !== "string" || !groupKey.test(entry[0]) ||
          within.has(entry[0]) || !valid(entry[1], stationKey)) return;
      within.set(entry[0], entry[1]);
    }
    return { hidden: new Set(saved.hidden), stations: new Set(saved.stations),
      known: saved.known && new Set<string>(saved.known), order: saved.order, within };
  } catch { return; }
}

function sortBy<T>(rows: T[], order: string[] | undefined, key: (row: T) => string): void {
  if (!order?.length) return;
  const rank = new Map(order.map((id, i) => [id, i]));
  rows.sort((a, b) => (rank.get(key(a)) ?? order.length) - (rank.get(key(b)) ?? order.length));
}

// A page can be incomplete. Preserve the positions of absent stations and groups.
function mergeOrder(previous: string[], next: string[]): string[] {
  const present = new Set(next);
  let index = 0;
  return previous.map(id => present.has(id) ? next[index++] : id).concat(next.slice(index));
}

/** The editor holds a private draft. Station hides span every group in this playlist. */
export class LiveDraft {
  readonly groups: LiveGroup[];
  private rows: LiveGuideChannel[];
  private choices: Choices;
  readonly revision: symbol;

  constructor(rows: LiveGuideChannel[], choices: Choices, revision: symbol) {
    this.rows = rows;
    this.choices = choices;
    this.revision = revision;
    const groups = new Map<string, LiveGroup>();
    for (const channel of rows) {
      for (const name of channel.groups?.size ? channel.groups.keys() : [""]) {
        let group = groups.get(name);
        if (!group) {
          group = { name: name || "Ungrouped", label: name, key: canonicalJSONHashSync(name, "live-group-v1"), channels: [] };
          groups.set(name, group);
        }
        group.channels.push(channel);
      }
    }
    this.groups = [...groups.values()];
    sortBy(this.groups, choices.order, group => group.key);
    for (const group of this.groups) sortBy(group.channels, choices.within.get(group.key), channel => channel.stationKey);
  }

  get hideNew(): boolean { return !!this.choices.known; }
  get filtering(): boolean { return this.hideNew || !!this.choices.hidden.size || !!this.choices.stations.size; }
  serialise(): string | null { return encode(this.choices); }

  groupHidden(group: LiveGroup): boolean {
    const { hidden, known } = this.choices;
    return hidden.has(group.key) || !!known && !known.has(group.key);
  }

  channelHidden(channel: LiveGuideChannel): boolean { return this.choices.stations.has(channel.stationKey); }

  toggleGroup(group: LiveGroup): void {
    if (this.groupHidden(group)) {
      this.choices.known?.add(group.key);
      this.choices.hidden.delete(group.key);
    } else this.choices.hidden.add(group.key);
  }

  toggleChannel(channel: LiveGuideChannel): void {
    const hidden = this.choices.stations;
    if (!hidden.delete(channel.stationKey)) hidden.add(channel.stationKey);
  }

  toggleNew(): void {
    if (this.hideNew) {
      for (const group of this.groups) if (this.groupHidden(group)) this.choices.hidden.add(group.key);
    }
    this.choices.known = this.hideNew ? null : new Set(this.groups.map(group => group.key));
  }

  move(group: LiveGroup | null, index: number, step: -1 | 1): void {
    const rows = group ? group.channels : this.groups;
    if (!rows[index] || !rows[index + step]) return;
    [rows[index], rows[index + step]] = [rows[index + step], rows[index]];
    if (group) {
      const within = this.choices.within;
      within.set(group.key, mergeOrder(within.get(group.key) ?? [], group.channels.map(row => row.stationKey)));
    } else this.choices.order = mergeOrder(this.choices.order, this.groups.map(row => row.key));
  }

  reset(): LiveDraft { return new LiveDraft(this.rows, defaults(), this.revision); }

  /** Keep the same station object for its pending reads, numbers and open programme.
   *  A hidden membership cannot supply artwork, a name or a sport classification. */
  applyLabels(): void {
    const rank = new Map<string, number>();
    for (const group of this.groups) if (!this.groupHidden(group)) rank.set(group.label, rank.size);
    for (const station of this.rows) {
      if (!station.groups || station.groups.size < 2) continue;
      let best = Infinity;
      station.eventChannel = false;
      for (const [label, alias] of station.groups) {
        const position = rank.get(label);
        if (position === undefined) continue;
        station.eventChannel ||= alias.eventChannel;
        if (position >= best) continue;
        station.name = alias.name;
        station.logo = alias.logo;
        best = this.choices.order.length ? position : 0;
      }
    }
  }

  visible(): LiveGuideChannel[] {
    const { order, within } = this.choices;
    if (!this.filtering && !order.length && !within.size) return this.rows;
    // First visible membership owns a shared station's position. With no group
    // move, keep the provider's interleaving, including across catalogue pages.
    const slots = new Map<LiveGuideChannel, LiveGuideChannel[]>();
    const grouped: LiveGuideChannel[] = [];
    for (const group of this.groups) {
      if (this.groupHidden(group)) continue;
      const list: LiveGuideChannel[] = [];
      for (const channel of group.channels) {
        if (this.channelHidden(channel) || slots.has(channel)) continue;
        slots.set(channel, list);
        if (order.length) grouped.push(channel);
        else list.push(channel);
      }
      list.reverse();
    }
    if (order.length) return grouped;
    const result: LiveGuideChannel[] = [];
    for (const row of this.rows) {
      const channel = slots.get(row)?.pop();
      if (channel) result.push(channel);
    }
    return result;
  }
}

/** Never fall back to an unscoped key or overwrite a newer tab's selection. */
export class LiveLineup {
  readonly key: string;
  readonly sourceDigest: string;
  readonly editable: boolean;
  private storage: LiveStorage;
  private admitted: () => boolean;
  private raw: string | null | undefined;
  private revision = Symbol();

  constructor(storage: LiveStorage, viewer: LiveViewer, transport: string, admitted: () => boolean, manifestId: string) {
    this.storage = storage;
    this.admitted = admitted;
    this.sourceDigest = canonicalJSONHashSync([viewer.account ?? null, viewer.owner,
      viewer.nativeScope, viewer.binding ?? null, transport, manifestId], "live-lineup-source-v1");
    this.key = liveLineupPrefix(viewer.id) + this.sourceDigest;
    try {
      if (admitted()) {
        const raw = storage.getItem(this.key);
        if (admitted()) this.raw = raw;
      }
    } catch { /* The guide can still be browsed without device preferences. */ }
    this.editable = this.raw !== undefined && !!decode(this.raw);
  }

  draft(rows: LiveGuideChannel[]): LiveDraft {
    return new LiveDraft(rows, decode(this.raw ?? null) ?? defaults(), this.revision);
  }

  get customised(): boolean { return this.editable && !!this.raw; }

  current(): boolean {
    try {
      return this.admitted() && (this.raw === undefined || this.storage.getItem(this.key) === this.raw) && this.admitted();
    } catch { return false; }
  }

  save(draft: LiveDraft): boolean {
    if (!this.editable || draft.revision !== this.revision) return false;
    const next = draft.serialise();
    if ((next?.length ?? 0) > MAX_LENGTH || !this.current()) return false;
    if (next === this.raw) return true;
    try {
      if (next === null) this.storage.removeItem(this.key);
      else this.storage.setItem(this.key, next);
      if (!this.admitted() || this.storage.getItem(this.key) !== next || !this.admitted()) return false;
      this.raw = next;
      this.revision = Symbol();
      return true;
    } catch { return false; }
  }
}
