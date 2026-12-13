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

const { admittedGroups, bingePick, reanchor } = await import("./bingePick.ts");
const { pickPreferred } = await import("./streamRanking.ts");
const { EMPTY_RELEASES } = await import("./usenetReleaseMemory.ts");
const timing = await import("./nextEpisodeTiming.ts");

const row = (name, extra = {}) => ({ url: `https://media.invalid/${encodeURIComponent(name)}`, name, ...extra });
const release = (name, group) => row(name, { behaviorHints: { bingeGroup: group } });
const torrent = (name) => ({ infoHash: "0000000000000000000000000000000000000001", fileIdx: 0, name });
const group = (base, ...streams) => ({ base, addon: base.toUpperCase(), streams });
const watched = (over = {}) => ({ base: "a", release: null, p2p: false, floor: 1080, ...over });
const pick = (groups, w, maxRes = 0, releases = EMPTY_RELEASES) => bingePick(groups, w, maxRes, undefined, releases, "")?.name;

test("the next episode keeps the watched add-on's release even when another source ranks higher", () => {
  const groups = [
    group("b", row("B 2160p REMUX")),
    group("a", row("A 1080p BluRay"), release("A 1080p WEB-DL", "a|1080|web")),
  ];
  assert.equal(pick(groups, watched({ release: "a|1080|web" })), "A 1080p WEB-DL");
});

test("without the watched release it stays with the watched add-on, at or above the picture watched", () => {
  const groups = [
    group("b", row("B 2160p REMUX")),
    group("a", row("A 720p BluRay"), release("A 1080p WEB-DL", "a|other")),
  ];
  assert.equal(pick(groups, watched({ release: "a|gone" })), "A 1080p WEB-DL");
});

test("when the watched add-on has nothing at the picture watched, another add-on's source that is takes over", () => {
  const groups = [
    group("a", row("A 720p WEB-DL")),
    group("b", row("B 480p WEB-DL"), row("B 2160p WEB-DL")),
  ];
  assert.equal(pick(groups, watched()), "B 2160p WEB-DL");
});

test("a source labelled below the picture watched is never picked, so with only those nothing starts on its own", () => {
  const groups = [group("a", row("A 720p WEB-DL")), group("b", row("B 480p WEB-DL"))];
  assert.equal(pick(groups, watched()), undefined);
  assert.deepEqual(admittedGroups(groups, watched()), [], "every row and every emptied add-on goes");
});

test("an unlabelled source cannot prove its picture, so it is picked only as the watched release itself", () => {
  const groups = [group("a", release("A WEB-DL", "a|r1")), group("b", row("B WEB-DL"))];
  assert.equal(pick(groups, watched({ release: "a|r1" })), "A WEB-DL");
  assert.equal(pick(groups, watched({ release: "a|other" })), undefined);
  assert.equal(pick(groups, watched({ release: "a|other", floor: null })), "A WEB-DL", "with no floor every row qualifies");
});

test("after an instant source the next episode never starts on a P2P torrent; after a torrent it may", async () => {
  // Torrent rows are playable only once the desktop shell's streaming server is known.
  globalThis.__TAURI__ = { core: { invoke: async () => "http://127.0.0.1:11470" } };
  const desktop = await import("./desktop.ts");
  assert.equal(await desktop.primeTorrentServer(), true);
  delete globalThis.__TAURI__;
  const groups = [group("a", torrent("A 2160p WEB-DL")), group("b", row("B 1080p WEB-DL"))];
  assert.equal(pick(groups, watched()), "B 1080p WEB-DL");
  assert.equal(pick(groups, watched({ p2p: true })), "A 2160p WEB-DL");
});

test("with nothing watched yet the pick is the usual one", () => {
  const groups = [group("a", row("A 720p WEB-DL")), group("b", row("B 2160p WEB-DL"), row("B 1080p WEB-DL"))];
  for (const cap of [0, 1080, 480]) {
    assert.equal(bingePick(groups, null, cap, undefined, EMPTY_RELEASES, ""), pickPreferred(groups, cap, undefined, EMPTY_RELEASES, ""));
  }
});

test("a preferred quality cap below the picture watched is lifted to it, and honoured at or above it", () => {
  const groups = [group("a", row("A 720p WEB-DL"), row("A 1080p WEB-DL"), row("A 2160p WEB-DL"))];
  assert.equal(pick(groups, watched(), 720), "A 1080p WEB-DL");
  assert.equal(pick(groups, watched({ floor: 720 }), 720), "A 720p WEB-DL");
  assert.equal(pick(groups, watched({ floor: 4000 }), 1080), "A 2160p WEB-DL", "a 4K floor is 2160 lines");
});

test("a part of the order whose links are all known dead gives way to a live one, but is still better than nothing", () => {
  const dead = { isEmpty: false, verdict: (s) => (s.url?.includes("dead") ? "dead" : null) };
  const groups = [group("a", release("A 1080p WEB-DL dead", "a|r")), group("b", row("B 1080p WEB-DL"))];
  assert.equal(pick(groups, watched({ release: "a|r" }), 0, dead), "B 1080p WEB-DL");
  assert.equal(pick([groups[0]], watched({ release: "a|r" }), 0, dead), "A 1080p WEB-DL dead");
});

test("a viewer's pick anchors its add-on, release and class, with its decoded picture (else its label) as the floor", () => {
  const seen = { base: "a", release: "r", p2p: false, label: 1080, decoded: 720 };
  assert.deepEqual(reanchor(null, seen, true), { base: "a", release: "r", p2p: false, floor: 720 });
  assert.deepEqual(reanchor(null, { ...seen, decoded: null, label: 2160 }, true), { base: "a", release: "r", p2p: false, floor: 2160 });
});

test("another add-on or release can take over automatically without lowering the watched floor", () => {
  const prev = { base: "a", release: "r", p2p: false, floor: 2160 };
  const other = { base: "b", release: null, p2p: false, label: 1080, decoded: 1080 };
  assert.deepEqual(reanchor(prev, other, false), { base: "b", release: null, p2p: false, floor: 2160 });
  assert.equal(reanchor(prev, { ...other, decoded: null }, false).floor, 2160, "an automatic lower label cannot lower it");
  assert.equal(reanchor(prev, { ...other, base: "a", release: "r2", label: 2160 }, false).floor, 2160,
    "the same add-on's new release played a lower picture than it promised");
  assert.equal(reanchor(prev, other, true).floor, 1080, "a viewer's own choice resets the floor");
  assert.equal(reanchor({ ...prev, floor: 1080 }, { ...other, decoded: null, label: null }, false).floor, 1080,
    "an unknown picture keeps the watched floor");
  assert.equal(reanchor(null, { ...other, decoded: null, label: 720 }, false).floor, 720, "a first anchor takes its label");
  assert.equal(reanchor(prev, { ...other, base: "a", release: "r2" }, false).release, "r2", "another release re-anchors too");
});

test("on the anchored source an automatic episode may raise the floor up to its label but never lower it", () => {
  const prev = { base: "a", release: "r", p2p: false, floor: 1080 };
  const same = { base: "a", release: "r", p2p: false, label: 2160, decoded: 2160 };
  assert.equal(reanchor(prev, same, false).floor, 2160);
  assert.equal(reanchor(prev, { ...same, decoded: 720 }, false).floor, 1080);
  assert.equal(reanchor(prev, { ...same, decoded: 720 }, true).floor, 720, "a viewer's own pick sets it outright");
  assert.equal(reanchor(prev, { ...same, decoded: null, label: 720 }, true).floor, 720, "a viewer can pick a lower labelled source");
  assert.equal(reanchor({ ...prev, release: null }, { ...same, release: "r9" }, false).release, "r9",
    "an anchor with no release learns its own add-on's release");
});

test("an automatic pick never turns an instant series into a P2P one; only the viewer's own pick can", () => {
  const prev = { base: "a", release: "r", p2p: false, floor: 1080 };
  const p2p = { base: "a", release: "r", p2p: true, label: 1080, decoded: null };
  assert.equal(reanchor(prev, p2p, false).p2p, false);
  assert.equal(reanchor(prev, { ...p2p, base: "b" }, false).p2p, false);
  assert.equal(reanchor(prev, p2p, true).p2p, true);
});

test("a source with no known add-on keeps the anchor; only the viewer's own pick moves its floor", () => {
  const prev = { base: "a", release: "r", p2p: false, floor: 1080 };
  const loose = { base: null, release: null, p2p: false, label: 720, decoded: 720 };
  assert.deepEqual(reanchor(prev, loose, false), prev);
  assert.deepEqual(reanchor(prev, loose, true), { ...prev, floor: 720 });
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
