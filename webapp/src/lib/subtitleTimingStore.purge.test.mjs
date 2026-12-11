// The account purge of saved hand timing on the web app (design 5.9, "Account and profile purge"). The owner
// profile uses the base key in every account, so without a purge the next account on this browser would open
// subtitles in "Your timing" with a delay its viewer never set. Every saved timing goes at sign-out and when a
// different account adopts the browser (the first adoption on a signed-out browser included); a relaunch that
// restores the saved session, the same account signing in again and a profile switch remove nothing.
import { fresh, admit, seedOwned, session } from "./auth-adoption.fixtures.mjs";
import { test } from "node:test";
import assert from "node:assert/strict";

const K = "vortx.web.subtitleTiming.v1";
const RECORDS = JSON.stringify({ records: { "tt1|file:abc": { handSeconds: 1.5, baseKind: "none", ratioId: null, baseShiftMs: 0, folded: false, updated: 1 } } });
/** Saved timing for the owner, a local profile and an account profile slot, and values that are not timing. */
const TIMING_KEYS = [K, `${K}.viewer`, `${K}.${encodeURIComponent("account.synthetic-a")}.owner.slot`];
const OTHER_KEYS = { [`${K}x`]: "kept", "vortx.web.subtitleTiming.v2": "kept", "vortx.web.library.v1": "[]" };
const seed = (local) => {
  for (const key of TIMING_KEYS) local.setItem(key, RECORDS);
  for (const [key, value] of Object.entries(OTHER_KEYS)) local.setItem(key, value);
};
const timingKeys = (local) => [...local.values.keys()].filter((key) => key === K || key.startsWith(K + ".")).sort();
const othersKept = (local) => Object.entries(OTHER_KEYS).every(([key, value]) => local.values.get(key) === value);

// Only synthetic storage and mocked fetch are used. No account request leaves this process.
test("purgeAllSubtitleTiming removes every saved timing on this browser and nothing else", async () => {
  const { local, query } = await fresh();
  const { purgeAllSubtitleTiming } = await import("./subtitleTimingStore.ts" + query);
  seed(local);
  purgeAllSubtitleTiming();
  assert.deepEqual(timingKeys(local), []);
  assert.ok(othersKept(local), "a key that only starts like the timing key, and every other store, stay");
  purgeAllSubtitleTiming();
  assert.deepEqual(timingKeys(local), [], "a second purge finds nothing and throws nothing");
  local.fault = (step) => { if (step === "get" || step === "before-remove") throw new Error("storage unavailable"); };
  local.setItem(K, RECORDS);
  assert.doesNotThrow(() => purgeAllSubtitleTiming(), "storage that refuses leaves the app working");
});

test("sign-out removes every saved timing; a relaunch that restores the session removes nothing", async () => {
  const { account, local } = await fresh({ account: true });
  const a = session("synthetic-a", 3);
  seedOwned(a);
  seed(local);
  assert.equal(account.currentSession()?.account.id, a.account.id, "the saved session is restored at launch");
  assert.deepEqual(timingKeys(local), [...TIMING_KEYS].sort(), "restoring the saved session removes nothing");
  await account.signOut();
  assert.equal(account.currentSession(), null);
  assert.deepEqual(timingKeys(local), [], "sign-out removes the timing of every profile and slot");
  assert.ok(othersKept(local));
});

test("a different account adopting the browser removes every saved timing; the same account again keeps it", async () => {
  const { vault, account, local } = await fresh({ account: true });
  const a = session("synthetic-a", 3), b = session("synthetic-b", 4);
  seed(local);
  assert.equal(account.currentSession(), null, "the browser launches signed out, as main.ts reads it at boot");
  assert.deepEqual(timingKeys(local), [...TIMING_KEYS].sort(), "launching signed out removes nothing");
  await admit(vault, a, account);
  assert.deepEqual(timingKeys(local), [], "the first adoption on a signed-out browser removes what was left there");

  seed(local);
  await admit(vault, a, account);
  assert.deepEqual(timingKeys(local), [...TIMING_KEYS].sort(), "the same account signing in again keeps it");

  await admit(vault, b, account);
  assert.equal(account.currentSession()?.account.id, b.account.id);
  assert.deepEqual(timingKeys(local), [], "another account adopting the browser removes it");
  assert.ok(othersKept(local));
  await account.signOut();
});

test("a profile switch inside one account removes no saved timing", async () => {
  const { vault, account, local, query } = await fresh({ account: true });
  const look = { accentID: "vortx", background: "warm", textScale: 1, audioLang: "", subtitleLang: "", subtitlesMode: "always" };
  local.setItem("vortx.web.profiles.v1", JSON.stringify([
    { id: "owner", name: "Owner", avatar: "🦊", look },
    { id: "viewer", name: "Viewer", avatar: "🐼", look },
  ]));
  await admit(vault, session("synthetic-a", 3), account);
  seed(local);
  const { setActiveProfile } = await import("./profiles.ts" + query);
  setActiveProfile("viewer");
  setActiveProfile("owner");
  account.currentSession();
  assert.deepEqual(timingKeys(local), [...TIMING_KEYS].sort());
  await account.signOut();
});
