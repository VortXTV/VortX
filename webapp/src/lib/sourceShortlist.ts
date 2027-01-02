import { hasArchive } from "./archiveSource";
import { isSchedule } from "./series";
import { sourceQuickFilterFacts } from "./sourceQuickFilters";
import { decodedFloor } from "./sourceStall";
import catalogue from "./sourceBadgeCatalogue.json" with { type: "json" };
import {
  automaticQualityAllowed, catalogueLabels, continuityFacts, isWebReady, linkAvailability, matchesDirectFile, withoutCollectionHeadings, rankingFactors,
  releaseClassScore, resolutionOf, rowFacts, score, type RankedGroup, type SourceRowFacts,
} from "./streamRanking";
import { viewerLocal } from "./viewerLocal";
import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { sessionOwner } from "./vault";
import type { SourceRow } from "./sourcePaging";
import type { Settings } from "./settings";
import type { MetaItem, Stream, Video } from "./types";

const qualityNames = Object.keys(catalogue.lookup.quality);
const codecs = Object.entries(catalogue.lookup.facts).filter(([, id]) => id.startsWith("codec.")).map(([name]) => name);
const ranges = Object.entries(catalogue.lookup.pills).filter(([, id]) => id.startsWith("range.")).map(([name]) => name);
const languages = Object.keys(catalogue.languageNames).map(code => code.toUpperCase());

export function sourceTier(quality: string) {
  return { quality, range: "", codec: "", instant: false, language: "" };
}
export type SourceTier = ReturnType<typeof sourceTier>;
export interface ShortlistPreferences {
  version: 1;
  enabled: boolean;
  tiers: SourceTier[];
  preferData: boolean;
  layout: "default" | "compact" | "full";
  showCost: boolean;
  showTracks: boolean;
}
export function shortlistDefaults(): ShortlistPreferences {
  return { version: 1, enabled: false, tiers: [], preferData: false, layout: "default", showCost: false, showTracks: false };
}

export function tierKey(t: SourceTier) {
  return JSON.stringify([t.quality, t.range, t.codec, t.instant, t.language]);
}

function valid(value: ShortlistPreferences) {
  return value?.version === 1 && Object.keys(value).length === 7 && typeof value.enabled === "boolean" &&
    typeof value.preferData === "boolean" && typeof value.showCost === "boolean" && typeof value.showTracks === "boolean" &&
    ["default", "compact", "full"].includes(value.layout) && Array.isArray(value.tiers) && value.tiers.length <= 3 &&
    (!value.enabled || value.tiers.length > 0) && value.tiers.every(t => !!t && Object.keys(t).length === 5 &&
      qualityNames.includes(t.quality) && typeof t.instant === "boolean" && (t.range === "" || ranges.includes(t.range)) &&
      (t.codec === "" || codecs.includes(t.codec)) && (t.language === "" || languages.includes(t.language))) &&
    new Set(value.tiers.map(tierKey)).size === value.tiers.length;
}

/** Only fixed display choices enter this device-local slot. Never replace an unreadable or newer document. */
export function shortlistEditor(owner: { id: string; nativeBinding?: string; kids?: boolean; restricted?: boolean }) {
  if (owner.kids || owner.restricted) return null;
  const viewer = viewerLocal("source-shortlist");
  if (!viewer || owner.id !== viewer.id || owner.nativeBinding !== viewer.binding) return null;
  let raw: string | null, value: ShortlistPreferences, binding: string;
  try {
    const { session } = sessionOwner();
    if (session && (!(session.dataKey instanceof Uint8Array) || session.dataKey.length !== 32)) return null;
    binding = canonicalJSONHashSync([viewer.key, viewer.slot, session ? Array.from(session.dataKey) : null], "source-shortlist-viewer-v1");
    raw = localStorage.getItem(viewer.key);
    if (!viewer.current() || (raw && raw.length > 1024)) return null;
    const saved = raw === null ? null : JSON.parse(raw);
    if (raw !== null && (typeof saved?.binding !== "string" || !valid(saved?.preferences))) return null;
    value = saved?.binding === binding ? saved.preferences : shortlistDefaults();
  } catch { return null; }
  let retired = false;
  const current = () => {
    if (retired) return false;
    try { if (viewer.current() && localStorage.getItem(viewer.key) === raw && viewer.current()) return true; }
    catch { /* Never revive old controls after a storage failure. */ }
    retired = true;
    return false;
  };
  return {
    current, get value() { return value; },
    save(next: ShortlistPreferences) {
      if (!valid(next) || !current()) return false;
      try {
        const text = JSON.stringify({ binding, preferences: next });
        localStorage.setItem(viewer.key, text);
        raw = text;
        if (!current()) return false;
        value = JSON.parse(text).preferences;
        return true;
      } catch { return false; }
    },
  };
}

/** Series runtimes are commonly averages. A played file can supply its own duration instead. */
export function movieSeconds(meta: MetaItem): number | undefined {
  if (meta.type !== "movie" || isSchedule(meta) || typeof meta.runtime !== "string" ||
      (meta.videos != null && (!Array.isArray(meta.videos) || meta.videos.length > 1))) return;
  const text = meta.runtime.trim();
  const minutes = /^([1-9]\d{0,3})\s*(?:min(?:ute)?s?|m)$/i.exec(text);
  const hours = /^([1-9]\d?)\s*h(?:ours?)?(?:\s*([0-5]?\d)\s*(?:min(?:ute)?s?|m))?$/i.exec(text);
  const count = minutes ? Number(minutes[1]) : hours ? Number(hours[1]) * 60 + Number(hours[2] ?? 0) : 0;
  if (count && count <= 1440) return count * 60;
}

const mediaFile = /\.(?:mp4|m4v|webm|mov|mkv)$/i;
const supplement = /(?:^|[^a-z0-9])(?:samples?|trailers?|extras?|bonus)(?![a-z0-9])/i;
const pack = /(?:^|[^a-z0-9])(?:packs?|complete|seasons?\s*(?:\d+|pack))(?![a-z0-9])/i;
const multipart = /(?:^|[^a-z0-9])(?:(?:cd|dis[ck]|vol(?:ume)?)\s*\d+|\d+\s+of\s+\d+|s\d{1,3}e\d{1,4}\s*(?:[-+]|e)\s*(?:s\d+)?e?\d+)(?![a-z0-9])/i;
const episodeName = /(?:^|[^a-z0-9])(?:s[ ._-]*\d{1,3}[ ._-]*e[ ._-]*\d+|\d{1,2}x\d{1,4}|(?:e|ep|episode)[ ._-]*\d+)(?![a-z0-9])/i;
const fields = new Set(["name", "title", "description", "url", "infoHash", "fileIdx", "behaviorHints", "subtitles"]);
const hints = new Set(["filename", "bingeGroup", "notWebReady", "videoSize", "videoHash"]);

// Preserve the player's separate protection and installation gates too. Unknown transport
// extensions (including alternate routes, headers and licences) stay with the manual rows.
export function directPath(row: Stream, episode?: Video | null, title?: string): string | undefined {
  const url = row.url;
  if (!url || !/^https?:\/\/[^/]/i.test(url) || /[\s\\\p{Cc}]/u.test(url) || hasArchive(row) ||
      Object.keys(row).some(key => !fields.has(key)) || row.behaviorHints?.notWebReady ||
      Object.keys(row.behaviorHints ?? {}).some(key => !hints.has(key))) return;
  if (row.infoHash !== undefined || row.fileIdx !== undefined) {
    if (!/^[a-f0-9]{40}$/i.test(row.infoHash ?? "") || !Number.isSafeInteger(row.fileIdx) ||
        row.fileIdx! < 0 || linkAvailability(row) !== "Instant per add-on") return;
  }
  try {
    const parsed = new URL(url);
    if (parsed.username || parsed.password || !/^[a-z0-9.-]+\.[a-z]{2,}$/i.test(parsed.hostname) ||
        /\.(?:localhost|local|internal|lan|home|onion|arpa)$/i.test(parsed.hostname)) return;
    const path = decodeURIComponent(parsed.pathname);
    const leaf = path.slice(path.lastIndexOf("/") + 1);
    const filename = row.behaviorHints?.filename;
    if (filename && mediaFile.test(leaf) &&
        (!mediaFile.test(filename) || filename.split(".").pop()?.toLowerCase() !== leaf.split(".").pop()?.toLowerCase())) return;
    // A complete file name decides which episode a link opens. Its heading may
    // still describe the season or collection that holds this one file.
    const listing = episode === undefined ? row : withoutCollectionHeadings(row, episode);
    if (listing !== row && !matchesDirectFile(listing, episode ?? null, "renewal", undefined, title)) return;
    const headings = [listing.name, listing.title, listing.description];
    const labels = catalogueLabels(row, episode, title);
    if (pack.test(labels(path)) || (filename && pack.test(labels(filename))) ||
        [path, filename, ...headings].some(text => text && multipart.test(text))) return;
    if (headings.some(text => text && pack.test(labels(text))) && (!episode || !filename || leaf !== filename ||
        !/[ ._-]s\d{1,3}e\d{1,4}(?=[ ._])/i.test(filename) || !matchesDirectFile(row, episode, "renewal", undefined, title))) return;
    // A locator can veto a conflicting label but never supplies missing badges.
    const height = resolutionOf(row);
    for (const name of [leaf, filename]) {
      if (!name) continue;
      if (name.length > 4096 || supplement.test(labels(name.split(/[\\/]/).pop() ?? ""))) return;
      const tagged = resolutionOf({ name });
      if (tagged && height !== tagged) return;
    }
    return path;
  } catch { /* A malformed address cannot identify a file. */ }
}

/** Decimal GB per hour. The protocol's videoSize is a count of bytes for the selected file.
 *  Badge text can describe a pack, transfer rate or rounded number and never supplies this value. */
function singleFileBytes(row: Stream, path: string) {
  const bytes = row.behaviorHints?.videoSize;
  if (!bytes || !Number.isSafeInteger(bytes) || bytes < 1 || bytes > 10_000_000_000_000 || !mediaFile.test(path)) return;
  return bytes;
}
function cost(bytes?: number, seconds?: number) {
  if (bytes && seconds && Number.isFinite(seconds) && seconds >= 1 && seconds <= 86400) {
    return bytes / 1_000_000_000 * 3600 / seconds;
  }
}
function mentionsEpisode(row: Stream, path: string) {
  return [path, row.name, row.title, row.description, row.behaviorHints?.filename].some(text => text && episodeName.test(text));
}
export function streamCost(row: Stream, seconds?: number, episode?: Video | null) {
  if (!seconds) return;
  const path = directPath(row);
  if (!path || (episode ? !continuityFacts(row, episode) : mentionsEpisode(row, path))) return;
  return cost(singleFileBytes(row, path), seconds);
}

export interface SourceMedia {
  seconds: number;
  width?: number;
  height?: number;
  audio: string[];
  captions: string[];
}

function trackCodes(tags: string[]) {
  const codes = tags.slice(0, 64).filter(tag => /^[a-z]{2}(?:-[a-z0-9]{2,8}){0,3}$/i.test(tag))
    .map(tag => tag.slice(0, 2).toUpperCase()).filter(code => languages.includes(code));
  return [...new Set(codes)];
}

/** In-memory observations belong to the exact source object and this title visit. */
export function sourceMeasurements() {
  const values = new WeakMap<Stream, { url?: string; facts: SourceMedia }>();
  return {
    record(row: Stream, media: SourceMedia) {
      if (!row.url) return;
      values.set(row, { url: row.url, facts: {
        ...media, audio: trackCodes(media.audio), captions: trackCodes(media.captions),
      } });
    },
    get(row: Stream) {
      const result = values.get(row);
      return result && result.url === row.url ? result.facts : undefined;
    },
  };
}

export interface ShortlistInput {
  groups: readonly RankedGroup[];
  watch?: Stream;
  settings: Settings;
  allowed: (stream: Stream) => boolean;
  episode: Video | null;
  seconds?: number;
  presentation?: (stream: Stream) => SourceRowFacts;
}

function releaseFacts(row: Stream, input: ShortlistInput) {
  const path = directPath(row);
  if (!path || !(mediaFile.test(path) || /\.m3u8$/i.test(path)) || !isWebReady(row) ||
      !automaticQualityAllowed(row) || score(row) < 0 || !linkAvailability(row)) return;
  // Only the decoded leaf may contradict the label. Keep route and badge evidence on the original row.
  const leaf = path.slice(path.lastIndexOf("/") + 1);
  if (leaf.length > 4096 || !automaticQualityAllowed({ name: leaf })) return;
  const reported = sourceQuickFilterFacts(row), file = sourceQuickFilterFacts({ name: leaf });
  const formats = new Set([...reported.codecs, ...file.codecs]);
  const dynamicRanges = new Set([...reported.ranges, ...file.ranges]);
  formats.delete("unknown");
  dynamicRanges.delete("unknown");
  if (formats.size > 1 || (dynamicRanges.size > 1 && dynamicRanges.has("sdr"))) return;
  if (!input.episode && mentionsEpisode(row, path)) return;
  const continuity = continuityFacts(row, input.episode);
  if (!continuity) return;
  const facts = input.presentation?.(row) ?? rowFacts(row, "", "live");
  if (!facts.quality || !qualityNames.includes(facts.quality)) return;
  const height = resolutionOf(row);
  if (!height) return;
  const bytes = singleFileBytes(row, path);
  // Apply the same film/episode floors as score() to a byte count absent from its display text.
  const minimumMB = height === 2160 ? (input.episode ? 700 : 1800) : height === 1080 ? (input.episode ? 150 : 600) : 0;
  if (bytes && bytes < minimumMB * 1_000_000) return;
  return {
    facts, quality: facts.quality, height, audio: continuity.language, bytes,
    rank: rankingFactors(row, input.settings).total, grade: releaseClassScore(row),
    codec: facts.facts.find(f => codecs.includes(f)), ranges: facts.pills.filter(f => ranges.includes(f)),
    instant: facts.linkLabel === "Instant per add-on",
  };
}

/** A trip estimate is a manual, read-only projection of already listed files.
 * Match the requested height exactly. No fallback, ranking change or source identity leaves this call. */
export function tripFileSizes(input: ShortlistInput, quality: number): number[] {
  const sizes = new Set<number>();
  for (const group of input.groups) for (const row of group.streams) {
    if (!input.allowed(row) || row.infoHash !== undefined || resolutionOf(row) !== quality) continue;
    const facts = releaseFacts(row, input);
    if (facts?.bytes) sizes.add(facts.bytes);
  }
  return [...sizes].sort((a, b) => a - b);
}

type Facts = NonNullable<ReturnType<typeof releaseFacts>>;
export type ShortlistRow = SourceRow & Facts & {
  cost?: number;
  measured?: SourceMedia;
  affinity: number;
  retained: boolean;
};
export type ShortlistPool = { rows: ShortlistRow[]; qualities: string[] };

/** Immutable add-on rows are analysed once per title. A short projection uses the current
 *  membership, saved filters, live verdicts and measured picture for every new result. */
export function shortlistIndex(measurements = sourceMeasurements()) {
  let cache = new WeakMap<Stream, Facts | undefined>();
  let revision: string | undefined;
  let lastWatch: Stream | undefined, watchGrade = 0;
  return {
    collect(input: ShortlistInput): ShortlistPool {
      const { groups, settings } = input;
      const watch = input.watch && input.allowed(input.watch) ? input.watch : undefined;
      const key = JSON.stringify([input.episode?.id, input.episode?.season, input.episode?.episode,
        settings.sourceOrder, settings.preferKeywords, settings.audioLang]);
      if (revision !== key) { revision = key; cache = new WeakMap(); }
      const names = new Map<string, number>(), owners = new Map<Stream, RankedGroup | null>();
      for (const group of groups) {
        names.set(group.base, (names.get(group.base) ?? 0) + 1);
        for (const row of group.streams) owners.set(row, owners.has(row) ? null : group);
      }
      const owner = watch && owners.get(watch);
      const release = watch?.behaviorHints?.bingeGroup;
      const previous = watch && measurements.get(watch);
      const floor = Math.max(watch && score(watch) >= 0 ? resolutionOf(watch) ?? 0 : 0,
        decodedFloor(previous?.width ?? 0, previous?.height ?? 0) ?? 0);
      if (lastWatch !== watch) {
        lastWatch = watch;
        watchGrade = watch ? releaseClassScore(watch) : 0;
      }
      const preferred = settings.audioLang?.toLowerCase().split(/[-_]/)[0];
      let rows: ShortlistRow[] = [];
      for (const group of groups) {
        if (!group.base.trim() || names.get(group.base) !== 1) continue;
        for (let index = 0; index < group.streams.length; index++) {
          const stream = group.streams[index];
          if (!owners.get(stream) || !input.allowed(stream)) continue;
          if (!cache.has(stream)) cache.set(stream, releaseFacts(stream, input));
          const facts = cache.get(stream);
          if (!facts || (preferred && facts.audio !== preferred)) continue;
          const measured = measurements.get(stream);
          if (measured?.audio.length && !measured.audio.includes(facts.audio.toUpperCase())) continue;
          const actual = decodedFloor(measured?.width ?? 0, measured?.height ?? 0);
          if (actual && actual < facts.height) continue;
          if (facts.height < floor || (facts.height === floor && facts.grade < watchGrade) ||
              (settings.preferredQuality && facts.height > Math.max(floor, settings.preferredQuality))) continue;
          const sameRelease = !!release?.trim() && stream.behaviorHints?.bingeGroup === release;
          const affinity = (stream === watch ? 4 : group === owner ? 2 : 0) + Number(sameRelease);
          rows.push({ group, index, stream, ...facts, measured, affinity, retained: group === owner && (!release?.trim() || sameRelease),
            cost: cost(facts.bytes, measured?.seconds ?? input.seconds) });
        }
      }
      // If the ordinary winner is protected or unavailable, use the normal ranking of
      // eligible rows before applying a cheaper sort or dropping to another tier.
      if (!floor && rows.length) {
        const best = rows.reduce((a, b) => a.rank >= b.rank ? a : b);
        rows = rows.filter(r => r.height > best.height ||
          (r.height === best.height && r.grade >= best.grade));
      }
      const available = new Set(rows.map(r => r.quality));
      return { rows, qualities: qualityNames.filter(q => available.has(q)) };
    },
  };
}

export function tierMatches(row: ShortlistRow, tier: SourceTier) {
  return row.quality === tier.quality && (!tier.range || row.ranges.includes(tier.range)) &&
    (!tier.codec || row.codec === tier.codec) && (!tier.instant || row.instant) &&
    (!tier.language || row.measured?.captions.includes(tier.language));
}

export function pickShortlist(pool: ShortlistPool, prefs: ShortlistPreferences) {
  if (!prefs.enabled) return;
  let choice: { tier: number; row: ShortlistRow } | undefined;
  function better(row: ShortlistRow, prior: ShortlistRow) {
    if (row.height !== prior.height) return row.height > prior.height;
    if (row.retained !== prior.retained) return row.retained;
    if (prefs.preferData && row.cost !== prior.cost) return (row.cost ?? Infinity) < (prior.cost ?? Infinity);
    if (row.affinity !== prior.affinity) return row.affinity > prior.affinity;
    return row.rank > prior.rank;
  }
  for (const row of pool.rows) {
    // Zero denotes the ordinary eligible pool, available for explicit review only.
    const tier = prefs.tiers.findIndex(t => tierMatches(row, t)) + 1;
    if (!choice || (tier && (!choice.tier || tier < choice.tier)) ||
        (tier === choice.tier && better(row, choice.row))) choice = { tier, row };
  }
  return choice;
}
