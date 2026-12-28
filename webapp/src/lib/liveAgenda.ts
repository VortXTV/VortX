import { plainDisplayText, isolateDisplayText } from "./displayText";
import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { localRecommendationSlot } from "./profiles";
import { localAgendaKey, nativeAgendaKey, matchupDelimiter, type LiveGuideChannel, type LiveGuideProgramme, type LiveStorage } from "./liveGuide";
import type { LiveViewer } from "./liveLineup";

export interface AgendaStation {
  key: string;
  label: string;
  channel: LiveGuideChannel;
  playable(): boolean;
  listing(): { list: LiveGuideProgramme[]; eventChannel: boolean; at: number; stationVerified: boolean; failedAt?: number } | undefined;
}

type Label = { kind: "team" | "league"; name: string; key: string; fromTitle: boolean };
export type Broadcast = { station: AgendaStation; show: LiveGuideProgramme; index: number };
export type AgendaEvent = { key: string; title: string; labels: Label[]; broadcasts: Broadcast[] };

/** Local midnights may be 23 or 25 hours apart. A manually chosen day keeps its date. */
export function agendaDay(at: number, step = 0) {
  const date = new Date(at);
  const boundary = (n: number) => new Date(date.getFullYear(), date.getMonth(), date.getDate() + n).getTime();
  return { start: boundary(step), end: boundary(step + 1) };
}

// Hide the whole risky string, including from accessible names. Do not parse a result or
// reconstruct a listing from either side of a score. Only published names may replace it.
const outcome = /\b(?:scores?|scored|results?|wins?|won|winners?|victory|beats?|defeats?|defeated|loses?|lost|draws?|drew|knocked out|eliminated|full[ -]?time|final whistle|gan[oó]|vence|derrota|victoire|vinc[ei]|sieg)\b|\p{N}+[^\p{N}]+\p{N}|比分|获胜|勝利|فاز/iu;
const scoreWord = String.raw`(?:\p{N}+|nil|zero|love|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve)`;
const writtenScore = new RegExp(String.raw`(?:^|[^\p{L}\p{N}])${scoreWord}\s*(?:[\p{Pd}:−/]|to|\s)\s*(?:${scoreWord}|all)(?![\p{L}\p{N}])`, "iu");
const unsafe = /[\p{Cc}\p{Cf}\uD800-\uDFFF]|:\/\/|(?:token|api[_-]?key|password)=/iu;
export function eventLabel(text: string, fallback = "Event details hidden"): string {
  return text.length > 512 || unsafe.test(text) || outcome.test(text) || writtenScore.test(text) ? fallback : text;
}

// Decoding a seemingly benign title can uncover an outcome. Apply the same
// suppression on both sides of conversion, before placing trusted isolates.
export function displayEvent(text: string, fallback = "Event details hidden"): string {
  return isolateDisplayText(eventLabel(plainDisplayText(eventLabel(text, fallback)), fallback));
}

const identity = (s: string) => s.normalize().toLowerCase().trim().replace(/\s+/g, " ");

const placeholder = /^(?:tbd|tbc|tba|to be (?:decided|confirmed|determined|announced)|unknown|n\/?a|null|undefined|bye|pending|team \d+)$/i;
const named = (text: string) => text.length <= 80 && !!eventLabel(text, "") && /\p{L}/u.test(text) && !placeholder.test(text.trim());

function eventLabels(show: LiveGuideProgramme, title: string): Label[] {
  const labels: Label[] = [];
  const add = (kind: Label["kind"], name: string, fromTitle: boolean) => {
    if (!named(name)) return;
    labels.push({ kind, name, fromTitle, key: canonicalJSONHashSync([kind, identity(name)], "agenda-follow-v1") });
  };
  // A literal "A v B" in the EPG supplies optional text filters, never confirmed team facts.
  // Keep the prefix only for a single explicitly separated competition, never a generic "Live".
  const parts = title.split(/\s*:\s+|\s+[–—-]\s+/);
  const sides = parts.length <= 2 ? parts[parts.length - 1].split(matchupDelimiter) : [];
  const pair = show.teams ?? sides;
  const consistent = !show.teams || sides.length !== 2 || sides.every((side, i) => identity(side) === identity(pair[i] ?? ""));
  if (consistent && pair.length === 2 && pair.every(named) && identity(pair[0]) !== identity(pair[1])) {
    for (const name of pair) add("team", name.trim(), !show.teams);
  }
  if (show.league) add("league", show.league, false);
  else if (parts.length === 2 && /\b(?:league|cup|championship|liga|nba|nfl|nhl|mlb|epl|uefa|fifa|ipl)\b/i.test(parts[0]))
    add("league", parts[0], true);
  return labels;
}

/** Programme ends are monotonic in the guide, including ties. Seek to this day per
 * station instead of walking every past/future programme for each filter keystroke. */
export function agendaEvents(stations: AgendaStation[], day: ReturnType<typeof agendaDay>, now: number) {
  const grouped = new Map<string, AgendaEvent>();
  let inspected = 0, truncated = false;
  outer: for (const station of stations) {
    const listing = station.listing();
    if (!listing || station.channel.noSchedule || now < listing.at) continue;
    const { list } = listing;
    let low = 0, high = list.length;
    while (low < high) {
      const mid = Math.floor((low + high) / 2);
      if (list[mid].end <= day.start) low = mid + 1; else high = mid;
    }
    for (let i = low; i < list.length && list[i].start < day.end; i++) {
      if (++inspected > 4096) { truncated = true; break outer; }
      const show = list[i];
      if (!(show.event ?? (station.channel.eventChannel || listing.eventChannel)) ||
          (show.estimatedEnd && show.start < day.start)) continue;
      const safe = eventLabel(show.title, "");
      const labels = eventLabels(show, safe);
      const pair = labels.filter(l => l.kind === "team").map(l => l.name);
      const title = safe || (pair.length === 2 ? pair.join(" v ") : "Event details hidden");
      // An exact instant and full ordered matchup are necessary. Do not group by
      // a generic sports title, a partial word, a reused provider ID or a tied slot.
      const exact = pair.length === 2 && !show.ambiguousStart && listing.stationVerified;
      const signature = exact
        ? [identity(title).replace(matchupDelimiter, " v "), labels.map(l => l.key)]
        : [station.key, JSON.stringify([show.occurrence?.event ?? show.id, show.title]), show.ambiguousStart ? i : null];
      const key = canonicalJSONHashSync([show.start, signature], "agenda-airing-v1");
      const broadcast = { station, show, index: i };
      const existing = grouped.get(key);
      if (existing) existing.broadcasts.push(broadcast);
      else grouped.set(key, { key, title, labels, broadcasts: [broadcast] });
    }
  }
  const events = [...grouped.values()].sort((a, b) => a.broadcasts[0].show.start - b.broadcasts[0].show.start);
  return { events, truncated };
}

const digest = (value: unknown): value is string => typeof value === "string" && /^[a-f0-9]{64}$/.test(value);
const MAX_FOLLOWS = 128, MAX_CHANGES = 512;

function decode(raw: string | null, owner: string) {
  const empty = { follows: new Set<string>(), channels: new Map<string, string>() };
  if (raw === null || raw === "retired") return empty;
  if (raw.length > 90_000) return;
  const data = JSON.parse(raw);
  if (!digest(data?.owner) || !Array.isArray(data.follows) || !Array.isArray(data.channels) || Object.keys(data).length !== 3 ||
      data.follows.length > MAX_FOLLOWS || data.channels.length > MAX_CHANGES || !data.follows.every(digest)) return;
  const follows = new Set<string>(data.follows);
  const channels = new Map<string, string>();
  for (const row of data.channels) {
    if (!Array.isArray(row) || row.length !== 2 || !row.every(digest) || channels.has(row[0])) return;
    channels.set(row[0], row[1]);
  }
  if (follows.size === data.follows.length) return data.owner === owner ? { follows, channels } : empty;
}

/** Private to this viewer and existing Live purge boundary. Do not persist provider
 * addresses, names, event text, filter queries, times, or playable routes. */
export class AgendaMemory {
  readonly key: string;
  follows = new Set<string>();
  channels = new Map<string, string>();
  private raw?: string | null;
  private storage: LiveStorage;
  private owner: string;
  readonly admitted: () => boolean;

  constructor(storage: LiveStorage, viewer: LiveViewer, admitted: () => boolean, generation?: string) {
    this.storage = storage;
    const slot = viewer.nativeScope ? localRecommendationSlot(viewer.id) : undefined;
    this.key = slot === undefined ? localAgendaKey(viewer.id, viewer.account, viewer.owner) : slot ? nativeAgendaKey(slot) : "";
    this.owner = canonicalJSONHashSync([this.key, viewer.account ?? null, viewer.owner, viewer.nativeScope,
      viewer.binding ?? null, generation ?? null], "agenda-owner-v1");
    this.admitted = () => admitted() && (slot === undefined || (!!slot && localRecommendationSlot(viewer.id) === slot));
    this.reload();
  }

  get editable(): boolean { return this.raw !== undefined; }

  reload(): void {
    this.raw = undefined;
    this.follows.clear();
    this.channels.clear();
    try {
      if (!this.admitted()) return;
      const raw = this.storage.getItem(this.key);
      const data = decode(raw, this.owner);
      if (!data || !this.admitted()) return;
      this.raw = raw;
      this.follows = data.follows;
      this.channels = data.channels;
    } catch { /* Malformed or inaccessible storage is read-only. */ }
  }

  current(): boolean {
    try {
      return this.editable && this.admitted() && this.storage.getItem(this.key) === this.raw && this.admitted();
    } catch { return false; }
  }

  toggle(key: string): boolean {
    const follows = new Set(this.follows);
    if (!follows.delete(key)) follows.add(key);
    return digest(key) && this.save(follows, this.channels);
  }

  correct(event: string, station?: string): boolean {
    const channels = new Map(this.channels);
    if (station === undefined) channels.delete(event);
    else if (digest(station)) channels.set(event, station);
    else return false;
    return digest(event) && this.save(this.follows, channels);
  }

  private save(follows: Set<string>, channels: Map<string, string>): boolean {
    if (follows.size > MAX_FOLLOWS || channels.size > MAX_CHANGES || !this.current()) return false;
    const value = follows.size || channels.size ? JSON.stringify({ owner: this.owner, follows: [...follows], channels: [...channels] }) : null;
    try {
      if (value === null) this.storage.removeItem(this.key);
      else this.storage.setItem(this.key, value);
      if (!this.admitted() || this.storage.getItem(this.key) !== value || !this.admitted()) return false;
      this.raw = value;
      this.follows = follows;
      this.channels = channels;
      return true;
    } catch { return false; }
  }
}
