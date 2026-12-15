import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { existsSync, readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

// The shared source list words and audio language vectors run against the real web ranker. The Apple and
// Android runners read the same file (test/fixtures/source-preferences-v1.json), so all three keep, hide and
// order the same sources for the same Hide, Require and Prefer words, the same audio language and the same
// resolution limits.
registerHooks({ resolve(specifier, context, next) {
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
    const url = new URL(specifier + ".ts", context.parentURL);
    if (existsSync(fileURLToPath(url))) return { url: url.href, shortCircuit: true };
  }
  return next(specifier, context);
} });
const { applyStreamFilters, rankedGroups } = await import("./streamRanking.ts");
const fixture = JSON.parse(readFileSync(new URL("../../../test/fixtures/source-preferences-v1.json", import.meta.url), "utf8"));
const webCases = fixture.cases.filter((c) => c.platforms.includes("web"));

// Every Streams filter off, as a fresh web profile starts.
const FILTERS_OFF = {
  directLinksOnly: false, instantOnly: false, hideDeadTorrents: false, hdrOnly: false, hideAV1: false,
  safetyFilter: "off", maxQuality: 0, maxFileSizeGB: 0, hideWords: "", requireWords: "", keywordsAreRegex: false,
  minResolution: 0, hideUnknownResolution: false, preferredAudioOnly: false, audioLang: "", preferKeywords: "",
};

test("Instant only accepts web links without a contradictory claim and never promotes a raw torrent", () => {
  const link = { url: "https://media.invalid/play" };
  const streams = [link, { ...link, name: "⚡ [RD+]" }, { ...link, name: "⚡ not cached" },
    { ...link, name: "cached false" }, { ...link, name: "[RD+] pending" },
    { ...link, name: "⚡ {not cached}" }, { ...link, name: "not in cache ⚡" }, { ...link, behaviorHints: { notWebReady: true } },
    { name: "cached", infoHash: "a".repeat(40) }];
  const groups = [{ transportUrl: "a", addonName: "A", streams }];
  assert.deepEqual(applyStreamFilters(groups, { ...FILTERS_OFF, instantOnly: true })[0].streams, streams.slice(0, 2));
  assert.deepEqual(applyStreamFilters(groups, FILTERS_OFF)[0].streams, streams);
});

/** The case's settings in the web's own names. The web keeps one audio language: the viewer's first. */
function webSettings(settings) {
  return {
    ...FILTERS_OFF,
    hideWords: settings.excludeKeywords ?? "",
    requireWords: settings.includeKeywords ?? "",
    keywordsAreRegex: settings.keywordsAreRegex === true,
    preferKeywords: settings.preferKeywords ?? "",
    preferredAudioOnly: settings.preferredAudioOnly === true,
    audioLang: settings.audioLanguages?.[0] ?? "",
    maxQuality: settings.maxResolution ?? 0,
    minResolution: settings.minResolution ?? 0,
    hideUnknownResolution: settings.hideUnknownResolution === true,
  };
}

/** What the web does with one case: the ids it keeps, and the order it ranks them in. */
function read(c) {
  const settings = webSettings(c.settings);
  const ids = new Map();
  const streams = c.streams.map((entry) => {
    const stream = { ...entry.stream };
    ids.set(stream, entry.id);
    return stream;
  });
  const group = (list) => [{ transportUrl: "https://fixture.invalid", addonName: "Fixture", streams: list }];
  const kept = applyStreamFilters(group(streams), settings)[0].streams;
  const ranked = rankedGroups(group(kept), false, undefined, undefined, settings.preferKeywords)[0]?.streams ?? [];
  return { kept: kept.map((s) => ids.get(s)), order: ranked.map((s) => ids.get(s)) };
}

test("the shared vectors are the version this runner reads", () => {
  assert.equal(fixture.schemaVersion, 1);
  assert.ok(webCases.length > 0);
  const ids = fixture.cases.map((c) => c.id);
  assert.equal(new Set(ids).size, ids.length, "case ids are unique");
  for (const c of fixture.cases) {
    const streamIds = c.streams.map((s) => s.id);
    assert.equal(new Set(streamIds).size, streamIds.length, `${c.id}: stream ids are unique`);
  }
});

test("the web keeps and orders every shared case the way the apps do", () => {
  const bad = [];
  for (const c of webCases) {
    const got = read(c);
    if (JSON.stringify(got.kept) !== JSON.stringify(c.expect.kept)) {
      bad.push(`${c.id} kept: got ${JSON.stringify(got.kept)} want ${JSON.stringify(c.expect.kept)}`);
    }
    if (c.expect.order && JSON.stringify(got.order) !== JSON.stringify(c.expect.order)) {
      bad.push(`${c.id} order: got ${JSON.stringify(got.order)} want ${JSON.stringify(c.expect.order)}`);
    }
  }
  assert.equal(bad.length, 0, `${bad.length} mismatches over ${webCases.length} cases:\n${bad.join("\n")}`);
});
