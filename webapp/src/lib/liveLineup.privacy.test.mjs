import test from "node:test";
import assert from "node:assert/strict";
import { fresh, seedOwned, session } from "./auth-adoption.fixtures.mjs";

const binding = (kind, value) => JSON.stringify({ account: { kind, value }, revision: 0 });
const parent = { id: "primary", name: "Primary", main: true, binding: binding("own", "original") };
const child = { id: "secondary", name: "Second", binding: binding("shared", parent.id) };
const addon = { transportUrl: "https://fixture.invalid/manifest.json", manifest: {
  id: "channels", name: "Channels", resources: ["catalog", "meta", "stream"], types: ["tv"],
  catalogs: [{ id: "stations", type: "tv", name: "Stations" }],
} };
const items = ["Public", "Hidden"].map((name, i) => ({ name, type: "tv", id: String(i), "group-title": "Network" }));

async function fixture(byte = 3, prior) {
  const f = await fresh();
  if (prior) f.local.values = new Map(prior);
  const value = session("synthetic-a", byte);
  seedOwned(value);
  f.vault.startSessionAuthority();
  const account = value.account.id, scope = "account." + account;
  const profiles = await import("./profiles.ts" + f.query);
  const store = await import("./store.ts" + f.query);
  const { LiveGroupChoices, LiveLineup } = await import("./liveLineup.ts" + f.query);
  const { channelsFrom, LiveReminderPolicy, LivePrefs } = await import("./liveGuide.ts" + f.query);
  const { liveCatalogue, catalogueName } = await import("../views/liveCatalogue.ts" + f.query);
  function admit(...roster) {
    const entries = [{ identity: "channels", addon }];
    store.setNativeAccountProjection({ scope, profiles: roster.map(r => ({ ...r, settings: { disabledAddons: [] } })),
      ownerAddons: entries, addonsByProfile: { primary: entries, secondary: entries },
      addonOrderByProfile: { primary: ["channels"], secondary: ["channels"] } });
    profiles.setNativeProfiles(scope, roster.map(r => ({ ...r, look: {}, restricted: !!(r.locked || r.kids || r.pending) })));
    f.local.setItem("vortx.web.activeProfile.v1." + scope, roster.at(-1).id);
    window.dispatchEvent(new Event("vortx:profile-changed"));
  }
  function open() {
    const viewer = { ...store.sourcePreferenceProfile(account), account };
    const lineup = new LiveLineup(f.local, viewer, addon.transportUrl, () => true, addon.manifest.id);
    const groups = new LiveGroupChoices(f.local, viewer, () => true);
    const rows = channelsFrom([{ addonBase: addon.transportUrl, items }]);
    const draft = lineup.draft(rows);
    draft.applyLabels();
    const posters = liveCatalogue({ addon, def: addon.manifest.catalogs[0] }, items, () => true);
    return { lineup, groups, draft, rows, posters };
  }
  function edit() {
    const { lineup, groups, draft, rows } = open();
    draft.toggleChannel(rows[1]);
    assert.equal(draft.editStation(rows[0], "Private alias", "444"), "");
    assert.equal(draft.rename(draft.groups[0], "Private network"), "");
    assert.equal(draft.setCollection(undefined, "Private group", [rows[0]]), "");
    assert.ok(lineup.save(draft));
    const key = draft.visibleGroups()[0].key;
    assert.ok(groups.save({ home: key, last: key }));
    return open();
  }
  admit(parent, child);
  return { ...f, open, admit, edit, catalogueName, LiveReminderPolicy, LivePrefs };
}

for (const change of ["same", "new parent", "deleted child", "new key", "locked parent"]) {
  test("station privacy and existing hides after " + change, async () => {
    const f = await fixture();
    const before = f.edit();
    assert.deepEqual(before.posters.map(f.catalogueName), ["Private alias"]);
    let next = f;
    if (change === "same" || change === "new key") next = await fixture(change === "same" ? 3 : 7, f.local.values);
    if (change === "new parent") f.admit({ ...parent, binding: binding("own", "replacement") }, child);
    if (change === "locked parent") f.admit({ ...parent, locked: true }, child);
    if (change === "deleted child") { f.admit(parent); f.admit(parent, child); }
    const { lineup, draft, rows, groups, posters } = next.open();
    assert.deepEqual(draft.visible().map(r => r.id), ["0"]);
    if (change === "same") {
      assert.equal(rows[0].name, "Private alias");
      assert.equal(draft.groups[0].name, "Private network");
      assert.equal(lineup.numbers.get(rows[0].stationKey), 444);
      assert.equal(draft.collections()[0].name, "Private group");
      assert.equal(groups.home, draft.visibleGroups()[0].key);
      return;
    }
    assert.equal(rows[0].name, "Public");
    assert.equal(draft.groups[0].name, "Network");
    assert.equal(lineup.numbers.size, 0);
    assert.equal(draft.collections().length, 0);
    assert.equal(groups.home + groups.last, "");
    assert.deepEqual(posters.map(next.catalogueName), ["Public"]);
    if (next === f) {
      assert.equal(f.catalogueName(before.posters[0]), "Public");
      assert.equal(before.lineup.save(before.draft), false);
      assert.equal(before.groups.save({ home: "" }), false);
      assert.doesNotMatch(JSON.stringify([...f.local.values]), /Private alias|Private network|Private group/);
      f.admit(parent, child);
      assert.equal(f.open().rows[0].name, "Public");
    }
    if (change === "locked parent") {
      assert.equal(lineup.editable, false);
      assert.equal(groups.editable, false);
    }
  });
}

test("unstamped edits are ignored without reopening a provider's hidden channels", async () => {
  const f = await fixture();
  const { lineup, groups } = f.edit();
  const raw = JSON.parse(f.local.getItem(lineup.key));
  const { hidden, stations, known, order, within, edits } = raw;
  f.local.setItem(lineup.key, JSON.stringify({ hidden, stations, known, order, within, edits }));
  f.local.setItem(groups.key, JSON.stringify({ home: groups.home, last: groups.last, favourites: [] }));
  const next = f.open();
  assert.deepEqual(next.draft.visible().map(row => row.name), ["Public"]);
  assert.equal(next.groups.home, "");
  assert.ok(next.lineup.editable);
  assert.ok(next.lineup.save(next.draft.reset()));
  assert.equal(f.open().draft.visible().length, 2);
});

test("profile reminders never copy a station edit into unscoped storage", async () => {
  const f = await fixture();
  const { rows } = f.edit();
  const show = { title: "Bulletin", start: 60_000, end: 120_000 };
  const entry = f.LiveReminderPolicy.forProgramme(rows[0], show, []);
  assert.equal(entry.title, "Bulletin");
  assert.doesNotMatch(f.LiveReminderPolicy.encode([entry]), /Private alias/);
  const key = "vortx.live.reminders." + child.id;
  const old = JSON.parse(f.LiveReminderPolicy.encode([entry]));
  old[0].channelName = "Private alias";
  f.local.setItem(key, JSON.stringify(old));
  const prefs = new f.LivePrefs(f.local, child.id, 0);
  assert.equal(prefs.reminders[0].title, "Bulletin");
  assert.doesNotMatch(f.local.getItem(key), /Private alias/);
});

test("a failed roster purge denies editing and preserves hides until cleanup succeeds", async () => {
  const f = await fixture();
  const { lineup, groups } = f.edit();
  f.local.fault = (event, key) => {
    if ((event === "before-set" && key === lineup.key) || (event === "before-remove" && key === groups.key))
      throw Error("storage refused");
  };
  f.admit(parent);
  f.admit(parent, child);
  const held = f.open();
  assert.equal(held.groups.home, "");
  assert.equal(held.lineup.editable, false);
  assert.deepEqual(held.draft.visible().map(row => row.name), ["Public"]);
  f.local.fault = undefined;
  f.admit(parent, child);
  const restored = f.open();
  assert.equal(restored.lineup.editable, true);
  assert.deepEqual(restored.draft.visible().map(row => row.name), ["Public"]);
  assert.doesNotMatch(f.local.getItem(lineup.key), /Private alias/);
});
