import test from "node:test";
import assert from "node:assert/strict";
import { fresh, seedOwned, session, storageEvent } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, keydown } from "./fixtures/fakeDom.mjs";

const roster = "vortx.web.profiles.v1", active = "vortx.web.activeProfile.v1";
const layout = "vortx.web.catalog-layout.v1.", home = "vortx.web.home.v1.";
const source = { id: "mirror-owner", main: true, name: "Adult <viewer>", locked: false, pinHash: "",
  settings: { accent: "ocean", oled: true, textScale: 1.2, isKids: false, playback: { audioLang: "fr" } } };
const watch = { visibility: "dim", split: true, recent: true };
const foreign = "d".repeat(64);
const addon = { transportUrl: "https://catalog.invalid/private-path/manifest.json?access=do-not-copy",
  manifest: { id: "example", resources: ["catalog"], types: ["movie"],
    catalogs: ["alpha", "beta", "gamma"].map(id => ({ id, name: "Private title", type: "movie" })) } };

async function setup({ guest, profile = source, pending, localFlags, existing } = {}) {
  const { query, vault, local } = await fresh();
  const values = local.values;
  const requests = [];
  globalThis.fetch = async url => { requests.push(url); throw Error("Unexpected transport"); };
  globalThis.HTMLElement = class {};
  globalThis.document = createFakeDom({ Base: HTMLElement }).document;
  document.documentElement.style = { setProperty() {}, removeProperty() {} };
  location.hash = "#/settings";
  if (!guest) seedOwned(session());
  if (localFlags) values.set(roster, JSON.stringify([{ id: "local-source", name: "Local adult", avatar: "A", look: {}, ...localFlags }]));
  if (existing) values.set(roster, JSON.stringify([{ id: "local-owner", name: "Owner", avatar: "A", look: {} }, existing]));
  vault.startSessionAuthority();
  const accounts = await import("./account.ts" + query);
  const profiles = await import("./profiles.ts" + query);
  const settings = await import("./settings.ts" + query);
  const choices = await import("./homeChoices.ts" + query);
  const view = await import("../views/settings.ts" + query);
  accounts.currentSession();
  const accept = row => accounts.applySyncDoc({ vortx: { profiles: [row] } });
  if (!guest && !pending) accept(profile);
  const original = profiles.activeProfileId();
  values.set(active, original);
  values.set("vortx.web.addons.v1", JSON.stringify([addon.transportUrl]));
  const [a,b,c] = addon.manifest.catalogs.map(def => choices.catalogKey({ addon, def }));
  const folder = "folder-" + "a".repeat(64);
  const binding = choices.openHomeViewer()?.binding;
  values.set(home + binding, JSON.stringify({ featured: [c, foreign], dismissed: [foreign],
    watch: { ...watch, privateData: "do-not-copy" }, tasteEnabled: true, tasteGrant: "00000000-0000-4000-8000-000000000001" }));
  values.set(layout + binding, JSON.stringify({ order: [folder, foreign, a], pinned: [c], hidden: [folder, foreign],
    names: { [a]: "Private label" }, genres: { [a]: "Comedy" }, folders: [{ id: folder, name: "Secret label", rows: [b,c] }] }));
  values.set("vortx.web.library.v1", '[{"id":"private-title"}]');
  const host = document.body.appendChild(document.createElement("main"));
  host.id = "main";
  host.addEventListener("click", e => view.handleSettingsClick(e.target));
  const render = () => view.renderSettings(host, [addon]);
  render();
  const el = s => host.querySelector(s);
  const open = () => { const trigger = el("[data-copy-open]"); assert.ok(trigger, "Copy preferences entry"); trigger.click(); };
  const group = name => el('[data-copy-group="' + name + '"]');
  const submit = () => el("[data-copy-create]");
  const status = () => el("[data-copy-status]").textContent;
  const before = new Map(values);
  local.writes.length = 0;
  return { query, local, values, profiles, settings, choices, accounts, accept, render, el, open, group, submit, status, before,
    original, requests, a, b, c, binding };
}

test("preview is explicit, escaped and cancellable without a write, including keyboard and remote Back", async () => {
  const f = await setup();
  f.open();
  const panel = f.el("[data-copy-panel]");
  assert.ok(panel && !panel.hidden);
  assert.match(panel.textContent, /Adult <viewer>/);
  assert.equal(panel.querySelector("viewer"), null);
  assert.match(panel.textContent, /Ocean.*OLED.*120%/i);
  assert.match(panel.textContent, /dim/i);
  assert.match(panel.textContent, /2 hidden/);
  assert.doesNotMatch(panel.innerHTML, /private|do-not-copy|Secret label|Comedy|tasteGrant|mirror-owner/i);
  assert.equal(f.submit().disabled, true);
  for (const group of ["appearance", "layout", "catalogues"]) {
    assert.equal(f.group(group).getAttribute("aria-pressed"), "false");
    f.group(group).focus();
    f.group(group).click();
    assert.equal(document.activeElement, f.group(group));
    assert.equal(f.group(group).getAttribute("aria-pressed"), "true");
  }
  f.group("layout").dispatchEvent(keydown("Escape"));
  assert.equal(document.activeElement, f.el("[data-copy-open]"));
  assert.ok(panel.hidden);
  window.webOS = {};
  globalThis.requestAnimationFrame = () => 0;
  globalThis.MutationObserver = class { observe() {} };
  const tv = await import("./tvnav.ts" + f.query);
  tv.initTvPlatform();
  for (const keyCode of [461, 10009]) {
    f.open();
    assert.equal(f.group("layout").getAttribute("aria-pressed"), "false");
    f.group("layout").focus();
    f.group("layout").dispatchEvent(keydown("Enter"));
    assert.equal(f.group("layout").getAttribute("aria-pressed"), "true");
    f.group("layout").dispatchEvent(keydown("Unidentified", { keyCode }));
    assert.equal(document.activeElement, f.el("[data-copy-open]"));
    assert.ok(panel.hidden);
  }
  f.open();
  assert.ok(tv.controllerNavigate("back"));
  assert.equal(document.activeElement, f.el("[data-copy-open]"));
  assert.ok(panel.hidden);
  assert.deepEqual(f.values, f.before);
  assert.deepEqual(f.local.writes, []);
  assert.deepEqual(f.requests, []);
});

test("only selected presentation survives switching, including matched catalogue order and hidden folders", async () => {
  const f = await setup();
  f.open();
  f.el("[data-copy-name]").value = "  Sam  ";
  for (const group of ["appearance", "layout", "catalogues"]) f.group(group).click();
  f.submit().click();
  assert.equal(f.profiles.activeProfileId(), f.original);
  const rows = JSON.parse(f.values.get(roster)), created = rows.at(-1);
  assert.deepEqual(rows.slice(0,-1), JSON.parse(f.before.get(roster)));
  assert.equal(created.name, "Sam");
  assert.notEqual(created.id, f.original);
  assert.deepEqual(Object.keys(created).sort(), ["avatar", "id", "look", "name"]);
  assert.equal(created.look.audioLang, "");
  assert.equal(created.look.accentID, "ocean");
  assert.equal(created.look.background, "oled");
  assert.equal(created.look.textScale, 1.2);
  assert.match(f.status(), /created/i);
  assert.equal(document.activeElement?.dataset.id, created.id);
  for (const [key,value] of f.before) if (key !== roster) assert.equal(f.values.get(key), value, key);
  const copied = [...f.values].filter(([key]) => !f.before.has(key));
  assert.equal(copied.length, 2);
  assert.doesNotMatch(JSON.stringify([created, copied]), /do-not-copy|private|Secret|Comedy|taste|mirror-owner|[d]{64}|folder-|pinHash/i);
  f.profiles.setActiveProfile(created.id);
  f.profiles.setActiveProfile(f.original);
  f.profiles.setActiveProfile(created.id);
  const target = f.choices.openHomeViewer().binding;
  assert.notEqual(target, f.binding);
  assert.equal(f.settings.getSettings().accentID, "ocean");
  assert.deepEqual(f.choices.openHomeChoices().choices, { watch, featured: [f.c], dismissed: [] });
  const saved = JSON.parse(f.values.get(layout + target));
  assert.deepEqual(saved.order, [f.c, f.b, f.a]);
  assert.deepEqual(new Set(saved.hidden), new Set([f.b, f.c]));
  assert.deepEqual(saved.pinned, [], "a pin inside a folder stays within the flattened group");
  assert.deepEqual(saved.names, {});
  assert.deepEqual(saved.folders, []);
  assert.deepEqual(f.requests, []);
});

test("each group starts independently from clean defaults and ordinary Add stays unchanged", async () => {
  for (const group of ["appearance", "layout", "catalogues"]) {
    const f = await setup();
    f.open();
    f.group(group).click();
    f.submit().click();
    const next = f.profiles.profiles().at(-1);
    assert.notEqual(next.id, f.original);
    assert.equal(next.look.accentID, group === "appearance" ? "ocean" : "vortx");
    assert.equal(next.look.audioLang, "");
    f.profiles.setActiveProfile(next.id);
    const target = f.choices.openHomeViewer().binding;
    assert.equal(f.values.has(layout + target), group === "catalogues");
    const choices = f.choices.openHomeChoices().choices;
    assert.deepEqual(choices.watch, group === "layout" ? watch : undefined);
    assert.deepEqual(choices.featured, group === "catalogues" ? [f.c] : []);
    assert.equal(choices.tasteEnabled, undefined);
    assert.deepEqual(choices.dismissed, []);
  }
  const guest = await setup({ guest: true });
  guest.el('[data-action="add-profile"]').click();
  assert.equal(guest.profiles.activeProfile().name, "New profile");
});

test("no copy from a guest, unverified, locked, Kids, pending or native profile", async () => {
  for (const variant of [{ guest: true }, { pending: true }, { profile: { ...source, locked: true } },
    { profile: { ...source, pinHash: "synthetic" } }, { profile: { ...source, settings: { ...source.settings, isKids: true } } }]) {
    const f = await setup(variant);
    if (f.el("[data-copy-open]")) f.el("[data-copy-open]").click();
    assert.ok(!f.submit() || f.submit().disabled);
    assert.deepEqual(f.values, f.before);
  }
  const f = await setup();
  f.profiles.setNativeProfiles("account.synthetic-a", [{ id:"native", binding:"id", name:"Viewer", look:{}, restricted:false }]);
  f.render();
  assert.equal(f.el("[data-copy-open]"), null);
  assert.equal(f.el('[data-action="add-profile"]'), null);
});

test("authority, selection or a changed source retires the preview before writes", async () => {
  for (const invalidate of [
    f => { f.values.set(active, "missing"); },
    f => { f.values.set(roster, JSON.stringify(JSON.parse(f.values.get(roster)).map(p => ({ ...p, kids:true })))); },
    f => { f.values.delete(home + f.binding); },
    f => { f.values.delete(layout + f.binding); },
    f => { f.values.delete("vortx.web.addons.v1"); },
    f => { f.accept({ ...source, locked: true }); },
    f => { f.profiles.blockNativeProfiles("account.synthetic-a"); },
    f => { storageEvent(); },
    f => { window.dispatchEvent(Object.assign(new Event("storage"), { key: active })); },
  ]) {
    const f = await setup();
    f.open();
    f.group("catalogues").click();
    const submit = f.submit();
    invalidate(f);
    const before = new Map(f.values);
    submit.click();
    assert.deepEqual(f.values, before, String(invalidate));
    assert.match(f.status(), /changed|unavailable|again/i, String(invalidate));
  }
});

test("any failed write rolls back exact predecessors and leaves the active viewer unchanged", async () => {
  for (const prefix of [layout, home, roster]) for (const edge of ["before-set", "after-set"]) {
    const f = await setup();
    f.open();
    for (const group of ["appearance","layout","catalogues"]) f.group(group).click();
    let fired = false;
    f.local.fault = (phase, key) => {
      if (!fired && phase === edge && key.startsWith(prefix)) { fired = true; throw Error("private failure"); }
    };
    f.submit().click();
    assert.ok(fired, prefix);
    assert.match(f.status(), /could not|failed/i);
    assert.doesNotMatch(f.status(), /private failure/);
    assert.deepEqual(f.values, f.before);
    assert.equal(f.profiles.activeProfileId(), f.original);
    assert.equal(f.profiles.profiles().length, 1);
  }
});

test("an unrecognised local lock cannot be bypassed by a sparse account mirror", async () => {
  for (const localFlags of [{ locked: true }, { pin: "private" }, { pending: true }, { parental: { kids: true } }]) {
    const f = await setup({ localFlags });
    f.open();
    assert.ok(!f.submit(), JSON.stringify(localFlags));
    assert.match(f.status(), /unavailable/i);
    assert.deepEqual(f.values, f.before);
  }
});

test("a protected full roster, edit, tombstone or ambiguous legacy owner defeats a stale unlocked summary", async () => {
  const f = await setup();
  for (const doc of [
    { vortx: { profiles: [source], roster: [{ id: source.id, pin: "private" }] } },
    { vortx: { profiles: [source] }, profileEdits: { editedAt: 2, roster: [{ id: source.id, locked: true }] } },
    { vortx: { profiles: [source], deletedProfiles: [source.id] } },
    { vortx: { profiles: [source, { ...source, name: "Another" }] } },
  ]) {
    f.accounts.applySyncDoc(doc);
    f.render();
    const before = new Map(f.values);
    f.open();
    assert.ok(!f.submit());
    assert.match(f.status(), /unavailable/i);
    assert.deepEqual(f.values, before);
  }
});

test("copy uses the selected secondary only and survives a fresh reader", async () => {
  const f = await setup();
  const second = f.profiles.addProfile("Other adult", "A");
  f.render();
  f.open();
  assert.match(f.el("[data-copy-panel]").textContent, /Other adult/);
  assert.equal(f.group("catalogues").disabled, true);
  assert.equal(f.group("layout").disabled, true);
  f.group("appearance").click();
  f.el("[data-copy-name]").value = "Third";
  const before = new Map(f.values);
  f.submit().click();
  const third = f.profiles.profiles().at(-1);
  assert.equal(third.name, "Third");
  assert.equal(f.profiles.activeProfileId(), second.id);
  for (const [key, value] of before) if (key !== roster) assert.equal(f.values.get(key), value);
  const reload = await fresh();
  for (const [key, value] of f.values) reload.local.values.set(key, value);
  const reader = await import("./profiles.ts" + reload.query);
  reader.setActiveProfile(third.id);
  assert.equal(reader.activeProfile().look.accentID, "ocean");
  assert.equal(reader.activeProfile().look.audioLang, "");
});

test("imported colours use the validated seven-colour palette and an independent destination slot", async () => {
  const f = await setup();
  const { readLocalTheme, localThemeEditor } = await import("./localTheme.ts" + f.query);
  const imported = await readLocalTheme(new Blob([JSON.stringify({ format: "vortx-theme", version: 1, colors: { accent: "#abc" },
    name: "Private theme", author: "Private author", auth: "private-key" })]));
  assert.ok(imported.ok);
  assert.ok(localThemeEditor().save(imported.colors));
  const before = new Map(f.values);
  f.open();
  assert.match(f.el("[data-copy-panel]").textContent, /Imported colours #AABBCC/);
  f.group("appearance").click();
  let failed = false;
  f.local.fault = (phase, key) => {
    if (phase === "after-set" && key.startsWith("vortx.web.theme-colours.")) {
      failed = true;
      throw Error("quota");
    }
  };
  f.submit().click();
  assert.ok(failed);
  assert.deepEqual(f.values, before);
  f.local.fault = undefined;
  f.open();
  f.group("appearance").click();
  f.submit().click();
  const added = f.profiles.profiles().at(-1);
  const [copy] = [...f.values].filter(([key]) => !before.has(key));
  assert.doesNotMatch(copy[1], /private|author|name|auth/i);
  f.profiles.setActiveProfile(added.id);
  assert.deepEqual(localThemeEditor().saved(), imported.colors);
  f.profiles.deleteProfile(added.id);
  assert.equal(f.values.has(copy[0]), false);
  assert.deepEqual(localThemeEditor().saved(), imported.colors);
});

test("readback, mid-write retirement and intervening edits never report a successful copy", async () => {
  for (const race of ["discard", "retire", "other-tab"]) {
    const f = await setup();
    f.open();
    f.group("layout").click();
    f.group("catalogues").click();
    const before = new Map(f.values);
    let fired = false;
    f.local.fault = (phase, key) => {
      if (fired || phase !== "after-set" || !key.startsWith(home)) return;
      fired = true;
      if (race === "retire") {
        f.values.set(active, "other-viewer");
        before.set(active, "other-viewer");
      } else if (race === "discard") {
        f.values.delete(key);
      } else {
        f.values.set(key, "newer data");
        before.set(key, "newer data");
      }
    };
    f.submit().click();
    assert.ok(fired);
    assert.match(f.status(), /could not|changed/i);
    assert.deepEqual(f.values, before);
  }
});

test("detached or cancelled previews cannot be replayed against a new draft", async () => {
  const f = await setup();
  f.open();
  f.group("appearance").click();
  const stale = f.submit();
  f.el("[data-copy-cancel]").click();
  f.open();
  f.group("catalogues").click();
  stale.click();
  assert.deepEqual(f.values, f.before);
  const other = f.submit();
  f.render();
  other.click();
  assert.deepEqual(f.values, f.before);
});

function cannotCopy(f) {
  f.render();
  const before = new Map(f.values);
  const count = f.profiles.profiles().length;
  const open = f.el("[data-copy-open]");
  if (open) {
    open.click();
    if (f.submit()) {
      f.group("appearance").click();
      f.submit().click();
    }
    assert.match(f.status(), /unavailable/i);
  }
  assert.equal(f.profiles.profiles().length, count);
  assert.deepEqual(f.values, before);
}

const second = { ...source, id: "secondary", name: "Other", main: false };
for (const [description, initial, later] of [
  ["locked owner and a sparse document", { profiles: [{ ...source, locked: true }] }, { addons: [] }],
  ["owner whose protection fields disappeared", { profiles: [{ ...source, locked: true }] }, { profiles: [{ id: source.id, main: true }] }],
  ["locked secondary missing from the next roster", { profiles: [source, { ...second, locked: true }] }, { profiles: [source] }],
  ["deleted secondary missing from the next roster", { profiles: [source, second], deletedProfiles: [second.id] }, { profiles: [source] }],
  ["Kids secondary with missing flags", { profiles: [source, { ...second, settings: { isKids: true } }] },
    { profiles: [source, { id: second.id, name: "Other" }] }],
  ["restricted owner", { profiles: [{ ...source, restricted: true }] }],
  ["Kids owner", { profiles: [{ ...source, kids: true }] }],
  ["owner with parental limits", { profiles: [{ ...source, parental: { maturityCeiling: 12 } }] }],
]) {
  test("copy requires fresh explicit adult access for " + description, async () => {
    const f = await setup();
    if (initial.profiles.length === 2) {
      f.accounts.applySyncDoc({ vortx: { profiles: [source, second] } });
      f.profiles.setActiveProfile(second.id);
      f.render();
      f.open();
      assert.ok(f.submit(), "verified unlocked secondary is available");
    }
    f.accounts.applySyncDoc({ vortx: initial });
    cannotCopy(f);
    if (later) {
      f.accounts.applySyncDoc({ vortx: later });
      cannotCopy(f);
    }
  });
}

test("legacy merge keeps protected local secondary markers even with an unlocked summary", async () => {
  const f = await setup({ existing: { id: second.id, name: "Retained", avatar: "A", look: {}, locked: true } });
  f.accounts.applySyncDoc({ vortx: { profiles: [source, second] } });
  f.profiles.setActiveProfile(second.id);
  cannotCopy(f);
  assert.equal(JSON.parse(f.values.get(roster))[1].locked, true);
});

test("retaining a previously unlocked overlay after omission is insufficient copy authority", async () => {
  const f = await setup();
  f.accounts.applySyncDoc({ vortx: { profiles: [source, second] } });
  f.profiles.setActiveProfile(second.id);
  f.accept(source);
  assert.equal(f.profiles.activeProfileId(), second.id);
  cannotCopy(f);
});

test("fresh local provenance ends once an account roster claims that profile ID", async () => {
  const f = await setup();
  const local = f.profiles.addProfile("Local", "A");
  f.accounts.applySyncDoc({ vortx: { profiles: [source, { ...second, id: local.id, locked: true }] } });
  f.accept(source);
  cannotCopy(f);
});

test("a folder's pinned member stays behind earlier root rows after flattening", async () => {
  const f = await setup();
  const initial = JSON.parse(f.values.get(layout + f.binding));
  initial.order = [f.a, initial.folders[0].id];
  initial.hidden = [];
  f.values.set(layout + f.binding, JSON.stringify(initial));
  f.open();
  f.group("catalogues").click();
  f.submit().click();
  f.profiles.setActiveProfile(f.profiles.profiles().at(-1).id);
  const saved = JSON.parse(f.values.get(layout + f.choices.openHomeViewer().binding));
  const byPin = (a,b) => Number(saved.pinned.includes(b)) - Number(saved.pinned.includes(a));
  assert.deepEqual([...saved.order].sort(byPin), [f.a, f.c, f.b]);
});

test("a sparse claim retires a local source even when the next summary omits the claim", async () => {
  const f = await setup();
  const local = f.profiles.addProfile("Local", "A");
  f.accounts.applySyncDoc({ profileEdits: { editedAt: 2, roster: [{ id: local.id, restricted: true }] } });
  f.accept(source);
  cannotCopy(f);
});

test("a protection marker for the retained owner ID cannot be missed via its mirror ID", async () => {
  const f = await setup();
  f.accounts.applySyncDoc({ vortx: { profiles: [source], roster: [{ id: f.original, locked: true }] } });
  cannotCopy(f);
});

for (const location of ["roster", "deletedProfiles", "profileEdits", "retained", "fresh"]) {
  test("inconsistent UUID casing cannot bypass a protection in " + location, async () => {
    const id = "a1221111-1111-4111-8111-11111111bbbb";
    const f = await setup({ existing: location === "retained" ? { id, name: "Known", avatar: "A", locked: true, look: {} } : undefined });
    const profile = { ...second, id: id.toUpperCase() };
    const doc = { vortx: { profiles: [source, profile] } };
    const lock = { id, pin: "synthetic" };
    if (location === "roster") doc.vortx.roster = [lock];
    if (location === "deletedProfiles") doc.vortx.deletedProfiles = [id];
    if (location === "profileEdits") doc.profileEdits = { editedAt: 2, roster: [lock] };
    if (location === "fresh") {
      const local = f.profiles.addProfile("Local", "A");
      doc.vortx.roster = [{ ...lock, id: local.id.toUpperCase() }];
    }
    f.accounts.applySyncDoc(doc);
    if (location !== "fresh") f.profiles.setActiveProfile(profile.id);
    cannotCopy(f);
  });
}

test("opaque IDs stay case sensitive when checking different profiles", async () => {
  const f = await setup();
  f.accounts.applySyncDoc({ vortx: { profiles: [source, second], roster: [{ id: second.id.toUpperCase(), locked: true }] } });
  f.profiles.setActiveProfile(second.id);
  f.render();
  f.open();
  assert.ok(f.submit());
});

test("a reloaded Settings view admits an unchanged adult roster only after account confirmation", async () => {
  const first = await setup();
  const saved = new Map(first.values);
  const f = await fresh();
  globalThis.HTMLElement = class {};
  globalThis.document = createFakeDom({ Base: HTMLElement }).document;
  document.documentElement.style = { setProperty() {}, removeProperty() {} };
  location.hash = "#/settings";
  f.local.values = saved;
  seedOwned(session());
  f.vault.startSessionAuthority();
  const account = await import("./account.ts" + f.query);
  const view = await import("../views/settings.ts" + f.query);
  account.currentSession();
  const host = document.body.appendChild(document.createElement("main"));
  const render = () => view.renderSettings(host, [addon]);
  const enabled = value => {
    for (const selector of ["[data-manage-picks]", '[data-action="playback-check"]']) {
      assert.equal(!!host.querySelector(selector).disabled, !value);
    }
  };
  render();
  enabled(false);
  let paints = 0;
  window.addEventListener("vortx:profile-changed", () => { paints++; render(); });
  for (let i = 0; i < 2; i++) {
    assert.ok(account.applySyncDoc({ vortx: { profiles: [source] } }));
    enabled(true);
    assert.equal(paints, 1);
  }
});

test("a limited legacy profile cannot see or revive hidden titles or device advice", async () => {
  const f = await setup();
  const { hiddenRecommendations } = await import("./hiddenRecommendations.ts" + f.query);
  const { viewerLocal } = await import("./viewerLocal.ts" + f.query);
  const { playbackChoices } = await import("./playbackChoices.ts" + f.query);
  const prefs = () => playbackChoices(viewerLocal("playback-choices"));
  const sync = vortx => assert.ok(f.accounts.applySyncDoc({ vortx }));
  const both = { profiles: [source, second] };
  sync(both);
  f.profiles.setActiveProfile(second.id);
  for (const denied of [
    { profiles: [source, { ...second, parental: { kids: false, maturityCeiling: "PG" } }] },
    { ...both, roster: [{ id: second.id, locked: true }] },
    { ...both, roster: [{ id: second.id, parental: { locked: true } }] },
    { ...both, roster: [{ id: second.id, parental: { pin: "set" } }] },
    { profiles: [source, { ...second, pending: true }] },
    { ...both, deletedProfiles: [second.id] },
    { profiles: [source] },
  ]) {
    const old = hiddenRecommendations();
    assert.ok(old.read().hide({ type: "movie", id: "synthetic", name: "Previously hidden" }));
    assert.ok(prefs().save(new Set(["linger"])));
    sync(denied);
    assert.equal(old.read(), null);
    assert.equal(hiddenRecommendations(), null);
    assert.equal(prefs(), undefined);
    sync(both);
    assert.deepEqual(hiddenRecommendations().read().entries, []);
    assert.deepEqual([...prefs().active], []);
  }
});
