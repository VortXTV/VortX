import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { fresh, seedOwned, session } from "./auth-adoption.fixtures.mjs";

const scope = "account." + session().account.id;
const active = "vortx.web.activeProfile.v1";
async function fixture(account = session(), previous) {
  const f = await fresh();
  if (previous) f.local.values = new Map(previous);
  seedOwned(account);
  f.vault.startSessionAuthority();
  const profiles = await import("./profiles.ts" + f.query);
  const store = await import("./store.ts" + f.query);
  const { advisoryPreferences } = await import("./contentAdvisories.ts" + f.query);
  const admit = rows => {
    store.setNativeAccountProjection({ scope, profiles: rows });
    profiles.setNativeProfiles(scope, rows.map(row => ({ ...row, look: {}, restricted: !!(row.pending || row.kids || row.locked) })));
    localStorage.setItem(active + "." + scope, rows.at(-1).id);
    window.dispatchEvent(new Event("vortx:profile-changed"));
  };
  return { ...f, open: advisoryPreferences, admit };
}
const binding = (kind, value) => JSON.stringify({ account: { kind, value }, revision: 0 });
const primary = { id: "main", name: "Owner", main: true, kids: false, binding: binding("own", "first") };
const second = { id: "second", name: "Secondary", kids: false, binding: binding("shared", "main") };

test("real native parental projection rejects maturity ceilings, missing parental proof and PIN markers", async () => {
  const f = await fixture();
  const { projectNativeSync } = await import("./nativeSyncProjection.ts" + f.query);
  const doc = JSON.parse(readFileSync(new URL("./fixtures/native-sync-carrier.json", import.meta.url), "utf8")).cases[0].document;
  const row = doc.nativeSync.profiles[doc.nativeSync.ownerProfileId].profile;
  const set = parental => {
    row.parental = parental;
    f.admit(projectNativeSync(doc).profiles.filter(p => p.main));
  };
  set({ kids: false });
  const before = f.open();
  assert.ok(before.configure("toggle-advisories", {}));
  for (const flags of [{ kids: false, maturityCeiling: 12 }, {}, { kids: false, pin: "synthetic" }, { kids: true }]) {
    set(flags);
    assert.equal(f.open(), undefined);
    assert.equal(before.current(), false);
  }
  set({ kids: false });
  assert.equal(f.open().choices.enabled, false, "retirement survives profile reinstatement");
});

test("profile deletion, parent restriction, account reset and shared-parent rebind cannot revive local guides", async () => {
  const f = await fixture();
  f.admit([primary, second]);
  const enabled = f.open();
  assert.ok(enabled.configure("toggle-advisories", {}));
  assert.ok(enabled.update(enabled.target(["movie", "synthetic title id"]), [{ category: "language", severity: "Mild", spoiler: true }]));
  assert.doesNotMatch(JSON.stringify([...f.local.values]), /synthetic title id/);
  f.admit([primary, second]);
  assert.equal(f.open().choices.enabled, true);
  const saved = new Map(f.local.values);
  f.admit([primary]);
  assert.equal([...f.local.values.keys()].some(key => key.endsWith(".advisories")), false);
  f.admit([primary, second]);
  assert.equal(f.open().choices.enabled, false);
  assert.ok(f.open().configure("toggle-advisories", {}));
  f.admit([{ ...primary, binding: binding("own", "changed") }, second]);
  assert.equal(f.open().choices.enabled, false);
  for (const flag of ["kids", "pending", "locked"]) {
    f.admit([{ ...primary, [flag]: true }, second]);
    assert.equal(f.open(), undefined);
  }
  const reset = await fixture(session("synthetic-a", 9), saved);
  reset.admit([primary, second]);
  assert.equal(reset.open().choices.enabled, false);
  assert.deepEqual(reset.open().choices.guides, {});
});

test("agenda follows and channel corrections retire alongside local guides on shared-profile changes", async () => {
  const f = await fixture();
  const { AgendaMemory } = await import("./liveAgenda.ts" + f.query);
  const { sourcePreferenceProfile } = await import("./store.ts" + f.query);
  const { hiddenRecommendations } = await import("./hiddenRecommendations.ts" + f.query);
  const { recommendationRestricted } = await import("./nativeSyncProjection.ts" + f.query);
  const open = () => {
    const account = session().account.id;
    const profile = sourcePreferenceProfile(account);
    const viewer = hiddenRecommendations();
    if (profile) return new AgendaMemory(localStorage, { ...profile, account }, () => !!viewer?.current(), viewer?.owner);
  };
  const id = n => String(n).repeat(64);
  for (const rows of [[primary], [{ ...primary, locked: true }, second], [primary, { ...second, [recommendationRestricted]: true }],
    [{ ...primary, binding: binding("own", "replacement") }, second]]) {
    f.admit([primary, second]);
    const before = open();
    assert.ok(before.toggle(id(1)));
    assert.ok(before.correct(id(2), id(3)));
    f.admit([primary, { ...second, name: "Renamed" }]);
    assert.ok(open().follows.has(id(1)));
    assert.equal(open().channels.get(id(2)), id(3));
    f.admit(rows);
    assert.equal(localStorage.getItem(before.key), null);
    assert.equal(before.toggle(id(4)), false);
    assert.equal(open()?.follows.size, 0);
    f.admit([primary, second]);
    assert.equal(open().follows.size, 0);
    assert.equal(open().channels.size, 0);
  }
});
