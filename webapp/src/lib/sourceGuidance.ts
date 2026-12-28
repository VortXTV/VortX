import type { Settings } from "./settings";
import type { Stream } from "./types";
import { sourceQuickFilterFacts } from "./sourceQuickFilters";
import {
  automaticQualityAllowed, hasUndecodableAudio, isTorrent, isWebReady, rankingFactors,
  resolutionOf, rowViewerLanguage, statedAudio, type WatchShortlist,
} from "./streamRanking";
import { linkKey, type ReleaseSnapshot } from "./usenetReleaseMemory";
import { viewerLocal } from "./viewerLocal";

// The picker accepts missing details optimistically. The optional list filter needs
// positive format labels instead. Neither path tests a file or claims hardware support.
type Estimate = { likely: boolean; reason: string };
const estimates = new WeakMap<Stream, Estimate>();
const uncertain = (reason: string): Estimate => ({ likely: false, reason });
const protectedEstimate = uncertain("Protected source · Unavailable here");

function estimate(row: Stream): Estimate {
  if (isTorrent(row)) return uncertain("Desktop file · Compatibility unknown until playback");
  if (row.behaviorHints?.notWebReady) return uncertain("Add-on warns of limited browser support");
  if (hasUndecodableAudio(row)) return uncertain("Audio may be silent in this player");
  if (!isWebReady(row)) return uncertain("Video or container may need another player");
  const { codecs, ranges } = sourceQuickFilterFacts(row);
  if (codecs.size !== 1 || !codecs.has("avc")) return uncertain("Compatibility unknown · Video codec unverified");
  if (ranges.size !== 1 || !(ranges.has("sdr") || ranges.has("unknown"))) return uncertain("HDR support uncertain");
  const fields = [row.name, row.title, row.description, row.behaviorHints?.filename];
  const text = fields.map(value => typeof value === "string" ? value.slice(0, 4096) : "").join(" ").toLowerCase();
  if (/\b(?:1[02][ ._-]?bit|hi10p)\b/.test(text)) return uncertain("Compatibility unknown · High bit depth");
  if (!/(?:^|[^a-z0-9])aac(?![a-z])/.test(text) ||
      /(?:^|[^a-z0-9])(?:no|non|not|without)[ ._-]*aac|\{|\b(?:ddp?|truehd|pcm|flac|e?[ ._-]?ac[ ._-]?3)\b/.test(text)) {
    return uncertain("Compatibility unknown · Audio format unverified");
  }
  if (!row.ytId && !row.externalUrl && row.url && /^https?:\/\//i.test(row.url)) {
    try {
      const link = new URL(row.url);
      if (!link.username && !link.password && /\.(mp4|m4v|m3u8)$/i.test(link.pathname)) {
        return { likely: true, reason: "Likely compatible · H.264 and AAC reported" };
      }
    } catch { /* An unreadable address supplies no container evidence. */ }
  }
  return uncertain("Compatibility unknown · Container unverified");
}

export function assessment(row: Stream, protectedSource = false): Estimate {
  if (protectedSource) return protectedEstimate;
  const known = estimates.get(row);
  if (known) return known;
  const result = estimate(row);
  estimates.set(row, result);
  return result;
}

export function sourceExplanation(row: Stream, top: Stream | undefined, settings: Settings,
  memory: ReleaseSnapshot, protectedSource: boolean, guarded: boolean, exclusion?: string, early = false,
  shortlist?: WatchShortlist): string {
  if (protectedSource) return [exclusion, protectedEstimate.reason].filter(Boolean).join(" · ");
  const parts: string[] = [];
  const cap = Number.isSafeInteger(settings.preferredQuality) ? settings.preferredQuality : 0;
  const above = !!cap && (resolutionOf(row) ?? 0) > cap;
  if (exclusion) parts.push(exclusion);
  else if (guarded && !automaticQualityAllowed(row)) parts.push("Manual only · Automatic quality check");
  else if (row === top) {
    parts.push("Watch pick");
    if (early) parts.push("Kept the first available choice");
    if (above) parts.push("No eligible choice within your preferred quality");
    const factors = rankingFactors(row, settings);
    if (factors.preferred) parts.push("Preferred word matched");
    else if (cap && !above && resolutionOf(row)) parts.push("Within your preferred " + cap + "p");
    else if (!early && shortlist && shortlist.ranked > 1) parts.push("Top score of " + shortlist.ranked + " by source order and quality");
    if (shortlist && !isTorrent(row)) {
      if (shortlist.ranked < shortlist.considered) {
        parts.push(shortlist.ranked === 1 ? "Only web-ready match by label" : "Web-ready formats preferred");
      } else if (!isWebReady(row)) parts.push("No web-ready match by label");
      else if (shortlist.considered === 1 && !above && !early) parts.push("Only eligible source");
    }
  } else if (memory.verdict(row) === "dead") parts.push("Ranked last after failed starts");
  else if (above) parts.push("Above your preferred " + cap + "p");
  else if (top) {
    if (early) parts.push("Watch kept its first choice");
    else if (isWebReady(top) && !isWebReady(row)) parts.push("Watch prefers a web-ready format");
    else {
      const selected = rankingFactors(top, settings), other = rankingFactors(row, settings);
      if (selected.total === other.total) parts.push("Same rank · Earlier listing wins");
      else if (selected.total > other.total) {
        if (other.quality < 0) parts.push("Size looks small for this quality");
        else if (selected.tier > other.tier) parts.push("Lower in your source order");
        else if (selected.preferred > other.preferred) parts.push("Watch matched a preferred word");
        else parts.push("Lower quality score");
      }
    }
  }
  parts.push(assessment(row).reason);
  if (settings.audioLang) {
    const languages = statedAudio(row);
    parts.push(languages.has(rowViewerLanguage(settings.audioLang)) ? "Preferred audio listed" :
      settings.audioFallbackLang && languages.has(rowViewerLanguage(settings.audioFallbackLang))
        ? "Backup audio listed" : "Preferred audio unconfirmed");
  }
  return parts.join(" · ");
}

// Only short digests, fixed outcomes and timestamps stay in this tab. A different
// installation, file, title, episode, account revision or profile cannot borrow a start.
export type StartResult = "started" | "network" | "decode" | "load" | "desktop";
export function startKey(video: string, base: string, row: Stream) {
  return {
    video: linkKey(video),
    route: linkKey(JSON.stringify([base, row.url, row.infoHash, row.fileIdx, row.behaviorHints?.videoHash,
      row.behaviorHints?.filename, row.behaviorHints?.bingeGroup, row.behaviorHints?.videoSize,
      row.name, row.title, row.description])),
  };
}
type Key = ReturnType<typeof startKey>;

export function startLog(now = Date.now) {
  let entries: (Key & { at: number; outcome: StartResult })[] = [];
  function recent() {
    const time = now();
    entries = entries.filter(({ at, outcome }) => time >= at && time - at <
      (outcome === "started" ? 120 : 15) * 60_000);
    return entries;
  }
  return {
    record(key: Key, outcome: StartResult) {
      recent().unshift({ ...key, at: now(), outcome });
      if (entries.length > 64) entries.length = 64;
    },
    label(key: Key) {
      const same = recent().filter(item => item.video === key.video);
      const matches = same.filter(item => item.route === key.route);
      const last = matches[0];
      if (!last) return "";
      const worked = matches.filter(item => item.outcome === "started").length;
      const latest = same.find(item => item.outcome === "started")?.route === key.route;
      return [
        latest && "Last to start here",
        matches.length > 1 ? worked + " of " + matches.length + " starts worked" :
          worked && !latest && "Started here before",
        last.outcome !== "started" && "Recent " + last.outcome + " failure",
      ].filter(Boolean).join(" · ");
    },
  };
}

let tab: { key: string; current: () => boolean; log: ReturnType<typeof startLog> } | undefined;
export function viewerStarts(id: string, binding?: string) {
  const viewer = viewerLocal("source-starts");
  if (!viewer || viewer.id !== id || viewer.binding !== binding) return;
  if (!tab?.current() || tab.key !== viewer.key) tab = { key: viewer.key, current: viewer.current, log: startLog() };
  const snapshot = tab;
  return () => tab === snapshot && viewer.current() && snapshot.current() ? snapshot.log : undefined;
}
