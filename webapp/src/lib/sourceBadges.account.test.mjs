import test from "node:test";
import assert from "node:assert/strict";
import { fresh, seedOwned, session } from "./auth-adoption.fixtures.mjs";

const doc = {vortx:{profiles:[
  {id:"owner", name:"Owner", main:true, settings:{}},
  {id:"friend", name:"Friend", main:false, settings:{}},
]}};
const signedIn = session("viewer-a");
async function reopen(previous, user = signedIn) {
  const f = await fresh();
  if (previous) {
    f.local.values = new Map(previous.local.values);
    f.tab.values = new Map(previous.tab.values);
  }
  if (user) seedOwned(user);
  else {
    f.local.removeItem("vortx.session.v1");
    f.tab.removeItem("vortx.dk.v2");
  }
  const account = await import("./account.ts" + f.query);
  const profiles = await import("./profiles.ts" + f.query);
  const settings = await import("./settings.ts" + f.query);
  const badges = await import("./sourceBadgeSettings.ts" + f.query);
  account.currentSession();
  if (user) account.applySyncDoc(doc);
  return {...f, account, profiles, settings, badges};
}

test("same-account reload preserves the active overlay and owner choices, while another account starts clean", async (t) => {
  // Keep the account retry queue offline and discard pending writes with this synthetic realm.
  t.mock.timers.enable({ apis:["setTimeout"] });
  const a = await reopen();
  const {STYLE, SEEN, TINTS, badgeSettings, BADGE_DEFAULTS} = a.badges;
  const friend = {[STYLE]:"tinted", [SEEN]:true, [TINTS]:'{"audio":"#AABBCC"}'};
  const owner = {[STYLE]:"plain", [SEEN]:true, [TINTS]:"{}"};
  a.profiles.setActiveProfile("friend");
  a.settings.updateSettings(friend);
  const b = await reopen(a);
  assert.equal(b.profiles.activeProfileId(),"friend");
  assert.deepEqual(badgeSettings(b.settings.getSettings()),friend);
  b.profiles.setActiveProfile(b.profiles.profiles()[0].id);
  assert.deepEqual(badgeSettings(b.settings.getSettings()),BADGE_DEFAULTS);
  b.settings.updateSettings(owner);
  b.profiles.setActiveProfile("friend");
  assert.deepEqual(badgeSettings(b.settings.getSettings()),friend);
  const store = await import("./store.ts" + b.query);
  const backup = store.exportBackup();
  const signedOut = await reopen(b, null);
  assert.equal(signedOut.account.currentSession(),null);
  assert.deepEqual(badgeSettings(signedOut.settings.getSettings()),BADGE_DEFAULTS);
  signedOut.settings.updateSettings(friend);
  const localReload = await reopen(signedOut, null);
  assert.deepEqual(badgeSettings(localReload.settings.getSettings()),friend);
  const c = await reopen(b, session("viewer-b"));
  assert.deepEqual(badgeSettings(c.settings.getSettings()),BADGE_DEFAULTS);
  const otherStore = await import("./store.ts" + c.query);
  assert.equal(otherStore.importBackup(backup),true);
  assert.deepEqual(badgeSettings(JSON.parse(c.local.getItem("vortx.web.settings.v1"))),BADGE_DEFAULTS);
  for (const row of JSON.parse(c.local.getItem("vortx.web.profiles.v1"))) {
    assert.deepEqual(badgeSettings(row.look),BADGE_DEFAULTS);
  }
  for (const p of c.profiles.profiles()) {
    c.profiles.setActiveProfile(p.id);
    assert.deepEqual(badgeSettings(c.settings.getSettings()),BADGE_DEFAULTS);
  }
});
