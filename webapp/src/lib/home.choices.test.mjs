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
  const writes = f.local.writes.length;
  bind("second");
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
  f.el("catalog-up-0").click();
  assert.deepEqual(profile.catalogLayout.order, [key(2), key(0)]);
  assert.doesNotMatch(JSON.stringify(f.local.writes), /private-|test\.invalid/);

  f.el("catalog-reset").click();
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
  for (const unsupported of ["genre", "extra", "type"]) {
    const f = await setup(["one"]);
    f.store.toggleLibrary(item("seed"));
    const manifest = f.addons[0].manifest;
    if (unsupported === "genre") delete manifest.catalogs[0].extraSupported;
    if (unsupported === "extra") manifest.catalogs[0].extraRequired = ["search"];
    if (unsupported === "type") manifest.resources[0] = { name: "catalog", types: ["series"] };
    f.replies.set("seed", { meta: { ...item("seed"), genres: ["Action"] } });
    await f.load(); f.enable(); await flush();
    assert.ok(!f.requests.some(url => url.includes("/meta/") || url.includes("genre=")), unsupported);
  }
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
