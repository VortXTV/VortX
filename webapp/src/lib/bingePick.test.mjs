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

const { admittedGroups, bingePick, reanchor, sourceAnchor } = await import("./bingePick.ts");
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
