import { test, beforeEach, afterEach } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { registerHooks } from "node:module";
import { Storage, session, seedOwned, storageEvent } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

// Real Settings, session authority, viewer selection and section arrangement. No device or account calls.
registerHooks({ resolve(name, context, next) {
  let stub;
  if (context.parentURL?.endsWith("/views/settings.ts")) {
    if (name === "../lib/account") stub = "export const currentSession=()=>null,accountSyncStatus=()=>({}),signOut=()=>{},retryAccountSync=()=>{};";
    if (name === "../lib/controllerInput") stub = "export const connectedControllerFamily=()=>null;";
  }
  if (context.parentURL?.endsWith("/lib/tvnav.ts") && ["./player", "./playerControls"].includes(name)) {
    stub = "export const isPlayerOpen=()=>false,dismissPlayerSurface=()=>false,close=()=>{},hidePlayerControls=()=>false;";
  }
  return stub ? { url: "data:text/javascript," + encodeURIComponent(stub), shortCircuit: true } : next(name, context);
} });
const requests = [];
globalThis.window = new EventTarget();
globalThis.HTMLElement = class {};
globalThis.document = createFakeDom({ Base: HTMLElement }).document;
globalThis.location = { origin: "https://web.vortx.tv", hash: "#/settings", search: "" };
globalThis.localStorage = new Storage();
globalThis.sessionStorage = new Storage();
globalThis.fetch = async url => { requests.push(url); throw Error("Unexpected transport"); };
const root = document.documentElement;
root.style = { setProperty() {}, removeProperty() {} };
const app = document.body.appendChild(document.createElement("div"));
app.id = "app";
app.innerHTML = '<header class="brandbar"></header><main id="main"></main><nav class="tabbar"><a href="#/">Home</a></nav>';
const host = document.getElementById("main"), nav = app.querySelector(".tabbar");
const profiles = await import("./profiles.ts");
const store = await import("./store.ts");
const { startSessionAuthority } = await import("./vault.ts");
const { getSettings, updateSettings } = await import("./settings.ts");
const { viewerLocal } = await import("./viewerLocal.ts");
const { renderSettings, handleSettingsClick, disposeSettingsHistory } = await import("../views/settings.ts");
host.addEventListener("click", e => handleSettingsClick(e.target));
startSessionAuthority();
const owner = profiles.activeProfileId();
const { initViewLayout } = await import("./viewLayout.ts");
initViewLayout();
const get = selector => host.querySelector(selector);
const button = op => get('[data-view="' + op + '"]');
const choice = (key, option) => get('[data-action="view-' + key + '"][data-option="' + option + '"]');
const section = id => get('[data-section="' + id + '"]');
const sections = () => host.querySelectorAll(".settings-section").filter(s => !s.hidden).map(s => s.dataset.section);
const storage = key => window.dispatchEvent(Object.assign(new Event("storage"), { key }));
const key = () => viewerLocal("view-layout").key;
const search = value => {
  const field = get("#settings-search");
  field.value = value;
  field.dispatchEvent(new FakeEvent("input"));
};
function apply() {
  assert.ok(button("preview"), "Visible Simple view entry above the hideable sections");
  button("preview").click();
  button("apply").click();
}
beforeEach(() => {
  root.classList.remove("tv");
  for (const name of localStorage.values.keys()) {
    if (name.startsWith("vortx.web.view-layout.") || name.startsWith("vortx.web.settings-order.")) localStorage.values.delete(name);
  }
  profiles.setActiveProfile(owner);
  renderSettings(host);
  localStorage.writes.length = 0;
});
afterEach(() => {
  localStorage.fault = undefined;
  delete globalThis.__TAURI__;
  assert.deepEqual(requests, []);
});

test("preview, Escape, Cancel and Apply separate inspection from changing one local preference", () => {
  updateSettings({ background: "oled", textScale: 1.25, performance: "reduced", lightweightBrowsing: true,
    ambientEffects: "off", trailerAutoplayAllowed: false });
  renderSettings(host);
  const prefs = structuredClone(getSettings());
  const before = sections();
  localStorage.writes.length = 0;
  assert.equal(button("preview")?.textContent, "Simple view");
  assert.equal(key(), profiles.seriesLocalKey("view-layout", null, owner));
  button("apply").click();
  button("preview").click();
  const panel = get("#simple-view-preview");
  assert.equal(panel.hidden, false);
  assert.equal(document.activeElement, button("cancel"));
  for (const word of ["Animated previews", "Network", "Background", "All settings"]) assert.ok(panel.textContent.includes(word));
  assert.equal(button("preview").getAttribute("aria-expanded"), "true");
  button("cancel").dispatchEvent(keydown("Escape"));
  assert.equal(panel.hidden, true);
  assert.equal(document.activeElement, button("preview"));
  button("preview").click();
  button("cancel").click();
  assert.deepEqual(sections(), before);
  assert.deepEqual(localStorage.writes, []);
  apply();
  assert.deepEqual(localStorage.writes, [["set", key()]]);
  assert.deepEqual(sections(), ["profiles", "account", "appearance", "audio", "backup"]);
  assert.equal(button("all").textContent, "All settings");
  assert.equal(button("exit").textContent, "Turn off Simple view");
  assert.equal(document.activeElement, button("all"));
  assert.deepEqual(getSettings(), prefs);
  assert.doesNotMatch(store.exportBackup(), /view-layout|view-gradient|view-font/);
  renderSettings(host);
  assert.ok(section("playback").hidden);
  button("exit").click();
  assert.deepEqual(sections(), before);
  assert.equal(document.activeElement, button("preview"));
  assert.equal(localStorage.getItem(key()), null);
  assert.deepEqual(getSettings(), prefs);
});

test("pins, hidden Appearance, search and unsaved edits survive a temporary visit to All settings and exit", () => {
  const full = sections();
  const order = viewerLocal("settings-order").key;
  const original = JSON.stringify({ order: full, pinned: ["about"], hidden: ["appearance", "metadata"] });
  localStorage.setItem(order, original);
  renderSettings(host);
  const arranged = sections();
  const draft = get("#prefer-words");
  draft.value = "private pending edit";
  apply();
  assert.deepEqual(sections(), ["about", "profiles", "account", "audio", "backup"]);
  search("font");
  assert.ok(!section("appearance").hidden);
  button("all").click();
  assert.equal(get("#settings-search").value, "");
  assert.deepEqual(sections().sort(), [...full].sort());
  assert.equal(get("#prefer-words"), draft);
  assert.equal(draft.value, "private pending edit");
  const saved = localStorage.getItem(key());
  assert.equal(button("all").textContent, "Back to Simple view");
  const clock = get('[data-action="toggle-player-clock"]');
  clock.focus();
  clock.click();
  assert.equal(section("playback").hidden, false, "editing a setting retains the full list");
  assert.equal(document.activeElement, get('[data-action="toggle-player-clock"]'));
  assert.equal(localStorage.getItem(key()), saved);
  button("all").click();
  assert.equal(section("playback").hidden, true);
  search("API key");
  assert.deepEqual(sections(), ["metadata"]);
  get("[data-settings-clear]").click();
  assert.ok(section("metadata").hidden);
  button("exit").click();
  assert.deepEqual(sections(), arranged);
  assert.equal(localStorage.getItem(order), original);
});

test("display choices use separate controls and keep the same navigation, typography scale and viewer preferences", () => {
  const before = structuredClone(getSettings());
  for (const [name, option] of [["gradient", "ocean"], ["font", "serif"], ["size", "comfortable"], ["nav", "top"]]) {
    const field = choice(name, option);
    assert.ok(field, name);
    assert.equal(field.closest(".settings-row").querySelector(".settings-scope").textContent, "This profile on this browser");
    field.focus();
    field.click();
    assert.equal(document.activeElement, field);
    assert.equal(field.getAttribute("aria-pressed"), "true");
    assert.equal(root.getAttribute("data-view-" + name), option);
  }
  assert.equal(choice("margin", "extra"), null, "TV margin is specific to a TV");
  assert.equal(app.children[1], nav);
  assert.equal(app.querySelectorAll(".tabbar").length, 1);
  apply();
  button("exit").click();
  assert.equal(root.getAttribute("data-view-gradient"), "ocean");
  assert.deepEqual(getSettings(), before);
  search("top navigation");
  assert.deepEqual(sections(), ["appearance"]);
  get("[data-settings-clear]").click();
  for (const [name, option] of [["nav", "bottom"], ["size", "standard"], ["gradient", "off"], ["font", "default"]]) {
    choice(name, option).click();
    assert.equal(root.getAttribute("data-view-" + name), null);
  }
  assert.equal(app.children.at(-1), nav);
  assert.equal(localStorage.getItem(key()), null);
});

test("profile changes retire controls, restore the appropriate shell and remove deleted guest slots", async t => {
  const other = profiles.addProfile("Other", "moon");
  t.after(() => { profiles.setActiveProfile(owner); profiles.deleteProfile(other.id); });
  profiles.setActiveProfile(owner);
  renderSettings(host);
  const first = key();
  choice("gradient", "dusk").click();
  choice("nav", "top").click();
  apply();
  button("all").click();
  const old = button("exit");
  const saved = localStorage.getItem(first);
  assert.doesNotMatch(first + saved, /Other|moon|vortx\.session/);
  profiles.setActiveProfile(other.id);
  assert.equal(root.getAttribute("data-view-gradient"), null);
  assert.equal(app.children.at(-1), nav);
  renderSettings(host);
  assert.equal(button("preview").hidden, false);
  const second = key();
  assert.notEqual(first, second);
  choice("gradient", "ocean").click();
  profiles.setActiveProfile(owner);
  old.click();
  assert.equal(localStorage.getItem(first), saved);
  assert.equal(root.getAttribute("data-view-gradient"), "dusk");
  renderSettings(host);
  assert.ok(section("playback").hidden, "temporary full list belongs only to the original visit");
  profiles.deleteProfile(other.id);
  assert.equal(localStorage.getItem(second), null);
  assert.equal(localStorage.getItem(first), saved);
});

test("invalid data, denied writes and a newer tab never disable access to the complete list", () => {
  const id = key();
  for (const raw of ["{broken", '{"simple":true,"font":"url(example.invalid)"}', "x".repeat(2000)]) {
    localStorage.setItem(id, raw);
    renderSettings(host);
    assert.ok(!section("playback").hidden);
    assert.equal(root.getAttribute("data-view-font"), null);
    assert.equal(localStorage.getItem(id), raw);
  }
  localStorage.removeItem(id);
  renderSettings(host);
  localStorage.fault = (op, name) => { if (name === id && op === "before-set") throw Error("Quota"); };
  apply();
  assert.match(get("[data-view-status]").textContent, /could not save/i);
  assert.ok(!section("playback").hidden);
  localStorage.fault = undefined;
  renderSettings(host);
  apply();
  const saved = localStorage.getItem(id);
  localStorage.fault = (op, name) => { if (name === id && op === "before-remove") throw Error("Quota"); };
  button("exit").click();
  assert.equal(localStorage.getItem(id), saved);
  button("all").click();
  assert.ok(!section("playback").hidden);
  localStorage.fault = undefined;
  const old = choice("gradient", "dusk");
  localStorage.removeItem(id);
  old.click();
  assert.equal(localStorage.getItem(id), null);
  storage(id);
  assert.equal(root.getAttribute("data-view-gradient"), null);
  assert.ok(!section("playback").hidden);
});

test("desktop, webOS and Tizen use the same buttons and Back cancels without applying", async () => {
  globalThis.__TAURI__ = { core: { invoke: () => assert.fail("unexpected bridge") } };
  renderSettings(host);
  assert.ok(button("preview"));
  assert.ok(!get('[data-action="native-player-controls"]').hidden);
  delete globalThis.__TAURI__;
  location.search = "?tv=1";
  globalThis.MutationObserver = class { observe() {} };
  globalThis.requestAnimationFrame = () => 0;
  const { initTvPlatform } = await import("./tvnav.ts");
  initTvPlatform();
  for (const keyCode of [461, 10009]) {
    renderSettings(host);
    button("preview").focus();
    document.activeElement.dispatchEvent(keydown("Enter"));
    assert.equal(document.activeElement, button("cancel"));
    document.activeElement.dispatchEvent(keydown("Enter", { repeat: true }));
    document.activeElement.dispatchEvent(keydown("Unidentified", { keyCode }));
    assert.equal(get("#simple-view-preview").hidden, true);
    assert.equal(document.activeElement, button("preview"));
    assert.equal(location.hash, "#/settings");
    assert.equal(localStorage.getItem(key()), null);
    choice("margin", "extra").focus();
    document.activeElement.dispatchEvent(keydown("Enter"));
    assert.equal(root.getAttribute("data-view-margin"), "extra");
    choice("margin", "standard").click();
  }
});

test("OLED and imported colours suppress the wash without overwriting the chosen gradient", async () => {
  const { localThemeEditor, readLocalTheme } = await import("./localTheme.ts");
  updateSettings({ background: "warm" });
  choice("gradient", "dusk").click();
  const saved = localStorage.getItem(key());
  const solid = () => root.getAttribute("data-solid-canvas") === "true";
  assert.equal(solid(), false);
  updateSettings({ background: "oled" });
  assert.equal(solid(), true);
  updateSettings({ background: "warm" });
  assert.equal(solid(), false);
  const file = new File([JSON.stringify({ format: "vortx-theme", version: 1, colors: { accent: "#9fa" } })], "theme.json");
  const read = await readLocalTheme(file);
  assert.ok(read.ok);
  const palette = localThemeEditor();
  assert.ok(palette.save(read.colors));
  assert.ok(solid());
  assert.ok(palette.save(null));
  assert.equal(solid(), false);
  assert.equal(localStorage.getItem(key()), saved);
  assert.equal(root.getAttribute("data-view-gradient"), "dusk");
});

test("search reaches the named view controls without enabling anything or hiding the exit", () => {
  for (const words of ["simple view", "simplified view"]) {
    search(words);
    assert.equal(get("[data-settings-go]").disabled, false);
    get("[data-settings-go]").click();
    assert.equal(document.activeElement, get("[data-view-tools]"));
    assert.equal(get("#simple-view-preview").hidden, true);
    assert.equal(localStorage.getItem(key()), null);
    get("[data-settings-return]").click();
    assert.equal(document.activeElement, get("#settings-search"));
  }
  apply();
  search("all settings");
  get("[data-settings-go]").click();
  assert.equal(document.activeElement, get("[data-view-tools]"));
  assert.equal(button("exit").hidden, false);
  button("exit").click();
  assert.equal(get("#settings-search").value, "");
  assert.ok(!section("metadata").hidden);
});

test("a covered Settings page retires both the preview and appearance choices", () => {
  button("preview").click();
  const staleApply = button("apply"), staleFont = choice("font", "rounded");
  disposeSettingsHistory();
  staleApply.click();
  staleFont.click();
  assert.equal(localStorage.getItem(key()), null);
  assert.equal(root.getAttribute("data-view-font"), null);
});

test("held keys, a hidden document and a changed viewer cannot commit the pending preview", () => {
  button("preview").click();
  const pending = button("apply");
  const held = keydown("Enter", { repeat: true });
  pending.dispatchEvent(held);
  assert.equal(held.defaultPrevented, true);
  document.hidden = true;
  try { pending.click(); } finally { document.hidden = false; }
  assert.equal(localStorage.getItem(key()), null);
  const id = key();
  const roster = "vortx.web.profiles.v1";
  const raw = localStorage.getItem(roster);
  for (const restriction of ["kids", "restricted"]) {
    try {
      localStorage.setItem(roster, JSON.stringify([{ ...profiles.activeProfile(), [restriction]: true }]));
      storage(roster);
      pending.click();
      assert.equal(localStorage.getItem(id), null);
      assert.equal(viewerLocal("view-layout"), null);
      assert.ok(get("[data-view-tools]").hidden);
      assert.equal(root.getAttribute("data-view-nav"), null);
    } finally {
      localStorage.setItem(roster, raw);
      storage(roster);
    }
  }
});

test("another tab can change the visible layout without allowing a stale proposal", () => {
  const id = key();
  choice("gradient", "dusk").click();
  const saved = localStorage.getItem(id);
  apply();
  const replacement = localStorage.getItem(id);
  localStorage.setItem(id, saved);
  storage(id);
  assert.ok(!section("playback").hidden);
  button("preview").click();
  const staleApply = button("apply");
  localStorage.setItem(id, replacement);
  storage(id);
  staleApply.click();
  assert.equal(localStorage.getItem(id), replacement);
  assert.ok(section("playback").hidden);
  assert.ok(get("#simple-view-preview").hidden);
  localStorage.removeItem(id);
  storage(id);
  assert.equal(root.getAttribute("data-view-gradient"), null);
  assert.ok(!section("playback").hidden);
});

test("both static gradients retain readable text for every built-in accent, with no external assets", async () => {
  const { ACCENTS } = await import("./settings.ts");
  const { contrastRatio, parseHexColor, THEME_INKS, TEXT_CONTRAST_FLOOR } = await import("./themeFile.ts");
  const css = readFileSync(new URL("../styles/viewLayout.css", import.meta.url), "utf8");
  assert.doesNotMatch(css, /url\(|@font-face|@import/i);
  const endpoints = [...css.matchAll(/--view-(?:wash|edge): (#[0-9a-f]{6});/gi)].map(match => match[1]);
  assert.equal(endpoints.length, 4);
  const inks = [THEME_INKS.textTertiary, ...ACCENTS.flatMap(accent => [accent.base, accent.bright])];
  for (const colour of endpoints) {
    for (const ink of inks) {
      const ratio = contrastRatio(parseHexColor(colour), parseHexColor(ink));
      assert.ok(ratio >= TEXT_CONTRAST_FLOOR, ink + " on " + colour + " has contrast " + ratio);
    }
  }
});

test("restricted or reused account identities cannot inherit a previous view, even across failed removal", async () => {
  const scope = "account.synthetic";
  const account = session("synthetic");
  seedOwned(account);
  storageEvent();
  const install = (restricted, binding = "opaque") => {
    const row = { id: "viewer", name: "Viewer", binding, look: {}, restricted };
    profiles.setNativeProfiles(scope, [row]);
    store.setNativeAccountProjection({ scope, profiles: [row] });
    window.dispatchEvent(new Event("vortx:profile-changed"));
  };
  const { viewLayoutEditor } = await import("./viewLayout.ts");
  try {
    install(false);
    const editor = viewLayoutEditor();
    assert.ok(editor?.save({ ...editor.value, gradient: "ocean", simple: true }));
    const id = key();
    assert.equal(id, profiles.seriesLocalKey("view-layout", account, "viewer", "opaque"));
    assert.notEqual(id, profiles.seriesLocalKey("view-layout", session("synthetic", 7), "viewer", "opaque"));
    assert.notEqual(id, profiles.seriesLocalKey("view-layout", session("other"), "viewer", "opaque"));
    assert.notEqual(id, profiles.seriesLocalKey("view-layout", account, "viewer", "different"));
    localStorage.fault = (op, name) => {
      if (name === id && ["before-remove", "before-set"].includes(op)) throw Error("denied");
    };
    install(true);
    assert.equal(viewLayoutEditor(), undefined);
    assert.equal(root.getAttribute("data-view-gradient"), null);
    install(false);
    assert.notEqual(viewLayoutEditor()?.value.simple, true);
    localStorage.fault = undefined;
    install(false);
    assert.equal(localStorage.getItem(id), null);
    const fresh = viewLayoutEditor();
    assert.ok(fresh.save({ ...fresh.value, font: "rounded" }));
    profiles.forgetAccountSeriesData("SYNTHETIC");
    assert.equal(localStorage.getItem(id), null);
    assert.equal(fresh.current(), false);
  } finally {
    localStorage.fault = undefined;
    profiles.setNativeProfiles("", null);
    store.setNativeAccountProjection(null);
    localStorage.removeItem("vortx.session.v1");
    sessionStorage.removeItem("vortx.dk.v2");
    storageEvent();
    assert.equal(viewLayoutEditor(), undefined, "a missing session does not grant guest access");
    assert.equal(root.getAttribute("data-view-font"), null);
  }
});
