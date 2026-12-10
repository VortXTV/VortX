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
