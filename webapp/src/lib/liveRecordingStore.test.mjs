import assert from "node:assert/strict";
import { test } from "node:test";
import { fresh, seedOwned, session } from "./auth-adoption.fixtures.mjs";

const store = () => import("./liveRecordingStore.ts");
const station = "station." + "a".repeat(64), id = "b".repeat(32), time = 1800000000000;

test("saved files commit one part at a time, enforce a profile cap and expire exactly at seven days", async () => {
  const { appendRecording, prune, validShelf, MAX_SAVED } = await store();
  const shelf = { rules: [], files: [] };
  const recording = { id, station, start: time, target: 4 };
  appendRecording(shelf, recording, 4, 188);
  appendRecording(shelf, recording, 2, 376);
  assert.equal(shelf.files[0].bytes, 564);
  assert.deepEqual(shelf.files[0].durations, [4, 2]);
  assert.ok(validShelf(shelf));
  assert.equal(validShelf({ ...shelf, rules: [{ url: "private" }] }), false);
  assert.equal(validShelf({ ...shelf, files: [{ ...shelf.files[0], url: "private" }] }), false);
  assert.equal(validShelf({ ...shelf, files: [{ ...shelf.files[0], bytes: -100 }] }), false);
  assert.throws(() => appendRecording(shelf, recording, 4, MAX_SAVED));
  assert.throws(() => appendRecording(shelf, { ...recording, station: "station." + "d".repeat(64) }, 4, 188));
  assert.deepEqual(prune(shelf, time + 7 * 86400000 - 1), []);
  assert.deepEqual(prune(shelf, time + 7 * 86400000), [id]);
  assert.equal(shelf.files.length, 0);
});

test("only the same admitted adult can reopen a local slot, profile removal and signout retire its database", async t => {
  const { query, local } = await fresh();
  const calls = [];
  const prior = globalThis.indexedDB;
  globalThis.indexedDB = { deleteDatabase(name) { calls.push(name); } };
  t.after(() => { globalThis.indexedDB = prior; });
  const guide = await import("./liveGuide.ts" + query);
  const { recordingOwner } = await import("./liveRecordingStore.ts" + query);
  const people = [{ id: "first", name: "One", look: {} }, { id: "second", name: "Two", look: {} }];
  const roster = () => local.setItem("vortx.web.profiles.v1", JSON.stringify(people));
  roster();
  const choose = id => local.setItem("vortx.web.activeProfile.v1", id);
  choose("first");
  const owner = recordingOwner();
  assert.ok(owner?.current());
  const first = owner.database();
  assert.match(first, /^vortx\.live\.recordings\.[a-f0-9]{32}$/);
  assert.equal(recordingOwner().database(), first);
  choose("second");
  assert.equal(owner.current(), false);
  const second = recordingOwner().database();
  assert.notEqual(first, second);
  people[1].kids = true;
  roster();
  assert.equal(recordingOwner(), undefined);
  people[1].kids = false;
  people[1].restricted = true;
  roster();
  assert.equal(recordingOwner(), undefined);
  guide.forgetLiveProfile("first");
  assert.deepEqual(calls, [first]);
  guide.purgeAllLiveMemory();
  assert.deepEqual(calls, [first, second]);
  assert.equal([...local.values.keys()].filter(key => key.startsWith("vortx.live.")).length, 0);
});

test("the same account and shared binding can reopen recordings only with the same data key", async t => {
  const deleted = [], prior = globalThis.indexedDB;
  globalThis.indexedDB = { deleteDatabase(name) { deleted.push(name); } };
  t.after(() => { globalThis.indexedDB = prior; });
  async function admit(key, previous, parent = "first") {
    const { local, vault, query } = await fresh();
    if (previous) local.values = new Map(previous);
    const account = session("synthetic-a", key);
    seedOwned(account);
    vault.startSessionAuthority();
    const scope = "account." + account.account.id;
    const profiles = await import("./profiles.ts" + query);
    const store = await import("./store.ts" + query);
    const { recordingOwner } = await import("./liveRecordingStore.ts" + query);
    const binding = (kind, value) => JSON.stringify({ account: { kind, value }, revision: 0 });
    const rows = [{ id: "main", name: "Main", main: true, kids: false, binding: binding("own", parent) },
      { id: "viewer", name: "Viewer", kids: false, binding: binding("shared", "main") }];
    store.setNativeAccountProjection({ scope, profiles: rows });
    profiles.setNativeProfiles(scope, rows.map(row => ({ ...row, look: {}, restricted: false })));
    local.setItem("vortx.web.activeProfile.v1." + scope, "viewer");
    window.dispatchEvent(new Event("vortx:profile-changed"));
    return { owner: recordingOwner(), local };
  }
  const first = await admit(3);
  const original = first.owner.database();
  const same = await admit(3, first.local.values);
  assert.equal(same.owner.database(), original);
  assert.equal(same.owner.stamp, first.owner.stamp);
  const reset = await admit(9, same.local.values);
  assert.notEqual(reset.owner.stamp, first.owner.stamp);
  const replaced = reset.owner.database();
  assert.notEqual(replaced, original);
  assert.deepEqual(deleted, [original]);
  const again = await admit(9, reset.local.values);
  assert.equal(again.owner.database(), replaced);
  const rebound = await admit(9, again.local.values, "other");
  assert.notEqual(rebound.owner.database(), replaced);
  assert.notEqual(rebound.owner.stamp, again.owner.stamp);
});

test("breaks require the same retained capture and reader, never touch media, and disappear on removal", async t => {
  const { RecordingStore, validBreaks, breakAt } = await store();
  const file = { id, station, start: time, target: 4, durations: [4, 4], bytes: 376 };
  const ranges = [[0, 1200], [1200, 2500], [3000, 5600]];
  assert.ok(validBreaks(ranges, 8000));
  assert.deepEqual(breakAt(ranges, 1200, 8000), ranges[1]);
  assert.equal(breakAt(ranges, 2500, 8000), undefined);
  assert.equal(breakAt(ranges, 4499, 5000), undefined);
  for (const bad of [false, [[0, 0]], [[-1, 1]], [[1, 8000]], [[4, 3]], [[1, Infinity]], [[1.5, 2]],
    [[4, 6], [5, 10]], [[6, 7], [1, 2]], [[1, 2, 3]], [null], new Array(4), Array.from({ length: 65 }, (_, i) => [i, i + 1])]) {
    assert.equal(validBreaks(bad, 8000), false);
    assert.equal(breakAt(bad, 1, 8000), undefined);
  }
  t.mock.method(Date, "now", () => time + 6000);
  let current = true;
  const owner = { current: () => current, stamp: "x".repeat(64) };
  const index = { stamp: owner.stamp, files: [structuredClone(file)], rules: [] };
  const shelf = new Map([["index", index]]), parts = new Map();
  // Run the real store callbacks with a minimal queued IndexedDB transaction.
  const db = { transaction() {
    let aborted = false;
    const queue = [];
    const tx = { abort() { aborted = true; }, objectStore(name) {
      const table = name === "shelf" ? shelf : parts;
      return {
        get(key) { const req = {}; queue.push(() => { req.result = structuredClone(table.get(key)); req.onsuccess?.(); }); return req; },
        put(value, key) { table.set(key, structuredClone(value)); },
        delete(key) { table.delete(key); },
      };
    } };
    queueMicrotask(() => { while (!aborted && queue.length) queue.shift()(); if (aborted) tx.onabort(); else tx.oncomplete?.(); });
    return tx;
  } };
  const reader = new RecordingStore(db, owner, () => true);
  const live = () => true;
  await assert.rejects(reader.breaks(file, live, ranges));
  assert.ok(await reader.claim(file));
  assert.deepEqual(await reader.breaks(file, live, ranges), ranges);
  assert.deepEqual(await reader.breaks(file, live), ranges);
  assert.deepEqual(index.files[0], file);
  assert.equal(parts.size, 0);
  await assert.rejects(reader.breaks(file, () => false, []));
  await assert.rejects(reader.breaks(file, live, [[0, 9000]]));
  const key = "breaks." + id, saved = structuredClone(shelf.get(key));
  assert.ok(saved);
  index.files[0].durations = [3.5, 4];
  await assert.rejects(reader.breaks(file, live));
  assert.deepEqual(await reader.breaks(index.files[0], live), []);
  index.files[0].durations = [4, 4];
  shelf.set(key, { ...saved, ranges: [[1, 3], [2, 4]] });
  assert.deepEqual(await reader.breaks(file, live), []);
  shelf.set(key, saved);
  assert.deepEqual(await reader.breaks(file, live, []), []);
  assert.equal(shelf.has(key), false);
  await reader.breaks(file, live, ranges);
  current = false;
  await assert.rejects(reader.breaks(file, live));
  current = true;
  reader.release(file);
  await reader.manage(file, "remove", live);
  assert.equal(shelf.has(key), false);
});
