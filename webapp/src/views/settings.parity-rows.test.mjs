import { test, beforeEach } from "node:test";
import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { registerHooks } from "node:module";
import { fileURLToPath } from "node:url";
import { createFakeDom, FakeEvent } from "../lib/fixtures/fakeDom.mjs";

// The Settings rows added for parity on the web, driven through the real Settings screen (views/settings.ts) on
// a small DOM: a press or a choice is saved, the screen repaints with it, and each choice group tells a screen
// reader its name and which choice is on. Only the account, profile, backup and controller helpers the screen
// reads are stood in for; the settings store, the rows and the click and change handlers are the real ones.

const mocks = {
  "../lib/account": "export const currentSession = () => null; export const signOut = async () => {}; export const accountSyncStatus = () => ({}); export const retryAccountSync = () => {};",
  "../lib/vault": "export const sessionOwner = () => ({ revision: 0 });",
  "../lib/store": "export const exportBackup = () => ''; export const importBackup = () => false; export const hasWatchClockWarning = () => false;",
  "../lib/usenetReleaseMemory": "export const webReleaseMemory = { rememberedCount: () => 0, forgetAll: () => {} };",
  "../lib/profiles": `const me = { id: "p1", name: "Me", avatar: "A" };
    export const profiles = () => [me]; export const activeProfileId = () => "p1"; export const activeProfile = () => me;
    export const isOwnerProfile = () => true; export const setActiveProfile = () => {}; export const addProfile = () => me;
    export const updateProfileMeta = () => {}; export const deleteProfile = () => {}; export const hasNativeProfiles = () => false;
    export const PROFILE_AVATARS = ["A"];`,
  "../lib/controllerInput": "export const connectedControllerFamily = () => null;",
};
registerHooks({
  resolve(specifier, context, next) {
    if (mocks[specifier] && /\/views\/settings\.ts$/.test(context.parentURL ?? "")) {
      return { url: "data:text/javascript," + encodeURIComponent(mocks[specifier]), shortCircuit: true };
    }
    if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
      const candidate = new URL(specifier + ".ts", context.parentURL);
      if (existsSync(fileURLToPath(candidate))) return { url: candidate.href, shortCircuit: true };
    }
    return next(specifier, context);
  },
});

const store = new Map();
globalThis.sessionStorage = { getItem: () => null };
globalThis.localStorage = {
  getItem: (k) => (store.has(k) ? store.get(k) : null),
  setItem: (k, v) => store.set(k, String(v)),
  removeItem: (k) => store.delete(k),
  clear: () => store.clear(),
};
globalThis.HTMLElement = class extends EventTarget {};
const dom = createFakeDom({ Base: globalThis.HTMLElement });
globalThis.document = dom.document;
dom.document.documentElement.style = { setProperty() {}, removeProperty() {} };
globalThis.window = Object.assign(new EventTarget(), { setTimeout, clearTimeout });

const { renderSettings, handleSettingsClick } = await import("./settings.ts");
const { getSettings, updateSettings } = await import("../lib/settings.ts");

const page = dom.document.createElement("main");
dom.document.body.appendChild(page);
const find = (selector) => page.querySelector(selector);
/** Press a control as main.ts routes a click on the Settings screen. */
const press = (selector) => {
  const control = find(selector);
  assert.ok(control, `${selector} is on the screen`);
  assert.equal(handleSettingsClick(control), true, `${selector} is handled`);
};
/** The choice group a segmented control belongs to, and the pressed state of each of its buttons. */
function choiceGroup(action) {
  const first = find(`[data-action="${action}"]`);
  assert.ok(first, `${action} is on the screen`);
  const group = first.parentNode;
  return {
    name: group.getAttribute("aria-label"),
    role: group.getAttribute("role"),
    pressed: Object.fromEntries(group.children.map((button) => [button.textContent, button.getAttribute("aria-pressed")])),
  };
}

beforeEach(() => {
  store.clear();
  // The caption editor checks the real persisted guest profile, independently of the Settings stubs.
  store.set("vortx.web.profiles.v1", JSON.stringify([{ id: "p1", name: "Me", avatar: "A" }]));
  store.set("vortx.web.activeProfile.v1", "p1");
  updateSettings({ subBrightness: "100", subOnlyPreferred: false, trailerLanguage: "", autoSkipDelaySeconds: 5,
    stillWatchingPrompt: true, stillWatchingAfterEpisodes: 4 });
  renderSettings(page);
});

test("Brightness: a press saves the level, and the repainted group names itself and marks the level that is on", () => {
  assert.deepEqual(choiceGroup("set-sub-brightness"),
    { name: "Brightness", role: "group", pressed: { "100%": "true", "80%": "false", "60%": "false", "40%": "false" } });
  press('[data-action="set-sub-brightness"][data-brightness="60"]');
  assert.equal(getSettings().subBrightness, "60");
  assert.deepEqual(choiceGroup("set-sub-brightness").pressed, { "100%": "false", "80%": "false", "60%": "true", "40%": "false" });
});

test("Only show subtitles in my languages: the switch shows the saved state and a press turns it on and off", () => {
  const sw = () => find('[data-action="toggle-sub-only-preferred"]');
  assert.equal(sw().getAttribute("aria-checked"), "false");
  assert.equal(sw().getAttribute("aria-label"), "Only show subtitles in my languages");
  press('[data-action="toggle-sub-only-preferred"]');
  assert.equal(getSettings().subOnlyPreferred, true);
  assert.equal(sw().getAttribute("aria-checked"), "true", "the repainted switch shows it on");
  press('[data-action="toggle-sub-only-preferred"]');
  assert.equal(getSettings().subOnlyPreferred, false);
});

test("Trailer settings distinguish in-page sound from fullscreen previews", () => {
  assert.ok(page.textContent.includes("After five seconds without input, trailers for featured titles and posters you hover over or focus on fill the screen. Move or press a key to return. On Details, the page stays visible. When connected, this also changes your account autoplay setting."));
  assert.ok(page.textContent.includes("On Details, sound starts after five seconds without input. Elsewhere, it starts when the trailer fills the screen. A muted player or browser setting can keep it silent."));
});

test("Trailer language: choosing a language saves it, and a value the list does not offer reads as Automatic", () => {
  const select = () => find('select[data-select="trailer-lang"]');
  select().value = "ja";
  select().dispatchEvent(new FakeEvent("change"));
  assert.equal(getSettings().trailerLanguage, "ja");
  renderSettings(page);
  assert.equal(find('select[data-select="trailer-lang"] option[selected]').getAttribute("value"), "ja");
  select().value = "<x>";
  select().dispatchEvent(new FakeEvent("change"));
  assert.equal(getSettings().trailerLanguage, "");
});

test("Auto-skip: the group is named after its row, marks the delay that is on, and a press saves a new delay", () => {
  assert.deepEqual(choiceGroup("set-auto-skip"), { name: "Auto-skip intro, recap & credits", role: "group",
    pressed: { Off: "false", "5s": "true", "10s": "false", "15s": "false", "30s": "false" } });
  press('[data-action="set-auto-skip"][data-delay="0"]');
  assert.equal(getSettings().autoSkipDelaySeconds, 0);
  assert.equal(choiceGroup("set-auto-skip").pressed.Off, "true");
});

test("Still watching: the switch and the episode count save, and the count is offered only while the prompt is on", () => {
  assert.equal(choiceGroup("set-still-watching-after").name, "Ask after this many episodes");
  assert.equal(choiceGroup("set-still-watching-after").pressed["4"], "true");
  press('[data-action="set-still-watching-after"][data-episodes="6"]');
  assert.equal(getSettings().stillWatchingAfterEpisodes, 6);
  assert.equal(choiceGroup("set-still-watching-after").pressed["6"], "true");
  press('[data-action="toggle-still-watching"]');
  assert.equal(getSettings().stillWatchingPrompt, false);
  assert.equal(find('[data-action="toggle-still-watching"]').getAttribute("aria-checked"), "false");
  assert.equal(find('[data-action="set-still-watching-after"]'), null, "no count to choose with the prompt off");
});

test("every other choice group on the screen marks the choice that is on for a screen reader", () => {
  const groups = page.querySelectorAll(".segmented");
  assert.ok(groups.length > 10);
  for (const group of groups) {
    const states = group.children.map((button) => button.getAttribute("aria-pressed"));
    assert.ok(states.every((value) => value === "true" || value === "false"), group.innerHTML);
    assert.equal(states.filter((value) => value === "true").length, group.querySelectorAll(".seg.selected").length);
  }
});


test("Trakt tells web and desktop users where to connect without offering an unsupported web login", () => {
  const label = find('[data-setting-label="Trakt"]');
  assert.ok(label);
  assert.match(label.textContent, /Settings.*Integrations/);
  assert.match(label.textContent, /Apple.*Android/);
  assert.match(label.textContent, /Android TV.*Trakt & SIMKL/);
  assert.match(label.textContent, /read-only.*badges/i);
  assert.equal(label.parentNode.querySelector("button"), null);
  assert.equal(label.parentNode.querySelector("input"), null);
});
