import assert from "node:assert/strict";
import test from "node:test";
import { Locks, Storage, deferred, seedOwned, session, storageEvent } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent } from "./fixtures/fakeDom.mjs";

const active = "vortx.web.activeProfile.v1";
const el = id => document.getElementById(id);
const titles = () => el("home-releases")?.querySelectorAll("a.poster").map(a => a.getAttribute("title")) ?? [];
const labels = () => el("home-releases")?.querySelectorAll(".release-day").map(span => span.textContent) ?? [];
const edit = () => el("edit-catalogs").click();
const choose = i => {
  const control = el("release-source-" + i);
  assert.ok(control && !control.closest("[hidden]"), "visible source " + i);
  control.focus();
  control.click();
};
const flush = () => new Promise(resolve => setImmediate(resolve));
const item = (id, released = "2026-03-09", name = id) => ({ id, released, name, type: "movie" });
const storage = key => window.dispatchEvent(Object.assign(new Event("storage"), { key }));
let realm = 0;

async function fixture(t, { fresh = false, account = false, zone = "America/Los_Angeles", now = "2026-03-09T19:00:00Z" } = {}) {
  const prior = process.env.TZ;
  process.env.TZ = zone;
  t.after(() => { if (prior === undefined) delete process.env.TZ; else process.env.TZ = prior; });
  t.mock.timers.enable({ apis: ["Date"], now: Date.parse(now) });
  const timers = new Map();
  let handle = 0;
  globalThis.window = Object.assign(new EventTarget(), {
    matchMedia: () => ({ matches: true }),
    setTimeout(fn, delay) { timers.set(++handle, { fn, delay }); return handle; },
    clearTimeout(id) { timers.delete(id); },
  });
  globalThis.document = createFakeDom().document;
  const local = globalThis.localStorage = new Storage();
  globalThis.sessionStorage = new Storage();
  Object.defineProperty(globalThis, "navigator", { configurable: true, value: { locks: new Locks() } });
  if (account) seedOwned(session());
  local.values.set("vortx.web.profiles.v1", JSON.stringify([
    { id: "owner", name: "Owner" }, { id: "other", name: "Other" }, { id: "child", name: "Kid", kids: true },
  ]));
  local.values.set(active, "owner");
  const query = "?auth-fixture=releases" + ++realm;
  const vault = await import("./vault.ts" + query);
  vault.startSessionAuthority();
  const board = await import("../views/board.ts" + query);
  const store = await import("./store.ts" + query);
  board.initSavedPosters();
  t.after(() => board.disposeFeatured());
  const addons = [0, 1].map(i => ({
    transportUrl: "https://example.invalid/private-" + i + "/manifest.json",
    manifest: { id: "same", name: "Cinema", types: ["movie"], resources: ["catalog"], catalogs: [
      { type: "movie", id: "row", name: "Films", extraSupported: ["skip"] },
      { type: "movie", id: "private-query", extraRequired: ["search"] },
    ] },
  }));
  local.values.set("vortx.web.addons.v1", JSON.stringify(addons.map(a => a.transportUrl)));
  const replies = [[item("first")], [item("second")]], requests = [];
  globalThis.fetch = async url => {
    requests.push(url);
    return Response.json({ metas: await replies[Number(/private-(\d)/.exec(url)[1])] });
  };
  const load = (sources = addons) => {
    board.disposeFeatured();
    return board.loadBoard(sources, board.renderBoardShell(document.body, sources));
  };
  const { openHomeViewer } = await import("./homeChoices.ts" + query);
  const binding = () => openHomeViewer().binding;
  const layoutKey = () => "vortx.web.catalog-layout.v1." + binding();
  const homeKey = () => "vortx.web.home.v1." + binding();
  // Exercise existing opt-in layouts throughout the manual selection suite.
  if (!fresh) local.values.set(homeKey(), JSON.stringify({ featured: [], dismissed: [] }));
  return { local, addons, requests, replies, load, store, homeKey, layoutKey, board, timers };
}

test("a fresh Home hides duplicate titles and shows releases without a write or a second fetch", async t => {
  const f = await fixture(t, { fresh: true });
  f.replies[0] = [item("same"), item("first"), item("old", "2026-03-06")];
  f.replies[1] = [item("same"), item("second"), { ...item("blocked"), behaviorHints: { restricted: true } }];
  await f.load();
  assert.deepEqual(titles(), ["same", "first", "second"]);
  assert.equal(el("rail-body-1").querySelector("a.poster").hidden, true);
  assert.equal(f.local.getItem(f.homeKey()), null);
  assert.equal(f.local.getItem(f.layoutKey()), null);
  assert.equal(f.requests.length, 2);
  edit();
  assert.equal(el("catalog-repeats").getAttribute("aria-pressed"), "true");
  assert.equal(el("release-all").getAttribute("aria-pressed"), "true");
  assert.equal(el("release-source-0").getAttribute("aria-pressed"), "true");
  choose(1);
  assert.deepEqual(titles(), ["same", "first"]);
  assert.equal(el("release-all").getAttribute("aria-pressed"), "false");
  el("release-clear").click();
  await f.load();
  assert.deepEqual(titles(), []);
  assert.equal(el("rail-body-1").querySelector("a.poster").hidden, true, "the first choice preserves the layout default");
  edit();
  el("catalog-repeats").click();
  await f.load();
  assert.deepEqual(titles(), []);
  assert.equal(el("rail-body-1").querySelector("a.poster").hidden, false);
  edit();
  el("release-all").click();
  await f.load();
  assert.deepEqual(titles(), ["same", "first", "second"]);
  assert.equal(el("rail-body-1").querySelector("a.poster").hidden, false);
  assert.equal(f.requests.length, 8);
});

test("automatic releases follow visibility, new catalogues and edits without storing catalogue addresses", async t => {
  const f = await fixture(t, { fresh: true });
  await f.load([f.addons[0]]);
  assert.deepEqual(titles(), ["first"]);
  edit();
  el("catalog-landscape-0").click();
  await f.load();
  assert.deepEqual(titles(), ["first", "second"], "the first layout change preserves automatic releases");
  edit();
  el("catalog-visibility-1").click();
  assert.deepEqual(titles(), ["first"]);
  el("home-watch-dim").click();
  await f.load();
  assert.deepEqual(titles(), ["first"]);
  assert.equal(f.requests.length, 4);
  edit();
  el("catalog-visibility-1").click();
  await flush();
  assert.deepEqual(titles(), ["first", "second"]);
  assert.equal(f.requests.length, 5);
  assert.doesNotMatch(f.local.getItem(f.homeKey()), /example|private|first|second|https:/);
  el("release-clear").click();
  el("catalog-reset").click();
  await f.load();
  assert.deepEqual(titles(), [], "reset preserves an explicit Off");
});

test("saved layouts, old Home choices and legacy hides retain previous opt-outs", async t => {
  const f = await fixture(t, { fresh: true });
  const legacy = "vortx.web.hiddenRails.v1";
  for (const [slot, value] of [[f.layoutKey(), { order: [], names: {} }],
    [f.layoutKey(), { order: [], names: {}, folders: [], pinned: [], hidden: [] }],
    [f.homeKey(), { featured: [], dismissed: [] }], [legacy, ["movie:previous:same"]]]) {
    f.local.values.set(slot, JSON.stringify(value));
    await f.load(); edit();
    assert.deepEqual(titles(), []);
    assert.equal(el("catalog-repeats").getAttribute("aria-pressed"), "false");
    assert.equal(f.local.getItem(slot), JSON.stringify(value));
    f.local.values.delete(slot);
  }
});

test("fresh releases reject restricted item, row and installation metadata and keep profile scope", async t => {
  const f = await fixture(t, { fresh: true });
  f.replies[0] = [item("visible"), { ...item("secret"), isLocked: true }, { ...item("denied"), allowPlayback: false },
    { ...item("waiting"), upcoming: true }, { ...item("later"), behaviorHints: { unreleased: true } }];
  f.addons[1].manifest.catalogs[0].restricted = true;
  await f.load();
  assert.deepEqual(titles(), ["visible"]);
  delete f.addons[1].manifest.catalogs[0].restricted;
  f.addons[1].manifest.isLocked = true;
  await f.load();
  assert.deepEqual(titles(), ["visible"]);
  const held = el("home-releases").querySelector("a.poster");
  f.local.values.set(active, "child");
  const click = new FakeEvent("click", { bubbles: true });
  held.dispatchEvent(click);
  assert.ok(click.defaultPrevented);
  await f.load();
  assert.deepEqual(titles(), []);
  assert.equal(el("home-release-options"), null);
});

test("automatic releases retire held choices and actions when profile limits change", async t => {
  const f = await fixture(t, { fresh: true });
  await f.load(); edit();
  const held = el("home-releases").querySelector("a.poster");
  const action = el("release-clear");
  const roster = "vortx.web.profiles.v1";
  const profiles = JSON.parse(f.local.getItem(roster));
  profiles[0].maturityCeiling = 12;
  f.local.values.set(roster, JSON.stringify(profiles));
  const click = new FakeEvent("click", { bubbles: true });
  held.dispatchEvent(click);
  assert.ok(click.defaultPrevented);
  action.click();
  window.dispatchEvent(new Event("focus"));
  assert.deepEqual(titles(), []);
  assert.ok(el("home-release-options").hidden);
  assert.equal(f.local.getItem(f.homeKey()), null);
  assert.equal(f.timers.size, 0);
});

test("automatic releases skip undated pages without walking other catalogues or waking a timer", async t => {
  const f = await fixture(t, { fresh: true });
  f.replies[0] = [item("first", "2001")];
  f.replies[1] = [item("second", "2002")];
  await f.load();
  assert.equal(f.timers.size, 0);
  const row = el("rail-body-0").closest(".rail-section");
  const query = row.querySelectorAll;
  let scans = 0;
  row.querySelectorAll = function(selector) {
    if (selector === "a.poster:not([hidden])") scans++;
    return query.call(this, selector);
  };
  f.replies[1] = [item("next", "2026")];
  el("rail-body-1").querySelector(".catalog-more").click();
  await flush();
  assert.equal(scans, 0);
  assert.equal(f.timers.size, 0);
  f.replies[1] = [item("current")];
  el("rail-body-1").querySelector(".catalog-more").click();
  await flush();
  assert.deepEqual(titles(), ["current"]);
  assert.equal(f.requests.length, 4);
});

test("Latest releases selects visible Home rows only, orders local days and canonical titles, and keeps poster actions", async t => {
  const f = await fixture(t);
  f.replies[0] = [item("tt1234567", undefined, "First source"), item("morning", "2026-03-09T09:00:00-07:00"),
    item("evening", "2026-03-09T05:00:00Z"), item("old", "2026-03-07"), item("tomorrow", "2026-03-10"),
    item("later", "2026-03-09T19:00:01Z"), item("ambiguous", "2026-03-09T09:00:00"),
    item("bad", "2026-02-37"), { ...item("no"), released: undefined, releaseInfo: "2026", added: "2026-03-09" },
    { ...item("live"), behaviorHints: { isLive: true } }, { ...item("trailer"), type: "channel" },
    { ...item("stale", "2025-03-08"), releaseInfo: "2026-03-09" }, { ...item("fallback"), released: null, releaseInfo: "2026-03-08" }];
  f.replies[1] = [item("imdb:tt1234567", undefined, "Preferred <source>"),
    item("recent", "2026-03-09T20:00:00+01:00"), item("tmdb:movie:7"), item("tmdb:7")];
  await f.load();
  assert.deepEqual(titles(), []);
  assert.equal(f.timers.size, 0);
  edit();
  assert.equal(el("release-source-2"), null, "search-only rows have no control");
  choose(1);
  assert.equal(document.activeElement, el("release-source-1"));
  assert.equal(el("release-source-1").getAttribute("aria-pressed"), "true");
  choose(0);
  assert.deepEqual(titles(), ["recent", "morning", "Preferred <source>", "tmdb:movie:7", "evening", "fallback"]);
  assert.deepEqual(labels(), [...Array(4).fill("Today"), "Yesterday", "Yesterday"]);
  const card = el("home-releases").querySelector("a.poster");
  assert.equal(card.getAttribute("href"), "#/detail/movie/recent");
  assert.ok(el("rail-body-0").querySelector("[data-focus-movie]"), "the catalogue keeps its own opt-in lookup");
  assert.equal(el("home-releases").querySelector("[data-focus-movie]"), null, "release copies cannot initiate focus reads");
  assert.equal(el("home-releases").querySelector("source"), null);
  assert.equal(f.requests.length, 2);
  assert.ok(f.requests.every(url => url.endsWith("/catalog/movie/row.json")));
  assert.doesNotMatch(f.local.getItem(f.homeKey()), /example|private|tt123|source|releaseInfo|2026-|https:/);
  choose(1);
  assert.deepEqual(titles(), ["morning", "First source", "evening", "fallback"]);
  el("release-clear").click();
  assert.deepEqual(titles(), []);
  assert.ok(el("home-releases").hidden);
  assert.equal(f.timers.size, 0);
});

test("only mounted cards count, including explicit pagination, folder collapse, hide and saved choices after reset", async t => {
  const f = await fixture(t);
  f.replies[0] = [...Array.from({ length: 30 }, (_, i) => item("old" + i, "2012")), item("pending")];
  await f.load();
  edit(); choose(0);
  assert.deepEqual(titles(), []);
  assert.equal(f.requests.length, 2);
  const page = () => el("rail-body-0").querySelector(".catalog-more").click();
  page();
  assert.deepEqual(titles(), ["pending"]);
  f.replies[0] = Array.from({ length: 40 }, (_, i) => item("film" + i, "2026-03-09T13:00:00Z"));
  page(); await flush();
  assert.equal(titles().length, 24);
  assert.equal(titles().at(-1), "film23");
  assert.equal(f.requests.length, 3);
  el("folder-new").value = "Weekend";
  el("folder-add").click(); el("catalog-folder-0").click(); el("catalog-into-0").click();
  assert.deepEqual(titles(), []);
  assert.equal(el("release-source-0"), null);
  edit();
  el("home-folder-0").click(); assert.equal(titles().length, 24);
  el("home-folder-0").click(); assert.deepEqual(titles(), []);
  assert.equal(f.requests.length, 3);
  edit(); el("folder-visibility-0").click();
  await f.load();
  assert.deepEqual(titles(), []);
  assert.equal(f.requests.length, 4, "hidden source stayed asleep");
  edit();
  el("catalog-reset").click(); await flush();
  assert.equal(titles().length, 24);
  assert.equal(el("release-source-0").getAttribute("aria-pressed"), "true");
  el("catalog-visibility-0").click();
  assert.deepEqual(titles(), []);
  assert.ok(!el("release-source-0"));
});

test("civil midnight crosses a short day, handles offsets and wake from sleep, and retires its timer", async t => {
  const f = await fixture(t, { now: "2026-03-09T06:59:59.000Z" });
  f.replies[0] = [item("dated", "2026-03-08"), item("yesterday", "2026-03-07"),
    item("old", "2026-03-07T07:59:59Z"), item("midnight"), item("later", "2026-03-09T07:00:01Z")];
  await f.load(); edit(); choose(0); edit();
  assert.deepEqual(titles(), ["dated", "yesterday"]);
  assert.deepEqual(labels(), ["Today", "Yesterday"]);
  const tick = () => {
    assert.equal(f.timers.size, 1);
    const { fn, delay } = [...f.timers.values()][0];
    assert.equal(delay, 1000);
    t.mock.timers.tick(delay);
    fn();
  };
  el("home-releases").querySelector("a.poster").focus();
  tick();
  assert.deepEqual(titles(), ["midnight", "dated"]);
  assert.deepEqual(labels(), ["Today", "Yesterday"]);
  assert.equal(document.activeElement.getAttribute("title"), "dated");
  tick();
  assert.deepEqual(titles(), ["later", "midnight", "dated"]);
  process.env.TZ = "Pacific/Honolulu";
  window.dispatchEvent(new Event("focus"));
  assert.deepEqual(titles(), ["later", "dated", "yesterday"]);
  t.mock.timers.tick(3 * 86_400_000);
  document.dispatchEvent(new FakeEvent("visibilitychange"));
  assert.deepEqual(titles(), []);
  assert.equal(document.activeElement, el("edit-catalogs"));
  assert.equal(f.requests.length, 2);
  f.board.disposeFeatured();
  assert.equal(f.timers.size, 0);
});

test("the projection follows current watched visibility including dim, hide and restore without a fetch", async t => {
  const f = await fixture(t);
  const history = f.store.openWatchHistory("owner");
  await history.record(true);
  await history.complete({ type: "movie", metaId: "tt7654321", videoId: "tt7654321", title: "Watched",
    watchedAt: new Date(Date.now() - 60_000).toISOString(), watched: true, offsetMs: 0, durationMs: 100000, timesWatched: 1 }, () => true);
  f.replies[0] = [item("tt7654321"), item("fresh")];
  await f.load(); edit(); choose(0);
  el("home-watch-dim").click();
  assert.ok(el("home-releases").querySelector(".home-watched"));
  el("home-watch-hide").click();
  assert.deepEqual(titles(), ["fresh"]);
  el("home-watch-show").click();
  assert.deepEqual(titles(), ["tt7654321", "fresh"]);
  assert.equal(f.requests.length, 2);
});

test("warm sources keep installation identity, guest and Kids isolation and stale profile action denial", async t => {
  const f = await fixture(t);
  await f.load(); edit(); choose(0);
  await f.load([f.addons[1], f.addons[0]]);
  assert.deepEqual(titles(), ["first"]);
  edit();
  const card = el("home-releases").querySelector("a.poster"), button = el("release-source-0");
  const before = f.local.writes.length;
  f.local.values.set(active, "other");
  const click = new FakeEvent("click", { bubbles: true });
  card.dispatchEvent(click); button.click();
  assert.ok(click.defaultPrevented);
  assert.equal(f.local.writes.length, before);
  await f.load();
  assert.deepEqual(titles(), ["first", "second"], "the other viewer has their own automatic selection");
  assert.equal(f.local.getItem(f.homeKey()), null);
  f.local.values.set(active, "child");
  await f.load();
  assert.deepEqual(titles(), []);
  assert.equal(el("home-release-options"), null);
  f.local.values.set(active, "owner");
  const held = deferred();
  f.replies[0] = held.promise;
  const loading = f.load();
  await flush();
  assert.deepEqual(titles(), [], "no cached projection before admission");
  f.local.values.set(active, "other");
  held.resolve([item("stale")]); await loading;
  assert.deepEqual(titles(), []);
});

test("another tab and refused writes cannot enable stale sources or leave unauthorised actions", async t => {
  const f = await fixture(t);
  await f.load(); edit();
  f.local.fault = op => { if (op === "before-set") throw new Error("quota"); };
  choose(1);
  assert.match(el("release-status").textContent, /could not save/i);
  assert.deepEqual(titles(), []);
  f.local.fault = undefined;
  choose(0);
  const key = f.homeKey(), local = f.local.getItem(key);
  const card = el("home-releases").querySelector("a.poster");
  f.local.values.set(key, JSON.stringify({ featured: [], dismissed: [] }));
  const click = new FakeEvent("click", { bubbles: true });
  card.dispatchEvent(click);
  assert.ok(click.defaultPrevented);
  storage(key);
  assert.deepEqual(titles(), []);
  f.local.values.set(key, local);
  storage(key);
  assert.deepEqual(titles(), ["first"]);
  f.local.values.set(key, JSON.stringify({ featured: [], dismissed: [], releases: ["invalid"] }));
  await f.load();
  assert.deepEqual(titles(), []);
  assert.ok(!el("home-release-options") || el("home-release-options").hidden);
});

test("sign-out retires the active release rail and retains only the original account's opt-in", async t => {
  const f = await fixture(t, { account: true });
  await f.load(); edit(); choose(0);
  const key = f.homeKey(), before = f.local.getItem(key);
  f.local.values.delete("vortx.session.v1");
  storageEvent();
  assert.deepEqual(titles(), []);
  assert.equal(f.timers.size, 0);
  assert.equal(f.local.getItem(key), before);
  await f.load();
  assert.deepEqual(titles(), []);
});

test("a legacy hide, withdrawn catalogue or search-only replacement revokes gestures before the next notification", async t => {
  const f = await fixture(t);
  await f.load(); edit(); choose(0); edit();
  const clickDenied = () => {
    const click = new FakeEvent("click", { bubbles: true });
    el("home-releases").querySelector("a.poster").dispatchEvent(click);
    assert.ok(click.defaultPrevented);
  };
  const hidden = "vortx.web.hiddenRails.v1";
  f.local.values.set(hidden, JSON.stringify(["movie:row:same"]));
  clickDenied();
  storage(hidden);
  assert.deepEqual(titles(), []);
  f.local.values.delete(hidden);
  storage(hidden);
  assert.deepEqual(titles(), ["first"]);
  f.addons[0].manifest.catalogs[0].extraRequired = ["search"];
  clickDenied();
  window.dispatchEvent(new Event("focus"));
  assert.deepEqual(titles(), []);
  delete f.addons[0].manifest.catalogs[0].extraRequired;
  window.dispatchEvent(new Event("focus"));
  f.addons[0].manifest.resources = [];
  clickDenied();
  window.dispatchEvent(new Event("focus"));
  assert.deepEqual(titles(), []);
  assert.equal(f.requests.length, 2);
});

test("a more recent duplicate keeps its winning source position on a tie and opaque detail IDs preserve case", async t => {
  const f = await fixture(t);
  f.replies[0] = [item("tt3333333", "2026-03-08"), item("Other"), item("other")];
  f.replies[1] = [item("tt4444444"), item("imdb:tt3333333")];
  await f.load(); edit(); choose(0); choose(1);
  assert.deepEqual(titles(), ["Other", "other", "tt4444444", "imdb:tt3333333"]);
});

test("an unrelated paged row cannot replace an editor control or walk previously selected posters", async t => {
  const f = await fixture(t);
  await f.load(); edit(); choose(0);
  const selected = el("release-source-0");
  const source = el("rail-body-0").closest(".rail-section");
  const queryAll = source.querySelectorAll;
  let scans = 0;
  source.querySelectorAll = function(selector) { if (selector.startsWith("a.poster")) scans++; return queryAll.call(this, selector); };
  f.replies[1] = [item("more")];
  el("rail-body-1").querySelector(".catalog-more").click();
  await flush();
  assert.equal(scans, 0);
  assert.ok(document.activeElement === selected && selected.isConnected);
  assert.deepEqual(titles(), ["first"]);
});

test("invalid release choices cannot switch off existing watch options or silently rewrite the viewer document", async t => {
  const f = await fixture(t);
  await f.load(); edit();
  el("home-watch-dim").click();
  const key = f.homeKey(), saved = JSON.stringify({ ...JSON.parse(f.local.getItem(key)), releases: ["bad"] });
  f.local.values.set(key, saved);
  await f.load(); edit();
  assert.equal(el("home-watch-dim").getAttribute("aria-pressed"), "true");
  assert.ok(el("home-release-options").hidden);
  assert.deepEqual(titles(), []);
  assert.equal(f.local.getItem(key), saved);
});

test("the chooser distinguishes matching labels, clears source names when closed and does not expose raw catalogue addresses", async t => {
  const f = await fixture(t);
  await f.load(); edit();
  assert.notEqual(el("release-source-0").textContent, el("release-source-1").textContent);
  choose(0);
  assert.ok(el("release-source-0").textContent.includes("✓"), "visible selection beyond hue");
  edit();
  assert.equal(el("release-sources").textContent, "");
  assert.deepEqual(titles(), ["first"]);
  f.addons[0].manifest.name = f.addons[0].transportUrl;
  f.addons[0].manifest.catalogs[0].name = "https://example.invalid/query";
  await f.load(); edit();
  assert.doesNotMatch(el("release-sources").textContent, /private-|https:|query|\.invalid/);
});

test("a year or sparse date cannot mask a complete release alias, but a precise future date still wins", async t => {
  const f = await fixture(t);
  f.replies[0] = [
    { ...item("tt1111111", "2026"), releaseDate: "2026-03-09" },
    { ...item("blank", ""), release_date: "2026-03-08" },
    { ...item("year", 2026), releaseDate: "2026", releaseInfo: "2026-03-09T12:00:00Z" },
    { ...item("just-year", "2026"), releaseInfo: "2026" },
    { ...item("future", "2026-03-10"), releaseDate: "2026-03-09" },
    { ...item("old", "2026-03-07"), releaseDate: "2026-03-09" },
    { ...item("invalid", "2026-02-30"), releaseDate: "2026-03-09" },
  ];
  await f.load(); edit(); choose(0);
  assert.deepEqual(titles(), ["year", "tt1111111", "blank"]);
});

test("a removed catalogue immediately loses its held poster action and cannot reappear on focus", async t => {
  const f = await fixture(t);
  await f.load(); edit(); choose(0); edit();
  const held = el("home-releases").querySelector("a.poster");
  f.addons[0].manifest.catalogs = [];
  const click = new FakeEvent("click", { bubbles: true });
  held.dispatchEvent(click);
  window.dispatchEvent(new Event("focus"));
  assert.deepEqual([click.defaultPrevented, titles()], [true, []]);
  assert.equal(f.requests.length, 2);
});

test("the action checks the current civil window even if the rollover timer has not fired", async t => {
  const f = await fixture(t);
  await f.load(); edit(); choose(0); edit();
  const held = el("home-releases").querySelector("a.poster");
  t.mock.timers.tick(3 * 86_400_000);
  const click = new FakeEvent("click", { bubbles: true });
  held.dispatchEvent(click);
  assert.ok(click.defaultPrevented);
  assert.deepEqual(titles(), []);
});

test("episode routes from known providers do not appear alongside their series", async t => {
  const f = await fixture(t);
  f.addons[0].manifest.catalogs[0].type = "series";
  f.addons[0].manifest.types.push("series");
  f.replies[0] = ["tt1111111:1:3", "imdb:tt1111111:0:5", "tmdb:tv:5:1:3", "kitsu:123:1:3",
    "tt1111111", "tmdb:tv:5", "kitsu:123", "opaque:1:3"].map(id => ({ ...item(id), type: "series" }));
  await f.load(); edit(); choose(0);
  assert.deepEqual(titles(), ["tt1111111", "tmdb:tv:5", "kitsu:123", "opaque:1:3"]);
});

test("invalid, zero and contradictory provider IDs cannot be treated as opaque title routes", async t => {
  const f = await fixture(t);
  f.addons[1].manifest.catalogs[0].type = "series";
  f.addons[1].manifest.types.push("series");
  f.replies[0] = ["tmdb:tv:47", "tmdb:series:47", "tmdb:movie:47", "tmdb:47", "tmdb:0", "tmdb:movie:047",
    "tt0000000", "imdb:tt0", "tt1234567", "kitsu:0", "anilist:001", "Opaque:A", "opaque:A"].map(id => item(id));
  f.replies[1] = ["tt1234567", "tmdb:47", "tmdb:tv:47", "tmdb:series:47", "tmdb:movie:47", "tmdb:bad",
    "tvdb:47:1:3", "tvdb:47:4", "tvdb:0", "tvdb:movie:47", "tvdb:tv:47", "tvdb:47", "tvdb:series:47", "Opaque:47:1:3"]
    .map(id => ({ ...item(id), type: "series" }));
  await f.load(); edit(); choose(0); choose(1);
  assert.deepEqual(titles(), ["tmdb:movie:47", "tt1234567", "Opaque:A", "opaque:A", "tt1234567", "tmdb:47",
    "tvdb:tv:47", "Opaque:47:1:3"]);
});

test("only release cards of the source kind with safe display titles and civil offsets can be promoted", async t => {
  const f = await fixture(t);
  f.replies[0] = [
    { ...item("mismatched"), type: "series" },
    item("link", undefined, "https://example.invalid/private"),
    item("control", undefined, "Invalid\u0000title"),
    item("bad-zone", "2026-03-09T23:00:00+15:00"),
    item("zone-limit", "2026-03-09T23:00:00+14:00"),
    item("normal", undefined, "Magnet: A Story"),
  ];
  await f.load(); edit(); choose(0);
  assert.deepEqual(titles(), ["zone-limit", "Magnet: A Story"]);
});

test("one installation can contribute distinct movie and series routes with the same title ID", async t => {
  const f = await fixture(t);
  f.addons[0].manifest.catalogs.push({ type: "series", id: "row", name: "Shows" });
  f.addons[0].manifest.types.push("series");
  f.replies[0] = [item("tt1234567", undefined, "Film"), { ...item("tt1234567", undefined, "Series"), type: "series" }];
  await f.load(); edit(); choose(1);
  assert.deepEqual(titles(), ["Series"]);
  choose(0);
  assert.deepEqual(titles(), ["Series", "Film"]);
  assert.deepEqual(el("home-releases").querySelectorAll("a.poster").map(link => link.getAttribute("href")),
    ["#/detail/series/tt1234567", "#/detail/movie/tt1234567"]);
});
