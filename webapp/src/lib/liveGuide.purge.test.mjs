// The account boundary for the Live TV memory on the web app. Favourites, recent channels and reminders are kept
// per profile on this browser, and the owner profile uses the same key in every account, so the next account would
// see the first account's channels. Every profile's Live TV memory goes at sign-out and when a different account
// adopts the browser (the first adoption on a signed-out browser included), exactly like saved subtitle timing; a
// relaunch that restores the saved session, the same account signing in again and a profile switch remove nothing.
// A deleted profile's memory goes with it. Apple (`DevicePlaybackMemory`) and Android (the owner fence) match.
import { fresh, admit, seedOwned, session } from "./auth-adoption.fixtures.mjs";
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const NOW = 1_800_000_000_000;
const PROFILES = ["owner", "viewer"];
const reminder = { channelKey: "tv|news", channelName: "News", title: "Headlines", start: NOW + 600_000, end: NOW + 4_200_000 };
const OTHER_KEYS = { "vortx.livex": "kept", "vortx.web.library.v1": "[]", "vortx.web.subtitleTiming.v1x": "kept" };
const liveKeys = (local) => [...local.values.keys()].filter((key) => key.startsWith("vortx.live.")).sort();
const othersKept = (local) => Object.entries(OTHER_KEYS).every(([key, value]) => local.values.get(key) === value);

/** A favourite, two channels opened and a reminder for each profile, the way the Live page records them. */
function use(guide, local) {
  for (const id of PROFILES) {
    const prefs = new guide.LivePrefs(local, id, NOW);
    prefs.toggleFavourite("tv|news");
    prefs.recordOpened("tv|sport");
    prefs.recordOpened("tv|news");
    prefs.toggleReminder(reminder, NOW);
  }
  for (const [key, value] of Object.entries(OTHER_KEYS)) local.setItem(key, value);
}
const SAVED = PROFILES.flatMap((id) => ["favorites", "recents", "reminders"].map((base) => `vortx.live.${base}.${id}`)).sort();

// Only synthetic storage and mocked fetch are used. No account request leaves this process.
test("purgeAllLiveMemory removes every profile's Live TV memory on this browser and nothing else", async () => {
  const { local, query } = await fresh();
  const guide = await import("./liveGuide.ts" + query);
  use(guide, local);
  assert.deepEqual(liveKeys(local), SAVED);
  guide.purgeAllLiveMemory();
  assert.deepEqual(liveKeys(local), []);
  assert.ok(othersKept(local), "a key that only starts like the Live TV keys, and every other store, stay");
  guide.purgeAllLiveMemory();
  assert.deepEqual(liveKeys(local), [], "a second purge finds nothing and throws nothing");
  local.fault = (step) => { if (step === "get" || step === "before-remove") throw new Error("storage unavailable"); };
  local.values.set("vortx.live.favorites.owner", '["tv|news"]');
  assert.doesNotThrow(() => guide.purgeAllLiveMemory(), "storage that refuses leaves the app working");
});

test("a store still showing the first account's channels reads again and never writes them back", async () => {
  const { local, query } = await fresh();
  const guide = await import("./liveGuide.ts" + query);
  use(guide, local);
  const shown = new guide.LivePrefs(local, "owner", NOW);
  let changes = 0;
  const stop = shown.subscribe(() => { changes += 1; });
  const stopPurged = guide.onLiveMemoryPurged(() => shown.refresh(NOW));
  guide.purgeAllLiveMemory();
  assert.equal(changes, 1, "a page showing the memory hears that it went");
  assert.deepEqual(shown.favourites, []);
  assert.deepEqual(shown.recents, []);
  assert.equal(shown.previousKey, null);
  assert.deepEqual(shown.dueReminders(reminder.start), []);
  stopPurged();

  use(guide, local);
  const stale = new guide.LivePrefs(local, "owner", NOW);
  guide.purgeAllLiveMemory();
  stale.recordOpened("tv|film");
  assert.deepEqual(liveKeys(local), ["vortx.live.recents.owner"]);
  assert.equal(local.getItem("vortx.live.recents.owner"), '["tv|film"]', "only what the next account opened is saved");
  assert.equal(stale.previousKey, null);
  stale.toggleFavourite("tv|film");
  assert.equal(local.getItem("vortx.live.favorites.owner"), '["tv|film"]');
  stale.toggleReminder(reminder, NOW);
  assert.deepEqual(guide.LiveReminderPolicy.decode(local.getItem("vortx.live.reminders.owner")), [reminder]);
  stop();
});

test("sign-out removes the Live TV memory; a relaunch that restores the session removes nothing", async () => {
  const { account, local, query } = await fresh({ account: true });
  const guide = await import("./liveGuide.ts" + query);
  const a = session("synthetic-a", 3);
  seedOwned(a);
  use(guide, local);
  assert.equal(account.currentSession()?.account.id, a.account.id, "the saved session is restored at launch");
  assert.deepEqual(liveKeys(local), SAVED, "restoring the saved session removes nothing");
  await account.signOut();
  assert.equal(account.currentSession(), null);
  assert.deepEqual(liveKeys(local), [], "sign-out removes every profile's favourites, recent channels and reminders");
  assert.ok(othersKept(local));
});

test("a different account adopting the browser removes the Live TV memory; the same account again keeps it", async () => {
  const { vault, account, local, query } = await fresh({ account: true });
  const guide = await import("./liveGuide.ts" + query);
  const a = session("synthetic-a", 3), b = session("synthetic-b", 4);
  use(guide, local);
  assert.equal(account.currentSession(), null, "the browser launches signed out, as main.ts reads it at boot");
  assert.deepEqual(liveKeys(local), SAVED, "launching signed out removes nothing");
  await admit(vault, a, account);
  assert.deepEqual(liveKeys(local), [], "the first adoption on a signed-out browser removes what was left there");

  use(guide, local);
  await admit(vault, a, account);
  assert.deepEqual(liveKeys(local), SAVED, "the same account signing in again keeps it");

  await admit(vault, b, account);
  assert.equal(account.currentSession()?.account.id, b.account.id);
  assert.deepEqual(liveKeys(local), [], "another account adopting the browser removes it");
  assert.deepEqual(new guide.LivePrefs(local, "owner", NOW).favourites, [], "the next account's owner sees no favourites");
  assert.ok(othersKept(local));
  await account.signOut();
});

const LOOK = { accentID: "vortx", background: "warm", textScale: 1, audioLang: "", subtitleLang: "", subtitlesMode: "always" };
const roster = (local) => local.setItem("vortx.web.profiles.v1", JSON.stringify([
  { id: "owner", name: "Owner", avatar: "🦊", look: LOOK },
  { id: "viewer", name: "Viewer", avatar: "🐼", look: LOOK },
]));

test("a profile switch inside one account removes no Live TV memory", async () => {
  const { vault, account, local, query } = await fresh({ account: true });
  const guide = await import("./liveGuide.ts" + query);
  roster(local);
  await admit(vault, session("synthetic-a", 3), account);
  use(guide, local);
  const { setActiveProfile } = await import("./profiles.ts" + query);
  setActiveProfile("viewer");
  setActiveProfile("owner");
  account.currentSession();
  assert.deepEqual(liveKeys(local), SAVED);
  await account.signOut();
});

test("deleting a profile removes that profile's Live TV memory only", async () => {
  const { local, query } = await fresh();
  const guide = await import("./liveGuide.ts" + query);
  roster(local);
  use(guide, local);
  const shown = new guide.LivePrefs(local, "viewer", NOW);
  guide.onLiveMemoryPurged(() => shown.refresh(NOW));
  const { deleteProfile } = await import("./profiles.ts" + query);
  deleteProfile("viewer");
  assert.deepEqual(liveKeys(local), SAVED.filter((key) => key.endsWith(".owner")), "every other profile keeps its memory");
  assert.deepEqual(shown.favourites, [], "and a page still showing the deleted profile reads again");
  assert.ok(othersKept(local));
});

test("the Live page reads the memory again when it is forgotten, and Watch finds the channel first", () => {
  const view = readFileSync(new URL("../views/live.ts", import.meta.url), "utf8");
  assert.match(view, /onLiveMemoryPurged\(/, "the Live page hears that the memory went");
  const click = view.slice(view.indexOf('case "live-watch"'), view.indexOf("/** After a repaint"));
  assert.match(click, /live\.watchReminder\(reminder/, "Watch opens the channel before the reminder is used up");
  assert.doesNotMatch(click, /dismissReminder\(reminder\);\s*const channel/, "Watch never forgets the reminder first");
  const banner = view.slice(view.indexOf("function paintBanner"), view.indexOf("// ---- Clicks"));
  assert.match(banner, /const listed = /, "the banner checks that the channel is listed");
  assert.match(banner, /listed \?/, "and offers Watch only then");
  assert.match(banner, /This channel is not available right now/);
});

test("station numbers are removed with their profile and are inert after an owner purge", async () => {
  const { local, query } = await fresh();
  const guide = await import("./liveGuide.ts" + query);
  const rows = guide.channelsFrom([{ addonBase: "https://a.example/manifest.json",
    items: [{ id: "one", name: "One", type: "tv" }, { id: "two", name: "Two", type: "tv" }] }]);
  const live = new guide.LivePrefs(local, "owner", NOW);
  live.numbering(rows, live.reminderBinding);
  assert.deepEqual(liveKeys(local), ["vortx.live.numbers.owner"]);
  guide.forgetLiveProfile("owner");
  assert.deepEqual(liveKeys(local), []);
  live.refresh(NOW);
  const old = live.reminderBinding;
  assert.equal(live.numbering([...rows].reverse(), old).byNumber.get(1), rows[1]);
  guide.purgeAllLiveMemory();
  assert.equal(live.numbering(rows, old).byKey.size, 0);
  assert.deepEqual(liveKeys(local), []);
});
