import test from "node:test";
import { setMaxListeners } from "node:events";
import assert from "node:assert/strict";
import { Storage } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent } from "./fixtures/fakeDom.mjs";

globalThis.HTMLElement = class {};
globalThis.document = createFakeDom({ Base: HTMLElement }).document;
document.documentElement.style = { setProperty() {}, removeProperty() {} };
globalThis.window = new EventTarget();
setMaxListeners(32, window); // The mounted settings view listens for changes across multiple profile modules.
globalThis.sessionStorage = new Storage();
globalThis.localStorage = new Storage();
globalThis.fetch = () => { throw new Error("Unexpected request"); };
const values = localStorage.values;
const { renderSettings } = await import("../views/settings.ts");
const { getSettings, updateSettings } = await import("./settings.ts");
const profiles = await import("./profiles.ts");
const host = document.createElement("main");
document.body.appendChild(host);
const get = selector => host.querySelector(selector);
profiles.setActiveProfile(profiles.profiles()[0].id);

test("TV language controls store variants, SDH and anime per viewer while the shared language stays a base code", async t => {
  document.documentElement.classList.add("tv");
  renderSettings(host);
  const viewer = profiles.activeProfileId();
  const saved = getSettings().audioLang;
  const choose = (id, value) => {
    const control = get("#" + id);
    assert.ok(control?.getAttribute("aria-label"), id);
    assert.ok(control.querySelector('option[value="' + value + '"]'), id + " " + value);
    control.focus();
    control.value = value;
    control.dispatchEvent(new FakeEvent("change", { bubbles: true }));
    assert.equal(document.activeElement, control);
  };
  choose("audio-lang", "pt-BR");
  choose("subtitle-fallback", "zh-Hant");
  choose("anime-audio", "ja");
  choose("anime-subtitle", "en-GB");
  choose("anime-mode", "always");
  choose("caption-sdh", "prefer");
  assert.equal(getSettings().audioLang, "pt");
  assert.doesNotMatch(values.get("vortx.web.settings.v1"), /pt-BR|zh-Hant|animeAudio|animeMode|caption-sdh/);
  renderSettings(host);
  for (const [id, value] of [["audio-lang", "pt-BR"], ["subtitle-fallback", "zh-Hant"], ["anime-audio", "ja"],
    ["anime-subtitle", "en-GB"], ["anime-mode", "always"], ["caption-sdh", "prefer"]]) {
    assert.ok(get("#" + id).querySelector('option[value="' + value + '"][selected]'), id);
  }
  const old = get("#anime-subtitle");
  const other = profiles.addProfile("Other", "x");
  t.after(() => { profiles.setActiveProfile(viewer); profiles.deleteProfile(other.id); });
  old.value = "de";
  old.dispatchEvent(new FakeEvent("change", { bubbles: true }));
  renderSettings(host);
  assert.ok(get("#anime-subtitle").querySelector('option[value=""][selected]'));
  assert.ok(get("#caption-sdh").querySelector('option[value="auto"][selected]'));
  profiles.setActiveProfile(viewer);
  renderSettings(host);
  assert.ok(get("#anime-subtitle").querySelector('option[value="en-GB"][selected]'));
  for (const id of ["anime-audio", "anime-subtitle", "audio-lang", "subtitle-fallback"]) choose(id, "");
  choose("anime-mode", "profile");
  choose("caption-sdh", "auto");
  updateSettings({ audioLang: saved });
});

test("deleting a profile cannot revive anime opt-in when storage rejects the removal", async t => {
  const { viewerLocal } = await import("./viewerLocal.ts");
  const { trackEditor } = await import("./trackPreferences.ts");
  const main = profiles.activeProfileId();
  const other = profiles.addProfile("Secondary", "x");
  const viewer = viewerLocal("track-preferences");
  const editor = trackEditor(viewer);
  assert.ok(editor?.save("animeMode", "always"));
  assert.equal(viewer.id, other.id);
  profiles.setActiveProfile(main);
  t.after(() => { localStorage.fault = undefined; });
  localStorage.fault = (kind, key) => {
    if (kind === "before-remove" && key === viewer.key) throw new Error("read-only removal");
  };
  profiles.deleteProfile(other.id);
  assert.equal(editor.save("animeMode", "always"), false);
  assert.doesNotMatch(String(localStorage.getItem(viewer.key)), /always/);
});
