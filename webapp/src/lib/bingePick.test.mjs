import { test } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { existsSync } from "node:fs";
import { fileURLToPath } from "node:url";

// The next episode's automatic pick on the web: it follows the source being watched (its add-on, then its
// release), never trades an instant source for a P2P torrent, and never drops below the picture watched. Plus the
// moments the next episode is prepared, and how long a prepared one stays usable.
registerHooks({ resolve(specifier, context, next) {
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
    const url = new URL(specifier + ".ts", context.parentURL);
    if (existsSync(fileURLToPath(url))) return { url: url.href, shortCircuit: true };
  }
  return next(specifier, context);
} });

const { admittedGroups, bingePick, coldPick, coldSource, episodeSource, preloadEpisodeFile, reanchor, sourceAnchor } = await import("./bingePick.ts");
const { pickPreferred, applyStreamFilters } = await import("./streamRanking.ts");
const { EMPTY_RELEASES } = await import("./usenetReleaseMemory.ts");
const timing = await import("./nextEpisodeTiming.ts");

const row = (name, extra = {}) => ({
  url: `https://media.invalid/${encodeURIComponent(name)}`, name, description: "English",
  behaviorHints: { bingeGroup: "edition" }, ...extra,
});
const group = (base, ...streams) => ({ base, addon: "Same name", streams });
const proof = (stream, preference = "en") =>
  sourceAnchor([{ transportUrl: "a", addonName: "Same name", streams: [stream] }], stream, preference);
const watched = (width = 1920, height = 1080) => reanchor(proof(row("1080p")), width, height);
const pick = (groups, w = watched(), maxRes = 0, releases = EMPTY_RELEASES) =>
  bingePick(groups, w, maxRes, undefined, releases, "")?.name;

const opaqueCode = "vT9wY5TqB1NE7-a3sKf2YmL9";
const codeFile = n => "Harbour.S02E0" + n + ".1080p.BluRay.REMUX.AVC-Group.mkv";
function serviceFile(n, address) {
  const filename = codeFile(n);
  return { name: "1080p", url: "https://media.invalid" + address.replace("$file", filename),
    behaviorHints: { filename, bingeGroup: "aggregate.invalid|1080p|BluRay REMUX|English" } };
}
function serviceSelector(first) {
  const watched = episodeSource([{ transportUrl: "a", addonName: "Installed", streams: [first] }], first, "en",
    { season: 2, episode: 2, id: "tt7:2:2" }, nextServiceEpisode, { width: 1920, height: 1080, language: "en" }, null);
  assert.ok(watched);
  return candidate => watched.member(candidate, nextServiceEpisode);
}
const nextServiceEpisode = { season: 2, episode: 3, id: "tt7:2:3" };
for (const address of ["/api/v1/engine/stream/$code", "/api/v1/proxy/e.z0Ww4kQj17D.$code/$file",
  "/api/v1/debrid/playback/key/-/data/$code/$file", "/dl/$code/$file", "/dl/$code.mkv"]) {
  test("compressed route data is neither a chapter nor permission for another file (" + address + ")", () => {
    const link = (n, code) => serviceFile(n, address.replace("$code", code));
    const accepts = serviceSelector(link(2, opaqueCode + "2"));
    for (const code of [opaqueCode + "3", opaqueCode.replace("E7", "2x"), opaqueCode.replace("E7", "04"), opaqueCode.replace("E7", "-576"),
      "ABcdEaNNdPQrTCXvXTnTRy", "e5b2c3d4e5f60718293a4b5c6d7e8f9012345678", opaqueCode.repeat(38)]) {
      const next = link(3, code);
      assert.ok(accepts(next), code.length + " characters");
      assert.equal(preloadEpisodeFile(next, []), false);
      assert.equal(accepts(link(4, code)), undefined);
    }
    for (const code of ["E04", "Season-4", "Episode-4", "2x04", "Harbour.E04.A.Story.About.A.New.Friend",
      opaqueCode.replace("E7", "S02E04"), opaqueCode.replace("E7", "-S02.EP04"), opaqueCode.replace("E7", "-2x04")]) {
      assert.equal(accepts(link(3, code)), undefined, code);
    }
    const next = link(3, opaqueCode + "3");
    for (const url of [next.url.replace("media.invalid", "another.invalid"), next.url.replace("https:", "http:"),
      next.url.replace("media.invalid", "media.invalid:9443"), next.url + "?url=https%3A%2F%2Fother.invalid",
      next.url + "?season=2&episode=4", next.url.replace("/api/", "/unrelated/").replace("/dl/", "/unrelated/")]) {
      assert.equal(accepts({ ...next, url }), undefined);
    }
    assert.equal(accepts({ ...next, description: codeFile(4) }), undefined);
  });
}
test("compressed route keeps all episode labels and separators, including ranges and a conflicting second label", () => {
  const link = (n, code) => serviceFile(n, "/dl/" + code + ".mkv");
  const accepts = serviceSelector(link(2, opaqueCode));
  const k = "pZ2GhY6Nca4P82UvX2elUR1YQn";
  for (const middle of ["S02E03-" + k + "-S02E04", "S02E04-" + k + "-S02E03", "S2E4", "Episode-04", "ep4", "2x4",
    "E04", "S02E03-E04", "S02E03-04", "S02E03E04"]) {
    assert.equal(accepts(link(3, k + "-" + middle + "-" + k)), undefined, middle);
  }
  assert.equal(accepts(link(3, k + "S02E04")), undefined);
  for (const middle of ["S02E03", "S2E3", "Episode-03", "2x03", "S02E03-" + k + "_04"]) {
    assert.ok(accepts(link(3, k + "-" + middle + "-" + k)), middle);
  }
});
for (const kind of ["e.", "u.", "", "single"]) {
  test("compressed route only recognizes complete proxy keys (" + kind + ")", () => {
    const path = key => "/api/v1/proxy/" + key + "/$file";
    const key = n => (kind === "single" ? "" : kind + opaqueCode + ".") + opaqueCode.repeat(16) + n;
    const accepts = serviceSelector(serviceFile(2, path(key(2))));
    assert.ok(accepts(serviceFile(3, path(key(3)))));
    for (const invalid of ["e..data", ".xx", "e.abc.def.ghi", "too.long." + "k".repeat(5000), "abc+def", "e.example."]) {
      assert.equal(accepts(serviceFile(3, path(invalid))), undefined, invalid.slice(0, 16));
    }
  });
}
test("compressed route never reads the proxy format marker as a chapter label", () => {
  const path = auth => "/api/v1/proxy/e." + auth + "." + opaqueCode + "/$file";
  const accepts = serviceSelector(serviceFile(2, path(opaqueCode + "2")));
  assert.ok(accepts(serviceFile(3, path("07_" + opaqueCode))));
  assert.equal(accepts(serviceFile(3, path("E07_" + opaqueCode))), undefined);
});
for (const route of ["/dl/" + opaqueCode, "/api/v1/engine/stream/" + opaqueCode,
  "/api/v1/debrid/playback/key/-/data/" + opaqueCode]) {
  test("compressed route with a hidden file requires the filename itself to confirm the edition (" + route.slice(0, route.lastIndexOf("/")) + ")", () => {
    const link = n => serviceFile(n, route + n + (route.includes("/playback/") ? "/unknown" : ""));
    const accepts = serviceSelector(link(2));
    assert.ok(accepts(link(3)));
    for (const omitted of ["1080p.", "BluRay.REMUX.", "-Group"]) {
      const next = link(3);
      next.name += " BluRay REMUX";
      next.behaviorHints.filename = next.behaviorHints.filename.replace(omitted, "");
      assert.equal(accepts(next), undefined, omitted);
    }
  });
}
test("delivery protections pair redirect flags with the same route before a named file can open", () => {
  const file = n => serviceFile(n, "/d/A" + n + "/$file");
  const signed = n => serviceFile(n, "/d/A" + n + "/$file?redirect=true");
  const accepts = serviceSelector(signed(2));
  const next = signed(3);
  assert.ok(accepts(next));
  assert.equal(preloadEpisodeFile(next, []), false);
  assert.equal(serviceSelector(file(2))(next), undefined);
  for (const url of [next.url + "&redirect=true", next.url.replace("media.invalid", "other.invalid"),
    next.url.replace("/d/", "/other/"), next.url.replace("=true", "=false")]) {
    assert.equal(accepts({ ...next, url }), undefined);
  }
});
for (const slot of [0, 1, 2, 3]) {
  test("compressed route preserves readable playback folder " + slot, () => {
    const path = (n, value) => {
      const parts = ["key", "-", "data", opaqueCode + n];
      parts[slot] = value;
      return serviceFile(n, "/api/v1/debrid/playback/" + parts.join("/") + "/$file");
    };
    const accepts = serviceSelector(path(2, opaqueCode + "a"));
    assert.ok(accepts(path(3, opaqueCode + "b")));
    for (const value of ["Episode-4", "E04", "2x04", "S02E04", "Season-4", "S02.EP04"]) {
      assert.equal(accepts(path(3, value)), undefined, value);
    }
  });
}

test("an expired signed link cannot outrank an available matching episode", () => {
  const fresh = row("A 1080p WEB-DL");
  for (const suffix of ["?e=1", "?expires=1&exp=2160000000", "?X-Amz-Date=20190524T000000Z&X-Amz-Expires=30"]) {
    const expired = row("A 2160p WEB-DL", { url: "https://media.invalid/second.mp4" + suffix });
    assert.equal(pick([group("a", expired)]), undefined);
    assert.equal(pick([group("a", expired, fresh)]), fresh.name);
  }
});

test("the watched installation and release are checked before the highest score", () => {
  const groups = [
    group("b", row("B 2160p REMUX")),
    group("a", row("A 2160p BluRay", { behaviorHints: { bingeGroup: "another" } }), row("A 1080p WEB-DL")),
  ];
  assert.equal(pick(groups), "A 1080p WEB-DL");
});

test("the Instant filter retains a title word and explicit provider evidence for the next episode", () => {
  for (const prefix of ["", "⚡ ", "(Instant RD) "]) {
    const extra = prefix ? { infoHash: "a".repeat(40), fileIdx: 0 } : {};
    const anchor = reanchor(proof(row(prefix + "Pilot 1080p", extra)), 1920, 1080);
    const next = row(prefix + "The Waiting Game 1080p", prefix ? { ...extra, fileIdx: 1 } : extra);
    const [allowed] = applyStreamFilters([{ transportUrl: "a", addonName: "Same name", streams: [next] }],
      { hideWords: "", requireWords: "", safetyFilter: "off", instantOnly: true });
    assert.equal(pick([group("a", ...(allowed?.streams ?? []))], anchor), next.name);
  }
});

test("a different release on the same installation is manual only", () => {
  assert.equal(pick([group("a", row("A 2160p", { behaviorHints: { bingeGroup: "another" } }))]), undefined);
});

test("same name and same release on another installation cannot take over", () => {
  assert.equal(pick([group("a", row("A 720p")), group("b", row("B 2160p REMUX"))]), undefined);
});

test("below-floor alternatives do not enter an automatic chain", () => {
  const rows = [group("a", row("A 720p WEB-DL")), group("b", row("B 480p WEB-DL"))];
  assert.equal(pick(rows), undefined);
  assert.deepEqual(admittedGroups(rows, watched(), EMPTY_RELEASES), []);
});

test("an unlabelled source from the watched release still needs a choice", () => {
  assert.equal(pick([group("a", row("A WEB-DL"))]), undefined);
});

test("raw torrents cannot follow an instant source even when the desktop server is available", async t => {
  const location = globalThis.location;
  globalThis.location = { origin: "https://web.vortx.tv" };
  t.after(() => { delete globalThis.__TAURI__; globalThis.location = location; });
  globalThis.__TAURI__ = { core: { invoke: async () => "http://127.0.0.1:11470" } };
  const desktop = await import("./desktop.ts");
  assert.equal(await desktop.primeTorrentServer(), true);
  const raw = row("A 2160p WEB-DL", { url: undefined, infoHash: "a".repeat(40), fileIdx: 0 });
  const groups = [group("a", raw)];
  assert.equal(pickPreferred(groups, 0, undefined, EMPTY_RELEASES, ""), raw, "still available to the viewer");
  assert.equal(pick(groups), undefined);
  assert.equal(proof(raw), null);
});

test("a label is not a measurement and an absent anchor never auto-plays", () => {
  const groups = [group("a", row("A 2160p REMUX"))];
  assert.equal(pick(groups, null), undefined);
  assert.equal(pick(groups, proof(groups[0].streams[0])), undefined);
});

test("the quality cap can be lifted to the measured floor", () => {
  const groups = [group("a", row("A 720p WEB-DL"), row("A 1080p WEB-DL"), row("A 2160p WEB-DL"))];
  assert.equal(pick(groups, watched(), 720), "A 1080p WEB-DL");
  assert.equal(pick(groups, watched(1280, 720), 720), "A 720p WEB-DL");
  assert.equal(pick(groups, watched(3840, 2160), 1080), "A 2160p WEB-DL");
});

test("a dead link never grants permission for a different installation", () => {
  const dead = { isEmpty: false, verdict: s => s.name.includes("dead") ? "dead" : null };
  const groups = [group("a", row("A 1080p WEB-DL dead")), group("b", row("B 1080p WEB-DL"))];
  assert.equal(pick(groups, watched(), 0, dead), undefined);
  assert.equal(pick([groups[0]], watched(), 0, dead), undefined);
});

test("retain the exact cropped height as well as its quality class", () => {
  const seen = watched(1920, 800);
  assert.equal(seen.floor, 1080);
  assert.equal(seen.height, 800);
  assert.equal(watched(1280, 720).height, 720, "a manual pick starts its own floor");
  assert.equal(watched(3840, 2160).height, 2160);
});

test("invalid decoded dimensions never become proof", () => {
  for (const bad of [0, -1, null, NaN, Infinity, 1.5]) {
    assert.equal(watched(bad, 1080), null);
    assert.equal(watched(1920, bad), null);
  }
});

test("missing, malformed and conflicting audio proof requires a manual choice", () => {
  for (const description of ["", "Hindi", "Hindi English", "English subtitles", "English dual audio"]) {
    assert.equal(proof(row("A 1080p", { description })), null);
  }
  assert.equal(proof(row("A 1080p"), "en-GB").language, "en");
  assert.equal(proof(row("A 1080p"), "hi"), null);
});

test("an observed English track can admit a stable direct Usenet member without trusting its missing audio label", () => {
  const from = { id: "from", season: 1, episode: 1 };
  const next = { id: "next", season: 1, episode: 2 };
  const file = (episode, english) => {
    const filename = `Harbour.S01E0${episode}.2160p.WEB-DL.x264-Crew.mp4`;
    return row(`Easynews 2160p${english ? " English" : ""}`, {
      description: "",
      url: `https://easy.invalid/opaque-${episode}?token=${episode}`,
      behaviorHints: {
        filename, bingeGroup: "edition", videoHash: `abcdef012345678${episode}`, videoSize: 4_000_000_000,
      },
    });
  };
  const current = file(1, true), candidate = file(2, false);
  const groups = [group("a", current)];
  const watched = reanchor(sourceAnchor([{ transportUrl: "a", addonName: "Easynews", streams: [current] }], current, "en", from), 3840, 2160);
  const cold = coldSource(groups, current, "en", from, next, watched,
    { width: 3840, height: 2160, current: () => true }, true, "Harbour");
  assert.ok(cold, "stable direct Usenet playback should create a cold handoff");
  assert.equal(cold.accepts(candidate), true, "runtime English proof, not the missing label, admits the exact member");
  for (const change of [{ videoSize: undefined }, { videoSize: "123" }, { videoSize: 0 },
    { videoHash: "0000000000000000" }, { bingeGroup: "another-edition" },
    { filename: "Harbour.S01E03.2160p.WEB-DL.x264-Crew.mp4" }]) {
    assert.equal(cold.accepts({ ...candidate, behaviorHints: { ...candidate.behaviorHints, ...change } }), false);
  }
});

const directNews = (episode, ext) => {
  const filename = `Harbour.S01E0${episode}.2160p.WEB-DL.x264-Crew.${ext}`;
  return row("Easynews 2160p", {
    description: "",
    url: `https://media.invalid/files/${filename}`,
    behaviorHints: { filename, bingeGroup: "edition", videoSize: 4_000_000_000 },
  });
};

test("a unique HTTPS Usenet file can use its exact episode filename without a video hash", () => {
  const from = { id: "from", season: 1, episode: 1 }, next = { id: "next", season: 1, episode: 2 };
  for (const ext of ["mp4", "webm"]) {
    const current = directNews(1, ext), candidate = directNews(2, ext);
    const publication = (...streams) => [{ transportUrl: "a", addonName: "Easynews", streams }];
    const cold = (observed, ...extra) => coldSource(publication(current, ...extra), current, "en", from, next, null,
      observed && { width: 3840, height: 2160 }, true, "Harbour");
    const proof = cold(true);
    assert.ok(proof?.accepts(candidate), ext);
    assert.equal(cold(false), null);
    const noTeam = JSON.parse(JSON.stringify(current).replaceAll(".x264-Crew.", "."));
    assert.equal(coldSource(publication(noTeam), noTeam, "en", from, next, null,
      { width: 3840, height: 2160 }, true, "Harbour"), null);
    assert.equal(cold(true, { ...current, url: current.url + "?signature=2" }), null);
    const pick = (...items) => coldPick(publication(...items), [group("a", candidate)], proof, 0, undefined, EMPTY_RELEASES, "");
    assert.equal(pick(candidate), candidate);
    assert.equal(pick(candidate, { ...candidate, url: candidate.url + "?file=other" }), undefined);
    assert.equal(pick(candidate, { ...candidate, url: candidate.url.replace("/files/", "/mirror/") }), undefined);
    for (const url of [
      candidate.url.replace("media.invalid", "other.invalid"), candidate.url.replace("Crew", "Else"),
      candidate.url.replace("/files/", "/proxy/"), candidate.url.replace("https:", "http:"),
      candidate.url + "?file=other", candidate.url + "#segment", "https://media.invalid/stream",
    ]) assert.equal(proof.accepts({ ...candidate, url }), false, url);
    for (const hint of [{ videoSize: 0 }, { videoHash: "invalid" }, { bingeGroup: "different" }]) {
      assert.equal(proof.accepts({ ...candidate, behaviorHints: { ...candidate.behaviorHints, ...hint } }), false);
    }
    assert.equal(proof.accepts(directNews(3, ext)), false);
    assert.equal(proof.accepts(directNews(2, "mkv")), false);
    const alternative = JSON.parse(JSON.stringify(candidate).replaceAll("S01E02.", "S01E02.Other."));
    assert.equal(proof.accepts(alternative), true);
    assert.equal(coldPick(publication(candidate, alternative), [group("a", candidate, alternative)], proof,
      0, undefined, EMPTY_RELEASES, ""), candidate, "another independently admitted file does not cancel this one");
  }
});

test("a standalone track before the pack needs the exact episode file, even with a second matching add-on name", () => {
  const episode = { id: "next", season: 1, episode: 2 };
  const member = "Harbour.S01E02.2160p.WEB-DL.mkv";
  const pack = "Harbour.S01E01-E10";
  const candidate = row("A 2160p WEB-DL", {
    description: ["Audio: ENG", pack, member].join("\n"),
    behaviorHints: { filename: member, bingeGroup: "edition" },
  });
  const select = (v, target = episode) => bingePick([group("b", row("B 2160p BluRay")), group("a", v)],
    watched(3840, 2160), 0, undefined, EMPTY_RELEASES, "", target);
  assert.equal(select(candidate), candidate);
  for (const label of ["Audio: English", "Audio: 🇬🇧", "Audio: [ENG]", "Audio: en"]) {
    const good = { ...candidate, description: [pack, label, member].join("\n") };
    assert.equal(select(good), good, label);
  }
  assert.equal(select(candidate, null), undefined);
  assert.equal(select(candidate, { season: 1, episode: 3 }), undefined);
  assert.equal(select(candidate, { season: 2, episode: 2 }), undefined);
  assert.equal(select({ ...candidate, behaviorHints: { bingeGroup: "edition" } }), undefined);
  assert.equal(select({ ...candidate, url: "https://media.invalid/Harbour.S01E03.mkv" }), undefined);
  for (const title of ["Harbour S01E03", "Harbour 1x03", "🎧 Audio: Japanese", "Audio - Japanese / ENG",
    "Audio: UND", "Audio: ENG / JPN", "Audio: AAC 5.1 / JPN", "Subtitles: Japanese", "Trailer"]) {
    assert.equal(select({ ...candidate, title }), undefined, title);
  }
  for (const bad of ["Audio: Japanese / ENG", "Audio: ENG / UND", "Audio: ENG Commentary", "Audio: JPN", "ENG",
    "Subtitles: English", "Audio: en-US / ENG", "Audio: ENG\nAudio: Japanese"]) {
    assert.equal(select({ ...candidate, description: [bad, pack, member].join("\n") }), undefined, bad);
  }
  for (const bad of ["Harbour.S01E03-E10", "Other.S01E01-E10", "Harbour.S02E01-E10", "Harbour.S01E03",
    "Harbour.S01E01-E10\nHarbour.S01E03", "Harbour.S01E03-E01"]) {
    assert.equal(select({ ...candidate, description: ["Audio: ENG", bad, member].join("\n") }), undefined, bad);
  }
  for (const file of ["Harbour.S01E02-E03.mkv", "Harbour.S01E02.Sample.mkv", "Harbour.S01E02E03.mkv",
    "Other.S01E02.2160p.WEB-DL.mkv", "Harbour.S01E02.JPN.2160p.WEB-DL.mkv"]) {
    assert.equal(select({ ...candidate, behaviorHints: { ...candidate.behaviorHints, filename: file },
      description: ["Audio: ENG", pack, file].join("\n") }), undefined, file);
  }
});

test("common codec and bitrate fields preserve a separately proven episode language", () => {
  for (const description of ["Audio: AAC 2.0 128 kbps", "Audio: EAC3 5.1", "English Audio 5.1", "Audio: DTS-HD MA 7.1"]) {
    const stream = row("A 2160p English WEB-DL", { description });
    assert.equal(bingePick([group("a", stream)], watched(), 0, undefined, EMPTY_RELEASES, "",
      { season: 1, episode: 2 }), stream, description);
  }
});

test("neither a labelled track nor a technical language badge can override contrary episode evidence", () => {
  const file = "Harbour.S01E02.2160p.WEB-DL.mkv";
  for (const [member, title, url, description] of [
    [file.replace("E02", "E02_E03")],
    [file.replace("E02", "E02.E03")],
    [file.replace("E02", "E02 - 03")],
    [file.replace("E02", "E03")],
    [file.replace("E02", "E03"), "", undefined, "English"],
    [file, "Language: Tamil"],
    [file, "Language: Japanese", undefined, file],
    [file, "Languages: ENG / JPN", undefined, file],
    [file, "Language: UND"],
    [file, "Audio: AAC 2.0 128 kbps / JPN"],
    [file, "", "https://media.invalid/Harbour.S01.E03.2160p.mkv"],
    [file, "", "https://media.invalid/S01E03/" + file],
    [file, "", "https://media.invalid/Harbour.Episode.03.2160p.mkv"],
  ]) {
    for (const name of ["A 2160p WEB-DL", "A 2160p English WEB-DL"]) {
      const stream = row(name, { title, url: url ?? "https://media.invalid/next",
        behaviorHints: { filename: member, bingeGroup: "edition" },
        description: description ?? ["Audio: ENG", "Harbour.S01E01-E10", member].join("\n") });
      assert.equal(bingePick([group("a", stream)], watched(), 0, undefined, EMPTY_RELEASES, "",
        { season: 1, episode: 2 }), undefined, [name, member, title, url].join(" / "));
    }
  }
});

test("blank and non-string release evidence never anchors the next episode", () => {
  for (const bingeGroup of [null, "", "   ", 5, {}]) {
    assert.equal(proof(row("A 1080p", { behaviorHints: { bingeGroup } })), null);
  }
});

test("a copied row and ambiguous installations never inherit source identity", () => {
  const stream = row("A 1080p");
  const entry = { transportUrl: "a", addonName: "Fixture", streams: [stream] };
  assert.equal(sourceAnchor([entry], { ...stream }, "en"), null);
  assert.equal(sourceAnchor([entry, entry], stream, "en"), null);
  assert.equal(sourceAnchor([entry, { ...entry, transportUrl: "b" }], stream, "en"), null);
  assert.equal(pick([group("a", stream), group("a", row("A 2160p"))]), undefined);
});

test("the next episode is prepared at forty percent, or ninety seconds into a stream with no length", () => {
  assert.equal(timing.PREPARE_FRACTION, 0.4);
  assert.equal(timing.preparationDue(39.9, 100), false);
  assert.equal(timing.preparationDue(40, 100), true);
  assert.equal(timing.preparationDue(89, Number.NaN), false);
  for (const duration of [Number.NaN, Infinity, 0]) assert.equal(timing.preparationDue(90, duration), true);
  assert.equal(timing.preparationDue(Number.NaN, 100), false);
  assert.equal(timing.preparationDue(-1, 100), false);
});

test("near the credits there is one more chance: the last hundred seconds, or five minutes into a stream with no length", () => {
  assert.equal(timing.nearCredits(899, 1000), false);
  assert.equal(timing.nearCredits(900, 1000), true);
  assert.equal(timing.nearCredits(299, Infinity), false);
  assert.equal(timing.nearCredits(300, Number.NaN), true);
  assert.equal(timing.nearCredits(Number.NaN, 1000), false);
});

test("a prepared next episode is used for thirty minutes, and never when the clock has gone back", () => {
  const minutes = 60_000;
  assert.equal(timing.preparedFresh(0, 30 * minutes - 1), true);
  assert.equal(timing.preparedFresh(0, 30 * minutes), false);
  assert.equal(timing.preparedFresh(10 * minutes, 5 * minutes), false);
});

test("conflicting height, cache tier or incomplete cached identity cannot be ranked automatically", () => {
  const selected = watched();
  const streams = [
    row("2160p 720p"),
    row("1080p 1280x720"),
    row("1080p_720p"),
    row("1080p + 360p"),
    row("1080p 480i"),
    row("2160p cached"),
    row("2160p cached", { infoHash: "bad", fileIdx: 0 }),
    row("2160p instant", { infoHash: "a".repeat(40) }),
  ];
  assert.equal(pick([group("a", ...streams)], selected), undefined);
  for (const stream of streams.slice(-2)) assert.equal(proof(stream), null);
});

test("negative or ambiguous evidence wins over an apparent cache or audio tag", () => {
  for (const text of ["not cached", "not instant", "not-yet-cached", "uncached ⚡", "cache miss", "noncached", "non-cached", "cached ❌", "cached Tamil Dubbed"]) {
    const candidate = row("1080p English " + text, { infoHash: "a".repeat(40), fileIdx: 0 });
    assert.equal(proof(candidate), null, text);
  }
});

for (const name of ["1080p English subbed", "1080p English hardsubs", "1080p English + HIN",
  "1080p English + JPN", "Hindi Dubbed 1080p English", "1080p English cached [false]", "1080p English cached (false)"]) {
  test("automatic admission rejects ambiguous evidence in " + name, () => {
    const candidate = row(name, { description: "" });
    assert.equal(proof(candidate), null);
    assert.equal(pick([group("a", candidate)]), undefined);
  });
}

test("matching English and ENG declarations remain eligible", () => {
  const candidate = row("1080p English + ENG", { description: "" });
  assert.equal(pick([group("a", candidate)]), candidate.name);
});

test("open video only inside the last six minutes of a playing episode with a known end", () => {
  assert.equal(timing.preloadDue(1139.99, 1500), false);
  assert.equal(timing.preloadDue(1140, 1500), true);
  assert.equal(timing.preloadDue(1200, 1500), true);
  assert.equal(timing.preloadDue(10, 300), true);
  for (const pair of [[0, 300], [1500, 1500], [1501, 1500], [-1, 12], [NaN, 200], [600, Infinity], [901, NaN], [4, 0]])
    assert.equal(timing.preloadDue(...pair), false);
});
