import test, { beforeEach } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

// Use the real settings, profile switch, storage and rendered controls. No account or device calls.
const stubs = {
  "../lib/account": `export const currentSession=()=>globalThis.session, accountSyncStatus=()=>({}),
    signOut=()=>{throw Error("unexpected sign out")}, retryAccountSync=()=>{throw Error("unexpected sync")};`,
  "../lib/vault": "export const sessionOwner=()=>({revision:globalThis.revision});",
  "../lib/controllerInput": "export const connectedControllerFamily=()=>null;",
};
registerHooks({ resolve(specifier, context, next) {
  if (context.parentURL?.endsWith("/lib/tvnav.ts") && ["./player", "./playerControls"].includes(specifier)) {
    const stub = "export const isPlayerOpen=()=>false,dismissPlayerSurface=()=>false,close=()=>{},hidePlayerControls=()=>false;";
    return { url: "data:text/javascript," + encodeURIComponent(stub), shortCircuit: true };
  }
  if (context.parentURL?.endsWith("/views/settings.ts") && stubs[specifier]) {
    return { url: "data:text/javascript," + encodeURIComponent(stubs[specifier]), shortCircuit: true };
  }
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
    return { url: new URL(specifier + ".ts", context.parentURL).href, shortCircuit: true };
  }
  return next(specifier, context);
} });
globalThis.HTMLElement = class {};
globalThis.document = createFakeDom({ Base: HTMLElement }).document;
document.documentElement.style = { setProperty() {}, removeProperty() {} };
globalThis.window = new EventTarget();
const values = new Map();
globalThis.localStorage = { getItem: key => values.get(key) ?? null, setItem: (key, value) => values.set(key, value),
  removeItem: key => values.delete(key) };
const { renderSettings, handleSettingsClick } = await import("../views/settings.ts");
const { getSettings, updateSettings } = await import("./settings.ts");
const profiles = await import("./profiles.ts");
const host = document.createElement("main");
document.body.appendChild(host);
host.addEventListener("click", e => handleSettingsClick(e.target));
const get = selector => host.querySelector(selector);
const search = () => get("#settings-search");
const action = name => get(`[data-action="${name}"]`);
const row = selector => get(selector)?.closest(".settings-row");
const scope = selector => row(selector)?.querySelector(".settings-scope")?.textContent;
const visible = () => host.querySelectorAll(".settings-section").filter(section => !section.hidden)
  .map(section => section.querySelector(".settings-eyebrow").textContent);
const account = { account: { username: "HiddenAccount", email: "private-user@invalid.test" } };
const apply = text => {
  const box = search();
  assert.ok(box, "Settings has a search field");
  box.focus();
  box.value = text;
  box.dispatchEvent(new FakeEvent("input", { bubbles: true }));
};
beforeEach(() => {
  globalThis.revision = (globalThis.revision ?? 0) + 1;
  globalThis.session = null;
  profiles.setNativeProfiles("", null);
  profiles.setActiveProfile(profiles.profiles()[0].id);
  profiles.updateProfileMeta(profiles.activeProfileId(), { name: "PrivateViewer" });
  document.documentElement.classList.remove("tv");
  renderSettings(host);
});

for (const [query, expected] of [
  ["closed captions", "Audio & Subtitles"], ["SUBTÍTULOS", "Audio & Subtitles"], ["subtitles size", "Subtitle Style"],
  ["source order", "Streams"], ["source priority", "Streams"], ["backups", "Backup & Restore"],
  ["restore", "Backup & Restore"], ["automatic subtitle timing", "Audio & Subtitles"], ["gamepad", "Game controller"],
  ["font colour", "Subtitle Style"], ["manage profiles", "Profiles"], ["API key", "Metadata"],
]) {
  test("Settings matches a displayed label or synonym for " + query, () => {
    apply(query);
    assert.ok(visible().includes(expected), expected);
    assert.equal(visible().includes("About"), false);
    assert.equal(document.activeElement, search());
  });
}

test("search, navigation and reset keep uncommitted text and secrets in the same controls", () => {
  const groups = visible();
  const draft = get("#prefer-words"), key = get("#tmdb-key");
  draft.value = "private pending edit";
  key.value = "secret-input-never-index";
  const before = new Map(values);
  apply("backup audio");
  get("[data-settings-go]").click();
  assert.equal(document.activeElement, row('[data-select="audio-fallback"]'));
  apply("backup");
  assert.ok(visible().includes("Audio & Subtitles"));
  get("[data-settings-go]").click();
  assert.equal(document.activeElement.closest(".settings-section").querySelector(".settings-eyebrow").textContent, "Backup & Restore");
  assert.equal(document.activeElement.dataset.action, undefined, "jump never selects an import or export action");
  get("[data-settings-return]").click();
  assert.equal(document.activeElement, search());
  for (const query of ["private pending edit", "secret-input-never-index", "PrivateViewer", "   #<img>   "]) {
    apply(query);
    assert.deepEqual(visible(), []);
    assert.match(get("[data-settings-status]").textContent, /No settings/);
    assert.ok(get("[data-settings-go]").disabled);
    assert.equal(get("[data-settings-status] img"), null);
  }
  get("[data-settings-clear]").click();
  assert.equal(document.activeElement, search());
  assert.equal(search().value, "");
  assert.deepEqual(visible(), groups);
  assert.equal(get("#prefer-words"), draft);
  assert.equal(get("#tmdb-key"), key);
  assert.equal(draft.value, "private pending edit");
  assert.equal(key.value, "secret-input-never-index");
  assert.deepEqual(values, before);
});

for (const tv of [false, true]) {
  test("one Enter reaches a row, keeps the remote after an edit and Escape returns to search, TV " + tv, () => {
    document.documentElement.classList.toggle("tv", tv);
    const old = getSettings().showClock;
    apply("clock");
    search().dispatchEvent(keydown("Enter", { isComposing: true }));
    assert.equal(document.activeElement, search());
    search().dispatchEvent(keydown("Enter"));
    assert.equal(document.activeElement, row('[data-action="toggle-player-clock"]'));
    assert.equal(getSettings().showClock, old);
    const button = action("toggle-player-clock");
    button.focus();
    button.click();
    assert.equal(getSettings().showClock, !old);
    assert.equal(search().value, "clock");
    assert.equal(document.activeElement, action("toggle-player-clock"));
    assert.deepEqual(visible(), ["Playback"]);
    document.activeElement.dispatchEvent(keydown("Escape"));
    assert.equal(document.activeElement, search());
    search().dispatchEvent(keydown("Escape"));
    assert.equal(search().value, "");
    assert.ok(visible().includes("About"));
  });
}

test("search only uses public names, never account details, stored keys or viewer filters", () => {
  globalThis.session = account;
  updateSettings({ mdblistKey: "hidden-key-alpha", tmdbKey: "hidden-key-beta", hideWords: "private-marker" });
  renderSettings(host);
  for (const hidden of ["HiddenAccount", "private-user", "PrivateViewer", "hidden-key-alpha", "hidden-key-beta", "private-marker"]) {
    apply(hidden);
    assert.deepEqual(visible(), []);
  }
  apply("sync now");
  assert.deepEqual(visible(), ["Account"]);
  ++globalThis.revision;
  renderSettings(host);
  assert.equal(search().value, "");
});

test("saved source filters explain precedence, where they look and the active matching mode", () => {
  for (const patterns of [false, true]) {
    updateSettings({ keywordsAreRegex: patterns });
    renderSettings(host);
    const hide = row("#hide-words").textContent, need = row("#require-words").textContent;
    assert.match(hide, /Hide match removes a source, even if it matches Require/);
    assert.match(need, /source name, title, description and filename/);
    if (patterns) {
      assert.match(hide, /one pattern/i);
      assert.match(need, /invalid pattern is ignored/i);
      assert.doesNotMatch(hide + need, /commas|any one required term/i);
    } else {
      assert.match(hide, /Separate terms with commas/);
      assert.match(need, /Any one required term is enough/);
    }
  }
});

test("scope labels follow real profile and shared settings across a switch and local deletion", async () => {
  assert.match(get(".settings-identity")?.textContent ?? "", /PrivateViewer/);
  assert.match(get(".settings-page").textContent, /profiles.*this browser/i);
  assert.equal(scope("#audio-lang"), "This profile");
  assert.equal(scope('[data-action="badge-style"]'), "This profile");
  assert.equal(scope('[data-action="toggle-player-clock"]'), "This browser");
  assert.equal(scope('[data-action="source-move"]'), "This browser");
  assert.equal(scope('[data-action="forget-usenet-releases"]'), "This profile on this browser");
  const owner = profiles.activeProfileId();
  updateSettings({ audioLang: "fr", showClock: true });
  apply("profiles");
  action("add-profile").click();
  assert.match(get(".settings-identity").textContent, /New profile/);
  assert.equal(search().value, "");
  const other = profiles.activeProfileId();
  apply("delete this profile");
  assert.deepEqual(visible(), ["Profiles"]);
  apply("");
  const language = get("#audio-lang");
  language.value = "de";
  language.dispatchEvent(new FakeEvent("change"));
  action("toggle-player-clock").click();
  get(`[data-id="${owner}"]`).click();
  assert.equal(getSettings().audioLang, "fr");
  assert.equal(getSettings().showClock, false);
  get(`[data-id="${other}"]`).click();
  assert.equal(getSettings().audioLang, "de");
  const fresh = await import("./profiles.ts?settings-scope-reload");
  assert.equal(fresh.activeProfile().look.audioLang, "de");
  action("delete-profile").click();
  assert.equal(profiles.activeProfileId(), owner);
  assert.match(get(".settings-identity").textContent, /PrivateViewer/);
  assert.equal(action("delete-profile"), null);
});

test("account and browser labels distinguish mixed presets, language scope and account-only switches", () => {
  globalThis.session = account;
  renderSettings(host);
  for (const id of ["set-sub-color", "set-sub-font", "set-sub-size", "sub-size", "set-sub-edge", "source-move", "set-safety", "toggle-instant"]) {
    assert.equal(scope(`[data-action="${id}"]`), "Account", id);
  }
  for (const id of ["set-sub-brightness", "set-minq", "toggle-direct", "toggle-autoplay", "set-perf", "set-source-sort"]) {
    assert.equal(scope(`[data-action="${id}"]`), "This browser", id);
  }
  assert.equal(scope("#tmdb-key"), "Account");
  assert.equal(scope('[data-action="account-sync"]'), "Account and this browser");
  const scopeId = action("set-sub-size").getAttribute("aria-describedby");
  assert.equal(document.getElementById(scopeId)?.textContent, "Account");
  assert.equal(scope("#hide-words"), "Account");
  assert.equal(scope("#prefer-words"), "This browser");
  assert.equal(scope('[data-action="set-preset"]'), "Account and this browser");
  assert.equal(scope("#subtitle-lang"), "This profile");
  assert.equal(scope("#trailer-lang"), "This browser");
  apply("patterns");
  search().dispatchEvent(keydown("Enter"));
  assert.ok(action("toggle-keyword-patterns").disabled);
  assert.equal(document.activeElement, row('[data-action="toggle-keyword-patterns"]'));
});

test("synced profiles explain management without enabling protected or unavailable actions", () => {
  globalThis.session = account;
  profiles.setNativeProfiles("fixture", [
    { id: "open", name: "Active", look: {}, binding: "one", restricted: false },
    { id: "locked", name: "PrivateChild", look: {}, binding: "two", restricted: true, kids: true },
  ]);
  renderSettings(host);
  const section = get(".profile-row").closest(".settings-section");
  assert.match(section.textContent, /VortX app/);
  assert.match(section.textContent, /add.*rename.*remove/i);
  assert.match(section.textContent, /PIN.*Kids.*pending/i);
  assert.ok(get('[data-id="locked"]').disabled);
  assert.equal(action("add-profile"), null);
  assert.equal(action("delete-profile"), null);
  assert.equal(get("#profile-name"), null);
  for (const id of ["toggle-direct", "toggle-autoplay", "set-perf"]) {
    assert.equal(scope(`[data-action="${id}"]`), "Account");
  }
  apply("PrivateChild");
  assert.deepEqual(visible(), []);
  apply("PIN");
  search().dispatchEvent(keydown("Enter"));
  assert.equal(document.activeElement.closest(".settings-section"), section);
  assert.equal(profiles.activeProfileId(), "open");
  assert.ok(get('[data-id="locked"]').disabled);
});

test("the locked roster never claims a selected viewer or keeps a prior search", () => {
  globalThis.session = account;
  profiles.setNativeProfiles("fixture", [
    { id: "open", name: "Viewer", look: {}, binding: "one", restricted: false },
  ]);
  renderSettings(host);
  apply("profiles");
  profiles.blockNativeProfiles("fixture");
  renderSettings(host);
  assert.match(get(".settings-identity").textContent, /profile unavailable/i);
  assert.equal(search().value, "");
  assert.ok(get('[data-id="open"]').disabled);
  assert.equal(action("add-profile"), null);
});

test("the nested badge colour controls identify their owner and can be found by the reset label", () => {
  get('[data-style="tinted"]').click();
  apply(action("badge-reset").textContent);
  assert.deepEqual(visible(), ["Appearance"]);
  for (const field of [get('[data-colour="audio"]'), action("badge-reset")]) {
    assert.equal(document.getElementById(field.getAttribute("aria-describedby"))?.textContent, "This profile");
  }
  get('[data-style="plain"]').focus();
  get('[data-style="plain"]').click();
  assert.equal(get(".sb-options"), null);
  assert.ok(document.activeElement === search(), "focus returns to search when a choice removes the last match");
});

test("TV OK reaches the exact matching row and the return control survives an edit", async () => {
  globalThis.location = { search: "?tv=1" };
  globalThis.MutationObserver = class { observe() {} };
  globalThis.requestAnimationFrame = () => 0;
  const { initTvPlatform } = await import("./tvnav.ts");
  initTvPlatform();
  assert.ok(document.documentElement.classList.contains("tv"));
  const order = [...getSettings().sourceOrder];
  apply("source order");
  search().dispatchEvent(keydown("Enter"));
  const move = row('[data-action="source-move"]');
  assert.equal(document.activeElement, move);
  move.dispatchEvent(keydown("Enter", { repeat: true }));
  assert.deepEqual(getSettings().sourceOrder, order);
  const down = move.querySelector('[data-dir="1"]');
  down.focus();
  down.dispatchEvent(keydown("Enter"));
  assert.equal(getSettings().sourceOrder[1], order[0]);
  const back = get("[data-settings-return]");
  assert.equal(back.hidden, false);
  back.focus();
  back.dispatchEvent(keydown("Enter"));
  assert.equal(document.activeElement, search());
  assert.equal(search().value, "source order");
});
