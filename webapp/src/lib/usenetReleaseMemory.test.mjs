import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { existsSync } from "node:fs";
import { fileURLToPath } from "node:url";

// The ranker imports sibling modules without an extension, as the Vite build does.
registerHooks({ resolve(specifier, context, next) {
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
    const url = new URL(specifier + ".ts", context.parentURL);
    if (existsSync(fileURLToPath(url))) return { url: url.href, shortCircuit: true };
  }
  return next(specifier, context);
} });

const memoryModule = await import("./usenetReleaseMemory.ts");
const ranking = await import("./streamRanking.ts");
const { createReleaseMemory, isUsenetDirect, deadFromMediaError, EMPTY_RELEASES } = memoryModule;

const day = 86_400_000;
const start = 1_800_000_000_000;

function fakeStorage() {
  const values = new Map();
  return {
    values,
    getItem: (key) => (values.has(key) ? values.get(key) : null),
    setItem: (key, value) => values.set(key, String(value)),
    removeItem: (key) => values.delete(key),
  };
}

const dead = { url: "https://usenet.example/stream/dead?apikey=SECRET-KEY", name: "Usenet 2160p", title: "Movie 2160p REMUX HDR 40GB" };
const fine = { url: "https://usenet.example/stream/fine?apikey=SECRET-KEY", name: "Usenet 1080p", title: "Movie 1080p WEB-DL 8GB" };
const other = { url: "https://usenet.example/stream/other?apikey=SECRET-KEY", name: "Usenet 720p", title: "Movie 720p WEB-DL 3GB" };
const debrid = { url: "https://debrid.example/d/abc", name: "[RD+] 480p", title: "Movie 480p WEB" };
const groups = [
  { transportUrl: "https://usenet.example", addonName: "Usenet", streams: [dead, fine, other] },
  { transportUrl: "https://debrid.example", addonName: "Debrid", streams: [debrid] },
];

test("only direct links an add-on serves from usenet are remembered", () => {
  assert.equal(isUsenetDirect(dead), true);
  assert.equal(isUsenetDirect({ url: "https://x.example/a", title: "Movie 1080p [NZB]" }), true);
  assert.equal(isUsenetDirect(debrid), false);
  assert.equal(isUsenetDirect({ infoHash: "abc", title: "usenet" }), false);
  assert.equal(isUsenetDirect({ url: "magnet:?xt=usenet", title: "usenet" }), false);
  assert.equal(isUsenetDirect({ url: "https://x.example/a", title: "Nzbgeekish 1080p" }), false);
});

test("dead lasts 30 days, played 14, per profile, and links are never saved", () => {
  const storage = fakeStorage();
  let now = start;
  let scope = "";
  const memory = createReleaseMemory(() => storage, () => scope, () => now);
  memory.recordDead(dead);
  memory.recordPlayed(fine);
  memory.recordDead(debrid);
  assert.equal(memory.snapshot().verdict(dead), "dead");
  assert.equal(memory.snapshot().verdict(fine), "played");
  assert.equal(memory.snapshot().verdict(debrid), null, "a debrid link is not a usenet release");
  for (const value of storage.values.values()) {
    assert.equal(value.includes("SECRET"), false);
    assert.equal(value.includes("usenet.example"), false);
  }

  scope = "kid-profile";
  assert.equal(memory.snapshot().verdict(dead), null, "another profile has its own memory");
  scope = "";

  now = start + 13 * day;
  assert.equal(memory.snapshot().verdict(fine), "played");
  now = start + 15 * day;
  assert.equal(memory.snapshot().verdict(fine), null);
  now = start + 29 * day;
  assert.equal(memory.snapshot().verdict(dead), "dead");
  now = start + 31 * day;
  assert.equal(memory.snapshot().verdict(dead), null);

  now = start;
  memory.recordDead(other);
  memory.recordPlayed(other);
  assert.equal(memory.snapshot().verdict(other), "played", "a release that played is no longer dead");
  memory.forgetAll();
  assert.equal(memory.snapshot().isEmpty, true);
});

test("the newest links are kept when the memory is full", () => {
  const storage = fakeStorage();
  let now = start;
  const memory = createReleaseMemory(() => storage, () => "", () => now);
  const link = (i) => ({ url: `https://usenet.example/stream/${i}`, name: "Usenet" });
  for (let i = 0; i <= memoryModule.RELEASE_CAPACITY; i++) { now = start + i; memory.recordDead(link(i)); }
  const saved = JSON.parse(storage.getItem("vortx.web.usenetReleases.v1"));
  assert.equal(Object.keys(saved).length, memoryModule.RELEASE_CAPACITY);
  assert.equal(memory.snapshot().verdict(link(0)), null, "the oldest link was dropped");
  assert.equal(memory.snapshot().verdict(link(memoryModule.RELEASE_CAPACITY)), "dead");
});

test("a storage outage or garbage value never breaks ranking", () => {
  const broken = createReleaseMemory(() => { throw new Error("denied"); }, () => "", () => start);
  broken.recordDead(dead);
  assert.equal(broken.snapshot().verdict(dead), null);
  const storage = fakeStorage();
  storage.setItem("vortx.web.usenetReleases.v1", "{not json");
  const garbage = createReleaseMemory(() => storage, () => "", () => start);
  assert.equal(garbage.snapshot().verdict(dead), null);
  garbage.recordDead(dead);
  assert.equal(garbage.snapshot().verdict(dead), "dead");
});

test("only a failure the browser could not blame on the format marks a release dead", () => {
  assert.equal(deadFromMediaError(2, false), true, "network failure");
  assert.equal(deadFromMediaError(4, true), true, "a web-ready source the browser could not load");
  assert.equal(deadFromMediaError(4, false), false, "an MKV or HEVC source the browser cannot decode");
  assert.equal(deadFromMediaError(3, true), false, "a decode error happens after the release was found");
  assert.equal(deadFromMediaError(1, true), false, "aborted by the viewer");
});

test("known-dead rows sort last, are labelled, and are never hidden", () => {
  const storage = fakeStorage();
  const memory = createReleaseMemory(() => storage, () => "", () => start);
  memory.recordDead(dead);
  memory.recordPlayed(fine);
  const releases = memory.snapshot();

  const before = ranking.rankedGroups(groups, false, EMPTY_RELEASES);
  assert.equal(before[0].streams[0], dead, "nothing remembered changes nothing");
  assert.equal(ranking.best(before, EMPTY_RELEASES), dead);
  assert.equal(ranking.playbackFallbacks(before, EMPTY_RELEASES)[0], dead);

  const ranked = ranking.rankedGroups(groups, false, releases);
  assert.deepEqual(ranked[0].streams, [fine, other, dead]);
  assert.equal(ranked.reduce((n, g) => n + g.streams.length, 0), 4);
  const addonOrder = ranking.rankedGroups(groups, true, releases);
  assert.deepEqual(addonOrder[0].streams, [fine, other, dead]);

  assert.equal(ranking.best(ranked, releases), fine);
  assert.equal(ranking.pickPreferred(ranked, 2160, releases), fine);
  assert.equal(ranking.playbackFallbacks(ranked, releases).at(-1), dead);
  const onlyDead = ranking.rankedGroups([{ ...groups[0], streams: [dead] }], false, releases);
  assert.equal(ranking.best(onlyDead, releases), dead, "a list of only missing releases still offers one");

  const sameFlavor = { url: "https://usenet.example/stream/lesser", name: "Usenet 2160p", title: "Movie 2160p REMUX HDR 20GB" };
  const tier = ranking.rankedGroups([{ ...groups[0], streams: [dead, sameFlavor] }], false, releases);
  assert.equal(ranking.variantOptions(tier, "4K", EMPTY_RELEASES)[0].stream, dead);
  assert.equal(ranking.variantOptions(tier, "4K", releases)[0].stream, sameFlavor, "the picker offers the live copy");

  assert.equal(ranking.sourceTagList(dead, releases)[0], "Unavailable");
  assert.equal(ranking.sourceTagList(fine, releases)[0], "Played fine");
  assert.deepEqual(ranking.sourceTagList(other, releases), ranking.sourceTagList(other, EMPTY_RELEASES));
});
