import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { existsSync, readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { isDeepStrictEqual } from "node:util";

// The shared source row facts corpus run against the real web ranker. The Apple and Android runners read
// the same file (test/fixtures/source-row-facts-v1.json), so all three print the same pills and facts.
registerHooks({ resolve(specifier, context, next) {
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
    const url = new URL(specifier + ".ts", context.parentURL);
    if (existsSync(fileURLToPath(url))) return { url: url.href, shortCircuit: true };
  }
  return next(specifier, context);
} });
const ranking = await import("./streamRanking.ts");
const fixture = JSON.parse(readFileSync(new URL("../../../test/fixtures/source-row-facts-v1.json", import.meta.url), "utf8"));
const viewer = fixture.conventions.viewerAudioLanguages[0];
/** The viewer's languages for one case, in the viewer's order: its own list when given, else the conventions'. */
const viewerOf = (c) => c.viewerAudioLanguages ?? fixture.conventions.viewerAudioLanguages;
const webCases = fixture.cases.filter((c) => c.platforms.includes("web"));
const byId = (id) => fixture.cases.find((c) => c.id === id);

/** Every web case whose reading differs from the fixture, as "id: got ... want ...". */
function mismatches(read, want) {
  const bad = [];
  for (const c of webCases) {
    const got = read(c.stream, c);
    const expected = want(c.expect);
    if (!isDeepStrictEqual(got, expected)) bad.push(`${c.id}: got ${JSON.stringify(got)} want ${JSON.stringify(expected)}`);
  }
  return bad;
}

function expectEveryCase(field, read, want) {
  const bad = mismatches(read, want);
  assert.equal(bad.length, 0, `${field} differs on ${bad.length} of ${webCases.length} cases:\n${bad.join("\n")}`);
}

test("the shared fixture is the version this runner reads", () => {
  assert.equal(fixture.schemaVersion, 1);
  assert.equal(fixture.conventions.factsSeparator, " · ");
  assert.equal(webCases.length, 67);
  assert.ok(!webCases.some((c) => c.stream.vortxProvider), "the web has no media server rows");
});

test("an unknown resolution reads Other, so the row draws no quality pill", () => {
  expectEveryCase("qualityLabel", (s) => ranking.qualityLabel(s), (e) => e.qualityLabel);
});

test("the Watch text marks Dolby Vision with the display test and keeps Best for an unknown quality", () => {
  // The Watch wording does not change on any platform, so the web keeps its leading "Best".
  expectEveryCase("watchLabel", (s) => ranking.watchLabel(s), (e) => e.watchLabel.replace(/^Other/, "Best"));
});

test("flavour tags read DVHDR, BL+RPU, HDR10P, DTS-HD MA, DD5.1 and AVC, and a size is not a channel layout", () => {
  expectEveryCase("flavorTags", (s) => ranking.flavorTags(s), (e) => e.flavorTags);
});

test("the row pills are the quality, then up to two ranges, then the audio or a plain junk word", () => {
  expectEveryCase("quality pill", (s, c) => ranking.rowFacts(s, viewerOf(c)).quality, (e) => e.qualityPill);
  expectEveryCase("trailing pills", (s, c) => ranking.rowFacts(s, viewerOf(c)).pills, (e) => e.trailingPills);
});

test("the facts line holds class, codec, size, seeders on torrents and the advertised languages, viewer first", () => {
  expectEveryCase("facts", (s, c) => ranking.rowFacts(s, viewerOf(c)).facts, (e) => e.facts);
  expectEveryCase("factsLine", (s, c) => ranking.rowFacts(s, viewerOf(c)).factsLine, (e) => e.factsLine);
});

test("the row shows CACHED only from the add-on's cache markers or a plain link", () => {
  expectEveryCase("showsCached", (s, c) => ranking.rowFacts(s, viewerOf(c)).showsCached, (e) => e.showsCached);
});

test("display seeders read seeds without a colon only before peers or leechers, capped at a million", () => {
  expectEveryCase("displaySeeders", (s) => ranking.displaySeeders(s), (e) => e.displaySeeders);
});

test("the display Dolby Vision test ignores bare profile tokens", () => {
  assert.equal(fixture.displayDolbyVision.length, 19);
  const bad = fixture.displayDolbyVision
    .filter((d) => ranking.isDolbyVisionDisplay(d.text) !== d.display)
    .map((d) => `${JSON.stringify(d.text)}: want ${d.display} (${d.note})`);
  assert.equal(bad.length, 0, bad.join("\n"));
});

test("without a viewer language the advertised languages are only sorted", () => {
  const c = byId("languages-viewer-first");
  assert.deepEqual(c.expect.languageCodes, ["en", "de"]);
  assert.equal(ranking.rowFacts(c.stream, "").factsLine, "WEB · H.264 · 4.4 GB · 33 seeders · DE EN");
  assert.equal(ranking.rowFacts(c.stream, " EN ").factsLine, c.expect.factsLine);
});

test("with the audio language left on Original the row lists the browser's language first, as the apps use the device's", () => {
  const c = byId("languages-viewer-first");
  const real = Object.getOwnPropertyDescriptor(globalThis, "navigator");
  const browser = (language, languages) =>
    Object.defineProperty(globalThis, "navigator", { configurable: true, value: { language, languages } });
  try {
    browser("en-GB", ["en-GB", "de"]);
    assert.equal(ranking.rowViewerLanguage(""), "en");
    assert.equal(ranking.rowFacts(c.stream, ranking.rowViewerLanguage("")).factsLine, c.expect.factsLine);
    assert.equal(ranking.rowViewerLanguage("de"), "de", "a chosen audio language still leads");
    browser("", ["pt-BR"]);
    assert.equal(ranking.rowViewerLanguage(""), "pt");
    browser("", []);
    assert.equal(ranking.rowViewerLanguage(""), "", "no language known: the codes stay sorted");
  } finally {
    Object.defineProperty(globalThis, "navigator", real);
  }
});

test("seeder counts group thousands the same way on every platform", () => {
  assert.equal(ranking.seedersText(1), "1 seeder");
  assert.equal(ranking.seedersText(0), "0 seeders");
  assert.equal(ranking.seedersText(1402), "1,402 seeders");
  assert.equal(ranking.seedersText(12804), "12,804 seeders");
  assert.equal(ranking.seedersText(1000000), "1,000,000 seeders");
});

test("a screen reader hears the formats spelled out, in the Apple rows' words", () => {
  const spoken = (id) => ranking.spokenRowFacts(ranking.rowFacts(byId(id).stream, viewer));
  // The same three literals the Apple runner checks (app/Tests/SourceRowFactsTests.swift).
  assert.equal(spoken("sample-09-harborline-4k-seeds"),
    "Dolby Vision, HDR10 plus, Dolby Atmos 5.1, web, HEVC, 18.4 gigabytes, 212 seeders, English, Spanish");
  assert.equal(spoken("sample-11-harborline-4k-dts-hd-ma"),
    "HDR10, DTS-HD Master Audio 7.1, Blu-ray, HEVC, 31.9 gigabytes, 87 seeders, Spanish");
  assert.equal(spoken("sample-13-harborline-hdcam"), "cam, H.264, 1.4 gigabytes, 320 seeders");
  assert.equal(spoken("sample-01-lantern-4k-remux"), "Dolby Vision, HDR10, Dolby Atmos 7.1, Remux, HEVC, 61.7 gigabytes");
  const pill = (text) => ranking.spokenRowFacts({ quality: null, pills: [text], facts: [], factsLine: "", showsCached: false });
  for (const [text, words] of [["DD+ 5.1", "Dolby Digital Plus 5.1"], ["DD 5.1", "Dolby Digital 5.1"],
    ["TRUEHD 7.1", "Dolby TrueHD 7.1"], ["DTS-HD 5.1", "DTS-HD 5.1"], ["AAC", "AAC"], ["TELESYNC", "telesync"],
    ["R5", "R5"], ["HDR", "HDR"]]) {
    assert.equal(pill(text), words, text);
  }
});

test("leaked add-on templates cannot supply a format, quality, score, or required term", () => {
  // A broken add-on template can leak "{...}" into the stream text. The row's pills and facts leave it out.
  const leaked = { url: "https://media.invalid/leak",
    name: "Lantern {stream.audio == 'atmos' ? 'ATMOS' : ''} {cannot_apply_modifier_to_null(replace('2160p','4k'))}",
    description: "Saltwater.Meridian.2026.720p.WEB-DL.x264.AAC.mkv\n1.2 GB" };
  assert.deepEqual(ranking.rowFacts(leaked, viewer).pills, ["AAC"]);
  assert.equal(ranking.rowFacts(leaked, viewer).factsLine, "WEB · H.264 · 1.2 GB");
  const actual = { ...leaked, name: "Lantern" };
  for (const read of [ranking.score, ranking.resolutionOf, ranking.isWebReady, ranking.watchLabel]) {
    assert.deepEqual(read(leaked), read(actual), read.name);
  }
  const groups = [{ transportUrl: "a", addonName: "A", streams: [{ url: "https://media.invalid/u", name: "Uncached ⏳ {instant}" }] }];
  const kept = ranking.applyStreamFilters(groups, { hideWords: "", requireWords: "instant", safetyFilter: "off" });
  assert.equal(kept[0].streams.length, 0, "a required word in leaked template code is not a release term");
  // The facts read the name without its container, so a ".ts" file is not a TeleSync release.
  assert.deepEqual(ranking.flavorTags({ infoHash: "ab", name: "Saltwater.Meridian.2026.x264.ts" }), ["H.264"]);
  // Browsers cannot demux Matroska: the auto-pick must still see ".mkv" in the description.
  assert.equal(ranking.isWebReady(leaked), false);
});

test("a title word after the add-on's quality line is not an advertised language", () => {
  // Web only: the shared fixture has no case of this shape, so the Apple and Android rows are unchanged by it.
  const row = (name, title) => ranking.rowFacts({ url: "https://media.invalid/a.mp4", name, title }, "en");
  assert.equal(row("Torrentio\n1080p", "The.French.Dispatch.2021.1080p.WEBRip.x264").factsLine, "WEB · H.264");
  assert.equal(row("Torrentio\n1080p", "The.French.Dispatch.2021.1080p.FRENCH.WEBRip.x264").factsLine, "WEB · H.264 · FR",
    "a language tag after the year still shows");
  assert.equal(row("Torrentio\n1080p German", "Saltwater.Meridian.2021.1080p.WEBRip.x264").factsLine, "WEB · H.264 · DE",
    "and so does one in the name after its quality");
  assert.equal(row("Torrentio", "The.French.Dispatch.2021.1080p.WEBRip.x264").factsLine, "WEB · H.264",
    "a name with no quality reads as before");
});

test("a change to the shared fixture alone still runs this runner, on pull requests and on main", () => {
  // This runner is part of npm test in the source contracts workflow; the workflow runs only for listed paths.
  const workflow = readFileSync(new URL("../../../.github/workflows/source-contracts.yml", import.meta.url), "utf8");
  const lists = {};
  let trigger = null;
  let inPaths = false;
  for (const line of workflow.split("\n")) {
    if (/^jobs:/.test(line)) break;
    const opened = /^  ([a-z_]+):/.exec(line);
    if (opened) [trigger, inPaths] = [opened[1], false];
    else if (/^    paths:\s*$/.test(line)) inPaths = true;
    else if (/^    \S/.test(line)) inPaths = false;
    const item = inPaths && /^ {6}- ["']?([^"']+)["']?\s*$/.exec(line);
    if (item) (lists[trigger] ??= []).push(item[1]);
  }
  for (const name of ["pull_request", "push"]) {
    assert.ok(lists[name]?.includes("webapp/**"), `${name} still lists the web app`);
    assert.ok(lists[name].includes("test/fixtures/source-row-facts-v1.json"), `${name} lists the shared fixture`);
  }
});

test("sizes and swarm counts stay measurements across labels, ranking, Watch and the quality cap", () => {
  const direct = { url: "https://media.invalid/play" };
  const measured = [
    ["720p 2.50 GB 👤 2160", 720], ["4K 2.50 GB 👤 720", 2160], ["720p 200 MB 👤 12160", 720],
    ["Film.1080.BluRay 720 MiB", 1080], ["Season 1 576 1.720 GB", 576], ["Film 2160 12 GiB", 2160],
    ["540p 👤️:\r\n1440", 540], ["720p Seeders:\n2160", 720], ["720p 2160\nMB", 720],
    ["720p 2160 seeders 7 peers", 720], ["720p 7 seeders 2160 peers", 720],
    ["720p 2160 peers", 720], ["720p 1080 leechers", 720], ["720p 1440 × 720", 720],
    ["720p 2160 KB", 720], ["720p 1080 KiB", 720], ["720p 1440 TB", 720], ["720p 2160.5 TiB", 720],
    ["720p Peers: 2160", 720], ["720p 2160 seeders", 720], ["1080 Seeds 2160 | Peers 7", 1080],
    ["1080 Seeders: 2160", 1080], ["720p Seeds 42 | Peers 2160", 720], ["UHD.1080p", 1080],
  ];
  for (const [title, height] of measured) {
    const stream = { ...direct, title };
    const label = height === 2160 ? "4K" : height + "p";
    assert.equal(ranking.resolutionOf(stream), height, title);
    assert.equal(ranking.qualityLabel(stream), label, title);
    assert.ok(ranking.watchLabel(stream).startsWith(label), title);
  }
  for (const title of ["720 × 404", "720 x 404"]) {
    assert.equal(ranking.resolutionOf({ ...direct, title }), null);
  }
  const row = { ...direct, title: measured[0][0] };
  const groups = [{ streams: [row, { ...direct, title: "1440p" }, { ...direct, title: "720 MB" }] }];
  const filtered = ranking.applyStreamFilters(groups, {
    maxQuality: 720, minResolution: 720, hideUnknownResolution: true, hideWords: "", requireWords: "",
  });
  assert.deepEqual(filtered[0].streams, [row]);
  assert.equal(ranking.sizeForSort(row), 2.5);
  assert.equal(ranking.seedersForSort(row), 2160);
  assert.equal(ranking.pickPreferred([{ streams: [row, { ...direct, title: "480p" }] }], 720), row);
});

test("a size or seeder count on its own gives no quality tier", () => {
  for (const title of ["720 MB", "1080.00 GB", "2160.5 GiB", "1.720 MiB", "480\u00a0MB",
    "Seeders: 1440", "Seeds: 576", "👤 2160", "Seeders: 12160", "Seeds 1080 / Leechers 2"]) {
    assert.equal(ranking.resolutionOf({ title }), null, title);
    assert.equal(ranking.rowFacts({ title }).quality, null, title);
  }
});

test("an incomplete count or size in one add-on field cannot consume another field's height", () => {
  for (const row of [{ name: "Peers", description: "1080" }, { title: "Seeders:", description: "1080" },
    { name: "👤", behaviorHints: { filename: "1080.mkv" } }, { name: "1080", title: "MB" }]) {
    assert.equal(ranking.resolutionOf(row), 1080);
    assert.equal(ranking.sizeForSort(row), 0);
    assert.equal(ranking.seedersForSort(row), -1);
    assert.equal(ranking.score(row), ranking.score({ title: "1080" }));
  }
});

test("the small file penalty follows the advertised height and preserves true dimensions", () => {
  const score = (title) => ranking.score({ title });
  for (const measure of ["👤 2160", "👤 12160", "Seeders: 1080", "Peers: 2160", "2160 seeders 7 peers"]) {
    assert.equal(score("720p 200 MB " + measure), score("720p 200 MB"), measure);
  }
  for (const claim of ["2160p", "3840x2160", "3840×2160p", "2160i", "UHD", "1080p"]) {
    assert.ok(score(claim + " 200 MB") < 0, claim);
  }
  assert.ok(score("UHD.1080p 900 MB") > 0);
});

test("continuity rejects conflicting video heights and ignores unrelated measurements", () => {
  const facts = (title) => ranking.continuityFacts({ url: "https://media.invalid/play", title: "Show 720p English " + title });
  assert.deepEqual(facts("2.50 GB 👤 2160"), { language: "en", tier: "direct" });
  assert.deepEqual(facts("2160\nMB"), facts(""));
  for (const claim of ["1080p", "3840x2160", "360i", "UHD"]) assert.equal(facts(claim), null, claim);
});

test("variant labels only append a size supplied in one field", () => {
  const label = (title) => ranking.variantOptions([{ streams: [{ name: "1080", title }] }], "1080p")[0].label;
  assert.equal(label("GB WEB"), "WEB");
  assert.equal(label("2.50 GiB WEB"), "WEB  ·  2.50 GB");
});

test("a zero in a separate field cannot complete a dead torrent claim", () => {
  const torrent = { infoHash: "a".repeat(40) };
  const split = [{ ...torrent, name: "👤", title: "0" }, { ...torrent, title: "Part 0", description: "seeders" }];
  const rows = [...split, { ...torrent, title: "👤 0" }, { ...torrent, title: "0 seeders" }];
  const settings = { hideDeadTorrents: true, hideWords: "", requireWords: "" };
  assert.deepEqual(ranking.applyStreamFilters([{ streams: rows }], settings)[0].streams, split);
});
