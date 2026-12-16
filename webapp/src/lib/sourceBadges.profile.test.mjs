import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { registerHooks } from "node:module";
import { admit, fresh, session } from "./auth-adoption.fixtures.mjs";

const example = JSON.parse(readFileSync(new URL("./fixtures/native-sync-carrier.json", import.meta.url))).cases[0].document;
const [style, seen, tint] = ["badgeStyle", "badgeStyleChooserSeen", "badgeTints"].map(key => "vortx.streams." + key);

async function fixture(enabled, compatible = true) {
  // Isolate Vite's build-time feature switch. Native browser settings never author it.
  const hooks = registerHooks({ load(url, context, next) {
    if (enabled && /\/(sourceBadgeSettings|nativeSyncProjection)\.ts$/.test(new URL(url).pathname)) {
      const source = readFileSync(new URL(url), "utf8").replace("import.meta.env?.VITE_PROFILE_BADGE_SYNC", '"1"');
      return { source, format: "module-typescript", shortCircuit: true };
    }
    return next(url, context);
  }});
  try {
    const {vault, account, local, query} = await fresh({account:true});
    const settings = await import("./settings.ts" + query);
    const profiles = await import("./profiles.ts" + query);
    const events = await import("./nativeBrowserEvents.ts" + query);
    const {projectNativeSync} = await import("./nativeSyncProjection.ts" + query);
    const s = session(), doc = structuredClone(example), id = doc.nativeSync.ownerProfileId;
    doc.nativeSync.scope = doc.nativeHostPreferences.scope = "account." + s.account.id;
    const profile = doc.nativeSync.profiles[id].profile;
    if (compatible) Object.assign(profile.settings, {badgeStyle:"tinted", badgeStyleChooserSeen:true,
      badgeTints:{audio:"#ffee33", Audio:"#444444"}});
    if (compatible) doc.nativeSync.profiles[id].badgeClocks = {badgeStyle: 2_000_000_123};
    await admit(vault, s, account);
    account.applySyncDoc(doc);
    profiles.setActiveProfile(id);
    const journal = () => [...local.values.values()].flatMap(raw => {
      try { return Object.values(JSON.parse(raw).profile ?? {}); } catch { return []; }
    });
    return {doc, profile, settings, profiles, events, account, journal, id, projectNativeSync};
  } finally { hooks.deregister(); }
}

test("unsupported native projections and force-off keep edits local", async () => {
  for (const [enabled, compatible] of [[false,true],[true,false]]) {
    const {settings,journal,events,account} = await fixture(enabled,compatible);
    try {
      assert.equal(settings.getSettings()[style], "classic");
      settings.updateSettings({[style]:"plain", [seen]:true});
      assert.equal(settings.getSettings()[style], "plain");
      assert.deepEqual(journal(), []);
      assert.throws(() => events.createProfileIntent({}, {badgeTints:{}}));
    } finally { await account.signOut(); }
  }
});

test("disabled badge sync leaves the public projection and raw carrier unchanged", async () => {
  const {doc, profile, account, id, projectNativeSync} = await fixture(false);
  try {
    profile.rev = 19;
    doc.nativeSync.profiles[id].badgeClocks.futureField = 42;
    const before = structuredClone(doc);
    const row = projectNativeSync(doc).profiles.find(p => p.id === id);
    assert.equal(Object.hasOwn(row, "revision"), false);
    assert.equal(Object.hasOwn(row, "badgeClocks"), false);
    assert.deepEqual(row.settings.badgeTints, profile.settings.badgeTints);
    assert.deepEqual(doc, before);
  } finally { await account.signOut(); }
});

test("first edit after a typed native badge arrives stays bound to the original nonzero revision", async () => {
  const {doc, profile, settings, events, account, journal, id, projectNativeSync} = await fixture(true, false);
  try {
    profile.rev = 19;
    account.applySyncDoc(doc);
    assert.equal(projectNativeSync(doc).profiles.find(p => p.id === id).revision, 19);
    settings.updateSettings({[style]:"plain"});
    assert.deepEqual(journal(), [], "a revision alone cannot establish badge support");
    profile.settings.badgeStyleChooserSeen = false;
    account.applySyncDoc(doc);
    settings.updateSettings({[style]:"tinted"});
    const [edit] = journal();
    assert.equal(edit.intent.badgeRevision, 19);
    const changed = structuredClone(doc);
    ++changed.nativeSync.profiles[id].profile.rev;
    await assert.rejects(events.applyProfileIntent(changed, structuredClone(edit.intent)));
    assert.equal(changed.profileEditEvents, undefined);
    assert.equal(await events.applyProfileIntent(doc, edit.intent), true);
    assert.deepEqual(doc.profileEditEvents.events[0].roster, [{id, settings:{badgeStyle:"tinted"}}]);
  } finally { await account.signOut(); }
});

test("typed profile events use only the selected adult and original revision", async () => {
  const {doc, profile, settings, events, account, journal, id} = await fixture(true);
  try {
    const before = structuredClone(doc.nativeSync);
    const current = () => settings.getSettings();
    assert.equal(current()[style], "tinted");
    assert.equal(current()[seen], true);
    assert.equal(current()[tint], '{"audio":"#FFEE33"}');
    assert.deepEqual(journal(), []);
    settings.updateSettings({[tint]:"{}"});
    const [edit] = journal();
    assert.deepEqual(edit.intent.settings, {badgeTints:{}});
    assert.equal(edit.intent.badgeRevision, profile.rev);
    for (const bad of [{badgeTints:{Audio:"#123456"}}, {badgeTints:null}, {badgeStyleChooserSeen:1}, {badgeStyle:"bogus"}])
      assert.throws(() => events.createProfileIntent(edit.intent.target, bad, profile.rev, edit.intent.badgeBase));
    for (const mutate of [p => p.rev++, p => p.settings.badgeStyle = "plain", p => p.settings.badgeTints = {}, p => p.deleted = true, p => p.parental.kids = true,
                          p => p.pin = "locked", p => { p.settings = {}; }]) {
      const stale = structuredClone(doc);
      mutate(stale.nativeSync.profiles[id].profile);
      await assert.rejects(events.applyProfileIntent(stale, structuredClone(edit.intent)));
      assert.equal(stale.profileEditEvents, undefined);
    }
    for (const clock of [2_000_000_124, 1.5, "broken", Number.MAX_SAFE_INTEGER]) {
      const stale = structuredClone(doc);
      stale.nativeSync.profiles[id].badgeClocks.badgeStyle = clock;
      await assert.rejects(events.applyProfileIntent(stale, structuredClone(edit.intent)));
      assert.equal(stale.profileEditEvents, undefined);
    }
    assert.equal(await events.applyProfileIntent(doc, edit.intent), true);
    const [wire] = doc.profileEditEvents.events;
    assert.deepEqual(wire.roster, [{id, settings:{badgeTints:{}}}]);
    assert.deepEqual(doc.nativeSync, before);
    assert.equal(wire.badgeRevision, undefined);
    assert.equal(wire.badgeBase, undefined);
    assert.equal(wire.observedNativeClock, 2_000_000_123);
    const retry = structuredClone(edit.intent.event);
    await events.applyProfileIntent(doc, edit.intent);
    assert.deepEqual(edit.intent.event, retry);
    assert.equal(doc.profileEditEvents.events.length, 1);
  } finally { await account.signOut(); }
});

test("old-client omissions preserve local values and a real clear resets only tints", async () => {
  const {doc, profile, settings, account, journal} = await fixture(true);
  try {
    for (const key of ["badgeStyle", "badgeStyleChooserSeen", "badgeTints"]) delete profile.settings[key];
    account.applySyncDoc(doc);
    assert.equal(settings.getSettings()[tint], '{"audio":"#FFEE33"}');
    profile.settings.badgeTints = {};
    ++profile.rev;
    account.applySyncDoc(doc);
    assert.equal(settings.getSettings()[tint], "{}");
    assert.equal(settings.getSettings()[style], "tinted");
    assert.equal(settings.getSettings()[seen], true);
    assert.deepEqual(journal(), []);
  } finally { await account.signOut(); }
});

test("native event watermarks include only typed badge field clocks, across both roster spellings", async () => {
  const { observedNativeProfileClock } = await import("./nativeProfileEvents.ts");
  for (const key of ["badgeStyle", "badgeStyleChooserSeen", "badgeTints"]) {
    const profiles = {one:{fieldClocks:{accent:8}, badgeClocks:{[key]:21},
      badgeSources:{[key]:100}, profile:{rev:101,settings:{unrelated:102}}},
      two:{fieldClocks:{name:10}, badgeClocks:{unknown:99, BadgeTints:111, badgeTints:"22"}}};
    for (const nativeSync of [{profiles}, {roster:{profiles}}]) assert.equal(observedNativeProfileClock({nativeSync}), 21);
  }
  for (const invalid of [1.5, true, -5, "70", Number.MAX_SAFE_INTEGER, null]) {
    assert.equal(observedNativeProfileClock({nativeSync:{profiles:{one:{fieldClocks:{name:9},
      badgeClocks:{badgeTints:invalid}}}}}), 9);
  }
});
