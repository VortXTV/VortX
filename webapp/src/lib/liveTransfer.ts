import { linearStation } from "./liveAlternatives";
import { LiveLibraryPolicy, type LiveGuideChannel, type LivePrefs } from "./liveGuide";
import type { LiveDraft, LiveLineup } from "./liveLineup";
import { sha256Sync } from "./nativeProfileEvents";
import { readStrictJson } from "./themeJson";

const format = "vortx.live.1";
export const transferBytes = 65536;
const maxGroups = 64;
const text = new TextEncoder();
const digest = (value: unknown): value is string => typeof value === "string" && /^[a-f0-9]{64}$/.test(value);
const unique = (list: unknown): list is string[] => Array.isArray(list) && list.every(digest) && new Set(list).size === list.length;
const token = (...parts: string[]) => sha256Sync(text.encode([format, ...parts].join("\0")));
const safe = (value: string) => !!value && value === value.trim() && !/[\p{Cc}\ud800-\udfff]/u.test(value);
type File = { format: string; favourites: string[]; groups: { source: string; members: string[] }[] };
type Playlist = { lineup: LiveLineup; channels: LiveGuideChannel[] };
type Target = { playlist: Playlist; source: string; row: LiveGuideChannel };

function decode(raw: string): File | undefined {
  if (raw.length > transferBytes || text.encode(raw).length > transferBytes || readStrictJson(raw, 4) === undefined) return;
  const file = JSON.parse(raw) as File;
  if (!file || file.format !== format || Object.keys(file).length !== 3 || !unique(file.favourites) ||
      file.favourites.length > LiveLibraryPolicy.FAVOURITE_LIMIT || !Array.isArray(file.groups) ||
      file.groups.length > maxGroups || !(file.groups.length || file.favourites.length)) return;
  const groups = new Set<string>();
  for (const group of file.groups) {
    if (!group || !digest(group.source) || Object.keys(group).length !== 2 || !unique(group.members) || !group.members.length) return;
    groups.add(group.source + group.members.join(""));
  }
  return groups.size === file.groups.length ? file : undefined;
}

/** Tokens match only an exact installation and typed station. Never use the
 * device's station key, labels, provider groups, history or account identifiers. */
export function liveTransfer(playlists: Playlist[], visible: LiveGuideChannel[], memory: LivePrefs,
    admitted: () => boolean, arrange: (rows: LiveGuideChannel[]) => LiveGuideChannel[]) {
  const favourite = memory.favouriteTransfer();
  const current = () => admitted() && favourite.current();
  const allowed = new Set(visible);
  const byToken = new Map<string, Target>(), tokens = new Map<LiveGuideChannel, string>();
  const sources = new Map<Playlist, string>();
  const drafts = new Map<Playlist, LiveDraft>();
  const rows: LiveGuideChannel[] = [];
  if (!current()) return;
  for (const playlist of playlists) {
    const { channels, lineup } = playlist;
    const base = channels[0]?.addonBase;
    if (!base || !safe(base) || !lineup.editable || !lineup.current()) continue;
    const source = token(base);
    sources.set(playlist, source);
    const draft = lineup.draft(channels);
    drafts.set(playlist, draft);
    for (const row of draft.visible()) {
      if (!allowed.has(row) || row.ambiguousStation || !linearStation(row.type) || row.addonBase !== base ||
          !safe(row.type) || !safe(row.id)) continue;
      const key = token(base, row.type, row.id);
      if (byToken.has(key)) return;
      byToken.set(key, { playlist, source, row });
      tokens.set(row, key);
      rows.push(row);
    }
  }
  const favourites = arrange(LiveLibraryPolicy.channels(memory.favourites, rows));
  const known = new Set(favourites);
  function encode() {
    if (!current()) return;
    const file: File = { format, favourites: favourites.map(row => tokens.get(row)!), groups: [] };
    const seen = new Set<string>();
    for (const [playlist, draft] of drafts) {
      const source = sources.get(playlist)!;
      for (const group of draft.collections()) {
        const members = group.channels.flatMap(row => tokens.get(row) ?? []);
        const key = source + members.join("");
        if (members.length && !seen.has(key)) file.groups.push({ source, members });
        seen.add(key);
      }
    }
    const raw = JSON.stringify(file);
    return decode(raw) && current() ? raw : undefined;
  }
  function preview(raw: string) {
    const file = decode(raw);
    if (!file || !current()) return;
    const ids = new Set([...file.favourites, ...file.groups.flatMap(group => group.members)]);
    const matches = [...ids].filter(id => byToken.has(id));
    const additions = file.favourites.flatMap(key => {
      const target = byToken.get(key);
      return target && !known.has(target.row) ? [target.row.stationKey] : [];
    });
    const changes = new Map<Playlist, LiveDraft>();
    let groups = 0, skipped = 0;
    for (const { source, members } of file.groups) {
      const entries = members.flatMap(key => byToken.get(key) ?? []);
      if (entries.some(entry => entry.source !== source)) return;
      if (!entries.length) { skipped++; continue; }
      const { playlist } = entries[0];
      const draft = changes.get(playlist) ?? drafts.get(playlist)!.snapshot();
      const selected = entries.map(entry => entry.row);
      const existing = draft.collections();
      if (existing.some(group => group.channels.length === selected.length &&
          group.channels.every((row, i) => row === selected[i]))) { skipped++; continue; }
      const names = new Set([...draft.groups, ...existing].map(group => group.name.toLowerCase()));
      let n = 1;
      while (names.has("imported group " + n)) n++;
      if (draft.setCollection(undefined, "Imported group " + n, selected)) return;
      groups++;
      changes.set(playlist, draft);
    }
    const fits = memory.favourites.length + additions.length <= LiveLibraryPolicy.FAVOURITE_LIMIT;
    const start = Date.now();
    let used = false;
    return { matched: matches.length, unavailable: ids.size - matches.length, groups, skipped,
      favourites: additions.length, fits, merge: !fits || !(groups || additions.length) ? undefined : () => {
        const age = Date.now() - start;
        if (used || age < 0 || age >= 60_000 || !current()) return false;
        used = true;
        const undo: (() => boolean)[] = [];
        if ([...changes].every(([playlist, draft]) => current() && playlist.lineup.save(draft, undo)) &&
            favourite.append(additions, admitted)) return true;
        for (const rollback of undo.reverse()) rollback();
        return false;
      } };
  }
  return { encode, preview };
}
