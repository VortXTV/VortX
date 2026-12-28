import { canonicalJSONHashSync } from "./nativeProfileEvents";
import type { LiveGuideChannel } from "./liveGuide";
import type { Addon } from "./types";
import { isSchedule } from "./series";
import type { LiveGroup } from "./liveLineup";

// A device restriction must still cover the same installed link after switching
// profiles or signing out. No labels, addresses, account IDs or grants are saved.
export const LIVE_LOCKS_KEY = "vortx.web.live-locks.v1";
let revision = 0;
if (typeof window !== "undefined") window.addEventListener?.("storage", ({ key }) => {
  if (key === LIVE_LOCKS_KEY || key === null) { revision++; forgetLiveMembership(); }
});
const MAX_LENGTH = 2_500_000;
function sourceKey(transport: string) {
  let address = transport.trim().replace(/^stremio:\/\//i, "https://");
  try {
    const url = new URL(address);
    url.hash = "";
    address = url.href;
  } catch { /* Keep an invalid address distinct. */ }
  return canonicalJSONHashSync(address, "live-lock-source-v1");
}
const channelKey = (id: string) => canonicalJSONHashSync(id, "live-lock-channel-v1");
const digest = (v: unknown): v is string => typeof v === "string" && /^[a-f0-9]{64}$/.test(v);
const ids = (v: unknown): v is string[] => Array.isArray(v) && v.every(digest) && new Set(v).size === v.length;
type Rule = { owner: string; edits: boolean; groups: Map<string, string[]>; channels: Set<string> };
type Rules = Map<string, Rule>;
type Target = LiveGroup | LiveGuideChannel;

type Installation = { addon: Addon; current(): boolean };
type Membership = Installation & { denied: Set<string>; complete: boolean };
type Evidence = { ambiguous: boolean; count: number; aliases: Map<string, Set<string>>; vetoes: Map<string, Set<string>> };
// Only Live can publish membership. Retain opaque vetoes, never a permission to play,
// and keep the viewer and installation checks independent of the mounted guide.
let published: { stamp: string | null | undefined; sources: Map<string, Membership> } | undefined;
// Expiring a grant (a viewer change or a replaced manifest) never proves a
// station left a locked group. Keep only opaque denials, without viewer data,
// until this installation publishes a complete replacement or its locks change.
const withheldIds = new Map<string, { rule: string; ids: Set<string> }>();
const lockStamp = (r: Rule) => JSON.stringify([r.owner, [...r.groups], [...r.channels]]);
export function forgetLiveMembership() { published = undefined; }

export const LIVE_MEMBERSHIP_CHANGED = "vortx:live-membership";
function notifyMembership() {
  if (typeof window !== "undefined") window.dispatchEvent?.(new Event(LIVE_MEMBERSHIP_CHANGED));
}

// Stop using the previous listing for admission at the start of a reload. Its
// known vetoes remain useful to unbound saves until a complete replacement.
export function beginLiveMembership() {
  if (!published) return;
  const sources = new Map<string, Membership>();
  for (const [key, source] of published.sources) {
    if (source.current()) sources.set(key, { ...source, complete: false });
  }
  published = { stamp: published.stamp, sources };
  notifyMembership();
}

function identities(value: unknown, includeVideos = true): string[] | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return;
  const row = value as Record<string, unknown>;
  const hints = row.behaviorHints as Record<string, unknown> | undefined;
  const ids = [row.id, row.metaId, row.resumeId, row.videoId, row.defaultVideoId, hints?.defaultVideoId];
  if (includeVideos && row.videos != null) {
    if (!Array.isArray(row.videos) || row.videos.length > 4096) return;
    for (const video of row.videos) ids.push(video?.id, video?.videoId, video?.behaviorHints?.defaultVideoId);
  }
  const result: string[] = [];
  for (const id of ids) {
    if (id == null || id === "") continue;
    if (typeof id !== "string" || id.length > 2048 || !id.trim() || /[\uD800-\uDFFF]/u.test(id)) return;
    result.push(id);
  }
  return result;
}

function encode(rules: Rules): string | null {
  return rules.size ? JSON.stringify([...rules].map(([key, r]) => [key, r.owner, r.edits, [...r.groups], [...r.channels]])) : null;
}

function decode(raw: string | null | undefined): Rules | undefined {
  const rules: Rules = new Map();
  if (raw === null) return rules;
  if (!raw || raw.length > MAX_LENGTH) return;
  try {
    const rows = JSON.parse(raw);
    if (!Array.isArray(rows) || !rows.length) return;
    for (const row of rows) {
      if (!Array.isArray(row) || row.length !== 5) return;
      const [key, owner, edits, entries, channels] = row;
      if (!digest(key) || rules.has(key) || !digest(owner) || typeof edits !== "boolean" ||
          !ids(channels) || !Array.isArray(entries) || (!edits && !entries.length && !channels.length)) return;
      const groups = new Map<string, string[]>();
      for (const pair of entries) {
        if (!Array.isArray(pair) || pair.length !== 2 || !digest(pair[0]) || groups.has(pair[0]) ||
            !ids(pair[1]) || !pair[1].length) return;
        groups.set(pair[0], pair[1]);
      }
      rules.set(key, { owner, edits, groups, channels: new Set(channels) });
    }
    return rules;
  } catch { return; }
}

function read() {
  try { return localStorage.getItem(LIVE_LOCKS_KEY); } catch { return undefined; }
}

/** Resolve membership before labels, artwork, guide requests or personalisation.
 * A locked group vetoes the whole station, including aliases in another group.
 * Remember its known members too, as a later partial page may omit the group. */
export function liveLocks() {
  const generation = revision;
  let raw = read();
  let rules = decode(raw);
  if (published && published.stamp !== raw) forgetLiveMembership();
  if (rules) for (const [id, known] of withheldIds) {
    const rule = rules.get(id);
    if (!rule || known.rule !== lockStamp(rule)) withheldIds.delete(id);
  }
  let retired = false;
  const observed = new Map<string, Evidence>();
  let listing = published;
  const proofs = new Set<Membership>();
  let unbound: ((value: unknown) => boolean) | undefined;
  function current() {
    if (!retired && generation === revision && raw !== undefined && read() === raw &&
        (!proofs.size || (listing === published && [...proofs].every(source => source.current())))) return true;
    retired = true;
    return false;
  }
  function members(rule: Rule) {
    const set = new Set(rule.channels);
    for (const list of rule.groups.values()) for (const id of list) set.add(id);
    return set;
  }
  function restricted() {
    return !rules || [...rules.values()].some(rule => rule.groups.size || rule.channels.size);
  }
  // Observe before the catalogue drops repeated or nameless cards. Such rows can
  // veto another identity, but only displayable guide rows can prove a group exists.
  function observe(transport: string, rows: readonly unknown[], fallback: string | undefined, strict: boolean) {
    let data = observed.get(transport);
    if (!data) observed.set(transport, data = { ambiguous: false, count: 0, aliases: new Map(), vetoes: new Map() });
    if (!strict) data.ambiguous = true;
    const add = (map: Map<string, Set<string>>, key: string, id: string) => {
      if (!map.has(key)) map.set(key, new Set());
      map.get(key)!.add(id);
    };
    for (const row of rows) {
      const item = row as Record<string, unknown>;
      const ids = identities(row);
      if (!ids || typeof item?.id !== "string" || !item.id.trim()) { data.ambiguous = true; continue; }
      if ((data.count += ids.length) > 250_000) { data.ambiguous = true; return; }
      for (const other of ids) if (other !== item.id) {
        add(data.aliases, item.id, other);
        add(data.aliases, other, item.id);
      }
      const display = typeof item.name === "string" && item.name.trim() && typeof item.type === "string" &&
        item.type.trim() && !/[\uD800-\uDFFF]/u.test(item.type + item.name);
      // liveGroupNames uses the first populated field for presentation. A later
      // field can still supply negative evidence about the same station.
      let labelled = false;
      for (const field of [item["group-title"], item.group, item.groups, item.category, item.categories, item.genre, item.genres]) {
        if (field == null) continue;
        const list = Array.isArray(field) ? field : [field];
        if (list.length > 512 || (data.count += list.length) > 250_000) { data.ambiguous = true; return; }
        const veto = labelled || !display;
        for (const name of list) {
          if (typeof name !== "string" || name.length > 2048 || /[\uD800-\uDFFF]/u.test(name)) {
            data.ambiguous = true;
            continue;
          }
          if (!name.trim()) continue;
          labelled = true;
          if (veto) add(data.vetoes, name.trim().normalize(), item.id);
        }
      }
      if (!display && !labelled) add(data.vetoes, fallback?.trim().normalize() ?? "", item.id);
    }
  }
  // Hidden and disputed stations can have a different video ID on another rail.
  // Resolve aliases only within the exact installation that supplied the evidence.
  function avoidsStations(transport: string, hidden: Set<string>) {
    const aliases = observed.get(transport)?.aliases;
    if (aliases) for (const id of hidden) for (const alias of aliases.get(id) ?? []) hidden.add(alias);
    return (row: unknown) => !hidden.size || !!identities(row)?.every(id => !hidden.has(id));
  }
  function visible(rows: LiveGuideChannel[], incomplete: string[] = [], installations?: Installation[]) {
    if (!rules || !current()) return [];
    if (!restricted()) return rows;
    // Another page of the same source may put an apparently public station in
    // a locked group. An incomplete or failed cursor cannot disprove that link.
    const withheld = new Set<Rule>();
    for (const transport of incomplete) {
      const rule = rules.get(sourceKey(transport));
      if (rule?.groups.size) withheld.add(rule);
    }
    const sources = new Map<string, Rule | undefined>();
    const denied = new Map<Rule, Set<string>>();
    const labels = new Map<string, string>();
    const verified = new Map<Rule, Set<string>>();
    function group(name: string) {
      if (!labels.has(name)) labels.set(name, canonicalJSONHashSync(name, "live-group-v1"));
      return labels.get(name)!;
    }
    const keys = new Map<LiveGuideChannel, string>();
    // Different types can describe the same station. A later group membership
    // must veto earlier aliases before any of the playlist can be displayed.
    for (const row of rows) {
      if (!sources.has(row.addonBase)) sources.set(row.addonBase, rules.get(sourceKey(row.addonBase)));
      const rule = sources.get(row.addonBase);
      if (!rule) continue;
      if (!denied.has(rule)) denied.set(rule, members(rule));
      const id = channelKey(row.id);
      keys.set(row, id);
      for (const name of row.groups?.size ? row.groups.keys() : [""]) {
        const key = group(name);
        if (!rule.groups.has(key)) continue;
        if (!verified.has(rule)) verified.set(rule, new Set());
        verified.get(rule)!.add(key);
        denied.get(rule)!.add(id);
      }
    }
    for (const [transport, data] of observed) {
      const rule = rules.get(sourceKey(transport));
      if (!rule) continue;
      if (data.ambiguous && rule.groups.size) withheld.add(rule);
      if (!denied.has(rule)) denied.set(rule, members(rule));
      const veto = denied.get(rule)!;
      for (const [name, ids] of data.vetoes) if (rule.groups.has(group(name))) {
        for (const id of ids) veto.add(channelKey(id));
      }
      // A station can repeat with a different video or default video ID on another rail.
      const queue = [...data.aliases.keys()].filter(id => veto.has(channelKey(id)));
      for (const id of queue) for (const alias of data.aliases.get(id) ?? []) {
        const digest = channelKey(alias);
        if (!veto.has(digest)) { veto.add(digest); queue.push(alias); }
      }
    }
    if (installations && current()) {
      const next = new Map<string, Membership>();
      for (const source of installations) {
        const key = sourceKey(source.addon.transportUrl);
        const rule = rules.get(key);
        if (!rule) continue;
        // Different transport spellings can resolve to one locked playlist.
        // Neither installation can establish an exclusive membership proof.
        const duplicate = next.get(key);
        if (duplicate && rule.groups.size) {
          duplicate.complete = false;
          withheld.add(rule);
          continue;
        }
        if (!source.current()) {
          if (rule.groups.size) withheld.add(rule);
          continue;
        }
        const complete = !withheld.has(rule) && (verified.get(rule)?.size ?? 0) === rule.groups.size;
        const veto = denied.get(rule) ?? members(rule);
        next.set(key, { ...source, complete, denied: veto });
      }
      for (const [key, proof] of next) {
        if (!proof.complete) for (const id of withheldIds.get(key)?.ids ?? []) proof.denied.add(id);
        withheldIds.set(key, { rule: lockStamp(rules.get(key)!), ids: proof.denied });
      }
      listing = published = { stamp: raw, sources: next };
      unbound = undefined;
      notifyMembership();
    }
    return current() ? rows.filter(row => {
      const rule = sources.get(row.addonBase);
      return !rule || (!withheld.has(rule) && !denied.get(rule)!.has(keys.get(row)!));
    }) : [];
  }
  // A bound provider can never borrow another installation's station membership.
  // Bookmarks without provenance must satisfy every applicable device restriction.
  function forSource(source?: Addon | string, includeVideos = true) {
    return projection(source, includeVideos, false);
  }
  // Only for a station that the caller already matched to a current guide row.
  // The returned metadata can still identify a newly restricted group or alias.
  function stationResponse(source: Addon | string) {
    return projection(source, true, true);
  }
  function projection(source: Addon | string | undefined, includeVideos: boolean, station: boolean) {
    if (!restricted()) return () => true;
    if (!rules) return () => false;
    const transport = typeof source === "string" ? source : source?.transportUrl;
    const key = transport !== undefined ? sourceKey(transport) : undefined;
    const blocked: Set<string>[] = [];
    const groups = key ? rules.get(key)?.groups : undefined;
    function permitsGroup(value: unknown) {
      if (!groups?.size || !value || typeof value !== "object") return true;
      const row = value as Record<string, unknown>;
      const fields = [row["group-title"], row.group, row.groups];
      if (station) fields.push(row.category, row.categories, row.genre, row.genres);
      for (const field of fields) {
        if (field == null) continue;
        const names = Array.isArray(field) ? field : [field];
        if (names.length > 512) return false;
        for (const name of names) {
          if (typeof name !== "string" || name.length > 2048 || /[\uD800-\uDFFF]/u.test(name)) return false;
          if (groups.has(canonicalJSONHashSync(name.trim().normalize(), "live-group-v1"))) return false;
        }
      }
      return true;
    }
    for (const [id, rule] of rules) {
      if (key !== undefined && key !== id) continue;
      const proof = listing?.sources.get(id);
      if (proof && listing === published && proof.current() &&
          (typeof source !== "object" || source.manifest === proof.addon.manifest)) {
        // A displayed station has its own exact grant even when a previous group
        // disappeared. An unverified film or stream cannot use that exception.
        if (!station && key !== undefined && rule.groups.size && !proof.complete) return () => false;
        proofs.add(proof);
        blocked.push(proof.denied);
      } else if (key !== undefined && rule.groups.size) return () => false;
      else if (rule.groups.size || rule.channels.size) blocked.push(withheldIds.get(id)?.ids ?? members(rule));
    }
    return (value: unknown) => {
      if (retired || generation !== revision || (proofs.size && listing !== published) || !value || typeof value !== "object") return false;
      const item = value as { type?: unknown; videos?: unknown };
      if (!station && (isSchedule(item) || (typeof item.type === "string" && isSchedule({ type: item.type.trim() })))) return false;
      if (!blocked.length) return true;
      const ids = identities(item, includeVideos);
      if (!ids || !permitsGroup(item)) return false;
      if (includeVideos && groups?.size && Array.isArray(item.videos) && !item.videos.every(permitsGroup)) return false;
      return ids.every(id => {
        const digest = channelKey(id);
        return !blocked.some(set => set.has(digest));
      });
    };
  }
  function allowsTitle(value: unknown) {
    return (unbound ??= forSource())(value);
  }

  function editor(transport: string, owner: string, admitted: () => boolean) {
    if (!rules || !digest(owner) || !current() || !admitted()) return;
    const key = sourceKey(transport);
    const previous = rules.get(key);
    if (previous && previous.owner !== owner) return;
    const original = raw;
    const groups = new Map(previous?.groups);
    const channels = new Set(previous?.channels);
    let edits = previous?.edits ?? false;
    const saved = [
      ...[...groups.keys()].map((id, i) => ({ id, label: "Locked group " + (i + 1), group: true })),
      ...[...channels].map((id, i) => ({ id, label: "Locked channel " + (i + 1), group: false })),
    ];
    const eligible = () => raw === original && current() && admitted();
    function selected(row: Target) {
      return "channels" in row ? groups.has(row.key) : channels.has(channelKey(row.id));
    }
    function toggle(row: Target) {
      if ("channels" in row) {
        if (!groups.delete(row.key)) groups.set(row.key, [...new Set(row.channels.map(c => channelKey(c.id)))]);
      } else {
        const id = channelKey(row.id);
        if (!channels.delete(id)) channels.add(id);
      }
    }
    function toggleSaved(index: number) {
      const row = saved[index];
      if (!row) return;
      if (row.group) {
        if (!groups.delete(row.id)) groups.set(row.id, previous!.groups.get(row.id)!);
      } else if (!channels.delete(row.id)) channels.add(row.id);
    }
    function changes() {
      const next = new Map(rules);
      if (edits || groups.size || channels.size) next.set(key, { owner, edits, groups, channels });
      else next.delete(key);
      return encode(next);
    }
    // Review is local, single-use and bound to this exact draft. It grants no
    // temporary viewing exception and cannot be replayed against a different page.
    function review() {
      const text = changes();
      if (!eligible() || (text?.length ?? 0) > MAX_LENGTH) return;
      const start = Date.now();
      let used = false;
      return () => {
        if (used) return false;
        used = true;
        const age = Date.now() - start;
        if (!(age >= 0 && age < 60_000) || changes() !== text || !eligible()) return false;
        try {
          if (text === null) localStorage.removeItem(LIVE_LOCKS_KEY);
          else localStorage.setItem(LIVE_LOCKS_KEY, text);
          if (read() !== text) return false;
          raw = text;
          rules = decode(text);
          unbound = undefined;
          proofs.clear();
          listing = published = undefined;
          if (rules && admitted() && current()) {
            const changed = rules.get(key);
            if (!changed || withheldIds.get(key)?.rule !== lockStamp(changed)) withheldIds.delete(key);
            return true;
          }
          retired = true;
          if (read() === text) {
            if (original == null) localStorage.removeItem(LIVE_LOCKS_KEY);
            else localStorage.setItem(LIVE_LOCKS_KEY, original);
          }
          return false;
        } catch { return false; }
      };
    }
    return { selected, toggle, toggleSaved, saved, review,
      removing: (index: number) => saved[index].group ? !groups.has(saved[index].id) : !channels.has(saved[index].id),
      get edits() { return edits; }, toggleEdits() { edits = !edits; },
      get summary() { return `${groups.size} group locks · ${channels.size} channel locks · Source edits ${edits ? "locked" : "available"}`; },
    };
  }
  return { current, observe, visible, avoidsStations, allowsTitle, forSource, stationResponse, editor,
    get available() { return !!rules; },
    get restricted() { return restricted(); },
    get protectedSettings() { return !rules || [...rules.values()].some(rule => rule.edits); },
    hasGroupLock: (transport: string) => !!rules?.get(sourceKey(transport))?.groups.size,
    protects: (transport: string) => !rules || rules.get(sourceKey(transport))?.edits === true,
  };
}
export type LiveLocks = ReturnType<typeof liveLocks>;
export type LiveLockDraft = NonNullable<ReturnType<LiveLocks["editor"]>>;
