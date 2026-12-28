import { test } from "node:test";
import assert from "node:assert/strict";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";
import { seedOwned, session, Storage, storageEvent } from "./auth-adoption.fixtures.mjs";

const saved = "vortx.web.library.v1", active = "vortx.web.activeProfile.v1", history = "vortx.web.cw.v1";
const roster = [{ id: "owner", name: "Owner", main: true }, { id: "other", name: "Other" }];
const film = (id, runtime) => ({ id, name: id, type: "movie", runtime });
let realm = 0;

async function page({ account, profiles = roster } = {}) {
  const query = "?auth-fixture=length" + ++realm;
  const local = globalThis.localStorage = new Storage();
  globalThis.sessionStorage = new Storage();
  globalThis.window = new EventTarget();
  globalThis.HTMLElement = class {};
  const doc = globalThis.document = createFakeDom({ Base: HTMLElement }).document;
  doc.querySelector = selector => doc.documentElement.querySelector(selector);
  doc.body.innerHTML = '<main id="main"></main>';
  const host = doc.getElementById("main");
  globalThis.location = { hash: "#/library", search: "" };
  globalThis.matchMedia = () => ({ matches: false });
  globalThis.fetch = () => assert.fail("time filters must stay local");
  local.values.set("vortx.web.profiles.v1", JSON.stringify(profiles));
  local.values.set(active, profiles[0].id);
  if (account) seedOwned(session(account));
  const vault = await import("./vault.ts" + query);
  vault.startSessionAuthority();
  const store = await import("./store.ts" + query);
  const { renderLibrary, disposeLibrary } = await import("../views/library.ts" + query);
  const section = (id = "rail-library") => host.querySelector('[aria-labelledby="' + id + '"]');
  const button = minutes => host.querySelector('button[data-finish="' + minutes + '"]');
  const titles = id => section(id).querySelectorAll(".poster-name").map(node => node.textContent);
  const labels = id => section(id).querySelectorAll(".library-length").map(node => node.textContent);
  const summary = id => section(id).querySelector('[role="status"]').textContent;
  return { query, local, host, store, section, button, titles, labels, summary, render: () => renderLibrary(host), disposeLibrary };
}

test("only a valid movie runtime survives a local save, never a synced value or arbitrary metadata", async () => {
  const { store, local } = await page();
  store.toggleLibrary({ ...film("short", " 1h 02min "), private: "do not save" });
  store.toggleLibrary({ ...film("series", "90 min"), type: "series" });
  store.toggleLibrary({ ...film("live", "30 min"), behaviorHints: { isLive: true } });
  for (const [i, value] of ["1h 90m", "900", 30, { toString: null }, "0 min", "12 min<script>", "1:30", "-5min"].entries()) {
    store.toggleLibrary(film("damaged" + i, value));
  }
  store.mergeLibrary([film("synced", "70 min")]);
  const rows = JSON.parse(local.values.get(saved));
  assert.deepEqual(rows.filter(row => row.runtime), [film("short", "62 min")]);
  assert.deepEqual(store.browserLibraryItems(), rows);
  assert.equal(store.libraryItem(film("synced", "70 min")).runtime, undefined);
});

test("Library keeps unknown lengths visible, respects boundaries and sort, and clears without a new preference", async () => {
  const f = await page();
  const items = [film("Zulu", "30 min"), film("A", "1hr"), film("B", "2h"), film("C", "121 minutes"),
    film("Missing"), { ...film("Show", "10 min"), type: "series" }, film("Broken", "12 min <bad>")];
  f.local.values.set(saved, JSON.stringify(items));
  f.render();
  assert.deepEqual(f.titles(), items.map(item => item.id));
  assert.deepEqual(f.labels(), []);
  assert.equal(f.button(0)?.getAttribute("aria-pressed"), "true");
  const list = f.host.querySelector("#mdblist-lists");
  const control = f.button(30);
  control.focus();
  control.click();
  assert.equal(document.activeElement, control);
  assert.equal(control.getAttribute("aria-pressed"), "true");
  assert.deepEqual(f.titles(), ["Zulu", "Missing", "Show", "Broken"]);
  assert.deepEqual(f.labels(), ["30 min", "Time unknown", "Time unknown", "Time unknown"]);
  assert.match(f.summary(), /1 fits.*3 unknown/);
  f.button(60).click();
  assert.deepEqual(f.titles(), ["Zulu", "A", "Missing", "Show", "Broken"]);
  f.button(120).click();
  assert.deepEqual(f.titles(), ["Zulu", "A", "B", "Missing", "Show", "Broken"]);
  assert.equal(f.local.writes.length, 0);
  const sort = f.section().querySelector("select");
  sort.value = "az";
  sort.dispatchEvent(new FakeEvent("change", { bubbles: true }));
  assert.deepEqual(f.titles(), ["A", "B", "Broken", "Missing", "Show", "Zulu"]);
  assert.equal(f.section().querySelector("select"), sort);
  f.button(0).click();
  assert.deepEqual(f.titles(), ["A", "B", "Broken", "C", "Missing", "Show", "Zulu"]);
  assert.deepEqual(f.labels(), []);
  assert.equal(f.summary(), "");
  assert.equal(f.host.querySelector("#mdblist-lists"), list);
  assert.equal(f.local.writes.length, 1);
  assert.equal(f.local.values.get(saved), JSON.stringify(items));
});

test("only an admitted exact play shortens a film or identifies the current episode, down to the last millisecond", async () => {
  const f = await page();
  const show = { id: "tt2", type: "series", name: "Series" };
  const items = [film("tt1", "2h"), show, film("tt2", "121 min"), film("tt3"), film("tt4"), film("old")];
  f.local.values.set(saved, JSON.stringify(items));
  f.local.values.set(history, JSON.stringify([{ ...film("old"), resumeId: "old", position: 1200, duration: 1800, updatedAt: 1 }]));
  f.store.recordProgress(items[0], 5400, 7200);
  f.store.recordProgress({ ...show, resumeId: "tt2:3:7" }, 300, 1800);
  f.store.recordProgress({ ...items[3], resumeId: "different-cut" }, 1200, 1500);
  f.store.recordProgress(items[4], 1200, 3000.001);
  f.render();
  f.button(30).click();
  assert.deepEqual(f.titles(), ["tt1", "Series", "tt3", "old"]);
  assert.deepEqual(f.labels(), ["30 min left", "S3E7 · 25 min left", "Time unknown", "Time unknown"]);
  assert.match(f.summary(), /2 fit.*2 unknown/);
  f.store.clearProgress("tt1");
  assert.deepEqual(f.titles(), ["Series", "tt3", "old"]);
  f.store.recordProgress({ ...show, resumeId: "tt2:3:7" }, 1710, 1800);
  assert.deepEqual(f.labels(), ["Time unknown", "Time unknown", "Time unknown"]);
  f.button(60).click();
  assert.deepEqual(f.labels(), ["Time unknown", "Time unknown", "31 min left", "Time unknown"]);
});

test("one scoped history read covers browser, account and watchlist in milliseconds without borrowing a different binding", async () => {
  const f = await page({ account: "time" });
  const { setNativeProfiles } = await import("./profiles.ts" + f.query);
  const profile = { ...roster[0], binding: "first", look: {}, restricted: false };
  const movie = film("tt4"), long = film("tt7"), unknown = film("tt8");
  const view = { scope: "account.time", profiles: [profile], libraryByProfile: { owner: [movie, long, unknown] },
    watchlistByProfile: { owner: [long, movie] }, watchRemovalsByProfile: {}, continueByProfile: { owner: [
      { ...movie, resumeId: movie.id, t: 3600000, d: 5400000, updatedAt: 5 },
      { ...long, resumeId: long.id, t: 3600000, d: 5400001, updatedAt: 5 },
    ] } };
  setNativeProfiles(view.scope, view.profiles);
  f.store.setNativeAccountProjection(view);
  const raw = structuredClone(view);
  const browser = "rail-browser-saved", watch = "rail-watchlist";
  f.local.values.set(f.store.profileLocalKey(saved), JSON.stringify([movie, long]));
  f.render();
  let reads = 0;
  f.local.fault = (op, key) => { if (op === "get" && key.startsWith(history)) reads++; };
  f.button(30).click();
  assert.equal(reads, 1);
  assert.deepEqual(f.titles(), ["tt4", "tt8"]);
  assert.deepEqual(f.titles(watch), ["tt4"]);
  assert.deepEqual(f.titles(browser), ["tt4"]);
  assert.deepEqual(f.labels(browser), ["30 min left"]);
  assert.ok(f.section(watch).querySelector('[data-kind="watchlist"]'));
  assert.ok(f.section(browser).querySelector('[data-kind="lib"]'));
  assert.equal(f.section().querySelector("button"), null);
  assert.deepEqual(view, raw);
  const retired = f.button(120);
  f.store.setNativeAccountProjection({ ...view, profiles: [{ ...profile, binding: "second" }] });
  retired.click();
  assert.doesNotMatch(f.host.textContent, /min left/);
});

test("removing a card updates counts, empty feedback, focus and Off without bringing it back", async () => {
  const f = await page();
  f.local.values.set(saved, JSON.stringify([film("One"), film("Two", "20m"), film("Long", "90 min")]));
  f.render();
  f.button(30).click();
  const remove = f.section().querySelector('[data-id="One"]');
  remove.focus();
  assert.ok(f.store.removeFromLibrary("One"));
  remove.closest(".card-wrap").remove();
  assert.deepEqual(f.titles(), ["Two"]);
  assert.match(f.summary(), /1 fits.*0 unknown/);
  assert.ok(document.activeElement.isConnected);
  assert.ok(f.store.removeFromLibrary("Two"));
  assert.match(f.summary(), /No titles fit.*Off/);
  f.button(0).click();
  assert.deepEqual(f.titles(), ["Long"]);
});

test("Kids, revoked sessions, detached controls and a covered Library cannot reveal timing", async () => {
  const kid = await page({ profiles: [{ ...roster[0], kids: true }] });
  kid.local.values.set(saved, JSON.stringify([film("Kids", "2h")]));
  kid.render();
  assert.equal(kid.button(30), null);
  assert.deepEqual(kid.titles(), ["Kids"]);
  assert.deepEqual(kid.labels(), []);
  const f = await page();
  f.local.values.set(saved, JSON.stringify([film("Adult", "10min")]));
  f.render();
  const old = f.button(30);
  f.render();
  old.click();
  assert.deepEqual(f.labels(), []);
  const stale = f.button(30);
  f.disposeLibrary();
  stale.click();
  assert.deepEqual(f.labels(), []);
  f.render();
  f.button(30).click();
  assert.deepEqual(f.labels(), ["10 min"]);
  f.local.values.set(active, "other");
  window.dispatchEvent(new Event("vortx:profile-changed"));
  assert.doesNotMatch(f.host.textContent, /10 min/);
  f.local.values.set(active, "owner");
  f.render();
  f.button(30).click();
  seedOwned(session("replacement"));
  storageEvent();
  assert.doesNotMatch(f.host.textContent, /10 min/);
});

test("the TV remote moves across the time choices, applies the limit and selects Off", async () => {
  const f = await page();
  f.local.values.set(saved, JSON.stringify([film("Over", "2h"), film("Short", "12min")]));
  f.render();
  location.search = "?tv=1";
  globalThis.getComputedStyle = () => ({ visibility: "visible" });
  globalThis.MutationObserver = class { observe() {} };
  globalThis.requestAnimationFrame = () => 0;
  const tv = await import("./tvnav.ts" + f.query);
  tv.initTvPlatform();
  assert.equal(document.documentElement.classList.contains("tv"), true);
  [0, 30, 60, 120].forEach((v, i) => {
    f.button(v).getBoundingClientRect = () => ({ left: i * 120, right: i * 120 + 100, top: 0, bottom: 30, width: 100, height: 30 });
  });
  f.button(0).focus();
  const press = key => document.activeElement.dispatchEvent(keydown(key));
  press("ArrowRight");
  assert.equal(document.activeElement, f.button(30));
  press("Enter");
  assert.deepEqual(f.titles(), ["Short"]);
  press("ArrowLeft");
  press("Enter");
  assert.deepEqual(f.titles(), ["Over", "Short"]);
});

test("admitted completions use full replay length, with no progress from a retired movie or finished show", async () => {
  const { readFileSync } = await import("node:fs");
  const doc = JSON.parse(readFileSync(new URL("./fixtures/native-sync-carrier.json", import.meta.url))).cases[0].document;
  const native = doc.nativeSync, watch = native.watches[native.ownerProfileId];
  const f = await page({ account: native.scope.slice("account.".length) });
  const { setNativeProfiles } = await import("./profiles.ts" + f.query);
  const { projectNativeSync } = await import("./nativeSyncProjection.ts" + f.query);
  watch.contexts["tt-history"].durationMs = 5400000;
  watch.log["tt-saved:1:2"].watched_at = watch.log["tt-saved:1:2"].resume_at;
  const project = () => {
    const view = projectNativeSync(doc);
    setNativeProfiles(view.scope, view.profiles.map(row => ({ ...row, restricted: false, look: {} })));
    f.store.setNativeAccountProjection(view);
  };
  project();
  const browser = "rail-browser-saved";
  f.local.values.set(f.store.profileLocalKey(saved), JSON.stringify([film("tt-history")]));
  f.render();
  f.button(30).click();
  assert.match(f.host.textContent, /replay/i);
  assert.deepEqual(f.titles(browser), []);
  assert.deepEqual(f.labels(), ["Time unknown"]);
  f.button(120).click();
  assert.deepEqual(f.labels(browser), ["90 min"]);
  watch.log["tt-history"].reset_at = watch.log["tt-history"].watched_at + 1;
  project();
  assert.deepEqual(f.labels(browser), ["Time unknown"]);
});

test("changing earlier titles preserves the focused title, and removal never arms a second remove action", async () => {
  const f = await page();
  f.local.values.set(saved, JSON.stringify(["One", "Two", "Three"].map(id => film(id, "20 min"))));
  f.render();
  f.button(30).click();
  const target = f.section().querySelector('[data-id="Two"]');
  target.focus();
  f.store.removeFromLibrary("One");
  assert.equal(document.activeElement.dataset.id, "Two");
  f.store.removeFromLibrary("Two");
  assert.equal(document.activeElement.getAttribute("href"), "#/detail/movie/Three");
  f.button(30).focus();
  f.render(); // the Watchlist receiver can repaint a mounted visit
  assert.equal(f.button(30).getAttribute("aria-pressed"), "true");
  assert.equal(document.activeElement, f.button(30));
  f.disposeLibrary();
  f.render();
  assert.equal(f.button(0).getAttribute("aria-pressed"), "true");
});

test("desktop reads a large list once per change without native calls or guessing a length after removal", async () => {
  const f = await page();
  location.origin = "https://web.vortx.tv";
  let calls = 0;
  globalThis.__TAURI__ = { core: { invoke() { calls++; throw Error("not a local time source"); } } };
  try {
    const { isDesktop } = await import("./desktop.ts" + f.query);
    assert.ok(isDesktop());
    const rows = Array.from({ length: 100 }, (_, i) => film("title" + i, i % 2 ? "31 min" : "30 min"));
    f.local.values.set(saved, JSON.stringify(rows));
    f.render();
    let reads = 0;
    f.local.fault = (op, key) => { if (op === "get" && key === saved) reads++; };
    f.button(30).click();
    assert.equal(f.titles().length, 50);
    assert.equal(reads, 1);
    f.local.values.set(saved, JSON.stringify([film("Missing")]));
    window.dispatchEvent(Object.assign(new Event("storage"), { key: saved }));
    assert.deepEqual(f.titles(), ["Missing"]);
    assert.deepEqual(f.labels(), ["Time unknown"]);
    assert.equal(reads, 2);
    assert.equal(calls, 0);
  } finally {
    delete globalThis.__TAURI__;
  }
});

test("a newly populated account row joins the active limit, then clears without another page load", async () => {
  const f = await page({ account: "arrival" });
  const { setNativeProfiles } = await import("./profiles.ts" + f.query);
  const profile = { ...roster[0], binding: "first", look: {}, restricted: false };
  const initial = { scope: "account.arrival", profiles: [profile], libraryByProfile: { owner: [] },
    watchlistByProfile: { owner: [] }, watchRemovalsByProfile: {}, continueByProfile: { owner: [] } };
  setNativeProfiles(initial.scope, initial.profiles);
  f.store.setNativeAccountProjection(initial);
  f.local.values.set(f.store.profileLocalKey(saved), JSON.stringify([film("A", "60 min")]));
  f.render();
  f.button(30).click();
  const incoming = { ...initial, libraryByProfile: { owner: [film("New"), film("Later")] },
    continueByProfile: { owner: [{ ...film("Later"), t: 15000, d: 4800000, updatedAt: 3, resumeId: "Later" }] } };
  f.store.setNativeAccountProjection(incoming);
  assert.deepEqual(f.titles(), ["New"]);
  assert.match(f.summary(), /0 fit.*1 unknown/);
  f.store.setNativeAccountProjection(initial);
  assert.deepEqual(f.titles(), []);
  assert.match(f.section().textContent, /No titles in this profile/);
});

test("an unavailable active viewer clears timing and offers a safe way back", async () => {
  const f = await page();
  f.local.values.set(saved, JSON.stringify([film("Previous", "20 min")]));
  f.render();
  f.button(30).click();
  const stale = f.button(60);
  f.local.fault = (op, key) => { if (op === "get" && key === active) throw Error("blocked"); };
  stale.click();
  assert.doesNotMatch(f.host.textContent, /Previous|20 min/);
  assert.match(f.host.textContent, /Reopen Library/);
  f.local.fault = undefined;
  stale.click();
  assert.equal(f.button(30), null);
  f.render();
  assert.equal(f.button(0).getAttribute("aria-pressed"), "true");
});

test("Detail navigation clears an already timed Library before dropping the viewer guard", async () => {
  const f = await page();
  f.local.values.set(saved, JSON.stringify([film("Previous", "90 min")]));
  f.store.recordProgress(film("Previous"), 4500, 5400);
  f.render();
  const stale = f.button(30);
  stale.click();
  assert.deepEqual(f.labels(), ["15 min left"]);
  f.disposeLibrary(); // The detail overlay leaves the main host connected.
  assert.ok(f.host.isConnected);
  f.local.values.set(active, "other");
  window.dispatchEvent(new Event("vortx:profile-changed"));
  seedOwned(session("replacement"));
  storageEvent();
  stale.click();
  assert.equal(stale.isConnected, false);
  assert.doesNotMatch(f.host.textContent, /Previous|15 min left/);
});

test("movie timing crosses the 30-title rail cap with native, pending and local removal rules intact", async () => {
  const { readFileSync } = await import("node:fs");
  const doc = JSON.parse(readFileSync(new URL("./fixtures/native-sync-carrier.json", import.meta.url))).cases[0].document;
  const native = doc.nativeSync, watch = native.watches[native.ownerProfileId] = { log: {}, contexts: {} };
  const f = await page({ account: native.scope.slice("account.".length) });
  const { setNativeProfiles } = await import("./profiles.ts" + f.query);
  const { projectNativeSync } = await import("./nativeSyncProjection.ts" + f.query);
  for (let i = 1; i <= 31; i++) {
    const id = "tt" + (1000 + i);
    watch.log[id] = { resume_ms: 600000, resume_at: 1500000000 + i };
    watch.contexts[id] = { metaId: id, videoId: id, name: id, type: "movie", durationMs: 5400000, updatedAt: 1500000000 + i };
  }
  const pending = { addons: [], progress: {} };
  const project = () => {
    const view = projectNativeSync(doc);
    setNativeProfiles(view.scope, view.profiles.map(row => ({ ...row, restricted: false, look: {} })));
    f.store.setNativeAccountProjection(view, () => pending);
    return view;
  };
  const view = project(), original = structuredClone(view), browser = "rail-browser-saved";
  const oldest = film("tt1001");
  f.local.values.set(f.store.profileLocalKey(saved), JSON.stringify([oldest, film("tt1002")]));
  f.render();
  f.button(30).click();
  assert.deepEqual(f.titles(browser), []);
  f.button(120).click();
  assert.deepEqual(f.labels(browser), ["80 min left", "80 min left"]);
  assert.equal(f.store.continueWatching().length, 30);
  assert.ok(!f.store.webProgressEntries().some(entry => entry.id === oldest.id));
  assert.deepEqual(view, original);

  pending.progress[""] = { entries: [{ id: oldest.id, type: "movie", v: oldest.id, t: 4800, d: 5400, lastWatched: 1 }] };
  f.button(30).click();
  assert.deepEqual(f.labels(browser), ["10 min left"]);
  pending.progress[""] = { tombstones: [{ keys: ["movie\u001fimdb:tt1001"], removedAt: 1 }] };
  f.button(30).click();
  assert.deepEqual(f.labels(browser), ["Time unknown"]);
  pending.progress = {};
  f.store.recordProgress(oldest, 4500, 5400);
  f.button(30).click();
  assert.deepEqual(f.labels(browser), ["15 min left"]);
  f.store.clearProgress(oldest.id);
  assert.deepEqual(f.labels(browser), ["Time unknown"]);
  f.local.values.delete(f.store.profileLocalKey("vortx.web.cw.removed.v1"));
  watch.log[oldest.id].reset_at = 1500000002;
  project();
  assert.deepEqual(f.labels(browser), ["Time unknown"]);
  watch.log[oldest.id].reset_at = 0;
  watch.log[oldest.id].removed_at = 1500000002;
  project();
  assert.deepEqual(f.labels(browser), ["Time unknown"]);
});

test("a native resume can time only its accepted title and episode", async () => {
  const { readFileSync } = await import("node:fs");
  const doc = JSON.parse(readFileSync(new URL("./fixtures/native-sync-carrier.json", import.meta.url))).cases[0].document;
  const native = doc.nativeSync, watch = native.watches[native.ownerProfileId] = { log: {}, contexts: {} };
  const f = await page({ account: native.scope.slice("account.".length) });
  const { setNativeProfiles } = await import("./profiles.ts" + f.query);
  const { projectNativeSync, nativeWatchHistory } = await import("./nativeSyncProjection.ts" + f.query);
  for (const [log, title, video, type] of [
    ["tt501", "tt501", "tt501", "movie"],
    ["tt502", "tt503", "tt503", "movie"],
    ["tt504:1:1", "tt504", "tt504:1:2", "series"],
  ]) {
    watch.log[log] = { resume_ms: 4800000, resume_at: 1500000001 };
    watch.contexts[log] = { metaId: title, videoId: video, name: title, type, durationMs: 5400000, updatedAt: 1500000001 };
  }
  const view = projectNativeSync(doc);
  setNativeProfiles(view.scope, view.profiles.map(row => ({ ...row, restricted: false, look: {} })));
  f.store.setNativeAccountProjection(view);
  assert.equal(nativeWatchHistory(view.profiles.find(row => row.main)).skipped, 2);
  f.local.values.set(f.store.profileLocalKey(saved), JSON.stringify([film("tt501"), film("tt503"), { ...film("tt504"), type: "series" }]));
  f.render();
  f.button(30).click();
  assert.deepEqual(f.labels("rail-browser-saved"), ["10 min left", "Time unknown", "Time unknown"]);
});
