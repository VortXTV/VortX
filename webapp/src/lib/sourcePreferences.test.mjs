import test from "node:test";
import assert from "node:assert/strict";
import { fresh, seedOwned, session } from "./auth-adoption.fixtures.mjs";

const checksOff = { hideUnknownSize: false, hideUnknownAudio: false, guardAutoQuality: false };
const stored = { ...checksOff, guardAutoQuality: true };
const descriptor = "vortx.session.v1";
const activeKey = "vortx.web.activeProfile.v1";
const rosterKey = "vortx.web.profiles.v1";
const roster = [{ id: "viewer", name: "Viewer" }, { id: "other", name: "Other" }];

async function viewer(signedIn = false) {
  const f = await fresh();
  if (signedIn) seedOwned(session());
  f.local.values.set(rosterKey, JSON.stringify(roster));
  f.local.values.set(activeKey, "viewer");
  f.vault.startSessionAuthority();
  const { sourcePreferences: current, sourcePreferenceEditor: open } = await import("./sourcePreferences.ts" + f.query);
  open().toggle("guardAutoQuality");
  assert.deepEqual(current(), stored);
  return { ...f, current, open };
}

for (const change of ["another tab", "replacement session", "orphan tab key", "orphan legacy key",
  "descriptor unavailable", "tab unavailable"]) {
  test("a cached guest loses source checks before a storage event on " + change, async () => {
    const { vault, local, tab, current, open } = await viewer();
    const authority = vault.sessionOwner();
    assert.equal(authority.mode, "guest");
    const editor = open();
    const writes = local.writes.length;
    if (change === "another tab" || change === "replacement session") {
      seedOwned(session("replacement"));
      if (change === "another tab") tab.values.clear();
    }
    if (change === "orphan tab key") tab.values.set("vortx.dk.v2", "unconfirmed");
    if (change === "orphan legacy key") tab.values.set("vortx.dk.v1", "unconfirmed");
    let reads = 0;
    local.fault = (op, key) => {
      if (op !== "get") return;
      if (key.startsWith("vortx.source-checks.")) reads++;
      if (change === "descriptor unavailable" && key === descriptor) throw Error("unavailable");
    };
    if (change === "tab unavailable") tab.fault = () => { throw Error("unavailable"); };
    assert.deepEqual(current(), checksOff);
    assert.equal(open(), null);
    assert.deepEqual(editor.values, checksOff);
    editor.toggle("hideUnknownSize");
    assert.equal(reads, 0, "do not even read the former viewer's filter record");
    assert.deepEqual(vault.sessionOwner(), authority, "guest checks do not publish a vault transition");
    local.fault = tab.fault = undefined;
    local.values.delete(descriptor);
    tab.values.clear();
    editor.toggle("hideUnknownAudio");
    assert.equal(local.writes.slice(writes).filter(([, key]) => key.startsWith("vortx.source-checks.")).length, 0);
    assert.deepEqual(editor.values, checksOff, "a retired editor stays retired");
    assert.deepEqual(open().values, stored, "reopening restores the original choices");
  });
}

test("a failed profile read retires a source editor even when storage recovers before the next click", async () => {
  const { local, current, open } = await viewer();
  const editor = open();
  const writes = local.writes.length;
  local.fault = (op, key) => { if (op === "get" && key === activeKey) throw Error("unavailable"); };
  editor.toggle("guardAutoQuality");
  local.fault = undefined;
  editor.toggle("guardAutoQuality");
  assert.equal(local.writes.length, writes);
  assert.deepEqual(current(), stored);
  open().toggle("guardAutoQuality");
  assert.deepEqual(current(), checksOff);
});

test("a persisted owner must still own both vault records before reading or editing source checks", async () => {
  const { vault, local, tab, current, open } = await viewer(true);
  assert.equal(vault.sessionOwner().mode, "persisted");
  const editor = open();
  tab.values.delete("vortx.dk.v2");
  const writes = local.writes.length;
  assert.deepEqual(current(), checksOff);
  assert.equal(open(), null);
  editor.toggle("guardAutoQuality");
  assert.equal(local.writes.length, writes);
});

test("a sign-in during a source read retires even an idle editor before the storage event", async () => {
  const { local, current, open } = await viewer();
  const editor = open();
  let switched = false;
  local.fault = (op, key) => {
    if (op === "get" && key.startsWith("vortx.source-checks.")) {
      switched = true;
      const { token, account } = session("other");
      local.values.set(descriptor, JSON.stringify({ token, account }));
    }
  };
  assert.deepEqual(current(), checksOff);
  assert.ok(switched);
  local.fault = undefined;
  local.values.delete(descriptor);
  const writes = local.writes.length;
  editor.toggle("hideUnknownAudio");
  assert.equal(local.writes.length, writes, "a fresh check cannot revive an old control");
  assert.deepEqual(open().values, stored);
});

for (const operation of ["read", "editor", "toggle", "first write", "owner change", "new restriction"]) {
  test("a profile change during the source record lookup denies " + operation, async () => {
    const { local, current, open } = await viewer(operation === "toggle");
    const blank = operation === "first write";
    if (blank) local.values.set(activeKey, "other");
    const editor = open();
    const writes = local.writes.length;
    let changed = false;
    local.fault = (op, key) => {
      if (op !== "get" || !key.startsWith("vortx.source-checks.")) return;
      changed = true;
      if (operation === "owner change") local.values.set(rosterKey, JSON.stringify([...roster].reverse()));
      else if (operation === "new restriction") local.values.set(rosterKey, JSON.stringify([{ ...roster[0], kids: true }]));
      else local.values.set(activeKey, blank ? "viewer" : "other");
    };
    if (operation === "read") assert.deepEqual(current(), checksOff);
    else if (operation === "editor") assert.equal(open(), null);
    else editor.toggle("hideUnknownSize");
    assert.ok(changed);
    local.fault = undefined;
    local.values.set(rosterKey, JSON.stringify(roster));
    local.values.set(activeKey, blank ? "other" : "viewer");
    editor.toggle("hideUnknownSize");
    assert.equal(local.writes.length, writes);
    assert.deepEqual(open().values, blank ? checksOff : stored);
  });
}

for (const change of ["another profile read", "active key event", "roster event"]) {
  test("an idle source editor cannot revive after returning to the same profile on " + change, async () => {
    const { local, current, open } = await viewer();
    const editor = open();
    const writes = local.writes.length;
    local.values.set(activeKey, "other");
    if (change === "another profile read") assert.deepEqual(current(), checksOff);
    else window.dispatchEvent(Object.assign(new Event("storage"), { key: change === "roster event" ? rosterKey : activeKey }));
    local.values.set(activeKey, "viewer");
    assert.deepEqual(current(), stored);
    editor.toggle("guardAutoQuality");
    assert.equal(local.writes.length, writes);
    assert.deepEqual(editor.values, checksOff);
  });
}

test("a replacement native binding cannot inherit a read or a control from the same account and profile", async () => {
  const { local, query, current, open } = await viewer(true);
  const profiles = await import("./profiles.ts" + query);
  const store = await import("./store.ts" + query);
  const scope = "account." + session().account.id;
  const select = binding => {
    const profile = { ...roster[0], binding, look: {}, restricted: false };
    store.setNativeAccountProjection({ scope, profiles: [profile] });
    profiles.setNativeProfiles(scope, [profile]);
  };
  select("one");
  open().toggle("guardAutoQuality");
  const editor = open();
  assert.deepEqual(editor.values, stored);
  const writes = local.writes.length;
  local.fault = (op, key) => {
    if (op === "get" && key.startsWith("vortx.source-checks.")) select("two");
  };
  assert.deepEqual(current(), checksOff);
  local.fault = undefined;
  select("one");
  editor.toggle("guardAutoQuality");
  assert.equal(local.writes.length, writes);
  assert.deepEqual(open().values, stored);
});

test("a playback decision never uses default filters after a temporary read failure", async () => {
  const { local, query, open } = await viewer();
  const { captureSourceChecks } = await import("./sourcePreferences.ts" + query);
  const check = captureSourceChecks();
  const writes = local.writes.length;
  assert.equal(check(), true);
  local.fault = (op, key) => {
    if (op === "get" && key.startsWith("vortx.source-checks.")) throw Error("unavailable");
  };
  assert.equal(check(), false);
  const unavailable = captureSourceChecks();
  local.fault = undefined;
  assert.equal(check(), false);
  assert.equal(unavailable(), false);
  assert.equal(local.writes.length, writes);
  const changed = captureSourceChecks();
  open().toggle("guardAutoQuality");
  assert.equal(changed(), false);
});
