import { hasArchive } from "./archiveSource";
import type { Stream } from "./types";
import { sourceTypeOf } from "./streamRanking";

// Session quick filters for one source list: Cache, Range and Codec. The web twin of SourceQuickFilterPolicy.swift
// and SourceQuickFilters.kt, case for case (sourceQuickFilters.test.mjs runs their cases and reads the Android
// labels and token patterns). Display only: they narrow the rows on screen and never rank, hide a source from
// Watch or Quality, fetch, or play. Range and codec are what the add-on reports, not checked media; a source
// that states no range is Unknown, never SDR, and one with no cache proof is Unknown, never uncached.

export type SourceCacheFacet = "all" | "confirmed" | "unknown";
export type SourceRangeFacet = "dv" | "hdr10plus" | "hdr10" | "hlg" | "hdr" | "sdr" | "unknown";
export type SourceCodecFacet = "hevc" | "avc" | "av1" | "vp9" | "mpeg2" | "unknown";

export interface FacetOption<T extends string> {
  readonly id: T;
  readonly label: string;
  /** The reported token, matched only at delimiter boundaries; none for Unknown. */
  readonly pattern?: string;
}

export const CACHE_FACETS: readonly FacetOption<SourceCacheFacet>[] = [
  { id: "all", label: "All" },
  { id: "confirmed", label: "Confirmed cached" },
  { id: "unknown", label: "Unknown" },
];

export const RANGE_FACETS: readonly FacetOption<SourceRangeFacet>[] = [
  { id: "dv", label: "Dolby Vision", pattern: "dolby[ ._-]?vision|dovi|dv(?:hdr)?|bl[+]?rpu" },
  { id: "hdr10plus", label: "HDR10+", pattern: "hdr[ ._-]?10(?:[+]|plus|p)" },
  { id: "hdr10", label: "HDR10", pattern: "hdr[ ._-]?10(?![+]|plus)" },
  { id: "hlg", label: "HLG", pattern: "hlg" },
  { id: "hdr", label: "HDR", pattern: "hdr(?![ ._-]?10)" },
  { id: "sdr", label: "SDR", pattern: "sdr" },
  { id: "unknown", label: "Unknown" },
];

export const CODEC_FACETS: readonly FacetOption<SourceCodecFacet>[] = [
  { id: "hevc", label: "HEVC / H.265", pattern: "hevc|[xh][ ._-]?265" },
  { id: "avc", label: "AVC / H.264", pattern: "avc|[xh][ ._-]?264" },
  { id: "av1", label: "AV1", pattern: "av[ ._-]?1" },
  { id: "vp9", label: "VP9", pattern: "vp[ ._-]?9" },
  { id: "mpeg2", label: "MPEG-2", pattern: "mpeg[ ._-]?2" },
  { id: "unknown", label: "Unknown" },
];

export interface SourceQuickFilters {
  readonly cache: SourceCacheFacet;
  readonly range: SourceRangeFacet | null;
  readonly codec: SourceCodecFacet | null;
}

export const NO_QUICK_FILTERS: SourceQuickFilters = Object.freeze({ cache: "all", range: null, codec: null });

export function quickFiltersActive(filters: SourceQuickFilters): boolean {
  return filters.cache !== "all" || filters.range !== null || filters.codec !== null;
}

/** The account's last successful cache check: normalised torrent hashes and usenet links. null when there is no
 *  current check, so Confirmed fails closed. */
export interface CacheEvidence {
  readonly hashes: ReadonlySet<string>;
  readonly usenetUrls: ReadonlySet<string>;
}

export interface SourceQuickFilterFacts {
  readonly ranges: ReadonlySet<SourceRangeFacet>;
  readonly codecs: ReadonlySet<SourceCodecFacet>;
}

// Fixed bounded input and simple precompiled token patterns; the link, hash and ids are never read.
const TEXT_LIMIT = 16_384;
const TEMPLATE_PASSES = 4;
const TEMPLATE_RE = /\{[^{}]*\}/g;
const NEGATION_WINDOW = 24;
const NEGATION_RE = /(?:^|[^a-z0-9])(?:no|not|without|non)[ ._-]*$/;

function tokenMatchers<T extends string>(facets: readonly FacetOption<T>[]): ReadonlyArray<readonly [T, RegExp]> {
  return facets
    .filter((facet) => facet.pattern)
    .map((facet) => [facet.id, new RegExp(`(?<![a-z0-9])(?:${facet.pattern})(?![a-z0-9])`, "g")] as const);
}
const RANGE_MATCHERS = tokenMatchers(RANGE_FACETS);
const CODEC_MATCHERS = tokenMatchers(CODEC_FACETS);

/** The reported text: name, title, description and file name, lower case, capped, with "{...}" templates out. */
function facetText(stream: Stream): string {
  let text = "";
  for (const field of [stream.name, stream.title, stream.description, stream.behaviorHints?.filename]) {
    if (text.length >= TEXT_LIMIT) break;
    if (typeof field === "string") text += field.slice(0, Math.max(0, TEXT_LIMIT - text.length - 1)) + " ";
  }
  text = text.toLowerCase().replace(/️/g, "");
  for (let pass = 0; pass < TEMPLATE_PASSES; pass++) text = text.replace(TEMPLATE_RE, " ");
  return text;
}

/** A token the text states, not one it negates ("no HDR", "non-SDR"). */
function reported(text: string, matcher: RegExp): boolean {
  for (const match of text.matchAll(matcher)) {
    const before = text.slice(Math.max(0, match.index - NEGATION_WINDOW), match.index);
    if (!NEGATION_RE.test(before)) return true;
  }
  return false;
}

function reportedSet<T extends string>(text: string, matchers: ReadonlyArray<readonly [T, RegExp]>, unknown: T): ReadonlySet<T> {
  const found = new Set<T>(matchers.filter(([, matcher]) => reported(text, matcher)).map(([id]) => id));
  return found.size ? found : new Set([unknown]);
}

// Sources are immutable once fetched, so each one is read once however often the list is drawn.
const factsCache = new WeakMap<Stream, SourceQuickFilterFacts>();

export function sourceQuickFilterFacts(stream: Stream): SourceQuickFilterFacts {
  const known = factsCache.get(stream);
  if (known) return known;
  const text = facetText(stream);
  const facts = { ranges: reportedSet(text, RANGE_MATCHERS, "unknown"), codecs: reportedSet(text, CODEC_MATCHERS, "unknown") };
  factsCache.set(stream, facts);
  return facts;
}

/** A usenet link that can be compared as cache proof: http(s) and carrying no credentials. */
function safeUsenetUrl(url: string | undefined): string | null {
  if (!url) return null;
  try {
    const parsed = new URL(url);
    if (!/^https?:$/.test(parsed.protocol) || parsed.username || parsed.password) return null;
    return url;
  } catch {
    return null;
  }
}

/** Only an actual account check confirms a source: a torrent hash it reported cached, or a usenet link it did.
 *  The add-on's own "cached" text, a link, a YouTube clip and a usenet hash never do. */
export function confirmedCached(stream: Stream, evidence: CacheEvidence | null): boolean {
  if (!evidence || hasArchive(stream) || stream.ytId) return false;
  if (sourceTypeOf(stream) === "usenet") {
    const url = safeUsenetUrl(stream.url);
    return url !== null && evidence.usenetUrls.has(url);
  }
  const hash = stream.infoHash?.trim().toLowerCase();
  return !!hash && evidence.hashes.has(hash);
}

function acceptsCache(filters: SourceQuickFilters, stream: Stream, evidence: CacheEvidence | null): boolean {
  if (filters.cache === "all") return true;
  const confirmed = confirmedCached(stream, evidence);
  return filters.cache === "confirmed" ? confirmed : !confirmed;
}

interface SourceListGroup {
  readonly streams: Stream[];
}

/** One list snapshot. Every add-on slot keeps its place and order (a newly empty one included), so row identity
 *  and focus never shift; a slot that keeps every source keeps its own object, and All returns the input. */
export class SourceQuickFilterIndex<G extends SourceListGroup> {
  private readonly groups: readonly G[];

  constructor(groups: readonly G[]) {
    this.groups = groups;
  }

  facts(stream: Stream): SourceQuickFilterFacts {
    return sourceQuickFilterFacts(stream);
  }

  matchingGroups(filters: SourceQuickFilters, evidence: CacheEvidence | null = null): readonly G[] {
    if (!quickFiltersActive(filters)) return this.groups;
    const accepts = (stream: Stream): boolean => {
      if (!acceptsCache(filters, stream, evidence)) return false;
      if (filters.range === null && filters.codec === null) return true;
      const facts = this.facts(stream);
      return (filters.range === null || facts.ranges.has(filters.range)) &&
        (filters.codec === null || facts.codecs.has(filters.codec));
    };
    return this.groups.map((group) => {
      const kept = group.streams.filter(accepts);
      return kept.length === group.streams.length ? group : { ...group, streams: kept };
    });
  }
}
