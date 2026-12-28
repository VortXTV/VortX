import { test, beforeEach, afterEach } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { readFileSync } from "node:fs";
import { Locks, Storage, seedOwned, session, storageEvent } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, keydown, FakeEvent } from "./fixtures/fakeDom.mjs";

// Exercise the actual Detail, history gate, profile storage and both TV back keys without a transport.
const mocks = {
  "../lib/addon": `export const fetchMeta=async()=>globalThis.listing,
    fetchStreams=async()=>{globalThis.lookups++;return []},fetchSimilar=async()=>[],fetchSubtitles=async()=>[];`,
  "../lib/trailer": 'export const resolveBackendTrailer=async()=>null,userTrailerLang=()=>"en";',
  "../lib/player": `export const isPlayerOpen=()=>false,close=()=>{},setSkipSegments=()=>{},currentPlayToken=()=>1,
    play=async()=>{throw Error("unexpected playback")};`,
  "../lib/nativePlayer": 'export const playNative=()=>{throw Error("unexpected playback")}, releaseNative=()=>{};',
  "./board": 'export const posterCard=()=>"";',
};
registerHooks({ resolve(specifier, context, next) {
  if (context.parentURL?.endsWith("/views/detail.ts") && mocks[specifier]) {
    return { url: "data:text/javascript," + encodeURIComponent(mocks[specifier]), shortCircuit: true };
  }
  return next(specifier, context);
} });

const local = globalThis.localStorage = new Storage(), locks = new Locks();
globalThis.sessionStorage = new Storage();
globalThis.HTMLElement = class extends EventTarget {};
globalThis.document = createFakeDom({ Base: HTMLElement }).document;
document.documentElement.style = { setProperty() {}, removeProperty() {} };
globalThis.window = Object.assign(new EventTarget(), { webOS: {} });
globalThis.location = { hash: "#/series/tt9", search: "", href: "https://example.invalid/", origin: "https://example.invalid" };
globalThis.requestAnimationFrame = () => 0;
globalThis.MutationObserver = class { observe() {} };
globalThis.matchMedia = () => ({ matches: false });
globalThis.fetch = async () => assert.fail("no network");
Object.defineProperty(globalThis, "navigator", { configurable: true, value: { locks } });
const roster = [{ id: "one", name: "First" }, { id: "two", name: "Second" }, { id: "kid", name: "Child", kids: true }];
local.setItem("vortx.web.profiles.v1", JSON.stringify(roster));
const host = document.createElement("div");
host.id = "detail-host";
host.className = "active";
document.body.appendChild(host);
const { openDetail, handleDetailClick, closeDetail } = await import("../views/detail.ts");
const store = await import("./store.ts");
const profiles = await import("./profiles.ts");
const { historyFile } = await import("./watchHistoryFile.ts");
const { initTvPlatform } = await import("./tvnav.ts");
const tick = () => new Promise(resolve => setImmediate(resolve));
const item = { id: "tt9", type: "series", name: "Title" };
const episode = (s, e, fields = {}) => ({ id: "tt9:" + s + ":" + e, season: s, episode: e, released: "2020-02-29", ...fields });
const one = episode(1, 1), two = episode(1, 2), three = episode(1, 3);
const find = selector => host.querySelector(selector);
const trigger = id => find('[data-action="mark-through"][data-video-id="' + id + '"]');
const confirm = () => find("[data-confirm-prefix]");
const cancel = () => find("[data-cancel-prefix]");
const history = () => store.openWatchHistory(profiles.activeProfileId(), profiles.activeProfile().nativeBinding);
const marked = (...episodes) => [...store.completedEpisodeIds(item.id, episodes.map(row => row.id), () => true)];
const marks = () => [...local.values].filter(([key]) => key.endsWith(".marked"));
let epoch, pushes;
async function show(videos, link = null) {
  globalThis.listing = { ...item, videos };
  await openDetail(host, [], "series", "tt9", link);
  await tick();
}
function ask(ep) {
  const button = trigger(ep.id);
  assert.ok(button, "eligible episode has an explicit watched-through action");
  button.focus();
  button.click();
}
beforeEach(async () => {
  globalThis.lookups = 0;
  pushes = 0;
  epoch = 0;
  store.registerCwSyncPusher(() => pushes++, () => { const start = epoch; return () => start === epoch; });
  local.setItem("vortx.web.activeProfile.v1", "one");
  await history().record(true);
});
afterEach(async () => {
  locks.held = false;
  local.fault = undefined;
  closeDetail();
  document.activeElement = document.body;
  delete globalThis.__TAURI__;
  for (const key of [...local.values.keys()]) if (key.startsWith("vortx.web.cw.") || key.startsWith("vortx.history.")) local.removeItem(key);
});

const remove = id => find('[data-action="remove-mark"][data-video-id="' + id + '"]');
test("watched mark and withdrawal confirmations name the local destination and exclude both trackers", async () => {
  await show([one, two]);
  ask(two);
  const check = () => {
    assert.match(find("#prefix-question").textContent, /this profile on this device/i);
    assert.match(find("#prefix-question").textContent, /Trakt.*SIMKL/);
    assert.equal(document.activeElement, cancel());
  };
  check();
  confirm().click();
  await tick();
  remove(two.id).click();
  check();
  cancel().click();
  assert.deepEqual(marked(one, two), [one.id, two.id]);
  assert.equal(pushes, 0);
});

test("withdraw just one manual mark, even with future recording off, without changing playback history", async () => {
  await show([one, two, three]);
  ask(two);
  confirm().click(); await tick();
  assert.deepEqual(marked(one, two, three), [one.id, two.id]);
  assert.equal(remove(three.id), null);
  await history().record(false);
  remove(two.id).click();
  cancel().click();
  assert.deepEqual(marked(one, two), [one.id, two.id]);
  remove(two.id).click();
  confirm().click(); await tick();
  assert.deepEqual(marked(one, two), [one.id]);
  assert.ok(remove(one.id));
  assert.equal(remove(two.id), null);
  assert.ok(!history().enabled());
  assert.equal(pushes, 0);
});
test("opening one episode continues to observe another tab removing the watched mark", async () => {
  await show([one, two], { season: 1, episode: 2, startSeconds: null, play: false });
  ask(two);
  confirm().click(); await tick();
  const [[key]] = marks();
  assert.ok(remove(two.id));
  const play = find('[data-action="private-playback"]');
  play.focus();
  local.removeItem(key);
  window.dispatchEvent(Object.assign(new Event("storage"), { key }));
  assert.equal(remove(two.id), null);
  assert.ok(trigger(two.id));
  assert.equal(document.activeElement, play);
});
test("an earlier mark notification cannot repaint an open episode for a replacement profile", async () => {
  await show([one, two], { season: 1, episode: 2, startSeconds: null, play: false });
  ask(two);
  confirm().click(); await tick();
  const [[key]] = marks();
  local.setItem("vortx.web.activeProfile.v1", "two");
  window.dispatchEvent(Object.assign(new Event("storage"), { key }));
  assert.equal(remove(two.id), null);
  assert.equal(trigger(two.id), null);
  assert.equal(confirm(), null);
  assert.equal(marks().length, 1);
});

test("a changed mark set or signed out owner cancels an in-flight withdrawal", async () => {
  await show([one, two, three]);
  ask(two);
  confirm().click(); await tick();
  remove(two.id).click();
  locks.held = true;
  confirm().click();
  const [[key]] = marks();
  local.setItem(key, JSON.stringify([one, two, three].map(v => [item.id, v.id])));
  locks.held = false;
  locks.grant(); await tick();
  assert.deepEqual(marked(one, two, three), [one.id, two.id, three.id]);
  remove(one.id).click();
  locks.held = true;
  confirm().click();
  epoch++;
  locks.held = false;
  locks.grant(); await tick();
  assert.deepEqual(marked(one, two, three), [one.id, two.id, three.id]);
});

test("disordered cross-season pages and a hidden exact search match use only known released identities", async () => {
  const before = Array.from({ length: 122 }, (_, index) => episode(1, index + 1));
  const last = episode(2, 10), extra = episode(2, 11);
  const rows = [extra, last, episode(2, 9, { released: "2999-01-01" }), episode(2, 8, { released: "2021-02-29" }),
    episode(2, 7, { released: undefined }), episode(2, 6, { id: "tt9:2:6:part2" }), episode(2, 5, { id: "tt9:2:4" }),
    episode(2, 4, { id: "opaque" }), episode(2, 3, { isLive: true }), episode(2, 2), episode(2, 2, { id: "duplicate" }),
    episode(2, 1), episode(0, 1), ...before.reverse()];
  await show(rows);
  assert.equal(host.querySelectorAll(".episode").length, 100);
  find('[data-episode-order="descending"]').click();
  const search = find(".episode-query");
  search.value = "S2E10";
  search.dispatchEvent(new FakeEvent("input", { bubbles: true }));
  assert.equal(host.querySelectorAll(".episode").length, 1);
  ask(last);
  assert.equal(document.activeElement, cancel());
  assert.match(host.textContent, /124 episodes/);
  assert.match(host.textContent, /missing|gaps|incomplete/i);
  assert.deepEqual(marks(), []);
  const action = confirm();
  action.click();
  action.click();
  await tick();
  assert.equal(marked(...before, episode(2, 1), last).length, 124);
  assert.deepEqual(marked(...rows.filter(v => v.season !== 1 && v !== last && v.episode !== 1)), []);
  assert.equal(find(".episode-query").value, "S2E10");
  assert.equal(document.activeElement, trigger(last.id));
  assert.equal(lookups, 0);
  assert.equal(pushes, 0);
  assert.deepEqual(store.webProgressTombstones(), []);
  assert.deepEqual(history().read().entries, []);
  assert.deepEqual(store.continueWatching(), []);
  assert.equal(store.exportBackup().includes("tt9:1:1"), false);
  assert.match(find(".episode").textContent, /watched/i);
  ask(last);
  assert.equal(confirm(), null);
  assert.match(host.textContent, /nothing|no new/i);
  await handleDetailClick(find('[data-action="season-chart"]'));
  assert.match(find(".chart-key").textContent, /local marks/i);
  assert.match(find(".episode-chart").textContent, /122 of 122 watched/);
});

test("existing playback, a reloaded resume, imported history and local completions remain untouched", async () => {
  const four = episode(1, 4);
  store.recordProgress({ ...item, resumeId: one.id }, 15, 100);
  store.recordProgress({ ...item, resumeId: two.id }, 100, 100);
  await tick();
  store.retirePosterSaves();
  const entry = { type: "series", metaId: item.id, videoId: three.id, title: item.name, watchedAt: "2020-07-01T00:00:00Z",
    watched: true, durationMs: 0, offsetMs: 0, timesWatched: 3 };
  await history().preview(new TextEncoder().encode(historyFile([entry], "json"))).confirm();
  const old = new Map(local.values), existing = pushes;
  await show([four, three, two, one]);
  ask(four);
  assert.match(confirm().textContent, /1 episode\b/);
  confirm().click();
  await tick();
  assert.deepEqual(marked(one, two, three, four), [two.id, four.id]);
  assert.equal(store.cwPosition(one.id), 15);
  for (const [key, value] of old) assert.equal(local.getItem(key), value);
  assert.equal(pushes, existing);
  assert.equal(marks().length, 1);
  local.setItem("vortx.web.activeProfile.v1", "two");
  assert.deepEqual(marked(four), []);
  local.setItem("vortx.web.activeProfile.v1", "one");
  await history().clear();
  assert.deepEqual(marked(four), []);
  assert.deepEqual(marks(), []);
});

test("a duplicated or ambiguous anchor, a special, missing releases and live rows cannot start a prefix", async () => {
  const rows = [episode(0, 1), one, { ...one }, two, { ...two, id: "imdb:tt9:1:2", episode: 6 },
    { ...three, released: "" }, episode(1, 4, { released: "2999-01-01" }), episode(1, 5, { live: true }),
    episode(1, 7, { id: "tt9:1:7:part1" }), episode(1, 8, { id: "tt9" }), episode(1, 9, { id: "tt10:1:9" })];
  await show(rows);
  assert.equal(find('[data-action="mark-through"]'), null);
  await show([one, two, three]);
  const detached = trigger(two.id);
  await show([one]);
  assert.ok(detached, "eligible control exists before redraw");
  detached.click();
  assert.equal(confirm(), null);
});

test("count confirmation revalidates exact membership during the lock, viewer scope and cancellation", async () => {
  for (const change of ["account", "kids", "cancel", "redraw", "progress", "consent", "pagehide"]) {
    local.setItem("vortx.web.activeProfile.v1", "one");
    local.removeItem("vortx.web.cw.v1");
    await history().record(true);
    await show([three, two, one]);
    ask(three);
    locks.held = true;
    confirm().click();
    assert.equal(locks.queue.length, 1);
    if (change === "account") epoch++;
    if (change === "kids") local.setItem("vortx.web.activeProfile.v1", "kid");
    if (change === "cancel") cancel().click();
    if (change === "redraw") await show([three, two, one]);
    if (change === "progress") store.recordProgress({ ...item, resumeId: two.id }, 8, 100);
    if (change === "consent") local.removeItem([...local.values.keys()].find(k => k.endsWith(".record")));
    if (change === "pagehide") window.dispatchEvent(new Event("pagehide"));
    locks.held = false;
    locks.grant();
    await tick();
    assert.deepEqual(marks(), [], change);
  }
});

test("keyboard, webOS and Tizen Back cancel safely before navigating, including in desktop episode detail", async () => {
  globalThis.__TAURI__ = { core: { invoke: () => assert.fail("no native command") } };
  await show([one, two, three], { season: 1, episode: 2, startSeconds: null, play: false });
  const before = lookups;
  initTvPlatform();
  for (const keyCode of [27, 461, 10009]) {
    ask(two);
    const event = keydown(keyCode === 27 ? "Escape" : "Unidentified", { keyCode });
    cancel().dispatchEvent(event);
    assert.equal(event.defaultPrevented, true);
    assert.equal(confirm(), null);
    assert.equal(document.activeElement, trigger(two.id));
  }
  ask(two);
  const oldConfirm = confirm();
  await handleDetailClick(find('[data-action="private-playback"]'));
  assert.equal(trigger(two.id), null);
  oldConfirm.click();
  await tick();
  assert.equal(lookups, before);
  assert.deepEqual(marks(), []);
  await handleDetailClick(find('[data-action="private-playback"]'));
  ask(two);
  assert.equal(document.activeElement, cancel());
  assert.equal(lookups, before);
  oldConfirm.click();
  await tick();
  assert.deepEqual(marks(), []);
  cancel().click();
});

test("unavailable, declined or full storage and protected users never silently record history", async () => {
  await history().record(false);
  await show([one]);
  ask(one);
  assert.equal(confirm(), null);
  assert.match(host.textContent, /watch history/i);
  await history().record(true);
  await show([one]);
  ask(one);
  local.fault = (op, key) => { if (op === "before-set" && key.endsWith(".marked")) throw Error("quota"); };
  confirm().click();
  await tick();
  assert.match(host.textContent, /could not|couldn’t/i);
  assert.deepEqual(marks(), []);
  local.fault = undefined;
  local.setItem("vortx.web.activeProfile.v1", "kid");
  await show([one]);
  assert.equal(trigger(one.id), null);
});

test("a long series uses one atomic write, keeps marks out of playback choices and purges deleted profiles", async () => {
  const rows = Array.from({ length: 2500 }, (_, index) => episode(1, index + 1));
  const end = rows.at(-1);
  local.setItem("vortx.web.activeProfile.v1", "two");
  await history().record(true);
  await show(rows.reverse());
  const search = find(".episode-query");
  search.value = "S1E2500";
  search.dispatchEvent(new FakeEvent("input", { bubbles: true }));
  const total = local.writes.length;
  ask(end);
  assert.match(confirm().textContent, /2500 episodes/);
  confirm().click();
  await tick();
  assert.equal(local.writes.length, total + 1);
  assert.equal(marked(...rows).length, 2500);
  assert.equal(store.completedEpisodeIds(item.id, [end.id]).size, 0, "playback-only readers stay separate");
  assert.equal(lookups, 0);
  assert.equal(pushes, 0);
  local.setItem("vortx.web.activeProfile.v1", "one");
  profiles.deleteProfile("two");
  assert.deepEqual(marks(), []);
});

test("a failed resume or finish read must not treat a prior decision as unwatched", async () => {
  store.recordProgress({ ...item, resumeId: one.id }, 15, 100);
  await show([one, two]);
  for (const suffix of ["cw.v1", "cw.removed.v1"]) {
    local.fault = (op, key) => { if (op === "get" && key.endsWith(suffix)) throw Error("unavailable"); };
    ask(two);
    assert.ok(!confirm(), "a failed history read must block the change");
    assert.match(host.textContent, /could not|couldn’t/i);
    assert.deepEqual(marks(), []);
    local.fault = undefined;
  }
});

test("matching local aliases are left alone and deletion in another tab restores the spoiler cover", async () => {
  const prior = { type: "series", metaId: "imdb:tt9", videoId: "imdb:tt9:1:1", title: item.name,
    watchedAt: "2020-07-01T00:00:00Z", watched: true, durationMs: 0, offsetMs: 0, timesWatched: 1 };
  await history().preview(new TextEncoder().encode(historyFile([prior], "json"))).confirm();
  await show([one, two]);
  ask(two);
  assert.match(confirm().textContent, /1 episode\b/);
  confirm().click();
  await tick();
  assert.deepEqual(marked(one, two), [two.id]);
  const key = marks()[0][0];
  local.removeItem(key);
  window.dispatchEvent(Object.assign(new Event("storage"), { key }));
  assert.doesNotMatch(find('.episode[data-video-id="tt9:1:2"]').textContent, /✓ Watched/);
});

test("retire both the badge and protected metadata under a trailer without moving the remote", async () => {
  await show([{ ...one, title: "Spoiler" }]);
  ask(one);
  confirm().click();
  await tick();
  assert.match(find(".episode").textContent, /Spoiler/);
  const trailer = document.createElement("div");
  trailer.className = "trailer-overlay";
  trailer.innerHTML = "<button>Close</button>";
  find(".detail").appendChild(trailer);
  const close = trailer.querySelector("button");
  close.focus();
  const key = marks()[0][0];
  local.removeItem(key);
  window.dispatchEvent(Object.assign(new Event("storage"), { key }));
  assert.equal(document.activeElement, close);
  assert.equal(close.isConnected, true);
  assert.doesNotMatch(find(".episode").textContent, /✓ Watched|Spoiler/);
});

test("reused marked IDs never reveal live, undated, future or conflicted episodes on a later visit", async () => {
  await show([one]);
  ask(one);
  confirm().click();
  await tick();
  for (const change of [{ isLive: true }, { released: "" }, { released: "2999-01-01" }, { released: "unknown" },
    { conflict: true }]) {
    const extra = change.conflict ? [episode(1, 2, { id: "imdb:tt9:1:1" })] : [];
    await show([{ ...one, ...change, title: "Spoiler", rating: 8 }, ...extra]);
    assert.doesNotMatch(find(".episode").textContent, /✓ Watched|Spoiler/);
    const chart = find('[data-action="season-chart"]');
    if (!chart) continue;
    await handleDetailClick(chart);
    assert.doesNotMatch(find(".chart-cell").textContent, /✓|8\.0/);
  }
});

test("discard conflicting parent, type, video, special and schedule flags before a provider row is projected", async () => {
  const invalid = [{ seriesId: "tt8" }, { metaId: "tt8" }, { parentId: "tt8" }, { videoId: "tt9:2:4" },
    { scheduled: true }, { hasScheduledVideos: true }, { type: "movie" }, { isSpecial: true }, { isReleased: false }];
  const last = episode(1, 10, { type: "episode", seriesId: "tt9" });
  await show([...invalid.map((facts, index) => episode(1, index + 1, facts)), last]);
  ask(last);
  assert.equal(host.querySelectorAll('[data-action="mark-through"]').length, 1);
  assert.match(confirm().textContent, /1 episode\b/);
  assert.match(host.textContent, /gaps/i);
  for (const flag of ["scheduled", "isScheduled", "hasScheduledVideos", "live", "isLive"]) {
    for (const flags of [{ [flag]: true }, { behaviorHints: { [flag]: true } }]) {
      globalThis.listing = { ...item, videos: [one], ...flags };
      await openDetail(host, [], "series", "tt9", null);
      assert.ok(!trigger(one.id), "series " + flag);
      await show([{ ...one, ...flags }]);
      assert.ok(!trigger(one.id), "episode " + flag);
    }
  }
});

test("series shuffle respects real watches, hidden and skipped labels, TV Back and viewer isolation", async () => {
  const { episodeChoices } = await import("./episodeChoices.ts");
  const read = () => episodeChoices(profiles.activeProfile());
  const four = episode(1, 4), inventory = [one, two, three, four];
  const labels = () => read().series(item.id, inventory, new WeakSet(), new Set());
  const shuffle = name => find('[data-shuffle="' + name + '"]');
  initTvPlatform();
  try {
    await show(inventory);
    ask(one);
    confirm().click(); await tick();
    assert.equal(labels().mark(two, "filler"), true);
    assert.equal(labels().mark(three, "recap"), true);
    assert.equal(labels().toggle("filler", "hide"), true);
    assert.equal(labels().toggle("recap", "skip"), true);
    await show(inventory);
    assert.ok(shuffle("toggle"));
    find('[data-episode-order="unwatched"]').click();
    assert.equal(find(".episode").dataset.videoId, three.id);
    for (const keyCode of [461, 10009]) {
      shuffle("toggle").click();
      assert.match(shuffle("open").textContent, /S1 E4/);
      const back = keydown("Unidentified", { keyCode });
      shuffle("open").dispatchEvent(back);
      assert.equal(back.defaultPrevented, true);
      assert.equal(document.activeElement, shuffle("toggle"));
      assert.equal(shuffle("toggle").getAttribute("aria-expanded"), "false");
    }
    shuffle("toggle").click();
    const stale = shuffle("open");
    local.setItem("vortx.web.activeProfile.v1", "kid");
    stale.click();
    assert.equal(lookups, 0);
    await show(inventory);
    assert.equal(shuffle("toggle"), null);
    assert.equal(lookups, 0);
    assert.equal(pushes, 0);
  } finally {
    local.setItem("vortx.web.activeProfile.v1", "one");
    read()?.reset();
  }
});

test("native resets, off-rail resumes and watched aliases veto a mark, and replacement credentials cancel it", async () => {
  const fixture = JSON.parse(readFileSync(new URL("./fixtures/native-sync-carrier.json", import.meta.url), "utf8"));
  const doc = structuredClone(fixture.cases[0].document), native = doc.nativeSync;
  seedOwned(session(native.scope.slice("account.".length)));
  const vault = await import("./vault.ts");
  vault.startSessionAuthority();
  storageEvent();
  const { projectNativeSync } = await import("./nativeSyncProjection.ts");
  const context = { metaId: "tmdb:456", type: "series", name: "Show", updatedAt: 1700000000, durationMs: 100000 };
  native.watches[native.ownerProfileId] = {
    identityLinks: [["tt9", "tmdb:456"]],
    log: {
      "tmdb:456:1:1": { reset_at: 1710000000 },
      "tmdb:456:1:2": { watched_at: 1710000000, times_watched: 2 },
      "tmdb:456:1:3": { resume_at: 1710000000, resume_ms: 10000 },
      "tmdb:456:1:4": { resume_at: 1710000050, resume_ms: 50000 },
    },
    contexts: Object.fromEntries([1, 2, 3, 4].map(e => ["tmdb:456:1:" + e, context])),
  };
  const view = projectNativeSync(doc), owner = view.profiles.find(v => v.main);
  store.setNativeAccountProjection(view);
  profiles.setNativeProfiles(view.scope, view.profiles.map(row => ({
    ...row, look: {}, restricted: row.locked || row.pending || row.kids,
  })));
  const archive = history();
  await archive.record(true);
  const numbers = [1, 2, 3, 4, 5].map(e => episode(1, e));
  await show(numbers);
  ask(numbers[4]);
  assert.match(confirm().textContent, /1 episode\b/);
  locks.held = true;
  confirm().click();
  owner.locked = true;
  locks.grant();
  locks.held = false;
  await tick();
  assert.deepEqual(marks(), []);
  owner.locked = false;
  await show(numbers);
  ask(numbers[4]);
  confirm().click();
  await tick();
  assert.deepEqual(marked(...numbers), ["tt9:1:5"]);
  assert.equal(pushes, 0);
  const sixth = episode(1, 6);
  await show([...numbers, sixth]);
  ask(sixth);
  locks.held = true;
  confirm().click();
  seedOwned(session("replacement"));
  const old = new Map(local.values);
  locks.grant();
  locks.held = false;
  await tick();
  assert.deepEqual(local.values, old);
});
