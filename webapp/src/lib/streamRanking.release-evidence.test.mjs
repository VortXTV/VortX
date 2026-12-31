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

test("a WEB tag can precede a file size and HDRip alone does not add HDR", () => {
  for (const text of ["1080p WEB 1.8 GiB", "Film.1080p.WEB 760MB", "720p WEB · 2 GB"]) {
    assert.equal(sourceOf(ranking.flavorTags(stream("a", { text }))), "WEB", text);
  }
  for (const text of ["The.Web.2026.1080p", "1080p Web of Lies", "1080p The Web 1.8 GiB", "1080p WEB 2 GB/s", "1080p GB Web"]) {
    assert.equal(sourceOf(ranking.flavorTags(stream("a", { text }))), "", text);
  }
  assert.ok(!ranking.flavorTags(stream("a", { text: "Film.1080p.HDRip" })).includes("HDR"));
  assert.ok(ranking.flavorTags(stream("a", { text: "Film.1080p.HDRip.HDR10" })).includes("HDR10"));
});

test("file names keep the same WEB evidence for Watch, ranking, badges and variants", () => {
  for (const [filename, height] of [["Film.1080p.WEB.mkv", "1080p"], ["720p.WEB.AAC-ÉCLAT\n1.9 GB", "720p"],
    ["Film.1080p.WEB.mkv\n💾 1.9 GB", "1080p"], ["1080p 760MB WEB.mkv", "1080p"],
    ["1080p 760 MB WEB.mkv", "1080p"], ["1080p.WEB.DDP5.1.H.264-NIMBUS.mkv", "1080p"],
    ["720p.WEB.AAC2.0.x264-GROUP.mkv", "720p"], ["1080p.WEB.H.264", "1080p"]]) {
    const row = { url: "https://media.invalid/watch", behaviorHints: { filename } };
    assert.equal(sourceOf(ranking.flavorTags(row)), "WEB", filename);
    assert.equal(ranking.watchLabel(row), height + " · WEB", filename);
    const options = ranking.variantOptions(ranking.rankedGroups(group([row])), height);
    assert.ok(options[0].label.startsWith("WEB"), filename);
    assert.equal(ranking.score(row), ranking.score({ ...row, behaviorHints: { filename: filename.replace(".mkv", "") } }), filename);
  }
});

test("container removal cannot change the grade of a standalone WEB label", () => {
  for (const text of ["WEB.mkv", "720 MB WEB.mkv"]) {
    const row = stream("a", { text });
    assert.equal(sourceOf(ranking.flavorTags(row)), "WEB", text);
    assert.match(ranking.watchLabel(row), / · WEB$/, text);
    assert.equal(ranking.score(row), ranking.score(stream("a", { text: text.replace(".mkv", "") })), text);
  }
});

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

test("the auto quality guard recognises counts with or without the emoji variation selector", () => {
  for (const number of [480, 540, 576]) for (const icon of ["👤", "👤\uFE0F"]) {
    const row = stream("a", { text: "1080p " + icon + ": " + number });
    assert.equal(ranking.resolutionOf(row), 1080);
    assert.equal(ranking.automaticQualityAllowed(row), true, row.name);
    assert.equal(ranking.automaticQualityAllowed({ title: icon + ":\n" + number, name: "1080p" }), true);
    assert.equal(ranking.automaticQualityAllowed({ title: icon, name: String(number) }), false);
  }
});

test("an unsupported dimension cannot donate its width as a release height", () => {
  for (const name of ["720 × 404", "720x404", "720 x404", "720 x 404", "576 X 320", "1080× 404"]) {
    assert.equal(ranking.resolutionOf({ name }), null, name);
    assert.equal(ranking.qualityLabel({ name }), "Other", name);
  }
  assert.equal(ranking.resolutionOf({ name: "1080 x264" }), 1080);
  assert.equal(ranking.resolutionOf({ name: "720 x265" }), 720);
});

test("a warning inside a formatter still withdraws the cache bonus and inferred debrid type", () => {
  const ready = stream("b", { text: "1080p English" });
  for (const warning of ["uncached", "⏳", "⬇", "not ready", "not cached", "cache miss", "cached false",
    "❌", "download", "pending", "[RD U]"]) {
    const row = stream("a", { text: "2160p English {" + warning + "}" });
    assert.equal(ranking.linkAvailability(row), null, warning);
    assert.equal(ranking.continuityFacts(row), null, warning);
    assert.equal(ranking.score(row), 4000, warning);
    assert.equal(ranking.sourceTypeOf(row), "direct", warning);
    assert.equal(ranking.flavorTags(row).includes("Cached"), false, warning);
    assert.equal(ranking.rowFacts(row).showsCached, false, warning);
    for (const pair of [[row, ready], [ready, row]]) {
      const ranked = ranking.rankedGroups(group(pair));
      assert.deepEqual(ranked[0].streams, [ready, row], warning);
      assert.equal(ranking.best(ranked), ready, warning);
      assert.equal(ranking.pickPreferred(ranked, 2160), ready, warning);
    }
  }
  const debrid = stream("a", { text: "[RD+] 2160p English {uncached}" });
  assert.equal(ranking.sourceTypeOf(debrid), "debrid", "a declared service keeps its installation identity");
  assert.equal(ranking.score(debrid), 4000);
  assert.equal(ranking.best(ranking.rankedGroups(group([debrid, ready]))), ready);
  const torrent = { name: "2160p {⚡ cached [RD+]}", infoHash: "a".repeat(40) };
  assert.equal(ranking.sourceTypeOf(torrent), "torrent");
  assert.equal(ranking.flavorTags(torrent).includes("Cached"), false);
  assert.equal(ranking.score(torrent), 4000);
});

test("parts of words cannot add HDR or Atmos to a release", () => {
  const row = stream("a", { text: "Atmosphere.HDrifter.2026.1080p" });
  assert.equal(ranking.score(row), ranking.score(stream("b", { text: "1080p" })));
  assert.equal(ranking.watchLabel(row), "1080p");
  assert.deepEqual(ranking.rowFacts(row).pills, []);
  assert.deepEqual(ranking.applyStreamFilters(group([row]), { ...settings, hdrOnly: true })[0].streams, []);
  assert.equal(ranking.variantOptions(ranking.rankedGroups(group([row])), "1080p")[0].label, "Standard");
  const tagged = stream("a", { text: "Atmosphere.1080p.HDR10+.TrueHD.Atmos" });
  assert.deepEqual(ranking.rowFacts(tagged).pills, ["HDR10+", "ATMOS"]);
  assert.equal(ranking.score(tagged) - ranking.score(row), 150);
});

test("a negated format is local to that occurrence and cannot qualify as HDR", () => {
  const plain = stream("b", { text: "Film.1080p.SDR" });
  for (const label of ["No.DV", "not DV", "without_Dolby_Vision", "non-DOVI", "no HDR10+", "no Atmos"]) {
    const row = stream("a", { text: plain.name + "." + label });
    assert.equal(ranking.score(row), ranking.score(plain), label);
    assert.equal(ranking.watchLabel(row), "1080p", label);
    assert.deepEqual(ranking.rowFacts(row).pills, [], label);
    assert.deepEqual(ranking.applyStreamFilters(group([row]), { ...settings, hdrOnly: true })[0].streams, [], label);
  }
  for (const label of ["No.DV.WEB-DL.DV", "without HDR10 · DV", "No.DV.HDR10"]) {
    const row = stream("a", { text: plain.name + "." + label });
    assert.deepEqual(ranking.applyStreamFilters(group([row]), { ...settings, hdrOnly: true })[0].streams, [row], label);
    assert.equal(ranking.watchLabel(row).split(" · ")[1], label.endsWith("HDR10") ? "HDR" : "DV", label);
  }
});

test("browser scores do not read a transfer rate or the tail of a grouped size as a tiny file", () => {
  const row = label => stream("a", { text: "1920x1080 WEB-DL " + label });
  const peer = stream("b", { text: "720p WEB-DL" });
  for (const label of ["5 Mbps", "5 MB/s", "5 MiB/s", "1 Gbps", "1 GB / s", "5 MBps"]) {
    assert.equal(ranking.score(row(label)), ranking.score(row("")), label);
    assert.equal(ranking.sizeForSort(row(label)), 0, label);
    assert.equal(ranking.rowFacts(row(label)).facts.some(x => /[GM]B$/.test(x)), false, label);
  }
  for (const label of ["1\u202f500 MB", "1\u00a0500 MiB", "1 500 MB", "1500 MiB"]) {
    const sized = stream("a", { text: "1920x1080 " + label });
    assert.equal(ranking.sizeForSort(sized), 1500 / 1024, label);
    assert.ok(ranking.score(sized) > 0, label);
    assert.deepEqual(ranking.applyStreamFilters(group([sized]), settings, { hideUnknownSize: true })[0].streams, [sized]);
    for (const pair of [[peer, sized], [sized, peer]]) assert.equal(ranking.best(ranking.rankedGroups(group(pair))), sized);
  }
  for (const label of ["500 MiB", "5 Mbps 500 MB", "0.25 GiB", "599 MB"]) {
    assert.ok(ranking.score(row(label)) < 0, label);
  }
  assert.ok(ranking.score(row("600 MiB")) > 0);
  assert.ok(ranking.score(stream("a", { text: "1920x1080 500 MB" })) < 0);
  assert.ok(ranking.score(stream("a", { text: "3840x2160 1\u202f500 MB" })) < 0);
});

test("a numeric codec next to a file size cannot bypass the GB cap", () => {
  for (const codec of ["x265_", "x265.", "x264.", "H.264_", "H265.", "AV1."]) {
    const row = { name: "Example.1080p.WEB-DL." + codec + "25GB.mkv" };
    const cap = { ...settings, maxFileSizeGB: 5 };
    assert.deepEqual(ranking.applyStreamFilters(group([row]), cap)[0].streams, [], row.name);
    assert.equal(ranking.sizeForSort(row), 25, row.name);
    assert.deepEqual(ranking.applyStreamFilters(group([row]), { ...cap, maxFileSizeGB: 25 },
      { hideUnknownSize: true })[0].streams, [row], row.name);
    const tiny = { name: "Example.2160p." + codec + "500MB.mkv" };
    assert.equal(ranking.qualityLabel(tiny), "Other", tiny.name);
    assert.ok(ranking.score(tiny) < 0, tiny.name);
  }
});

test("a spaced dimension cannot become the leading digits of a grouped file size", () => {
  for (const dimension of ["1280 x 720", "1280 × 720", "1280x720", "720 × 576", "1920 × 1080"]) {
    const row = { name: dimension + " 500 MB" };
    assert.equal(ranking.sizeForSort(row), 500 / 1024, row.name);
    assert.ok(ranking.rowFacts(row).facts.includes("500 MB"), row.name);
    assert.equal(ranking.sizeForSort({ name: dimension + " 1\u202f500 MiB" }), 1500 / 1024);
  }
});

test("a year or channel label can precede a size without relaxing numeric boundaries", () => {
  for (const prefix of ["Film 2024", "1080p WEB-DL 5.1", "720p 7.1", "Film 1999"]) {
    const row = { name: prefix + " 25 GB" };
    assert.equal(ranking.sizeForSort(row), 25, row.name);
    assert.deepEqual(ranking.applyStreamFilters(group([row]), { ...settings, maxFileSizeGB: 5 })[0].streams, []);
  }
  for (const name of ["12 34 500 MB", "1,500 MB", "1_500 MB", "1'500 MB", "1.5.500 MB", "-500 MB"]) {
    assert.equal(ranking.sizeForSort({ name }), 0, name);
  }
  assert.equal(ranking.sizeForSort({ name: "5.1 GB" }), 5.1);
  assert.equal(ranking.sizeForSort({ name: "2024.25 MB" }), 2024.25 / 1024);
  assert.equal(ranking.sizeForSort({ name: "5 MB | ".repeat(2000) + "25 GB" }), 25);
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

test("only fixed provider code slots beside an independently identified file can hide random episode fragments", () => {
  const episode = {id:"tt7:2:1",season:2,episode:1};
  const filename = "Harbour.S02E01.1080p.WEB-DL.H.264-Crew.mp4";
  const make = directory => ({name:"[RD+] 1080p",url:"https://media.invalid/" + directory + "/" + filename,
    behaviorHints:{filename,bingeGroup:"provider",videoSize:2_000_000_000}});
  const token = (length,word) => "zQ4r" + word + "q8Ta3Bx6m7x9C2bY".repeat(8).slice(0,length-4-word.length);
  const key = token(43,"a");
  for (const fragment of ["-e4-","_S4_","_3x07_"]) {
    const second = token(43,fragment);
    for (const folder of ["api/v1/debrid/playback/" + second + "/-/" + key + "/" + token(22,"a"),
      "api/v1/debrid/playback/" + key + "/-/" + second + "/" + token(22,fragment),
      token(13,fragment),"dl/" + token(16,fragment),"download/" + token(22,fragment),token(32,fragment),token(120,fragment)]) {
      const row = make(folder);
      assert.equal(ranking.matchesResumeFile(row,episode),true,folder);
      assert.equal(ranking.matchesDirectFile(row,episode,"renewal"),true,folder);
      // A download action is not a signed progressive file route.
      assert.equal(ranking.matchesResumeFile({...row,url:row.url + "?sig=synthetic"},episode),!folder.startsWith("download/"),folder);
      assert.equal(ranking.matchesResumeFile(row,{...episode,episode:2}),false);
      assert.equal(ranking.matchesResumeFile({...row,title:"Harbour S02E04"},episode),false);
      assert.equal(ranking.matchesResumeFile({...row,url:row.url + "?season=2&episode=4"},episode),false);
    }
  }
  for (const folder of ["Harbour-E4-01","Harbour-S04-Crew","other/" + token(16,"-E4-"),token(32,"_S02E07_"),
    token(32,"_S04-E01_"),token(32,"-Sample-"),"E04-" + token(28,"a"),token(28,"a") + "_E04","api/v1/debrid/playback/" + key + "/-/S03E01/" + token(22,"a")]) {
    assert.equal(ranking.matchesResumeFile(make(folder),episode),false,folder);
  }
  const row = make(token(16,"_3x07_"));
  assert.equal(ranking.matchesResumeFile({...row,url:row.url.replace(filename,"another.mp4")},episode),false);
  assert.equal(ranking.matchesResumeFile({...row,behaviorHints:{...row.behaviorHints,filename:undefined}},episode),false);
});

test("a collection describes a separately printed numbered or dated member, never a different file", async () => {
  const {directPath} = await import("./sourceShortlist.ts");
  const video = {id:"tt7:2:1",season:2,episode:1};
  const listing = (heading, file) => ({name:"[RD+] 1080p",url:"https://media.invalid/" + file,
    description:heading + "\n📄 " + file + "\nAudio: French",behaviorHints:{filename:file,bingeGroup:"edition"}});
  for (const [episode, headings] of [[video,["S01 S02 S03","S02E01-E08 1080p","S02E01-08","S02 Disc 1","1 of 8"]],
    [null,["Trilogy Pack","Complete Trilogy","Complete Collection 1080p","Collection + Extras"]]]) {
    const file = "Harbour." + (episode ? "S02E01" : "2022") + ".1080p.WEB-DL.H.264-Crew.mp4";
    for (const heading of headings) {
      const row = listing(heading,file);
      const original = structuredClone(row);
      const cleaned = ranking.withoutCollectionHeadings(row,episode);
      assert.equal(cleaned.description,"📄 " + file + "\nAudio: French",heading);
      assert.equal(ranking.matchesDirectFile(row,episode,"renewal"),true,heading);
      assert.ok(directPath(row,episode),heading);
      assert.deepEqual(row,original);
      assert.equal(cleaned.behaviorHints,row.behaviorHints);
      for (const bad of [{...row,description:heading},{...row,description:file + "\n" + heading},
        {...row,description:heading + "\nOther." + file},{...row,url:row.url.replace(file,"Different.mp4")},
        {...row,url:row.url + "?season=3&episode=4"},{...row,description:heading + " English\n" + file},
        {...row,description:"Harbour UK " + heading + "\n" + file}]) {
        assert.equal(ranking.withoutCollectionHeadings(bad,episode),bad);
      }
      for (const bad of ["Sample","Bonus","Trailer","S02E03"]) {
        assert.equal(ranking.matchesDirectFile({...row,title:bad},episode,"renewal"),false,bad);
      }
    }
    for (const heading of episode ? ["S01 S03","S02E02-E08","S03E01-08","S02E08-E01","S02E01-E08 720p",
      "S02E01-E08-E09","S03 Disc 1","2 of 8","Disc 2","Trilogy Pack"] :
      ["Complete Collection 720p","Trilogy Pack + Bonus","Trilogy Pack + Featurette","1 of 8","S02E01-E08"]) {
      const row = listing(heading,file);
      assert.equal(ranking.withoutCollectionHeadings(row,episode),row,heading);
      assert.ok(!directPath(row,episode) || !ranking.matchesDirectFile(row,episode,"renewal"),heading);
    }
  }
});

test("movie playback codes cannot override complete coordinates or a real title", () => {
  const filename = "River.2024.1080p.WEB-DL.H.264-Crew.mp4";
  const token = word => "zQ4r" + word + "q8Ta3Bx6m7x9C2bY".repeat(4).slice(0,39-word.length);
  const make = word => ({name:"[RD+] 1080p",url:"https://media.invalid/api/v1/debrid/playback/" +
    token(word) + "/-/" + token("B") + "/" + token("C").slice(0,22) + "/" + filename,
    behaviorHints:{filename,bingeGroup:"provider",videoSize:2_000_000_000}});
  for (const fragment of ["_E4_","-S3-","_3x07_"]) {
    const row = make(fragment);
    assert.equal(ranking.matchesResumeFile(row,null),true,fragment);
    assert.equal(ranking.matchesResumeFile({...row,title:"S01E02"},null),false);
    assert.equal(ranking.matchesResumeFile({...row,behaviorHints:{filename}},null),false);
    assert.equal(ranking.matchesResumeFile({...row,url:row.url.replace(filename,"other.mp4")},null),false);
  }
  assert.equal(ranking.matchesResumeFile(make("_S02E03_"),null),false);
});
