import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { existsSync, readFileSync } from "node:fs";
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
const { createReleaseMemory, isUsenetDirect, countsAgainstLink, EMPTY_RELEASES } = memoryModule;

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

test("only a load failure the browser cannot blame on the network or the format counts against a link", () => {
  assert.equal(countsAgainstLink(4, true, true), true, "a web-ready source the browser could not load while online");
  assert.equal(countsAgainstLink(2, true, true), false, "a network error comes after the link was found usable");
  assert.equal(countsAgainstLink(2, false, true), false);
  assert.equal(countsAgainstLink(4, true, false), false, "an offline browser cannot load anything");
  assert.equal(countsAgainstLink(4, false, true), false, "an MKV or HEVC source the browser cannot decode");
  assert.equal(countsAgainstLink(3, true, true), false, "a decode error happens after the release was found");
  assert.equal(countsAgainstLink(1, true, true), false, "aborted by the viewer");
  assert.equal(countsAgainstLink(0, true, true), false, "an unknown error proves nothing");
});

test("a link is unavailable only after a second failure, and a play starts the count again", () => {
  const storage = fakeStorage();
  let now = start;
  const memory = createReleaseMemory(() => storage, () => "", () => now);

  memory.recordFailure(dead);
  assert.equal(memory.snapshot().verdict(dead), null, "one failure can be a passing outage");
  assert.equal(memory.rememberedCount(), 0, "a first failure is not shown or counted");
  now = start + 60_000;
  memory.recordFailure(dead);
  assert.equal(memory.snapshot().verdict(dead), "dead");
  assert.equal(memory.rememberedCount(), 1);
  now = start + 60_000 + 29 * day;
  assert.equal(memory.snapshot().verdict(dead), "dead", "the second failure starts the 30 days");

  now = start;
  memory.recordFailure(other);
  now = start + memoryModule.FIRST_FAILURE_LIFETIME_MS;
  memory.recordFailure(other);
  assert.equal(memory.snapshot().verdict(other), null, "a first failure is forgotten after a day");
  memory.recordFailure(other);
  assert.equal(memory.snapshot().verdict(other), "dead");

  memory.recordFailure(fine);
  memory.recordPlayed(fine);
  memory.recordFailure(fine);
  assert.equal(memory.snapshot().verdict(fine), null, "a failure after a play is a first failure again");
  memory.recordPlayed(fine);
  assert.equal(memory.snapshot().verdict(fine), "played");

  memory.recordFailure(debrid);
  memory.recordFailure(debrid);
  assert.equal(memory.snapshot().verdict(debrid), null, "a debrid link is not a usenet release");
  for (const value of storage.values.values()) assert.equal(value.includes("SECRET"), false);

  memory.forgetAll();
  assert.equal(memory.rememberedCount(), 0);
  memory.recordFailure(dead);
  assert.equal(memory.snapshot().verdict(dead), null, "forgetting also forgets first failures");
});

test("known-dead rows sort last, are labelled, and are never hidden", () => {
  const storage = fakeStorage();
  const memory = createReleaseMemory(() => storage, () => "", () => start);
  memory.recordDead(dead);
  memory.recordPlayed(fine);
  const releases = memory.snapshot();

  // No saved source-type order (undefined): quality alone ranks, as before the order existed.
  const before = ranking.rankedGroups(groups, false, undefined, EMPTY_RELEASES);
  assert.equal(before[0].streams[0], dead, "nothing remembered changes nothing");
  assert.equal(ranking.best(before, undefined, EMPTY_RELEASES), dead);
  assert.equal(ranking.playbackFallbacks(before, undefined, EMPTY_RELEASES)[0], dead);

  const ranked = ranking.rankedGroups(groups, false, undefined, releases);
  assert.deepEqual(ranked[0].streams, [fine, other, dead]);
  assert.equal(ranked.reduce((n, g) => n + g.streams.length, 0), 4);
  const addonOrder = ranking.rankedGroups(groups, true, undefined, releases);
  assert.deepEqual(addonOrder[0].streams, [fine, other, dead]);
  const usenetFirst = ranking.rankedGroups(groups, false, ["usenet", "debrid", "torrent", "direct"], releases);
  assert.equal(usenetFirst[0].streams.at(-1), dead, "a saved source-type order still lists a dead link last");

  assert.equal(ranking.best(ranked, undefined, releases), fine);
  assert.equal(ranking.pickPreferred(ranked, 2160, undefined, releases), fine);
  assert.equal(ranking.playbackFallbacks(ranked, undefined, releases).at(-1), dead);
  const onlyDead = ranking.rankedGroups([{ ...groups[0], streams: [dead] }], false, undefined, releases);
  assert.equal(ranking.best(onlyDead, undefined, releases), dead, "a list of only missing releases still offers one");

  const sameFlavor = { url: "https://usenet.example/stream/lesser", name: "Usenet 2160p", title: "Movie 2160p REMUX HDR 20GB" };
  const tier = ranking.rankedGroups([{ ...groups[0], streams: [dead, sameFlavor] }], false, undefined, releases);
  assert.equal(ranking.variantOptions(tier, "4K", EMPTY_RELEASES)[0].stream, dead);
  assert.equal(ranking.variantOptions(tier, "4K", releases)[0].stream, sameFlavor, "the picker offers the live copy");

  assert.equal(ranking.releaseLabel(dead, releases), "Unavailable");
  assert.equal(ranking.releaseLabel(fine, releases), "Played fine");
  assert.equal(ranking.releaseLabel(other, releases), null);
  assert.equal(ranking.releaseLabel(dead, EMPTY_RELEASES), null);
});

test("two accounts' owner profiles never share verdicts, and leaving an account forgets every scope", () => {
  const { releaseScope, forgetEveryReleaseScope, RELEASE_STORE_KEY } = memoryModule;
  const storage = fakeStorage();
  let account = "account-a";
  let profile = "";
  const memory = createReleaseMemory(() => storage, () => releaseScope(account, profile), () => start);
  memory.recordPlayed(fine);
  memory.recordDead(dead);
  assert.equal(memory.snapshot().verdict(fine), "played");

  account = "account-b";
  assert.equal(memory.snapshot().verdict(fine), null, "another account's owner profile reads nothing");
  assert.equal(memory.snapshot().verdict(dead), null);
  assert.equal(memory.rememberedCount(), 0);
  account = null;
  assert.equal(memory.snapshot().verdict(fine), null, "the signed-out browser reads nothing either");
  account = "account-a";
  assert.equal(memory.snapshot().verdict(fine), "played", "the account reads its own again");
  assert.notEqual(releaseScope("account-a", "kids"), releaseScope("account-b", "kids"), "every profile is per account");
  assert.equal(releaseScope(null, ""), "", "the signed-out owner keeps the browser's original key");
  assert.ok([...storage.values.keys()].every((key) => !key.includes("account-a")), "the account id is never written");

  storage.setItem("vortx.web.settings", "{}");
  profile = "kids";
  memory.recordPlayed(other);
  const keys = () => [...storage.values.keys()];
  const listed = { get length() { return storage.values.size; }, key: (i) => keys()[i] ?? null,
    removeItem: (key) => storage.values.delete(key) };
  forgetEveryReleaseScope(listed);
  assert.deepEqual(keys(), ["vortx.web.settings"], "sign-out forgets the remembered releases of every scope, nothing else");
  assert.ok(RELEASE_STORE_KEY.startsWith("vortx.web.usenetReleases"));

});

test("the browser's memory follows the signed-in account, and leaving one forgets every scope", () => {
  const { setReleaseAccount, setReleaseScope, webReleaseMemory, RELEASE_STORE_KEY } = memoryModule;
  const saved = new Map();
  globalThis.localStorage = { get length() { return saved.size; }, key: (i) => [...saved.keys()][i] ?? null,
    getItem: (key) => (saved.has(key) ? saved.get(key) : null), setItem: (key, value) => saved.set(key, String(value)),
    removeItem: (key) => saved.delete(key) };
  try {
    setReleaseScope(() => "");
    setReleaseAccount("account-a");
    webReleaseMemory.recordPlayed(fine);
    assert.equal(webReleaseMemory.snapshot().verdict(fine), "played");
    setReleaseAccount("account-a");
    assert.equal(webReleaseMemory.snapshot().verdict(fine), "played", "the same account keeps what it remembers");
    saved.set("vortx.web.settings", "{}");
    setReleaseAccount("account-b");
    assert.equal(webReleaseMemory.snapshot().verdict(fine), null, "another account reads nothing");
    assert.deepEqual([...saved.keys()].filter((key) => key.startsWith(RELEASE_STORE_KEY)), [],
      "leaving an account forgets what this browser remembers");
    assert.ok(saved.has("vortx.web.settings"));
  } finally {
    setReleaseAccount(null);
    delete globalThis.localStorage;
  }
});
