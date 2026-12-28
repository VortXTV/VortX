import test from "node:test";
import assert from "node:assert/strict";
import { fresh, seedOwned, session, storageEvent } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent } from "./fixtures/fakeDom.mjs";

const film = { type: "movie", id: "tt14901", name: "Harbour" };
const roster = [{ id: "first", name: "First", look: {} }, { id: "other", name: "Second", look: {} },
  { id: "kid", name: "Kids", kids: true, look: {} }];
const active = "vortx.web.activeProfile.v1";
const tick = () => new Promise(resolve => setImmediate(resolve));
async function setup() {
  const { vault, local, query } = await fresh();
  globalThis.HTMLElement = class extends EventTarget {};
  const doc = globalThis.document = createFakeDom({ Base: HTMLElement }).document;
  doc.documentElement.style = { setProperty() {}, removeProperty() {} };
  doc.body.innerHTML = '<main id="main"></main>';
  Object.assign(window, { setInterval: () => 1, clearInterval() {} });
  local.setItem("vortx.web.profiles.v1", JSON.stringify(roster));
  local.setItem(active, "first");
  vault.startSessionAuthority();
  const store = await import("./store.ts" + query);
  const profiles = await import("./profiles.ts" + query);
  const player = await import("./player.ts" + query);
  const { historyPanel, wireHistoryPanel } = await import("../views/historyPanel.ts" + query);
  const host = doc.getElementById("main");
  const archive = () => store.openWatchHistory(profiles.activeProfileId());
  function panel() {
    host.innerHTML = historyPanel();
    const close = wireHistoryPanel(host, profiles.activeProfileId());
    const toggle = host.querySelector("[data-history-rewatches]");
    assert.ok(toggle && !toggle.hidden, "an eligible adult has an explicit device-only choice");
    return { toggle, close };
  }
  function play(item = film) {
    const video = Object.assign(new EventTarget(), { currentTime: 0, duration: 100, readyState: 4, ended: false, played: { length: 1, start: () => 0, end: () => 100 } });
    const close = player.__playerTestHooks.wireProgress(video, item, () => true);
    const sample = (time, ended = false) => {
      Object.assign(video, { currentTime: time, ended });
      video.dispatchEvent(new Event(ended ? "ended" : "timeupdate"));
    };
    return { sample, end: () => sample(100, true), close, ranges(...spans) {
      video.played = { length: spans.length, start: i => spans[i][0], end: i => spans[i][1] };
      sample(100, true);
    }, scrub() {
      video.dispatchEvent(new Event("seeking"));
      video.played = { length: 1, start: () => 99, end: () => 100 };
      sample(100, true);
    } };
  }
  const enable = async () => {
    const { toggle, close } = panel();
    assert.equal(toggle.getAttribute("aria-pressed"), "false");
    toggle.click();
    await tick();
    assert.equal(toggle.getAttribute("aria-pressed"), "true");
    close();
  };
  const count = () => archive()?.movieCounts()?.count(film.id) ?? 0;
  return { local, query, host, store, profiles, archive, play, enable, panel, count };
}

test("only distinct confirmed movie plays after consent count, never imported totals, progress, marks or a rewind", async () => {
  const f = await setup();
  f.play().end();
  await f.enable();
  const { historyFile } = await import("./watchHistoryFile.ts" + f.query);
  await f.archive().preview(new TextEncoder().encode(historyFile([{ type: "movie", metaId: film.id, videoId: film.id,
    title: film.name, watchedAt: "2025-01-01T00:00:00Z", watched: true, offsetMs: 0, durationMs: 100000, timesWatched: 50 }], "json"))).confirm();
  f.store.recordProgress(film, 100, 100);
  f.play({ ...film, type: "series", resumeId: film.id + ":1:2" }).end();
  f.play({ ...film, resumeId: film.id + ":1:2" }).end();
  const back = f.play();
  back.sample(100);
  back.close();
  const cut = f.play();
  cut.sample(58, true);
  await tick();
  assert.equal(f.count(), 0);
  const first = f.play();
  first.end();
  first.end();
  first.sample(12);
  first.end();
  await tick();
  assert.equal(f.count(), 1);
  f.play().end();
  await tick();
  assert.equal(f.count(), 2);
  assert.equal(f.archive().enabled(), false, "the count setting does not enable file history");
  assert.equal(f.archive().read().entries[0].timesWatched, 50);
  const record = [...f.local.values.entries()].find(([key]) => key.endsWith(".rewatches"));
  assert.ok(record);
  assert.doesNotMatch(record.join(""), /Harbour|tt14901|first/);
  assert.ok(!f.store.exportBackup().includes("rewatches"));
  await f.archive().clear();
  assert.equal(f.count(), 0);
  assert.equal(f.local.getItem(record[0]), null);
});

test("real Home, Library, sorting, Detail and hide-watched use one device index per snapshot", async () => {
  const f = await setup();
  await f.enable();
  f.play().end();
  await tick();
  f.store.toggleLibrary(film);
  const library = await import("../views/library.ts" + f.query);
  library.renderLibrary(f.host);
  assert.equal(f.host.querySelector(".movie-rewatch"), null);
  f.play().end();
  await tick();
  const badge = () => f.host.querySelector(".movie-rewatch");
  assert.equal(badge()?.getAttribute("aria-label"), "Watched 2 times on this device");
  assert.equal(badge()?.textContent, "2×");
  const sort = f.host.querySelector("select");
  sort.value = "az";
  sort.dispatchEvent(new FakeEvent("change"));
  assert.ok(badge());
  library.disposeLibrary();
  const addon = { transportUrl: "https://example.invalid/manifest.json", manifest: { id: "fixture", name: "Fixture",
    resources: ["meta", "catalog"], types: ["movie"], catalogs: [{ type: "movie", id: "films", name: "Films" }] } };
  f.local.setItem("vortx.web.addons.v1", JSON.stringify([addon.transportUrl]));
  globalThis.fetch = async url => Response.json(url.includes("/catalog/") ? { metas: [film,
    ...Array.from({ length: 38 }, (_, i) => ({ ...film, id: "tt2" + i }))] } : { meta: film });
  location.hash = "#/";
  const board = await import("../views/board.ts" + f.query);
  let reads = 0;
  f.local.fault = (event, key) => { if (event === "get" && key.endsWith(".rewatches")) reads++; };
  await board.loadBoard([addon], board.renderBoardShell(f.host, [addon]));
  assert.equal(f.host.querySelectorAll(".movie-rewatch").length, 1);
  assert.ok(reads < 8, "the badge must not load a history file or its index per card");
  f.local.fault = undefined;
  board.disposeFeatured();
  const detail = await import("../views/detail.ts" + f.query);
  location.hash = "#/detail/movie/" + film.id;
  await detail.openDetail(f.host, [addon], "movie", film.id);
  assert.equal(badge()?.textContent, "Watched 2 times on this device");
  const control = f.host.querySelector('[data-action="private-playback"]');
  assert.ok(control);
  await detail.handleDetailClick(control);
  assert.equal(badge(), null);
  detail.closeDetail();
  const viewer = (await import("./homeChoices.ts" + f.query)).openHomeChoices();
  assert.ok(viewer.save({ ...viewer.choices, watch: { visibility: "hide", split: false, recent: false } }));
  library.renderLibrary(f.host);
  assert.equal(badge(), null);
  library.disposeLibrary();
});

test("the current viewer owns the control, storage and painted badges through deletion, denial and opt-out", async () => {
  const f = await setup();
  await f.enable();
  f.play().end();
  f.play().end();
  await tick();
  const { toggle, close } = f.panel();
  f.local.setItem(active, "other");
  toggle.click();
  await tick();
  close();
  assert.equal(f.count(), 0);
  f.local.setItem(active, "kid");
  assert.equal(f.archive(), null);
  f.local.setItem(active, "first");
  assert.equal(f.count(), 2);
  f.store.toggleLibrary(film);
  const library = await import("../views/library.ts" + f.query);
  library.renderLibrary(f.host);
  assert.ok(f.host.querySelector(".movie-rewatch"));
  f.local.setItem(active, "kid");
  window.dispatchEvent(Object.assign(new Event("storage"), { key: active }));
  assert.equal(f.host.querySelector(".movie-rewatch"), null);
  library.disposeLibrary();
  f.profiles.setActiveProfile("first");
  const p = f.panel();
  p.toggle.click();
  await tick();
  assert.equal(f.count(), 0);
  p.close();
  f.profiles.setActiveProfile("other");
  await f.enable();
  f.play().end();
  await tick();
  f.profiles.setActiveProfile("first");
  f.profiles.deleteProfile("other");
  assert.ok(![...f.local.values.keys()].some(key => key.endsWith(".rewatches")));
  seedOwned(session("unverified"));
  storageEvent();
  assert.equal(f.archive()?.movieCounts() ?? null, null);
});

test("only a play opened after the current grant with real playback can contribute", async () => {
  const f = await setup();
  const beforeConsent = f.play();
  await f.enable();
  beforeConsent.end();
  assert.equal(f.count(), 0, "a pre-consent play cannot be adopted at EOF");
  f.play().scrub();
  assert.equal(f.count(), 0, "a seek to the end cannot count");
  const old = f.play();
  const { toggle, close } = f.panel();
  toggle.click();
  toggle.click();
  close();
  old.end();
  assert.equal(f.count(), 0, "turning counts back on requires a new play");
  f.play().end();
  assert.equal(f.count(), 1);
  const erased = f.play();
  await f.archive().clear();
  await f.enable();
  erased.end();
  assert.equal(f.count(), 0);
});

test("a resumed tail, disjoint scrub, or repeated overlap cannot manufacture a whole movie", async () => {
  const f = await setup();
  await f.enable();
  f.play().ranges([94,100]);
  f.play().ranges([0,45], [90,100]);
  f.play().ranges([0,65], [40,100]);
  assert.equal(f.count(), 0);
  f.play().ranges([0,48], [52,100]);
  assert.equal(f.count(), 1);
});

test("opting out during a stale film end never restores permission or carries a count into a new grant", async () => {
  for (const reenable of [false, true]) {
    const f = await setup();
    await f.enable();
    const previous = f.archive().movieCounts(), oldPlay = f.play();
    let disabled = false;
    f.local.fault = (event, key) => {
      if (event !== "before-set" || !key.startsWith("vortx.web.movie-counts.")) return;
      f.local.fault = undefined;
      disabled = previous.setEnabled(false);
      if (reenable) assert.ok(f.archive().movieCounts().setEnabled(true));
    };
    oldPlay.end();
    await tick();
    assert.ok(disabled);
    assert.equal(f.archive().movieCounts().on, reenable);
    assert.equal(f.count(), 0);
    if (!reenable) assert.ok(![...f.local.values.keys()].some(key => key.startsWith("vortx.web.movie-counts.")));
  }
});

test("a viewer losing consent between fetching the grant and reading its film rows cannot paint a badge", async () => {
  const f = await setup();
  await f.enable();
  f.play().end();
  await tick();
  const snapshot = f.archive().movieCounts();
  assert.ok(snapshot.permitted());
  const key = [...f.local.values.keys()].find(k => k.endsWith(".rewatches"));
  let removed = false;
  f.local.fault = (event, name) => {
    if (event === "get" && name.startsWith(key + ".")) removed = f.local.values.delete(key);
  };
  assert.equal(f.archive().movieCounts(), null);
  assert.ok(removed);
  assert.equal(snapshot.permitted(), false);
});

test("changing the synced owner retires the reused local viewer history and recording permission", async () => {
  const f = await fresh();
  seedOwned(session("test"));
  f.local.setItem("vortx.web.profiles.v1", JSON.stringify([roster[0]]));
  f.vault.startSessionAuthority();
  const profiles = await import("./profiles.ts" + f.query);
  const store = await import("./store.ts" + f.query);
  const api = await import("./account.ts" + f.query);
  api.currentSession();
  const profile = (id, main) => ({ id, main, name: "Test", locked: false, pinHash: "", settings: { isKids: false } });
  const select = (id, others = [], changes = {}) => api.applySyncDoc({ vortx: {
    profiles: [profile(id, true), ...others.map(other => profile(other, false))], ...changes,
  } });
  const open = () => store.openWatchHistory(profiles.activeProfileId());
  select("remote-a");
  const prior = open();
  assert.ok(prior.movieCounts().setEnabled(true));
  await prior.record(true);
  await prior.previewMarks("tt10", () => ["tt10:1:1"]).confirm();
  assert.equal(prior.markedEpisodes("tt10").size, 1);
  select("remote-b");
  assert.equal(open().movieCounts().on, false);
  assert.equal(open().enabled(), false);
  assert.equal(open().markedEpisodes("tt10").size, 0);

  select("remote-a", ["extra"]);
  assert.equal(open().markedEpisodes("tt10").size, 1, "returning owner keeps their own history");
  profiles.setActiveProfile("extra");
  const other = open();
  await other.record(true);
  await other.previewMarks("tt10", () => ["tt10:1:2"]).confirm();
  profiles.setActiveProfile("first");
  select("remote-a", [], { deletedProfiles: ["extra"] });
  select("remote-a", ["extra"]);
  profiles.setActiveProfile("extra");
  assert.equal(open().enabled(), false);
  assert.equal(open().markedEpisodes("tt10").size, 0);
  select("remote-a", ["extra"], { roster: [{ id: "extra", parental: { maturityCeiling: 12 } }] });
  assert.equal(open(), null);
});

test("a second tab revokes the visible count choice and stale buttons cannot re-enable it", async () => {
  const f = await setup();
  await f.enable();
  const p = f.panel();
  const key = [...f.local.values.keys()].find(key => key.endsWith(".rewatches"));
  const old = f.archive().movieCounts();
  f.local.removeItem(key);
  window.dispatchEvent(Object.assign(new Event("storage"), { key }));
  assert.equal(p.toggle.getAttribute("aria-pressed"), "false");
  assert.equal(old.setEnabled(false), false);
  f.local.fault = (kind, name) => { if (kind === "before-set" && name === key) throw Error("quota"); };
  p.toggle.click();
  assert.equal(p.toggle.getAttribute("aria-pressed"), "false");
  assert.match(f.host.querySelector("[data-history-status]").textContent, /could not save/i);
  f.local.fault = undefined;
  f.local.setItem(key, '{"rows":[["fake-id",200]]}');
  window.dispatchEvent(Object.assign(new Event("storage"), { key }));
  assert.ok(f.host.querySelector("[data-history-counts]").hidden);
  assert.equal(f.count(), 0);
  p.close();
});
