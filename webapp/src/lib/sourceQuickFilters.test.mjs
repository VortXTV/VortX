import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { existsSync, readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

// The web twin of the Android SourceQuickFilterPolicyCases and the Apple SourceQuickFilterTests: the same cases,
// run against the real module. Quick filters only narrow the source list on screen; they never rank, hide for
// Watch, fetch or play anything.
registerHooks({ resolve(specifier, context, next) {
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
    const url = new URL(specifier + ".ts", context.parentURL);
    if (existsSync(fileURLToPath(url))) return { url: url.href, shortCircuit: true };
  }
  return next(specifier, context);
} });

const {
  CACHE_FACETS, CODEC_FACETS, NO_QUICK_FILTERS, RANGE_FACETS, SourceQuickFilterIndex, confirmedCached,
  quickFiltersActive, sourceQuickFilterFacts,
} = await import("./sourceQuickFilters.ts");

const source = (text, extra = {}) => ({ url: "https://provider.invalid/file", title: text, ...extra });
const groups = (...streams) => [{ base: "https://provider.invalid", addon: "Provider", streams }];
const filters = (patch) => ({ ...NO_QUICK_FILTERS, ...patch });
const rows = (input, selection, evidence = null) =>
  new SourceQuickFilterIndex(input).matchingGroups(selection, evidence).flatMap((group) => group.streams);
const set = (...values) => new Set(values);

test("All returns the original groups and the exact source objects", () => {
  const input = groups(source("4K"), source("1080p"));
  assert.equal(new SourceQuickFilterIndex(input).matchingGroups(NO_QUICK_FILTERS), input);
  assert.ok(rows(input, NO_QUICK_FILTERS).every((stream, i) => stream === input[0].streams[i]));
  assert.equal(quickFiltersActive(NO_QUICK_FILTERS), false);
  assert.equal(quickFiltersActive(filters({ range: "sdr" })), true);
  assert.equal(quickFiltersActive(filters({ cache: "unknown" })), true);
});

test("add-on text and a link never count as account cache evidence", () => {
  const advertised = source("⚡ [RD+] Cached HEVC HDR10");
  assert.equal(confirmedCached(advertised, null), false);
  assert.deepEqual(rows(groups(advertised), filters({ cache: "confirmed" })), []);
  assert.equal(rows(groups(advertised), filters({ cache: "unknown" }))[0], advertised);
});

test("a real normalised torrent hash match confirms the source without changing it", () => {
  const original = source("⚡ Already advertised cached", { infoHash: " AbCd ", description: "Original provider text" });
  const before = JSON.stringify(original);
  const evidence = { hashes: set("abcd"), usenetUrls: set() };
  assert.equal(confirmedCached(original, evidence), true);
  assert.equal(rows(groups(original), filters({ cache: "confirmed" }), evidence)[0], original);
  assert.equal(JSON.stringify(original), before, "the provider's fields are untouched");
  assert.equal(confirmedCached(original, { hashes: set("ef01"), usenetUrls: set() }), false);
  assert.equal(confirmedCached(original, { hashes: set(), usenetUrls: set() }), false);
});

test("usenet, YouTube and plain links stay unconfirmed by a hash, and usenet needs its own safe link", () => {
  const evidence = { hashes: set("abcd"), usenetUrls: set("https://nzb.invalid/file", "https://user:secret@nzb.invalid/a") };
  assert.equal(confirmedCached(source("Usenet NZB 1080p", { infoHash: "abcd" }), evidence), false);
  assert.equal(confirmedCached({ ytId: "clip", infoHash: "abcd", title: "Cached" }, evidence), false);
  assert.equal(confirmedCached(source("Cached", { url: "https://cdn.invalid/direct" }), evidence), false);
  assert.equal(confirmedCached(source("Usenet 1080p", { url: "https://nzb.invalid/file" }), evidence), true);
  assert.equal(confirmedCached(source("Usenet 1080p", { url: "https://user:secret@nzb.invalid/a" }), evidence), false,
    "a link carrying credentials is never cache proof");
});

test("a missing range is Unknown, never read as SDR", () => {
  const facts = sourceQuickFilterFacts(source("Movie 2160p WEB-DL"));
  assert.deepEqual(facts.ranges, set("unknown"));
  assert.deepEqual(facts.codecs, set("unknown"));
  assert.deepEqual(rows(groups(source("4K")), filters({ range: "sdr" })), []);
});

test("range aliases and mixed reported values are kept", () => {
  assert.deepEqual(sourceQuickFilterFacts(source("Dolby.Vision HDR10+ HLG SDR")).ranges, set("dv", "hdr10plus", "hlg", "sdr"));
  assert.deepEqual(sourceQuickFilterFacts(source("DoVi HDR10 HDR")).ranges, set("dv", "hdr10", "hdr"));
  // HDR10P is the short release-name form of HDR10+, read the same way the source row pills read it.
  assert.deepEqual(sourceQuickFilterFacts(source("Movie 2160p HDR10P HEVC")).ranges, set("hdr10plus"));
  assert.deepEqual(sourceQuickFilterFacts(source("Movie.2160p.WEB-DL.DV.HDR10P.DDP5.1.H265")).ranges, set("dv", "hdr10plus"));
  assert.deepEqual(sourceQuickFilterFacts(source("Movie 2160p HDR10Pro")).ranges, set("unknown"));
});

test("codec aliases use token boundaries", () => {
  assert.deepEqual(sourceQuickFilterFacts(source("HEVC x265 H.264 AVC AV1 VP9 MPEG-2")).codecs, set("hevc", "avc", "av1", "vp9", "mpeg2"));
  const inside = sourceQuickFilterFacts(source("bravoav1suffix overhevcative myhdr10movie"));
  assert.deepEqual(inside.codecs, set("unknown"));
  assert.deepEqual(inside.ranges, set("unknown"));
});

test("negated technical tags do not become positive claims", () => {
  const facts = sourceQuickFilterFacts(source("No HDR without HEVC not AV1 non-SDR"));
  assert.deepEqual(facts.ranges, set("unknown"));
  assert.deepEqual(facts.codecs, set("unknown"));
});

test("name, title, description and file name are reported inputs, the link and hash are not", () => {
  const facts = sourceQuickFilterFacts({ name: "HLG", title: "Movie", description: "HDR10", infoHash: "SDR",
    url: "https://cdn.invalid/AV1", sources: ["dht:VP9"], behaviorHints: { filename: "movie.HEVC.mkv", bingeGroup: "DV" } });
  assert.deepEqual(facts.ranges, set("hdr10", "hlg"));
  assert.deepEqual(facts.codecs, set("hevc"));
});

test("template placeholders and oversized provider labels stay bounded", () => {
  const template = sourceQuickFilterFacts(source("Movie {HDR10 HEVC}"));
  assert.deepEqual(template.ranges, set("unknown"));
  assert.deepEqual(template.codecs, set("unknown"));
  const oversized = sourceQuickFilterFacts(source("a".repeat(20_000) + " HDR10 HEVC"));
  assert.deepEqual(oversized.ranges, set("unknown"));
  assert.deepEqual(oversized.codecs, set("unknown"));
});

test("upper case reads the same, whatever the device language", () => {
  assert.deepEqual(sourceQuickFilterFacts(source("DOLBY VISION")).ranges, set("dv"));
  assert.deepEqual(sourceQuickFilterFacts(source("x265 HDR10")).codecs, set("hevc"));
});

test("identical-looking sources are never merged or swapped for one another", () => {
  const first = source("HDR10 HEVC", { url: "https://one.invalid/1" });
  const second = source("SDR AVC", { url: "https://two.invalid/2" });
  const copy = { ...first };
  const input = groups(first, second, copy);
  const selected = rows(input, filters({ range: "hdr10" }));
  assert.equal(selected.length, 2);
  assert.equal(selected[0], first);
  assert.equal(selected[1], copy);
  assert.equal(rows(input, filters({ range: "sdr" }))[0], second);
});

test("range, codec and cache facets intersect without reordering", () => {
  const first = source("HDR10 HEVC", { infoHash: "abcd" });
  const second = source("HDR10 AVC", { infoHash: "ef01" });
  const third = source("HDR10 HEVC");
  const input = groups(first, second, third);
  const evidence = { hashes: set("abcd", "ef01"), usenetUrls: set() };
  assert.deepEqual(rows(input, { cache: "confirmed", range: "hdr10", codec: "hevc" }, evidence), [first]);
  assert.deepEqual(rows(input, filters({ range: "hdr10" })), [first, second, third]);
  assert.deepEqual(input[0].streams, [first, second, third], "the input is not changed");
  assert.deepEqual(rows(input, filters({ range: "dv", codec: "av1" })), [], "incompatible facets give an empty list");
});

test("layered reported formats count for each layer", () => {
  const layered = groups(source("DV HDR10 HEVC"));
  assert.equal(rows(layered, filters({ range: "dv" })).length, 1);
  assert.equal(rows(layered, filters({ range: "hdr10" })).length, 1);
});

test("newly empty add-on slots and same-name add-on order stay in place", () => {
  const first = { base: "a", addon: "Same", streams: [source("HDR10 HEVC")] };
  const second = { base: "b", addon: "Same", streams: [source("SDR AVC")] };
  const input = [first, second];
  const selected = new SourceQuickFilterIndex(input).matchingGroups(filters({ range: "sdr" }));
  assert.equal(selected.length, 2);
  assert.deepEqual(selected[0].streams, []);
  assert.equal(selected[1], second, "an add-on that keeps every source keeps its own object");
  assert.deepEqual(selected.map((g) => [g.addon, g.base]), input.map((g) => [g.addon, g.base]));
});

test("an empty result resets to the original complete list", () => {
  const input = groups(source("HDR10 HEVC"));
  const index = new SourceQuickFilterIndex(input);
  assert.deepEqual(index.matchingGroups(filters({ codec: "av1" }))[0].streams, []);
  assert.equal(index.matchingGroups(NO_QUICK_FILTERS), input);
  assert.deepEqual(new SourceQuickFilterIndex([]).matchingGroups(filters({ cache: "confirmed" })), []);
});

test("without a current cache check, Confirmed shows nothing and All never blanks", () => {
  const cached = source("Cached HDR10 HEVC", { infoHash: "abcd" });
  const input = groups(cached);
  const index = new SourceQuickFilterIndex(input);
  const confirmed = filters({ cache: "confirmed" });
  assert.equal(index.matchingGroups(confirmed, { hashes: set("abcd"), usenetUrls: set() })[0].streams.length, 1);
  assert.deepEqual(index.matchingGroups(confirmed, null)[0].streams, [], "an unavailable check fails closed");
  assert.deepEqual(index.matchingGroups(confirmed, { hashes: set(), usenetUrls: set() })[0].streams, []);
  assert.equal(index.matchingGroups(NO_QUICK_FILTERS, null), input);
  assert.equal(index.matchingGroups(filters({ cache: "unknown" }), null)[0].streams[0], cached);
});

test("each source is read once, however many times the list is drawn", () => {
  const stream = source("HDR10 HEVC");
  assert.equal(sourceQuickFilterFacts(stream), sourceQuickFilterFacts(stream));
  const input = groups(stream);
  assert.equal(new SourceQuickFilterIndex(input).facts(stream), sourceQuickFilterFacts(stream));
});

// Drift guard: the labels and token patterns are read out of the real Android source, the way settings.vocab
// reads the Apple ids, so a change on one platform fails here until the web follows.
const KOTLIN = readFileSync(new URL("../../../android/app/src/main/kotlin/com/vortx/android/sources/SourceQuickFilters.kt",
  import.meta.url), "utf8");
const enumLabels = (name) => {
  const body = new RegExp(`enum class ${name}\\(val label: String\\) \\{([^}]*)\\}`).exec(KOTLIN)?.[1] ?? "";
  return [...body.matchAll(/[A-Z0-9_]+\("([^"]+)"\)/g)].map((match) => match[1]);
};

test("facet labels match the Android list labels", () => {
  assert.deepEqual(CACHE_FACETS.map((f) => f.label), enumLabels("SourceCacheFacet"));
  assert.deepEqual(RANGE_FACETS.map((f) => f.label), enumLabels("SourceRangeFacet"));
  assert.deepEqual(CODEC_FACETS.map((f) => f.label), enumLabels("SourceCodecFacet"));
  assert.ok(RANGE_FACETS.length === 7 && CODEC_FACETS.length === 6 && CACHE_FACETS.length === 3, "the parser found the labels");
});

test("token patterns match the Android parser", () => {
  const block = /SOURCE_FACET_TOKENS = listOf\(([\s\S]*?)\)\.associateWith/.exec(KOTLIN)?.[1] ?? "";
  const kotlinPatterns = [...block.matchAll(/"([^"]+)"/g)].map((match) => match[1]);
  assert.equal(kotlinPatterns.length, 11, "the parser found the patterns");
  const webPatterns = [...RANGE_FACETS, ...CODEC_FACETS].filter((f) => f.pattern).map((f) => f.pattern);
  assert.deepEqual(webPatterns, kotlinPatterns);
});
