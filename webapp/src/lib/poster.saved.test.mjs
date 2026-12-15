import assert from "node:assert/strict";
import { beforeEach, test } from "node:test";
import { readFileSync } from "node:fs";
import { Storage, loginCandidate, seedOwned, session, storageEvent } from "./auth-adoption.fixtures.mjs";
import { createFakeDom } from "./fixtures/fakeDom.mjs";

const local = globalThis.localStorage = new Storage();
globalThis.sessionStorage = new Storage();
globalThis.window = new EventTarget();
globalThis.document = createFakeDom().document;
globalThis.matchMedia = () => ({ matches: false });
let requests = 0;
globalThis.fetch = () => { requests++; throw new Error("Poster membership must be local"); };
const profilesKey = "vortx.web.profiles.v1", active = "vortx.web.activeProfile.v1", key = "vortx.web.library.v1";
const roster = [{ id: "owner", name: "Owner" }, { id: "other", name: "Other" }];
local.values.set(profilesKey, JSON.stringify(roster));
local.values.set(active, "owner");
const fixture = JSON.parse(readFileSync(new URL("./fixtures/native-sync-carrier.json", import.meta.url), "utf8")).cases[0].document;
const account = session(fixture.nativeSync.scope.slice("account.".length));
seedOwned(account);
const vault = await import("./vault.ts");
vault.startSessionAuthority();
const board = await import("../views/board.ts");
const store = await import("./store.ts");
const profiles = await import("./profiles.ts");
const { projectNativeSync } = await import("./nativeSyncProjection.ts");
const movie = { id: "same:1", type: "movie", name: "Film" };
const show = { ...movie, type: "series", name: "Series" };
const host = document.body;
const render = (...items) => { host.innerHTML = items.map(item => board.posterCard(item)).join(""); };
const marked = () => host.querySelectorAll(".poster").map(card => {
  const badge = card.querySelector(".poster-saved");
  if (!badge || badge.hasAttribute("hidden")) return false;
  assert.equal(badge.getAttribute("aria-label"), "Saved in Library");
  assert.equal(badge.getAttribute("role"), "img");
  assert.equal(badge.getAttribute("tabindex"), null);
  return true;
});
const storage = key => window.dispatchEvent(Object.assign(new Event("storage"), { key }));
board.initSavedPosters();
beforeEach(() => {
  host.innerHTML = "";
  profiles.setNativeProfiles("", null);
  store.setNativeAccountProjection(null);
  local.values.set(active, "owner");
  local.values.set(profilesKey, JSON.stringify(roster));
  local.values.delete(key);
  local.values.delete(key + ".other");
  local.fault = undefined;
  storageEvent();
  storage(key);
});

test("one save updates duplicate cards in place, without confusing a different type, focus, or progress", () => {
  render(movie, show, movie);
  const first = host.querySelector(".poster");
  first.focus();
  assert.deepEqual(marked(), [false, false, false]);
  assert.equal(store.toggleLibrary(movie), true);
  assert.deepEqual(marked(), [true, false, true]);
  assert.equal(document.activeElement, first);
  assert.equal(host.querySelector(".poster"), first);
  assert.equal(store.toggleLibrary(movie), false);
  assert.deepEqual(marked(), [false, false, false]);
  store.toggleLibrary(show);
  host.innerHTML = board.removableCard(show, "cw", "Remove from Continue Watching", 0.42);
  assert.deepEqual(marked(), [true]);
  assert.equal(store.removeFromLibrary(show.id), true);
  assert.deepEqual(marked(), [false]);
  assert.match(host.querySelector(".cw-progress").innerHTML, /42%/);
  assert.equal(host.querySelector(".card-remove").getAttribute("aria-label"), "Remove from Continue Watching");
});

test("membership uses the selected profile and retires on a cached Kids change or unreadable storage", () => {
  local.values.set(key, JSON.stringify([movie]));
  local.values.set(key + ".other", JSON.stringify([show]));
  store.mergeLibrary([movie]);
  store.mergeLibraryForScope("other", [show]);
  storage(key);
  render(movie, show);
  assert.deepEqual(marked(), [true, false]);
  local.values.set(active, "other");
  window.dispatchEvent(new Event("vortx:profile-changed"));
  assert.deepEqual(marked(), [false, true]);
  local.values.set(profilesKey, JSON.stringify([roster[0], { ...roster[1], kids: true }]));
  storage(profilesKey);
  assert.deepEqual(marked(), [false, false]);
  local.values.set(profilesKey, JSON.stringify(roster));
  storage(profilesKey);
  assert.deepEqual(marked(), [false, true]);
  local.fault = (op, k) => { if (op === "get" && k === active) throw new Error("unavailable"); };
  storage(active);
  assert.deepEqual(marked(), [false, false]);
});

test("a private browser profile is admitted once, never resampled as Owner during a save lookup", () => {
  local.values.set(key, JSON.stringify([movie]));
  local.values.set(key + ".other", JSON.stringify([show]));
  store.mergeLibrary([movie]);
  store.mergeLibraryForScope("other", [show]);
  local.values.set(active, "other");
  let reads = 0;
  local.fault = (op, k) => {
    if (op === "get" && k === active && ++reads === 3) throw new Error("unavailable");
  };
  storage(active);
  render(movie, show);
  assert.deepEqual(marked(), [false, true]);
  assert.equal(reads, 1);
});

test("native account and browser saves use the same admitted private profile and binding", () => {
  const view = projectNativeSync(fixture);
  const owner = view.profiles.find(row => row.main);
  const other = { ...owner, id: "other", main: false, binding: "private" };
  view.profiles = [owner, other];
  view.libraryByProfile = { [owner.id]: [movie], [other.id]: [show] };
  const activeKey = active + "." + view.scope;
  const browser = { id: "private-local", type: "movie", name: "Browser save" };
  const otherKey = key + "." + encodeURIComponent(view.scope) + "." + other.id + "." + encodeURIComponent(other.binding);
  local.values.set(activeKey, other.id);
  local.values.set(otherKey, JSON.stringify([browser]));
  try {
    profiles.setNativeProfiles(view.scope, view.profiles.map(row => ({ ...row, restricted: false, look: {} })));
    store.setNativeAccountProjection(view);
    let reads = 0;
    local.fault = (op, k) => {
      if (op === "get" && k === activeKey && ++reads === 5) throw new Error("unavailable");
    };
    storage(activeKey);
    render(movie, show, browser);
    assert.deepEqual(marked(), [false, true, true]);
    assert.equal(reads, 1);
    local.fault = (op, k) => { if (op === "get" && k === activeKey) throw new Error("unavailable"); };
    storage(activeKey);
    assert.deepEqual(marked(), [false, false, false]);
    local.fault = undefined;
    other.binding = "replacement";
    storage(activeKey);
    assert.deepEqual(marked(), [false, false, false]);
  } finally {
    local.fault = undefined;
    local.values.delete(activeKey);
    local.values.delete(otherKey);
  }
});

test("a live native save is distinct from a tombstone, account watchlist, blocked scope and protected profiles", () => {
  const sample = structuredClone(fixture);
  const owner = sample.nativeSync.ownerProfileId, identity = movie.type + ":" + movie.id;
  const record = { addedAt: 5, removedAt: 0, valueAt: 5, value: { ...movie, kind: "standard" } };
  sample.nativeSync.libraries[owner] = { records: { [identity]: record }, order: { updatedAt: 1, ids: [identity] } };
  function publish(flags = {}) {
    const view = projectNativeSync(sample);
    Object.assign(view.profiles.find(row => row.id === owner), flags);
    view.watchlistByProfile[owner] = [show];
    profiles.setNativeProfiles(view.scope, view.profiles.map(profile => ({ ...profile, restricted: false, look: {} })));
    store.setNativeAccountProjection(view);
    window.dispatchEvent(new Event("vortx:addons-changed"));
  }
  publish();
  render(movie, show);
  assert.deepEqual(marked(), [true, false]);
  for (const flags of [{ pending: true }, { locked: true }, { kids: true }]) {
    publish(flags);
    assert.deepEqual(marked(), [false, false]);
  }
  publish();
  assert.deepEqual(marked(), [true, false]);
  record.removedAt = 6;
  publish();
  assert.deepEqual(marked(), [false, false]);
  record.addedAt = 7;
  publish();
  assert.deepEqual(marked(), [true, false]);
  seedOwned(session("other-account"));
  storage(key);
  assert.deepEqual(marked(), [false, false], "stale session must retire before its delayed storage event");
  storageEvent();
  assert.deepEqual(marked(), [false, false], "retired account must not outlive a session change");
  seedOwned(account);
  storageEvent();
  publish();
  assert.deepEqual(marked(), [true, false]);
  store.setNativeAccountProjection(null);
  assert.deepEqual(marked(), [false, false], "a retired projection cannot keep stale saves visible");
  publish();
  store.blockNativeAccountProjection("blocked");
  assert.deepEqual(marked(), [false, false]);
});

test("a 300-card render uses a single local index, preserving all storage and issuing no requests", () => {
  local.values.set(key, JSON.stringify([null, movie, { id: "broken" }]));
  store.mergeLibrary([movie]);
  const writes = local.writes.length;
  let reads = 0;
  local.fault = (op, k) => { if (op === "get" && k === key) reads++; };
  storage(key);
  render(...Array(300).fill(movie));
  assert.equal(marked().filter(Boolean).length, 300);
  assert.equal(reads, 1);
  assert.equal(writes, local.writes.length);
  assert.equal(requests, 0);
});

test("signed-in legacy saves need current evidence, even when hydration has nothing new to write", () => {
  local.values.set(key, JSON.stringify([movie]));
  storage(key);
  render(movie);
  assert.deepEqual(marked(), [false], "an earlier account's merged row has no current provenance");
  const writes = local.writes.length;
  assert.equal(store.mergeLibrary([show]), false, "legacy merge still keys rows by id");
  assert.deepEqual(marked(), [false], "matching the id alone is insufficient");
  assert.equal(store.mergeLibrary([movie]), false);
  assert.deepEqual(marked(), [true]);
  assert.equal(store.mergeLibrary([]), false);
  assert.deepEqual(marked(), [false]);
  assert.equal(local.writes.length, writes);
});

test("a different account cannot inherit a prior viewer's merged legacy saves", () => {
  store.mergeLibrary([movie]);
  render(movie);
  assert.deepEqual(marked(), [true]);
  seedOwned(session("replacement"));
  storageEvent();
  assert.deepEqual(marked(), [false]);
  storage(key);
  render(movie);
  assert.deepEqual(marked(), [false]);
  const next = { ...show, id: "viewer-b" };
  render(movie, next);
  assert.equal(store.toggleLibrary(next), true);
  assert.deepEqual(marked(), [false, true], "the current viewer can still save a new title");
  assert.equal(store.toggleLibrary(next), false);
  assert.deepEqual(marked(), [false, false]);
  store.mergeLibrary([next]);
  assert.deepEqual(marked(), [false, true]);
  seedOwned(account);
  storageEvent();
  assert.deepEqual(marked(), [false, false], "returning to a prior session requires fresh evidence");
});

test("a failed badge read cannot publish revocation, while an actual ownership guard still does", () => {
  store.mergeLibrary([movie]);
  render(movie);
  assert.deepEqual(marked(), [true]);
  const before = vault.sessionOwner();
  let notifications = 0;
  const stop = vault.onSessionAuthority(() => notifications++);
  try {
    local.fault = (op, k) => { if (op === "get" && k === "vortx.session.v1") throw new Error("unavailable"); };
    storage(key);
    assert.deepEqual(marked(), [false]);
    assert.equal(notifications, 0);
    assert.deepEqual(vault.sessionOwner(), before);
    assert.equal(vault.captureSessionOwnership(before.session)(), false);
    assert.equal(notifications, 1);
    assert.equal(vault.sessionOwner().mode, "blocked");
  } finally {
    stop();
    local.fault = undefined;
  }
});

for (const mode of ["guest", "memory"]) {
  test(mode + " on relaunch hides retained legacy rows and can add and remove its own saves", async () => {
    const previous = { window, localStorage, sessionStorage };
    globalThis.window = new EventTarget();
    globalThis.localStorage = new Storage();
    globalThis.sessionStorage = new Storage();
    try {
      localStorage.values.set(profilesKey, JSON.stringify(roster));
      localStorage.values.set(active, "owner");
      localStorage.values.set(key, JSON.stringify([movie]));
      const query = "?auth-fixture=poster-" + mode;
      const auth = await import("./vault.ts" + query);
      auth.startSessionAuthority();
      if (mode === "memory") {
        const attempt = await loginCandidate(auth, session("current-memory"));
        assert.equal(auth.completeMemoryOnly(attempt).status, "memory-only");
      }
      const cards = await import("../views/board.ts" + query);
      const saves = await import("./store.ts" + query);
      cards.initSavedPosters();
      const fresh = { ...show, id: "mine" };
      host.innerHTML = cards.posterCard(movie) + cards.posterCard(fresh);
      assert.deepEqual(marked(), [false, false]);
      assert.equal(saves.toggleLibrary(fresh), true);
      assert.deepEqual(marked(), [false, true]);
      const before = auth.sessionOwner();
      localStorage.fault = (op, k) => { if (op === "get" && k === "vortx.session.v1") throw new Error("unavailable"); };
      storage(key);
      assert.deepEqual(marked(), [false, false]);
      assert.deepEqual(auth.sessionOwner(), before);
      localStorage.fault = undefined;
      assert.equal(saves.toggleLibrary(fresh), false);
      assert.deepEqual(marked(), [false, false]);
    } finally { Object.assign(globalThis, previous); }
  });
}
