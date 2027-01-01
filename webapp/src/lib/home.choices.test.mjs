import test from "node:test";
import assert from "node:assert/strict";
import { Storage, deferred, session, seedOwned, storageEvent } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent } from "./fixtures/fakeDom.mjs";

const roster = [{ id: "owner", name: "Owner" }, { id: "other", name: "Other" }];
const active = "vortx.web.activeProfile.v1";
const library = "vortx.web.library.v1";
const item = (id, name = id) => ({ id, type: "movie", name, poster: "https://art.invalid/" + id });
const source = (id) => ({
  transportUrl: "https://test.invalid/private-" + id + "/manifest.json",
  manifest: { id: "same", name: id, resources: ["catalog", "meta"], types: ["movie"],
    catalogs: [{ type: "movie", id: "row", name: id, extraSupported: ["genre"] }] },
});
const response = (data) => new Response(JSON.stringify(data));
const flush = () => new Promise(resolve => setImmediate(resolve));
let realm = 0;
async function setup(names = ["one", "two", "three", "four"]) {
  const query = "?auth-fixture=home" + ++realm;
  const local = globalThis.localStorage = new Storage();
  globalThis.sessionStorage = new Storage();
  globalThis.window = new EventTarget();
  globalThis.document = createFakeDom().document;
  const timers = new Map();
  let tick = 0;
  Object.assign(window, { matchMedia: () => ({ matches: false }), setInterval(fn) { timers.set(++tick, fn); return tick; },
    clearInterval(key) { timers.delete(key); }, setTimeout(fn) { fn(); }, clearTimeout() {} });
  local.values.set("vortx.web.profiles.v1", JSON.stringify(roster));
  local.values.set(active, "owner");
  const vault = await import("./vault.ts" + query);
  vault.startSessionAuthority();
  const board = await import("../views/board.ts" + query);
  const store = await import("./store.ts" + query);
  board.initSavedPosters();
  const addons = names.map(source);
  local.values.set("vortx.web.addons.v1", JSON.stringify(addons.map(addon => addon.transportUrl)));
  const requests = [];
  const replies = new Map(names.map(id => [id, { metas: [item(id)] }]));
  const reads = [];
  globalThis.fetch = async (url, options) => {
    reads.push(options);
    requests.push(url);
    const match = /genre=(.+)\.json/.exec(url)?.[1] ?? /private-([^/]+)\/catalog/.exec(url)?.[1] ?? /\/meta\/movie\/(.+)\.json/.exec(url)?.[1];
    const data = await replies.get(match);
    return data ? response(data) : new Response("", { status: 404 });
  };
  const el = id => document.getElementById(id);
  const load = (sources = addons) => {
    board.disposeFeatured();
    const order = board.renderBoardShell(document.body, sources);
    return board.loadBoard(sources, order);
  };
  const hero = () => el("featured").querySelector(".featured-title")?.textContent;
  const pin = i => el("rail-" + i).closest(".rail-section").querySelector("[data-feature]");
  const advance = () => { assert.equal(timers.size, 1); [...timers.values()][0](); return hero(); };
  const picks = () => el("top-picks-body")?.querySelectorAll(".poster-name").map(node => node.textContent) ?? [];
  const enable = () => { const button = el("home-taste"); if (button?.getAttribute("aria-pressed") === "false") button.click(); };
  return { local, board, store, el, pin, hero, advance, load, picks, replies, requests, reads, addons, timers, enable };
}

test("Automatic is first usable artwork. Three explicit choices rotate in click order, not response order", async () => {
  const f = await setup();
  const held = deferred();
  f.replies.set("one", held.promise);
  const opening = f.load();
  await flush();
  assert.equal(f.hero(), "two");
  assert.match(f.el("rail-body-2").textContent, /three/);
  assert.equal(f.el("featured-auto").getAttribute("aria-pressed"), "true");
  held.resolve({ metas: [item("one")] });
  await opening;
  f.pin(2).click(); f.pin(0).click(); f.pin(1).click();
  assert.equal(f.pin(3).disabled, true);
  assert.deepEqual([f.hero(), f.advance(), f.advance(), f.advance()], ["three", "one", "two", "three"]);
  assert.equal(f.requests.length, 4);
  assert.doesNotMatch(JSON.stringify(f.local.writes), /private-|test\.invalid/);
  const slow = deferred();
  f.replies.set("three", slow.promise);
  const again = f.load();
  await flush();
  assert.equal(f.hero(), "one");
  slow.resolve({ metas: [item("three")] });
  await again;
  assert.deepEqual([f.hero(), f.advance()], ["three", "one"]);
  f.el("featured-auto").click();
  assert.equal(f.hero(), "one");
  assert.equal(f.timers.size, 0);
  assert.equal(f.pin(3).disabled, false);
});

test("removed, hidden and artless choices fall back to available catalogues without retargeting a slot", async () => {
  const f = await setup();
  await f.load();
  f.pin(2).click(); f.pin(1).click();
  f.replies.set("two", { metas: [{ ...item("blank"), poster: undefined }] });
  await f.load([f.addons[3], f.addons[1]]);
  assert.equal(f.hero(), "four");
  assert.equal(f.pin(0).getAttribute("aria-pressed"), "false");
  f.replies.set("two", { metas: [item("two")] });
  await f.load([f.addons[3], f.addons[1]]);
  assert.equal(f.hero(), "two");
  await f.load();
  assert.equal(f.hero(), "three");
  f.pin(2).closest(".rail-section").querySelector(".rail-hide").click();
  assert.equal(f.hero(), "two");
});

test("explain the actual seed, stream past a slow seed, never mark a save as liked, dismiss locally and undo", async () => {
  const f = await setup(["one"]);
  const slow = deferred();
  f.store.recordProgress(item("first", "Slow"), 30, 120);
  f.store.toggleLibrary(item("saved", "My <film>"));
  f.replies.set("first", slow.promise);
  f.replies.set("saved", { meta: { ...item("saved"), genres: ["Comedy"] } });
  f.replies.set("Comedy", { metas: [item("first"), item("saved"), item("good"), item("more")] });
  await f.load(); f.enable();
  await flush();
  assert.deepEqual(f.picks(), ["good", "more"]);
  const row = f.el("top-picks-body");
  assert.match(row.textContent, /My <film>.*Library/);
  assert.doesNotMatch(row.textContent, /liked/i);
  const stored = [...f.local.values];
  row.querySelector("[data-dismiss-pick]").click();
  assert.deepEqual(f.picks(), ["more"]);
  assert.equal(document.activeElement, row.querySelector("[data-dismiss-pick]"));
  slow.resolve({ meta: { ...item("first"), genres: ["Drama"] } });
  f.replies.set("Drama", { metas: [item("good"), item("fast")] });
  await flush();
  assert.deepEqual(f.picks(), ["fast", "more"]);
  assert.match(row.textContent, /Slow.*Continue Watching/);
  const unrelated = ([key]) => !key.startsWith("vortx.web.home.");
  assert.deepEqual([...f.local.values].filter(unrelated), stored.filter(unrelated));
  await f.load(); await flush();
  assert.deepEqual(f.picks(), ["fast", "more"]);
  const requests = f.requests.length;
  f.el("home-restore-picks").click();
  assert.deepEqual(f.picks(), ["good", "fast", "more"]);
  assert.equal(f.requests.length, requests);
  assert.equal(f.local.values.get(library), stored.find(([k]) => k === library)[1]);
});

test("only rendered cards in a featured row can displace an exact movie or series suggestion", async () => {
  const f = await setup(["one", "two"]);
  f.store.toggleLibrary(item("seed"));
  const first = item("tt1234567"), later = item("tt1234568"), opaque = item("custom:1"), zero = item("tt0000000");
  const series = { ...item("tt1234569"), type: "series" };
  f.replies.set("seed", { meta: { ...item("seed"), genres: ["Comedy"] } });
  f.replies.set("Comedy", { metas: [first, later, opaque, zero, item(series.id)] });
  f.replies.set("one", { metas: [first, opaque, zero, series, ...Array.from({ length: 26 }, (_, i) => item("x" + i)), later] });
  await f.load(); f.enable(); await flush();
  const before = f.requests.length;
  const all = [first.id, later.id, opaque.id, zero.id, series.id];
  assert.deepEqual(f.picks(), all);
  f.pin(0).click();
  assert.deepEqual(f.picks(), all.slice(1));
  const body = f.el("rail-body-0");
  assert.equal(body.querySelectorAll("a.poster").length, 30);
  const find = body.querySelectorAll.bind(body);
  let rescans = 0;
  body.querySelectorAll = selector => {
    if (selector === "a.poster") rescans++;
    return find(selector);
  };
  body.querySelector(".catalog-more").click();
  await flush();
  assert.deepEqual(f.picks(), all.slice(2));
  assert.equal(rescans, 0, "appending cards must not reread all earlier pages");
  body.querySelectorAll = find;
  assert.equal(body.querySelectorAll("a.poster").length, 31);
  f.el("featured-auto").click();
  assert.deepEqual(f.picks(), all);
  f.pin(0).click();
  assert.deepEqual(f.picks(), all.slice(2));
  f.pin(0).closest(".rail-section").querySelector(".rail-hide").click();
  assert.deepEqual(f.picks(), all);
  assert.equal(f.requests.length, before);
});

test("repeated definitions in one manifest do not prove which row was featured", async () => {
  const f = await setup(["one"]);
  const defs = f.addons[0].manifest.catalogs;
  defs.push({ ...defs[0], name: "Another row" });
  f.store.toggleLibrary(item("seed"));
  const first = item("tt1234567"), last = item("tt1234568");
  f.replies.set("seed", { meta: { ...item("seed"), genres: ["Comedy"] } });
  f.replies.set("Comedy", { metas: [first, last] });
  f.replies.set("one", { metas: [first, ...Array.from({ length: 29 }, (_, i) => item("x" + i)), last] });
  await f.load(); f.enable(); await flush();
  f.el("rail-body-1").querySelector(".catalog-more").click();
  await flush();
  assert.equal(f.el("rail-body-0").querySelectorAll("a.poster").length, 30);
  assert.equal(f.el("rail-body-1").querySelectorAll("a.poster").length, 31);
  f.pin(1).click();
  assert.deepEqual(f.picks(), [first.id, last.id]);
});

test("late or empty featured rows recover the original approved results without another seed request", async () => {
  const f = await setup(["one", "two"]);
  f.store.toggleLibrary(item("seed"));
  const card = item("tt1234567");
  f.replies.set("seed", { meta: { ...item("seed"), genres: ["Comedy"] } });
  f.replies.set("Comedy", { metas: [card] });
  f.replies.set("one", { metas: [card] });
  await f.load(); f.pin(0).click(); f.enable(); await flush();
  assert.deepEqual(f.picks(), []);
  assert.equal(f.el("top-picks").hidden, true);
  const late = deferred();
  f.replies.set("one", late.promise);
  const loading = f.load();
  await flush();
  assert.deepEqual(f.picks(), [card.id]);
  const requests = f.requests.length;
  assert.equal(f.el("home-restore-picks").hidden, true);
  f.el("top-picks-body").querySelector("a.poster").focus();
  late.resolve({ metas: [card] });
  await loading;
  assert.deepEqual(f.picks(), []);
  assert.equal(document.activeElement?.id, "home-taste");
  f.pin(0).click();
  assert.deepEqual(f.picks(), [card.id]);
  assert.equal(f.requests.length, requests);
  f.el("featured-auto").focus();
  f.pin(0).click();
  assert.equal(document.activeElement?.id, "featured-auto");
  f.replies.set("one", { metas: [] });
  await f.load(); await flush();
  assert.deepEqual(f.picks(), [card.id]);
  f.el("home-taste").click();
  f.el("featured-auto").click();
  assert.deepEqual(f.picks(), []);
});

test("cold, mismatched and failed seeds stay silent, a successful neighbour still explains a result", async () => {
  const f = await setup(["one"]);
  f.local.values.set(library, JSON.stringify([item("old")]));
  await f.load(); await flush();
  assert.equal(f.requests.length, 1, "unqualified retained rows do not seed guest requests");
  f.store.toggleLibrary(item("valid"));
  f.store.toggleLibrary(item("missing"));
  f.store.toggleLibrary(item("wrong"));
  f.replies.set("wrong", { meta: { ...item("someone"), genres: ["Wrong"] } });
  f.replies.set("valid", { meta: { ...item("valid"), genres: ["Right"] } });
  f.replies.set("Right", { metas: [item("valid"), item("only")] });
  await f.load(); f.enable(); await flush();
  assert.deepEqual(f.picks(), ["only"]);
  assert.match(f.el("top-picks-body").textContent, /valid.*Library/);
  assert.ok(!f.requests.some(url => url.includes("genre=Wrong")));
});

test("profile or account retirement clears mounted controls and fences held genre work and stale clicks", async () => {
  const f = await setup(["one", "two"]);
  const pending = deferred();
  f.store.toggleLibrary(item("seed"));
  f.replies.set("seed", pending.promise);
  await f.load(); f.enable();
  f.pin(1).click();
  const retired = f.pin(0);
  f.local.values.set(active, "other");
  window.dispatchEvent(new Event("vortx:profile-changed"));
  const writes = f.local.writes.length;
  retired.click();
  pending.resolve({ meta: { ...item("seed"), genres: ["Old"] } });
  await flush();
  assert.ok(!f.requests.some(url => url.includes("genre=Old")));
  assert.equal(f.local.writes.length, writes);
  assert.equal(f.el("featured").hidden, true);
  await f.load();
  assert.equal(f.hero(), "one");
  f.local.values.set(active, "owner");
  await f.load();
  assert.equal(f.hero(), "two");
  seedOwned(session("another"));
  storageEvent();
  assert.equal(f.el("featured").hidden, true);
  await f.load();
  assert.equal(f.hero(), "one");
});

test("unavailable or restricted profile never writes choices, starts recommendations or borrows owner pins", async () => {
  const f = await setup();
  f.store.toggleLibrary(item("saved"));
  await f.load();
  f.pin(2).click();
  f.local.values.set(active, "other");
  f.local.values.set("vortx.web.profiles.v1", JSON.stringify([roster[0], { ...roster[1], kids: true }]));
  f.requests.length = 0;
  const writes = f.local.writes.length;
  await f.load();
  assert.equal(f.hero(), "one");
  assert.ok(!f.requests.some(url => url.includes("/meta/")));
  assert.equal(f.local.writes.length, writes);
  assert.ok(f.pin(1).hidden || f.pin(1).disabled);
  assert.ok(f.el("featured-auto").hidden);
  f.pin(1).click();
  f.el("featured-auto").click();
  assert.equal(f.hero(), "one");
  assert.equal(f.local.writes.length, writes);
  assert.equal(f.requests.length, f.addons.length);
  assert.ok(f.requests.every(url => url.includes("/catalog/")));
});

test("a missing, duplicate or restricted selection cannot load Home or reuse an owner's control", async () => {
  const f = await setup(["one"]);
  await f.load();
  const stale = f.pin(0);
  const before = [f.requests.length, f.local.writes.length];
  for (const rows of [[roster[1]], [...roster, roster[0]], [{ ...roster[0], restricted: true }, roster[1]]]) {
    f.local.values.set("vortx.web.profiles.v1", JSON.stringify(rows));
    await f.load();
    stale.click();
    assert.equal(document.body.querySelector("[data-feature]"), null);
    assert.equal(f.el("featured"), null);
    assert.equal(f.el("rail-body-0"), null);
    assert.deepEqual([f.requests.length, f.local.writes.length], before);
  }
});

test("a removed catalogue frees a slot without changing the stored selection", async () => {
  const f = await setup();
  await f.load();
  f.pin(0).click(); f.pin(1).click(); f.pin(2).click();
  const count = f.local.writes.length;
  await f.load(f.addons.slice(1));
  assert.equal(f.pin(2).disabled, false);
  assert.equal(f.pin(0).textContent, "Featured 1");
  assert.equal(f.local.writes.length, count);
  f.pin(2).click();
  assert.deepEqual([f.hero(), f.advance(), f.advance()], ["two", "three", "four"]);
});

test("an arriving selected catalogue cannot replace a focused Play target", async () => {
  const f = await setup();
  await f.load();
  f.pin(2).click(); f.pin(1).click();
  const late = deferred();
  f.replies.set("three", late.promise);
  const loading = f.load();
  await flush();
  const play = f.el("featured").querySelector("a");
  play.focus();
  late.resolve({ metas: [item("three")] });
  await loading;
  assert.equal(f.el("featured").querySelector("a"), play);
  assert.equal(f.hero(), "two");
  play.blur();
  f.el("featured").dispatchEvent({ type: "focusout", bubbles: true });
  await flush();
  assert.equal(f.hero(), "three");
});

test("removing a seed retires the reason and blocks the pending follow-up request", async () => {
  const f = await setup(["one"]);
  f.store.recordProgress(item("cw"), 10, 120);
  f.store.toggleLibrary(item("saved"));
  const late = deferred();
  f.replies.set("saved", late.promise);
  f.replies.set("cw", { meta: { ...item("cw"), genres: ["Comedy"] } });
  f.replies.set("Comedy", { metas: [item("suggestion")] });
  await f.load(); f.enable(); await flush();
  assert.deepEqual(f.picks(), ["suggestion"]);
  f.store.clearProgress("cw");
  assert.deepEqual(f.picks(), []);
  f.store.removeFromLibrary("saved");
  late.resolve({ meta: { ...item("saved"), genres: ["Absent"] } });
  await flush();
  assert.ok(!f.requests.some(url => url.includes("genre=Absent")));
});

test("storage failure cannot replace the working rotation or overwrite another tab", async () => {
  const f = await setup();
  await f.load();
  f.pin(2).click();
  const slot = [...f.local.values.keys()].find(k => k.startsWith("vortx.web.home."));
  f.local.fault = (op, key) => { if (key === slot && op === "before-set") throw new Error("full"); };
  f.el("featured-auto").click();
  assert.equal(f.hero(), "three");
  assert.match(f.el("home-status").textContent, /Could not save/);
  f.local.fault = undefined;
  f.local.values.set(slot, "{future}");
  f.el("featured-auto").click();
  assert.equal(f.local.values.get(slot), "{future}");
  await f.load();
  assert.equal(f.hero(), "one");
  assert.ok(f.pin(1).hidden);
});

test("native choices follow the authenticated binding and never the matching local profile id", async () => {
  const f = await setup();
  const profiles = await import("./profiles.ts?auth-fixture=home" + realm);
  const user = session("account-a");
  seedOwned(user);
  storageEvent();
  const scope = "account." + user.account.id;
  const { nativeAddonIdentity } = await import("./nativeSyncProjection.ts?auth-fixture=home" + realm);
  const entries = f.addons.map(addon => ({ addon, identity: nativeAddonIdentity(addon.transportUrl) }));
  const bind = (binding, locked = false) => {
    const profile = { ...roster[0], main: true, binding, restricted: locked, locked, look: {}, settings: { disabledAddons: [] } };
    profiles.setNativeProfiles(scope, [profile]);
    f.store.setNativeAccountProjection({ scope, profiles: [profile], libraryByProfile: {}, continueByProfile: {}, watchRemovalsByProfile: {},
      addonsByProfile: { owner: entries }, addonOrderByProfile: { owner: entries.map(entry => entry.identity) } });
  };
  bind("first");
  await f.load();
  f.pin(2).click();
  assert.equal(f.hero(), "three");
  const stale = f.pin(0);
  const beforeChange = f.local.writes.length;
  bind("second");
  assert.equal(f.local.getItem("vortx.web.playback-viewer.v1." + scope),
    "main:" + profiles.nativePlaybackIdentity(scope, "owner", "second"));
  assert.equal(f.local.getItem(active + "." + scope), null);
  assert.equal(f.local.writes.length, beforeChange + 1, "only the implicit main comparison changed");
  const writes = f.local.writes.length;
  stale.click();
  assert.equal(f.local.writes.length, writes);
  await f.load();
  assert.equal(f.hero(), "one");
  const prior = f.pin(1);
  bind("first", true);
  const beforeLock = [f.requests.length, f.local.writes.length];
  await f.load();
  prior.click();
  assert.equal(document.body.querySelector("[data-feature]"), null);
  assert.equal(f.el("featured"), null);
  assert.equal(f.el("rail-body-0"), null);
  assert.deepEqual([f.requests.length, f.local.writes.length], beforeLock);
  bind("first");
  await f.load();
  assert.equal(f.hero(), "three");
});

test("locking the selected native viewer revokes even an unreadable playback comparison", async () => {
  const f = await setup();
  const profiles = await import("./profiles.ts?auth-fixture=home" + realm);
  const user = session("account-a");
  seedOwned(user);
  storageEvent();
  const scope = "account." + user.account.id;
  const key = "vortx.web.playback-viewer.v1." + scope;
  const bind = restricted => profiles.setNativeProfiles(scope, [
    { ...roster[0], main: true, binding: "first", look: {}, restricted },
  ]);
  f.local.values.set(active + "." + scope, "owner");
  bind(false);
  assert.equal(f.local.getItem(key), profiles.nativePlaybackIdentity(scope, "owner", "first"));
  f.local.fault = (op, name) => { if (op === "get" && name === key) throw Error("unreadable"); };
  bind(true);
  f.local.fault = undefined;
  assert.equal(f.local.getItem(key), null);
});

test("an unusable catalogue cannot prevent a neighbouring row from loading or becoming featured", async () => {
  const f = await setup(["bad", "good"]);
  delete f.addons[0].manifest.catalogs[0].id;
  await f.load();
  assert.equal(f.hero(), "good");
  assert.equal(f.el("rail-1"), null);
  assert.equal(f.requests.length, 1);
  f.pin(0).click();
  assert.equal(f.pin(0).textContent, "Featured 1");
});

test("unreadable selection cannot credit a private play, finish or save to the owner", async () => {
  const f = await setup(["one"]);
  f.store.recordProgress(item("owner-play"), 20, 120);
  const before = [...f.local.values];
  f.local.values.set(active, "other");
  const edits = [];
  f.store.registerCwSyncPusher(edit => edits.push(edit));
  f.local.fault = (op, key) => { if (op === "get" && key === active) throw new Error("unreadable"); };
  f.store.recordProgress(item("private"), 26, 120);
  f.store.recordProgress(item("owner-play"), 120, 120);
  f.store.toggleLibrary(item("private-save"));
  f.local.fault = undefined;
  f.local.values.set(active, "owner");
  await f.load();
  assert.ok(!f.requests.some(url => url.includes("/meta/movie/private")));
  assert.deepEqual([...f.local.values], before);
  assert.deepEqual(edits, []);
});

test("the player's approved overlay play never falls back to the owner on a late selection read error", async () => {
  const f = await setup(["one"]);
  f.local.values.set(active, "other");
  await import("./account.ts?auth-fixture=home" + realm);
  const admitted = f.store.captureProgressAdmission();
  let reads = 0;
  f.local.fault = (op, key) => {
    if (op === "get" && key === active && ++reads === 4) throw new Error("unreadable");
  };
  f.store.recordProgress(item("private"), 26, 120, admitted);
  f.local.fault = undefined;
  f.local.values.set(active, "owner");
  await f.load();
  assert.ok(!f.requests.some(url => url.includes("/meta/movie/private")));
  assert.deepEqual(f.store.continueWatching(), []);
  f.local.values.set(active, "other");
  f.store.recordProgress(item("private"), 28, 120, admitted);
  await f.load(); f.enable();
  assert.equal(f.store.continueWatching()[0]?.position, 28);
  assert.ok(f.requests.some(url => url.includes("/meta/movie/private")));
});

test("a cross-tab profile change removes Continue Watching, even if preferences were unavailable", async () => {
  for (const unreadable of [false, true]) {
    const f = await setup(["one"]);
    f.store.recordProgress(item("private-history"), 26, 120);
    if (unreadable) f.local.fault = (op, key) => {
      if (op === "get" && key.startsWith("vortx.web.home.")) throw new Error("unavailable");
    };
    await f.load();
    assert.match(document.body.textContent, /private-history/);
    f.local.values.set(active, "other");
    window.dispatchEvent(Object.assign(new Event("storage"), { key: active }));
    assert.doesNotMatch(document.body.textContent, /private-history/);
    assert.equal(f.el("rail-cw"), null);
  }
});

test("three selected empty or failed rows free their places without erasing a returning source", async () => {
  const f = await setup();
  await f.load();
  f.pin(0).click(); f.pin(1).click(); f.pin(2).click();
  const writes = f.local.writes.length;
  f.replies.set("one", { metas: [] });
  f.replies.delete("two"); f.replies.delete("three");
  await f.load();
  assert.equal(f.pin(3).disabled, false);
  assert.equal(f.hero(), "four");
  assert.equal(f.local.writes.length, writes);
  f.replies.set("one", { metas: [item("one")] });
  await f.load();
  assert.equal(f.hero(), "one");
  assert.equal(f.pin(0).textContent, "Featured 1");
  f.pin(3).click();
  assert.equal(f.pin(3).textContent, "Featured 2");
});

test("a pinned catalogue with malformed optional fields remains usable on click and reload", async () => {
  const f = await setup(["one", "two"]);
  f.replies.set("two", { metas: [{ ...item("misfit"), genres: "Drama", imdbRating: 8 }] });
  await f.load();
  f.pin(1).click();
  assert.equal(f.hero(), "misfit");
  await f.load();
  assert.equal(f.hero(), "misfit");
});

test("a retired board leaves a reload action instead of stale rows or endless skeletons", async () => {
  const f = await setup(["one", "two"]);
  const held = deferred();
  f.replies.set("two", held.promise);
  const opening = f.load();
  await flush();
  assert.ok(f.el("rail-body-1"));
  f.local.values.set(active, "other");
  window.dispatchEvent(Object.assign(new Event("storage"), { key: active }));
  held.resolve({ metas: [item("late")] });
  await opening;
  assert.equal(f.el("rail-body-1"), null);
  assert.doesNotMatch(document.body.textContent, /late|one/);
  assert.equal(f.el("home-reload").hidden, false);
});

test("finishing a seed removes its recommendation from the active board", async () => {
  const f = await setup(["one"]);
  f.store.recordProgress(item("cw"), 30, 120);
  f.replies.set("cw", { meta: { ...item("cw"), genres: ["Drama"] } });
  f.replies.set("Drama", { metas: [item("suggestion")] });
  await f.load(); f.enable(); await flush();
  assert.deepEqual(f.picks(), ["suggestion"]);
  f.store.recordProgress(item("cw"), 120, 120);
  assert.deepEqual(f.picks(), []);
});

test("a first Home without a roster can select a row and keep legitimate progress", async () => {
  const f = await setup(["one", "two"]);
  f.local.values.delete("vortx.web.profiles.v1");
  f.local.values.delete(active);
  await f.load();
  assert.equal(f.pin(1).hidden, false);
  f.pin(1).click();
  f.store.recordProgress(item("first"), 30, 120);
  await f.load();
  assert.equal(f.hero(), "two");
  assert.equal(f.store.continueWatching()[0]?.position, 30);
});

test("a local Kids profile retains its own play without authorising a Home request", async () => {
  const f = await setup(["one"]);
  f.local.values.set(active, "other");
  f.local.values.set("vortx.web.profiles.v1", JSON.stringify([roster[0], { ...roster[1], kids: true }]));
  f.store.recordProgress(item("child"), 25, 120);
  await f.load();
  assert.equal(f.store.continueWatching()[0]?.position, 25);
  assert.ok(!f.requests.some(url => url.includes("/meta/")));
  f.local.values.set(active, "owner");
  await f.load();
  assert.deepEqual(f.store.continueWatching(), []);
  assert.ok(!f.requests.some(url => url.includes("/meta/")));
});

test("Edit rows keeps the installation and loaded posters, local names and inactive positions", async () => {
  const f = await setup(["one", "two", "three"]);
  await f.load();
  const titles = () => document.body.querySelectorAll(".rail-title").filter(el => /^rail-\d+$/.test(el.id)).map(el => el.textContent);
  const original = titles();
  f.el("edit-catalogs").click();
  f.el("catalog-name-1").value = "Me & <mine>";
  f.el("catalog-save-1").click();
  f.el("catalog-up-1").click();
  assert.deepEqual(titles(), ["Me & <mine>", original[0], original[2]]);
  assert.match(f.el("rail-body-1").textContent, /two/);
  assert.match(f.pin(1).getAttribute("aria-label"), /Me & <mine>/);
  assert.equal(f.requests.length, 3, "moving or renaming reuses the loaded rail");
  const record = [...f.local.values].filter(([key]) => key.startsWith("vortx.web.catalog-layout.v1."));
  assert.equal(record.length, 1);
  assert.doesNotMatch(JSON.stringify(record), /private-|test\.invalid/);
  await f.load([f.addons[2], f.addons[0]]);
  assert.deepEqual(titles(), [original[0], original[2]]);
  await f.load();
  assert.deepEqual(titles(), ["Me & <mine>", original[0], original[2]]);
  f.el("edit-catalogs").click();
  f.el("catalog-name-1").value = "https://private.invalid/secret";
  f.el("catalog-save-1").click();
  assert.equal(titles()[0], "Me & <mine>");
  const stale = f.el("catalog-down-1");
  f.local.values.set(active, "other");
  const writes = f.local.writes.length;
  stale.click();
  assert.equal(f.local.writes.length, writes);
  await f.load();
  assert.deepEqual(titles(), original);
  f.local.values.set(active, "owner");
  await f.load();
  f.el("edit-catalogs").click();
  f.el("catalog-reset").click();
  assert.deepEqual(titles(), original);
});

test("received discovery order and visibility are read-only, bound to the exact native installations", async () => {
  const f = await setup(["one", "two", "three"]);
  const profiles = await import("./profiles.ts?auth-fixture=home" + realm);
  const user = session("account-a");
  seedOwned(user);
  storageEvent();
  const scope = "account." + user.account.id;
  const { nativeAddonIdentity, catalogLayoutDigest } = await import("./nativeSyncProjection.ts?auth-fixture=home" + realm);
  const entries = f.addons.map(addon => ({ addon, identity: nativeAddonIdentity(addon.transportUrl) }));
  const key = i => catalogLayoutDigest(f.addons[i].transportUrl + "|movie|row");
  const profile = { ...roster[0], main: true, binding: "bound", look: {}, settings: { disabledAddons: [] },
    catalogLayout: { order: [key(2), key(0)], hidden: [key(1)] } };
  profiles.setNativeProfiles(scope, [profile]);
  f.store.setNativeAccountProjection({ scope, profiles: [profile], libraryByProfile: {}, continueByProfile: {}, watchRemovalsByProfile: {},
    addonsByProfile: { owner: entries }, addonOrderByProfile: { owner: entries.map(entry => entry.identity) } });
  await f.load();
  assert.deepEqual(document.body.querySelectorAll("[data-feature]").map(n => n.id), ["feature-2", "feature-0"]);
  assert.equal(f.requests.length, 2);
  assert.equal(f.el("rail-body-1"), null);
  f.el("edit-catalogs").click();
  assert.equal(f.el("catalog-repeats").getAttribute("aria-pressed"), "false");
  assert.equal(f.el("release-all").getAttribute("aria-pressed"), "false");
  f.el("catalog-up-0").click();
  assert.deepEqual(profile.catalogLayout.order, [key(2), key(0)]);
  assert.doesNotMatch(JSON.stringify(f.local.writes), /private-|test\.invalid/);

  f.el("catalog-reset").click();
  assert.equal(f.el("catalog-repeats").getAttribute("aria-pressed"), "false");
  assert.equal(f.el("release-all").getAttribute("aria-pressed"), "false");
  f.pin(0).click();
  const spotlight = [...f.local.values.keys()].find(key => key.startsWith("vortx.web.home.v1."));
  assert.ok(spotlight);
  f.local.values.set(spotlight, "{invalid");
  f.requests.length = 0;
  await f.load();
  assert.deepEqual(document.body.querySelectorAll("[data-feature]").map(n => n.id), ["feature-2", "feature-0"]);
  assert.equal(f.requests.length, 2, "a corrupt spotlight cannot unhide an account catalogue");
  assert.equal(f.el("edit-catalogs").hidden, false, "the layout remains independently editable");
  f.addons[1].manifest.catalogs.push({ ...f.addons[1].manifest.catalogs[0] });
  f.requests.length = 0;
  await f.load();
  assert.deepEqual(document.body.querySelectorAll("[data-feature]").map(n => n.id), ["feature-3", "feature-0"]);
  assert.equal(f.requests.length, 2);
  assert.ok(f.requests.every(url => !url.includes("private-two/")), "both copies of the hidden row stay unfetched");
  assert.equal(f.local.values.get(spotlight), "{invalid");
});

test("Home reveals buffered titles first, then advances by the unfiltered count with retry", async () => {
  const f = await setup(["one"]);
  f.addons[0].manifest.catalogs[0].extraSupported = ["skip"];
  f.replies.set("one", { metas: [null, item("0"), ...Array.from({ length: 33 }, (_, i) => item(String(i)))] });
  await f.load();
  const body = f.el("rail-body-0");
  const more = () => body.querySelector(".catalog-more");
  const cards = () => body.querySelectorAll("a.poster");
  const first = cards()[0];
  assert.equal(cards().length, 30);
  more().click();
  await flush();
  assert.equal(cards().length, 33);
  assert.equal(f.requests.length, 1);
  f.replies.delete("one");
  more().click();
  await flush();
  assert.match(more().textContent, /Retry/);
  f.replies.set("one", { metas: [item("0"), item("33")] });
  more().click();
  await flush();
  assert.equal(cards().length, 34);
  assert.equal(first, cards()[0]);
  more().click();
  await flush();
  assert.equal(more(), null);
  assert.deepEqual(f.requests.slice(1).map(url => url.split("/").pop()), ["skip=35.json", "skip=35.json", "skip=37.json"]);
});

test("an unavailable first rail stays retryable and a replaced owner cannot append or send again", async () => {
  const f = await setup(["one"]);
  f.addons[0].manifest.catalogs[0].extra = [{ name: "skip" }];
  f.replies.delete("one");
  await f.load();
  const body = f.el("rail-body-0");
  const retry = body.querySelector(".catalog-more");
  assert.equal(retry.textContent, "Retry");
  f.replies.set("one", { metas: [item("one")] });
  retry.focus();
  retry.click();
  await flush();
  assert.equal(document.activeElement, body.querySelector("a.poster"));
  assert.equal(f.requests[0], f.requests[1]);
  assert.equal(f.pin(0).hidden, false);
  const held = deferred();
  f.replies.set("one", held.promise);
  const more = body.querySelector(".catalog-more");
  more.click(); more.click();
  assert.equal(f.requests.length, 3);
  f.local.values.set(active, "other");
  held.resolve({ metas: [item("late")] });
  await flush();
  assert.doesNotMatch(body.textContent, /late/);
  more.click();
  assert.equal(f.requests.length, 3);
});

test("Top Picks requires opt-in, stays on the installed provider and retires in-flight work on opt-out", async () => {
  const f = await setup(["one"]);
  f.store.toggleLibrary(item("seed"));
  f.replies.set("seed", { meta: { ...item("seed"), genres: ["Comedy"] } });
  const held = deferred();
  f.replies.set("Comedy", held.promise);
  await f.load(); await flush();
  assert.equal(f.requests.length, 1, "no history or Library requests by default");
  const button = f.el("home-taste");
  assert.equal(button.getAttribute("aria-pressed"), "false");
  button.click(); await flush();
  assert.equal(button.getAttribute("aria-pressed"), "true");
  assert.equal(f.requests.at(-1), "https://test.invalid/private-one/catalog/movie/row/genre=Comedy.json");
  for (const read of f.reads.slice(-2)) {
    assert.equal(read.redirect, "error", "neither a title nor its genre follows an undeclared redirect");
    assert.equal(read.credentials, "omit");
    assert.equal(read.referrerPolicy, "no-referrer");
  }
  const pending = f.reads.at(-1).signal;
  button.click();
  assert.equal(pending.aborted, true);
  held.resolve({ metas: [item("late")] }); await flush();
  assert.deepEqual(f.picks(), []);
  f.requests.length = 0;
  await f.load(); await flush();
  assert.equal(f.requests.length, 1);
  assert.equal(f.el("home-taste").getAttribute("aria-pressed"), "false");
  f.enable(); await flush();
  assert.deepEqual(f.picks(), ["late"]);
  f.local.values.set(active, "other");
  await f.load(); await flush();
  assert.equal(f.el("home-taste").getAttribute("aria-pressed"), "false");
  assert.deepEqual(f.picks(), []);
});

test("a cross-tab revocation before its storage event forbids a late genre read", async () => {
  const f = await setup(["one"]);
  f.store.toggleLibrary(item("seed"));
  const held = deferred();
  f.replies.set("seed", held.promise);
  await f.load(); f.enable();
  const key = [...f.local.values.keys()].find(k => k.startsWith("vortx.web.home."));
  assert.ok(key);
  f.local.values.delete(key);
  held.resolve({ meta: { ...item("seed"), genres: ["Drama"] } }); await flush();
  assert.ok(!f.requests.some(url => url.includes("genre=")));
  window.dispatchEvent(Object.assign(new Event("storage"), { key }));
  assert.equal(f.el("home-taste").getAttribute("aria-pressed"), "false");
});

test("unsupported genre, required second extras and unsupported resource type cannot trigger background reads", async () => {
  for (const unsupported of ["genre", "extra", "type", "empty", "restrictive", "duplicate", "limited-manifest"]) {
    const f = await setup(["one"]);
    f.store.toggleLibrary(item("seed"));
    const manifest = f.addons[0].manifest;
    if (unsupported === "genre") delete manifest.catalogs[0].extraSupported;
    if (unsupported === "extra") manifest.catalogs[0].extraRequired = ["search"];
    if (unsupported === "type") manifest.resources[0] = { name: "catalog", types: ["series"] };
    if (unsupported === "empty") manifest.resources = [{ name: "catalog", types: [] }, "meta"];
    if (unsupported === "restrictive") manifest.resources = ["catalog", { name: "catalog", types: ["series"] }, "meta"];
    if (unsupported === "duplicate") manifest.catalogs[0].extra = [{ name: "genre" }, { name: "genre", options: ["Kids"] }];
    if (unsupported === "limited-manifest") {
      manifest.types = ["series"];
      manifest.resources = [{ name: "catalog", types: ["movie"] }, { name: "meta", types: ["movie"] }];
    }
    f.replies.set("seed", { meta: { ...item("seed"), genres: ["Action"] } });
    await f.load(); f.enable(); await flush();
    assert.ok(!f.requests.some(url => url.includes("/meta/") || url.includes("genre=")), unsupported);
  }
});

test("a reimported local profile must opt in to Home suggestions again", async () => {
  const f = await setup(["one"]);
  const profiles = await import("./profiles.ts?auth-fixture=home" + realm);
  f.local.values.set(active, "other");
  f.store.toggleLibrary(item("seed"));
  f.replies.set("seed", { meta: { ...item("seed"), genres: ["Drama"] } });
  f.replies.set("Drama", { metas: [item("picked")] });
  await f.load(); f.enable(); await flush();
  assert.equal(f.el("home-taste").getAttribute("aria-pressed"), "true");
  assert.ok(f.requests.some(url => url.includes("/meta/")));
  f.local.values.set(active, "owner");
  profiles.deleteProfile("other");
  profiles.mergeSyncedProfiles([{ id: "owner", name: "Owner", main: true }, { id: "other", name: "Reimported" }]);
  f.local.values.set(active, "other");
  f.requests.length = 0;
  await f.load(); await flush();
  assert.equal(f.el("home-taste").getAttribute("aria-pressed"), "false");
  assert.equal(f.requests.some(url => url.includes("/meta/")), false);
});

test("a failed opt-out write still aborts the pending seed and turns suggestions off in this tab", async () => {
  const f = await setup(["one"]);
  f.store.toggleLibrary(item("seed"));
  const held = deferred();
  f.replies.set("seed", held.promise);
  await f.load(); f.enable(); await flush();
  const pending = f.reads.at(-1).signal;
  f.local.fault = (stage, key) => {
    if (stage === "before-set" && key.startsWith("vortx.web.home.")) throw new Error("quota");
  };
  f.el("home-taste").click();
  assert.equal(pending.aborted, true);
  assert.equal(f.el("home-taste").getAttribute("aria-pressed"), "false");
  assert.match(document.body.textContent, /Could not save/);
  held.resolve({ meta: { ...item("seed"), genres: ["Drama"] } }); await flush();
  await f.load(); await flush();
  assert.ok(!f.requests.some(url => url.includes("genre=")));
  assert.equal(f.el("home-taste").getAttribute("aria-pressed"), "false");
});

test("a new opt-in in another tab cannot revive the previous grant's pending seed", async () => {
  const f = await setup(["one"]);
  f.store.toggleLibrary(item("seed"));
  const held = deferred();
  f.replies.set("seed", held.promise);
  await f.load(); f.enable(); await flush();
  const second = (await import("./homeChoices.ts?auth-fixture=home" + realm)).openHomeChoices();
  assert.ok(second?.allowsTaste());
  assert.ok(second.save({ ...second.choices, tasteEnabled: false }));
  assert.ok(second.save({ ...second.choices, tasteEnabled: true }));
  held.resolve({ meta: { ...item("seed"), genres: ["Drama"] } }); await flush();
  assert.ok(!f.requests.some(url => url.includes("genre=")));
  window.dispatchEvent(Object.assign(new Event("storage"), { key: second.key }));
  await flush();
  assert.equal(f.requests.filter(url => url.includes("genre=")).length, 1, "only the fresh grant starts new work");
});

async function gestureBoard(reduced = false) {
  const f = await setup(["one"]);
  window.matchMedia = () => ({ matches: reduced });
  f.replies.set("one", { metas: ["A", "B", "C"].map(id => item(id)) });
  await f.load();
  const host = f.el("featured");
  const wheel = (deltaX, timeStamp, options = {}, target = host) =>
    target.dispatchEvent(new FakeEvent("wheel", { bubbles: true, deltaX, deltaY: 0, deltaMode: 0, timeStamp, ...options }));
  const point = (x, y, identifier = 1) => ({ clientX: x, clientY: y, identifier });
  const touch = (type, touches, changedTouches = touches, target = host) =>
    target.dispatchEvent(new FakeEvent(type, { bubbles: true, touches, changedTouches }));
  const swipe = (dx, dy = 0, target = host) => {
    touch("touchstart", [point(120, 30)], undefined, target);
    touch("touchend", [], [point(120 + dx, 30 + dy)], target);
  };
  return { ...f, host, wheel, point, touch, swipe };
}

test("Featured wheel intent advances one local title per gesture and leaves scrolling and zoom alone", async () => {
  const f = await gestureBoard();
  assert.equal(f.hero(), "A");
  for (const [at, options] of [[1, { deltaY: 110 }], [501, { deltaY: 90 }], [1001, { ctrlKey: true }],
    [1501, { shiftKey: true }], [2001, { metaKey: true }]]) {
    assert.equal(f.wheel(100, at, options), true);
  }
  assert.equal(f.hero(), "A");
  assert.equal(f.wheel(16, 2501), false, "claim the first cancellable horizontal event");
  assert.equal(f.hero(), "A");
  assert.equal(f.wheel(40, 2521), false);
  assert.equal(f.hero(), "B");
  for (let t = 2541; t <= 3001; t += 20) assert.equal(f.wheel(75, t), false, "also consume horizontal momentum");
  assert.equal(f.hero(), "B", "momentum does not skip more titles");
  f.wheel(4, 3501, { deltaMode: 1 });
  assert.equal(f.hero(), "C");
  f.wheel(-1, 4001, { deltaMode: 2 });
  assert.equal(f.hero(), "B");
  assert.equal(f.wheel(60, 4501, { cancelable: false }), true, "another surface owns the first event");
  assert.equal(f.hero(), "B");
  assert.equal(f.wheel(60, 5001, {}, f.host.querySelector("a")), true);
  assert.equal(f.wheel(60, 5021), true, "inertia from the Play button stays unclaimed");
  assert.equal(f.hero(), "B");
  assert.equal(f.wheel(-16, 5501), false);
  assert.equal(f.wheel(-40, 5521, { cancelable: false }), true);
  assert.equal(f.hero(), "A", "an already claimed sequence can finish on an uncancellable event");
  assert.equal(f.requests.length, 1);
});

test("Featured swipes leave zoom, vertical motion, cancelled touches and focused Play alone", async () => {
  const f = await gestureBoard(true);
  const { point, touch } = f;
  assert.equal(f.timers.size, 0);
  f.swipe(-12);
  f.swipe(-95, 84);
  f.swipe(-82, 130);
  touch("touchstart", [point(10, 10)]);
  touch("touchmove", [point(80, 10), point(70, 20, 2)]);
  touch("touchend", [], [point(120, 10)]);
  touch("touchstart", [point(10, 10)]);
  touch("touchcancel", [], [point(100, 10)]);
  touch("touchend", [], [point(120, 10)]);
  touch("touchstart", [point(10, 10)]);
  touch("touchmove", [point(10, 100)]);
  touch("touchend", [], [point(120, 10)]);
  const link = f.host.querySelector("a");
  f.swipe(-120, 0, link);
  link.focus();
  f.swipe(-120);
  f.wheel(100, 10);
  assert.equal(f.hero(), "A");
  assert.equal(f.host.querySelector("a"), link);
  link.blur();
  f.swipe(88, 10);
  assert.equal(f.hero(), "C", "back wraps from the first title");
  f.swipe(-81);
  assert.equal(f.hero(), "A");
  assert.equal(f.timers.size, 0, "reduced motion still allows manual moves");
  assert.equal(f.requests.length, 1);
});

test("Featured retires stale fades, profile changes and old gesture listeners", async () => {
  const f = await gestureBoard();
  let fade;
  window.setTimeout = fn => { fade = fn; return 101; };
  f.advance();
  assert.equal(typeof fade, "function");
  f.swipe(81);
  assert.equal(f.hero(), "C", "a gesture starts at the displayed title, even halfway through a fade");
  fade();
  assert.equal(f.hero(), "C");
  f.advance();
  const link = f.host.querySelector("a");
  link.focus();
  fade();
  assert.equal(f.host.querySelector("a"), link);
  link.blur();
  f.local.values.set(active, "other");
  f.swipe(-89);
  f.wheel(92, 1);
  assert.equal(f.hero(), "C", "a stale viewer cannot reveal another title");
  f.board.mountFeatured([item("only")]);
  f.swipe(-80);
  assert.equal(f.wheel(100, 1000), true);
  assert.equal(f.hero(), "only");
  f.board.mountFeatured([item("A"), item("B"), item("C")]);
  f.swipe(-95);
  assert.equal(f.hero(), "B");
  f.board.disposeFeatured();
  f.swipe(95);
  assert.equal(f.wheel(100, 2000), true);
  assert.equal(f.hero(), "B");
  assert.equal(f.timers.size, 0);
});

test("a touch in progress keeps the displayed title until release and can move it only once", async () => {
  const f = await gestureBoard();
  const tick = [...f.timers.values()][0];
  f.touch("touchstart", [f.point(130, 22)]);
  tick();
  assert.equal(f.hero(), "A");
  f.touch("touchend", [], [f.point(40, 22)]);
  assert.equal(f.hero(), "B");
  assert.equal(f.timers.size, 1);
  f.touch("touchstart", [f.point(130, 22)]);
  f.touch("touchend", [], [f.point(40, 22, 2)]);
  assert.equal(f.hero(), "B");
  f.host.dispatchEvent(new FakeEvent("mouseenter"));
  f.swipe(90);
  assert.equal(f.hero(), "A");
  assert.equal(f.timers.size, 0);
  f.host.dispatchEvent(new FakeEvent("mouseleave"));
  assert.equal(f.timers.size, 1);
});

test("an externally replaced Featured slot retires its rotation without repainting the replacement", async () => {
  const f = await gestureBoard();
  const tick = [...f.timers.values()][0];
  f.host.remove();
  const replacement = document.createElement("section");
  replacement.id = "featured";
  replacement.textContent = "Other surface";
  document.body.appendChild(replacement);
  tick();
  assert.equal(f.timers.size, 0);
  f.swipe(-100);
  assert.equal(replacement.textContent, "Other surface");
});

const savedLayout = f => [...f.local.values.entries()].find(([key]) => key.startsWith("vortx.web.catalog-layout.v1."));
const editHome = f => f.el("edit-catalogs").click();
const rowSection = (f, i) => f.el("rail-" + i).closest(".rail-section");
const positions = f => f.el("home-catalogs").querySelectorAll("[data-feature]").map(node => node.id);

test("Home layout groups live rails without refetching and restores focus, independent of source order", async () => {
  const f = await setup(["one", "two", "three"]);
  await f.load();
  const rail = f.el("rail-body-1"), card = rail.querySelector("a.poster");
  editHome(f);
  f.el("folder-new").value = "Movie night";
  f.el("folder-add").click();
  for (const i of [1, 2]) {
    f.el("catalog-folder-" + i).click();
    f.el("catalog-into-0").click();
    assert.equal(document.activeElement, f.el("catalog-folder-" + i));
  }
  f.el("catalog-up-2").click();
  f.el("folder-pin-0").click();
  assert.deepEqual(positions(f), ["feature-2", "feature-1", "feature-0"]);
  assert.equal(f.el("rail-body-1").querySelector("a.poster"), card);
  assert.equal(f.requests.length, 3);
  f.el("folder-name-0").value = "Family & <friends>";
  f.el("folder-save-0").click();
  editHome(f);
  const opener = f.el("home-folder-0");
  assert.match(opener.textContent, /Family & <friends>/);
  assert.ok(f.el("home-folder-rows-0").hidden);
  opener.click();
  assert.equal(f.el("home-folder-rows-0").hidden, false);
  assert.ok(f.el("home-folder-rows-0").contains(card));
  card.focus();
  card.dispatchEvent(new FakeEvent("keydown", { key: "Escape", bubbles: true }));
  assert.equal(document.activeElement, opener);
  assert.ok(f.el("home-folder-rows-0").hidden);
  await f.load([f.addons[2], f.addons[0], f.addons[1]]);
  assert.deepEqual(positions(f), ["feature-0", "feature-2", "feature-1"]);
  editHome(f);
  f.el("folder-remove-0").click();
  assert.equal(f.el("home-folder-0"), null);
  assert.equal(positions(f).length, 3);
  assert.equal(f.requests.length, 6);
  assert.doesNotMatch(JSON.stringify(savedLayout(f)), /test\.invalid|private-/);
});

test("Home visibility, pinning and reset follow one installation and profile even with equal manifest IDs", async () => {
  const f = await setup(["one", "two"]);
  await f.load();
  editHome(f);
  f.el("catalog-pin-1").click();
  assert.deepEqual(positions(f), ["feature-1", "feature-0"]);
  f.el("catalog-visibility-1").click();
  assert.equal(rowSection(f, 1).hidden, true);
  assert.equal(rowSection(f, 0).hidden, false);
  assert.equal(f.el("catalog-visibility-1").textContent, "Show");
  assert.equal(f.local.getItem("vortx.web.hiddenRails.v1"), null);
  f.requests.length = 0;
  await f.load();
  assert.equal(f.requests.length, 1);
  assert.match(f.requests[0], /private-one/);
  editHome(f);
  f.el("catalog-visibility-1").click();
  await flush();
  assert.match(f.el("rail-body-1").textContent, /two/);
  assert.equal(f.requests.length, 2);
  rowSection(f, 1).querySelector(".rail-hide").click();
  assert.ok(rowSection(f, 1).hidden);
  f.local.values.set(active, "other");
  await f.load();
  assert.equal(rowSection(f, 1).hidden, false);
  assert.deepEqual(positions(f), ["feature-0", "feature-1"]);
  f.local.values.set(active, "owner");
  await f.load();
  editHome(f);
  f.el("catalog-reset").click();
  await flush();
  assert.deepEqual(positions(f), ["feature-0", "feature-1"]);
  assert.match(f.el("rail-body-1").textContent, /two/);
});

test("Dashboard BingeCat recognises exact configured installs and groups only browseable rows", async () => {
  const f = await setup(["one", "two"]);
  f.addons[0].transportUrl = "https://bingecat.com/stremio/private-one/manifest.json";
  f.addons[0].manifest.catalogs.push({ id: "search", type: "movie", extraRequired: ["search"] });
  f.addons[1].manifest.name = "BingeCat";
  f.local.values.set("vortx.web.addons.v1", JSON.stringify(f.addons.map(a => a.transportUrl)));
  await f.load();
  editHome(f);
  assert.match(f.el("catalog-bingecat").textContent, /1 search-only/);
  f.el("bingecat-group").click();
  assert.match(f.el("home-folder-0").textContent, /BingeCat/);
  assert.ok(f.el("home-folder-rows-0").contains(f.el("rail-0")));
  assert.ok(!f.el("home-folder-rows-0").contains(f.el("rail-1")));
  assert.doesNotMatch(document.body.innerHTML + JSON.stringify(savedLayout(f)), /private-one|private-two/);
  assert.equal(f.requests.length, 2);
  await f.load([f.addons[1]]);
  editHome(f);
  assert.equal(f.el("bingecat-install").getAttribute("href"), "#/addons");
});

const xpFolder = {
  id: "summer", title: "Summer", pinToTop: true,
  folders: [{ id: "comedy", title: "Comedy", sources: [{ addonId: "same", catalogId: "row", type: "movie" }] }],
};
const xpExport = JSON.stringify({ exportType: "xperienceProfile", exportVersion: 1, name: "Owner",
  config: { privateToken: "DO-NOT-COPY", collections: [xpFolder] } });

test("Xperience previews locally, needs explicit apply, and refuses ambiguous or stale profile imports", async () => {
  const f = await setup(["one", "two"]);
  await f.load();
  editHome(f);
  const preview = () => {
    f.el("xperience-text").value = xpExport;
    f.el("xperience-preview").click();
  };
  preview();
  assert.match(f.el("catalog-status").textContent, /ambiguous|match/i);
  assert.equal(savedLayout(f), undefined);
  await f.load([f.addons[0]]);
  editHome(f);
  preview();
  assert.match(f.el("xperience-summary").textContent, /Comedy/);
  assert.equal(savedLayout(f), undefined);
  f.el("xperience-cancel").click();
  assert.equal(f.el("xperience-text").value, "");
  assert.equal(savedLayout(f), undefined);
  preview();
  f.local.values.set(active, "other");
  f.el("xperience-apply").click();
  assert.equal(savedLayout(f), undefined);
  f.local.values.set(active, "owner");
  await f.load([f.addons[0]]);
  editHome(f);
  preview();
  f.el("xperience-apply").click();
  assert.match(f.el("home-folder-0").textContent, /Summer.*Comedy/);
  assert.ok(f.el("home-folder-rows-0").contains(f.el("rail-0")));
  assert.doesNotMatch(JSON.stringify(savedLayout(f)), /private-|DO-NOT-COPY|catalogId|test\.invalid/);
  assert.equal(f.requests.length, 4);
});

test("Xperience file cancellation and owner retirement cannot revive a preview", async () => {
  const f = await setup(["one"]);
  await f.load();
  editHome(f);
  const choose = (file) => {
    const field = f.el("xperience-file");
    field.files = [file];
    field.dispatchEvent(new FakeEvent("change", { bubbles: true }));
  };
  const slow = deferred();
  choose({ size: 10, arrayBuffer: () => slow.promise });
  f.el("xperience-cancel").click();
  slow.resolve(new TextEncoder().encode(xpExport));
  await flush();
  assert.ok(f.el("xperience-apply").hidden);
  choose({ size: 524289, arrayBuffer: () => assert.fail("oversized file was read") });
  assert.match(f.el("catalog-status").textContent, /512/);
  choose(new Blob([xpExport]));
  await flush();
  assert.equal(f.el("xperience-apply").hidden, false);
  const apply = f.el("xperience-apply");
  window.dispatchEvent(new Event("vortx:profile-changed"));
  apply.click();
  assert.equal(savedLayout(f), undefined);
  assert.doesNotMatch(document.body.textContent, /Comedy/);
});

test("Home layout keeps the last confirmed projection on a failed or concurrent edit", async () => {
  const f = await setup(["one", "two"]);
  await f.load();
  editHome(f);
  f.el("catalog-pin-1").click();
  const [slot] = savedLayout(f);
  f.local.fault = (op, key) => { if (op === "before-set" && key === slot) throw Error("full"); };
  f.el("catalog-visibility-1").click();
  assert.ok(!rowSection(f, 1).hidden);
  assert.match(f.el("catalog-status").textContent, /Could not save/i);
  f.local.fault = undefined;
  f.local.values.set(slot, "{future}");
  f.el("catalog-reset").click();
  assert.equal(f.local.values.get(slot), "{future}");
  assert.deepEqual(positions(f), ["feature-1", "feature-0"]);
});

test("a folder restores focus to its exact title after Detail but not after a profile change", async () => {
  const f = await setup(["one", "two"]);
  await f.load();
  editHome(f);
  f.el("folder-new").value = "Return to this";
  f.el("folder-add").click();
  f.el("catalog-folder-1").click();
  f.el("catalog-into-0").click();
  editHome(f);
  f.el("home-folder-0").click();
  f.el("rail-body-1").querySelector("a.poster").click();
  await f.load();
  assert.equal(f.el("home-folder-rows-0").hidden, false);
  assert.equal(document.activeElement, f.el("rail-body-1").querySelector("a.poster"));
  document.activeElement.click();
  f.local.values.set(active, "other");
  await f.load();
  assert.equal(f.el("home-folder-0"), null);
});

test("a search-only BingeCat installation remains accessible on a Home with no browse rows", async () => {
  const f = await setup(["one"]);
  f.addons[0].transportUrl = "https://bingecat.com/stremio/private-one/manifest.json";
  f.addons[0].manifest.catalogs = [{ type: "movie", id: "only", extra: [{ name: "search", isRequired: true }] }];
  f.local.values.set("vortx.web.addons.v1", JSON.stringify(f.addons.map(a => a.transportUrl)));
  await f.load();
  editHome(f);
  assert.equal(f.requests.length, 0);
  assert.equal(f.el("bingecat-group"), null);
  assert.equal(f.el("bingecat-search").getAttribute("href"), "#/bingecat/");
});

test("export includes only visible, safe and unique catalogue references and clears when the editor closes", async () => {
  const f = await setup(["one", "two", "three", "four"]);
  f.addons[0].manifest.id = "example.unique";
  f.addons[1].manifest.id = "example.hidden";
  f.addons[2].manifest.id = "api_key=secret";
  await f.load();
  editHome(f);
  f.el("folder-new").value = "Export me";
  f.el("folder-add").click();
  for (const i of [0, 1, 2]) {
    f.el("catalog-folder-" + i).click();
    f.el("catalog-into-0").click();
  }
  f.el("catalog-visibility-1").click();
  f.el("folder-pin-0").click();
  f.el("xperience-export").click();
  const json = f.el("xperience-output").value;
  const parsed = JSON.parse(json);
  assert.equal(parsed[0].title, "Export me");
  assert.equal(parsed[0].pinToTop, true);
  assert.deepEqual(parsed[0].folders[0].sources,
    [{ provider: "addon", addonId: "example.unique", type: "movie", catalogId: "row" }]);
  assert.doesNotMatch(json, /private-|test\.invalid|example\.hidden|secret/);
  assert.match(f.el("catalog-status").textContent, /3.*omitted/i);
  editHome(f);
  assert.equal(f.el("xperience-output").value, "");
});

test("Home preview tracks visible order, jumps to live posters and explains an empty folder", async () => {
  const f = await setup(["one", "two", "three"]);
  f.replies.set("three", { metas: [] });
  await f.load();
  editHome(f);
  f.el("catalog-pin-1").click();
  f.el("catalog-visibility-0").click();
  const preview = () => f.el("catalog-preview").querySelectorAll("button");
  assert.match(preview()[0].textContent, /two/);
  assert.doesNotMatch(f.el("catalog-preview").textContent, /one/);
  f.el("folder-new").value = "Empty but installed";
  f.el("folder-add").click();
  f.el("catalog-folder-2").click();
  f.el("catalog-into-0").click();
  assert.match(preview()[1].textContent, /Empty but installed/);
  preview()[0].click();
  assert.equal(document.activeElement, f.el("rail-body-1").querySelector("a.poster"));
  assert.ok(f.el("catalog-dashboard").hidden);
  f.el("home-folder-0").click();
  assert.match(f.el("home-folder-rows-0").textContent, /no titles/i);
  assert.equal(f.requests.length, 3);
});

test("a synced exclusion cannot disambiguate two installations for an Xperience import or an export", async () => {
  const f = await setup(["one", "two"]);
  const profiles = await import("./profiles.ts?auth-fixture=home" + realm);
  const user = session("account-a");
  seedOwned(user);
  storageEvent();
  const scope = "account." + user.account.id;
  const { nativeAddonIdentity, catalogLayoutDigest } = await import("./nativeSyncProjection.ts?auth-fixture=home" + realm);
  const entries = f.addons.map(addon => ({ addon, identity: nativeAddonIdentity(addon.transportUrl) }));
  const hidden = catalogLayoutDigest(f.addons[1].transportUrl + "|movie|row");
  const profile = { ...roster[0], main: true, binding: "bound", look: {}, settings: { disabledAddons: [] },
    catalogLayout: { order: [], hidden: [hidden] } };
  profiles.setNativeProfiles(scope, [profile]);
  f.store.setNativeAccountProjection({ scope, profiles: [profile], libraryByProfile: {}, continueByProfile: {}, watchRemovalsByProfile: {},
    addonsByProfile: { owner: entries }, addonOrderByProfile: { owner: entries.map(entry => entry.identity) } });
  await f.load();
  editHome(f);
  f.el("xperience-text").value = xpExport;
  f.el("xperience-preview").click();
  assert.ok(f.el("xperience-apply").hidden);
  f.el("folder-new").value = "Duplicate source";
  f.el("folder-add").click();
  f.el("catalog-folder-0").click();
  f.el("catalog-into-0").click();
  f.el("xperience-export").click();
  assert.equal(f.el("xperience-output").value, "");
  assert.equal(f.requests.length, 1);
  assert.equal(f.el("rail-body-1"), null);
});

test("Hide folder suppresses its reads, exposure in Home and exports without losing individual Hide choices", async () => {
  const f = await setup(["one", "two", "three"]);
  f.addons.forEach((addon, i) => { addon.manifest.id = "test." + i; });
  await f.load();
  editHome(f);
  f.el("folder-new").value = "Private folder";
  f.el("folder-add").click();
  for (const i of [0, 1]) {
    f.el("catalog-folder-" + i).click();
    f.el("catalog-into-0").click();
  }
  f.el("catalog-visibility-1").click();
  f.el("folder-visibility-0").click();
  assert.equal(f.el("folder-visibility-0").textContent, "Show folder");
  assert.equal(f.el("catalog-visibility-0").textContent, "Hide");
  assert.equal(f.el("catalog-visibility-1").textContent, "Show");
  assert.equal(document.activeElement, f.el("folder-visibility-0"));
  assert.ok(rowSection(f, 0).hidden);
  assert.ok(f.el("home-folder-0").closest("[hidden]"));
  assert.doesNotMatch(f.el("catalog-preview").textContent, /Private folder/);
  assert.equal(f.hero(), "three");
  f.el("xperience-export").click();
  assert.equal(f.el("xperience-output").value, "");
  f.requests.length = 0;
  await f.load();
  assert.equal(f.requests.length, 1);
  assert.match(f.requests[0], /private-three/);
  editHome(f);
  f.el("folder-visibility-0").click();
  await flush();
  assert.equal(rowSection(f, 0).hidden, false);
  assert.equal(rowSection(f, 1).hidden, true);
  assert.match(f.el("rail-body-0").textContent, /one/);
  assert.equal(f.requests.length, 2);
  f.el("folder-visibility-0").click();
  f.el("folder-remove-0").click();
  assert.equal(f.el("home-folder-0"), null);
  assert.equal(rowSection(f, 0).hidden, false);
  assert.ok(rowSection(f, 1).hidden);
  assert.equal(JSON.parse(savedLayout(f)[1]).hidden.length, 1);
});

test("export counts saved rows omitted by uninstallation, legacy visibility and a hidden folder exactly once", async () => {
  const f = await setup(["one", "two", "three"]);
  f.addons.forEach((addon, i) => { addon.manifest.id = "test." + i; });
  await f.load();
  editHome(f);
  f.el("folder-new").value = "Saved members";
  f.el("folder-add").click();
  for (const i of [0, 1, 2]) {
    f.el("catalog-folder-" + i).click();
    f.el("catalog-into-0").click();
  }
  f.local.values.set("vortx.web.hiddenRails.v1", JSON.stringify(["movie:row:test.1"]));
  await f.load(f.addons.slice(0, 2));
  editHome(f);
  f.el("xperience-export").click();
  assert.equal(JSON.parse(f.el("xperience-output").value)[0].folders[0].sources.length, 1);
  assert.match(f.el("catalog-status").textContent, /2.*unavailable.*omitted/i);
  f.el("folder-visibility-0").click();
  f.el("xperience-export").click();
  assert.equal(f.el("xperience-output").value, "");
  assert.match(f.el("catalog-status").textContent, /3.*omitted/i);
  assert.equal(JSON.parse(savedLayout(f)[1]).folders[0].rows.length, 3);
});

test("re-importing my Xperience export does not leave a duplicate folder or broaden a hidden row", async () => {
  const f = await setup(["one", "two"]);
  f.addons.forEach((addon, i) => { addon.manifest.id = "test." + i; });
  await f.load();
  editHome(f);
  f.el("folder-new").value = "Film";
  f.el("folder-add").click();
  for (const i of [0, 1]) {
    f.el("catalog-folder-" + i).click();
    f.el("catalog-into-0").click();
  }
  f.el("catalog-visibility-1").click();
  f.el("xperience-export").click();
  f.el("xperience-text").value = f.el("xperience-output").value;
  f.el("xperience-preview").click();
  f.el("xperience-apply").click();
  const layout = JSON.parse(savedLayout(f)[1]);
  assert.equal(layout.folders.length, 1);
  assert.equal(layout.folders[0].rows.length, 2, "unexported private member remains in place");
  assert.equal(rowSection(f, 1).hidden, true);
});

test("an Xperience import cannot reparent hidden members or trigger reads for a hidden folder", async () => {
  const f = await setup(["one", "two", "three"]);
  f.addons.forEach((addon, i) => { addon.manifest.id = "test." + i; });
  await f.load();
  editHome(f);
  f.el("folder-new").value = "Local only";
  f.el("folder-add").click();
  f.el("catalog-folder-0").click();
  f.el("catalog-into-0").click();
  f.el("folder-visibility-0").click();
  f.el("catalog-visibility-1").click();
  const original = savedLayout(f)[1];
  const preview = ids => {
    const sources = ids.map(i => ({ addonId: "test." + i, type: "movie", catalogId: "row" }));
    f.el("xperience-text").value = JSON.stringify([{ id: "new", title: "Different",
      folders: [{ id: "other", title: "Different", sources }] }]);
    f.el("xperience-preview").click();
  };
  preview([0, 1]);
  assert.equal(f.el("xperience-apply").hidden, true, "hide changes in this session apply to the next preview");
  assert.match(f.el("catalog-status").textContent, /visible/i);
  f.el("xperience-apply").click();
  assert.equal(savedLayout(f)[1], original);

  f.requests.length = 0;
  await f.load();
  editHome(f);
  preview([0, 1, 2]);
  assert.match(f.el("xperience-summary").textContent, /1 matching row.*Skipped 2.*hidden/);
  f.el("xperience-apply").click();
  await flush();
  const layout = JSON.parse(savedLayout(f)[1]);
  assert.deepEqual(layout.folders[0], JSON.parse(original).folders[0]);
  assert.equal(layout.folders[1].rows.length, 1);
  assert.equal(rowSection(f, 0).hidden, true);
  assert.equal(rowSection(f, 1).hidden, true);
  assert.equal(rowSection(f, 2).hidden, false);
  assert.equal(f.requests.length, 1);
  assert.match(f.requests[0], /private-three/);
  f.el("folder-visibility-0").click();
  await flush();
  assert.equal(f.requests.length, 2, "only an explicit show can re-enable this folder");
  assert.match(f.requests[1], /private-one/);
});

test("deleting a local secondary forgets only that viewer's layout and preserves other account bindings", async () => {
  const f = await setup(["one"]);
  const profiles = await import("./profiles.ts?auth-fixture=home" + realm);
  const { canonicalJSONHashSync } = await import("./nativeProfileEvents.ts?auth-fixture=home" + realm);
  const key = (account, user, binding) => "vortx.web.catalog-layout.v1." +
    canonicalJSONHashSync([account, user, binding], "home-viewer-v1");
  const local = key(null, "other", null);
  const others = [key(null, "owner", null), key("account-a", "other", null), key("account-a", "other", "bound")];
  for (const slot of [local, ...others]) f.local.values.set(slot, "present");
  profiles.deleteProfile("other");
  assert.equal(f.local.getItem(local), null);
  for (const slot of others) assert.equal(f.local.getItem(slot), "present");
});

const genrePicks = f => f.el("catalog-list").querySelectorAll("[data-genre-choice]");
function chooseGenre(f, i, value) {
  f.el("catalog-genre-" + i).click();
  const option = genrePicks(f).find(button => button.textContent === value);
  assert.ok(option, value);
  option.click();
}

test("Home genre choices use the installed values, follow the row into a folder and keep literal None across pages and export", async () => {
  const f = await setup(["one", "two"]);
  f.addons[1].manifest.id = "another";
  const row = f.addons[0].manifest.catalogs[0];
  row.extra = [{ name: "genre", options: ["Drama & Comedy", "None", "None", "private-two", "token=bad", "", "\ud801"] }, { name: "skip" }];
  f.replies.set("None", { metas: [item("selected")] });
  f.replies.set("None&skip=1", { metas: [item("continued")] });
  await f.load();
  editHome(f);
  f.el("catalog-pin-0").click();
  f.el("folder-new").value = "Movie night";
  f.el("folder-add").click();
  f.el("catalog-folder-0").click();
  f.el("catalog-into-0").click();
  f.el("catalog-genre-0").click();
  assert.ok(f.el("catalog-genre-0").getAttribute("aria-label").includes("one"));
  assert.deepEqual(genrePicks(f).map(b => b.textContent), ["Drama & Comedy", "None"]);
  assert.equal(document.activeElement, genrePicks(f)[0]);
  document.activeElement.dispatchEvent(new FakeEvent("keydown", { key: "Escape", bubbles: true }));
  assert.equal(document.activeElement, f.el("catalog-genre-0"));
  assert.equal(genrePicks(f).length, 0);
  assert.equal(f.el("catalog-dashboard").hidden, false);
  assert.equal(f.requests.length, 2);
  chooseGenre(f, 0, "None");
  await flush();
  assert.deepEqual(f.requests.slice(2), ["https://test.invalid/private-one/catalog/movie/row/genre=None.json"]);
  const { redirect, cache, credentials, referrerPolicy } = f.reads.at(-1);
  assert.deepEqual([redirect, cache, credentials, referrerPolicy], ["error", "no-store", "omit", "no-referrer"]);
  assert.equal(document.activeElement, f.el("catalog-genre-0"));
  assert.ok(f.el("home-folder-rows-0").hidden);
  assert.match(f.el("home-folder-0").textContent, /None/);
  assert.match(f.el("rail-body-0").textContent, /selected/);
  assert.equal(f.el("catalog-pin-0").getAttribute("aria-pressed"), "true");
  f.el("xperience-export").click();
  const raw = f.el("xperience-output").value;
  assert.deepEqual(JSON.parse(raw)[0].folders[0].sources, [{ provider: "addon", addonId: "same", type: "movie", catalogId: "row", genre: "None" }]);
  assert.doesNotMatch(raw + savedLayout(f)[1], /private-|test\.invalid|token=/);
  f.el("catalog-done").click();
  f.el("home-folder-0").click();
  const body = f.el("rail-body-0");
  assert.equal(document.activeElement, body.querySelector("a.poster"));
  body.querySelector(".catalog-more").click();
  await flush();
  assert.match(f.requests.at(-1), /genre=None&skip=1\.json$/);
  assert.match(body.textContent, /continued/);
  editHome(f);
  f.el("catalog-genre-0").click();
  assert.equal(genrePicks(f)[1].getAttribute("aria-pressed"), "true");
  f.el("catalog-clear-0").click();
  await flush();
  assert.equal(f.el("home-folder-rows-0").hidden, false);
  assert.match(body.textContent, /one/);
  assert.doesNotMatch(body.textContent, /continued|selected/);
  assert.deepEqual(Object.values(JSON.parse(savedLayout(f)[1]).genres), []);
  f.el("xperience-text").value = raw;
  f.el("xperience-preview").click();
  assert.match(f.el("xperience-summary").textContent, /None/);
  f.el("xperience-apply").click();
  await flush();
  assert.match(body.textContent, /selected/);
  assert.equal(JSON.parse(savedLayout(f)[1]).folders.length, 1);
});

test("Home genre edits and clearing a withdrawn option cannot unhide a row or a folder", async () => {
  const f = await setup(["one"]);
  const def = f.addons[0].manifest.catalogs[0];
  def.extra = [{ name: "genre", options: ["Drama", "Mystery"] }];
  f.replies.set("Drama", { metas: [item("selected")] });
  await f.load();
  editHome(f);
  f.el("folder-new").value = "Hidden";
  f.el("folder-add").click();
  f.el("catalog-folder-0").click();
  f.el("catalog-into-0").click();
  f.el("folder-visibility-0").click();
  f.requests.length = 0;
  chooseGenre(f, 0, "Drama");
  await flush();
  assert.equal(f.requests.length, 0);
  await f.load();
  assert.equal(f.requests.length, 0);
  editHome(f);
  f.el("folder-visibility-0").click();
  await flush();
  assert.equal(f.requests.length, 1);
  assert.match(f.requests[0], /genre=Drama/);
  def.extra[0].options = [];
  f.requests.length = 0;
  await f.load();
  editHome(f);
  assert.ok(rowSection(f, 0).hidden);
  assert.match(f.el("catalog-list").textContent, /unavailable/i);
  f.el("catalog-visibility-0").click();
  f.el("catalog-genre-0").click();
  assert.equal(genrePicks(f).length, 0);
  assert.equal(f.el("catalog-custom-0"), null);
  f.el("catalog-clear-0").click();
  assert.equal(f.el("catalog-genre-0"), null);
  assert.ok(rowSection(f, 0).hidden);
  assert.equal(f.requests.length, 0);
  f.el("catalog-visibility-0").click();
  await flush();
  assert.equal(f.requests.length, 1);
  assert.doesNotMatch(f.requests[0], /genre=/);
});

test("Home genre controls require an explicit optional extra, resource and current installation, even for text entry", async () => {
  const f = await setup(["one", "two", "three", "four"]);
  delete f.addons[1].manifest.catalogs[0].extraSupported;
  f.addons[2].manifest.resources = [{ name: "catalog", types: ["series"] }];
  f.addons[3].manifest.catalogs[0].extra = [{ name: "genre", options: [] }];
  f.addons[1].manifest.catalogs.push({ type: "movie", id: "needsBoth", extraRequired: ["genre", "search"] });
  await f.load();
  editHome(f);
  for (const i of [1, 2, 3, 4]) assert.equal(f.el("catalog-genre-" + i), null);
  f.requests.length = 0;
  f.el("catalog-genre-0").click();
  const input = f.el("catalog-custom-0");
  assert.equal(document.activeElement, input);
  for (const value of ["", "private-two", "auth=problem", "https://test.invalid", "search?token=bad", "name@example.invalid"]) {
    input.value = value;
    f.el("catalog-applygenre-0").click();
    assert.equal(savedLayout(f), undefined);
    assert.equal(f.requests.length, 0);
  }
  input.value = "Drama & Comedy";
  f.replies.set("Drama%20%26%20Comedy", { metas: [item("edited")] });
  f.el("catalog-applygenre-0").click();
  await flush();
  assert.equal(f.requests.length, 1);
  assert.match(f.requests[0], /private-one\/catalog\/movie\/row\/genre=Drama%20%26%20Comedy\.json$/);
  const old = savedLayout(f)[1];
  f.el("catalog-genre-0").click();
  f.el("catalog-custom-0").value = "None";
  f.local.values.set(active, "other");
  f.el("catalog-applygenre-0").click();
  assert.equal(savedLayout(f)[1], old);
  f.requests.length = 0;
  await f.load();
  assert.ok(f.requests.every(url => !url.includes("genre=")));
  f.local.values.set(active, "owner");
  f.requests.length = 0;
  await f.load([f.addons[1]]);
  assert.equal(f.requests.length, 1);
  assert.doesNotMatch(f.requests[0], /genre=/, "a different installation with the same manifest ID never inherits a filter");
});

test("switching genres cancels stale pages and hiding retires an active page before it can publish", async () => {
  const f = await setup(["one"]);
  const def = f.addons[0].manifest.catalogs[0];
  def.extra = [{ name: "genre", options: ["Drama", "Mystery"] }, { name: "skip" }];
  const slow = deferred(), more = deferred();
  f.replies.set("Drama", slow.promise);
  f.replies.set("Mystery", { metas: [item("second")] });
  f.replies.set("Mystery&skip=1", more.promise);
  await f.load();
  editHome(f);
  chooseGenre(f, 0, "Drama");
  const pending = f.reads.at(-1).signal;
  chooseGenre(f, 0, "Mystery");
  assert.ok(pending.aborted);
  slow.resolve({ metas: [item("stale")] });
  await flush();
  const body = f.el("rail-body-0");
  assert.match(body.textContent, /second/);
  assert.doesNotMatch(body.textContent, /stale/);
  body.querySelector(".catalog-more").click();
  const page = f.reads.at(-1).signal;
  f.el("catalog-visibility-0").click();
  assert.ok(page.aborted);
  more.resolve({ metas: [item("late")] });
  await flush();
  f.el("catalog-visibility-0").click();
  await flush();
  assert.doesNotMatch(body.textContent, /late/);
  f.replies.set("Mystery&skip=1", { metas: [item("fresh")] });
  body.querySelector(".catalog-more").click();
  await flush();
  assert.match(body.textContent, /fresh/);
  const [key, raw] = savedLayout(f);
  f.local.values.set(key, JSON.stringify({ ...JSON.parse(raw), hidden: Object.keys(JSON.parse(raw).genres) }));
  const before = f.requests.length;
  body.querySelector(".catalog-more").click();
  assert.equal(f.requests.length, before, "a pending cross-tab hide cannot send another page");
});

test("Home genre choices reject withdrawn or replaced grants before dispatch and fence profile retirement", async () => {
  const f = await setup(["one"]);
  const def = f.addons[0].manifest.catalogs[0];
  def.extra = [{ name: "genre", options: ["Drama"] }];
  await f.load();
  editHome(f);
  f.el("catalog-genre-0").click();
  def.extra[0].options = ["Mystery"];
  genrePicks(f)[0].click();
  assert.equal(f.requests.length, 1);
  assert.equal(savedLayout(f), undefined);
  assert.match(f.el("catalog-status").textContent, /unavailable|changed/i);
  await f.load();
  editHome(f);
  f.el("catalog-genre-0").click();
  f.addons[0].manifest.catalogs = [{ ...def }];
  genrePicks(f)[0].click();
  assert.equal(f.requests.length, 2);
  assert.equal(savedLayout(f), undefined);
  await f.load();
  editHome(f);
  const slow = deferred();
  f.replies.set("Mystery", slow.promise);
  chooseGenre(f, 0, "Mystery");
  const signal = f.reads.at(-1).signal;
  f.local.values.set(active, "other");
  window.dispatchEvent(new Event("vortx:profile-changed"));
  assert.ok(signal.aborted);
  slow.resolve({ metas: [item("stale")] });
  await flush();
  assert.equal(f.el("catalog-dashboard"), null);
  assert.equal(f.el("home-catalogs"), null);
});

test("Xperience preview and an in-flight Home read cannot outlive the advertised genre", async () => {
  const f = await setup(["one"]);
  const def = f.addons[0].manifest.catalogs[0];
  const extra = { name: "genre", options: ["Drama"] };
  def.extra = [extra];
  await f.load();
  editHome(f);
  f.el("xperience-text").value = JSON.stringify([xpFolder]).replace('"type":"movie"', '"type":"movie","genre":"Drama"');
  f.el("xperience-preview").click();
  assert.equal(f.el("xperience-apply").hidden, false);
  extra.options = [];
  f.el("xperience-apply").click();
  assert.equal(savedLayout(f), undefined);
  assert.match(f.el("catalog-status").textContent, /changed|unavailable/i);
  assert.equal(f.requests.length, 1);
  extra.options = ["Drama"];
  await f.load();
  editHome(f);
  const slow = deferred();
  f.replies.set("Drama", slow.promise);
  chooseGenre(f, 0, "Drama");
  extra.options = [];
  slow.resolve({ metas: [item("withdrawn")] });
  await flush();
  assert.doesNotMatch(f.el("rail-body-0").textContent, /withdrawn/);
  assert.ok(rowSection(f, 0).hidden);
  assert.match(f.el("catalog-list").textContent, /unavailable/i);
  f.el("catalog-genre-0").click();
  f.el("catalog-clear-0").click();
  await flush();
  assert.match(f.el("rail-body-0").textContent, /one/);
});

test("genre-required Home rows start dormant and only an explicit genre selection or confirmed preview enables them", async () => {
  const f = await setup(["one"]);
  const def = f.addons[0].manifest.catalogs[0];
  def.extra = [{ name: "genre", options: ["Mystery", "None"], isRequired: true }, { name: "skip" }];
  f.addons[0].manifest.catalogs.push({ type: "series", id: "mixed", extraRequired: ["genre", "search"] });
  f.replies.set("None", { metas: [item("specific")] });
  f.replies.set("None&skip=1", { metas: [item("specific-next")] });
  await f.load();
  assert.equal(f.requests.length, 0);
  assert.match(f.el("home-catalogs").textContent, /genre.*Home layout/i);
  editHome(f);
  assert.equal(f.el("catalog-genre-1"), null, "genre cannot fill a required search");
  assert.match(f.el("catalog-label-0").textContent, /choose a genre/i);
  f.el("xperience-text").value = JSON.stringify([xpFolder]);
  f.el("xperience-preview").click();
  assert.equal(f.el("xperience-apply").hidden, true, "a missing required genre is never imported");
  chooseGenre(f, 0, "None");
  await flush();
  assert.equal(f.requests.length, 1);
  assert.match(f.requests[0], /genre=None\.json$/);
  const body = f.el("rail-body-0");
  assert.match(body.textContent, /specific/);
  body.querySelector(".catalog-more").click();
  await flush();
  assert.match(body.textContent, /specific-next/);
  f.el("folder-new").value = "On demand";
  f.el("folder-add").click();
  f.el("catalog-folder-0").click();
  f.el("catalog-into-0").click();
  f.el("xperience-export").click();
  const raw = f.el("xperience-output").value;
  assert.equal(JSON.parse(raw)[0].folders[0].sources[0].genre, "None");
  f.el("catalog-genre-0").click();
  f.el("catalog-clear-0").click();
  assert.ok(rowSection(f, 0).hidden);
  assert.equal(f.requests.length, 2);
  f.el("xperience-export").click();
  assert.equal(f.el("xperience-output").value, "", "an unconfigured required genre has no portable broad form");
  f.el("xperience-text").value = raw;
  f.el("xperience-preview").click();
  assert.equal(f.requests.length, 2);
  f.el("xperience-apply").click();
  await flush();
  assert.equal(f.requests.length, 3);
  assert.match(body.textContent, /specific/);
  f.el("catalog-reset").click();
  assert.ok(rowSection(f, 0).hidden);
  assert.equal(f.requests.length, 3);
  assert.ok(f.requests.every(url => url.includes("genre=None")));
});

test("Home stops a buffered page if its genre is withdrawn and discloses the missing grant without exposing hidden rows", async () => {
  const f = await setup(["one"]);
  const extra = { name: "genre", options: ["Drama"] };
  f.addons[0].manifest.catalogs[0].extra = [extra];
  f.replies.set("Drama", { metas: Array.from({ length: 40 }, (_, i) => item("film-" + i)) });
  await f.load();
  editHome(f);
  chooseGenre(f, 0, "Drama");
  await flush();
  f.el("catalog-done").click();
  const body = f.el("rail-body-0");
  assert.equal(body.querySelectorAll("a.poster").length, 30);
  extra.options = [];
  body.querySelector(".catalog-more").click();
  await flush();
  assert.ok(rowSection(f, 0).hidden);
  assert.match(f.el("home-catalogs").textContent, /genre.*Home layout/i);
  editHome(f);
  f.el("catalog-visibility-0").click();
  assert.equal(f.el("home-genre-notice"), null);
  assert.equal(f.requests.length, 2);
});

test("opted-in Top Picks never starts or finishes a genre read through a hidden Home folder", async () => {
  const f = await setup(["one"]);
  f.store.toggleLibrary(item("seed"));
  const slow = deferred();
  f.replies.set("seed", slow.promise);
  f.replies.set("Drama", { metas: [item("from-hidden")] });
  await f.load();
  editHome(f);
  f.el("folder-new").value = "Private";
  f.el("folder-add").click();
  f.el("catalog-folder-0").click();
  f.el("catalog-into-0").click();
  f.enable();
  await flush();
  assert.match(f.requests.at(-1), /\/meta\//);
  f.el("folder-visibility-0").click();
  slow.resolve({ meta: { ...item("seed"), genres: ["Drama"] } });
  await flush();
  assert.ok(f.requests.every(url => !url.includes("genre=")));
  assert.deepEqual(f.picks(), []);
  f.requests.length = 0;
  await f.load();
  await flush();
  assert.equal(f.requests.length, 0);
});

test("Home does not send a general request if a saved filtered layout cannot be read", async () => {
  const f = await setup(["one"]);
  const def = f.addons[0].manifest.catalogs[0];
  def.extra = [{ name: "genre", options: ["Drama"] }];
  await f.load();
  editHome(f);
  chooseGenre(f, 0, "Drama");
  await flush();
  const [slot, original] = savedLayout(f);
  f.requests.length = 0;
  f.local.fault = (stage, key) => { if (stage === "get" && key === slot) throw new Error("unreadable"); };
  await f.load();
  assert.equal(f.requests.length, 0);
  assert.match(document.body.textContent, /reload home/i);
  f.local.fault = undefined;
  f.local.values.set(slot, original.slice(0, -1));
  await f.load();
  assert.equal(f.requests.length, 0);
  assert.match(document.body.textContent, /reload home/i);
  assert.equal(savedLayout(f)[1], original.slice(0, -1));
  f.local.values.set(slot, original);
  await f.load();
  assert.equal(f.requests.length, 1);
  assert.match(f.requests[0], /genre=Drama\.json$/);
});

test("a required genre remains clearable after the entire option list is withdrawn", async () => {
  const f = await setup(["one"]);
  const extra = { name: "genre", isRequired: true, options: ["Comedy"] };
  f.addons[0].manifest.catalogs[0].extra = [extra];
  await f.load();
  editHome(f);
  chooseGenre(f, 0, "Comedy");
  await flush();
  extra.options = [];
  await f.load();
  editHome(f);
  assert.match(f.el("catalog-list").textContent, /unavailable/i);
  f.el("catalog-genre-0").click();
  f.el("catalog-clear-0").click();
  assert.deepEqual(Object.values(JSON.parse(savedLayout(f)[1]).genres), []);
  assert.equal(f.el("catalog-genre-0"), null);
  assert.match(f.el("catalog-list").textContent, /unavailable/i);
  assert.equal(f.requests.length, 1);
});

test("hiding the final Home row cancels an in-flight Top Picks catalogue as well as its own pages", async () => {
  const f = await setup(["one"]);
  f.store.toggleLibrary(item("seed"));
  f.replies.set("seed", { meta: { ...item("seed"), genres: ["Drama"] } });
  const held = deferred();
  f.replies.set("Drama", held.promise);
  await f.load();
  f.enable();
  await flush();
  assert.match(f.requests.at(-1), /genre=Drama/);
  const request = f.reads.at(-1).signal;
  editHome(f);
  f.el("catalog-visibility-0").click();
  f.el("catalog-visibility-0").click();
  held.resolve({ metas: [item("stale")] });
  await flush();
  assert.ok(request.aborted);
  assert.deepEqual(f.picks(), []);
});

test("an open genre field accepts a deliberate Enter and rejects a late page from a changed manifest", async () => {
  const f = await setup(["one"]);
  const held = deferred();
  f.replies.set("Drama", held.promise);
  await f.load();
  editHome(f);
  f.el("catalog-genre-0").click();
  const input = f.el("catalog-custom-0");
  input.value = "Drama";
  for (const flags of [{ isComposing: true }, { repeat: true }]) {
    input.dispatchEvent(new FakeEvent("keydown", { bubbles: true, key: "Enter", ...flags }));
    assert.equal(savedLayout(f), undefined);
  }
  input.dispatchEvent(new FakeEvent("keydown", { bubbles: true, key: "Enter" }));
  assert.match(f.requests.at(-1), /genre=Drama/);
  f.addons[0].manifest.id = "replacement";
  held.resolve({ metas: [item("outdated")] });
  await flush();
  assert.doesNotMatch(f.el("rail-body-0").textContent, /outdated/);
  assert.ok(rowSection(f, 0).hidden);
  assert.match(f.el("catalog-list").textContent, /unavailable/i);
});

test("unloaded and disabled configurations cannot provide genres, including through a preview or a saved selection", async () => {
  const f = await setup(["one", "two", "three"]);
  const profiles = await import("./profiles.ts?auth-fixture=home" + realm);
  const { nativeAddonIdentity } = await import("./nativeSyncProjection.ts?auth-fixture=home" + realm);
  const user = session("account-a");
  seedOwned(user);
  storageEvent();
  const scope = "account." + user.account.id;
  const options = ["private-two", "private-three", "safe", "private-query"];
  f.addons[0].manifest.catalogs[0].extra = [{ name: "genre", options }];
  f.addons[1].transportUrl += "?option=private-query";
  const entries = f.addons.map(addon => ({ addon, identity: nativeAddonIdentity(addon.transportUrl) }));
  const profile = { ...roster[0], main: true, binding: "bound", look: {},
    settings: { disabledAddons: [f.addons[2].transportUrl] } };
  profiles.setNativeProfiles(scope, [profile]);
  f.store.setNativeAccountProjection({ scope, profiles: [profile], libraryByProfile: {}, continueByProfile: {}, watchRemovalsByProfile: {},
    addonsByProfile: { owner: entries }, addonOrderByProfile: { owner: entries.map(entry => entry.identity) } });
  const load = () => f.load([f.addons[0], f.addons[2]]);
  await load();
  editHome(f);
  f.el("catalog-genre-0").click();
  assert.deepEqual(genrePicks(f).map(button => button.textContent), ["safe"]);
  assert.equal(f.el("catalog-genre-1"), null);
  for (const value of options.filter(value => value !== "safe")) {
    f.el("xperience-text").value = JSON.stringify([xpFolder]).replace('"type":"movie"', '"type":"movie","genre":"' + value + '"');
    f.el("xperience-preview").click();
    assert.ok(f.el("xperience-apply").hidden);
  }
  assert.equal(savedLayout(f), undefined);
  assert.equal(f.requests.length, 1);
  f.el("folder-new").value = "Weekend";
  f.el("folder-add").click();
  f.el("catalog-folder-0").click();
  f.el("catalog-into-0").click();
  const [slot, raw] = savedLayout(f);
  const saved = JSON.parse(raw);
  saved.genres = { [saved.folders[0].rows[0]]: "private-two" };
  f.local.values.set(slot, JSON.stringify(saved));
  await load();
  assert.equal(f.requests.length, 1);
  editHome(f);
  f.el("xperience-export").click();
  assert.equal(f.el("xperience-output").value, "");
  assert.doesNotMatch(f.el("catalog-list").textContent, /private-two/);
});

test("a cross-tab hide blocks a fresh export and cancels an already prepared download or clipboard copy", async () => {
  const f = await setup(["one"]);
  await f.load();
  editHome(f);
  f.el("folder-new").value = "Local";
  f.el("folder-add").click();
  f.el("catalog-folder-0").click();
  f.el("catalog-into-0").click();
  const [slot, raw] = savedLayout(f);
  const saved = JSON.parse(raw);
  const hidden = JSON.stringify({ ...saved, hidden: [saved.folders[0].id] });
  for (const [id, event] of [["xperience-export", "click"], ["xperience-download", "click"], ["xperience-output", "copy"]]) {
    f.local.values.set(slot, raw);
    f.el("xperience-export").click();
    assert.match(f.el("xperience-output").value, /Local/);
    f.local.values.set(slot, hidden);
    const stale = new FakeEvent(event, { bubbles: true });
    f.el(id).dispatchEvent(stale);
    assert.equal(f.el("xperience-output").value, "", id);
    assert.equal(f.el("xperience-download").getAttribute("href"), null);
    assert.ok(f.el("xperience-export-panel").hidden);
    assert.match(f.el("catalog-status").textContent, /changed|reload/i);
    if (id !== "xperience-export") assert.ok(stale.defaultPrevented);
  }
});

test("a prepared export checks legacy visibility and refreshed genre grants before sharing", async () => {
  const f = await setup(["one"]);
  const extra = { name: "genre", options: ["Drama"] };
  f.addons[0].manifest.catalogs[0].extra = [extra];
  await f.load();
  editHome(f);
  chooseGenre(f, 0, "Drama");
  await flush();
  f.el("folder-new").value = "Local";
  f.el("folder-add").click();
  f.el("catalog-folder-0").click();
  f.el("catalog-into-0").click();
  f.el("xperience-export").click();
  assert.match(f.el("xperience-output").value, /Drama/);
  f.local.values.set("vortx.web.hiddenRails.v1", JSON.stringify(["movie:row:same"]));
  f.el("xperience-download").click();
  assert.equal(f.el("xperience-output").value, "");
  f.el("xperience-export").click();
  assert.equal(f.el("xperience-output").value, "");
  f.local.values.delete("vortx.web.hiddenRails.v1");
  f.el("xperience-export").click();
  assert.match(f.el("xperience-output").value, /Drama/);
  extra.options = [];
  const copy = new FakeEvent("copy", { bubbles: true });
  f.el("xperience-output").dispatchEvent(copy);
  assert.ok(copy.defaultPrevented);
  assert.equal(f.el("xperience-output").value, "");
});

test("Home buffers belong to the exact manifest that provided the first thirty cards", async () => {
  const f = await setup(["one"]);
  f.addons[0].manifest.catalogs[0].extra = [{ name: "genre", options: ["Drama"] }];
  f.replies.set("Drama", { metas: Array.from({ length: 40 }, (_, i) => item("title-" + i)) });
  await f.load();
  editHome(f);
  chooseGenre(f, 0, "Drama");
  await flush();
  const body = f.el("rail-body-0");
  assert.equal(body.querySelectorAll("a.poster").length, 30);
  f.addons[0].manifest.id = "replacement";
  body.querySelector(".catalog-more").click();
  await flush();
  assert.equal(body.querySelectorAll("a.poster").length, 30);
  assert.ok(rowSection(f, 0).hidden);
  assert.ok(f.el("home-genre-notice"));
  assert.equal(f.requests.length, 2);
});

test("an unrelated visible sibling cannot revive recommendations after a hide and show or a new genre", async () => {
  for (const mode of ["hide", "genre"]) {
    const f = await setup(["one", "two"]);
    f.store.toggleLibrary(item("seed"));
    f.replies.set("seed", { meta: { ...item("seed"), genres: ["Drama"] } });
    const held = deferred();
    f.replies.set("Drama", held.promise);
    await f.load();
    f.enable();
    await flush();
    assert.match(f.requests.at(-1), /private-one.*genre=Drama/);
    const pending = f.reads.at(-1).signal;
    editHome(f);
    if (mode === "hide") {
      f.el("catalog-visibility-0").click();
      f.el("catalog-visibility-0").click();
    } else {
      f.el("catalog-genre-0").click();
      f.el("catalog-custom-0").value = "Mystery";
      f.el("catalog-applygenre-0").click();
      await flush();
    }
    held.resolve({ metas: [item("stale")] });
    await flush();
    assert.ok(pending.aborted);
    assert.deepEqual(f.picks(), []);
  }
});

test("Xperience applies an advertised genre to every page, exports it and refuses to widen a revoked filter", async () => {
  const f = await setup(["one"]);
  const def = f.addons[0].manifest.catalogs[0];
  def.extra = [{ name: "genre", options: ["Drama & Comedy", "None"] }, { name: "skip" }];
  f.replies.set("Drama%20%26%20Comedy", { metas: [item("narrow")] });
  f.replies.set("Drama%20%26%20Comedy&skip=1", { metas: [item("later")] });
  await f.load();
  editHome(f);
  const raw = JSON.stringify([xpFolder]).replace('"type":"movie"', '"type":"movie","genre":"Drama & Comedy"');
  f.el("xperience-text").value = raw;
  f.el("xperience-preview").click();
  assert.match(f.el("xperience-summary").textContent, /Drama & Comedy/);
  assert.equal(f.requests.length, 1);
  f.el("xperience-apply").click();
  await flush();
  assert.match(f.requests.at(-1), /genre=Drama%20%26%20Comedy\.json$/);
  assert.match(f.el("rail-body-0").textContent, /narrow/);
  assert.doesNotMatch(f.el("rail-body-0").textContent, /one/);
  f.el("rail-body-0").querySelector(".catalog-more").click();
  await flush();
  assert.match(f.requests.at(-1), /genre=Drama%20%26%20Comedy&skip=1\.json$/);
  assert.match(f.el("rail-body-0").textContent, /later/);
  f.el("xperience-export").click();
  assert.equal(JSON.parse(f.el("xperience-output").value)[0].folders[0].sources[0].genre, "Drama & Comedy");
  f.requests.length = 0;
  await f.load();
  assert.equal(f.requests.length, 1);
  assert.match(f.requests[0], /genre=Drama%20%26%20Comedy/);
  f.addons[0].manifest.catalogs.push({ ...def });
  f.requests.length = 0;
  await f.load();
  assert.equal(f.requests.some(url => !url.includes("genre=")), false, "a repeated manifest row cannot widen a saved filter");
  f.addons[0].manifest.catalogs.pop();
  def.extra[0].options = ["Western"];
  f.requests.length = 0;
  await f.load();
  assert.equal(f.requests.length, 0, "a revoked genre never falls through to the unfiltered route");
  editHome(f);
  assert.match(f.el("catalog-list").textContent, /unavailable/i);
  f.el("xperience-export").click();
  assert.equal(f.el("xperience-output").value, "");
  f.el("catalog-reset").click();
  await flush();
  assert.equal(f.requests.length, 1);
  assert.doesNotMatch(f.requests[0], /genre=/);
  assert.match(f.el("rail-body-0").textContent, /one/);
});

async function watchedHome() {
  const f = await setup(["one"]);
  const { Locks } = await import("./auth-adoption.fixtures.mjs");
  Object.defineProperty(globalThis, "navigator", { configurable: true, value: { locks: new Locks() } });
  const history = f.store.openWatchHistory("owner");
  await history.record(true);
  const end = (id, seconds, episode, title = id) => history.complete({
    type: episode ? "series" : "movie", metaId: id, videoId: episode ? id + ":1:" + episode : id, title,
    watchedAt: new Date(Date.now() - seconds * 1000).toISOString(), watched: true,
    offsetMs: 0, durationMs: 100000, timesWatched: 1,
  }, () => true);
  return { ...f, history, end };
}
const visiblePosters = parent => parent.querySelectorAll("a.poster:not([hidden])").map(a => a.getAttribute("title"));
const viewingTitle = (f, id) => f.el(id)?.closest(".rail-section");

test("Watched on Home preserves exact cards and current plays through folder moves, modes and reset", async () => {
  const f = await watchedHome();
  await f.end("tt100", 45);
  await f.end("tt200", 40, 1);
  await f.end("tt300", 35);
  f.store.recordProgress(item("tt300"), 10, 100);
  f.replies.set("one", { metas: [
    item("tt100", "Finished"), { ...item("tt100", "Same ID"), type: "series" },
    { ...item("tt200", "Another episode"), type: "series" }, item("tt300", "Rewatch"), item("tt400", "New"),
  ] });
  const before = f.local.writes.length;
  await f.load();
  const row = f.el("rail-body-0"), card = row.querySelector("a.poster");
  const resume = viewingTitle(f, "rail-cw").querySelector("a.poster");
  const original = ["Finished", "Same ID", "Another episode", "Rewatch", "New"];
  assert.deepEqual(visiblePosters(row), original);
  assert.equal(f.local.writes.length, before, "reading Home made no edit");
  editHome(f);
  assert.equal(f.el("home-watch-show")?.getAttribute("aria-pressed"), "true");
  f.el("folder-new").value = "Films";
  f.el("folder-add").click();
  f.el("catalog-folder-0").click();
  f.el("catalog-into-0").click();
  f.el("home-watch-dim").focus();
  f.el("home-watch-dim").click();
  assert.equal(document.activeElement, f.el("home-watch-dim"));
  assert.ok(viewingTitle(f, "rail-cw").querySelector("a.poster") === resume, "dimming preserves the mounted Continue Watching rail");
  assert.equal(row.querySelectorAll(".home-watched").length, 1);
  assert.ok(card.querySelector('[aria-label="Watched"]'));
  assert.ok(card.querySelector(".poster-saved"));
  assert.deepEqual(visiblePosters(row), original);
  assert.doesNotMatch(f.board.posterCard(item("tt100")), /home-watched|aria-label="Watched"/,
    "shared Search, Library and Detail posters stay untouched");
  f.el("home-watch-hide").click();
  assert.deepEqual(visiblePosters(row), original.slice(1));
  assert.equal(row.closest(".home-folder-rows"), f.el("home-folder-rows-0"));
  editHome(f);
  f.el("home-folder-0").click();
  assert.equal(document.activeElement.getAttribute("title"), "Same ID");
  editHome(f);
  f.el("home-watch-show").click();
  assert.equal(row.querySelector("a.poster"), card);
  assert.equal(card.querySelector('[aria-label="Watched"]'), null);
  f.el("home-watch-hide").click();
  f.el("catalog-reset").click();
  assert.deepEqual(visiblePosters(row), original);
  assert.equal(f.el("home-watch-show").getAttribute("aria-pressed"), "true");
  assert.equal(f.requests.length, 1);
});

test("Split Continue Watching uses the same folded order, links, remove controls and progress, including other types", async () => {
  const f = await setup([]);
  const play = (id, type, updatedAt, resumeId = id) =>
    ({ ...item(id), type, updatedAt, resumeId, position: 25, duration: 100 });
  f.local.values.set("vortx.web.cw.v1", JSON.stringify([play("m1", "movie", 1), play("m2", "movie", 2),
    play("s1", "series", 3, "s1:1:1"), play("s2", "series", 4, "s2:1:1"),
    play("s1", "series", 5, "s1:1:2"), play("extra", "channel", 6)]));
  await f.load();
  const combined = ["extra", "s1", "s2", "m2", "m1"];
  assert.deepEqual(visiblePosters(viewingTitle(f, "rail-cw")), combined);
  editHome(f);
  assert.ok(f.el("home-cw-split"));
  f.el("home-cw-split").click();
  assert.equal(f.el("rail-cw"), null);
  const rows = () => document.body.querySelectorAll(".rail-title").filter(node => node.id.startsWith("rail-cw"));
  assert.deepEqual(rows().map(node => node.textContent),
    ["Continue Watching · Movies", "Continue Watching · Series", "Continue Watching · Other"]);
  assert.deepEqual(rows().map(node => visiblePosters(node.closest(".rail-section"))), [["m2", "m1"], ["s1", "s2"], ["extra"]]);
  const series = viewingTitle(f, "rail-cw-series");
  assert.equal(series.querySelector("a.poster").getAttribute("href"), "#/detail/series/s1");
  assert.equal(series.querySelector(".cw-progress span").getAttribute("style"), "width:25%");
  assert.equal(series.querySelector('[data-kind="cw"]').dataset.id, "s1");
  f.store.clearProgress("extra");
  assert.equal(f.el("rail-cw-other"), null);
  await f.load();
  assert.equal(f.el("rail-cw-other"), null);
  assert.equal(f.el("home-cw-split").getAttribute("aria-pressed"), "true");
  editHome(f);
  f.el("home-cw-split").click();
  assert.deepEqual(visiblePosters(viewingTitle(f, "rail-cw")), combined.slice(1));
  assert.equal(f.requests.length, 0);
});

test("Recently Watched is opt-in, completion-only and read-only, with a row hide action and no seed traffic", async () => {
  const f = await watchedHome();
  const { historyFile } = await import("./watchHistoryFile.ts");
  const imported = { type: "movie", metaId: "tt901", videoId: "tt901", title: "Import", watchedAt: "2025-01-01T00:00:00Z",
    watched: true, offsetMs: 0, durationMs: 100000, timesWatched: 1 };
  await f.history.preview(new TextEncoder().encode(historyFile([imported], "json"))).confirm();
  await f.end("tt100", 100, 1, "Old episode");
  await f.end("tt200", 50, undefined, "<Film>");
  await f.end("tt100", 25, 2, "Recent episode");
  f.store.recordProgress(item("tt300"), 96, 100);
  f.store.recordProgress(item("tt400"), 75, 100);
  const before = new Map(f.local.values);
  await f.load();
  assert.equal(f.el("rail-recent"), null);
  editHome(f);
  assert.ok(f.el("home-watch-recent"));
  f.el("home-watch-recent").click();
  f.el("home-watch-hide").click();
  const recent = viewingTitle(f, "rail-recent");
  assert.deepEqual(visiblePosters(recent), ["Recent episode", "<Film>"]);
  assert.equal(recent.querySelector("film"), null);
  assert.equal(recent.querySelector("img"), null, "no artwork traffic for local plays");
  assert.equal(recent.querySelector("a.poster").getAttribute("href"), "#/detail/series/tt100");
  assert.equal(recent.querySelector('[data-action="remove-saved"]'), null);
  assert.equal(f.requests.length, 1);
  assert.ok(f.requests.every(url => url.includes("/catalog/")));
  for (const [key, value] of before) assert.equal(f.local.values.get(key), value);
  const changes = [...f.local.values].filter(([key]) => !before.has(key));
  assert.equal(changes.length, 1);
  assert.doesNotMatch(JSON.stringify(changes), /tt100|tt200|tt400|Film|episode|https:/);
  editHome(f);
  recent.querySelector(".rail-hide").click();
  assert.equal(f.el("rail-recent"), null);
  assert.equal(document.activeElement, f.el("edit-catalogs"));
  assert.equal(f.history.read().entries.length, 5);
});

test("Watched visibility keeps raw pagination and folder focus through an entirely hidden page and a terminal empty result", async () => {
  const f = await watchedHome();
  await f.end("tt100", 60);
  f.addons[0].manifest.catalogs[0].extraSupported.push("skip");
  f.replies.set("one", { metas: [item("tt100")] });
  await f.load();
  editHome(f);
  f.el("folder-new").value = "Movies";
  f.el("folder-add").click();
  f.el("catalog-folder-0").click();
  f.el("catalog-into-0").click();
  assert.ok(f.el("home-watch-hide"));
  f.el("home-watch-hide").click();
  editHome(f);
  f.el("home-folder-0").click();
  const row = f.el("rail-body-0");
  assert.deepEqual(visiblePosters(row), []);
  const more = row.querySelector(".catalog-more");
  assert.equal(document.activeElement, more);
  assert.equal(f.requests.length, 1, "a hidden page does not trigger another request");
  f.replies.set("one", { metas: [item("tt200")] });
  more.click(); await flush();
  assert.match(f.requests[1], /skip=1/);
  assert.deepEqual(visiblePosters(row), ["tt200"]);
  assert.equal(document.activeElement.getAttribute("title"), "tt200");
  f.replies.set("one", { metas: [item("tt100")] });
  await f.load();
  f.el("home-folder-0").click();
  f.replies.set("one", { metas: [] });
  f.el("rail-body-0").querySelector(".catalog-more").click(); await flush();
  assert.ok(rowSection(f, 0).classList.contains("rail-empty"));
  assert.ok(f.el("home-folder-0").closest(".home-folder").hidden);
  assert.equal(f.el("home-folder-0").getAttribute("aria-expanded"), "false", "Back must not target an invisible opener");
  assert.equal(document.activeElement, f.el("edit-catalogs"));
  editHome(f);
  f.el("home-watch-show").click();
  assert.equal(f.el("home-folder-0").closest(".home-folder").hidden, false);
  assert.deepEqual(visiblePosters(f.el("rail-body-0")), ["tt100"]);
});

test("Home watch options fail closed on a stale editor, denied write, profile switch and late reply", async () => {
  const f = await watchedHome();
  await f.end("tt100", 60);
  f.replies.set("one", { metas: [item("tt100")] });
  await f.load();
  editHome(f);
  assert.ok(f.el("home-watch-hide"));
  f.local.fault = (op, key) => { if (op === "before-set" && key.startsWith("vortx.web.home.")) throw Error("full"); };
  f.el("home-watch-hide").click();
  assert.match(f.el("catalog-status").textContent, /could not save/i);
  assert.deepEqual(visiblePosters(f.el("rail-body-0")), ["tt100"]);
  f.local.fault = undefined;
  f.el("home-watch-recent").click();
  f.el("home-watch-hide").click();
  assert.ok(f.el("rail-recent"));
  const held = deferred();
  f.replies.set("one", held.promise);
  const late = f.load();
  editHome(f);
  const stale = f.el("home-cw-split");
  const writes = f.local.writes.length;
  f.local.values.set("vortx.web.profiles.v1", JSON.stringify([...roster, { id: "child", name: "Child", kids: true }]));
  f.local.values.set(active, "child");
  window.dispatchEvent(Object.assign(new Event("storage"), { key: active }));
  assert.equal(f.el("rail-recent"), null);
  stale.click();
  assert.equal(f.local.writes.length, writes);
  held.resolve({ metas: [item("tt100")] });
  await late;
  f.replies.set("one", { metas: [item("tt100")] });
  await f.load();
  assert.equal(f.el("home-cw-split"), null);
  assert.deepEqual(visiblePosters(f.el("rail-body-0")), ["tt100"]);
  f.local.values.set(active, "other");
  await f.load();
  assert.equal(f.el("home-watch-show").getAttribute("aria-pressed"), "true");
  assert.equal(f.el("rail-recent"), null);
  assert.equal(f.local.writes.length, writes);
});

test("Top Picks filters finished titles without another recommendation read or a new history seed", async () => {
  const f = await watchedHome();
  await f.end("tt100", 20);
  f.store.toggleLibrary(item("seed"));
  f.replies.set("seed", { meta: { ...item("seed"), genres: ["Comedy"] } });
  f.replies.set("Comedy", { metas: [item("tt100"), item("tt500")] });
  await f.load(); f.enable(); await flush();
  assert.deepEqual(f.picks(), ["tt100", "tt500"]);
  const reads = [...f.requests];
  editHome(f);
  assert.ok(f.el("home-watch-hide"));
  f.el("home-watch-hide").click();
  assert.deepEqual(f.picks(), ["tt500"]);
  f.el("home-watch-dim").click();
  assert.ok(f.el("top-picks-body").querySelector(".home-watched"));
  f.el("home-watch-show").click();
  assert.deepEqual(f.picks(), ["tt100", "tt500"]);
  assert.deepEqual(f.requests, reads);
});

test("Home reads accepted account completions once, respects later partials, resets and malformed identities", async () => {
  const f = await setup([]);
  const { readFileSync } = await import("node:fs");
  const doc = JSON.parse(readFileSync(new URL("./fixtures/native-sync-carrier.json", import.meta.url), "utf8")).cases[0].document;
  const native = doc.nativeSync;
  const profiles = await import("./profiles.ts?auth-fixture=home" + realm);
  const { projectNativeSync } = await import("./nativeSyncProjection.ts?auth-fixture=home" + realm);
  seedOwned(session(native.scope.slice("account.".length)));
  storageEvent();
  const log = {}, contexts = {};
  for (let i = 0; i < 1000; i++) {
    const id = "tt" + i;
    log[id] = { watched_at: 1700000000 + i };
    contexts[id] = { type: "movie", name: "Film " + i, metaId: id, durationMs: 90000 };
  }
  log.tt999.reset_at = 1710000000;
  log.tt998.resume_at = 1710000000;
  log.tt998.resume_ms = 5000;
  contexts.tt997.type = undefined;
  contexts.tt996.name = "https://invalid.test/sensitive";
  contexts.tt995.type = "series";
  for (let episode = 1; episode <= 3; episode++) {
    const unit = "tt995:1:" + episode;
    log[unit] = { watched_at: 1700001000 + episode };
    contexts[unit] = { ...contexts.tt995, videoId: unit };
  }
  native.watches[native.ownerProfileId] = { log, contexts };
  const view = projectNativeSync(doc);
  f.store.setNativeAccountProjection(view);
  profiles.setNativeProfiles(view.scope, view.profiles.map(row => ({ ...row, look: {}, restricted: row.pending || row.locked || row.kids })));
  await f.load();
  editHome(f);
  assert.ok(f.el("home-watch-recent"));
  f.el("home-watch-recent").click();
  const titles = visiblePosters(viewingTitle(f, "rail-recent"));
  const expected = first => Array.from({ length: 20 }, (_, i) => "Film " + (first - i));
  assert.deepEqual(titles, expected(995), "take 20 after collapsing episodes and excluding active or invalid titles");
  log.tt995.reset_at = 1710000000;
  f.store.setNativeAccountProjection(projectNativeSync(doc));
  assert.deepEqual(visiblePosters(viewingTitle(f, "rail-recent")), expected(994), "an accepted reset retires the title and backfills the rail");
  assert.equal(f.requests.length, 0);
});

test("the real split-rail remove action addresses the exact type and rejects a stale profile before the storage event", async () => {
  const f = await setup([]);
  const play = (type, updatedAt) => ({ id: "same", name: type, type, resumeId: type === "series" ? "same:1:2" : "same",
    updatedAt, position: 20, duration: 100 });
  const both = JSON.stringify([play("movie", 3), play("series", 2)]);
  f.local.values.set("vortx.web.cw.v1", both);
  f.local.values.set("vortx.web.cw.v1.other", both);
  await f.load();
  editHome(f);
  f.el("home-cw-split").click();
  editHome(f);
  const { readFileSync } = await import("node:fs");
  const { stripTypeScriptTypes } = await import("node:module");
  const source = readFileSync(new URL("../main.ts", import.meta.url), "utf8");
  const body = source.slice(source.indexOf("function wireGlobalClicks()"), source.indexOf("/** Dismiss the branded splash"));
  Function("document", "actionOf", "clearProgress", stripTypeScriptTypes(body) + "\nwireGlobalClicks();")(
    document, node => ({ action: node.dataset.action, node }), f.store.clearProgress);
  const remove = viewingTitle(f, "rail-cw-series").querySelector(".card-remove");
  remove.focus(); remove.click();
  assert.deepEqual(f.store.continueWatching().map(row => row.type), ["movie"]);
  assert.equal(f.el("rail-cw-series"), null);
  assert.equal(document.activeElement, viewingTitle(f, "rail-cw-movies").querySelector("a.poster"),
    "a held OK cannot be redirected to a second delete");
  const stale = viewingTitle(f, "rail-cw-movies").querySelector(".card-remove");
  const writes = f.local.writes.length;
  f.local.values.set(active, "other");
  stale.click();
  assert.equal(f.local.writes.length, writes);
  assert.equal(f.local.values.get("vortx.web.cw.v1.other"), both);
});

test("a hidden finished title is not promoted to the Home spotlight or restored by an arriving row", async () => {
  const f = await watchedHome();
  await f.end("tt100", 60);
  f.replies.set("one", { metas: [item("tt100"), item("tt200")] });
  await f.load();
  assert.equal(f.hero(), "tt100");
  editHome(f);
  f.el("home-watch-hide").click();
  assert.equal(f.hero(), "tt200");
  assert.equal(f.requests.length, 1);
  await f.load();
  assert.equal(f.hero(), "tt200");
  editHome(f);
  f.el("home-watch-show").click();
  assert.equal(f.hero(), "tt100");
  assert.equal(f.requests.length, 2);
});

test("an active provider alias protects a replay without granting an alias permission to hide a title", async () => {
  const f = await watchedHome();
  await f.end("tt1234567", 45);
  await f.end("tt7654321", 40);
  f.store.recordProgress(item("imdb:tt1234567"), 10, 100);
  f.replies.set("one", { metas: [item("tt1234567"), item("imdb:tt7654321")] });
  await f.load();
  editHome(f);
  f.el("home-watch-hide").click();
  assert.deepEqual(visiblePosters(f.el("rail-body-0")), ["tt1234567", "imdb:tt7654321"]);
});

test("catalogue paging reuses one watched index and a revoked recording removes its evidence immediately", async () => {
  const f = await watchedHome();
  await f.end("tt100", 60);
  f.replies.set("one", { metas: [item("tt100"), ...Array.from({ length: 300 }, (_, i) => item("film" + i))] });
  let reads = 0;
  f.local.fault = (op, key) => { if (op === "get" && key.startsWith("vortx.history.")) reads++; };
  await f.load();
  assert.equal(reads, 0, "default display does not touch Watch history");
  editHome(f);
  f.el("home-watch-hide").click();
  assert.equal(reads, 1, "one recording consent check per active snapshot");
  const writes = f.local.writes.length;
  const row = f.el("rail-body-0");
  for (let i = 0; i < 10; i++) row.querySelector(".catalog-more").click();
  assert.equal(visiblePosters(row).length, 300);
  assert.equal(reads, 1);
  assert.equal(f.local.writes.length, writes);
  assert.equal(f.requests.length, 1);
  const key = [...f.local.values.keys()].find(key => key.startsWith("vortx.history.") && key.endsWith(".record"));
  f.local.values.delete(key);
  window.dispatchEvent(Object.assign(new Event("storage"), { key }));
  assert.equal(visiblePosters(row)[0], "tt100");
  assert.equal(f.local.writes.length, writes);
});

for (const gesture of ["contextmenu", "touchstart"]) {
  test("an outgoing Recent card rejects " + gesture + " before the profile notification arrives", async t => {
    const f = await watchedHome();
    await f.end("tt212", 25, undefined, "Prior title");
    await f.load();
    editHome(f);
    f.el("home-watch-recent").click();
    editHome(f);
    const card = viewingTitle(f, "rail-recent").querySelector("a.poster");
    const prior = globalThis.location;
    globalThis.location = { hash: "#/" };
    const { initCardMenu } = await import("./cardmenu.ts?auth-fixture=home" + realm);
    const proto = Object.getPrototypeOf(card);
    const append = proto.append;
    proto.append = function(...nodes) { nodes.forEach(node => this.appendChild(node)); };
    t.after(() => { proto.append = append; globalThis.location = prior; });
    initCardMenu();
    assert.equal(f.store.inLibrary("tt212"), false);
    f.local.values.set(active, "other");
    const ordinary = new FakeEvent("click", { bubbles: true, isTrusted: true });
    card.dispatchEvent(ordinary);
    assert.ok(ordinary.defaultPrevented);
    card.dispatchEvent(new FakeEvent(gesture, {
      bubbles: true, isTrusted: true, clientX: 5, clientY: 5, touches: [{ clientX: 5, clientY: 5 }],
    }));
    const menu = document.body.querySelector(".ctx-menu");
    menu?.children[1].click();
    assert.equal(f.store.inLibrary("tt212"), false);
    assert.equal(menu, null);
  });
}

test("a local Kids viewer opens its own Library titles without background lookup", async () => {
  const f = await setup(["one"]);
  f.local.values.set(active, "other");
  f.local.values.set("vortx.web.profiles.v1", JSON.stringify([roster[0], { ...roster[1], kids: true }]));
  const query = "?auth-fixture=home" + realm;
  const { renderLibrary } = await import("../views/library.ts" + query);
  const { sourcePreferences } = await import("./sourcePreferences.ts" + query);
  const { selectedStorageProfile } = await import("./profiles.ts" + query);
  assert.equal(selectedStorageProfile()?.kids, true);
  assert.equal(f.store.toggleLibrary(item("tt1234567")), true);
  renderLibrary(document.body);
  const card = document.body.querySelector("a.poster");
  assert.equal(card?.getAttribute("href"), "#/detail/movie/tt1234567");
  for (const action of [card, document.body.querySelector(".card-remove")]) {
    const click = new FakeEvent("click", { bubbles: true, isTrusted: true });
    action.dispatchEvent(click);
    assert.ok(!click.defaultPrevented && !click.propagationStopped);
  }
  assert.equal(Boolean(sourcePreferences().lookUpOnFocus), false);
});

test("an outgoing Kids profile cannot open or save a public Home card for the next viewer", async t => {
  const f = await setup(["one"]);
  f.local.values.set(active, "other");
  f.local.values.set("vortx.web.profiles.v1", JSON.stringify([roster[0], { ...roster[1], kids: true }]));
  const prior = globalThis.location;
  globalThis.location = { hash: "#/" };
  t.after(() => { globalThis.location = prior; });
  f.replies.set("one", { metas: [item("tt1234567")] });
  await f.load();
  const card = f.el("rail-body-0").querySelector("a.poster");
  assert.ok(card);
  const { initCardMenu } = await import("./cardmenu.ts?auth-fixture=home" + realm);
  const proto = Object.getPrototypeOf(card);
  const append = proto.append;
  proto.append = function (...nodes) { nodes.forEach(node => this.appendChild(node)); };
  t.after(() => { proto.append = append; });
  initCardMenu();
  const press = () => {
    const click = new FakeEvent("click", { bubbles: true, isTrusted: true });
    card.dispatchEvent(click);
    return click.defaultPrevented;
  };
  assert.equal(press(), false);
  f.local.values.set(active, "owner");
  const blocked = press();
  card.dispatchEvent(new FakeEvent("contextmenu", { bubbles: true, isTrusted: true, clientX: 5, clientY: 5 }));
  document.body.querySelector(".ctx-menu")?.children[1].click();
  assert.deepEqual([blocked, f.store.inLibrary("tt1234567")], [true, false]);
});

test("lightweight browsing bounds real artwork and coalesces work while a row moves", async t => {
  const observations = new Map(), pending = new Map();
  let id = 0;
  globalThis.IntersectionObserver = class {
    constructor(run) { this.run = run; }
    observe(target) { observations.set(target, visible => this.run([{ target, isIntersecting: visible, intersectionRatio: Number(visible) }])); }
    unobserve(target) { observations.delete(target); }
    disconnect() { observations.clear(); }
  };
  t.after(() => { delete globalThis.IntersectionObserver; });
  const cards = Array.from({ length: 24 }, (_, i) => ({ ...item("title" + i), poster: "https://image.tmdb.org/t/p/original/P" + i + ".jpg",
    background: "https://image.tmdb.org/t/p/original/B" + i + ".jpg" }));
  const counts = [];
  for (const lightweightBrowsing of [false, true]) {
    const f = await setup(["one"]);
    Object.assign(window, { innerWidth: 1280, innerHeight: 720, devicePixelRatio: 1,
      setTimeout(fn) { pending.set(++id, fn); return id; }, clearTimeout(key) { pending.delete(key); } });
    f.local.values.set("vortx.web.settings.v1", JSON.stringify({ lightweightBrowsing }));
    f.replies.set("one", { metas: cards });
    await f.load();
    const row = f.el("rail-body-0");
    const images = row.querySelectorAll("img");
    const loaded = () => images.filter(img => img.hasAttribute("src")).length;
    assert.equal(images.length, 24);
    const initial = loaded();
    for (const image of images) {
      observations.get(image)?.(true);
      row.dispatchEvent(new FakeEvent("scroll"));
    }
    counts.push([initial, loaded()]);
    if (lightweightBrowsing) {
      assert.equal(pending.size, 1);
      assert.equal(f.timers.size, 0);
      for (const image of images.slice(8)) observations.get(image)?.(false);
      const runBatch = () => { const jobs = [...pending.values()]; pending.clear(); jobs.forEach(run => run()); };
      runBatch();
      assert.equal(loaded(), 4);
      assert.equal(images[0].getAttribute("src"), "https://image.tmdb.org/t/p/w185/P0.jpg");
      const stale = [...pending.values()];
      f.board.disposeFeatured();
      stale.forEach(run => run());
      assert.equal(loaded(), 4, "a retired surface must not start another decode");
      assert.equal(pending.size, 0);
    }
    assert.match(f.el("featured").querySelector(".featured-bg").getAttribute("style"), /\/w1280\/B0.jpg/);
    f.board.disposeFeatured();
  }
  assert.deepEqual(counts, [[24, 24], [0, 0]]);
});

test("artwork sizing leaves signed, private and small URLs byte-exact and high-resolution displays alone", async () => {
  const f = await setup(["one"]);
  const render = poster => {
    const shell = document.createElement("div");
    shell.innerHTML = f.board.posterCard({ ...item("poster"), poster });
    return shell.querySelector("img").getAttribute("src");
  };
  Object.assign(window, { innerWidth: 1280, innerHeight: 720, devicePixelRatio: 1 });
  for (const url of ["https://img.invalid/t/p/original/abc.jpg", "https://image.tmdb.org/t/p/w92/abc.jpg",
    "https://image.tmdb.org/t/p/original/abc.jpg?token=private", "https://image.tmdb.org/t/p/original/abc.jpg#hash",
    "https://image.tmdb.org.invalid/t/p/original/abc.jpg"]) assert.equal(render(url), url);
  const url = "https://image.tmdb.org/t/p/original/abc.jpg";
  assert.equal(render(url), "https://image.tmdb.org/t/p/w185/abc.jpg");
  window.devicePixelRatio = 2;
  assert.equal(render(url), url);
  Object.assign(window, { innerWidth: 390, innerHeight: 844, devicePixelRatio: 3 });
  assert.equal(render(url), url);
});

test("Catalogue presentation keeps provider positions, typed links and profile defaults across appearance changes", async () => {
  const f = await setup(["one", "two"]);
  const wide = "https://art.invalid/wide";
  const now = { ...item("a/b"), released: "2024-02-29T15:00:00Z", background: wide, releaseInfo: "1999" };
  f.replies.set("one", { metas: [
    item("unknown"), now, { ...item("series"), type: "series", releaseInfo: "2001–2005" },
    { ...item("tie"), releaseDate: "2024-02-29" }, { ...item("invalid"), released: "2027-02-29" },
    { ...item("old"), year: 1970 },
  ] });
  const provider = ["unknown", "a/b", "series", "tie", "invalid", "old"];
  const latest = ["a/b", "tie", "series", "old", "unknown", "invalid"];
  const row = () => f.el("rail-body-0");
  const posters = (await import("./viewerLocal.ts?auth-fixture=home" + realm)).playerPosterSetting();
  assert.ok(posters.save("landscape"));
  await f.load();
  assert.deepEqual(visiblePosters(row()), provider);
  assert.ok(rowSection(f, 0).classList.contains("catalog-wide"));
  const card = row().querySelectorAll("a.poster")[1];
  assert.equal(card.getAttribute("href"), "#/detail/movie/a%2Fb");
  assert.equal(card.querySelector("img").getAttribute("src"), wide);
  assert.equal(card.querySelector("img").getAttribute("data-poster-original"), now.poster);
  editHome(f);
  f.el("catalog-latest-0").click();
  assert.equal(document.activeElement, f.el("catalog-latest-0"));
  assert.equal(document.activeElement.getAttribute("aria-pressed"), "true");
  assert.deepEqual(visiblePosters(row()), latest);
  assert.equal(row().querySelector("a.poster"), card);
  f.el("catalog-portrait-0").click();
  assert.equal(rowSection(f, 0).classList.contains("catalog-wide"), false);
  assert.ok(rowSection(f, 1).classList.contains("catalog-wide"));
  assert.equal(card.querySelector("img").getAttribute("src"), now.poster);
  assert.match(f.el("catalog-preview").textContent, /Latest first.*Portrait/);
  f.el("catalog-earliest-0").click();
  assert.deepEqual(visiblePosters(row()), ["old", "series", "a/b", "tie", "unknown", "invalid"]);
  f.el("catalog-provider-0").click();
  assert.deepEqual(visiblePosters(row()), provider);
  f.el("catalog-latest-0").click();
  assert.equal(f.requests.length, 2);
  assert.doesNotMatch(savedLayout(f)[1], /art\.invalid|private-|a\/b|2024|1999/);
  f.local.values.set(active, "other");
  await f.load();
  assert.deepEqual(visiblePosters(row()), provider);
  assert.equal(rowSection(f, 0).classList.contains("catalog-wide"), false);
  f.local.values.set(active, "owner");
  await f.load([...f.addons].reverse());
  assert.deepEqual(visiblePosters(f.el("rail-body-1")), latest);
  assert.equal(rowSection(f, 1).classList.contains("catalog-wide"), false);
  editHome(f);
  f.el("catalog-reset").click();
  assert.deepEqual(visiblePosters(f.el("rail-body-1")), provider);
  assert.ok(rowSection(f, 1).classList.contains("catalog-wide"));
  assert.equal(f.el("catalog-default-1").getAttribute("aria-pressed"), "true");
});

test("Catalogue presentation gives only visible movie and series rows priority, even when the winner arrives late", async () => {
  const f = await setup(["one", "two"]);
  const a = item("dup", "A"), b = item("dup", "B");
  f.store.recordProgress(a, 30, 120);
  f.replies.set("one", { metas: [a, { ...item("live"), behaviorHints: { isLive: true } }] });
  f.replies.set("two", { metas: [b, { ...item("dup", "Series"), type: "series" }, item("live"), item("other", "A")] });
  const second = () => f.el("rail-body-1");
  const original = ["B", "Series", "live", "A"];
  await f.load();
  assert.deepEqual(visiblePosters(second()), original.slice(1));
  editHome(f);
  assert.equal(f.el("catalog-repeats").getAttribute("aria-pressed"), "true");
  f.el("catalog-repeats").click();
  assert.deepEqual(visiblePosters(second()), original);
  f.el("catalog-repeats").click();
  assert.deepEqual(visiblePosters(second()), original.slice(1));
  assert.deepEqual(visiblePosters(viewingTitle(f, "rail-cw")), ["A"]);
  f.el("catalog-pin-1").click();
  assert.deepEqual(visiblePosters(second()), original);
  assert.deepEqual(visiblePosters(f.el("rail-body-0")), ["live"]);
  f.el("catalog-visibility-1").click();
  assert.deepEqual(visiblePosters(f.el("rail-body-0")), ["A", "live"]);
  f.el("catalog-visibility-1").click();
  f.el("catalog-pin-1").click();
  const hold = deferred();
  f.replies.set("one", hold.promise);
  const loading = f.load();
  await flush();
  assert.deepEqual(visiblePosters(second()), original);
  second().querySelector("a.poster").focus();
  hold.resolve({ metas: [a] });
  await loading;
  assert.deepEqual(visiblePosters(second()), original.slice(1));
  assert.equal(document.activeElement, f.el("rail-body-0").querySelector("a.poster"));
  editHome(f);
  f.el("catalog-reset").click();
  assert.deepEqual(visiblePosters(second()), original.slice(1));
  assert.equal(f.el("catalog-repeats").getAttribute("aria-pressed"), "true");
  assert.equal(f.requests.length, 4);
});

test("Catalogue presentation ignores pending titles, keeps duplicate-only paging and focuses the ranked new card", async () => {
  const f = await setup(["one", "two"]);
  f.addons[1].manifest.catalogs[0].extraSupported.push("skip");
  f.replies.set("one", { metas: [...Array.from({ length: 30 }, (_, i) => item("first" + i)), item("pending")] });
  f.replies.set("two", { metas: [item("pending")] });
  await f.load();
  editHome(f);
  assert.equal(f.el("catalog-repeats").getAttribute("aria-pressed"), "true");
  f.el("catalog-latest-1").click();
  editHome(f);
  const second = f.el("rail-body-1");
  assert.deepEqual(visiblePosters(second), ["pending"]);
  f.el("rail-body-0").querySelector(".catalog-more").click();
  assert.deepEqual(visiblePosters(second), []);
  assert.ok(!rowSection(f, 1).classList.contains("rail-empty"));
  assert.equal(f.requests.length, 2);
  const more = second.querySelector(".catalog-more");
  more.focus();
  f.replies.set("two", { metas: [item("first0"), { ...item("older"), year: 2010 }, { ...item("later"), year: 2024 }] });
  more.click(); await flush();
  assert.match(f.requests[2], /skip=1/);
  assert.deepEqual(visiblePosters(second), ["later", "older"]);
  assert.equal(document.activeElement.getAttribute("title"), "later");
  const retry = second.querySelector(".catalog-more");
  retry.focus();
  f.replies.delete("two");
  retry.click(); await flush();
  assert.match(f.requests[3], /skip=4/);
  assert.equal(document.activeElement.textContent, "Retry");
  f.replies.set("two", { metas: [] });
  document.activeElement.click(); await flush();
  assert.match(f.requests[4], /skip=4/);
  assert.equal(document.activeElement.getAttribute("title"), "older");
  assert.deepEqual(visiblePosters(second), ["later", "older"]);
});

test("Catalogue presentation folder art uses admitted covers only and collapsed folders never own repeats", async () => {
  const f = await setup(["one", "two", "three"]);
  const duplicate = item("shared");
  f.replies.set("one", { metas: [{ ...duplicate, background: "https://art.invalid/wide", videos: [{ thumbnail: "https://art.invalid/spoiler" }] },
    { ...item("schedule"), behaviorHints: { isLive: true } }, item("first"), item("second"), item("third")] });
  f.replies.set("two", { metas: [duplicate] });
  await f.load();
  editHome(f);
  assert.equal(f.el("catalog-repeats").getAttribute("aria-pressed"), "true");
  f.el("catalog-landscape-0").click();
  f.el("folder-new").value = "Weekend";
  f.el("folder-add").click();
  for (const i of [2, 0]) {
    f.el("catalog-folder-" + i).click();
    f.el("catalog-into-0").click();
  }
  f.el("folder-pin-0").click();
  f.el("catalog-visibility-2").click();
  editHome(f);
  const opener = f.el("home-folder-0");
  const covers = () => opener.querySelectorAll("img");
  assert.deepEqual(covers().map(img => img.getAttribute("src")), ["shared", "first", "second"].map(id => item(id).poster));
  assert.ok(covers().every(img => img.getAttribute("alt") === "" && img.getAttribute("referrerpolicy") === "no-referrer"));
  assert.deepEqual(visiblePosters(f.el("rail-body-1")), ["shared"]);
  opener.click();
  assert.equal(document.activeElement, f.el("rail-body-0").querySelector("a.poster"));
  assert.deepEqual(visiblePosters(f.el("rail-body-1")), []);
  assert.ok(rowSection(f, 1).classList.contains("rail-empty"));
  document.activeElement.dispatchEvent(new FakeEvent("keydown", { key: "Escape", bubbles: true }));
  assert.equal(document.activeElement, opener);
  assert.deepEqual(visiblePosters(f.el("rail-body-1")), ["shared"]);
  editHome(f);
  f.el("folder-visibility-0").click();
  assert.equal(f.el("home-folder-0").querySelectorAll("img").length, 0);
  assert.equal(f.requests.length, 3);
});

test("Catalogue presentation rejects stale profile edits and removes watched covers while retaining history controls", async () => {
  const f = await watchedHome();
  await f.end("tt12345", 20);
  f.replies.set("one", { metas: [item("tt12345"), item("another")] });
  await f.load();
  editHome(f);
  f.el("folder-new").value = "Weekend";
  f.el("folder-add").click();
  f.el("catalog-folder-0").click();
  f.el("catalog-into-0").click();
  const art = () => f.el("home-folder-0").querySelectorAll("img").map(img => img.getAttribute("src"));
  assert.equal(art().length, 2);
  f.el("home-watch-hide").click();
  assert.deepEqual(art(), [item("another").poster]);
  f.el("catalog-repeats").click();
  assert.deepEqual(art(), [item("another").poster]);
  f.el("home-watch-show").click();
  assert.equal(art().length, 2);
  const before = savedLayout(f)[1];
  f.local.fault = (op, key) => { if (op === "before-set" && key === savedLayout(f)[0]) throw Error("denied"); };
  f.el("catalog-landscape-0").click();
  assert.match(f.el("catalog-status").textContent, /Could not save/);
  f.local.fault = undefined;
  f.local.values.set(active, "other");
  f.el("catalog-latest-0").click();
  f.el("catalog-repeats").click();
  assert.equal(savedLayout(f)[1], before);
  assert.equal(f.requests.length, 1);
});

test("Catalogue presentation supports remote selection and Back when layout controls wrap on a narrow screen", async t => {
  const f = await setup(["one"]);
  f.replies.set("one", { metas: [{ ...item("old"), year: 1970 }, { ...item("new"), year: 2022 }] });
  await f.load();
  const { registerHooks } = await import("node:module");
  const hooks = registerHooks({ resolve(specifier, context, next) {
    if (context.parentURL?.includes("/tvnav.ts?auth-fixture=home")) {
      const modules = {
        "./player": "export const isPlayerOpen=()=>false, dismissPlayerSurface=()=>false, close=()=>{}",
        "./playerControls": "export const hidePlayerControls=()=>false",
        "./router": "export const parseRoute=()=>({name:'home'}), navigate=()=>{}",
      };
      if (modules[specifier]) return { url: "data:text/javascript," + encodeURIComponent(modules[specifier]), shortCircuit: true };
    }
    return next(specifier, context);
  } });
  t.after(() => hooks.deregister());
  const prior = { HTMLElement: globalThis.HTMLElement, getComputedStyle: globalThis.getComputedStyle };
  t.after(() => Object.assign(globalThis, prior));
  globalThis.HTMLElement = document.body.constructor;
  globalThis.getComputedStyle = () => ({ visibility: "visible" });
  document.querySelector = selector => document.documentElement.querySelector(selector);
  document.body.id = "main";
  const { controllerNavigate } = await import("./tvnav.ts?auth-fixture=home" + realm);
  editHome(f);
  const at = (id, left, top) => {
    f.el(id).getBoundingClientRect = () => ({ left, top, right: left + 116, bottom: top + 48, width: 116, height: 48 });
  };
  at("catalog-provider-0", 12, 288);
  at("catalog-latest-0", 140, 288);
  at("catalog-earliest-0", 12, 344);
  f.el("catalog-provider-0").focus();
  controllerNavigate("moveRight");
  assert.equal(document.activeElement, f.el("catalog-latest-0"));
  controllerNavigate("select");
  assert.equal(document.activeElement, f.el("catalog-latest-0"));
  assert.deepEqual(visiblePosters(f.el("rail-body-0")), ["new", "old"]);
  at("catalog-latest-0", 140, 288);
  at("catalog-landscape-0", 140, 402);
  controllerNavigate("moveDown");
  assert.equal(document.activeElement, f.el("catalog-landscape-0"));
  controllerNavigate("select");
  assert.equal(document.activeElement.getAttribute("aria-pressed"), "true");
  assert.ok(rowSection(f, 0).classList.contains("catalog-wide"));
  assert.ok(controllerNavigate("back"));
  assert.equal(document.activeElement, f.el("edit-catalogs"));
  assert.ok(f.el("catalog-dashboard").hidden);
  assert.equal(f.requests.length, 1);
});

test("Catalogue presentation keeps unsigned covers out of saved backdrop actions and handles image failures", async () => {
  const f = await setup(["one"]);
  const backdrop = "https://art.invalid/wide";
  f.replies.set("one", { metas: [
    { ...item("one"), background: backdrop },
    { ...item("empty"), poster: "unusable", background: backdrop },
    { ...item("wide"), posterShape: "landscape", background: backdrop },
  ] });
  await f.load();
  editHome(f);
  f.el("catalog-landscape-0").click();
  const cards = f.el("rail-body-0").querySelectorAll("a.poster");
  const [ordinary, artless, wide] = cards.map(card => card.querySelector("img"));
  assert.equal(ordinary.getAttribute("src"), backdrop);
  ordinary.onerror();
  assert.equal(ordinary.getAttribute("src"), item("one").poster);
  assert.ok(ordinary.classList.contains("catalog-fit"));
  assert.equal(artless.getAttribute("src"), backdrop);
  assert.equal(artless.getAttribute("data-poster-original"), "", "a backdrop is never the saved poster");
  assert.equal(wide.getAttribute("src"), item("wide").poster);
  f.el("catalog-portrait-0").click();
  assert.equal(cards[1].querySelector("img"), null);
  assert.ok(!cards[1].querySelector(".poster-art-empty").hidden);
  assert.ok(wide.classList.contains("catalog-fit"));
});

test("Catalogue presentation cancels stale artwork fallback and ignores old genre winners and covers", async () => {
  const f = await setup(["one", "two"]);
  const genre = { name: "genre", options: ["Comedy"] };
  f.addons[0].manifest.catalogs[0].extra = [genre];
  const common = { ...item("same"), background: "https://art.invalid/backdrop" };
  f.replies.set("one", { metas: [common] });
  f.replies.set("two", { metas: [common] });
  const pending = deferred();
  f.replies.set("Comedy", pending.promise);
  await f.load();
  editHome(f);
  f.el("catalog-landscape-0").click();
  assert.equal(f.el("catalog-repeats").getAttribute("aria-pressed"), "true");
  f.el("folder-new").value = "First";
  f.el("folder-add").click();
  f.el("catalog-folder-0").click();
  f.el("catalog-into-0").click();
  f.el("folder-pin-0").click();
  editHome(f);
  f.el("home-folder-0").click();
  const old = f.el("rail-body-0").querySelector("img");
  assert.deepEqual(visiblePosters(f.el("rail-body-1")), []);
  editHome(f);
  f.el("catalog-genre-0").click();
  f.el("catalog-pick-0-0").click();
  assert.deepEqual(visiblePosters(f.el("rail-body-1")), ["same"]);
  assert.equal(f.el("home-folder-0").querySelector("img"), null);
  old.onerror?.();
  assert.equal(old.getAttribute("src"), common.background, "a retired card cannot begin another transfer");
  pending.resolve({ metas: [item("new")] });
  await flush();
  assert.equal(f.el("home-folder-0").querySelector("img").getAttribute("src"), item("new").poster);
  assert.equal(f.requests.length, 3);
});

test("Catalogue presentation restores the exact ranked Home card after Detail without borrowing another profile's selection", async () => {
  const f = await setup(["one", "two"]);
  const first = { ...item("one", "Twins"), year: 1983 }, latest = { ...item("two", "Twins"), year: 2022 };
  f.replies.set("one", { metas: [first, latest] });
  f.replies.set("two", { metas: [item("other")] });
  await f.load();
  editHome(f);
  f.el("catalog-latest-0").click();
  editHome(f);
  f.el("rail-body-0").querySelector("a.poster").click();
  await f.load([...f.addons].reverse());
  const returned = f.el("rail-body-1").querySelector("a.poster");
  assert.equal(document.activeElement?.getAttribute("href"), "#/detail/movie/two");
  assert.equal(document.activeElement, returned);
  returned.click();
  f.local.values.set(active, "other");
  await f.load();
  assert.ok(!document.activeElement?.isConnected || !document.activeElement?.matches("a.poster"));
  assert.equal(f.requests.length, 6);
});

test("Catalogue presentation skips denied, conflicting and ambiguous previews before repeat and folder decisions", async () => {
  const f = await setup(["one", "two"]);
  const denied = [
    { restricted: true }, { hidden: true }, { geoBlocked: true }, { isVisible: false },
    { behaviorHints: { regionBlocked: true } }, { behaviourHints: { unavailable: true } },
    { behaviorHints: { restricted: "unknown" } }, { links: [{ category: "hidden", name: "yes", url: "" }] },
    { restricted: false, isRestricted: true }, { isLocked: true }, { spoiler: true }, { behaviorHints: { isSpoiler: true } },
    { releaseInfo: "2024", year: 1999 }, { availableInCountries: ["GB"] },
    { canPlay: false }, { allowPlayback: false }, { notInterested: true },
    { behaviorHints: { can_play: false } }, { behaviourHints: { allowPlayback: false } },
    { behaviorHints: { notInterested: true } }, { behaviorHints: { canPlay: "unknown" } },
  ].map((fields, i) => ({ ...item("copy" + i), ...fields }));
  const clear = item("clear");
  f.replies.set("one", { metas: [...denied, clear] });
  f.replies.set("two", { metas: [...denied.map(({ id }) => item(id)), clear] });
  await f.load();
  editHome(f);
  assert.equal(f.el("catalog-repeats").getAttribute("aria-pressed"), "true");
  const expected = denied.map(m => m.id);
  assert.deepEqual(visiblePosters(f.el("rail-body-1")), expected);
  assert.deepEqual(visiblePosters(f.el("rail-body-0")), [...expected, "clear"], "normal catalogue remains intact");
  f.el("folder-new").value = "Films";
  f.el("folder-add").click();
  f.el("catalog-folder-0").click();
  f.el("catalog-into-0").click();
  f.el("folder-pin-0").click();
  const folder = f.el("home-folder-0");
  assert.deepEqual(folder.querySelectorAll("img").map(img => img.getAttribute("src")), [clear.poster]);
  editHome(f);
  folder.click();
  assert.deepEqual(visiblePosters(f.el("rail-body-1")), expected);
  assert.equal(f.requests.length, 2);
});

test("Back follows a restored duplicate to its visible winner without moving to a different title", async () => {
  const f = await setup(["one", "two"]);
  f.replies.set("one", { metas: [item("two", "Twins")] });
  await f.load();
  const origin = f.el("rail-body-0").querySelector("a.poster");
  origin.click();
  await f.load([...f.addons].reverse());
  assert.equal(f.el("rail-body-1").querySelector("a.poster").hidden, true);
  assert.equal(document.activeElement, f.el("rail-body-0").querySelector("a.poster"));
  assert.equal(document.activeElement.getAttribute("href"), "#/detail/movie/two");
  document.activeElement.click();
  f.replies.set("two", { metas: [item("new", "Twins")] });
  await f.load();
  assert.equal(document.activeElement, f.el("edit-catalogs"), "with no originating title there is no focus target");
});

test("Catalogue presentation folder collage rejects landscape, episode, other stills and unsafe poster links", async () => {
  const f = await setup(["one"]);
  const still = "https://art.invalid/ambiguous.jpg";
  const covers = [
    { posterShape: "landscape" }, { posterShape: "square" }, { posterShape: "still" },
    { poster: still, videos: [{ thumbnail: still }] }, { poster: still, background: still },
    { poster: still, thumbnail: still }, { poster: "https://art.invalid/stills/s1e2.jpg" },
    { poster: "https://art.invalid/episode/42.jpg" }, { poster: "https://art.invalid/backdrops/one.jpg" },
    { poster: "https://art.invalid/p.jpg?signature=test" }, { poster: "http://art.invalid/plain.jpg" },
    { poster: "https://fixture@art.invalid/p.jpg" }, { poster: "https://art.invalid/%74humbnail/cover" },
    { poster: "https://art.invalid/p#private" }, { poster: "https://art.invalid/malformed\\path" },
  ].map((fields, i) => ({ ...item("cover" + i), ...fields }));
  f.replies.set("one", { metas: [...covers, item("ok")] });
  await f.load();
  editHome(f);
  f.el("folder-new").value = "Films";
  f.el("folder-add").click();
  f.el("catalog-folder-0").click();
  f.el("catalog-into-0").click();
  assert.deepEqual(f.el("home-folder-0").querySelectorAll("img").map(img => img.getAttribute("src")), [item("ok").poster]);
  assert.equal(f.requests.length, 1);
});

test("catalogue and genre labels display readable text while the provider still receives its declared option", async () => {
  const f = await setup(["one"]);
  const row = f.addons[0].manifest.catalogs[0];
  row.name = "West &amp;amp; East";
  row.extra = [{ name: "genre", options: ["Music &amp; Dance"] }];
  await f.load();
  editHome(f);
  assert.match(f.el("catalog-label-0").textContent, /West & East/);
  chooseGenre(f, 0, "Music & Dance");
  await flush();
  assert.match(f.requests.at(-1), /genre=Music%20%26amp%3B%20Dance\.json/);
  assert.match(f.el("rail-0").textContent, /Music & Dance/);
  assert.match(savedLayout(f)[1], /Music &amp; Dance/);
});

test("feature labels and catalogue controls screen encoded credentials before isolation", async () => {
  const f = await setup(["one"]);
  f.addons[0].manifest.name = "token&#61;synthetic";
  f.addons[0].manifest.catalogs[0].name = "مرحبا S02E10";
  await f.load();
  editHome(f);
  assert.doesNotMatch(f.el("feature-0").getAttribute("aria-label"), /synthetic/);
  assert.doesNotMatch(f.el("catalog-list").textContent, /synthetic/);
  assert.doesNotMatch(f.el("release-sources").textContent, /synthetic/);
});

test("release source labels retain safe mixed-direction catalogue names", async () => {
  const f = await setup(["one"]);
  f.addons[0].manifest.catalogs[0].name = "مرحبا S02E10";
  await f.load();
  editHome(f);
  assert.match(f.el("release-sources").textContent, /مرحبا/);
  assert.match(f.el("release-sources").textContent, /\u2066S02E10\u2069/);
});
