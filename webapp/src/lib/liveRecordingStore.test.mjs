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
