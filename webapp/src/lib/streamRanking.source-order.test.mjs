import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { existsSync } from "node:fs";
import { fileURLToPath } from "node:url";

// The real ranking module; only extensionless relative imports are resolved to their .ts files.
registerHooks({ resolve(specifier, context, next) {
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
    const url = new URL(specifier + ".ts", context.parentURL);
    if (existsSync(fileURLToPath(url))) return { url: url.href, shortCircuit: true };
  }
  return next(specifier, context);
} });

const ranking = await import("./streamRanking.ts");
const { rankedGroups, best, pickPreferred, playbackFallbacks, sourceTypeOf } = ranking;

// A 4K cached debrid link and a smaller usenet link: on quality alone the debrid one always wins.
const debrid = { url: "https://media.invalid/debrid.mp4", name: "[RD+] VortX", title: "Film 2160p WEB-DL 12 GB" };
const usenet = { url: "https://media.invalid/usenet.mp4", name: "Usenet", title: "Film 720p WEB-DL 2 GB" };
const groups = [{ transportUrl: "https://addon.invalid", addonName: "Add-on", streams: [debrid, usenet] }];

const debridFirst = ["debrid", "usenet", "torrent", "direct"];
const usenetFirst = ["usenet", "debrid", "torrent", "direct"];

test("counting playable rows agrees with ranking without reading quality or ordering the sources", () => {
  const mixed = [
    { ...groups[0], streams: [{ externalUrl: "https://media.invalid" }, debrid, debrid, { infoHash: "a".repeat(40) }] },
    { transportUrl: "other", addonName: "Other", streams: [{ ytId: "clip" }, usenet, { url: "file:///movie" }] },
  ];
  const releases = { isEmpty: false, verdict: stream => stream === usenet ? "dead" : null };
  assert.equal(ranking.countPlayableStreams(mixed), 3, "duplicate and known-dead playable rows still count");
  for (const keepOrder of [true, false]) {
    const listed = rankedGroups(mixed, keepOrder, debridFirst, releases, "imax");
    assert.equal(ranking.countPlayableStreams(mixed), listed.flatMap(group => group.streams).length);
  }
  const row = { url: "https://media.invalid/no-ranking", get name() { assert.fail("ranking a count"); } };
  assert.equal(ranking.countPlayableStreams([{ ...groups[0], streams: [row] }]), 1);
  assert.equal(ranking.countPlayableStreams([]), 0);
});

test("Watch, source type and the displayed resolution follow edits to the same source", () => {
  const row = { name: "Release", title: "Colour test", behaviorHints: { filename: "Film.720p.mp4" } };
  function compare() {
    const fresh = { ...row, behaviorHints: { ...row.behaviorHints } };
    assert.equal(ranking.qualityLabel(row), ranking.qualityLabel(fresh));
    assert.equal(ranking.resolutionOf(row), ranking.resolutionOf(fresh));
    assert.equal(ranking.score(row), ranking.score(fresh));
    assert.equal(sourceTypeOf(row), sourceTypeOf(fresh));
  }
  compare();
  row.behaviorHints.filename = "Film.2160p.mp4";
  compare();
  row.infoHash = "1".repeat(40);
  compare();
  row.rarUrls = null;
  compare();
  delete row.rarUrls;
  row.url = "https://media.invalid/file.mp4";
  compare();
  delete row.infoHash;
  compare();
  row.name = "Usenet";
  compare();
  row.title = "Colour test REMUX";
  compare();
  row.description = "Dolby Atmos";
  compare();
});

test("an edited cache denial takes effect for an existing link and can be removed", () => {
  const row = { name: "[RD+]", url: "https://media.invalid/clip.mp4", title: "Movie 1080p" };
  const initial = ranking.score(row);
  assert.equal(ranking.linkAvailability(row), "Instant per add-on");
  row.description = "{cache: false}";
  assert.equal(ranking.linkAvailability(row), null);
  assert.equal(ranking.score(row), initial - 8000);
  delete row.description;
  assert.equal(ranking.linkAvailability(row), "Instant per add-on");
  assert.equal(ranking.score(row), initial);
});

test("streams are classified into the saved source types", () => {
  assert.equal(sourceTypeOf(debrid), "debrid");
  assert.equal(sourceTypeOf(usenet), "usenet");
  assert.equal(sourceTypeOf({ infoHash: "a".repeat(40), name: "Torrent 1080p" }), "torrent");
  assert.equal(sourceTypeOf({ url: "https://media.invalid/a.mp4", infoHash: "b".repeat(40) }), "debrid");
  assert.equal(sourceTypeOf({ url: "https://media.invalid/b.mp4", title: "1080p uncached" }), "direct");
  assert.equal(sourceTypeOf({ infoHash: "c".repeat(40), name: "[TB🔄] 1080p" }), "debrid");
  assert.equal(sourceTypeOf({ infoHash: "d".repeat(40), name: "Film 1080p (Instant RD)" }), "debrid");
});

test("changing the source-type order changes the web ranking", () => {
  const ranked = (order) => rankedGroups(groups, false, order)[0].streams;
  assert.deepEqual(ranked(debridFirst), [debrid, usenet]);
  assert.deepEqual(ranked(usenetFirst), [usenet, debrid], "the preferred type outranks a higher quality");

  assert.equal(best(rankedGroups(groups, false, debridFirst), debridFirst), debrid);
  assert.equal(best(rankedGroups(groups, false, usenetFirst), usenetFirst), usenet);
  assert.equal(pickPreferred(rankedGroups(groups, false, usenetFirst), 0, usenetFirst), usenet);
  assert.equal(pickPreferred(rankedGroups(groups, false, usenetFirst), 2160, usenetFirst), usenet);
  assert.deepEqual(playbackFallbacks(rankedGroups(groups, false, usenetFirst), usenetFirst), [usenet, debrid]);
  assert.deepEqual(playbackFallbacks(rankedGroups(groups, false, debridFirst), debridFirst), [debrid, usenet]);
});

test("quality still ranks sources of the same type", () => {
  const small = { url: "https://media.invalid/small.mp4", name: "[RD+]", title: "Film 720p WEB-DL" };
  const big = { url: "https://media.invalid/big.mp4", name: "[RD+]", title: "Film 2160p WEB-DL" };
  const same = [{ transportUrl: "https://addon.invalid", addonName: "Add-on", streams: [small, big] }];
  assert.deepEqual(rankedGroups(same, false, usenetFirst)[0].streams, [big, small]);
});

test("entries this client does not know never push a known type out of its place", () => {
  // Kept for newer builds, these slots must not use up the tier steps the known types rank by.
  const order = ["mediaServer", "future-a", "future-b", "future-c", "usenet", "debrid"];
  assert.deepEqual(rankedGroups(groups, false, order)[0].streams, [usenet, debrid]);
});

test("a type the order leaves out ranks with the last listed type", () => {
  const direct = { url: "https://media.invalid/direct.mp4", title: "Film 2160p uncached" };
  const slowUsenet = { url: "https://media.invalid/nzb.mp4", name: "Usenet", title: "Film 720p ⏳" };
  const mixed = [{ transportUrl: "https://addon.invalid", addonName: "Add-on", streams: [slowUsenet, direct] }];
  assert.equal(sourceTypeOf(direct), "direct");
  assert.deepEqual(rankedGroups(mixed, false, ["usenet"])[0].streams, [direct, slowUsenet],
    "with both types in the same slot, quality decides");
  assert.deepEqual(rankedGroups(mixed, false, ["usenet", "direct"])[0].streams, [slowUsenet, direct]);
});

test("the add-on order setting still keeps the add-on's own order", () => {
  assert.deepEqual(rankedGroups(groups, true, usenetFirst)[0].streams, [debrid, usenet]);
});

// ---- The Streams filters added for the 0.5.8 source list: pattern words, a quality floor, unstated quality and
// audio language. The same rules as StreamRanking.passesUserFilters in the Apple app.

const { applyStreamFilters, sizeForSort, seedersForSort, sortedSourceRows } = ranking;
const FILTERS_OFF = {
  directLinksOnly: false, instantOnly: false, hideDeadTorrents: false, hdrOnly: false, hideAV1: false,
  safetyFilter: "off", maxQuality: 0, maxFileSizeGB: 0, hideWords: "", requireWords: "", keywordsAreRegex: false,
  minResolution: 0, hideUnknownResolution: false, preferredAudioOnly: false, audioLang: "en", preferKeywords: "",
};
const titled = (title) => ({ url: `https://media.invalid/${encodeURIComponent(title)}.mp4`, title });

test("the unsorted Watch pool selects the exact ranked row under the same checks", () => {
  const a = { ...usenet, title: "Film 1080p IMAX", behaviorHints: { proxyHeaders: { request: { Referer: "a" } } } };
  const b = { ...a, behaviorHints: { proxyHeaders: { request: { Referer: "b" } } } };
  const mixed = [
    { ...groups[0], streams: [{ ytId: "clip" }, { infoHash: "f".repeat(40) }, { ...a, zipUrls: [] }] },
    { ...groups[0], streams: [titled("Film 2160p HEVC DTS"), a, b, debrid, titled("Film 480p")] },
    { ...groups[0], transportUrl: "other", streams: [titled("Film 1080p"), usenet, titled("Film IMAX"), { ...a }] },
  ];
  const dead = predicate => ({ isEmpty: false, verdict: s => predicate(s) ? "dead" : "played" });
  const memory = [undefined, dead(s => s === a || s === debrid), dead(() => true)];
  for (const filters of [{}, { hideWords: "imax" }, { minResolution: 1080, hideUnknownResolution: true }]) {
    const filtered = applyStreamFilters(mixed, { ...FILTERS_OFF, ...filters });
    for (const snapshot of memory) {
      const pool = ranking.playableGroups(filtered, snapshot);
      assert.equal(pool.length, 2);
      for (const keep of [false, true]) for (const order of [undefined, debridFirst, usenetFirst])
        for (const words of ["", "imax"]) {
          const displayed = rankedGroups(filtered, keep, order, snapshot, words);
          for (const guard of [false, true]) {
            const admit = groups => guard
              ? groups.map(g => ({ ...g, streams: g.streams.filter(ranking.automaticQualityAllowed) })) : groups;
            const expected = admit(displayed), unsorted = admit(pool);
            for (const cap of [0, 360, 720, 1080]) for (const current of [snapshot, undefined]) {
              const pick = groups => pickPreferred(groups, cap, order, current, words);
              assert.equal(pick(unsorted), pick(expected), "same object even for tied URLs and changed verdicts");
            }
          }
        }
    }
  }
});
const kept = (streams, patch) =>
  applyStreamFilters([{ transportUrl: "a", addonName: "A", streams }], { ...FILTERS_OFF, ...patch })[0].streams.map((s) => s.title);

test("pattern mode reads Hide and Require as one case-insensitive pattern each", () => {
  const list = [titled("Film 2160p HDCAM"), titled("Film 1080p TeleSync"), titled("Film 1080p REMUX"), titled("Film 4K WEB-DL")];
  assert.deepEqual(kept(list, { hideWords: "hdcam|telesync" }), list.map((s) => s.title),
    "off, the words are plain text, so a bar is just a character");
  assert.deepEqual(kept(list, { hideWords: "hdcam|telesync", keywordsAreRegex: true }), ["Film 1080p REMUX", "Film 4K WEB-DL"]);
  assert.deepEqual(kept(list, { requireWords: "2160p|4K", keywordsAreRegex: true }), ["Film 2160p HDCAM", "Film 4K WEB-DL"]);
  assert.deepEqual(kept(list, { requireWords: "REMUX", keywordsAreRegex: true }), ["Film 1080p REMUX"]);
});

test("in pattern mode a comma list is one pattern, never split into words", () => {
  const list = [titled("Film 1080p CAM"), titled("Film 1080p TS"), titled("Film 2160p REMUX")];
  assert.deepEqual(kept(list, { hideWords: "cam, ts", keywordsAreRegex: true }), list.map((s) => s.title),
    "no release holds the text \"cam, ts\", so its parts hide nothing");
  assert.deepEqual(kept(list, { requireWords: "remux|2160p", keywordsAreRegex: true }), ["Film 2160p REMUX"],
    "the bar is part of the pattern, not a word to find");
});

test("a pattern that does not compile filters nothing", () => {
  const list = [titled("Film 1080p"), titled("Film 720p")];
  assert.deepEqual(kept(list, { hideWords: "(", keywordsAreRegex: true }), ["Film 1080p", "Film 720p"]);
  assert.deepEqual(kept(list, { requireWords: "[", keywordsAreRegex: true }), ["Film 1080p", "Film 720p"]);
  assert.deepEqual(kept(list, { hideWords: "   ", requireWords: "", keywordsAreRegex: true }), ["Film 1080p", "Film 720p"]);
});

test("a minimum quality drops only a stated lower quality", () => {
  const list = [titled("Film 2160p"), titled("Film 1080p"), titled("Film 720p"), titled("Film 480p"), titled("Film WEB-DL")];
  assert.deepEqual(kept(list, { minResolution: 1080 }), ["Film 2160p", "Film 1080p", "Film WEB-DL"]);
  assert.deepEqual(kept(list, { minResolution: 2160 }), ["Film 2160p", "Film WEB-DL"]);
  assert.deepEqual(kept(list, { minResolution: 0 }), list.map((s) => s.title));
});

test("hiding unstated quality drops only sources that name no resolution", () => {
  const list = [titled("Film 4K"), titled("Film 720p"), titled("Film WEB-DL"), titled("Film")];
  assert.deepEqual(kept(list, { hideUnknownResolution: true }), ["Film 4K", "Film 720p"]);
});

test("my audio language only drops a release that clearly has one other language", () => {
  const list = [
    titled("Film 2021 2160p ITALIAN"), titled("Film 2021 1080p ENGLISH"), titled("Film 2021 1080p MULTI ITALIAN"),
    titled("Film 2021 1080p German English"), titled("Film 2021 1080p Italian German"), titled("Film 2021 1080p WEB-DL"),
    titled("The French Dispatch 2021 1080p"), titled("Film 2021 1080p KORSUB"), titled("Film 2021 1080p 🇩🇪🇮🇹"),
  ];
  assert.deepEqual(kept(list, { preferredAudioOnly: true, audioLang: "en" }), list.slice(1).map((s) => s.title));
  assert.deepEqual(kept(list, { preferredAudioOnly: true, audioLang: "it-IT" }),
    list.filter((s) => s.title !== "Film 2021 1080p ENGLISH").map((s) => s.title),
    "the viewer's own language is never dropped, and English is foreign to an Italian viewer");
  assert.deepEqual(kept(list, { preferredAudioOnly: true, audioLang: "tr" }), list.map((s) => s.title),
    "a language the parser cannot read keeps everything rather than guessing");
  assert.deepEqual(kept(list, { preferredAudioOnly: false }), list.map((s) => s.title));
});

test("my audio language reads the release's own tags, not title words after the add-on's quality line", () => {
  // The common add-on shape: the name carries only the quality ("Torrentio\n1080p"), the title the release name.
  const named = (name, title) => ({ url: `https://media.invalid/${encodeURIComponent(name + title)}.mp4`, name, title });
  const list = [
    named("Torrentio\n1080p", "The.French.Dispatch.2021.1080p.WEBRip.x264"),
    named("Torrentio\n720p", "The.Italian.Job.2003.720p.BluRay.x264"),
    named("Torrentio\n1080p", "Saltwater.Meridian.2021.1080p.ITALIAN.WEBRip.x264"),
    named("Torrentio\n1080p Italian", "Saltwater.Meridian.2021.1080p.WEBRip.x264"),
    named("Torrentio\n1080p", "Inception"),
  ];
  assert.deepEqual(kept(list, { preferredAudioOnly: true, audioLang: "en" }), [list[0].title, list[1].title, list[4].title],
    "a title word is no claim, while a language tag after the year, or in the name after its quality, still is");
});

test("Prefer words lift a source within its type and never hide anything", () => {
  const plain = { url: "https://media.invalid/a.mp4", name: "[RD+]", title: "Film 1080p WEB-DL" };
  // IMAX, not Atmos: Watch already prefers audio a browser can play, which would hide the lift.
  const imax = { url: "https://media.invalid/b.mp4", name: "[RD+]", title: "Film 720p WEB-DL IMAX" };
  const list = [{ transportUrl: "a", addonName: "A", streams: [plain, imax] }];
  assert.deepEqual(rankedGroups(list, false, debridFirst)[0].streams, [plain, imax]);
  assert.deepEqual(rankedGroups(list, false, debridFirst, undefined, " IMAX , proper ")[0].streams, [imax, plain]);
  assert.equal(best(rankedGroups(list, false, debridFirst), debridFirst, undefined, "imax"), imax, "Watch follows the lift");
  assert.equal(pickPreferred(rankedGroups(list, false, debridFirst), 1080, debridFirst, undefined, "imax"), imax);
  assert.deepEqual(playbackFallbacks(rankedGroups(list, false, debridFirst), debridFirst, undefined, "imax"), [imax, plain]);
  assert.deepEqual(kept([plain, imax], { preferKeywords: "imax" }), [plain.title, imax.title], "Prefer never filters");
  assert.deepEqual(rankedGroups(list, true, debridFirst, undefined, "imax")[0].streams, [plain, imax],
    "the add-on's own order still wins when that setting is on");
  assert.deepEqual(rankedGroups(list, false, debridFirst, undefined, "imax|proper")[0].streams, [plain, imax],
    "Prefer words are always plain words");
});

test("a preferred, cached, top quality source never jumps its source type", () => {
  const slowDebrid = { url: "https://media.invalid/slow.mp4", name: "[RD download]", title: "Film DVDRip" };
  const bestUsenet = { url: "https://media.invalid/nzb.mp4", name: "Usenet ⚡",
    title: "Film 2160p REMUX HDR Atmos 99 GB" };
  assert.equal(sourceTypeOf(slowDebrid), "debrid");
  assert.equal(sourceTypeOf(bestUsenet), "usenet");
  const list = [{ transportUrl: "a", addonName: "A", streams: [bestUsenet, slowDebrid] }];
  assert.deepEqual(rankedGroups(list, false, debridFirst, undefined, "remux")[0].streams, [slowDebrid, bestUsenet]);
});

test("size and seeder sort keys read what the row shows", () => {
  assert.equal(sizeForSort(titled("Film 18.4 GiB")), 18.4);
  assert.equal(sizeForSort(titled("Film 4.4 GB")), 4.4);
  assert.equal(sizeForSort(titled("Film 700 MB")), 700 / 1024);
  assert.equal(sizeForSort(titled("Film")), 0);
  assert.equal(sizeForSort(titled("Film Season Pack 2.4 TB 1200 GB")), 1200, "a large season pack is a real size");
  for (const junk of ["Film 123456789 GB", `Film ${"9".repeat(400)} GB`]) {
    assert.equal(sizeForSort(titled(junk)), 0, "a number no file could be sorts as unknown, not first");
  }
  assert.equal(seedersForSort({ infoHash: "a", title: "Film Seeders: 33" }), 33);
  assert.equal(seedersForSort({ infoHash: "b", title: "Film 👤 212" }), 212);
  assert.equal(seedersForSort({ infoHash: "c", description: "Film\nSeeds 50 Peers 3" }), 50);
  assert.equal(seedersForSort({ infoHash: "d", title: "The Bad Seed 2018" }), -1);
});

test("sorting by size or seeders is stable and descending, and Best keeps the ranked order", () => {
  const rows = ["Film 700 MB", "Film", "Film 4.4 GB 👤 9", "Film 18.4 GB", "Film 2 GB 👤 9", "Film 👤 40"]
    .map((title, index) => ({ stream: { infoHash: String(index), title }, index }));
  const order = (sort) => sortedSourceRows(rows, sort).map((row) => row.index);
  assert.deepEqual(order("best"), [0, 1, 2, 3, 4, 5]);
  assert.deepEqual(order("size"), [3, 2, 4, 0, 1, 5]);
  assert.deepEqual(order("seeders"), [5, 2, 4, 0, 1, 3]);
  assert.deepEqual(rows.map((row) => row.index), [0, 1, 2, 3, 4, 5], "the input is not reordered");
  assert.deepEqual(order("anything else"), [0, 1, 2, 3, 4, 5]);
});

test("Prefer words choose which release stands for a flavour in the Quality picker", () => {
  const plain = { url: "https://media.invalid/a.mp4", name: "[RD+]", title: "Film 1080p WEB-DL 8 GB" };
  const imax = { url: "https://media.invalid/b.mp4", name: "[RD+]", title: "Film 1080p WEB-DL IMAX 4 GB" };
  const ranked = rankedGroups([{ transportUrl: "a", addonName: "A", streams: [plain, imax] }], false, debridFirst);
  const web = (...prefer) => ranking.variantOptions(ranked, "1080p", undefined, ...prefer).find((o) => o.label.startsWith("WEB"));
  assert.equal(web().stream, plain, "without Prefer words the larger file stands for WEB");
  assert.equal(web("").stream, plain);
  assert.equal(web("imax").stream, imax, "the preferred release stands for WEB");
  assert.equal(web("imax").label, "WEB  ·  4 GB", "the label names the release it plays");
});

test("file size and audio can independently require stated details without treating unknowns as matches", () => {
  const filter = (names, flags, overrides = {}) => applyStreamFilters(
    [{ streams: names.map(titled) }], { ...FILTERS_OFF, ...overrides }, flags)[0].streams.map(s => s.title);
  const sized = ["Film 1080p 1.5 GB", "Title.2026.720p.700MiB", "40 MB", "1 GiB"];
  const missing = ["Film", "100000 GB", "0 MB", "-1 GB", "5 Mbps", "1 GB/s", "{2 GB}", "4 Gbps"];
  assert.deepEqual(filter([...sized, ...missing], { hideUnknownSize: true }), sized);
  assert.deepEqual(filter([...sized, ...missing], {}), [...sized, ...missing]);
  assert.deepEqual(filter(["2048 MiB", "2 GB", "3000 MiB", "0 GB", "Film"], { hideUnknownSize: true },
    { maxFileSizeGB: 2 }), ["2048 MiB", "2 GB"]);
  const labelled = ["Film 1080p English", "Film 720p Hindi", "Audio: German", "1080p Dual Audio English Hindi", "1440p Hindi", "540p French"];
  const uncertain = ["English Patient", "The English Patient 1996 1080p", "1080p MULTI", "Dual", "English subtitles",
    "1080p Subs: English", "1080p 🇮🇳", "1080p Englishman", "1080p No English", "Audio: not English", "1080p {French}", "Film"];
  assert.deepEqual(filter([...labelled, ...uncertain], { hideUnknownAudio: true }), labelled);
  assert.deepEqual(filter(labelled, { hideUnknownAudio: true }, { preferredAudioOnly: true, audioLang: "tr" }), labelled,
    "an unsupported preference cannot reject known audio languages");
  assert.deepEqual(filter(["Film", ...labelled], { hideUnknownAudio: true }, { preferredAudioOnly: true }),
    [labelled[0], labelled[3]]);
  assert.deepEqual(filter(["Film", "1080p MULTI"], {}, { preferredAudioOnly: true }), ["Film", "1080p MULTI"]);
});

test("a source name carrying quality cannot turn the movie title into an audio claim", () => {
  const keep = { name: "1080p", title: "The English Patient", description: "Audio: French" };
  const none = { name: "1080p", title: "The English Patient", description: "MULTI" };
  const group = { streams: [none, keep] };
  assert.deepEqual(applyStreamFilters([group], FILTERS_OFF, { hideUnknownAudio: true })[0].streams, [keep]);
  assert.deepEqual(applyStreamFilters([group], { ...FILTERS_OFF, preferredAudioOnly: true }, { hideUnknownAudio: true })[0].streams, []);
});

test("automatic quality guard distinguishes explicit cinema and SD releases from title words and file extensions", () => {
  for (const name of ["HDcam 1080p", "480p", "576i", "SD", "SDTV", "360p", "PAL 720x576", "Title 2020 CAM", "Film.2023.TS.1080p", "1080p HD-CAMRip",
    "Film 1080p TS", "TELESYNC", "Film 540p BluRay", "HDTS", "CAMRip", "1080p 480p"]) {
    assert.equal(ranking.automaticQualityAllowed(titled(name)), false, name);
  }
  for (const name of ["Filmed by Cam 2022 1080p", "SD Card 2024 720p", "Camera", "Title 1080p SDR", "4K", "Film 480 MB",
    "Film.1080p.ts", "1080p {HDcam}", "Untitled", "1440p", "TS Eliot 2024 1080p", "Cam Newton", "SD Card", "1080p no CAM", "This is not SD", "5760p", "Scrub"]) {
    assert.equal(ranking.automaticQualityAllowed(titled(name)), true, name);
  }
});

test("file size digits and units cannot be borrowed from different fields", () => {
  const kept = { name: "Film", description: "1.5 GB" };
  const group = { streams: [{ name: "2025", title: "GB Film" }, { title: "1080", description: "MB file" },
    { description: "720", behaviorHints: { filename: "GB.mkv" } }, kept] };
  assert.deepEqual(applyStreamFilters([group], FILTERS_OFF, { hideUnknownSize: true })[0].streams, [kept]);
});

test("an explicit audio field and a subtitle field report only the audio language", () => {
  const label = titled("Audio: English · Subs: French");
  const other = titled("Audio: German · Subtitles: English");
  const labelLast = titled("Subtitles: Hindi | Audio: English");
  const group = { streams: [label, other, labelLast, titled("Subtitles: English"), titled("1080p English subtitles"),
    titled("Subs: English · French"), titled("Subtitles: English | French · Spanish")] };
  const local = { hideUnknownAudio: true };
  assert.deepEqual(applyStreamFilters([group], FILTERS_OFF, local)[0].streams, [label, other, labelLast]);
  assert.deepEqual(applyStreamFilters([group], { ...FILTERS_OFF, preferredAudioOnly: true }, local)[0].streams, [label, labelLast]);
});

test("a grouped file size is compared in full against the cap, never its last three digits", () => {
  const grouped = ["1 234 MB", "1\u202f234 MB", "1\u00a0234 MiB", "Film 1080p 1\u2009234.5 MiB"].map(titled);
  const small = titled("Film 700 MB");
  const group = { streams: [...grouped, small] };
  const strict = { hideUnknownSize: true };
  assert.deepEqual(applyStreamFilters([group], { ...FILTERS_OFF, maxFileSizeGB: 1 }, strict)[0].streams, [small]);
  assert.deepEqual(applyStreamFilters([group], { ...FILTERS_OFF, maxFileSizeGB: 2 }, strict)[0].streams, group.streams);
  assert.deepEqual(applyStreamFilters([group], { ...FILTERS_OFF, maxFileSizeGB: 1 })[0].streams, group.streams,
    "the original GB filter is unchanged when the opt-in is off");
});

test("a stated audio label survives its following resolution without adopting the subtitle language", () => {
  const english = titled("Audio: English 1080p · Subs: French");
  const french = titled("Audio: French 1080p · Subs: English");
  const group = { streams: [english, french] };
  const local = { hideUnknownAudio: true };
  assert.deepEqual(applyStreamFilters([group], FILTERS_OFF, local)[0].streams, group.streams);
  assert.deepEqual(applyStreamFilters([group], { ...FILTERS_OFF, preferredAudioOnly: true }, local)[0].streams, [english]);
});

test("Chinese subtitles and written script labels cannot satisfy a stated audio requirement", () => {
  const speech = titled("Audio: Mandarin · 中字");
  const group = { streams: [speech, ...["1080p 中字", "1080p 中文字幕", "1080p 简体", "1080p 繁體"].map(titled)] };
  assert.deepEqual(applyStreamFilters([group], FILTERS_OFF, { hideUnknownAudio: true })[0].streams, [speech]);
  assert.deepEqual(applyStreamFilters([group], FILTERS_OFF)[0].streams, group.streams);
});
