import test from "node:test";
import assert from "node:assert/strict";
import { fresh, seedOwned, session } from "./auth-adoption.fixtures.mjs";

const binding = (kind, value) => JSON.stringify({ account: { kind, value }, revision: 0 });
const primary = { id: "main", name: "Owner", main: true, kids: false, binding: binding("own", "first") };
const second = { id: "second", name: "Secondary", kids: false, binding: binding("shared", "main") };

async function fixture(account = session(), previous) {
  const f = await fresh();
  if (previous) f.local.values = new Map(previous);
  seedOwned(account);
  f.vault.startSessionAuthority();
  const scope = "account." + account.account.id;
  const profiles = await import("./profiles.ts" + f.query);
  const store = await import("./store.ts" + f.query);
  const { cinemaPreferences } = await import("./cinemaIntro.ts" + f.query);
  const admit = rows => {
    store.setNativeAccountProjection({ scope, profiles: rows });
    profiles.setNativeProfiles(scope, rows.map(row => ({ ...row, look: {}, restricted: !!(row.pending || row.kids || row.locked) })));
    localStorage.setItem("vortx.web.activeProfile.v1." + scope, rows.at(-1).id);
    window.dispatchEvent(new Event("vortx:profile-changed"));
  };
  return { ...f, open: cinemaPreferences, admit };
}

test("profile removal, shared parent rebind, restriction and account reset each retire cinema permission", async () => {
  const f = await fixture();
  for (const rows of [[primary], [{ ...primary, kids: true }, second], [{ ...primary, locked: true }, second],
    [{ ...primary, pending: true }, second], [{ ...primary, binding: binding("own", "rebound") }, second]]) {
    f.admit([primary, second]);
    const enabled = f.open();
    assert.equal(enabled.choices.enabled, false);
    assert.ok(enabled.toggle("toggle-cinema-intro"));
    f.admit([primary, { ...second, name: "Changed" }]);
    assert.equal(f.open().choices.enabled, true);
    f.admit(rows);
    assert.equal(enabled.current(), false);
    assert.equal(enabled.toggle("toggle-cinema-intro"), false);
    assert.equal([...f.local.values.keys()].some(key => key.endsWith(".cinema-intro")), false);
    assert.ok(!f.open()?.choices.enabled);
  }
  f.admit([primary, second]);
  assert.ok(f.open().toggle("toggle-cinema-intro"));
  const reset = await fixture(session("synthetic-a", 9), f.local.values);
  reset.admit([primary, second]);
  assert.equal(reset.open().choices.enabled, false);
});
