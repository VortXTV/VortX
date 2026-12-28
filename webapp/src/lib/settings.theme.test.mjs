import { test, beforeEach, afterEach } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { createFakeDom, FakeEvent } from "./fixtures/fakeDom.mjs";

// Exercise Settings, the real file validator, profile switching, storage and root colour tokens.
const stubs = {
  "../lib/account": "export const currentSession=()=>null,accountSyncStatus=()=>({}),signOut=()=>{},retryAccountSync=()=>{};",
  "../lib/controllerInput": "export const connectedControllerFamily=()=>null;",
};
registerHooks({ resolve(specifier, context, next) {
  if (context.parentURL?.endsWith("/views/settings.ts") && stubs[specifier]) {
    return { url: "data:text/javascript," + encodeURIComponent(stubs[specifier]), shortCircuit: true };
  }
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
    return { url: new URL(specifier + ".ts", context.parentURL).href, shortCircuit: true };
  }
  return next(specifier, context);
} });
globalThis.window = new EventTarget();
globalThis.HTMLElement = class {};
globalThis.document = createFakeDom({ Base: HTMLElement }).document;
const values = new Map(), tokens = new Map(), writes = [], requests = [];
document.documentElement.style = { setProperty: (k, v) => tokens.set(k, v), removeProperty: k => tokens.delete(k) };
globalThis.localStorage = { getItem: k => values.get(k) ?? null, setItem(k, v) { writes.push(k); values.set(k, v); },
  removeItem(k) { writes.push(k); values.delete(k); } };
globalThis.sessionStorage = { getItem: () => null, setItem: k => writes.push(k), removeItem: k => writes.push(k) };
globalThis.fetch = async url => { requests.push(url); throw Error("offline"); };
const { renderSettings, handleSettingsClick } = await import("../views/settings.ts");
const { initLocalTheme } = await import("./localTheme.ts");
const { getSettings, updateSettings } = await import("./settings.ts");
const { parseHexColor, contrastRatio, THEME_LIMITS } = await import("./themeFile.ts");
const { exportBackup } = await import("./store.ts");
const profiles = await import("./profiles.ts");
const { startSessionAuthority } = await import("./vault.ts");
startSessionAuthority();
initLocalTheme();
const host = document.body.appendChild(document.createElement("main"));
host.addEventListener("click", e => handleSettingsClick(e.target));
const get = selector => host.querySelector(selector);
const btn = id => get('[data-action="' + id + '-theme"]');
const status = () => get("#theme-status").textContent;
const file = (accent, extra = {}) => JSON.stringify({ format: "vortx-theme", version: 1, colors: { accent }, ...extra });
const payload = file("#aBc", { name: "PrivateField", author: "PrivateField", tmdbKey: "PrivateField",
  webCss: ".chip{color:red;background:url(https://example.invalid/PrivateField)}", textScale: 1.4 });
const prefix = "vortx.web.theme-colours.";
const storage = key => window.dispatchEvent(Object.assign(new Event("storage"), { key }));
const tick = () => new Promise(resolve => setImmediate(resolve));
async function pick(source) {
  btn("import").click();
  const input = get("#theme-file");
  const bytes = typeof source === "string" ? new TextEncoder().encode(source) : source;
  input.files = [source.arrayBuffer ? source : { size: bytes.length, arrayBuffer: async () => bytes.buffer }];
  input.dispatchEvent(new FakeEvent("change"));
  await tick();
}
beforeEach(() => {
  for (const key of values.keys()) if (key.startsWith(prefix)) values.delete(key);
  profiles.setActiveProfile(profiles.profiles()[0].id);
  renderSettings(host);
  writes.length = requests.length = 0;
});
afterEach(() => assert.deepEqual(requests, []));

test("Settings previews canonical colours only, persists on Apply and restores the current presets on Reset", async () => {
  const base = new Map(tokens), prefs = structuredClone(getSettings());
  assert.equal(btn("import").closest(".settings-row").querySelector(".settings-scope").textContent, "This profile on this browser");
  assert.equal(btn("apply").disabled, true);
  await pick(payload);
  assert.match(get("#theme-preview").textContent, /#AABBCC/);
  assert.doesNotMatch(host.innerHTML, /PrivateField|example\.invalid/);
  assert.deepEqual(tokens, base);
  btn("cancel").click();
  assert.equal(get("#theme-preview").textContent, "");
  btn("apply").click();
  assert.deepEqual(writes, []);
  await pick(payload);
  btn("apply").click();
  assert.equal(tokens.get("--accent"), "#AABBCC");
  assert.deepEqual(getSettings(), prefs);
  assert.equal(writes.length, 1);
  assert.ok(writes[0].startsWith(prefix));
  assert.doesNotMatch(values.get(writes[0]), /PrivateField|webCss|example\.invalid|author|tmdbKey|textScale/);
  assert.doesNotMatch(exportBackup(), /#AABBCC|theme-colours/);
  assert.equal(get('[data-action="set-accent"]').disabled, true);
  assert.equal(get('[data-action="set-bg"]').disabled, true);
  updateSettings({ textScale: 1.1 });
  assert.equal(tokens.get("--accent"), "#AABBCC");
  assert.equal(tokens.get("--text-scale"), "1.1");
  const key = writes[0];
  const saved = values.get(key);
  values.delete(key);
  storage(key);
  assert.equal(tokens.get("--accent"), base.get("--accent"));
  values.set(key, saved);
  storage(key);
  renderSettings(host);
  assert.equal(tokens.get("--accent"), "#AABBCC");
  btn("reset").click();
  assert.equal(values.has(key), false);
  assert.equal(tokens.get("--accent"), base.get("--accent"));
  assert.equal(tokens.get("--bg"), base.get("--bg"));
  assert.equal(get('[data-action="set-accent"]').disabled, false);
  assert.equal(get('[data-action="set-bg"]').disabled, false);
  assert.equal(document.activeElement, btn("import"));
});

test("both fills and fixed text remain legible across all imported web surfaces", async () => {
  await pick(file("#111", { colors: { accent: "#111", accentBright: "#452301", canvas: "#FFF", surface1: "#ddd",
    surface2: "#fff", surface3: "#fff", onAccent: "#777" } }));
  const tile = get("#theme-preview").innerHTML;
  btn("apply").click();
  const rgb = key => parseHexColor(tokens.get(key));
  for (const fill of ["--accent", "--accent-bright"]) {
    assert.ok(tile.includes(tokens.get(fill)));
    assert.ok(contrastRatio(rgb(fill), rgb("--on-accent")) >= 4.5);
    for (const surface of ["--bg", "--surface", "--surface-2", "--surface-3"]) {
      assert.ok(contrastRatio(rgb(fill), rgb(surface)) >= 4.5);
      assert.ok(contrastRatio(parseHexColor("#A89F94"), rgb(surface)) >= 4.5);
      const soft = rgb(surface).map((v, i) => Math.round(.82 * v + .18 * rgb("--accent")[i]));
      assert.ok(contrastRatio(rgb("--accent-bright"), soft) >= 4.5);
    }
  }
});

test("strict case, duplicate keys, byte boundaries, failed read and invalid UTF-8 preserve the last good choice", async () => {
  await pick(file("#abc").padEnd(THEME_LIMITS.maxFileBytes));
  btn("apply").click();
  const base = new Map(tokens);
  assert.equal(tokens.get("--accent"), "#AABBCC");
  let reads = 0;
  for (const bad of [file("#abc").replace("vortx-theme", "VortX-Theme"), file("#abc").replace("accent", "Accent"),
    file("#abc").replace('"accent"', '"accent":"#000","accent"'), file("#abc", { version: 2 }),
    file("url(https://example.invalid)"), new Uint8Array([0xff]), new Blob([]),
    { size: 65537, arrayBuffer() { reads++; } }, { size: 20, arrayBuffer() { throw Error("PrivateField"); } }]) {
    await pick(file("#fed"));
    await pick(bad);
    assert.equal(btn("apply").disabled, true);
    assert.ok(status() && !status().includes("PrivateField"));
    btn("apply").click();
    assert.deepEqual(tokens, base);
    assert.equal(writes.length, 1);
  }
  assert.equal(reads, 0);
});

test("a newer selection, detached Settings or viewer retirement invalidates an outstanding read and old clicks", async () => {
  const deferred = () => {
    let resolve;
    const promise = new Promise(done => { resolve = done; });
    return { size: 120, arrayBuffer: () => promise, finish: () => resolve(new TextEncoder().encode(payload).buffer) };
  };
  const first = deferred();
  await pick(first);
  await pick(file("#fed"));
  first.finish();
  await tick();
  assert.match(get("#theme-preview").textContent, /#FFEEDD/);
  const old = btn("apply");
  renderSettings(host);
  old.click();
  assert.deepEqual(writes, []);
  const later = deferred();
  await pick(later);
  storage("vortx.web.activeProfile.v1");
  later.finish();
  await tick();
  assert.doesNotMatch(host.innerHTML, /#AABBCC/);
  assert.deepEqual(writes, []);
  renderSettings(host);
  await pick(payload);
  btn("apply").click();
  const key = writes[0], original = profiles.activeProfileId(), other = profiles.addProfile("Other", "blue");
  const reset = btn("reset");
  profiles.setActiveProfile(other.id);
  assert.notEqual(tokens.get("--accent"), "#AABBCC");
  profiles.setActiveProfile(original);
  assert.equal(tokens.get("--accent"), "#AABBCC");
  reset.click();
  assert.ok(values.has(key));
});

test("quota refusal, malformed stored content and a newer saved palette never authorise stale writes", async () => {
  const base = new Map(tokens);
  await pick(payload);
  const save = localStorage.setItem;
  localStorage.setItem = () => { throw Error("quota"); };
  try { btn("apply").click(); } finally { localStorage.setItem = save; }
  assert.deepEqual(tokens, base);
  assert.match(status(), /save/i);
  btn("apply").click();
  const key = writes[0];
  assert.equal(tokens.get("--accent"), "#AABBCC");
  await pick(file("#fed"));
  values.set(key, payload);
  btn("apply").click();
  storage(key);
  assert.deepEqual(tokens, base);
  assert.equal(values.get(key), payload);
  assert.equal(writes.length, 1);
});

test("a changed profile during the saved colour read retires the editor before publication or Apply", async () => {
  const active = "vortx.web.activeProfile.v1";
  const original = values.get(active);
  const read = localStorage.getItem;
  await pick(payload);
  let switched = false;
  localStorage.getItem = key => {
    const value = read(key);
    if (key.startsWith(prefix)) {
      switched = true;
      values.set(active, "not-in-the-roster");
    }
    return value;
  };
  try {
    btn("apply").click();
    assert.equal(switched, true);
    assert.equal(get("#theme-preview").textContent, "");
    assert.equal(btn("import").disabled, true);
    assert.deepEqual(writes, []);
    renderSettings(host);
    assert.equal(btn("import").disabled, true);
  } finally {
    localStorage.getItem = read;
    values.set(active, original);
  }
  assert.notEqual(tokens.get("--accent"), "#AABBCC");
});

test("a delivered apply then reset for this viewer retires a pending read even when storage is back to empty", async () => {
  await pick(payload);
  btn("apply").click();
  const key = writes[0], saved = values.get(key);
  btn("reset").click();
  writes.length = 0;
  await pick(file("#fed"));
  storage(prefix + "another-viewer");
  assert.equal(btn("apply").disabled, false);
  let finish;
  const pending = new Promise(resolve => { finish = resolve; });
  await pick({ size: 100, arrayBuffer: () => pending });
  values.set(key, saved);
  values.delete(key);
  storage(key);
  storage(key);
  finish(new TextEncoder().encode(payload).buffer);
  await tick();
  assert.equal(get("#theme-preview").textContent, "");
  assert.equal(btn("apply").disabled, true);
  btn("apply").click();
  assert.deepEqual(writes, []);
  assert.equal(values.has(key), false);
});

test("an external Apply blocks stale Accent and Background actions before and after the storage event", async () => {
  await pick(payload);
  btn("apply").click();
  const key = writes[0], saved = values.get(key);
  btn("reset").click();
  writes.length = 0;
  const preset = get('[data-action="set-accent"]');
  assert.equal(preset.disabled, false);
  values.set(key, saved);
  preset.click();
  assert.deepEqual(writes, []);
  assert.equal(preset.disabled, true);
  values.delete(key);
  renderSettings(host);
  const accent = get('[data-action="set-accent"]'), bg = get('[data-action="set-bg"]');
  assert.equal(accent.disabled, false);
  assert.equal(bg.disabled, false);
  values.set(key, saved);
  storage(key);
  assert.equal(tokens.get("--accent"), "#AABBCC");
  for (const control of [accent, bg]) {
    assert.equal(control.disabled, true);
    control.click();
  }
  assert.deepEqual(writes, []);
  renderSettings(host);
  btn("reset").click();
  assert.equal(get('[data-action="set-accent"]').disabled, false);
  assert.equal(get('[data-action="set-bg"]').disabled, false);
});

test("lightweight browsing and trailer controls keep focus, remain device-local and never enable media", () => {
  const root = document.documentElement;
  const autoplay = getSettings().trailerAutoplayAllowed;
  const sound = getSettings().trailerAutoplaySound;
  const change = (selector, key, expected) => {
    const button = get(selector);
    assert.ok(button);
    assert.equal(button.closest(".settings-row").querySelector(".settings-scope").textContent, "This browser");
    button.focus();
    button.click();
    assert.equal(document.activeElement, get(selector));
    assert.equal(getSettings()[key], expected);
    assert.equal(getSettings().trailerAutoplayAllowed, autoplay);
    assert.equal(getSettings().trailerAutoplaySound, sound);
  };
  change('[data-action="toggle-lightweight"]', "lightweightBrowsing", true);
  change('[data-action="set-ambient"][data-ambient="off"]', "ambientEffects", "off");
  change('[data-action="set-trailer-delay"][data-delay="10"]', "trailerDelay", 10);
  change('[data-action="set-trailer-framing"][data-framing="fit"]', "trailerFraming", "fit");
  change('[data-action="set-trailer-focus"][data-focus="right"]', "trailerFocus", "right");
  assert.equal(root.getAttribute("data-lightweight"), "true");
  assert.equal(root.getAttribute("data-ambient"), "off");
  const search = get("#settings-search");
  for (const [term, action] of [["low impact", "toggle-lightweight"], ["battery", "set-ambient"],
    ["zoom", "set-trailer-framing"], ["preview position", "set-trailer-focus"]]) {
    search.value = term;
    search.dispatchEvent(new FakeEvent("input", { bubbles: true }));
    assert.equal(get('[data-action="' + action + '"]').closest(".settings-section").hidden, false);
  }
});
