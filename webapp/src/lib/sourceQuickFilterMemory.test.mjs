import test from "node:test";
import assert from "node:assert/strict";
import { fresh, seedOwned, session } from "./auth-adoption.fixtures.mjs";

const NONE = { cache: "all", range: null, codec: null };
const PICK = { ...NONE, range: "dv", codec: "hevc" };
const PREFIX = "vortx.web.source-filters.";
const slots = f => [...f.local.values.keys()].filter(key => key.startsWith(PREFIX));

async function fixture(account, prior) {
  const f = await fresh();
  if (prior) f.local.values = new Map(prior);
  f.local.setItem("vortx.web.profiles.v1", JSON.stringify([
    { id: "one", name: "A", look: {} }, { id: "two", name: "B", look: {} }, { id: "child", name: "C", kids: true },
  ]));
  f.local.setItem("vortx.web.activeProfile.v1", "one");
  if (account) seedOwned(account);
  f.vault.startSessionAuthority();
  const store = await import("./store.ts" + f.query);
  const profiles = await import("./profiles.ts" + f.query);
  const { sourceFilterMemory } = await import("./sourceQuickFilterMemory.ts" + f.query);
  return { ...f, store, profiles, edit: (id = "one", extra = {}) => sourceFilterMemory({ id, ...extra }) };
}

test("remember filters starts on and stores only fixed visible facets, never search, media or account data", async () => {
  const f = await fixture();
  const editor = f.edit();
  assert.equal(editor.enabled, true);
  assert.deepEqual(editor.filters(), NONE);
  assert.equal(slots(f).length, 0);
  for (const invalid of [{ range: "other" }, { codec: "unknown-url" }, { cache: "confirmed" },
    { range: ["dv"] }, { search: "private" }, { url: "https://secret.invalid" }])
    assert.equal(editor.save({ ...PICK, ...invalid }), false);
  assert.equal(editor.save(PICK), true);
  assert.deepEqual(f.edit().filters(), PICK);
  const [key] = slots(f);
  assert.equal(slots(f).length, 1);
  assert.match(key.slice(PREFIX.length), /^[a-f0-9]+$/);
  assert.doesNotMatch(f.local.values.get(key), /one|two|secret|search|query|url|http/i);
  assert.doesNotMatch(f.store.exportBackup(), /source-filters|rememberQuickFilters|hevc/i);
  assert.equal(editor.save(NONE), true);
  assert.deepEqual(f.edit().filters(), NONE);
});

test("Off clears the remembered pair, stays off and cannot be undone by a stale source list", async () => {
  const f = await fixture();
  assert.equal(f.edit().save(PICK), true);
  const stale = f.edit();
  assert.equal(f.edit().toggle(), true);
  assert.equal(f.edit().enabled, false);
  assert.equal(stale.save(PICK), false);
  assert.deepEqual(stale.filters(), NONE);
  assert.equal(f.edit().save(PICK), false);
  assert.doesNotMatch(f.local.values.get(slots(f)[0]), /"dv"|hevc/);
  assert.equal(f.edit().toggle(), true);
  assert.equal(f.edit().enabled, true);
  assert.deepEqual(f.edit().filters(), NONE);
});

test("the active profile owns its filters, deleting it leaves neighbours intact", async () => {
  const f = await fixture();
  const a = f.edit();
  assert.ok(a.save(PICK));
  assert.equal(f.edit("two"), null);
  assert.equal(f.edit("one", { kids: true }), null);
  assert.equal(f.edit("one", { restricted: true }), null);
  assert.equal(f.edit("one", { nativeBinding: "other" }), null);
  f.profiles.setActiveProfile("two");
  const b = f.edit("two");
  assert.deepEqual(b.filters(), NONE);
  assert.equal(b.toggle(), true);
  assert.equal(slots(f).length, 2);
  assert.deepEqual(a.filters(), NONE);
  f.profiles.deleteProfile("two");
  assert.equal(slots(f).length, 1);
  assert.deepEqual(f.edit().filters(), PICK);
  assert.equal(a.save(NONE), false);
  assert.equal(b.toggle(), false);
  f.profiles.setActiveProfile("child");
  assert.equal(f.edit("child"), null);
});

test("a synced profile restores selections only for the same binding and owner", async () => {
  async function synced(byte, binding, prior) {
    const account = session("test-viewer", byte);
    const f = await fixture(account, prior);
    const scope = "account." + account.account.id;
    const profile = { id: "main", name: "Main", binding, main: true, kids: false, look: {}, restricted: false };
    f.local.setItem("vortx.web.activeProfile.v1." + scope, "main");
    f.profiles.setNativeProfiles(scope, [profile]);
    f.store.setNativeAccountProjection({ scope, profiles: [profile] });
    return { editor: f.edit("main", { nativeBinding: binding }), disk: f.local.values };
  }
  const a = await synced(1, "a");
  assert.equal(a.editor.save(PICK), true);
  assert.deepEqual((await synced(1, "a", a.disk)).editor.filters(), PICK);
  assert.deepEqual((await synced(1, "b", a.disk)).editor.filters(), NONE);
  assert.deepEqual((await synced(2, "a", a.disk)).editor.filters(), NONE);
});

test("storage failure, unknown data, a changing profile or a reset under the same IDs cannot leak a choice", async () => {
  const f = await fixture(session());
  assert.ok(f.edit().save(PICK));
  const z = await fixture(session(), f.local.values);
  assert.deepEqual(z.edit().filters(), PICK);
  const reset = await fixture(session("synthetic-a", 9), f.local.values);
  assert.deepEqual(reset.edit().filters(), NONE);
  const stale = reset.edit();
  const [key] = slots(reset);
  reset.local.values.set(key, '{"version":2,"range":"dv"}');
  assert.equal(reset.edit(), null);
  assert.equal(stale.save(PICK), false);
  assert.equal(reset.local.values.get(key), '{"version":2,"range":"dv"}');
  reset.local.values.delete(key);
  const before = reset.edit();
  reset.local.fault = () => { throw Error("storage unavailable"); };
  assert.deepEqual(before.filters(), NONE);
  assert.equal(reset.edit(), null);
  reset.local.fault = undefined;
  assert.equal(before.toggle(), false);
  const old = reset.edit();
  window.dispatchEvent(new Event("vortx:profile-changed"));
  assert.equal(old.save(PICK), false);
});
