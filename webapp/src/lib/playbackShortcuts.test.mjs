import test from "node:test";
import assert from "node:assert/strict";
import { fresh, seedOwned, session } from "./auth-adoption.fixtures.mjs";

// A fresh authority per case keeps guest deletion separate from account rebinds.
async function fixture(account = false) {
  const { local, query, vault } = await fresh();
  if (account) seedOwned(session("shortcut-account"));
  vault.startSessionAuthority();
  const profiles = await import("./profiles.ts" + query);
  const store = await import("./store.ts" + query);
  const { viewerLocal } = await import("./viewerLocal.ts" + query);
  const viewer = () => viewerLocal("playback-shortcuts");
  const id = profiles.activeProfileId();
  const scope = "account.shortcut-account";
  const admit = rows => {
    store.setNativeAccountProjection({ scope, profiles: rows });
    profiles.setNativeProfiles(scope, rows.map(row => ({ ...row, look: {}, restricted: !!row.locked })));
    local.values.set("vortx.web.activeProfile.v1." + scope, rows.at(-1).id);
  };
  return { viewer, id, profiles, local, admit };
}

test("deleted profiles retire all three playback shortcut maps without touching another profile", async () => {
  const { id, viewer, profiles, local: { values } } = await fixture();
  const original = viewer().key + ".web";
  values.set(original, "keep");
  const other = profiles.addProfile("Shortcut viewer", "blue");
  const base = viewer().key;
  const keys = [".web", ".tv", ".native"].map(mode => base + mode);
  keys.forEach(key => values.set(key, "{}"));
  values.set(base + ".other", "keep");
  profiles.setActiveProfile(id);
  profiles.deleteProfile(other.id);
  assert.deepEqual(keys.filter(key => values.has(key)), []);
  assert.equal(values.get(original), "keep");
  assert.equal(values.get(base + ".other"), "keep");
});

test("playback shortcuts retire on a reused account row, native deletion and locked or shared rebinds", async () => {
  const { id, viewer, profiles, local: { values }, admit } = await fixture(true);
  const bind = main => profiles.mergeSyncedProfiles([{ id: main, name: "Owner", main: true }], new Set([id]));
  const save = view => {
    const key = view.key + ".native";
    values.set(key, JSON.stringify({ KeyK: { short: "seekForward", long: "none" } }));
    return key;
  };
  bind("original");
  const old = viewer();
  const legacy = save(old);
  bind("replacement");
  assert.equal(values.has(legacy), false);
  assert.equal(old.current(), false);
  const parent = { id: "first", name: "Owner", binding: "original", main: true };
  const shared = { id: "another", name: "Other", binding: JSON.stringify({ account: { kind: "shared", value: "first" } }) };
  admit([parent, shared]);
  const native = save(viewer());
  admit([parent, shared]);
  assert.ok(values.has(native));
  admit([{ ...parent, binding: "replacement" }, shared]);
  assert.equal(values.has(native), false);
  const next = save(viewer());
  admit([parent]);
  assert.equal(values.has(next), false);
  admit([{ ...parent, locked: true }, shared]);
  assert.equal(viewer(), null);
});
