import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { fresh, seedOwned, session, storageEvent } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

const active = "vortx.web.activeProfile.v1", profilesKey = "vortx.web.profiles.v1";
const roster = [{ id: "one", name: "First" }, { id: "two", name: "Second" }, { id: "kid", name: "Kids", kids: true }];
const movie = { type: "movie", metaId: "tt1", videoId: "tt1", title: "<b>Coast</b>", watched: true,
  watchedAt: "2024-02-29T00:01:00Z", durationMs: 1800000, offsetMs: 0, timesWatched: 900 };
const episode = (address, day) => ({ ...movie, title: "Café", type: "series", metaId: "tmdb:11",
  videoId: "tmdb:11:" + address, watchedAt: day + "T23:59:00Z" });
const entries = [movie, episode("1:2", "2023-12-31"), episode("2:3", "2024-01-31"),
  { ...episode("4", "2024-02-29"), watched: false, timesWatched: 0, offsetMs: 63000 }];

async function page({ native, legacy, profiles = roster } = {}) {
  const { local, vault, query } = await fresh();
  if (native) seedOwned(session(native.nativeSync.scope.slice(8)));
  if (legacy) seedOwned(session());
  local.setItem(profilesKey, JSON.stringify(profiles));
  local.setItem(active, "one");
  globalThis.HTMLElement = class extends EventTarget {};
  const doc = globalThis.document = createFakeDom({ Base: HTMLElement }).document;
  doc.querySelector = sel => doc.documentElement.querySelector(sel);
  doc.documentElement.style = { setProperty() {}, removeProperty() {} };
  doc.body.innerHTML = '<main id="main"></main>';
  const host = doc.getElementById("main");
  globalThis.location.hash = "#/library";
  globalThis.fetch = () => assert.fail("Stats is a local read");
  vault.startSessionAuthority();
  const store = await import("./store.ts" + query);
  const viewers = await import("./profiles.ts" + query);
  const { projectNativeSync } = await import("./nativeSyncProjection.ts" + query);
  function receive(source) {
    const view = projectNativeSync(source);
    store.setNativeAccountProjection(view);
    viewers.setNativeProfiles(view.scope, view.profiles.map(row => ({
      ...row, look: {}, restricted: row.locked || row.pending || row.kids,
    })));
  }
  if (native) receive(native);
  const { historyFile } = await import("./watchHistoryFile.ts" + query);
  const library = await import("../views/library.ts" + query);
  const settings = await import("../views/historyPanel.ts" + query);
  const archive = () => store.openWatchHistory(viewers.activeProfileId(), viewers.activeProfile().nativeBinding);
  const load = rows => archive().preview(new TextEncoder().encode(historyFile(rows, "json"))).confirm();
  const find = sel => host.querySelector(sel);
  const get = key => find("[data-stats-" + key + "]");
  const click = node => { assert.ok(node && !node.disabled && !node.closest("[hidden]"), "control available"); node.focus(); node.click(); };
  const press = op => click(find('[data-stats-act="' + op + '"]'));
  const search = value => {
    const input = get("search");
    input.focus();
    input.value = value;
    input.dispatchEvent(new FakeEvent("input", { bubbles: true }));
    assert.equal(doc.activeElement, input);
  };
  const render = () => library.renderLibrary(host);
  function panel() { host.innerHTML = settings.historyPanel(); return settings.wireHistoryPanel(host, viewers.activeProfileId()); }
  const open = () => click(get("open"));
  return { query, local, store, viewers, receive, archive, load, host, find, get, click, press, search, render, open, panel, dispose: library.disposeLibrary };
}

test("Library Stats on an empty Library is opt-in to view, UTC, and counts only dated snapshots", async () => {
  const f = await page();
  await f.load(entries);
  const before = [...f.local.values];
  let reads = 0;
  f.local.fault = (op, key) => { if (op === "get" && key.startsWith("vortx.history.")) reads++; };
  f.render();
  assert.equal(reads, 0);
  assert.ok(f.get("open"), "Stats entry");
  assert.equal(f.get("open").getAttribute("aria-expanded"), "false");
  assert.doesNotMatch(f.host.textContent, /Coast/);
  f.open();
  const counts = key => f.find('[data-stats-count="' + key + '"]').textContent;
  assert.deepEqual(["records", "days", "titles", "episodes", "marks", "progress"].map(counts), ["4", "3", "2", "3", "3", "1"]);
  assert.match(f.get("body").textContent, /UTC/);
  assert.match(f.get("body").textContent, /imports/i);
  assert.match(f.get("body").textContent, /manual/i);
  assert.match(f.get("body").textContent, /watch time.*sessions.*unavailable/i);
  assert.doesNotMatch(f.get("body").textContent, /900|1800000|63000|minutes? watched/);
  const leap = f.find('[data-stats-on="2024-02-29"]');
  assert.equal(leap.getAttribute("aria-pressed"), "true");
  assert.match(leap.getAttribute("aria-label"), /2 records/);
  assert.equal(f.host.querySelectorAll("[data-stats-on]").length, 29);
  assert.equal(f.host.querySelectorAll("[data-stats-record]").length, 2);
  assert.match(f.get("list").textContent, /<b>Coast<\/b>/);
  assert.equal(f.get("list").querySelector("b"), null);
  assert.match(f.get("list").textContent, /Episode 4/);
  assert.match(f.get("list").textContent, /In progress/);
  assert.match(f.get("list").textContent, /Marked watched/);
  f.press("previous-month");
  assert.ok(f.find('[data-stats-on="2024-01-31"]'));
  f.press("previous-month");
  assert.ok(f.find('[data-stats-on="2023-12-31"]'));
  f.press("next-year");
  assert.ok(f.find('[data-stats-on="2024-12-31"]'));
  f.press("previous-year");
  f.press("next-month");
  f.press("latest");
  f.click(f.find('[data-stats-on="2024-02-28"]'));
  assert.match(f.get("list").textContent, /No records/i);
  document.activeElement.dispatchEvent(keydown("ArrowRight"));
  assert.equal(document.activeElement.getAttribute("data-stats-on"), "2024-02-29");
  document.activeElement.click();
  assert.equal(f.host.querySelectorAll("[data-stats-record]").length, 2);
  assert.deepEqual([...f.local.values], before);
  assert.equal(f.archive().enabled(), false);
  f.dispose();
  assert.doesNotMatch(f.host.textContent, /Coast/);
});

test("Title search and episode drill-in retain pagination, focus and the previous query when stepping back", async () => {
  const f = await page();
  await f.load([...entries, ...Array.from({ length: 12 }, (_, i) => episode("3:" + (i + 1), "2024-01-10"))]);
  f.render();
  f.open();
  f.press("titles");
  f.search("missing");
  assert.match(f.get("list").textContent, /No matching/i);
  f.search("cafe");
  assert.equal(f.host.querySelectorAll("[data-stats-record]").length, 1);
  f.click(f.get("record"));
  assert.match(f.get("body").textContent, /Café/);
  assert.ok(f.host.querySelectorAll("[data-stats-record]").length <= 10);
  f.press("next");
  assert.match(f.get("list").textContent, /Season 1.*Episode 2/);
  f.search("s2e3");
  assert.equal(f.host.querySelectorAll("[data-stats-record]").length, 1);
  assert.match(f.get("list").textContent, /Season 2.*Episode 3/);
  f.search("season 3");
  assert.match(f.get("list").textContent, /Season 3/);
  f.get("search").dispatchEvent(keydown("Escape"));
  assert.equal(f.get("search").value, "cafe");
  assert.equal(document.activeElement, f.get("record"));
  f.get("record").dispatchEvent(keydown("Escape"));
  assert.equal(document.activeElement, f.get("open"));
  assert.equal(f.get("open").getAttribute("aria-expanded"), "false");
  assert.doesNotMatch(f.host.textContent, /Café/);
  f.dispose();
});

test("Watch history Stats drops titles on clear, cancellation, switches and external erasure", async () => {
  const f = await page();
  await f.load(entries);
  const dispose = f.panel();
  f.open();
  assert.match(f.get("body").textContent, /Coast/);
  f.find("[data-history-clear]").click();
  assert.doesNotMatch(f.host.textContent, /Coast/);
  f.find("[data-history-cancel]").click();
  f.open();
  window.dispatchEvent(new Event("pagehide"));
  assert.doesNotMatch(f.host.textContent, /Coast/);
  f.open();
  await f.archive().clear();
  assert.doesNotMatch(f.host.textContent, /Coast/);
  f.open();
  assert.match(f.get("body").textContent, /No dated records/i);
  await f.load(entries);
  f.open();
  window.dispatchEvent(Object.assign(new Event("storage"), { key: "vortx.history.v1.other" }));
  assert.doesNotMatch(f.host.textContent, /Coast/);
  f.open();
  const stale = f.get("record");
  f.viewers.setActiveProfile("two");
  stale.click();
  assert.doesNotMatch(f.host.textContent, /Coast/);
  dispose();
  f.render();
  f.open();
  assert.match(f.get("body").textContent, /No dated records/i);
  f.viewers.setActiveProfile("kid");
  f.render();
  assert.equal(f.get("open"), null);
  f.dispose();
});

test("Stats is unavailable to ambiguous local profiles and cannot outlive an authority or selection change", async () => {
  for (const flags of [{ restricted: true }, { kids: true }, { pin: "set" }, { maturityCeiling: 12 }]) {
    const f = await page({ profiles: [{ ...roster[0], ...flags }] });
    f.render();
    assert.equal(f.get("open"), null);
    f.dispose();
  }
  for (const reason of ["authority", "stale", "clear", "denied"]) {
    const f = await page();
    await f.load(entries);
    f.render();
    f.open();
    const old = f.get("record");
    if (reason === "authority") { seedOwned(session("other")); storageEvent(); }
    if (reason === "stale") f.local.setItem(active, "missing");
    if (reason === "clear") window.dispatchEvent(Object.assign(new Event("storage"), { key: null }));
    if (reason === "denied") f.local.fault = op => { if (op === "get") throw Error("denied"); };
    old.click();
    assert.doesNotMatch(f.host.textContent, /Coast|Café/);
    f.dispose();
  }
});

test("An admitted native viewer gets alias-aware titles, resets, and only the latest valid mark or progress", async () => {
  const native = JSON.parse(readFileSync(new URL("./fixtures/native-sync-carrier.json", import.meta.url))).cases[0].document;
  const id = native.nativeSync.ownerProfileId;
  const viewer = native.nativeSync.profiles[id].profile ?? native.nativeSync.profiles[id];
  viewer.parental = { kids: false };
  const context = (metaId, name = "Shore") => ({ metaId, name, type: "series", durationMs: 200000, updatedAt: 100 });
  const now = Math.floor(Date.now() / 1000);
  native.nativeSync.watches[id] = {
    identityLinks: [["tt123", "tmdb:456"]],
    log: {
      "tt123:1:1": { watched_at: 1700000000, times_watched: 200, resume_at: 1710000000, resume_ms: 500 },
      "tt123:1:2": { watched_at: 1700000000, removed_at: 1700000000 },
      "tmdb:456:2:3": { watched_at: 1700000000, times_watched: 4 },
      "tt123:1:4": { watched_at: now + 8000 },
      "tt123:1:5": { watched_at: 1700000000, reset_at: 1710000000 },
    },
    contexts: { "tt123:1:1": context("tt123"), "tt123:1:2": context("tt123", "Removed"),
      "tmdb:456:2:3": context("tmdb:456"), "tt123:1:4": context("tt123", "Future"),
      "tt123:1:5": context("tt123", "Reset") },
  };
  const f = await page({ native });
  f.render();
  f.open();
  assert.equal(f.find('[data-stats-count="titles"]').textContent, "1");
  assert.equal(f.find('[data-stats-count="records"]').textContent, "2");
  assert.equal(f.find('[data-stats-count="progress"]').textContent, "1");
  assert.equal(f.find('[data-stats-count="marks"]').textContent, "1");
  assert.match(f.get("body").textContent, /left out/i);
  f.click(f.get("record"));
  assert.match(f.get("list").textContent, /Season 2.*Episode 3/);
  assert.doesNotMatch(f.host.textContent, /Removed|Future|Reset/);
  viewer.parental.maturityCeiling = 12;
  f.receive(native);
  assert.doesNotMatch(f.host.textContent, /Shore/);
  f.render();
  assert.equal(f.get("open"), null);
  f.dispose();
});

test("TV OK activates the focused date and Back unwinds a title then Stats without routing away", async () => {
  const f = await page();
  await f.load(entries);
  window.webOS = {};
  globalThis.requestAnimationFrame = () => 0;
  globalThis.MutationObserver = class { observe() {} };
  globalThis.getComputedStyle = () => ({ visibility: "visible" });
  const { initTvPlatform } = await import("./tvnav.ts" + f.query);
  initTvPlatform();
  f.render();
  f.get("open").focus();
  const send = (key, init) => document.activeElement.dispatchEvent(keydown(key, init));
  send("Enter");
  f.find('[data-stats-on="2024-02-29"]').focus();
  send("Enter");
  f.get("record").focus();
  send("Enter");
  send("Unidentified", { keyCode: 10009 });
  assert.equal(document.activeElement, f.get("record"));
  send("Unidentified", { keyCode: 461 });
  assert.equal(document.activeElement, f.get("open"));
  assert.equal(location.hash, "#/library");
  f.dispose();
});

test("100k dated records stay in bounded pages without mutating the source or counting prefix episodes", async () => {
  const { historyStats } = await import("./historyStats.ts");
  const rows = Array.from({ length: 100000 }, (_, i) => ({
    ...movie, metaId: "tt" + i, videoId: "tt" + i + ":10:99", type: "series", title: "Title " + i,
  }));
  const index = historyStats({ entries: rows, skipped: 0 });
  assert.equal(index.titles.length, 100000);
  assert.equal(index.days.size, 1);
  assert.equal(index.episodes, 100000);
  assert.equal(index.marks, 100000);
  assert.equal(index.days.get("2024-02-29").length, 100000);
  assert.equal(rows[0].timesWatched, 900);
});

test("The season and episode filter matches complete addresses, including padded searches and specials", async () => {
  const f = await page();
  await f.load(["0:1", "1:1", "1:10", "10:1", "1", "12"].map(value => episode(value, "2024-01-01")));
  f.render();
  f.open();
  f.click(f.get("record"));
  for (const [term, expected] of [["season 1", 2], ["s1e1", 1], ["S01E01", 1], ["season 0 episode 1", 1],
    ["s10", 1], ["episode 1", 4], ["s99", 0], ["2024-01-01", 6]]) {
    f.search(term);
    assert.equal(f.host.querySelectorAll("[data-stats-record]").length, expected, term);
  }
  f.dispose();
});

test("Period controls stay focused for repeated remote steps and keyboard navigation can cross a year boundary", async () => {
  const f = await page();
  await f.load(entries);
  f.render();
  f.open();
  f.press("previous-month");
  assert.equal(document.activeElement.getAttribute("data-stats-act"), "previous-month");
  document.activeElement.click();
  const last = f.find('[data-stats-on="2023-12-31"]');
  last.focus();
  last.dispatchEvent(keydown("ArrowRight"));
  assert.equal(document.activeElement.getAttribute("data-stats-on"), "2024-01-01");
  f.press("latest");
  assert.match(f.get("heading").textContent, /1 marked.*1 in progress/i);
  f.dispose();
});

test("A read error offers a local retry and Back. The next snapshot never reuses a rejected title", async () => {
  const f = await page();
  await f.load(entries);
  f.render();
  f.local.fault = (op, key) => { if (op === "get" && key.startsWith("vortx.history.")) throw Error("read denied"); };
  f.open();
  assert.match(f.get("body").textContent, /Could not read/i);
  assert.doesNotMatch(f.host.textContent, /Coast/);
  f.local.fault = undefined;
  f.click(f.get("back"));
  assert.equal(document.activeElement, f.get("open"));
  f.open();
  assert.match(f.get("list").textContent, /Coast/);
  f.dispose();
});

test("A full 100k-row archive renders at most ten records per page and releases visible results on close", async () => {
  const f = await page();
  const { historyArchive } = await import("./watchHistoryDevice.ts" + f.query);
  const { statsMount, mountHistoryStats } = await import("../views/historyStats.ts" + f.query);
  const entries = Array.from({ length: 100000 }, (_, i) => ({
    type: "series", metaId: "tt77", videoId: "tt77:" + (i + 1) + ":1",
    at: 1700000000, title: "Synthetic", offsetMs: 0, durationMs: 500, watched: true, timesWatched: 5,
  }));
  const archive = historyArchive("one", undefined, () => ({ id: "one", owner: true }),
    () => ({ entries, skipped: 0, retired: new Map() }), () => true, () => "");
  const lifetime = new AbortController();
  f.host.innerHTML = statsMount;
  mountHistoryStats(f.host, archive, lifetime.signal);
  f.open();
  assert.equal(f.find('[data-stats-count="episodes"]')?.textContent, (100000).toLocaleString());
  assert.equal(f.host.querySelectorAll("[data-stats-record]").length, 10);
  f.press("next");
  assert.equal(f.host.querySelectorAll("[data-stats-record]").length, 10);
  f.click(f.get("record"));
  f.search("S100000E1");
  assert.equal(f.host.querySelectorAll("[data-stats-record]").length, 1);
  assert.match(f.get("list").textContent, /Season 100000/);
  lifetime.abort();
  assert.doesNotMatch(f.host.textContent, /Synthetic/);
});

test("Calendar has a single keyboard stop and announces selected-day and filter changes", async () => {
  const f = await page();
  await f.load(entries);
  f.render();
  f.open();
  const leap = f.find('[data-stats-on="2024-02-29"]');
  leap.focus();
  leap.dispatchEvent(keydown("ArrowUp"));
  assert.equal(document.activeElement.getAttribute("data-stats-on"), "2024-02-22");
  assert.equal(document.activeElement.getAttribute("tabindex"), "0");
  assert.equal(f.host.querySelectorAll('[data-stats-on][tabindex="0"]').length, 1);
  document.activeElement.click();
  assert.equal(f.get("heading").getAttribute("aria-live"), "polite");
  f.press("titles");
  const status = f.get("status");
  assert.ok(status);
  f.search("missing");
  assert.equal(f.get("status"), status);
  assert.match(status.textContent, /No matching/);
  f.dispose();
});

const progress = { id: "tt333", type: "movie", v: "tt333", name: "First origin", t: 200, d: 1000, lastWatched: 1700000000000 };
async function legacyPage() {
  const f = await page({ legacy: true, profiles: [roster[0]] });
  const account = await import("./account.ts" + f.query);
  account.currentSession();
  const profile = (id, main) => ({ id, name: "Test", main, locked: false, pinHash: "", settings: { isKids: false } });
  const receive = (id, rows = [], webProgress = {}, overlay) => {
    const profiles = [profile(id, true), ...(overlay ? [profile("extra", false)] : [])];
    assert.ok(account.applySyncDoc({ vortx: { profiles, continueWatching: rows,
      ...(overlay ? { byProfile: { extra: { continueWatching: overlay } } } : {}) }, webProgress }));
  };
  return { ...f, receive, stats: () => f.archive().openStats() };
}

test("Received progress belongs to the admitted legacy main even when two owners reuse one local viewer ID", async () => {
  const f = await legacyPage();
  f.receive("main-a", [progress]);
  const a = f.stats();
  assert.deepEqual(a.read().entries.map(row => row.title), ["First origin"]);
  f.store.registerCwSyncPusher(null);
  f.store.recordProgress({ id: "tt444", name: "Local A", type: "movie" }, 30, 1000);
  assert.equal(f.stats().read().entries.length, 2);
  f.receive("main-b");
  assert.equal(a.current(), false);
  assert.deepEqual(f.stats().read().entries, [], "shared browser progress cannot come from the preceding viewer");
  f.receive("main-b", [{ ...progress, name: "Second origin", t: 50 }]);
  assert.deepEqual(f.stats().read().entries, [], "a tied timestamp cannot authenticate another viewer's saved title or position");
  f.receive("main-b", [{ ...progress, name: "Second origin", lastWatched: progress.lastWatched + 5000 }]);
  assert.deepEqual(f.stats().read().entries.map(row => row.title), ["Second origin"]);
});

test("A legacy removal alone clears the visible calendar before add-on reload or a later user action", async () => {
  const f = await legacyPage();
  const { continueWatchingIdentityKeys } = await import("./continue-watching-dedupe.ts" + f.query);
  f.receive("main-a", [progress]);
  f.render();
  f.open();
  assert.match(f.host.textContent, /First origin/);
  f.receive("main-a", [], { removed: { owner: [{ keys: [...continueWatchingIdentityKeys(progress)], removedAt: progress.lastWatched + 1 }] } });
  assert.deepEqual(f.stats().read().entries, []);
  assert.doesNotMatch(f.host.textContent, /First origin/);
  f.dispose();
});

test("Legacy hydration resolves inactive overlay progress without assigning it to the main viewer or a recreated profile", async () => {
  const f = await legacyPage();
  f.receive("main-a", [], {}, [progress]);
  assert.deepEqual(f.stats().read().entries, []);
  f.viewers.setActiveProfile("extra");
  assert.deepEqual(f.stats().read().entries.map(row => row.title), ["First origin"]);
  f.viewers.setActiveProfile("one");
  f.receive("main-a");
  f.receive("main-a", [], {}, []);
  f.viewers.setActiveProfile("extra");
  assert.deepEqual(f.stats().read().entries, []);
});

test("A legacy play started for one admitted main cannot create a fresh record after that main is replaced", async () => {
  const f = await legacyPage();
  f.receive("main-a");
  const film = { id: "tt500", name: "Only old viewer", type: "movie" };
  const admitted = f.store.captureProgressAdmission(film);
  assert.equal(admitted(), true);
  f.receive("main-b");
  f.store.registerCwSyncPusher(null);
  f.store.recordProgress(film, 25, 100, admitted);
  assert.deepEqual(f.stats().read().entries, []);
});

test("An account status change rechecks legacy admission before leaving old results on screen", async () => {
  const f = await legacyPage();
  const account = await import("./account.ts" + f.query);
  f.receive("main-a", [progress]);
  f.render();
  f.open();
  window.dispatchEvent(new Event("vortx:account-sync-changed"));
  assert.match(f.host.textContent, /First origin/);
  assert.equal(account.applySyncDoc(null), false);
  window.dispatchEvent(new Event("vortx:account-sync-changed"));
  assert.doesNotMatch(f.host.textContent, /First origin/);
  f.dispose();
});

test("A temporary legacy admission outage clears history, then permits a new read for the same viewer only", async () => {
  const f = await page({ legacy: true, profiles: [roster[0]] });
  let granted = true;
  f.viewers.registerProfileCopyAccess(id => id === "one" && granted ? () => true : null, () => {});
  await f.load(entries);
  f.render();
  f.open();
  const old = f.get("record");
  granted = false;
  window.dispatchEvent(new Event("vortx:account-sync-changed"));
  assert.doesNotMatch(f.host.textContent, /Coast/);
  granted = true;
  window.dispatchEvent(new Event("vortx:account-sync-changed"));
  old.click();
  assert.doesNotMatch(f.host.textContent, /Coast/);
  f.open();
  assert.match(f.host.textContent, /Coast/);
  f.dispose();
});

test("a stale secondary projection cannot hide newer dated progress in the same received document",async ()=>{
 const f=await legacyPage();
 const older={...progress,lastWatched:progress.lastWatched-3600000,t:20};
 f.receive("main-a",[progress],{owner:[older]});
 assert.equal(f.store.continueWatching()[0].position,200);
 assert.deepEqual(f.stats().read().entries.map(r=>r.title),["First origin"]);
});
test("local dated progress remains visible after a stale read for the same viewer",async ()=>{
 const f=await legacyPage();
 f.receive("main-a",[progress]);
 f.store.registerCwSyncPusher(null);
 f.store.recordProgress({id:progress.id,name:progress.name,type:progress.type},400,1000);
 assert.equal(f.store.continueWatching()[0].position,400);
 assert.equal(f.stats().read().entries.length,1);
 f.receive("main-a",[progress]);
 assert.equal(f.store.continueWatching()[0].position,400);
 assert.equal(f.stats().read().entries.length,1);
});
test("a repeated stale web row at the same timestamp cannot retract the received proof",async()=>{
 const f=await legacyPage();
 const older={...progress,name:"Second title",t:20};
 f.receive("main-a",[progress],{owner:[older]});
 assert.equal(f.store.continueWatching()[0].position,200);
 assert.deepEqual(f.stats().read().entries.map(r=>r.title),["First origin"]);
});

test("ordinary received owner rows cannot transfer through a reentrant overlay notification",async()=>{
 const f=await legacyPage();
 const account=await import("./account.ts"+f.query);
 const profile=(id,main)=>({id,main,name:id,locked:false,pinHash:"",settings:{isKids:false}});
 let replaced=false;
 const replace=()=>{
  if(f.viewers.activeProfile().name!=="main-a")return;
  window.removeEventListener("vortx:library-changed",replace);
  replaced=account.applySyncDoc({vortx:{profiles:[profile("main-b",true)]}});
 };
 window.addEventListener("vortx:library-changed",replace);
 assert.ok(account.applySyncDoc({vortx:{profiles:[profile("main-a",true),profile("extra",false)],
   byProfile:{extra:{library:[{id:"tt005",type:"movie",name:"Trigger"}]}}},webProgress:{owner:[progress]}}));
 assert.ok(replaced);
 assert.equal(f.viewers.activeProfile().name,"main-b");
 assert.equal(f.stats().read().entries.length,0,"main B cannot inherit A's progress from the outer receive");
});

test("Stats applies resets and removals across episode padding and known aliases without editing portable history", async () => {
  const native = JSON.parse(readFileSync(new URL("./fixtures/native-sync-carrier.json", import.meta.url))).cases[0].document;
  const id = native.nativeSync.ownerProfileId;
  (native.nativeSync.profiles[id].profile ?? native.nativeSync.profiles[id]).parental = { kids: false };
  const log = {}, contexts = {};
  function row(parent, suffix, state) {
    const key = parent + ":" + suffix;
    contexts[key] = { type: "series", metaId: parent, name: key, durationMs: 200000, updatedAt: 100 };
    log[key] = state;
  }
  const watched = { watched_at: 1700000000 }, reset = { reset_at: 1710000000 };
  row("tt123", "01:002", watched);
  row("tt123", "1:2", reset);
  row("tt123", "1:3", watched);
  row("tt123", "01:003", reset);
  row("tmdb:456", "00:004", watched);
  row("tt123", "0:4", { removed_at: watched.watched_at });
  row("tt123", "5", watched);
  row("tmdb:456", "0005", reset);
  row("tt123", "1:6", { resume_at: 1700000000, resume_ms: 10000 });
  row("tmdb:456", "01:06", reset);
  row("tt123", "01:007", { watched_at: 1720000000 });
  row("tt123", "1:7", reset);
  row("tt123", "2:2", watched);
  row("tt999", "1:2", watched);
  row("opaque:1", "2", watched);
  row("opaque", "01:02", reset);
  row("tt123", "1:8", reset);
  native.nativeSync.watches[id] = { identityLinks: [["tt123", "tmdb:456"]], log, contexts };
  const f = await page({ native });
  await f.load([{ ...episode("01:008", "2024-01-01"), metaId: "tmdb:456", videoId: "tmdb:456:01:008" }]);
  const archive = f.archive();
  const before = archive.read();
  assert.equal(before.entries.length, 10, "portable records retain their exact episode coordinates");
  const expected = ["opaque:1:2", "tt123:01:007", "tt123:2:2", "tt999:1:2"];
  assert.deepEqual(archive.openStats().read().entries.map(row => row.videoId).sort(), expected);
  f.render();
  f.open();
  assert.equal(f.find('[data-stats-count="records"]').textContent, "4");
  assert.equal(f.find('[data-stats-count="episodes"]').textContent, "4");
  assert.deepEqual(archive.read(), before);
  f.dispose();
});

test("history keeps original imported titles searchable and mirrors only horizontal date steps", async () => {
  const f = await page(), prior = globalThis.getComputedStyle;
  await f.load([{ ...movie, title: "Caf&eacute; &amp; Tea" }]);
  f.render();
  f.open();
  globalThis.getComputedStyle = () => ({ direction: "rtl" });
  try {
    f.click(f.find('[data-stats-on="2024-02-28"]'));
    document.activeElement.dispatchEvent(keydown("ArrowLeft"));
    assert.equal(document.activeElement.getAttribute("data-stats-on"), "2024-02-29");
    f.click(document.activeElement);
    assert.match(f.get("list").textContent, /Café & Tea/);
    f.press("titles");
    f.search("Caf&eacute;");
    assert.match(f.get("list").textContent, /Café & Tea/);
  } finally {
    globalThis.getComputedStyle = prior;
    f.dispose();
  }
});
