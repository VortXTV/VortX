import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { Storage, Locks } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent } from "./fixtures/fakeDom.mjs";

const locks = new Locks(), local = new Storage();
globalThis.localStorage = local;
globalThis.sessionStorage = new Storage();
globalThis.HTMLElement = class extends EventTarget {};
globalThis.document = createFakeDom({ Base: HTMLElement }).document;
document.documentElement.style = { setProperty() {}, removeProperty() {} };
globalThis.window = new EventTarget();
globalThis.matchMedia = () => ({ matches: false });
Object.defineProperty(globalThis, "navigator", { configurable: true, value: { locks } });
globalThis.fetch = () => assert.fail("files must stay on this device");
const roster = [{ id: "first", name: "A", avatar: "A" }, { id: "second", name: "B", avatar: "B" },
  { id: "child", name: "Child", kids: true, avatar: "C" }];
local.setItem("vortx.web.profiles.v1", JSON.stringify(roster));
local.setItem("vortx.web.activeProfile.v1", "first");
const profiles = await import("./profiles.ts");
const store = await import("./store.ts");
const { historyFile } = await import("./watchHistoryFile.ts");
const { nativeWatchHistory, projectNativeSync } = await import("./nativeSyncProjection.ts");
const { historyPanel, wireHistoryPanel } = await import("../views/historyPanel.ts");
const item = { type: "movie", metaId: "tt021", videoId: "tt021", title: "<b>A</b>", watched: true,
  watchedAt: "2024-01-01T00:00:00Z", offsetMs: 0, durationMs: 12345, timesWatched: 1 };
const file = (row = item) => new TextEncoder().encode(historyFile([row], "csv"));
const current = () => store.openWatchHistory(profiles.activeProfileId(), profiles.activeProfile().nativeBinding);
const storageKeys = () => [...local.values.keys()].filter(key => key.startsWith("vortx.history."));
const tick = () => new Promise(resolve => setImmediate(resolve));

const { historyArchive } = await import("./watchHistoryDevice.ts");
function trackerFixture() {
  const snapshot = { entries: [], retired: new Map(), skipped: 0 };
  const archive = historyArchive("first", undefined, () => ({ id: "first", owner: true }), () => snapshot, () => true);
  const saved = { ...item, metaId: "tt0000101", videoId: "tt0000101", title: "Tea", watchedAt: "2023-01-01T00:00:00Z",
    timesWatched: 7, durationMs: 3600000 };
  const event = { id: 42, watched_at: "2024-02-29T12:00:00Z", type: "movie", movie: { title: saved.title, ids: { imdb: saved.metaId } } };
  const preview = (rows = [event]) => archive.preview(new TextEncoder().encode(JSON.stringify(rows)), "trakt");
  return { archive, snapshot, saved, event, preview };
}

test("tracker review counts incoming plays while a newer date retains known runtime and completed plays", async () => {
  const { archive, saved, preview } = trackerFixture();
  try {
    await archive.preview(file(saved)).confirm();
    const plan = preview();
    assert.equal(plan.plays, 1);
    assert.equal(plan.accepted, 1);
    await plan.confirm();
    assert.deepEqual(archive.read().entries, [{ ...saved, watchedAt: "2024-02-29T12:00:00Z" }]);
    assert.equal(preview().accepted, 0);
  } finally { await archive.clear(); }
});

test("tracker confirmation rejects a changed source runtime even when the same unit is eligible", async () => {
  const { archive, saved, snapshot, preview } = trackerFixture();
  try {
    snapshot.entries = [{ ...saved, at: 1672531200 }];
    const plan = preview();
    snapshot.entries[0].durationMs += 1;
    await assert.rejects(plan.confirm());
    assert.equal(storageKeys().length, 0);
    const reviewed = preview();
    assert.equal(reviewed.plays, 1);
    await reviewed.confirm();
    assert.equal(archive.read().entries[0].timesWatched, saved.timesWatched);
    assert.equal(archive.read().entries[0].durationMs, saved.durationMs + 1);
  } finally { await archive.clear(); }
});

test("tracker imports respect raw unexportable resume clocks and reject aliased event collisions", async () => {
  const { archive, saved, snapshot, event, preview } = trackerFixture();
  try {
    snapshot.canonical = id => id === "tt0000102" ? "tt0000101" : id;
    for (const id of ["tt0000101", "tt0000102"]) {
      snapshot.entries = [{ ...saved, metaId: id, videoId: id, at: 1750000000, watched: false,
        offsetMs: 2500000, timesWatched: 0, title: "x".repeat(1025) }];
      assert.equal(preview().accepted, 0);
    }
    snapshot.entries = [];
    const plan = preview();
    snapshot.entries = [{ ...saved, at: 1750000000, title: "x".repeat(1025) }];
    await assert.rejects(plan.confirm());
    snapshot.entries = [];
    assert.throws(() => preview([event, { ...event, id: 43, movie: { ...event.movie, ids: { imdb: "tt0000102" } } }]));
  } finally { await archive.clear(); }
});

test("offline tracker review confirms once without playback, rejects stale reviews and preserves progress", async () => {
  const bytes = readFileSync(new URL("../../../tests/fixtures/portable-history/trakt-v1.json", import.meta.url));
  const host = document.createElement("main");
  document.body.appendChild(host);
  host.innerHTML = historyPanel();
  const dispose = wireHistoryPanel(host, "first");
  const get = name => host.querySelector("[data-history-" + name + "]");
  async function pick() {
    get("trakt").click();
    const input = get("trakt-input");
    input.files = [new File([bytes], "plays.json")];
    input.dispatchEvent(new FakeEvent("change"));
    await tick();
  }
  const viewer = current();
  const newer = { ...item, type: "movie", metaId: "tt0000101", videoId: "tt0000101", watched: false,
    watchedAt: "2025-01-01T00:00:00Z", offsetMs: 8, timesWatched: 0 };
  try {
    await viewer.preview(file(newer)).confirm();
    await pick();
    assert.match(get("status").textContent, /2 eligible.*2 completed plays.*2 duplicate.*6 unavailable.*1 (unchanged|already)/i);
    assert.equal(get("confirm").hidden, false);
    get("cancel").click();
    assert.deepEqual(viewer.read().entries, [newer]);
    await pick();
    get("confirm").click();
    await tick();
    assert.equal(viewer.read().entries.length, 3);
    assert.deepEqual(viewer.read().entries[0], newer);
    assert.equal(viewer.confirmed().entries.length, 0);
    assert.equal(viewer.enabled(), false);
    await pick();
    assert.equal(get("confirm").hidden, true);
    assert.match(get("status").textContent, /0 eligible/i);
    await viewer.clear();
    const review = viewer.preview(bytes, "trakt");
    profiles.setActiveProfile("child");
    await assert.rejects(review.confirm());
    assert.equal(current(), null);
  } finally {
    dispose();
    profiles.setActiveProfile("first");
    await current().clear();
  }
});

test("local file import previews, merges once, preserves newer dates and cannot cross a viewer switch", async () => {
  const outgoing = [];
  store.registerCwSyncPusher(hint => outgoing.push(hint));
  const initial = current();
  const first = initial.preview(file());
  assert.equal(first.accepted, 1);
  assert.deepEqual(initial.read().entries, []);
  assert.equal(storageKeys().length, 0);
  await first.confirm();
  assert.deepEqual(initial.read().entries, [item]);
  assert.equal(initial.preview(file()).accepted, 0);
  const earlier = { ...item, watchedAt: "2022-01-01T00:00:00Z" };
  assert.equal(initial.preview(file(earlier)).accepted, 0);
  assert.deepEqual(store.continueWatching(), []);
  assert.deepEqual(store.libraryItems(), []);
  assert.deepEqual(outgoing, []);
  assert.equal(store.exportBackup().includes("tt021"), false);
  const newer = { ...item, watchedAt: "2025-01-01T00:00:00Z" };
  const plan = initial.preview(file(newer));
  profiles.setActiveProfile("second");
  assert.throws(() => initial.read());
  assert.deepEqual(current().read().entries, []);
  await current().preview(file()).confirm();
  profiles.setActiveProfile("first");
  await assert.rejects(plan.confirm());
  assert.deepEqual(current().read().entries, [item]);
  profiles.setActiveProfile("child");
  assert.equal(current(), null);
  profiles.setActiveProfile("first");
  profiles.deleteProfile("second");
  assert.equal(storageKeys().length, 1);
  await current().clear();
  assert.deepEqual(current().read().entries, []);
  assert.equal(storageKeys().length, 0);
});

test("an unrelated import or completion preserves a saved film behind a newer browser resume", async () => {
  const archive = current();
  const other = { ...item, metaId: "tt022", videoId: "tt022", title: "Other" };
  await archive.preview(file()).confirm();
  try {
    store.recordProgress({ id: item.metaId, type: item.type, name: item.title }, 21, 100);
    assert.equal(archive.read().entries[0].offsetMs, 21000);
    await archive.preview(file(other)).confirm();
    await archive.record(true);
    store.recordProgress({ id: "tt023", type: "movie", name: "Finished" }, 100, 100);
    await tick();
    assert.equal(archive.read().entries.find(row => row.videoId === item.videoId).watched, false);
    store.retirePosterSaves(); // Reload loses the session proof of the browser-only resume.
    assert.deepEqual(current().read().entries.find(row => row.videoId === item.videoId), item);
    store.clearProgress(item.metaId);
    assert.deepEqual(current().read().entries.find(row => row.videoId === item.videoId), item);
    assert.deepEqual(current().read().entries.find(row => row.videoId === other.videoId), other);
    const newer = { ...item, watchedAt: "2025-01-01T00:00:00Z", timesWatched: 2 };
    await current().preview(file(newer)).confirm();
    assert.deepEqual(current().read().entries.filter(row => row.videoId === item.videoId), [newer]);
  } finally {
    store.clearProgress(item.metaId);
    await current().clear();
  }
});

test("only a confirmed completion increments a prior play count once under the write lock", async () => {
  const archive = current();
  await archive.record(true);
  try {
    const viewed = { ...item, timesWatched: 7 };
    await archive.preview(file(viewed)).confirm();
    assert.equal(archive.preview(file(viewed)).accepted, 0);
    const end = { ...item, watchedAt: "2025-03-01T01:00:00Z" };
    locks.held = true;
    const first = archive.complete(end, () => true), duplicate = archive.complete(end, () => true);
    locks.grant();
    await first;
    locks.grant();
    await duplicate;
    locks.held = false;
    assert.equal(archive.read().entries[0].timesWatched, 8);
    await archive.preview(file({ ...viewed, timesWatched: 12, watchedAt: "2025-03-02T00:00:00Z" })).confirm();
    assert.equal(archive.read().entries[0].timesWatched, 12, "an import is never an extra play");
    const movie = { id: item.metaId, type: item.type, name: item.title };
    store.recordProgress(movie, 100, 100);
    await tick();
    assert.equal(archive.read().entries[0].timesWatched, 13);
    await archive.clear();
    await archive.preview(file({ ...viewed, timesWatched: 1_000_000 })).confirm();
    await archive.record(true);
    await archive.complete(end, () => true);
    assert.equal(archive.read().entries[0].timesWatched, 1_000_000);
    assert.equal(archive.read().entries[0].watchedAt, end.watchedAt);
  } finally {
    locks.held = false;
    await current().clear();
  }
});

test("a movie cannot take over a series ID through an unrelated episode import", async () => {
  const archive = current();
  const episode = { ...item, type: "series", videoId: item.metaId + ":1:2" };
  await archive.preview(file(episode)).confirm();
  try {
    const before = new Map(local.values);
    assert.throws(() => archive.preview(file(item)));
    assert.deepEqual(local.values, before);
    assert.deepEqual(archive.read().entries, [episode]);
  } finally { await archive.clear(); }
});

test("conflicting unsaved video identities block the whole merge before storage", async () => {
  const { historyArchive } = await import("./watchHistoryDevice.ts");
  const episode = { type: "series", metaId: "tt1", videoId: "tt1:2:3", at: 1700000000, title: "Show",
    offsetMs: 1000, durationMs: 2000, watched: false, timesWatched: 0 };
  for (const other of [{ ...episode, metaId: "tt1:2" }, { ...episode, type: "movie", metaId: episode.videoId }]) {
    const archive = historyArchive("first", undefined, () => ({ id: "first", owner: true }),
      () => ({ entries: [episode, other], retired: new Map() }), () => true);
    const before = new Map(local.values);
    assert.throws(() => archive.preview(file()));
    assert.deepEqual(local.values, before);
  }
});

test("quota failure, stale confirmation and blocked profile selection leave earlier rows untouched", async () => {
  await current().preview(file()).confirm();
  const last = current().preview(file({ ...item, watchedAt: "2025-02-01T00:00:00Z" }));
  const before = new Map(local.values);
  local.fault = (event, key) => { if (event === "before-set" && key.startsWith("vortx.history.")) throw new Error("full"); };
  await assert.rejects(last.confirm());
  local.fault = undefined;
  assert.deepEqual(local.values, before);
  const racing = current().preview(file({ ...item, watchedAt: "2025-03-01T00:00:00Z" }));
  locks.held = true;
  const commit = racing.confirm();
  local.setItem("vortx.web.activeProfile.v1", "missing");
  locks.grant();
  locks.held = false;
  await assert.rejects(commit);
  assert.equal(current(), null);
  local.setItem("vortx.web.activeProfile.v1", "first");
  assert.deepEqual(current().read().entries, [item]);
  const old = current().preview(file({ ...item, watchedAt: "2025-04-01T00:00:00Z" }));
  await current().clear();
  await assert.rejects(old.confirm(), "clearing in another view retires old previews");
});

test("browser completions are opt-in and scoped and supported partial progress exports without a service", async () => {
  const film = { id: "tt123", type: "movie", name: "A film", poster: "private" };
  assert.equal(current().read().recording, false);
  store.recordProgress(film, 100, 100);
  await tick();
  assert.deepEqual(current().read().entries, []);
  await current().record(true);
  store.recordProgress(film, 100, 100);
  await tick();
  assert.equal(current().read().entries[0].watched, true);
  assert.equal(current().read().entries[0].title, "A film");
  assert.equal(JSON.stringify(current().read().entries).includes("private"), false);
  profiles.setActiveProfile("child");
  assert.equal(current(), null);
  profiles.setActiveProfile("first");
  await current().clear();
  assert.equal(current().read().recording, false);
  store.recordProgress({ ...film, id: "tt321" }, 21, 100);
  const active = current().read().entries;
  assert.equal(active[0].watched, false);
  assert.equal(active[0].offsetMs, 21000);
  assert.equal(active[0].durationMs, 100000);
  store.clearProgress("tt321");
  assert.deepEqual(current().read().entries, []);
});

test("confirmed completions survive player teardown but pending writes still require the same viewer", async () => {
  const movie = { id: "tt11", type: "movie", name: "First" };
  let player = true, authorised = true;
  store.registerCwSyncPusher(null, () => () => authorised);
  await current().record(true);
  try {
    locks.held = true;
    store.recordProgress(movie, 90, 90, () => player);
    player = false; // Playback advanced immediately after the accepted end.
    locks.grant();
    await tick();
    assert.deepEqual(current().read().entries.map(row => row.videoId), ["tt11"]);
    player = true;
    store.recordProgress({ ...movie, id: "tt12" }, 90, 90, () => player);
    authorised = false;
    locks.grant();
    await tick();
    assert.deepEqual(current().read().entries.map(row => row.videoId), ["tt11"]);
    authorised = true;
    store.recordProgress({ ...movie, id: "tt13" }, 90, 90, () => player);
    profiles.setActiveProfile("child");
    profiles.setActiveProfile("first");
    locks.grant();
    await tick();
    assert.deepEqual(current().read().entries.map(row => row.videoId), ["tt11"]);
  } finally {
    locks.held = false;
    store.registerCwSyncPusher(null);
    await current().clear();
  }
});

test("received history includes completed titles beyond the resume window and respects resets, deletions and locked viewers", () => {
  const fixture = JSON.parse(readFileSync(new URL("./fixtures/native-sync-carrier.json", import.meta.url), "utf8"));
  const doc = structuredClone(fixture.cases[0].document), native = doc.nativeSync, owner = native.ownerProfileId;
  const log = {}, contexts = {};
  for (let number = 1; number <= 45; number++) {
    const id = "tt" + number;
    log[id] = { watched_at: 1700000000 + number, times_watched: 1 };
    contexts[id] = { metaId: id, name: "Film " + number, type: "movie", updatedAt: 1700000000 };
  }
  log.tt2.reset_at = log.tt3.removed_at = 1710000000;
  native.watches[owner] = { log, contexts };
  const snapshot = JSON.stringify(doc);
  const projected = projectNativeSync(doc);
  const viewer = projected.profiles.find(row => row.main);
  const history = nativeWatchHistory(viewer);
  assert.equal(history.entries.length, 43);
  assert.equal(history.entries.find(row => row.videoId === "tt45").title, "Film 45");
  assert.ok(!history.entries.some(row => row.metaId === "tt2" || row.metaId === "tt3"));
  assert.equal(history.retired.get("tt2"), 1710000000);
  assert.equal(projected.continueByProfile[viewer.id].length, 0);
  assert.equal(JSON.stringify(doc), snapshot);
  const record = native.profiles[owner];
  (record.profile ?? record).pin = "set";
  assert.equal(nativeWatchHistory(projectNativeSync(doc).profiles.find(row => row.main)), null);
});

async function receivedHistory(watch) {
  const fixture = JSON.parse(readFileSync(new URL("./fixtures/native-sync-carrier.json", import.meta.url), "utf8"));
  const doc = fixture.cases[0].document;
  doc.nativeSync.watches[doc.nativeSync.ownerProfileId] = watch;
  const view = projectNativeSync(doc);
  const history = nativeWatchHistory(view.profiles.find(row => row.main));
  const { historyArchive } = await import("./watchHistoryDevice.ts");
  return historyArchive("first", undefined, () => ({ id: "first", owner: true }), () => history, () => true);
}

test("completed films only carry a bounded playhead from the same event and later rewatches remain partial", async () => {
  const watched = 1710000000;
  const watch = { log: {}, contexts: {} };
  for (const [id, resume, offset, duration] of [
    ["tt1", watched - 1, 300, 500], ["tt2", watched, 300, 500], ["tt3", watched + 1, 200, 500],
    ["tt4", watched, 501, 500], ["tt5", watched, 31536000001, 0], ["tt6", watched, 300, 0],
    ["tt7", watched + 1, 0, 500], ["tt8", watched + 1, 501, 500],
  ]) {
    watch.log[id] = { watched_at: watched, resume_at: resume, resume_ms: offset, times_watched: 7 };
    watch.contexts[id] = { type: "movie", metaId: id, durationMs: duration };
  }
  const archive = await receivedHistory(watch);
  const { entries, skipped } = archive.read();
  const byId = Object.fromEntries(entries.map(row => [row.videoId, row]));
  assert.equal(byId.tt1.offsetMs, 0);
  assert.equal(byId.tt2.offsetMs, 300);
  assert.equal(byId.tt3.watched, false);
  assert.equal(byId.tt3.timesWatched, 0);
  assert.equal(byId.tt3.offsetMs, 200);
  assert.equal(Date.parse(byId.tt3.watchedAt), (watched + 1) * 1000);
  for (const id of ["tt4", "tt5", "tt7", "tt8"]) {
    assert.equal(byId[id].watched, true);
    assert.equal(byId[id].offsetMs, 0);
    assert.equal(Date.parse(byId[id].watchedAt), watched * 1000);
  }
  assert.equal(byId.tt6.offsetMs, 300);
  assert.equal(skipped, 0);
  await archive.record(true);
  try {
    await archive.complete({ ...item, metaId: "tt3", videoId: "tt3", watchedAt: "2025-05-01T00:00:00Z" }, () => true);
    assert.equal(archive.read().entries.find(row => row.videoId === "tt3").timesWatched, 8);
  } finally { await archive.clear(); }
});

test("an explicit episode context cannot move a watch or retirement to its parent or sibling", async () => {
  const context = { type: "series", metaId: "tt123" };
  const archive = await receivedHistory({
    identityLinks: [["tt123", "kitsu:456"]],
    log: {
      "tt123:1": { reset_at: 1710000000 }, "tt123:2": { watched_at: 1700000000 },
      "tt123:3": { watched_at: 1700000000 }, "tt123:4": { watched_at: 1700000000 },
    },
    contexts: {
      "tt123:1": { ...context, videoId: "tt123" }, "tt123:2": { ...context, videoId: "tt123:5" },
      "tt123:3": context, "tt123:4": { ...context, metaId: "kitsu:456", videoId: "kitsu:456:4" },
    },
  });
  const { entries, skipped } = archive.read();
  assert.deepEqual(entries.map(row => row.videoId).sort(), ["kitsu:456:4", "tt123:3"]);
  assert.equal(skipped, 2);
  const episode = n => file({ ...item, type: "series", metaId: "tt123", videoId: "tt123:" + n });
  assert.equal(archive.preview(episode(1)).accepted, 0, "the log key still owns its reset");
  assert.equal(archive.preview(episode(6)).accepted, 1, "a sibling is unaffected");
});

test("file chooser requires explicit confirmation and never renders a title as markup", async () => {
  const host = document.createElement("main");
  document.body.appendChild(host);
  host.innerHTML = historyPanel();
  const dispose = wireHistoryPanel(host, "first");
  const get = name => host.querySelector("[data-history-" + name + "]");
  const bytes = file();
  const input = get("input");
  const accepted = input.getAttribute("accept").split(",");
  for (const type of [".json", ".csv", "application/json", "text/csv", "text/comma-separated-values", "application/csv"]) {
    assert.ok(accepted.includes(type), "History chooser should accept " + type);
  }
  input.files = [new File([bytes], "watch.csv")];
  input.dispatchEvent(new FakeEvent("change"));
  await tick();
  assert.equal(get("confirm").hidden, false);
  assert.deepEqual(current().read().entries, []);
  get("confirm").click();
  await tick();
  assert.deepEqual(current().read().entries, [item]);
  get("view").click();
  await tick();
  assert.match(get("list").textContent, /<b>A<\/b>/);
  assert.equal(get("list").querySelector("b"), null);
  profiles.setActiveProfile("child");
  assert.equal(get("list").textContent, "");
  dispose();
});

test("film progress follows confirmed ends and excludes browses, imports and other profiles", async () => {
  profiles.setActiveProfile("first");
  const scope = current();
  await scope.clear();
  const film = { id: "tt0371746", type: "movie", name: "Iron Man" };
  store.recordProgress(film, 100, 100);
  await tick();
  assert.deepEqual([...store.completedMovieIds()], []);
  await scope.preview(file()).confirm();
  await scope.record(true);
  assert.deepEqual([...store.completedMovieIds()], [], "an imported file does not prove an actual end");
  store.recordProgress(film, 96, 100);
  await tick();
  assert.deepEqual([...store.completedMovieIds()], [], "the resume cutoff is not the end");
  store.recordProgress(film, 100, 100);
  await tick();
  assert.deepEqual([...store.completedMovieIds()], ["tt0371746"]);
  profiles.setActiveProfile("child");
  assert.equal(store.completedMovieIds(), null);
  const different = profiles.addProfile("Other viewer", "B");
  assert.equal(profiles.activeProfileId(), different.id);
  assert.deepEqual([...store.completedMovieIds()], []);
  profiles.setActiveProfile("first");
  profiles.deleteProfile(different.id);
  await current().clear();
  assert.deepEqual([...store.completedMovieIds()], []);
});

test("confirmed guide completions ignore partial, retired and episodic rows", async () => {
  const { confirmedMovieIds } = await import("./watchHistoryDevice.ts");
  const entry = { type: "movie", metaId: "tmdb:1726", videoId: "tt0371746", at: 15, watched: true };
  const history = { entries: [entry, { ...entry, type: "series", metaId: "tt7777777" },
    { ...entry, watched: false, metaId: "tt0000001" }], retired: new Map() };
  assert.deepEqual([...confirmedMovieIds(history)], ["tmdb:1726"]);
  for (const key of [entry.metaId, entry.videoId]) {
    history.retired = new Map([[key, 15]]);
    assert.deepEqual([...confirmedMovieIds(history)], []);
    history.retired.set(key, 12);
    assert.deepEqual([...confirmedMovieIds(history)], ["tmdb:1726"]);
  }
});
