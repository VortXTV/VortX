import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { existsSync, readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { isDeepStrictEqual } from "node:util";

registerHooks({ resolve(specifier, context, next) {
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
    const url = new URL(specifier + ".ts", context.parentURL);
    if (existsSync(fileURLToPath(url))) return { url: url.href, shortCircuit: true };
  }
  return next(specifier, context);
} });
const ranking = await import("./streamRanking.ts");
const fixture = JSON.parse(readFileSync(new URL("../../../test/fixtures/source-release-evidence-v1.json", import.meta.url)));
const filters = { all: {}, known: { hideUnknownResolution: true }, min1080: { minResolution: 1080 }, hdrOnly: { hdrOnly: true } };
const settings = { hideWords: "", requireWords: "", safetyFilter: "off" };
const group = streams => [{ transportUrl: "https://addon.invalid", addonName: "Source", streams }];
const stream = (id, row) => ({ name: row.text, url: "https://media.invalid/" + id + ".mp4" });
const sourceOf = tags => tags.find(t => ["Remux", "BluRay", "WEB"].includes(t)) ?? "";

test("the shared release evidence includes distinct pairs and browser-specific playback decisions", () => {
  assert.equal(fixture.schemaVersion, 1);
  assert.ok(fixture.cases.length >= 120);
  assert.equal(new Set(fixture.cases.map(c => c.id)).size, fixture.cases.length);
  assert.ok(fixture.cases.some(c => c.webBest && c.webReverseBest));
  for (const c of fixture.cases) assert.ok(Object.hasOwn(filters, c.filter), c.filter);
});

test("raw row facts, height, Watch text and release class agree before filtering", () => {
  const misses = [];
  for (const c of fixture.cases) for (const key of ["a", "b"]) {
    const { text, ...expected } = c[key];
    const row = stream(key, c[key]);
    const facts = ranking.rowFacts(row, "", "live");
    const tags = ranking.flavorTags(row);
    const h = ranking.resolutionOf(row);
    const tier = h === 2160 ? 4 : h === 1440 || h === 1080 ? 3 : h === 720 ? 2 : h === null ? 0 : 1;
    const quality = ranking.qualityLabel(row);
    const source = sourceOf(tags);
    const observed = { quality, tier, source, dv: tags.includes("DV"), hevc: tags.includes("HEVC") };
    const watch = ranking.watchLabel(row).split(" · ");
    if (!isDeepStrictEqual(observed, expected) || (facts.quality ?? "Other") !== expected.quality ||
        watch[0] !== (expected.quality === "Other" ? "Best" : expected.quality) ||
        watch.includes("DV") !== expected.dv || facts.pills.includes("DV") !== expected.dv ||
        sourceOf(watch) !== expected.source || sourceOf(facts.facts) !== expected.source) {
      misses.push([c.id, key, text, observed, expected]);
    }
  }
  assert.deepEqual(misses, []);
});

for (const reverse of [false, true]) {
  test("eligible rows, stable order, and browser Watch pick follow " + (reverse ? "reversed" : "forward") + " input", () => {
    const original = Object.getOwnPropertyDescriptor(globalThis, "navigator");
    Object.defineProperty(globalThis, "navigator", { configurable: true, value: { userAgent: "Browser" } });
    try {
      const misses = [];
      for (const c of fixture.cases) {
        const a = stream("a", c.a), b = stream("b", c.b);
        const id = row => row === a ? "a" : row === b ? "b" : null;
        const input = reverse ? [b, a] : [a, b];
        const kept = ranking.applyStreamFilters(group(input), { ...settings, ...filters[c.filter] });
        const ranked = ranking.rankedGroups(kept);
        const order = ranked.flatMap(g => g.streams.map(id));
        const eligible = kept[0].streams.map(id).sort();
        const expectedBest = reverse ? c.webReverseBest ?? c.reverseBest : c.webBest ?? c.best;
        const actual = [eligible, order, id(ranking.best(ranked)), id(ranking.pickPreferred(ranked, 0))];
        const expected = [[...c.eligible].sort(), reverse ? c.reverseOrder : c.order, expectedBest, expectedBest];
        if (!isDeepStrictEqual(actual, expected)) misses.push([c.id, actual, expected]);
        assert.deepEqual(ranking.rankedGroups(kept, true)[0]?.streams ?? [], kept[0].streams, c.id);
      }
      assert.deepEqual(misses, []);
    } finally {
      if (original) Object.defineProperty(globalThis, "navigator", original);
      else delete globalThis.navigator;
    }
  });
}

test("the picker retains the selected stream and shows the same range and source as Watch", () => {
  for (const [text, expected] of [["1080p DV BluRay", "Dolby Vision · BluRay"],
    ["The Web.2026.1080p HDTV", "Standard"], ["The.Web.2026.1080p.AMZN.WEB", "WEB"],
    ["1080p WEB-DL Blu-Ray Remux", "Remux"], ["1080p WEBRip {Remux DV}", "WEB"]]) {
    const row = stream("a", { text });
    const option = ranking.variantOptions(ranking.rankedGroups(group([row])), "1080p")[0];
    assert.equal(option.stream, row);
    assert.equal(option.label, expected, text);
  }
});

test("template contents cannot promote a service, remove a pending warning or bridge authored fields", () => {
  const link = stream("a", { text: "Film 1080p English" });
  const noisy = { ...link, title: "{1080p x265 {REMUX}} {3.8 GB} {DV hidden}" };
  assert.equal(ranking.score(noisy), ranking.score(link));
  assert.equal(ranking.sizeForSort(noisy), 0);
  assert.deepEqual(ranking.applyStreamFilters(group([noisy]), { ...settings, hideWords: "hidden", hideAV1: true })[0].streams, [noisy]);
  assert.equal(ranking.linkAvailability({ ...link, title: "⚡ {not cached}" }), null);
  assert.equal(ranking.continuityFacts({ ...link, title: "⚡ {not cached}" }), null);
  assert.equal(ranking.linkAvailability({ ...link, title: "{⚡ [RD+]}" }), "Web link");
  assert.equal(ranking.resolutionOf({ name: "720p {", title: "1080p }" }), 1080);
});

test("a standalone count label stays a measurement even without a peers column", () => {
  for (const name of ["Seeders 2160", "Seeds 1440", "Seeders\n576", "Peers 540"]) {
    assert.equal(ranking.resolutionOf({ name }), null, name);
    assert.equal(ranking.resolutionOf({ name: "UHD " + name }), 2160, name);
    assert.equal(ranking.automaticQualityAllowed({ name }), true, name);
  }
  assert.equal(ranking.resolutionOf({ name: "1080 Seeds 2160 | Peers 7" }), 1080);
});

test("filename delimiters support plain DV without admitting longer words", () => {
  const row = { ...stream("a", { text: "" }), behaviorHints: { filename: "Film_1080p_DV_AMZN_WEB.mp4" } };
  const other = { ...stream("b", { text: "1080p DVD DVB DVDRip" }) };
  assert.equal(ranking.watchLabel(row), "1080p · DV · WEB");
  assert.deepEqual(ranking.applyStreamFilters(group([other, row]), { ...settings, hdrOnly: true })[0].streams, [row]);
  assert.equal(ranking.score(row), ranking.score(stream("a", { text: "1080p DV AMZN WEB" })));
});

test("nested formatter noise cannot contribute a height, release class or decoder restriction", () => {
  const row = stream("a", { text: "720p {2160p Remux x265 {rule {a {b {c}}}}} WEB-DL" });
  assert.equal(ranking.watchLabel(row), "720p · WEB");
  assert.equal(ranking.isWebReady(row), true);
  assert.equal(ranking.linkAvailability({ ...row, name: "[RD+] {", title: "x }" }), null);
});

test("a width is not a height, a measured number cannot upgrade a release, and real browser limits remain", () => {
  const rows = [stream("a", { text: "2160 x 1080 1440 seeds" }), stream("b", { text: "2560x1440" })];
  assert.deepEqual(ranking.applyStreamFilters(group(rows), { ...settings, maxQuality: 1080 })[0].streams, [rows[0]]);
  assert.equal(ranking.pickPreferred(ranking.rankedGroups(group(rows)), 1080), rows[0]);
  for (const name of ["720 x 576", "540", "576i", "UHD 640x360", "4K 240p"]) {
    assert.equal(ranking.automaticQualityAllowed({ name }), false, name);
  }
  for (const name of ["576 MB", "540 peers", "Seeds: 480", "👤 480", "720p {SD}"]) {
    assert.equal(ranking.automaticQualityAllowed({ name }), true, name);
  }
  for (const [name, height] of [["UHD 640x360", 360], ["4K 240p", 240], ["576i", 576],
    ["720 × 576", 576], ["1080p {4K} 2160 MB", 1080]]) {
    assert.equal(ranking.resolutionOf({ name }), height, name);
  }
  const good = { ...rows[1], description: "{x265 TrueHD mkv}" };
  assert.equal(ranking.isWebReady(good), true);
  for (const behaviorHints of [{ notWebReady: true }, { filename: "movie.mkv" }, { filename: "title.H265.mp4" }]) {
    assert.equal(ranking.isWebReady({ ...good, behaviorHints }), false);
  }
});
