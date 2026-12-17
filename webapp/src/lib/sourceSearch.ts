// Source list search. A typed query keeps the rows whose add-on name, release text or parsed facts hold EVERY
// term; case, accents and full width forms never matter, "4k" finds 2160p and "dolby vision" finds DV. Display
// only: it never re-ranks, fetches, or changes what plays.
//
// The shared vectors in test/fixtures/source-search-v1.json pin this behaviour, and Apple SourceSearch.swift and
// Android SourceSearch.kt read the same file, so a search reads the same everywhere. Keep the three in step:
// normalise, phrases, terms, aliases and the searched words.
import type { Stream } from "./types";
import { flavorTags, qualityLabel, type RankedGroup } from "./streamRanking";

export const SOURCE_SEARCH_QUERY_LIMIT = 256;
export const SOURCE_SEARCH_TEXT_LIMIT = 16_384;

/** A typed search. `text` is what the field shows; `terms` is what matching reads. */
export interface SourceSearchQuery {
  readonly text: string;
  readonly terms: readonly string[];
}

/** The searchable words of one row, space delimited on both ends, built once per list, never per keystroke. */
export interface SourceSearchDocument {
  readonly words: string;
}

const SEP = "[ \\t\\n\\r._-]";

const ALIAS_SETS: readonly (readonly string[])[] = [
  ["4k", "2160", "2160p"], ["8k", "4320", "4320p"], ["dv", "dovi", "dolbyvision"],
  ["hevc", "h265", "x265"], ["h264", "x264", "avc"], ["ddplus", "ddp", "eac3"],
];

const ALIASES: ReadonlyMap<string, readonly string[]> = (() => {
  const map = new Map<string, readonly string[]>();
  for (const set of ALIAS_SETS) for (const term of set) map.set(term, set);
  // One way only: HDR finds HDR10, HDR10+ and HLG, while HDR10 does not find a plain HDR release.
  // HDRip is a rip, never HDR, which is why these are whole words.
  map.set("hdr", ["hdr", "hdr10", "hdr10plus", "hlg"]);
  map.set("hdr10", ["hdr10", "hdr10plus"]);
  return map;
})();

/** Explain the matcher without reflecting raw input or truncating the search itself. */
export function sourceSearchExplanation({ terms }: SourceSearchQuery): string {
  const parts = terms.slice(0, 3).map(term => {
    const options = ALIASES.get(term);
    return options ? "(" + options.join(" or ") + ")" : Array.from(term).slice(0, 24).join("") + "…";
  });
  return parts.join(" and ") + (terms.length > 3 ? " +" + (terms.length - 3) : "");
}

interface Phrase {
  readonly source: string;
  readonly word: string;
}

/** Order matters for a query: each phrase is replaced in turn. */
const PHRASES: readonly Phrase[] = [
  { source: `dolby${SEP}{0,3}vision`, word: "dolbyvision" },
  { source: `dolby${SEP}{0,3}atmos`, word: "atmos" },
  { source: `dolby${SEP}{0,3}digital${SEP}{0,3}plus`, word: "ddplus" },
  { source: `hdr${SEP}{0,3}10${SEP}{0,3}(?:\\+|plus(?![\\p{L}\\p{Nd}]))`, word: "hdr10plus" },
  { source: `(?<![\\p{L}\\p{Nd}])dd${SEP}{0,3}\\+`, word: "ddplus" },
  { source: `(?<![\\p{L}\\p{Nd}])e${SEP}?ac${SEP}?3(?!\\p{Nd})`, word: "eac3" },
  { source: `blu${SEP}{0,3}ray`, word: "bluray" },
  { source: `web${SEP}{0,3}dl(?!\\p{L})`, word: "webdl" },
  { source: `(?<![\\p{L}\\p{Nd}])h${SEP}?264(?!\\p{Nd})`, word: "h264" },
  { source: `(?<![\\p{L}\\p{Nd}])h${SEP}?265(?!\\p{Nd})`, word: "h265" },
];

/** One digit, a dot, one digit (7.1, 5.1, 2.0), never part of a longer number or a size ("9.8 GB"). */
const CHANNEL = "(?<!\\p{Nd})(?<!\\p{Nd}\\.)\\p{Nd}\\.\\p{Nd}(?!\\p{Nd})(?![ \\t\\n\\r]*[kmgt]i?b(?![\\p{L}\\p{Nd}]))";
const WORD = "[\\p{L}\\p{M}\\p{Nd}]+";
const PART = "\\p{Nd}+|[\\p{L}\\p{M}]+";

function all(pattern: string, text: string): string[] {
  return Array.from(text.matchAll(new RegExp(pattern, "gu")), (match) => match[0]);
}

function unique(tokens: readonly string[]): string[] {
  return Array.from(new Set(tokens));
}

/** NFKD, lower case without a locale, nonspacing marks dropped, final sigma read as sigma. */
export function normalizeSourceSearch(text: string): string {
  return text.normalize("NFKD").toLowerCase().replace(/\p{Mn}+/gu, "").replace(/ς/g, "σ");
}

export function sourceSearchQuery(text: string): SourceSearchQuery {
  let rewritten = normalizeSourceSearch(text.slice(0, SOURCE_SEARCH_QUERY_LIMIT));
  for (const phrase of PHRASES) rewritten = rewritten.replace(new RegExp(phrase.source, "gu"), ` ${phrase.word} `);
  return { text, terms: unique(all(`${CHANNEL}|${WORD}`, rewritten)) };
}

export const EMPTY_SOURCE_SEARCH: SourceSearchQuery = sourceSearchQuery("");

/** A query with no terms ("", spaces, punctuation) is no search at all. */
export function isSourceSearchActive(query: SourceSearchQuery): boolean {
  return query.terms.length > 0;
}

export function sourceSearchWords(texts: readonly string[]): SourceSearchDocument {
  const text = normalizeSourceSearch(texts.join(" ").slice(0, SOURCE_SEARCH_TEXT_LIMIT));
  const tokens = PHRASES.filter((phrase) => new RegExp(phrase.source, "u").test(text)).map((phrase) => phrase.word);
  tokens.push(...all(CHANNEL, text));
  for (const token of all(WORD, text)) {
    tokens.push(token);
    // "ddp5" is also ddp and 5, "x265" is also x and 265, so a short term still finds them.
    const parts = all(PART, token);
    if (parts.length > 1) tokens.push(...parts);
  }
  return { words: ` ${unique(tokens).join(" ")} ` };
}

/** The parsed facts a row adds: the quality label (Other adds nothing) and the flavour tags. */
export function sourceSearchFacts(stream: Stream): string[] {
  const label = qualityLabel(stream);
  return [...(label === "Other" ? [] : [label]), ...flavorTags(stream).filter(tag => tag !== "Cached")];
}

/** The row's add-on name, release text and parsed facts. */
export function sourceSearchDocument(addon: string, stream: Stream, facts: readonly string[] = sourceSearchFacts(stream)): SourceSearchDocument {
  return sourceSearchWords([addon, stream.name ?? "", stream.title ?? "", stream.description ?? "", stream.behaviorHints?.filename ?? "", ...facts]);
}

/**
 * Every term must match. An alias term needs a whole word from its set; any other term needs a word that starts
 * with it, so "kes" already finds KESTREL while typing.
 */
export function matchesSourceSearch(query: SourceSearchQuery, document: SourceSearchDocument): boolean {
  return query.terms.every((term) => {
    const alternatives = ALIASES.get(term);
    return alternatives
      ? alternatives.some((alternative) => document.words.includes(` ${alternative} `))
      : document.words.includes(` ${term}`);
  });
}

// Ranked groups may be rebuilt on a sort or a facet change. Their fetched streams are immutable.
// Check the add-on too, since two installations can report the same stream under different names.
const documents = new WeakMap<Stream, { addon: string; document: SourceSearchDocument }>();

export function searchSourceGroups(groups: RankedGroup[], query: SourceSearchQuery): RankedGroup[] {
  if (!isSourceSearchActive(query)) return groups;
  return groups.map((group) => {
    const streams = group.streams.filter((stream) => {
      let row = documents.get(stream);
      if (!row || row.addon !== group.addon) {
        row = { addon: group.addon, document: sourceSearchDocument(group.addon, stream) };
        documents.set(stream, row);
      }
      return matchesSourceSearch(query, row.document);
    });
    return streams.length === group.streams.length ? group : { ...group, streams };
  });
}
