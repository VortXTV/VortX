import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { registerHooks, stripTypeScriptTypes } from "node:module";
import { fileURLToPath } from "node:url";

// Subtitle brightness on the web: the Subtitle Style "Brightness" row the Apple and Android apps share
// (stremiox.sub.brightness, levels 100, 80, 60 and 40 percent, default 100). It dims the chosen colour without
// changing its hue. The web field is subBrightness, the name the apps' playback preferences use. It stays on this
// browser: the account's playback parser rejects keys it does not know.

registerHooks({
  resolve(specifier, context, next) {
    if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
      const candidate = new URL(specifier + ".ts", context.parentURL);
      if (existsSync(fileURLToPath(candidate))) return { url: candidate.href, shortCircuit: true };
    }
    return next(specifier, context);
  },
});

const store = new Map();
globalThis.localStorage = {
  getItem: (k) => (store.has(k) ? store.get(k) : null),
  setItem: (k, v) => store.set(k, String(v)),
  removeItem: (k) => store.delete(k),
  clear: () => store.clear(),
};
const cssVars = new Map();
globalThis.document = {
  documentElement: {
    dataset: {},
    style: { setProperty: (k, v) => cssVars.set(k, v), removeProperty: (k) => cssVars.delete(k) },
  },
};

const settings = await import("./settings.ts");
const { escapeHtml } = await import("./dom.ts");
const { validatePlaybackPatch, hostSettingField } = await import("./nativeHostEdits.ts");
const { mergeWebappSettingsIntoProfile, mergeWebappSettingsPatchIntoProfile, settingsPatchFromDoc } = await import("./syncSettings.ts");
const SETTINGS_KEY = "vortx.web.settings.v1";

test("brightness carries the shared levels and starts at full", () => {
  assert.deepEqual([...settings.SUB_BRIGHTNESS_IDS], ["100", "80", "60", "40"]);
  assert.equal(settings.getSettings().subBrightness, "100");
});

test("a known level is kept and anything else reads as full brightness, never darker", () => {
  const base = settings.getSettings();
  for (const id of ["100", "80", "60", "40"]) assert.equal(settings.canonicalizeSettings({ ...base, subBrightness: id }).subBrightness, id);
  for (const junk of [undefined, null, "", "50", 80, "0", "<b>", true]) {
    assert.equal(settings.canonicalizeSettings({ ...base, subBrightness: junk }).subBrightness, "100", String(junk));
  }
});

test("dimming scales each channel and keeps the hue, like the apps' dimmedHex", () => {
  assert.equal(settings.dimmedHex("#ffffff", 1), "#ffffff");
  assert.equal(settings.dimmedHex("#ffffff", 0.8), "#cccccc");
  assert.equal(settings.dimmedHex("#ffff00", 0.6), "#999900");
  assert.equal(settings.dimmedHex("#B3B3B3", 0.4), "#484848");
  assert.equal(settings.dimmedHex("#ffffff", 2), "#ffffff", "a factor above one never brightens");
  assert.equal(settings.dimmedHex("#ffffff", -1), "#000000", "a negative factor floors at black");
  assert.equal(settings.dimmedHex("white", 0.5), "white", "a malformed colour is returned unchanged");
});

test("the player's subtitle colour is the chosen preset at the chosen brightness", () => {
  const base = settings.getSettings();
  settings.applySettings({ ...base, subtitleColor: "white", subBrightness: "100" });
  assert.equal(cssVars.get("--sub-color"), "#ffffff", "full brightness leaves the preset untouched");
  settings.applySettings({ ...base, subtitleColor: "yellow", subBrightness: "60" });
  assert.equal(cssVars.get("--sub-color"), "#999900");
  settings.applySettings({ ...base, subtitleColor: "grey", subBrightness: "40" });
  assert.equal(cssVars.get("--sub-color"), "#484848");
});

test("a stored level survives a reload", async () => {
  try {
    store.set(SETTINGS_KEY, JSON.stringify({ subBrightness: "60" }));
    const fresh = await import("./settings.ts?brightness=reload");
    assert.equal(fresh.getSettings().subBrightness, "60");
  } finally {
    store.delete(SETTINGS_KEY);
  }
});

test("brightness never reaches the account: not a playback edit, not a host setting, never written up or read down", () => {
  const chosen = { ...settings.getSettings(), subBrightness: "40" };
  assert.throws(() => validatePlaybackPatch({ subBrightness: "40" }));
  assert.equal(hostSettingField("subBrightness"), null);
  assert.doesNotMatch(JSON.stringify(mergeWebappSettingsIntoProfile({}, chosen)), /subBrightness/);
  assert.deepEqual(mergeWebappSettingsPatchIntoProfile({}, chosen, ["subBrightness"]), { playback: {} });
  const doc = { vortx: { updatedAt: 1, profiles: [{ id: "p1", main: true, settings: { playback: { subBrightness: "40", audioLang: "fr" } } }] } };
  const patch = settingsPatchFromDoc(doc);
  assert.equal(patch.audioLang, "fr");
  assert.equal("subBrightness" in patch, false);
  for (const file of ["./account.ts", "./syncSettings.ts"]) {
    assert.equal(readFileSync(new URL(file, import.meta.url), "utf8").includes("subBrightness"), false, file);
  }
});

/** A slice of the real Settings screen source, from `start` up to (not including) `end`. */
function viewPart(start, end) {
  const source = readFileSync(new URL("../views/settings.ts", import.meta.url), "utf8");
  const offset = source.indexOf(start), limit = source.indexOf(end, offset);
  assert.ok(offset >= 0 && limit > offset, `extraction markers remain exact: ${start}`);
  return source.slice(offset, limit);
}

test("Subtitle Style shows a Brightness row with the four levels and the saved one selected", () => {
  const source = stripTypeScriptTypes([
    viewPart("const SUB_SIZES", "const SOURCE_LABELS"),
    viewPart("function group(", "function row("),
    viewPart("function row(", "function profilesSection("),
    viewPart("function subtitleStyleSection(", "/** Game controller"),
    viewPart("function segmented(", "function toggle("),
    viewPart("/** A -/+ stepper", "/** A text field"),
  ].join("\n"), { mode: "strip" });
  const render = Function("escapeHtml", "SUB_COLORS", "SUB_MIN", "SUB_MAX", "SUB_BRIGHTNESS_IDS",
    source + ";return subtitleStyleSection;")(escapeHtml, settings.SUB_COLORS, settings.SUB_MIN, settings.SUB_MAX, settings.SUB_BRIGHTNESS_IDS);
  const html = render(1, "modern", "white", "outline", "60");
  assert.match(html, /Brightness/);
  for (const id of ["100", "80", "60", "40"]) assert.match(html, new RegExp(`data-action="set-sub-brightness" data-brightness="${id}">${id}%<`));
  assert.match(html, /class="seg selected" aria-pressed="true" data-action="set-sub-brightness" data-brightness="60"/);
  assert.equal((html.match(/seg selected" aria-pressed="true" data-action="set-sub-brightness"/g) ?? []).length, 1);
  assert.match(html, /<div class="segmented" role="group" aria-label="Brightness"><button class="seg" aria-pressed="false" data-action="set-sub-brightness"/);
});
