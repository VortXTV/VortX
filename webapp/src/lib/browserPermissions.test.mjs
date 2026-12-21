import { test } from "node:test";
import assert from "node:assert/strict";
import { Storage } from "./auth-adoption.fixtures.mjs";

globalThis.localStorage = new Storage();
globalThis.sessionStorage = new Storage();
globalThis.window = new EventTarget();
globalThis.document = Object.assign(new EventTarget(), {
  documentElement: { dataset: {}, style: { setProperty() {}, removeProperty() {} } },
});
globalThis.matchMedia = () => ({ matches: false });
globalThis.fetch = async () => { throw new Error("Unexpected network request"); };

const choices = enabled => ({
  onlineSkipSuggestions: enabled, trailerAutoplayAllowed: enabled, trailerAutoplaySound: enabled,
});
const key = "vortx.web.settings.v1";
const look = { accentID: "vortx", background: "warm", audioLang: "en", subtitleLang: "en", subtitlesMode: "always" };
localStorage.setItem("vortx.web.profiles.v1", JSON.stringify([
  { id: "owner", name: "Owner", avatar: "🦊", look },
  { id: "other", name: "Other", avatar: "🐼", look: { ...look, audioLang: "fr", ...choices(true) } },
]));
localStorage.setItem("vortx.web.activeProfile.v1", "owner");

const { updateSettings, getSettings } = await import("./settings.ts");
const { setActiveProfile } = await import("./profiles.ts");
const { applySyncDoc } = await import("./account.ts");
function assertChoices(enabled) {
  const saved = JSON.parse(localStorage.getItem(key));
  for (const name of Object.keys(choices(enabled))) {
    assert.equal(getSettings()[name], enabled, name);
    assert.equal(saved[name], enabled, name);
  }
}

test("applying an old account snapshot cannot restore or revoke browser permissions", () => {
  for (const enabled of [false, true]) {
    updateSettings(choices(!enabled));
    // Another tab changed these after the owner snapshot was captured. The event is still queued.
    localStorage.setItem(key, JSON.stringify({ ...getSettings(), ...choices(enabled) }));
    assert.equal(applySyncDoc({}), true);
    assertChoices(enabled);
  }
});

test("a profile look can select its language but cannot opt into browser permissions", () => {
  updateSettings(choices(false));
  setActiveProfile("other");
  assert.equal(getSettings().audioLang, "fr");
  assertChoices(false);
});

test("a permission event after another tab switches profiles never saves the stale profile look", async t => {
  const { onSettingsChange } = await import("./settings.ts");
  const active = "vortx.web.activeProfile.v1";
  const roster = "vortx.web.profiles.v1";
  setActiveProfile("owner");
  updateSettings({ ...choices(true), audioLang: "en" });
  const storedProfiles = localStorage.getItem(roster);
  assert.equal(JSON.parse(storedProfiles).find(row => row.id === "other").look.audioLang, "fr");
  const changes = [];
  t.after(onSettingsChange(next => changes.push(next)));
  const newValue = JSON.stringify({ ...getSettings(), ...choices(false), audioLang: "fr", accentID: "ocean" });
  localStorage.setItem(active, "other");
  localStorage.setItem(key, newValue);
  const writes = localStorage.writes.length;
  window.dispatchEvent(Object.assign(new Event("storage"), { storageArea: localStorage, key, newValue }));
  assertChoices(false);
  assert.equal(getSettings().audioLang, "en", "permission refresh does not replace the mounted look");
  assert.equal(localStorage.getItem(roster), storedProfiles, "the new viewer retains their own language and appearance");
  assert.deepEqual(localStorage.writes.slice(writes), [], "no profile, intent or settings writes");
  assert.deepEqual(changes, [], "remote permissions are not local edits");
});
