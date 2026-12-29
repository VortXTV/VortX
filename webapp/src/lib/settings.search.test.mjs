import test, { beforeEach } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

// Use the real settings, profile switch, storage and rendered controls. No account or device calls.
const stubs = {
  "../lib/account": `export const currentSession=()=>globalThis.session, accountSyncStatus=()=>globalThis.syncStatus ?? {},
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
globalThis.sessionStorage = { getItem: () => null };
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

test("Remember filters follows this viewer on the browser and TV, leaving Compact rows off", async t => {
  const { viewerLocal } = await import("./viewerLocal.ts");
  const original = profiles.activeProfileId();
  const key = viewerLocal("source-filters").key;
  const second = profiles.addProfile("Guest", profiles.PROFILE_AVATARS[1]);
  t.after(() => { profiles.setActiveProfile(original); profiles.deleteProfile(second.id); values.delete(key); });
  for (const platform of ["browser", "webOS", "Tizen"]) {
    document.documentElement.classList.toggle("tv", platform !== "browser");
    profiles.setActiveProfile(original);
    values.delete(key);
    renderSettings(host);
    const toggle = () => action("toggle-remember-filters");
    assert.equal(toggle()?.getAttribute("aria-checked"), "true");
    assert.equal(scope('[data-action="toggle-remember-filters"]'), "This profile on this browser");
    assert.equal(action("toggle-compact-rows")?.getAttribute("aria-checked"), "false");
    assert.equal(action("toggle-source-explanations")?.getAttribute("aria-checked"), "false");
    apply("remember filters");
    assert.ok(visible().includes("Streams"));
    toggle().click();
    assert.equal(toggle().getAttribute("aria-checked"), "false");
    assert.match(values.get(key), /"filters":false/);
    const stale = toggle();
    profiles.setActiveProfile(second.id);
    stale.click();
    renderSettings(host);
    assert.equal(toggle().getAttribute("aria-checked"), "true");
    profiles.setActiveProfile(original);
    renderSettings(host);
    assert.equal(toggle().getAttribute("aria-checked"), "false");
    toggle().click();
    assert.equal(toggle().getAttribute("aria-checked"), "true");
    apply("");
  }
});

test("night sound and volume limits stay with the selected viewer on browser, webOS and Tizen", async t => {
  const { viewerLocal } = await import("./viewerLocal.ts");
  const original = profiles.activeProfileId();
  const key = viewerLocal("night-sound").key;
  const second = profiles.addProfile("Guest", profiles.PROFILE_AVATARS[1]);
  t.after(() => { profiles.setActiveProfile(original); profiles.deleteProfile(second.id); values.delete(key); });
  profiles.setActiveProfile(original);
  for (const platform of ["browser", "webOS", "Tizen"]) {
    document.documentElement.classList.toggle("tv", platform !== "browser");
    values.delete(key);
    renderSettings(host);
    const night = action("toggle-night-sound");
    assert.equal(night?.getAttribute("aria-checked"), "false");
    assert.equal(scope('[data-action="toggle-night-sound"]'), "This profile on this browser");
    assert.equal(get('[data-action="sound-codec"]'), null);
    night.click();
    const pick = (name, value) => {
      if (platform !== "browser") {
        const minus = get('[data-action="' + name + '"][data-dir="-1"]');
        const plus = get('[data-action="' + name + '"][data-dir="1"]');
        assert.ok(minus && plus, "TV uses real remote buttons for each field");
        const field = get('[data-sound-value="' + name + '"]');
        const before = parseInt(field.textContent, 10);
        const button = value < before ? minus : plus;
        button.focus();
        const times = Math.abs(value - before) / (name === "sound-ceiling" ? 5 : 1);
        for (let i = 0; i < times; i++) button.click();
        assert.equal(document.activeElement, button);
        assert.equal(parseInt(field.textContent, 10), value);
        return;
      }
      const select = get('[data-select="' + name + '"]');
      select.value = String(value);
      select.dispatchEvent(new FakeEvent("change", { bubbles: true }));
    };
    pick("sound-start", 23);
    pick("sound-start-minute", 47);
    pick("sound-end", 23);
    pick("sound-end-minute", 47);
    assert.match(get("[data-sound-status]").textContent, /different|same/i);
    pick("sound-end", 6);
    pick("sound-ceiling", 40);
    const expected = { enabled: true, start: 1427, end: 407, ceiling: 40, codecs: 0 };
    assert.deepEqual(JSON.parse(values.get(key)), expected);
    apply("night sound");
    assert.ok(visible().includes("Audio & Subtitles"));
    const stale = action("toggle-night-sound");
    profiles.setActiveProfile(second.id);
    stale.click();
    assert.deepEqual(JSON.parse(values.get(key)), expected);
    renderSettings(host);
    assert.equal(action("toggle-night-sound")?.getAttribute("aria-checked"), "false");
    profiles.setActiveProfile(original);
    renderSettings(host);
    assert.equal(action("toggle-night-sound")?.getAttribute("aria-checked"), "true");
    assert.ok(!JSON.stringify(getSettings()).includes("night-sound"));
  }
});

test("online skip suggestions are a local opt-in independent of the chapter countdown", () => {
  const key = "toggle-online-skip";
  const before = getSettings().autoSkipDelaySeconds;
  assert.equal(action(key)?.getAttribute("aria-checked"), "false");
  assert.equal(scope('[data-action="toggle-online-skip"]'), "This browser");
  action(key).click();
  assert.equal(JSON.parse(values.get("vortx.web.settings.v1")).onlineSkipSuggestions, true);
  assert.equal(getSettings().autoSkipDelaySeconds, before);
  action(key).click();
  assert.equal(getSettings().onlineSkipSuggestions, false);
});

for (const [query, expected] of [
  ["closed captions", "Audio & Subtitles"], ["SUBTÍTULOS", "Audio & Subtitles"], ["subtitles size", "Subtitle Style"],
  ["source order", "Streams"], ["source priority", "Streams"], ["backups", "Backup & Restore"],
  ["restore", "Backup & Restore"], ["automatic subtitle timing", "Audio & Subtitles"], ["gamepad", "Game controller"],
  ["stats", "Watch history"], ["history calendar", "Watch history"],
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

test("Skip Intro prompt offers a signed one-second stepper, live preview and reset even with auto-skip off", async () => {
  const { viewerLocal } = await import("./viewerLocal.ts");
  const key = viewerLocal("auto-skip-kinds").key;
  const before = localStorage.getItem(key);
  const button = dir => get('[data-action="set-intro-prompt"][data-dir="' + dir + '"]');
  const value = () => get("#intro-prompt-value").textContent;
  const preview = () => get("#intro-prompt-preview");
  get('[data-action="set-auto-skip"][data-delay="0"]').click();
  const settings = JSON.stringify(getSettings());
  assert.ok(button(-1));
  assert.equal(scope('[data-action="set-intro-prompt"]'), "This profile on this browser");
  assert.equal(value(), "0s");
  assert.match(preview().textContent, /0:30/);
  assert.equal(preview().getAttribute("role"), "status");
  apply("intro delay");
  assert.deepEqual(visible(), ["Playback"]);
  button(-1).focus();
  button(-1).click();
  assert.equal(document.activeElement, button(-1));
  assert.equal(value(), "−1s");
  assert.match(preview().textContent, /0:29/);
  for (let i = 0; i < 11; i++) button(-1).click();
  assert.equal(value(), "−10s");
  button(0).click();
  for (let i = 0; i < 11; i++) button(1).click();
  assert.equal(value(), "+10s");
  assert.match(preview().textContent, /0:40/);
  assert.equal(JSON.stringify(getSettings()), settings);
  renderSettings(host);
  assert.equal(value(), "+10s");
  get('[data-action="set-auto-skip"][data-delay="5"]').click();
  action("toggle-auto-intros").click();
  assert.equal(value(), "+10s");
  button(0).click();
  assert.equal(value(), "0s");
  assert.equal(action("toggle-auto-intros").getAttribute("aria-checked"), "false");
  action("toggle-auto-intros").click();
  assert.equal(localStorage.getItem(key), before);
});

test("Skip Intro prompt rejects stale controls and storage failures and never follows another profile", async () => {
  const { viewerLocal } = await import("./viewerLocal.ts");
  const key = viewerLocal("auto-skip-kinds").key;
  const first = profiles.activeProfileId();
  const earlier = () => get('[data-action="set-intro-prompt"][data-dir="-1"]');
  assert.ok(earlier());
  earlier().click();
  const stale = earlier();
  const second = profiles.addProfile("Intro timing", "moon").id;
  profiles.setActiveProfile(first);
  handleSettingsClick(stale);
  assert.equal(JSON.parse(localStorage.getItem(key)).introPromptSeconds, -1);
  profiles.setActiveProfile(second);
  renderSettings(host);
  assert.equal(get("#intro-prompt-value").textContent, "0s");
  const secondKey = viewerLocal("auto-skip-kinds").key;
  const write = localStorage.setItem;
  try {
    localStorage.setItem = () => { throw Error("Quota"); };
    earlier().click();
    assert.match(row('[data-action="set-intro-prompt"]').textContent, /could not save/i);
    assert.equal(localStorage.getItem(secondKey), null);
  } finally { localStorage.setItem = write; }
  renderSettings(host);
  values.set(secondKey, JSON.stringify({ introPromptSeconds: 3 }));
  earlier().click();
  assert.equal(JSON.parse(localStorage.getItem(secondKey)).introPromptSeconds, 3);
  profiles.setActiveProfile(first);
  profiles.deleteProfile(second);
  assert.equal(localStorage.getItem(secondKey), null);
  renderSettings(host);
  assert.equal(get("#intro-prompt-value").textContent, "−1s");
  get('[data-action="set-intro-prompt"][data-dir="0"]').click();
});

test("unreadable timing defaults to zero and an explicit reset can repair a damaged local record", async () => {
  const { viewerLocal } = await import("./viewerLocal.ts");
  const key = viewerLocal("auto-skip-kinds").key;
  try {
    for (const [raw, expected] of [["-2", "0s"], [null, "0s"], [1.5, "0s"], [-999, "−10s"], [999, "+10s"]]) {
      values.set(key, JSON.stringify({ introPromptSeconds: raw, recap: false }));
      renderSettings(host);
      assert.equal(get("#intro-prompt-value").textContent, expected);
      assert.equal(action("toggle-auto-recaps").getAttribute("aria-checked"), "false");
    }
    values.set(key, "{broken");
    renderSettings(host);
    assert.equal(get("#intro-prompt-value")?.textContent, "0s");
    assert.equal(values.get(key), "{broken");
    get('[data-action="set-intro-prompt"][data-dir="0"]').click();
    assert.equal(localStorage.getItem(key), null);
    profiles.setNativeProfiles("fixture", [{ id: "child", name: "Child", look: {}, binding: "child", kids: true }]);
    renderSettings(host);
    assert.equal(action("set-intro-prompt"), null);
  } finally { profiles.setNativeProfiles("", null); values.delete(key); }
});

test("whole episode settings are separate from timed skip and private to this browser profile", () => {
  const owner = profiles.activeProfileId();
  const before = JSON.stringify(getSettings());
  const second = profiles.addProfile("Other viewer", "moon").id;
  try {
    renderSettings(host);
    const key = "skip-recaps", button = () => action(key);
    assert.equal(button()?.getAttribute("aria-pressed"), "false");
    assert.equal(scope('[data-action="hide-fillers"]'), "This profile on this browser");
    apply("skip filler");
    assert.deepEqual(visible(), ["Episode choices"]);
    action("hide-fillers").click();
    button().focus(); button().click();
    assert.equal(document.activeElement, button());
    assert.equal(button().getAttribute("aria-pressed"), "true");
    assert.equal(action("skip-fillers").getAttribute("aria-pressed"), "false");
    assert.equal(action("hide-recaps").getAttribute("aria-pressed"), "false");
    assert.equal(JSON.stringify(getSettings()), before);
    const keyInStore = [...values.keys()].find(key => key.startsWith("vortx.web.episode-choices."));
    const raw = values.get(keyInStore);
    assert.ok(raw);
    const stale = button();
    profiles.setActiveProfile(owner); renderSettings(host);
    assert.equal(button().getAttribute("aria-pressed"), "false");
    profiles.setActiveProfile(second);
    handleSettingsClick(stale); renderSettings(host);
    assert.equal(button().getAttribute("aria-pressed"), "true");
    const held = keydown("Enter", { repeat: true });
    button().dispatchEvent(held);
    assert.equal(held.defaultPrevented, true);
    action("reset-episode-choices").click();
    assert.equal(values.get(keyInStore), raw);
    action("cancel-episode-reset").dispatchEvent(keydown("Escape"));
    assert.equal(document.activeElement, action("reset-episode-choices"));
    action("reset-episode-choices").click();
    action("confirm-episode-reset").click();
    assert.equal(values.has(keyInStore), false);
    assert.equal(button().getAttribute("aria-pressed"), "false");
    action("hide-recaps").click();
    profiles.setActiveProfile(owner);
    profiles.deleteProfile(second);
    assert.equal(values.has(keyInStore), false);
  } finally {
    profiles.setActiveProfile(owner);
    if (profiles.profiles().some(p => p.id === second)) profiles.deleteProfile(second);
  }
});

test("whole episode controls reject stale storage, denied writes, locked and kids profiles", () => {
  const { setItem } = localStorage;
  const owner = profiles.activeProfile();
  try {
    localStorage.setItem = (key, value) => {
      if (key.startsWith("vortx.web.episode-choices.")) throw Error("quota");
      setItem(key, value);
    };
    action("hide-recaps").click();
    assert.match(get("[data-episode-notice]").textContent, /could not save/i);
    assert.equal(action("hide-recaps").getAttribute("aria-pressed"), "false");
    localStorage.setItem = setItem;
    const stale = action("hide-recaps");
    profiles.addProfile("temporary", "moon");
    const extra = profiles.activeProfileId();
    profiles.setActiveProfile(owner.id);
    handleSettingsClick(stale);
    profiles.deleteProfile(extra);
    assert.ok(![...values.keys()].some(key => key.startsWith("vortx.web.episode-choices.")));
    for (const flag of ["kids", "restricted"]) {
      profiles.activeProfile()[flag] = true;
      renderSettings(host);
      assert.equal(action("hide-recaps"), null);
      delete profiles.activeProfile()[flag];
    }
  } finally {
    localStorage.setItem = setItem;
    delete profiles.activeProfile().kids;
    delete profiles.activeProfile().restricted;
  }
});

test("manual intros and recaps are independent local profile choices and respect Off", async () => {
  const { viewerLocal } = await import("./viewerLocal.ts");
  const intro = () => action("toggle-auto-intros");
  const recap = () => action("toggle-auto-recaps");
  const first = profiles.activeProfileId();
  const before = JSON.stringify(getSettings());
  assert.equal(intro().getAttribute("aria-checked"), "true");
  intro().click();
  assert.equal(intro().getAttribute("aria-checked"), "false");
  const firstKey = viewerLocal("auto-skip-kinds").key;
  const firstChoice = localStorage.getItem(firstKey);
  assert.ok(firstChoice);
  assert.equal(recap().getAttribute("aria-checked"), "true");
  assert.equal(JSON.stringify(getSettings()), before);
  const stale = recap();
  const second = profiles.addProfile("Manual recap viewer", "moon").id;
  profiles.setActiveProfile(first);
  handleSettingsClick(stale);
  renderSettings(host);
  assert.equal(recap().getAttribute("aria-checked"), "true");
  profiles.setActiveProfile(second);
  renderSettings(host);
  assert.equal(intro().getAttribute("aria-checked"), "true");
  recap().click();
  assert.equal(recap().getAttribute("aria-checked"), "false");
  const secondKey = viewerLocal("auto-skip-kinds").key;
  assert.notEqual(secondKey, firstKey);
  assert.ok(localStorage.getItem(secondKey));
  profiles.setActiveProfile(first);
  renderSettings(host);
  assert.equal(intro().getAttribute("aria-checked"), "false");
  assert.equal(recap().getAttribute("aria-checked"), "true");
  host.querySelector('[data-action="set-auto-skip"][data-delay="0"]').click();
  assert.ok(!intro() && !recap());
  host.querySelector('[data-action="set-auto-skip"][data-delay="5"]').click();
  assert.equal(intro().getAttribute("aria-checked"), "false");
  profiles.deleteProfile(second);
  assert.equal(localStorage.getItem(secondKey), null);
  assert.equal(localStorage.getItem(firstKey), firstChoice);
  intro().click();
});

test("Up next switches save independently for this viewer, retain keyboard focus and retire with the profile", async () => {
  const button = field => get('[data-action="up-next"][data-category="' + field + '"]');
  const enabled = field => button(field)?.getAttribute("aria-checked");
  const owner = profiles.activeProfileId();
  const original = JSON.stringify(getSettings());
  const fields = ["autoplay", "title", "description", "artwork", "countdown", "compact"];
  const secondary = profiles.addProfile("Other episode viewer", "moon").id;
  try {
    renderSettings(host);
    apply("up next");
    assert.deepEqual(visible(), ["Playback"]);
    assert.equal(scope('[data-action="up-next"]'), "This profile on this browser");
    for (const field of fields) {
      assert.equal(enabled(field), String(field !== "compact"), field);
      button(field).focus();
      button(field).click();
      assert.equal(enabled(field), String(field === "compact"), field);
      assert.equal(document.activeElement, button(field));
    }
    const stale = button("title");
    const key = (await import("./viewerLocal.ts")).viewerLocal("up-next").key;
    assert.doesNotMatch(key + values.get(key), /Other episode viewer|PrivateViewer/);
    assert.equal(JSON.stringify(getSettings()), original);
    profiles.setActiveProfile(owner);
    renderSettings(host);
    handleSettingsClick(stale);
    assert.equal(enabled("title"), "true");
    assert.equal(enabled("autoplay"), "true");
    profiles.deleteProfile(secondary);
    assert.equal(values.has(key), false);
  } finally {
    profiles.setActiveProfile(owner);
    if (profiles.profiles().some(p => p.id === secondary)) profiles.deleteProfile(secondary);
    apply("");
  }
});

test("after credits suggestions default on and a stale switch cannot change another viewer", async () => {
  const button = () => action("toggle-post-play");
  const owner = profiles.activeProfileId();
  const before = JSON.stringify(getSettings());
  assert.equal(button()?.getAttribute("aria-checked"), "true");
  button().click();
  assert.equal(button().getAttribute("aria-checked"), "false");
  assert.equal(scope('[data-action="toggle-post-play"]'), "This profile on this browser");
  apply("after credits");
  assert.deepEqual(visible(), ["Playback"]);
  button().focus();
  button().click();
  assert.equal(button().getAttribute("aria-checked"), "true");
  assert.equal(document.activeElement, button());
  assert.equal(JSON.stringify(getSettings()), before);
  const { postPlaySetting } = await import("./postPlay.ts");
  const consent = postPlaySetting(owner);
  assert.equal(consent.permitted(), true);
  const stale = button();
  const second = profiles.addProfile("Other credits viewer", "moon").id;
  try {
    renderSettings(host);
    assert.equal(button().getAttribute("aria-checked"), "true");
    handleSettingsClick(stale);
    assert.equal(button().getAttribute("aria-checked"), "true");
    button().click();
    assert.equal(button().getAttribute("aria-checked"), "false");
    const otherKey = (await import("./viewerLocal.ts")).viewerLocal("post-play").key;
    profiles.setActiveProfile(owner);
    profiles.deleteProfile(second);
    assert.equal(localStorage.getItem(otherKey), null);
    renderSettings(host);
    assert.equal(button().getAttribute("aria-checked"), "true");
    assert.equal(consent.permitted(), false, "a round trip retires an earlier play");
    button().click();
    assert.equal(button().getAttribute("aria-checked"), "false");
  } finally {
    profiles.setActiveProfile(owner);
    apply("");
  }
});

test("failed-source retry starts on, stays local to this profile and retires old settings controls", async () => {
  const button = () => action("toggle-bad-source-auto-retry");
  assert.ok(button());
  const { badSourceAutoRetrySetting } = await import("./badSourceAutoRetry.ts");
  const owner = profiles.activeProfileId();
  const before = JSON.stringify(getSettings());
  const playing = badSourceAutoRetrySetting(owner);
  assert.equal(playing.permitsRetry(), true);
  assert.equal(button().getAttribute("role"), "switch");
  assert.equal(button().getAttribute("aria-checked"), "true");
  assert.equal(scope('[data-action="toggle-bad-source-auto-retry"]'), "This profile on this browser");
  apply("automatic retry");
  assert.deepEqual(visible(), ["Playback"]);
  button().focus();
  button().click();
  assert.equal(document.activeElement, button());
  assert.equal(button().getAttribute("aria-checked"), "false");
  assert.equal(playing.permitsRetry(), false, "a mounted player sees the change");
  assert.equal(JSON.stringify(getSettings()), before, "this setting stays out of the synced preferences");
  apply("");
  const stale = button();
  const second = profiles.addProfile("Second retry viewer", "moon").id;
  profiles.setActiveProfile(owner);
  handleSettingsClick(stale);
  renderSettings(host);
  assert.equal(button().getAttribute("aria-checked"), "false", "the original control expired on the switch");
  profiles.setActiveProfile(second);
  renderSettings(host);
  assert.equal(button().getAttribute("aria-checked"), "true");
  assert.equal(badSourceAutoRetrySetting(owner), null);
  profiles.setActiveProfile(owner);
  renderSettings(host);
  button().click();
  assert.equal(badSourceAutoRetrySetting(owner).permitsRetry(), true);
  assert.equal(playing.permitsRetry(), false, "returning cannot revive an old player");
  profiles.deleteProfile(second);
});

test("retry controls report failed writes and stay unavailable for unreadable or locked profiles", () => {
  const button = () => action("toggle-bad-source-auto-retry");
  const { getItem, setItem } = localStorage;
  const retryKey = key => key.startsWith("vortx.web.bad-source-auto-retry.");
  try {
    localStorage.setItem = (key, value) => { if (retryKey(key)) throw Error("storage full"); setItem(key, value); };
    button().click();
    assert.equal(button().getAttribute("aria-checked"), "true");
    assert.match(button().closest(".settings-row").textContent, /could not save/i);
    localStorage.getItem = key => { if (retryKey(key)) throw Error("storage blocked"); return getItem(key); };
    renderSettings(host);
    assert.ok(button().disabled);
  } finally {
    Object.assign(localStorage, { getItem, setItem });
  }
  profiles.blockNativeProfiles("fixture");
  renderSettings(host);
  assert.ok(button().disabled);
});

test("focus lookup is a searchable opt-in for this viewer and device only", async () => {
  const { sourcePreferences } = await import("./sourcePreferences.ts");
  const owner = profiles.activeProfileId();
  const button = () => action("toggle-focus-lookup");
  assert.equal(button()?.getAttribute("aria-checked"), "false");
  assert.equal(button().getAttribute("aria-label"), "Look up sources on focus");
  assert.match(button().closest(".settings-row").textContent, /installed.*add-on.*movie.*open/i);
  assert.equal(scope('[data-action="toggle-focus-lookup"]'), "This profile on this browser");
  apply("prefetch");
  assert.deepEqual(visible(), ["Streams"]);
  document.documentElement.classList.add("tv");
  button().focus();
  button().click();
  assert.equal(document.activeElement, button());
  assert.equal(button().getAttribute("aria-checked"), "true");
  assert.ok(sourcePreferences().lookUpOnFocus);
  assert.equal(getSettings().lookUpOnFocus, undefined);
  const old = button();
  const guest = profiles.addProfile("Other", "moon").id;
  handleSettingsClick(old);
  renderSettings(host);
  assert.equal(button().getAttribute("aria-checked"), "false");
  profiles.setActiveProfile(owner);
  renderSettings(host);
  assert.equal(button().getAttribute("aria-checked"), "true");
  button().click();
  assert.equal(button().getAttribute("aria-checked"), "false");
  profiles.deleteProfile(guest);
  profiles.blockNativeProfiles("fixture");
  renderSettings(host);
  assert.ok(button().disabled);
});

test("uncertain or stale profile selection cannot reveal or edit the owner’s source checks", async () => {
  const { sourcePreferences, sourcePreferenceEditor } = await import("./sourcePreferences.ts");
  const owner = profiles.activeProfileId();
  const guard = () => action("toggle-auto-quality");
  guard().click();
  assert.equal(sourcePreferences().guardAutoQuality, true);
  const overlay = profiles.addProfile("Other", "moon").id;
  renderSettings(host);
  assert.equal(sourcePreferences().guardAutoQuality, false);
  assert.equal(guard().disabled, false);
  const stale = guard();
  const getItem = localStorage.getItem;
  const active = "vortx.web.activeProfile.v1";
  const before = Array.from(values).filter(([k]) => k.startsWith("vortx.source-checks."));
  try {
    let reads = 0;
    localStorage.getItem = key => {
      if (key === active && ++reads > 1) throw Error("active key read twice");
      return getItem(key);
    };
    assert.equal(sourcePreferences().guardAutoQuality, false);
    assert.equal(reads, 1, "a single successful profile selection must prove the entire key");
    localStorage.getItem = key => {
      if (key === active) throw Error("active key unavailable");
      return getItem(key);
    };
    assert.equal(sourcePreferences().guardAutoQuality, false, "unavailable does not inherit owner");
    assert.equal(sourcePreferenceEditor(), null);
    handleSettingsClick(stale);
    renderSettings(host);
    assert.equal(guard().disabled, true);
    guard().click();
    assert.deepEqual(Array.from(values).filter(([k]) => k.startsWith("vortx.source-checks.")), before);
  } finally {
    localStorage.getItem = getItem;
  }
  values.set(active, "deleted-profile");
  assert.equal(sourcePreferenceEditor(), null);
  values.set(active, overlay);
  const rosterKey = "vortx.web.profiles.v1";
  const oldRoster = values.get(rosterKey);
  try {
    const roster = JSON.parse(oldRoster);
    roster.find(p => p.id === overlay).kids = true;
    values.set(rosterKey, JSON.stringify(roster));
    assert.equal(sourcePreferenceEditor(), null, "cached profile cannot override current restrictions");
  } finally {
    values.set(rosterKey, oldRoster);
    profiles.setActiveProfile(owner);
    profiles.deleteProfile(overlay);
    renderSettings(host);
    guard().click();
  }
});

const arrange = () => get("[data-section-editor-toggle]");
const editor = () => get("#settings-order-editor");
const sectionOp = (op, id) => get('[data-section-op="' + op + '"]' + (id ? '[data-section-id="' + id + '"]' : ""));
const sectionKey = async () => (await import("./viewerLocal.ts")).viewerLocal("settings-order").key;

test("arranging Settings moves the original sections, keeps drafts and search order, and resets only this layout", async t => {
  const key = await sectionKey();
  t.after(() => values.delete(key));
  const initial = visible(), prefs = JSON.stringify(getSettings());
  const draft = get("#prefer-words"), secret = get("#tmdb-key");
  draft.value = "unsaved words";
  secret.value = "private token";
  assert.ok(arrange(), "a section editor is reachable above all sections");
  assert.equal(arrange().closest(".settings-section"), null);
  arrange().click();
  assert.equal(arrange().getAttribute("aria-expanded"), "true");
  assert.equal(document.activeElement, sectionOp("done"));
  assert.match(editor().textContent, /this profile.*this device/i);
  for (const id of ["profiles", "account", "backup"]) assert.equal(sectionOp("hide", id), null);
  sectionOp("pin", "subtitle-style").click();
  assert.equal(document.activeElement, sectionOp("unpin", "subtitle-style"));
  sectionOp("pin", "playback").click();
  sectionOp("up", "playback").click();
  assert.deepEqual(visible().slice(0, 3), ["Playback", "Subtitle Style", "Profiles"]);
  assert.ok(sectionOp("up", "playback").disabled);
  assert.ok(!document.activeElement.disabled && document.activeElement.dataset.sectionId === "playback");
  sectionOp("down", "playback").click();
  sectionOp("unpin", "playback").click();
  sectionOp("up", "playback").click();
  assert.ok(visible().indexOf("Playback") < visible().indexOf("Metadata"));
  sectionOp("hide", "audio").click();
  assert.equal(document.activeElement, sectionOp("show", "audio"));
  assert.ok(!visible().includes("Audio & Subtitles"));
  assert.equal(get("#prefer-words"), draft);
  assert.equal(get("#tmdb-key"), secret);
  assert.deepEqual([draft.value, secret.value], ["unsaved words", "private token"]);
  assert.doesNotMatch(values.get(key), /PrivateViewer|unsaved words|private token/);
  document.activeElement.dispatchEvent(keydown("Escape"));
  assert.ok(editor().hidden);
  assert.equal(document.activeElement, arrange());
  const customized = visible();
  apply("subtitles");
  assert.ok(visible().indexOf("Audio & Subtitles") >= 0);
  assert.ok(visible().indexOf("Audio & Subtitles") < visible().indexOf("Subtitle Style"));
  get("[data-settings-go]").click();
  assert.equal(document.activeElement.closest(".settings-section").dataset.section, "audio");
  arrange().click();
  sectionOp("done").dispatchEvent(keydown("Escape"));
  assert.equal(search().value, "subtitles", "closing the editor preserves the active search");
  get("[data-settings-clear]").click();
  assert.deepEqual(visible(), customized);
  renderSettings(host);
  assert.deepEqual(visible(), customized, "reopen restores the custom layout");
  arrange().click();
  sectionOp("show", "audio").click();
  assert.ok(visible().includes("Audio & Subtitles"));
  sectionOp("hide", "audio").click();
  sectionOp("show-all").click();
  assert.deepEqual(visible().slice(0, 2), ["Subtitle Style", "Profiles"]);
  assert.ok(visible().includes("Audio & Subtitles"));
  sectionOp("reset").click();
  assert.deepEqual(visible(), initial);
  assert.equal(values.has(key), false);
  assert.equal(JSON.stringify(getSettings()), prefs);
  assert.equal(host.querySelectorAll(".settings-section").length, initial.length);
});

test("arranging Settings rejects invalid data and never hides recovery or enables locked controls", async t => {
  const key = await sectionKey();
  t.after(() => values.delete(key));
  const initial = visible();
  for (const raw of ["{", "null", " ".repeat(6000), '{"pinned":7,"order":"streams","hidden":"backup"}']) {
    values.set(key, raw);
    renderSettings(host);
    assert.deepEqual(visible(), initial);
    assert.equal(values.get(key), raw);
  }
  globalThis.session = account;
  values.set(key, JSON.stringify({ order: ["streams", "streams", "unsupported", null],
    pinned: ["playback", "playback", "<img>", "__proto__", 5],
    hidden: ["profiles", "account", "backup", "about", "about", "playback"] }));
  renderSettings(host);
  assert.deepEqual(visible().slice(0, 2), ["Playback", "Streams"]);
  assert.deepEqual(new Set(visible()), new Set(initial.filter(name => name !== "About")));
  assert.equal(visible().length, initial.length - 1);
  assert.ok(action("toggle-keyword-patterns").disabled);
  arrange().click();
  assert.equal(editor().querySelector("img"), null);
  assert.equal(sectionOp("show", "account"), null);
  assert.equal(sectionOp("show", "unsupported"), null);
  sectionOp("show", "about").click();
  assert.ok(action("toggle-keyword-patterns").disabled);
  assert.ok(visible().includes("About"));
  assert.doesNotMatch(values.get(key), /unsupported|__proto__|<img>|HiddenAccount/);
});

test("arranging Settings is isolated across profiles, retires stale controls and never exposes gated sections", async t => {
  const first = profiles.activeProfileId(), key = await sectionKey();
  t.after(() => { profiles.setNativeProfiles("", null); values.delete(key); });
  arrange().click();
  sectionOp("hide", "streams").click();
  const stale = sectionOp("show", "streams"), before = values.get(key);
  const second = profiles.addProfile("Second viewer", "moon").id;
  profiles.setActiveProfile(first);
  stale.click();
  assert.equal(values.get(key), before);
  profiles.setActiveProfile(second);
  renderSettings(host);
  const secondKey = await sectionKey();
  assert.notEqual(secondKey, key);
  assert.ok(visible().includes("Streams"));
  arrange().click();
  sectionOp("pin", "about").click();
  assert.equal(visible()[0], "About");
  assert.ok(values.get(secondKey));
  profiles.setActiveProfile(first);
  profiles.deleteProfile(second);
  assert.equal(values.has(secondKey), false);
  renderSettings(host);
  assert.ok(!visible().includes("Streams"));
  arrange().click();
  const reset = sectionOp("reset");
  for (const flags of [{ kids: true }, { restricted: true }]) {
    profiles.setNativeProfiles("fixture", [{ id: "limited", name: "Viewer", look: {}, binding: "two", ...flags }]);
    reset.click();
    renderSettings(host);
    assert.equal(values.get(key), before);
    assert.ok(arrange().disabled);
    arrange().click();
    assert.ok(editor().hidden);
    assert.ok(visible().includes("Streams"));
    for (const name of ["Notifications", "Watch history"]) {
      apply(name);
      assert.deepEqual(visible(), []);
    }
    apply("");
  }
});

test("arranging Settings rejects failed saves and conflicting edits from another tab", async t => {
  const key = await sectionKey(), initial = visible();
  t.after(() => values.delete(key));
  arrange().click();
  const set = localStorage.setItem;
  try {
    localStorage.setItem = () => { throw Error("full"); };
    sectionOp("pin", "about").click();
    assert.match(get("[data-section-status]").textContent, /could not save/i);
    assert.deepEqual(visible(), initial);
  } finally { localStorage.setItem = set; }
  const remote = JSON.stringify({ order: [], hidden: ["streams"], pinned: [] });
  values.set(key, remote);
  sectionOp("pin", "about").click();
  assert.equal(values.get(key), remote);
  assert.match(get("[data-section-status]").textContent, /changed/i);
  assert.ok(!visible().includes("Streams"));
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

test("account management goes to the profile list without sending a viewer or a playback route", () => {
  const link = () => get(".profile-row").closest(".settings-section").querySelector("a");
  assert.equal(link(), null);
  globalThis.session = account;
  renderSettings(host);
  for (const native of [false, true]) {
    if (native) {
      profiles.setNativeProfiles("fixture", [
        { id: "open", name: "PrivateViewer", look: {}, binding: "one", restricted: false },
      ]);
      renderSettings(host);
    }
    const manage = link();
    assert.ok(manage, "signed-in adults can find the profile manager");
    assert.equal(manage.getAttribute("href"), "https://vortx.tv/dashboard#profiles-list");
    assert.equal(manage.getAttribute("rel"), "noopener noreferrer");
    assert.equal(manage.getAttribute("target"), "_blank");
    apply("manage account profiles");
    assert.deepEqual(visible(), ["Profiles"]);
    get("[data-settings-go]").click();
    assert.equal(document.activeElement, manage.closest(".settings-row"));
    assert.match(document.activeElement.textContent, /same account/i);
    assert.match(document.activeElement.textContent, /sign in.*scroll to Profiles/i);
  }
  for (const blocked of [{ kids: true, restricted: true }, { restricted: true }, { binding: "" }]) {
    profiles.setNativeProfiles("fixture", [
      { id: "open", name: "PrivateViewer", look: {}, binding: "one", restricted: false, ...blocked },
    ]);
    renderSettings(host);
    assert.equal(link(), null, "no management route from a protected or pending profile");
  }
  profiles.blockNativeProfiles("fixture");
  renderSettings(host);
  assert.equal(link(), null);
});

test("local profile changes name the affected viewer scope, including the secondary delete action", () => {
  const owner = profiles.activeProfileId();
  const local = "This profile on this browser";
  for (const session of [null, account]) {
    globalThis.session = session;
    renderSettings(host);
    assert.equal(scope("#profile-name"), local);
    assert.equal(scope('[data-action="set-avatar"]'), local);
    action("add-profile").click();
    for (const control of [get("#profile-name"), action("set-avatar"), action("delete-profile")]) {
      assert.equal(document.getElementById(control.getAttribute("aria-describedby"))?.textContent, local);
    }
    action("delete-profile").click();
    assert.equal(profiles.activeProfileId(), owner);
  }
});

test("local profile and avatar choices expose selection and retain keyboard focus", () => {
  const selected = () => host.querySelectorAll('[data-action="set-avatar"]').filter(a => a.getAttribute("aria-pressed") === "true");
  const initial = profiles.activeProfile().avatar;
  const choice = host.querySelectorAll('[data-action="set-avatar"]').find(a => a.dataset.avatar !== initial);
  assert.equal(action("switch-profile").getAttribute("aria-pressed"), "true");
  assert.equal(selected().length, 1);
  choice.focus();
  choice.click();
  assert.equal(selected().length, 1);
  assert.equal(selected()[0].dataset.avatar, choice.dataset.avatar);
  assert.equal(document.activeElement, selected()[0]);
  profiles.updateProfileMeta(profiles.activeProfileId(), { avatar: initial });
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
  assert.equal(get('[data-id="locked"]').getAttribute("aria-pressed"), "false");
  assert.match(get('[data-id="locked"]').textContent, /Unavailable/);
  assert.equal(get('[data-id="open"]').getAttribute("aria-pressed"), "true");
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
  assert.equal(get('[data-id="open"]').getAttribute("aria-pressed"), "false");
  assert.equal(get(".profile-chip.selected"), null);
  assert.doesNotMatch(get(".profile-row").textContent, /Viewer/);
  assert.match(get(".profile-row").textContent, /Unavailable/);
  assert.equal(action("add-profile"), null);
});

test("blocked native arrival cannot present a local fallback as a selectable profile", () => {
  globalThis.session = account;
  profiles.blockNativeProfiles("pending-account");
  renderSettings(host);
  assert.equal(get(".profile-chip.selected"), null);
  assert.equal(action("switch-profile").disabled, true);
  assert.equal(get(".profile-editor"), null);
  assert.doesNotMatch(get(".profile-row").textContent, /PrivateViewer/);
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

test("source checks belong only to this browser and profile, even across a same-viewer return", () => {
  const controls = ["toggle-auto-quality", "toggle-unknown-size", "toggle-unknown-audio"];
  const owner = profiles.activeProfileId();
  const before = JSON.stringify(getSettings());
  for (const control of controls) {
    assert.ok(action(control), control);
    assert.equal(scope(`[data-action="${control}"]`), "This profile on this browser");
    assert.equal(action(control).getAttribute("aria-checked"), "false");
    action(control).click();
    assert.equal(action(control).getAttribute("aria-checked"), "true");
  }
  assert.equal(JSON.stringify(getSettings()), before, "no settings sync or global preferences changed");
  apply("automatic quality");
  assert.deepEqual(visible(), ["Streams"]);
  apply("");
  const stale = action("toggle-auto-quality");
  profiles.addProfile("Second", "moon");
  profiles.setActiveProfile(owner);
  handleSettingsClick(stale);
  renderSettings(host);
  assert.equal(action("toggle-auto-quality").getAttribute("aria-checked"), "true");
  action("add-profile").click();
  for (const control of controls) assert.equal(action(control).getAttribute("aria-checked"), "false");
  profiles.setActiveProfile(owner);
  renderSettings(host);
  for (const control of controls) {
    assert.equal(action(control).getAttribute("aria-checked"), "true");
    action(control).click();
  }
  profiles.blockNativeProfiles("fixture");
  renderSettings(host);
  for (const control of controls) assert.ok(action(control).disabled);
});

test("local source checks isolate accounts with a shared profile, retired controls and failed writes", async () => {
  const vault = await import("./vault.ts");
  vault.startSessionAuthority();
  const select = id => {
    values.set("vortx.session.v1", JSON.stringify({ account: { id }, token: "fixture", dataKey: btoa("z".repeat(32)) }));
    window.dispatchEvent(Object.assign(new Event("storage"), { key: "vortx.session.v1" }));
  };
  select("first");
  renderSettings(host);
  const retry = () => action("toggle-bad-source-auto-retry");
  retry().click();
  assert.equal(retry().getAttribute("aria-checked"), "false");
  const guard = () => action("toggle-auto-quality");
  guard().click();
  assert.equal(guard().getAttribute("aria-checked"), "true");
  const first = guard();
  select("other"); select("first");
  handleSettingsClick(first);
  assert.equal(guard().getAttribute("aria-checked"), "true");
  select("other");
  renderSettings(host);
  assert.equal(retry().getAttribute("aria-checked"), "true", "the second account has its own default");
  assert.equal(guard().getAttribute("aria-checked"), "false");
  const set = localStorage.setItem;
  try {
    localStorage.setItem = () => { throw Error("quota"); };
    guard().click();
    assert.equal(guard().getAttribute("aria-checked"), "false");
  } finally { localStorage.setItem = set; }
  select("first");
  renderSettings(host);
  assert.equal(retry().getAttribute("aria-checked"), "false");
  assert.equal(guard().getAttribute("aria-checked"), "true");
  for (const [key, value] of values) {
    if (key.startsWith("vortx.web.bad-source-auto-retry.")) assert.doesNotMatch(key + value, /first|other|fixture|PrivateViewer/);
    if (key.startsWith("vortx.source-checks.")) assert.doesNotMatch(key + value, /first|other|fixture|PrivateViewer/);
  }
});

test("native source checks require the account scope and a unique permitted binding", async () => {
  const vault = await import("./vault.ts");
  const store = await import("./store.ts");
  const { sourcePreferenceEditor } = await import("./sourcePreferences.ts");
  vault.startSessionAuthority();
  const accountId = "bound";
  values.set("vortx.session.v1", JSON.stringify({ account: { id: accountId }, token: "fixture", dataKey: btoa("z".repeat(32)) }));
  window.dispatchEvent(Object.assign(new Event("storage"), { key: "vortx.session.v1" }));
  const scope = "account.bound";
  const row = { id: "chosen", name: "Viewer", binding: "one", look: {}, restricted: false };
  const set = (rows, id = scope) => store.setNativeAccountProjection({ scope: id, profiles: rows });
  try {
    profiles.setNativeProfiles(scope, [row]);
    set([row]);
    const editor = sourcePreferenceEditor();
    assert.ok(editor);
    const { badSourceAutoRetrySetting } = await import("./badSourceAutoRetry.ts");
    const retry = badSourceAutoRetrySetting(row.id, row.binding);
    assert.equal(retry.permitsRetry(), true);
    assert.equal(badSourceAutoRetrySetting(row.id, "wrong"), null);
    for (const patch of [{ binding: "two" }, { pending: true }, { kids: true }, { locked: true }]) {
      set([{ ...row, ...patch }]);
      assert.equal(sourcePreferenceEditor(), null);
      assert.equal(retry.permitsRetry(), false);
      assert.equal(badSourceAutoRetrySetting(row.id, row.binding), null);
      editor.toggle("guardAutoQuality");
    }
    set([row, row]);
    assert.equal(sourcePreferenceEditor(), null);
    set([row], "account.other");
    assert.equal(sourcePreferenceEditor(), null);
    set([row]);
    store.blockNativeAccountProjection(scope);
    assert.equal(sourcePreferenceEditor(), null);
    set([row]);
    assert.equal(sourcePreferenceEditor().values.guardAutoQuality, false);
  } finally {
    store.setNativeAccountProjection(null);
    profiles.setNativeProfiles("", null);
  }
});

test("Offline downloads explains playback and backup limits without a save control", () => {
  apply("offline downloads");
  assert.deepEqual(visible(), ["Offline downloads"]);
  const panel = get("[data-offline-status]").closest(".settings-section");
  assert.equal(panel.querySelector(".settings-card").querySelector("button,input,a,select"), null);
  assert.match(panel.textContent, /Streaming only/);
  assert.match(panel.textContent, /background/i);
  assert.match(panel.textContent, /backups/i);
  document.documentElement.classList.add("tv");
  renderSettings(host);
  assert.match(get("[data-offline-status]").textContent, /TV/);
  document.documentElement.classList.remove("tv");
});

test("a protected sibling does not mask the selected adult's watch clock warning", async () => {
  const { readFileSync } = await import("node:fs");
  const { projectNativeSync } = await import("./nativeSyncProjection.ts");
  const { setNativeAccountProjection } = await import("./store.ts");
  const doc = JSON.parse(readFileSync(new URL("./fixtures/native-sync-carrier.json", import.meta.url), "utf8")).cases[0].document;
  const { ownerProfileId, scope, watches, profiles: rows } = doc.nativeSync;
  const child = Object.keys(rows).find(id => id !== ownerProfileId);
  rows[child].profile.parental = { kids: true };
  Object.values(watches[ownerProfileId].log)[0].resume_at = Math.floor(Date.now() / 1000) + 90_000;
  const view = projectNativeSync(doc, scope);
  assert.equal(view.unsupported, true);
  const notice = () => get("[data-account-sync-status]").textContent;
  try {
    globalThis.session = account;
    globalThis.syncStatus = { projectionPending: view.unsupported };
    profiles.setNativeProfiles(scope, view.profiles.map(p => ({ ...p, look: {}, restricted: p.kids })));
    setNativeAccountProjection(view);
    profiles.setActiveProfile(ownerProfileId);
    renderSettings(host);
    assert.match(notice(), /Account update received/);
    assert.match(notice(), /watch history is dated in the future/);
    // Remove the restriction and switch before the next full Settings render.
    rows[child].profile.parental = { kids: false };
    const opened = projectNativeSync(doc, scope);
    profiles.setNativeProfiles(scope, opened.profiles.map(p => ({ ...p, look: {}, restricted: false })));
    setNativeAccountProjection(opened);
    profiles.setActiveProfile(child);
    assert.doesNotMatch(notice(), /watch history/);
    profiles.setActiveProfile(ownerProfileId);
    assert.match(notice(), /watch history is dated in the future/);
    globalThis.syncStatus = { unavailable: true };
    renderSettings(host);
    assert.doesNotMatch(notice(), /watch history/);
    globalThis.syncStatus = { projectionPending: true };
    setNativeAccountProjection(null);
    renderSettings(host);
    assert.doesNotMatch(notice(), /watch history/);
  } finally {
    delete globalThis.syncStatus;
    setNativeAccountProjection(null);
    profiles.setNativeProfiles("", null);
  }
});

test("Playback saves independent browser-only trailer sound, order and teaser choices", () => {
  const sound = "toggle-trailer-sound", teasers = "toggle-trailer-teasers";
  updateSettings({ trailerAutoplayAllowed: false, trailerAutoplaySound: false });
  renderSettings(host);
  assert.equal(action("toggle-autoplay").getAttribute("aria-checked"), "false");
  action("toggle-autoplay").click();
  assert.equal(getSettings().autoplayTrailers, true);
  assert.equal(getSettings().trailerAutoplayAllowed, true);
  assert.equal(action("toggle-autoplay").getAttribute("aria-checked"), "true");
  const order = value => get(`[data-action="set-trailer-order"][data-order="${value}"]`);
  assert.equal(action(sound)?.getAttribute("aria-checked"), "false");
  assert.equal(action(teasers)?.getAttribute("aria-checked"), "false");
  assert.equal(order("any")?.getAttribute("aria-pressed"), "true");
  for (const key of [sound, teasers, "set-trailer-order"]) {
    assert.equal(scope(`[data-action="${key}"]`), "This browser");
  }
  action(sound).click();
  action(teasers).click();
  for (const value of ["latest", "oldest", "any"]) {
    order(value).click();
    assert.equal(order(value).getAttribute("aria-pressed"), "true");
    const saved = JSON.parse(values.get("vortx.web.settings.v1"));
    assert.equal(saved.trailerAutoplayOrder, value);
    assert.equal(saved.trailerAutoplaySound, true);
    assert.equal(saved.trailerAutoplayTeasersOnly, true);
  }
  action(teasers).click();
  action(sound).click();
});

const browserSwitches = ["toggle-online-skip", "toggle-autoplay", "toggle-trailer-sound"];
const grant = enabled => ({ onlineSkipSuggestions: enabled, trailerAutoplayAllowed: enabled, trailerAutoplaySound: enabled });

test("other-tab permission changes and clear refresh three switches without rebuilding Settings", () => {
  updateSettings({ autoplayTrailers: true, ...grant(true) });
  renderSettings(host);
  const controls = browserSwitches.map(action);
  const draft = get("#prefer-words");
  draft.value = "unsaved draft";
  draft.focus();
  for (const enabled of [false, true, null]) {
    const key = enabled === null ? null : "vortx.web.settings.v1";
    const newValue = key === null ? null : JSON.stringify({ ...getSettings(), ...grant(enabled) });
    if (key === null) values.delete("vortx.web.settings.v1"); else values.set(key, newValue);
    const before = new Map(values);
    window.dispatchEvent(Object.assign(new Event("storage"), { storageArea: localStorage, key, newValue }));
    for (const [index, name] of browserSwitches.entries()) {
      assert.equal(action(name), controls[index]);
      assert.equal(controls[index].getAttribute("aria-checked"), String(enabled === true), name);
      assert.equal(controls[index].classList.contains("on"), enabled === true, name);
    }
    assert.equal(get("#prefer-words"), draft);
    assert.equal(draft.value, "unsaved draft");
    assert.equal(document.activeElement, draft);
    assert.deepEqual(values, before);
  }
});

test("a click on a stale checked switch cannot grant a permission withdrawn in another tab", () => {
  const key = "vortx.web.settings.v1";
  for (const name of browserSwitches) {
    updateSettings({ autoplayTrailers: true, ...grant(true) });
    renderSettings(host);
    const oldControl = action(name);
    assert.equal(oldControl.getAttribute("aria-checked"), "true");
    renderSettings(host);
    const newValue = JSON.stringify({ ...getSettings(), ...grant(false) });
    values.set(key, newValue);
    window.dispatchEvent(Object.assign(new Event("storage"), { storageArea: localStorage, key, newValue }));
    assert.equal(handleSettingsClick(oldControl), true);
    assert.equal(values.get(key), newValue);
    assert.equal(action(name).getAttribute("aria-checked"), "false");
  }
});

test("spoiler-safe mode defaults on, is searchable and needs an explicit off choice", () => {
  const key = "toggle-spoiler-safe";
  assert.equal(action(key)?.getAttribute("aria-checked"), "true");
  apply("spoiler");
  assert.ok(visible().includes("Playback"));
  action(key).click();
  assert.equal(getSettings().spoilerSafe, false);
  assert.equal(action(key)?.getAttribute("aria-checked"), "false");
  action(key).click();
  assert.equal(getSettings().spoilerSafe, true);
});

test("Up next cannot reuse a stale spoiler opt-out after another tab withdraws it", () => {
  const key = "vortx.web.settings.v1";
  updateSettings({ spoilerSafe: false });
  try {
    assert.equal(getSettings("episode-preview").spoilerSafe, false);
    for (const raw of [JSON.stringify({ spoilerSafe: true }), "broken", null]) {
      if (raw) values.set(key, raw);
      else values.delete(key);
      assert.equal(getSettings("episode-preview").spoilerSafe, true);
    }
  } finally { updateSettings({ spoilerSafe: true }); }
});

test("search finds seek density and delay as local choices on the current viewer", () => {
  for (const [query, key] of [["scrub density", "preview-density"], ["seek preview delay", "preview-delay"]]) {
    apply(query);
    get("[data-settings-go]").click();
    assert.ok(document.activeElement === row(`[data-action="${key}"]`));
    assert.equal(scope(`[data-action="${key}"]`), "This profile on this browser");
  }
});

test("a preview server is local to this tab and viewer, with no request or saved permission", async t => {
  t.mock.method(globalThis, "fetch", async () => { assert.fail("Settings must not test the server"); });
  const field = () => get("#preview-server");
  const button = () => action("preview-permission");
  assert.ok(field());
  assert.equal(scope('[data-action="preview-permission"]'), "This session");
  assert.match(get("#preview-disclosure").textContent, /hover over the seek bar or scrub/i);
  assert.match(button().getAttribute("aria-describedby"), /preview-disclosure/);
  const setup = get(".preview-server details");
  assert.ok(setup);
  assert.match(setup.textContent, /NOTE VORTX-EDITION-V1/);
  assert.match(setup.textContent, /SHA-256/);
  assert.match(setup.textContent, /CORS/);
  apply("preview server");
  assert.ok(visible().includes("Playback"));
  field().value = "https://account:secret@pictures.invalid/token";
  button().click();
  assert.match(get("#preview-status").textContent, /HTTPS domain/);
  assert.doesNotMatch(host.textContent, /secret/);
  field().value = "https://pictures.invalid/";
  button().click();
  assert.equal(field(), null);
  assert.match(button().textContent, /Turn off/);
  assert.doesNotMatch(host.innerHTML, /pictures.invalid/);
  assert.doesNotMatch(JSON.stringify([...values]), /pictures.invalid/);
  button().click();
  assert.ok(field());
  const original = button();
  field().value = "https://pictures.invalid";
  window.dispatchEvent(new Event("vortx:profile-changed"));
  original.click();
  renderSettings(host);
  assert.ok(field(), "a stale grant button cannot authorize another viewer");
  field().value = "https://pictures.invalid";
  button().click();
  assert.equal(field(), null);
  window.dispatchEvent(new Event("pagehide"));
  renderSettings(host);
  assert.ok(field());
});

test("a restricted viewer cannot lift spoiler covers or permit a preview host", () => {
  profiles.setNativeProfiles("fixture", [
    { id: "child", name: "Child", look: {}, binding: "two", restricted: true, kids: true },
  ]);
  renderSettings(host);
  assert.equal(action("preview-permission"), null);
  assert.equal(action("toggle-spoiler-safe")?.disabled, true);
});

test("player control search opens a local editor with live order, safe defaults and storage feedback", () => {
  const key = "vortx.web.player.actions.v1";
  const before = values.get("vortx.web.settings.v1");
  values.set(key, JSON.stringify({ bar: ["subtitles", "subtitles", "__proto__", "<img>", 5, "speed"], more: ["speed", "cast"] }));
  const write = localStorage.setItem;
  try {
    apply("player toolbar reorder");
    assert.deepEqual(visible(), ["Playback"]);
    get("[data-settings-go]").click();
    assert.equal(document.activeElement, row('[data-action="player-controls"]'));
    assert.equal(scope('[data-action="player-controls"]'), "This browser");
    action("player-controls").click();
    const editor = get("[data-player-editor]");
    const op = (name, control) => editor.querySelector('[data-organize="' + name + '"]' + (control ? '[data-control="' + control + '"]' : ""));
    assert.ok(editor.contains(document.activeElement));
    assert.equal(editor.querySelector("img"), null);
    assert.equal(editor.querySelectorAll('[data-organize="hide"][data-control="subtitles"]').length, 1);
    assert.ok(op("hide", "pip"), "unseen options get stock placement");
    assert.ok(op("show", "cast"));
    op("up", "speed").click();
    assert.match(editor.querySelector("[data-bar-preview]").textContent, /Speed.*Subtitles/);
    assert.equal(document.activeElement.dataset.control, "speed");
    assert.equal(JSON.parse(values.get(key)).bar[0], "speed");
    op("hide", "speed").click();
    assert.equal(document.activeElement, op("show", "speed"));
    localStorage.setItem = () => { throw Error("full"); };
    op("show", "speed").click();
    assert.match(editor.querySelector('[role="status"]').textContent, /could not save/i);
    assert.ok(op("show", "speed"));
    localStorage.setItem = write;
    op("reset").click();
    assert.equal(values.has(key), false);
    assert.ok(op("show", "speed"));
    op("done").click();
    assert.equal(document.activeElement, action("player-controls"));
    assert.equal(editor.hidden, true);
    assert.equal(search().value, "player toolbar reorder");
    assert.equal(values.get("vortx.web.settings.v1"), before);
  } finally { localStorage.setItem = write; values.delete(key); }
});

test("kids and unavailable profiles cannot edit this device's player controls or use a stale editor", () => {
  const key = "vortx.web.player.actions.v1";
  values.delete(key);
  action("player-controls").click();
  const stale = get('[data-organize="hide"][data-control="subtitles"]');
  assert.ok(stale);
  try {
    profiles.setNativeProfiles("fixture", [
      { id: "child", name: "Child", look: {}, binding: "two", restricted: false, kids: true },
    ]);
    stale.click();
    assert.equal(values.has(key), false);
    renderSettings(host);
    assert.ok(action("player-controls").disabled);
    action("player-controls").click();
    assert.ok(get("[data-player-editor]").hidden);
    profiles.blockNativeProfiles("fixture");
    renderSettings(host);
    assert.ok(action("player-controls").disabled);
  } finally { profiles.setNativeProfiles("", null); values.delete(key); }
});

test("held Enter in a browser cannot toggle focus permission twice", () => {
  const button = action("toggle-focus-lookup");
  const event = keydown("Enter", { repeat: true });
  button.focus();
  button.dispatchEvent(event);
  assert.equal(event.defaultPrevented, true);
});

test("arranging Settings works in the desktop shell and Back closes only this editor on webOS and Tizen", async t => {
  const key = await sectionKey();
  const previous = globalThis.location;
  t.after(() => { values.delete(key); delete globalThis.__TAURI__; globalThis.location = previous; });
  globalThis.location = { origin: "https://web.vortx.tv", hash: "#/settings", search: "" };
  globalThis.__TAURI__ = { core: { invoke: () => assert.fail("no desktop calls") } };
  renderSettings(host);
  assert.equal(action("native-player-controls").hidden, false);
  arrange().click();
  sectionOp("pin", "playback").click();
  sectionOp("done").click();
  assert.equal(visible()[0], "Playback");
  delete globalThis.__TAURI__;
  globalThis.location.search = "?tv=1";
  globalThis.MutationObserver = class { observe() {} };
  globalThis.requestAnimationFrame = () => 0;
  const { initTvPlatform } = await import("./tvnav.ts");
  host.id = "main";
  initTvPlatform();
  for (const keyCode of [461, 10009]) {
    renderSettings(host);
    arrange().focus();
    document.activeElement.dispatchEvent(keydown("Enter"));
    assert.ok(!editor().hidden);
    sectionOp("pin", "about").focus();
    document.activeElement.dispatchEvent(keydown("Enter"));
    document.activeElement.dispatchEvent(keydown("Enter", { repeat: true }));
    assert.equal(document.activeElement, sectionOp("unpin", "about"));
    action("player-controls").click();
    assert.equal(get("[data-player-editor]").hidden, false);
    document.activeElement.dispatchEvent(keydown("Unidentified", { keyCode }));
    assert.equal(get("[data-player-editor]").hidden, true, "Back closes the focused player editor first");
    assert.equal(editor().hidden, false);
    document.activeElement.dispatchEvent(keydown("Unidentified", { keyCode }));
    assert.ok(editor().hidden);
    assert.equal(document.activeElement, arrange());
    document.activeElement.dispatchEvent(keydown("Unidentified", { keyCode, repeat: true }));
    assert.equal(location.hash, "#/settings");
    values.delete(key);
  }
});

test("held OK cannot restore a withdrawn focus permission on TV", async () => {
  globalThis.location = { search: "?tv=1" };
  globalThis.MutationObserver = class { observe() {} };
  globalThis.requestAnimationFrame = () => 0;
  const { initTvPlatform } = await import("./tvnav.ts");
  initTvPlatform();
  const toggle = () => action("toggle-focus-lookup");
  assert.equal(toggle().getAttribute("aria-checked"), "false");
  toggle().click();
  assert.equal(toggle().getAttribute("aria-checked"), "true");
  toggle().focus();
  document.activeElement.dispatchEvent(keydown("Enter"));
  assert.equal(toggle().getAttribute("aria-checked"), "false");
  document.activeElement.dispatchEvent(keydown("Enter", { repeat: true }));
  assert.equal(toggle().getAttribute("aria-checked"), "false");
});

test("held Back dismisses only the Settings controls editor on TV", async () => {
  globalThis.location = { search: "?tv=1", hash: "#/settings" };
  globalThis.MutationObserver = class { observe() {} };
  globalThis.requestAnimationFrame = () => 0;
  const { initTvPlatform } = await import("./tvnav.ts");
  initTvPlatform();
  host.id = "main";
  action("player-controls").click();
  const editor = get("[data-player-editor]");
  assert.equal(editor.hidden, false);
  document.activeElement.dispatchEvent(keydown("GoBack"));
  assert.equal(editor.hidden, true);
  assert.equal(location.hash, "#/settings");
  document.activeElement.dispatchEvent(keydown("GoBack", { repeat: true }));
  assert.equal(location.hash, "#/settings");
});

test("Back skips both editors in hidden Settings sections and leaves pending badge text intact", async t => {
  const key = await sectionKey(), previous = globalThis.location;
  t.after(() => { values.delete(key); globalThis.location = previous; });
  globalThis.location = { hash: "#/settings", search: "?tv=1" };
  const { controllerNavigate } = await import("./tvnav.ts");
  host.id = "main";
  action("player-controls").click();
  action("badge-layout").click();
  const draft = get("[data-badge-json]");
  draft.value = "pending badge edit";
  for (const selector of ["[data-player-editor]", "[data-badge-editor]"]) assert.equal(get(selector).hidden, false);
  arrange().click();
  sectionOp("hide", "playback").click();
  sectionOp("hide", "appearance").click();
  sectionOp("done").click();
  assert.ok(controllerNavigate("back"));
  assert.equal(location.hash, "#/");
  assert.equal(document.activeElement.closest("[hidden]"), null);
  assert.equal(draft.value, "pending badge edit");
});

test("arranging Settings separates accounts that reuse a local viewer and recovers when storage is denied", async t => {
  const vault = await import("./vault.ts");
  vault.startSessionAuthority();
  const session = "vortx.session.v1", previous = values.get(session), { getItem } = localStorage;
  const notify = () => window.dispatchEvent(Object.assign(new Event("storage"), { key: session }));
  const select = id => {
    values.set(session, JSON.stringify({ account: { id }, token: "fixture", dataKey: btoa("z".repeat(32)) }));
    notify();
    renderSettings(host);
  };
  t.after(() => {
    localStorage.getItem = getItem;
    if (previous) values.set(session, previous); else values.delete(session);
    notify();
  });
  select("arrange-account-one");
  const first = await sectionKey();
  t.after(() => values.delete(first));
  arrange().click();
  sectionOp("hide", "playback").click();
  const old = sectionOp("reset"), saved = values.get(first);
  assert.doesNotMatch(first + saved, /arrange-account-one|fixture|PrivateViewer/);
  assert.doesNotMatch((await import("./store.ts")).exportBackup(), /settings-order/);
  select("arrange-account-two");
  const second = await sectionKey();
  assert.notEqual(second, first);
  assert.ok(visible().includes("Playback"));
  old.click();
  assert.equal(values.has(second), false);
  select("arrange-account-one");
  assert.ok(!visible().includes("Playback"));
  localStorage.getItem = key => { if (key === first) throw Error("unavailable"); return getItem(key); };
  renderSettings(host);
  assert.ok(visible().includes("Playback"));
  assert.ok(arrange().disabled);
  assert.match(get("#settings-order-note").textContent, /could not load/i);
  assert.equal(values.get(first), saved);
});

test("playback shortcuts edit a profile-local draft, explain collisions and restore a key or the whole map", async t => {
  const { viewerLocal } = await import("./viewerLocal.ts");
  const key = viewerLocal("playback-shortcuts").key + ".web";
  t.after(() => values.delete(key));
  apply("keyboard shortcuts");
  assert.deepEqual(visible(), ["Playback"]);
  const opener = action("playback-shortcuts");
  assert.equal(scope('[data-action="playback-shortcuts"]'), "This profile on this browser");
  opener.click();
  const panel = get("#playback-shortcuts");
  const press = (id, length) => get(`[data-shortcut="${id}"][data-press="${length}"]`);
  const op = name => get(`[data-shortcut-op="${name}"]`);
  const choose = name => get(`[data-shortcut-choice="${name}"]`).click();
  assert.equal(panel.hidden, false);
  assert.ok(panel.contains(document.activeElement));
  assert.match(press("KeyK", "short").textContent, /Play or pause/);
  assert.equal(press("Escape", "short"), null);
  assert.equal(press("Enter", "short"), null);
  press("KeyK", "long").click();
  choose("playPause");
  assert.ok(op("save").disabled);
  assert.match(panel.querySelector('[role="status"]').textContent, /different/i);
  assert.equal(document.activeElement, press("KeyK", "long"));
  const warning = press("KeyK", "long").getAttribute("aria-describedby");
  assert.ok(warning);
  assert.match(document.getElementById(warning).textContent, /different/i);
  press("KeyK", "short").click();
  choose("mute");
  assert.equal(values.has(key), false);
  assert.ok(!op("save").disabled);
  op("save").click();
  assert.deepEqual(JSON.parse(values.get(key)), { KeyK: { short: "mute", long: "playPause" } });
  assert.doesNotMatch((await import("./store.ts")).exportBackup(), /playback-shortcuts/);
  op("reset").click();
  assert.match(press("KeyK", "short").textContent, /Play or pause/);
  op("revert").click();
  assert.match(press("KeyK", "short").textContent, /Mute/);
  press("KeyK", "short").click();
  document.activeElement.dispatchEvent(keydown("Escape"));
  assert.equal(document.activeElement, press("KeyK", "short"));
  op("reset").click();
  op("save").click();
  assert.equal(values.has(key), false);
  op("back").click();
  assert.equal(document.activeElement, opener);
  assert.equal(panel.hidden, true);
});

test("TV shortcut controls use real direction buttons, never offer Back or OK and reject stale profile writes", async t => {
  document.documentElement.classList.add("tv");
  renderSettings(host);
  const { viewerLocal } = await import("./viewerLocal.ts");
  const key = viewerLocal("playback-shortcuts").key + ".tv";
  t.after(() => { values.delete(key); document.documentElement.classList.remove("tv"); });
  action("playback-shortcuts").click();
  const panel = get("#playback-shortcuts");
  assert.match(panel.textContent, /Remote/);
  for (const name of ["KeyK", "Space", "GoBack", "Enter", "Select", "Home"]) assert.equal(get(`[data-shortcut="${name}"]`), null);
  get('[data-shortcut="ArrowRight"][data-press="short"]').click();
  get('[data-shortcut-choice="playPause"]').click();
  const save = get('[data-shortcut-op="save"]');
  window.dispatchEvent(new Event("vortx:profile-changed"));
  save.click();
  assert.equal(values.has(key), false);
  assert.match(panel.querySelector('[role="status"]').textContent, /profile/i);
  profiles.setNativeProfiles("fixture", [{ id: "kids", name: "Child", binding: "child", kids: true, look: {} }]);
  renderSettings(host);
  assert.ok(!action("playback-shortcuts") || action("playback-shortcuts").disabled);
});

test("controller playback shortcuts use position labels, preserve protected buttons and report failed or stale saves", async t => {
  const { viewerLocal } = await import("./viewerLocal.ts");
  const key = viewerLocal("playback-shortcuts").key + ".web";
  const { setItem } = localStorage;
  const previous = navigator.getGamepads;
  navigator.getGamepads = () => [];
  t.after(() => { navigator.getGamepads = previous; localStorage.setItem = setItem; values.delete(key); });
  renderSettings(host);
  action("playback-shortcuts").click();
  get('[data-shortcut-device="pad"]').click();
  const panel = get("#playback-shortcuts");
  assert.match(panel.textContent, /left face/i);
  for (const name of ["pad-a", "pad-b", "pad-left", "pad-home"]) assert.equal(get(`[data-shortcut="${name}"]`), null);
  get('[data-shortcut="pad-x"][data-press="short"]').click();
  get('[data-shortcut-choice="playPause"]').click();
  localStorage.setItem = k => { if (k === key) throw Error("storage unavailable"); };
  get('[data-shortcut-op="save"]').click();
  assert.match(panel.querySelector('[role="status"]').textContent, /could not save/i);
  assert.equal(values.has(key), false);
  localStorage.setItem = setItem;
  const changed = JSON.stringify({ "pad-y": { short: "seekForward", long: "none" } });
  values.set(key, changed);
  get('[data-shortcut-op="save"]').click();
  assert.equal(values.get(key), changed);
  assert.match(panel.querySelector('[role="status"]').textContent, /changed|reopen/i);
});

test("desktop shortcut editors preserve a dirty browser draft and show only native actions and actual controller labels", async t => {
  const { viewerLocal } = await import("./viewerLocal.ts");
  const { wireShortcutEditor } = await import("../views/playbackShortcuts.ts");
  const viewer = viewerLocal("playback-shortcuts");
  const root = document.body.appendChild(document.createElement("section"));
  root.innerHTML = '<button data-action="playback-shortcuts">Web</button><button data-action="native-shortcuts">Native</button><div id="playback-shortcuts" hidden></div>';
  const old = navigator.getGamepads;
  navigator.getGamepads = () => [];
  t.after(() => { root.remove(); navigator.getGamepads = old; values.delete(viewer.key + ".native"); });
  wireShortcutEditor(root, viewer, true, () => "dualsense", true);
  const find = selector => root.querySelector(selector);
  const native = find('[data-action="native-shortcuts"]');
  assert.equal(native.hidden, false);
  find('[data-action="playback-shortcuts"]').click();
  find('[data-shortcut="KeyK"][data-press="short"]').click();
  find('[data-shortcut-choice="mute"]').click();
  native.click();
  assert.match(find('[role="status"]').textContent, /save|revert/i);
  assert.match(find('[data-shortcut="KeyK"][data-press="short"]').textContent, /Mute/);
  find('[data-shortcut-op="revert"]').click();
  native.click();
  assert.equal(find('[data-shortcut="KeyM"]'), null);
  find('[data-shortcut="KeyK"][data-press="short"]').click();
  assert.equal(find('[data-shortcut-choice="mute"]'), null);
  assert.equal(find('[data-shortcut-choice="tracks"]'), null);
  assert.match(find('[data-shortcut-choice="info"]').textContent, /Playback info/);
  find('[data-shortcut-choice="seekBack"]').click();
  find('[data-shortcut-device="pad"]').click();
  assert.match(find('[data-shortcut="pad-x"]').getAttribute("aria-label"), /Square/);
  assert.match(find('[data-shortcut="pad-select"]').getAttribute("aria-label"), /Create/);
  find('[data-shortcut-op="save"]').click();
  assert.deepEqual(JSON.parse(values.get(viewer.key + ".native")), { KeyK: { short: "seekBack", long: "none" } });
  assert.equal(values.has(viewer.key + ".web"), false);
});

test("only a sound-capable desktop offers per-codec receiver requests and locked media volume has no ineffective switch", async t => {
  const original = globalThis.location, create = document.createElement;
  const { viewerLocal } = await import("./viewerLocal.ts");
  const { primeTorrentServer } = await import("./desktop.ts");
  const { key } = viewerLocal("night-sound");
  t.after(() => { globalThis.location = original; delete globalThis.__TAURI__; document.createElement = create; values.delete(key); });
  document.createElement = function (tag) {
    const node = create.call(this, tag);
    if (tag === "audio") Object.defineProperty(node, "volume", { get: () => 1, set() {} });
    return node;
  };
  renderSettings(host);
  assert.equal(action("toggle-night-sound"), null);
  assert.equal(get('[data-select="sound-ceiling"]'), null);
  const methods = ["mpv_play", "mpv_stop", "mpv_set_paused", "mpv_seek_relative", "mpv_status"];
  globalThis.location = { origin: "https://web.vortx.tv" };
  globalThis.__TAURI__ = { core: { async invoke(name) {
    assert.equal(name, "server_base_url");
    return { contract: 1, methods, base: "http://127.0.0.1:1234", sound: 1 };
  } } };
  assert.ok(await primeTorrentServer());
  renderSettings(host);
  const codec = index => get('[data-action="sound-codec"][data-category="' + index + '"]');
  assert.equal(host.querySelectorAll('[data-action="sound-codec"]').length, 4);
  for (let i = 0; i < 4; i++) assert.equal(codec(i).getAttribute("aria-checked"), "false");
  assert.match(codec(2).getAttribute("aria-label"), /DTS.*DTS-HD/);
  codec(0).click();
  codec(2).click();
  codec(0).click();
  assert.equal(JSON.parse(values.get(key)).codecs, 4);
  assert.equal(codec(2).getAttribute("aria-checked"), "true");
  delete globalThis.__TAURI__;
  codec(1).click();
  assert.equal(JSON.parse(values.get(key)).codecs, 4, "retired bridge cannot arm a new receiver");
});

test("Usenet format preview changes only fictional fields, never contacts a provider or saves a setting", t => {
  const old = globalThis.fetch;
  let calls = 0;
  globalThis.fetch = async () => { calls++; throw Error("No preview requests"); };
  t.after(() => { globalThis.fetch = old; });
  for (const tv of [true, false]) {
    document.documentElement.classList.toggle("tv", tv);
    renderSettings(host, [{ transportUrl: "https://provider.invalid/private/manifest.json",
      manifest: { name: "Confidential", id: "secret" } }]);
    const saved = new Map(values);
    apply("usenet format");
    assert.deepEqual(visible(), ["Usenet"]);
    const panel = get('[data-section="usenet"]');
    const example = panel.querySelector("[data-usenet-example]");
    assert.equal(example?.getAttribute("role"), "status");
    assert.doesNotMatch(panel.innerHTML, /Confidential|secret|https?:|PrivateViewer/);
    assert.match(panel.textContent, /quota.*reset/i);
    assert.match(panel.textContent, /connections/i);
    const before = example.textContent;
    const controls = panel.querySelectorAll('[data-action="usenet-preview"]');
    assert.deepEqual(controls.map(button => button.textContent), ["Provider", "Title", "Description"]);
    for (const button of controls) {
      const text = example.textContent;
      button.focus();
      button.click();
      assert.equal(document.activeElement, button);
      assert.equal(button.getAttribute("aria-pressed"), "false");
      assert.notEqual(example.textContent, text);
    }
    assert.match(example.textContent, /choose.*field/i);
    for (const button of controls) button.click();
    assert.equal(example.textContent, before);
    assert.deepEqual(values, saved);
    assert.equal(calls, 0);
  }
  profiles.setNativeProfiles("fixture", [{ id: "child", name: "Child", look: {}, binding: "child", kids: true }]);
  renderSettings(host);
  assert.equal(action("usenet-preview"), null);
});

test("About shows local web release notes, searchable update advice and the web package version", async t => {
  const { default: web } = await import("../../package.json", { with: { type: "json" } });
  const previousFetch = globalThis.fetch, requests = [];
  globalThis.fetch = url => { requests.push(url); throw Error("offline"); };
  const key = "vortx.web.updates";
  t.after(() => { globalThis.fetch = previousFetch; values.delete(key); });
  values.set(key, JSON.stringify({ beta: true, version: "99.9.9", notes: "<img>", url: "https://invalid.test/" }));
  const before = new Map(values);
  renderSettings(host);
  const about = get('[data-section="about"]');
  assert.ok(about.textContent.includes("Web client version"));
  assert.ok(about.textContent.includes(web.version));
  assert.match(about.textContent, /Reload this page/);
  assert.match(about.textContent, /Update alerts are unavailable here/);
  assert.match(about.textContent, /Match a line I heard/);
  assert.match(about.textContent, /source type/i);
  assert.doesNotMatch(about.textContent, /99\.9\.9|invalid\.test|beta|up to date|update available/i);
  assert.equal(about.querySelector("button,select,input,img"), null);
  for (const term of ["release notes", "updates", "update notifications", "changelog", "what’s new", "version"]) {
    apply(term);
    assert.ok(visible().includes("About"), term);
    search().dispatchEvent(keydown("Enter"));
    assert.equal(document.activeElement.closest(".settings-section"), about);
    assert.equal(document.activeElement.dataset.action, undefined);
  }
  assert.deepEqual(values, before);
  assert.deepEqual(requests, []);
});

test("TV navigation can focus the update guidance without confusing a TV browser with a package", () => {
  document.documentElement.classList.add("tv");
  renderSettings(host);
  const panel = get('[data-section="about"] [role="group"][tabindex="0"]');
  assert.ok(panel);
  panel.focus();
  assert.equal(document.activeElement, panel);
  assert.match(panel.textContent, /Reload this page/);
  assert.match(panel.textContent, /Web release notes/);
});

test("checking for update advice keeps existing episode alert consent and requests no new permission", t => {
  const before = new Map(values), prompts = [];
  t.after(() => {
    delete window.Notification;
    values.clear();
    for (const [key, value] of before) values.set(key, value);
  });
  window.Notification = { permission: "default", requestPermission: () => { prompts.push("episode alerts"); } };
  renderSettings(host);
  assert.equal(action("toggle-alerts").getAttribute("aria-checked"), "false");
  action("toggle-alerts").click();
  assert.equal(action("toggle-alerts").getAttribute("aria-checked"), "true");
  const optedIn = new Map(values);
  apply("update alerts");
  assert.deepEqual(visible(), ["About"]);
  renderSettings(host);
  assert.equal(action("toggle-alerts").getAttribute("aria-checked"), "true");
  assert.deepEqual(values, optedIn);
  assert.deepEqual(prompts, ["episode alerts"]);
});

test("a hosted desktop shows separate package advice without probing the native bridge", t => {
  const location = globalThis.location, calls = [];
  t.after(() => { globalThis.location = location; delete globalThis.__TAURI__; });
  globalThis.location = { origin: "https://web.vortx.tv" };
  globalThis.__TAURI__ = { core: { invoke: command => calls.push(command) } };
  renderSettings(host);
  const about = get('[data-section="about"]').textContent;
  assert.match(about, /Web client version/);
  assert.match(about, /desktop app/);
  assert.match(about, /installed apps/);
  assert.doesNotMatch(about, /Reload this page|TV package/);
  assert.deepEqual(calls, []);
});

test("local release information follows the current web package after an update and rejects malformed metadata", async () => {
  const { webReleaseInfo } = await import("../views/webReleaseInfo.ts");
  for (const version of ["1.2.3", "1.2.4-beta.1", "1.2.4"]) {
    const next = webReleaseInfo(version, "./", false);
    assert.equal(next.version, version);
    assert.match(next.updates, /Samsung Tizen/);
    assert.match(next.updates, /LG webOS/);
    assert.match(next.updates, /config\.xml/);
    assert.match(next.updates, /appinfo\.json/);
    assert.doesNotMatch(next.updates, /Reload|browser|desktop|up to date|update available/i);
  }
  for (const invalid of [null, false, {}, ["1.2.3"], "2.3", "1.2.3-b_ad", "01.2.3", "1.2.3\n<img>", "x".repeat(200),
    { version: "4.0.0", channel: "stable", notes: "<script>", download: "https://invalid.test" }]) {
    assert.equal(webReleaseInfo(invalid, "/", false).version, "Unavailable");
  }
});

test("network controls keep TV focus, show live cost and stay out of account preferences", () => {
  const link = Object.assign(new EventTarget(), { type: "wifi" });
  Object.defineProperty(navigator, "connection", { configurable: true, value: link });
  const key = "vortx.network-use.v1";
  const before = getSettings();
  try {
    document.documentElement.classList.add("tv");
    renderSettings(host);
    apply("metered");
    const option = get('[data-network="metered"]');
    assert.ok(option && !option.closest("[hidden]"));
    option.focus();
    option.click();
    assert.equal(option.getAttribute("aria-pressed"), "true");
    assert.equal(localStorage.getItem(key), "metered");
    link.type = "cellular";
    link.dispatchEvent(new Event("change"));
    assert.equal(document.activeElement, option);
    const status = get("[data-network-status]");
    assert.match(status.textContent, /metered/i);
    assert.match(status.textContent, /automatic trailers paused/i);
    assert.doesNotMatch(status.textContent, /preload|preview/i);
    assert.doesNotMatch(host.textContent, /pause automatic previews and next episode preloading/i);
    link.type = "wifi";
    link.dispatchEvent(new Event("change"));
    assert.doesNotMatch(status.textContent, /paused/i);
    assert.deepEqual(getSettings(), before);
    get('[data-network="usual"]').click();
    assert.equal(localStorage.getItem(key), "usual");
  } finally { delete navigator.connection; localStorage.removeItem(key); }
});
