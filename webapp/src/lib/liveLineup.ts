import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { liveLineupPrefix } from "./liveGuide";
import { hiddenRecommendations } from "./hiddenRecommendations";
import { liveLineupRetired } from "./profiles";
import type { LiveGuideChannel, LiveStorage } from "./liveGuide";

export type LiveViewer = { account?: string; id: string; nativeScope: string; binding?: string; owner: boolean };
export type LiveGroup = { key: string; name: string; label: string; channels: LiveGuideChannel[] };
const groupKey = /^[a-f0-9]{64}$/;
const stationKey = /^station\.[a-f0-9]{64}$/;
const MAX_LENGTH = 2_500_000;
const MAX_COLLECTIONS = 100;
const invalidText = /[\u0000-\u001f\u007f-\u009f\u202a-\u202e\u2066-\u2069\ud800-\udfff]|:\/\/|(?:token|password|api[_-]?key|authorization)\s*[=:]|(?:^|\s)(?:www\.|data:|magnet:|file:)/iu;
const nameError = "Use a name of up to 80 characters without links or control characters.";
type Collection = { key: string; name: string; follow: string; members: string[] };
export type PersonalGroup = LiveGroup & { follow: string };
const folded = (text: string) => text.trim().normalize().toLowerCase();

function label(value: unknown, limit = 80): value is string {
  return typeof value === "string" && value.length > 0 && value.length <= limit && !invalidText.test(value) &&
    value === value.trim().normalize();
}

function valid(ids: unknown, format: RegExp): ids is string[] {
  return Array.isArray(ids) && ids.every(id => typeof id === "string" && format.test(id)) && new Set(ids).size === ids.length;
}

function custom() {
  return { names: new Map<string, string>(), labels: new Map<string, string>(), numbers: new Map<string, number>(),
    prefix: "", collections: [] as Collection[] };
}

function readCustom(data: Record<string, unknown> | undefined): ReturnType<typeof custom> | undefined {
  const result = custom();
  if (data === undefined) return result;
  if (!data || Object.keys(data).length !== 5 || !(data.prefix === "" || label(data.prefix, 32)) ||
      !Array.isArray(data.collections) || data.collections.length > MAX_COLLECTIONS) return;
  result.prefix = data.prefix;
  for (const field of ["names", "labels", "numbers"] as const) {
    if (!Array.isArray(data[field])) return;
    const used = new Set<string | number>();
    for (const pair of data[field]) {
      if (!Array.isArray(pair) || pair.length !== 2) return;
      const [id, value] = pair;
      if (typeof id !== "string" || !(field === "labels" ? groupKey : stationKey).test(id) || result[field].has(id)) return;
      if (field === "numbers") {
        if (!Number.isInteger(value) || value < 1 || value > 9999 || used.has(value)) return;
        used.add(value);
        result.numbers.set(id, value);
      } else {
        if (!label(value) || used.has(folded(value))) return;
        used.add(folded(value));
        result[field].set(id, value);
      }
    }
  }
  const ids = new Set<string>(), names = new Set([...result.labels.values()].map(folded));
  for (const group of data.collections) {
    if (!group || Object.keys(group).length !== 4 || typeof group.key !== "string" || !groupKey.test(group.key) ||
        ids.has(group.key) || !label(group.name) || names.has(folded(group.name)) ||
        !(group.follow === "" || typeof group.follow === "string" && groupKey.test(group.follow)) ||
        !valid(group.members, stationKey) || (!!group.follow === !!group.members.length)) return;
    ids.add(group.key);
    names.add(folded(group.name));
    result.collections.push(group);
  }
  return result;
}

function defaults() {
  return { hidden: new Set<string>(), stations: new Set<string>(), known: null as Set<string> | null,
    order: [] as string[], within: new Map<string, string[]>(), ...custom() };
}
type Choices = ReturnType<typeof defaults>;

function encode(prefs: Choices, stamp?: string): string | null {
  const { hidden, stations, known, order, within } = prefs;
  const { names, labels, numbers, prefix, collections } = prefs;
  const edits = names.size || labels.size || numbers.size || prefix || collections.length
    ? { names: [...names], labels: [...labels], numbers: [...numbers], prefix, collections } : undefined;
  if (!edits && !hidden.size && !stations.size && !known && !order.length && !within.size) return null;
  return JSON.stringify({ hidden: [...hidden], stations: [...stations], known: known && [...known], order, within: [...within], edits, stamp: edits && stamp });
}

function decode(raw: string | null, stamp?: string): Choices | undefined {
  if (raw === null) return defaults();
  if (raw.length > MAX_LENGTH) return;
  try {
    const saved = JSON.parse(raw);
    // Earlier releases stored the hide rules directly. They still apply even
    // when the optional edits have no owner or belong to a previous viewer.
    const edits = stamp && saved?.stamp === stamp ? readCustom(saved.edits) : custom();
    if (!saved || !edits || Object.keys(saved).length !== 5 + Number("edits" in saved) + Number("stamp" in saved) ||
        !valid(saved.hidden, groupKey) || !valid(saved.stations, stationKey) ||
        (saved.known !== null && !valid(saved.known, groupKey)) || !valid(saved.order, groupKey) || !Array.isArray(saved.within)) return;
    const within = new Map<string, string[]>();
    for (const entry of saved.within) {
      if (!Array.isArray(entry) || entry.length !== 2 || typeof entry[0] !== "string" || !groupKey.test(entry[0]) ||
          within.has(entry[0]) || !valid(entry[1], stationKey)) return;
      within.set(entry[0], entry[1]);
    }
    return { hidden: new Set(saved.hidden), stations: new Set(saved.stations),
      known: saved.known && new Set<string>(saved.known), order: saved.order, within, ...edits };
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
  private source: string;
  private ranks?: Map<string, number>;

  constructor(rows: LiveGuideChannel[], choices: Choices, revision: symbol, source: string) {
    this.source = source;
    this.rows = rows;
    this.choices = choices;
    this.revision = revision;
    const groups = new Map<string, LiveGroup>();
    for (const channel of rows) {
      for (const name of channel.groups?.size ? channel.groups.keys() : [""]) {
        let group = groups.get(name);
        if (!group) {
          group = { name: name || "Ungrouped", label: name, key: canonicalJSONHashSync(name, "live-group-v1"), channels: [] };
          group.name = choices.labels.get(group.key) ?? group.name;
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
  serialise(stamp?: string): string | null { return encode(this.choices, stamp); }

  groupHidden(group: LiveGroup): boolean {
    const { hidden, known } = this.choices;
    return hidden.has(group.key) || !!known && !known.has(group.key);
  }

  channelHidden(channel: LiveGuideChannel): boolean { return this.choices.stations.has(channel.stationKey); }

  toggleGroup(group: LiveGroup): void {
    this.ranks = undefined;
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
    this.ranks = undefined;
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
    } else {
      this.ranks = undefined;
      this.choices.order = mergeOrder(this.choices.order, this.groups.map(row => row.key));
    }
  }

  reset(): LiveDraft { return new LiveDraft(this.rows, defaults(), this.revision, this.source); }

  snapshot(): LiveDraft {
    // A draft can temporarily exceed the device limit. Undo must still preserve
    // every hidden row. The arrays inside the maps are replaced, never mutated.
    const c = this.choices;
    return new LiveDraft(this.rows, { hidden: new Set(c.hidden), stations: new Set(c.stations),
      known: c.known && new Set(c.known), order: [...c.order], within: new Map(c.within),
      names: new Map(c.names), labels: new Map(c.labels), numbers: new Map(c.numbers),
      prefix: c.prefix, collections: [...c.collections] }, this.revision, this.source);
  }

  get prefix(): string { return this.choices.prefix; }
  stationName(row: LiveGuideChannel): string { return this.choices.names.get(row.stationKey) ?? ""; }
  stationNumber(row: LiveGuideChannel): string { return this.choices.numbers.get(row.stationKey)?.toString() ?? ""; }
  groupName(group: LiveGroup): string { return this.choices.labels.get(group.key) ?? ""; }

  private localName(row: LiveGuideChannel, original: string, prefix = this.prefix): string {
    const name = this.stationName(row);
    if (name) return name;
    return prefix && original.slice(0, prefix.length).toLowerCase() === prefix.toLowerCase()
      ? original.slice(prefix.length).trim() || original : original;
  }

  displayName(row: LiveGuideChannel, group?: LiveGroup, prefix = this.prefix): string {
    const alias = group ? row.groups?.get(group.label) : this.presentation(row)?.alias;
    return this.localName(row, alias?.name ?? row.name, prefix);
  }

  preview(prefix: string): string {
    const text = prefix.trim().normalize();
    if (!text) return "Restore the full provider names. Custom names stay unchanged.";
    if (!label(text, 32) || invalidText.test(prefix)) return "Enter up to 32 characters without links or control characters.";
    const examples: string[] = [];
    let count = 0;
    for (const row of this.visible()) {
      const before = this.displayName(row, undefined, ""), after = this.displayName(row, undefined, text);
      if (before === after) continue;
      count++;
      if (examples.length < 3) examples.push(before + " → " + after);
    }
    return count ? count + " matching channels. " + examples.join(" · ") : "No visible names match this prefix.";
  }

  setPrefix(prefix: string): string {
    const text = prefix.trim().normalize();
    if (invalidText.test(prefix) || (text && !label(text, 32))) return "Enter up to 32 characters without links or control characters.";
    this.choices.prefix = text;
    return "";
  }

  editStation(row: LiveGuideChannel, name: string, number: string, occupied?: ReadonlySet<number>): string {
    const { names, numbers } = this.choices;
    const text = name.trim().normalize(), key = row.stationKey;
    if (!this.rows.includes(row) || invalidText.test(name) || (text && !label(text))) return nameError;
    if (text && ([...names].some(([id, value]) => id !== key && folded(value) === folded(text)) ||
        this.rows.some(other => row !== other && folded(this.displayName(other)) === folded(text)))) {
      return "Another channel already uses that name.";
    }
    if (number) {
      if (!/^[1-9][0-9]{0,3}$/.test(number)) return "Use a channel number from 1 to 9999.";
      const n = Number(number);
      if (row.providerNumbers?.includes(n) && row.providerNumbers.some(claim => claim !== n))
        return "The provider lists conflicting numbers for this channel. Choose a different number.";
      if (occupied?.has(n) || [...numbers].some(([id, value]) => id !== key && value === n) ||
          this.rows.some(other => row !== other && other.providerNumbers?.includes(n))) {
        return "That channel number is already in use.";
      }
      numbers.set(key, n);
    } else numbers.delete(key);
    if (text) names.set(key, text); else names.delete(key);
    return "";
  }

  private taken(name: string, except?: string): boolean {
    const text = folded(name);
    return this.groups.some(g => g.key !== except && folded(g.name) === text) ||
      this.choices.collections.some(g => g.key !== except && folded(g.name) === text) ||
      [...this.choices.labels].some(([id, value]) => id !== except && folded(value) === text);
  }

  rename(group: LiveGroup, name: string): string {
    const text = name.trim().normalize();
    if (!this.groups.includes(group) || invalidText.test(name) || (text && !label(text))) return nameError;
    if (text && this.taken(text, group.key)) return "Another group already uses that name.";
    if (text) this.choices.labels.set(group.key, text); else this.choices.labels.delete(group.key);
    group.name = text || group.label || "Ungrouped";
    return "";
  }

  /** Personal groups never provide visibility. Every stored member must qualify again. */
  collections(visible = this.visible()): PersonalGroup[] {
    if (!this.choices.collections.length) return [];
    const admitted = new Map(visible.map(row => [row.stationKey, row]));
    const groups = new Map(this.groups.map(group => [group.key, group]));
    return this.choices.collections.map(({ key, name, members, follow }) => {
      const source = groups.get(follow);
      const channels = source && !this.groupHidden(source)
        ? source.channels.filter(row => admitted.has(row.stationKey))
        : members.flatMap(id => admitted.get(id) ?? []);
      return { key, name, label: "", follow, channels };
    });
  }

  visibleGroups(visible = this.visible()): LiveGroup[] {
    const admitted = new Set(visible);
    const provider = this.groups.filter(group => !this.groupHidden(group))
      .map(group => ({ ...group, channels: group.channels.filter(row => admitted.has(row)) }));
    const names = new Map([["all channels", 1]]);
    return [...this.collections(visible), ...provider].filter(group => group.channels.length).map(group => {
      const base = invalidText.test(group.name) ? "Channel group" : group.name;
      const key = folded(base);
      let name = base, count = names.get(key) ?? 1;
      while (names.has(folded(name))) name = base + " (" + ++count + ")";
      names.set(folded(name), 1);
      names.set(key, count);
      return { ...group, name, key: canonicalJSONHashSync([this.source, group.key], "live-visible-group-v1") };
    });
  }

  setCollection(key: string | undefined, name: string, source: LiveGroup | LiveGuideChannel[]): string {
    const text = name.trim().normalize(), list = this.choices.collections;
    const prior = key ? list.find(item => item.key === key) : undefined;
    if (key && !prior) return "Group no longer available.";
    if (!prior && list.length >= MAX_COLLECTIONS) return "Remove a personal group before adding another.";
    if (invalidText.test(name) || !label(text)) return nameError;
    if (this.taken(text, key)) return "Another group already uses that name.";
    const group: Collection = { key: key ?? canonicalJSONHashSync([this.source, Date.now(), Math.random()], "live-personal-group-v1"),
      name: text, members: [], follow: "" };
    const visible = new Set(this.visible());
    if (Array.isArray(source)) {
      if (!source.every(row => visible.has(row)) || new Set(source).size !== source.length) return "Choose visible channels only.";
      const available = new Set([...visible].map(row => row.stationKey));
      const selected = source.map(row => row.stationKey);
      const keep = new Set(selected);
      // Keep dormant slots when editing a partial catalogue or a temporarily hidden group.
      const previous = prior?.members.filter(id => !available.has(id) || keep.has(id)) ?? [];
      group.members = mergeOrder(previous, selected);
      if (!group.members.length) return "Choose at least one visible channel.";
      const count = list.reduce((n, other) => n + (other === prior ? 0 : other.members.length), group.members.length);
      if (count * 75 > MAX_LENGTH) return "Choose fewer channels or follow a provider group to save space.";
    } else {
      if (!this.groups.includes(source) || this.groupHidden(source) || !source.channels.some(row => visible.has(row)))
        return "Choose a visible provider group.";
      group.follow = source.key;
    }
    if (prior) list[list.indexOf(prior)] = group; else list.push(group);
    return "";
  }

  removeCollection(key: string): void {
    this.choices.collections = this.choices.collections.filter(group => group.key !== key);
  }

  moveCollection(index: number, step: -1 | 1): void {
    const list = this.choices.collections;
    if (list[index] && list[index + step]) [list[index], list[index + step]] = [list[index + step], list[index]];
  }

  /** Without a group move, use the first eligible alias in the station's
   * own provider order. Preview and the guide must make the same choice. */
  private presentation(row: LiveGuideChannel) {
    if (!row.groups) return;
    if (!this.ranks) {
      this.ranks = new Map();
      for (const group of this.groups) if (!this.groupHidden(group)) this.ranks.set(group.label, this.ranks.size);
    }
    let best = Infinity, eventChannel = false, alias;
    for (const [label, entry] of row.groups) {
      const position = this.ranks.get(label);
      if (position === undefined) continue;
      eventChannel ||= entry.eventChannel;
      if (position >= best) continue;
      alias = entry;
      best = this.choices.order.length ? position : 0;
    }
    return alias && { alias, eventChannel };
  }

  /** Preserve the original station object, its schedule, and the untouched provider aliases. */
  applyLabels(): void {
    for (const station of this.rows) {
      const presentation = this.presentation(station);
      if (!presentation) continue;
      station.name = this.localName(station, presentation.alias.name);
      station.logo = presentation.alias.logo;
      station.eventChannel = presentation.eventChannel;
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

// The positive viewer grant follows every shared parent and the account data
// generation. Its opaque slot lets the roster retire a deleted, later reused ID.
function personalisation(viewer: LiveViewer, key: string) {
  const grant = hiddenRecommendations();
  if (!grant || grant.id !== viewer.id || grant.binding !== viewer.binding || liveLineupRetired(key) || !grant.current()) return;
  const stamp = grant.key + "." + canonicalJSONHashSync([key, grant.owner], "live-personalisation-v1");
  return { stamp, current: () => !liveLineupRetired(key) && grant.current() };
}

/** Never fall back to an unscoped key or overwrite a newer tab's selection. */
export class LiveLineup {
  readonly key: string;
  readonly sourceDigest: string;
  readonly readable: boolean;
  readonly editable: boolean;
  private storage: LiveStorage;
  private admitted: () => boolean;
  private raw: string | null | undefined;
  private revision = Symbol();
  private stamp?: string;

  constructor(storage: LiveStorage, viewer: LiveViewer, transport: string, admitted: () => boolean, manifestId: string) {
    this.storage = storage;
    this.admitted = admitted;
    this.sourceDigest = canonicalJSONHashSync([viewer.account ?? null, viewer.owner,
      viewer.nativeScope, viewer.binding ?? null, transport, manifestId], "live-lineup-source-v1");
    this.key = liveLineupPrefix(viewer.id) + this.sourceDigest;
    try {
      if (admitted()) {
        const grant = personalisation(viewer, this.key);
        this.stamp = grant?.stamp;
        this.admitted = () => admitted() && (!grant || grant.current());
        const raw = storage.getItem(this.key);
        if (this.admitted()) this.raw = raw;
      }
    } catch { /* Do not assume an unreadable playlist had no hidden channels. */ }
    this.readable = this.raw !== undefined && !!decode(this.raw, this.stamp);
    this.editable = !!this.stamp && this.readable;
  }

  draft(rows: LiveGuideChannel[]): LiveDraft {
    // A damaged optional field cannot reopen hidden groups or channels. Keep
    // independently valid visibility rules read-only, otherwise withhold the list.
    const choices = this.raw === undefined ? undefined : decode(this.raw, this.editable && this.admitted() ? this.stamp : undefined);
    return new LiveDraft(rows, choices ?? { ...defaults(), known: new Set() }, this.revision, this.sourceDigest);
  }

  get numbers(): ReadonlyMap<string, number> {
    if (!this.editable || !this.admitted()) return new Map();
    return decode(this.raw ?? null, this.stamp)?.numbers ?? new Map();
  }

  get customised(): boolean { return !this.readable || !!this.raw; }

  current(): boolean {
    try {
      return this.admitted() && (this.raw === undefined || this.storage.getItem(this.key) === this.raw) && this.admitted();
    } catch { return false; }
  }

  save(draft: LiveDraft, undo?: (() => boolean)[]): boolean {
    if (!this.editable || draft.revision !== this.revision) return false;
    const next = draft.serialise(this.stamp);
    if ((next?.length ?? 0) > MAX_LENGTH || !this.current()) return false;
    if (next === this.raw) return true;
    const previous = this.raw;
    try {
      if (next === null) this.storage.removeItem(this.key);
      else this.storage.setItem(this.key, next);
      if (!this.admitted() || this.storage.getItem(this.key) !== next || !this.admitted()) return false;
      this.raw = next;
      const revision = this.revision = Symbol();
      // A multi-playlist import can run out of space on a later write. Restore
      // this exact snapshot only while both the viewer and our write still match.
      undo?.push(() => {
        if (previous === undefined || this.revision !== revision || !this.current()) return false;
        try {
          if (previous === null) this.storage.removeItem(this.key);
          else this.storage.setItem(this.key, previous);
          if (this.storage.getItem(this.key) !== previous || !this.admitted()) return false;
          this.raw = previous;
          this.revision = Symbol();
          return true;
        } catch { return false; }
      });
      return true;
    } catch { return false; }
  }
}

type GroupSettings = { home: string; last: string; favourites: string[] };

function groupSettings(raw: string | null, stamp?: string): GroupSettings | undefined {
  if (raw === null) return { home: "", last: "", favourites: [] };
  if (raw.length > 45_000) return;
  try {
    const data = JSON.parse(raw);
    if (data && Object.keys(data).length === ("stamp" in data ? 4 : 3) && [data.home, data.last].every(key =>
      typeof key === "string" && (!key || groupKey.test(key))) &&
      valid(data.favourites, stationKey) && data.favourites.length <= 500)
      return stamp && data.stamp === stamp ? data : groupSettings(null);
  } catch { /* Preserve an unreadable record. */ }
  return;
}

/** One Home row and one favourite order span all currently admitted installations. */
export class LiveGroupChoices {
  readonly key: string;
  readonly editable: boolean;
  private storage: LiveStorage;
  private admitted: () => boolean;
  private raw: string | null | undefined;
  private settings: GroupSettings;
  private stamp?: string;

  constructor(storage: LiveStorage, viewer: LiveViewer, admitted: () => boolean) {
    this.storage = storage;
    this.admitted = admitted;
    this.key = liveLineupPrefix(viewer.id) + "groups." + canonicalJSONHashSync(
      [viewer.account ?? null, viewer.owner, viewer.nativeScope, viewer.binding ?? null], "live-groups-v1");
    try {
      if (admitted()) {
        const grant = personalisation(viewer, this.key);
        if (grant) {
          this.stamp = grant.stamp;
          this.admitted = () => admitted() && grant.current();
          const raw = storage.getItem(this.key);
          if (this.admitted()) this.raw = raw;
        }
      }
    } catch { /* Reading Live is still possible without local preferences. */ }
    const parsed = this.raw === undefined ? undefined : groupSettings(this.raw, this.stamp);
    this.editable = !!parsed;
    this.settings = parsed ?? groupSettings(null)!;
  }

  get home(): string { return this.admitted() ? this.settings.home : ""; }
  get last(): string { return this.admitted() ? this.settings.last : ""; }

  arrange(rows: LiveGuideChannel[]): LiveGuideChannel[] {
    if (this.admitted()) sortBy(rows, this.settings.favourites, row => row.stationKey);
    return rows;
  }

  current(): boolean {
    try { return this.editable && this.admitted() && this.storage.getItem(this.key) === this.raw && this.admitted(); }
    catch { return false; }
  }

  saveFavouriteOrder(rows: LiveGuideChannel[], keys: readonly string[]): boolean {
    const aliases = new Map(rows.map(row => [row.legacyKey, row.stationKey]));
    const members = new Set(keys.map(key => aliases.get(key) ?? key).filter(key => stationKey.test(key)));
    const previous = this.settings.favourites.filter(key => members.has(key));
    const order = [...new Set([...previous, ...members])];
    const selected = rows.map(row => row.stationKey);
    return selected.every(key => members.has(key)) && this.save({ favourites: mergeOrder(order, selected) });
  }

  save(change: Partial<GroupSettings>): boolean {
    const next = { ...this.settings, ...change };
    const data = JSON.stringify({ ...next, stamp: this.stamp });
    const parsed = groupSettings(data, this.stamp);
    if (!parsed || !this.current()) return false;
    const raw = next.last || next.home || next.favourites.length ? data : null;
    if (raw === this.raw) return true;
    try {
      if (raw === null) this.storage.removeItem(this.key);
      else this.storage.setItem(this.key, raw);
      if (!this.admitted() || this.storage.getItem(this.key) !== raw || !this.admitted()) return false;
      this.settings = parsed;
      this.raw = raw;
      return true;
    } catch { return false; }
  }
}
