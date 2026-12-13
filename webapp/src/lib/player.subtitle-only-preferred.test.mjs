import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { registerHooks, stripTypeScriptTypes } from "node:module";
import { fileURLToPath } from "node:url";

// "Only show subtitles in my languages" on the web: the Audio & Subtitles switch the Apple and Android apps share
// (stremiox.tracks.subOnlyPreferred, default off). When on, the player lists only the add-on subtitle files in the
// subtitle language; a file that names no language always stays, and the viewer's own files are never filtered.
// The web field is subOnlyPreferred, on this browser only.

registerHooks({
  resolve(specifier, context, next) {
    if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
      const candidate = new URL(specifier + ".ts", context.parentURL);
      if (existsSync(fileURLToPath(candidate))) return { url: candidate.href, shortCircuit: true };
    }
    return next(specifier, context);
  },
});

const SETTINGS_KEY = "vortx.web.settings.v1";
const store = new Map();
globalThis.localStorage = {
  getItem: (k) => (store.has(k) ? store.get(k) : null),
  setItem: (k, v) => store.set(k, String(v)),
  removeItem: (k) => store.delete(k),
  clear: () => store.clear(),
};
globalThis.document = {
  documentElement: { dataset: {}, style: { setProperty: () => undefined, removeProperty: () => undefined } },
};

const { keepingPreferredSubtitleLanguages } = await import("./subtitleLanguageFilter.ts");
const settings = await import("./settings.ts");
const player = await import("./player.ts");
const { escapeHtml } = await import("./dom.ts");
const { validatePlaybackPatch, hostSettingField } = await import("./nativeHostEdits.ts");
const { mergeWebappSettingsIntoProfile, mergeWebappSettingsPatchIntoProfile, settingsPatchFromDoc } = await import("./syncSettings.ts");

const langOf = (sub) => sub.lang;
const files = (...langs) => langs.map((lang, i) => ({ id: String(i), url: `https://example.test/${i}.vtt`, lang }));

test("off, or with no subtitle language, every file stays", () => {
  const all = files("en", "fr", "de");
  assert.deepEqual(keepingPreferredSubtitleLanguages(all, "fr", false, langOf), all);
  assert.deepEqual(keepingPreferredSubtitleLanguages(all, "", true, langOf), all);
});

test("on, only files in the subtitle language stay, whatever spelling the add-on uses", () => {
  const all = files("en", "fr", "fre", "fra", "FR-ca", "French", "eng", "de", "spa");
  const kept = keepingPreferredSubtitleLanguages(all, "fr", true, langOf).map(langOf);
  assert.deepEqual(kept, ["fr", "fre", "fra", "FR-ca", "French"]);
  assert.deepEqual(keepingPreferredSubtitleLanguages(files("zh", "chi", "zho", "ja"), "zh", true, langOf).map(langOf), ["zh", "chi", "zho"]);
});

test("a file that names no language always stays, so the list is never emptied by a missing tag", () => {
  const all = files("", " ", "und", "Unknown", "en");
  assert.deepEqual(keepingPreferredSubtitleLanguages(all, "fr", true, langOf).map(langOf), ["", " ", "und", "Unknown"]);
});

test("the switch starts off, keeps a real true or false, and reads anything else as off", () => {
  assert.equal(settings.getSettings().subOnlyPreferred, false);
  const base = settings.getSettings();
  assert.equal(settings.canonicalizeSettings({ ...base, subOnlyPreferred: true }).subOnlyPreferred, true);
  for (const junk of [undefined, "true", 1, null]) assert.equal(settings.canonicalizeSettings({ ...base, subOnlyPreferred: junk }).subOnlyPreferred, false);
});

test("the player lists the add-on files through the switch and the saved subtitle language", () => {
  const listed = player.__playerTestHooks.listedSubtitles;
  assert.equal(typeof listed, "function");
  const all = files("en", "fr", "");
  settings.updateSettings({ subtitleLang: "fr", subOnlyPreferred: false });
  assert.deepEqual(listed(all), all);
  settings.updateSettings({ subOnlyPreferred: true });
  assert.deepEqual(listed(all).map(langOf), ["fr", ""]);
  settings.updateSettings({ subtitleLang: "", subOnlyPreferred: true });
  assert.deepEqual(listed(all), all, "no subtitle language chosen: nothing to filter by");
  settings.updateSettings({ subOnlyPreferred: false });
});

test("the player passes the listed files, not the raw list, to the subtitle attach", () => {
  const source = readFileSync(new URL("./player.ts", import.meta.url), "utf8");
  assert.match(source, /await addSubtitleTracks\(vid, listedSubtitles\(subs\), /);
});

test("the switch never reaches the account", () => {
  const chosen = { ...settings.getSettings(), subOnlyPreferred: true };
  assert.throws(() => validatePlaybackPatch({ subOnlyPreferred: true }));
  assert.equal(hostSettingField("subOnlyPreferred"), null);
  assert.doesNotMatch(JSON.stringify(mergeWebappSettingsIntoProfile({}, chosen)), /subOnlyPreferred/);
  assert.deepEqual(mergeWebappSettingsPatchIntoProfile({}, chosen, ["subOnlyPreferred"]), { playback: {} });
  const doc = { vortx: { updatedAt: 1, profiles: [{ id: "p1", main: true, settings: { playback: { subOnlyPreferred: true, audioLang: "fr" } } }] } };
  const patch = settingsPatchFromDoc(doc);
  assert.equal(patch.audioLang, "fr");
  assert.equal("subOnlyPreferred" in patch, false);
  for (const file of ["./account.ts", "./syncSettings.ts", "./nativeHostEdits.ts"]) {
    assert.equal(readFileSync(new URL(file, import.meta.url), "utf8").includes("subOnlyPreferred"), false, file);
  }
  store.delete(SETTINGS_KEY);
});

/** A slice of the real Settings screen source, from `start` up to (not including) `end`. */
function viewPart(start, end) {
  const source = readFileSync(new URL("../views/settings.ts", import.meta.url), "utf8");
  const offset = source.indexOf(start), limit = source.indexOf(end, offset);
  assert.ok(offset >= 0 && limit > offset, `extraction markers remain exact: ${start}`);
  return source.slice(offset, limit);
}

test("Audio & Subtitles shows the switch with its state and a spoken name", () => {
  const source = stripTypeScriptTypes([
    viewPart("const LANGS", "const SKIP_STEPS"),
    viewPart("function group(", "function row("),
    viewPart("function row(", "function profilesSection("),
    viewPart("function audioSubtitlesSection(", "function subtitleStyleSection("),
    viewPart("function segmented(", "function toggle("),
    viewPart("function toggle(", "/** A -/+ stepper"),
    viewPart("function langSelect(", "/** The source-type priority list"),
  ].join("\n"), { mode: "strip" });
  const render = Function("escapeHtml", "TIMING_COPY", source + ";return audioSubtitlesSection;")(
    escapeHtml, { S_NAME: "Automatic subtitle timing", S_DESCRIPTION: "", S_WEB_EXTRA: "" });
  for (const on of [true, false]) {
    const html = render("en", "fr", "always", true, on);
    const at = html.indexOf("<span>Only show subtitles in my languages</span>");
    assert.ok(at >= 0, "the row is shown");
    const rowHtml = html.slice(at, html.indexOf('<div class="settings-row">', at));
    assert.match(rowHtml, /data-action="toggle-sub-only-preferred"/);
    assert.match(rowHtml, new RegExp(`aria-checked="${on}"`));
    assert.match(rowHtml, /aria-label="Only show subtitles in my languages"/);
  }
});

test("two independent local backup pickers offer None, restore the selection and stay out of account settings", () => {
  const source = stripTypeScriptTypes([
    viewPart("const LANGS", "const SKIP_STEPS"),
    viewPart("function group(", "function row("), viewPart("function row(", "function profilesSection("),
    viewPart("function audioSubtitlesSection(", "function subtitleStyleSection("),
    viewPart("function segmented(", "function toggle("), viewPart("function toggle(", "/** A -/+ stepper"),
    viewPart("function langSelect(", "/** The source-type priority list"),
    viewPart("function wireSettings(", "function setBackupStatus("),
  ].join("\n"), { mode: "strip" });
  const { render, wire } = Function("escapeHtml", "TIMING_COPY", "updateSettings", source +
    ";return {render:audioSubtitlesSection, wire:wireSettings};")(escapeHtml, { S_NAME: "Timing", S_DESCRIPTION: "", S_WEB_EXTRA: "" }, settings.updateSettings);
  const html = render("en", "fr", "always", true, true, "ja", "hi");
  const controls = [];
  for (const [id, code] of [["audio-fallback", "ja"], ["subtitle-fallback", "hi"]]) {
    const menu = html.match(new RegExp('<select[^>]+id="' + id + '"[^>]*>(.*?)</select>'))?.[1];
    assert.ok(menu, id);
    assert.match(menu, /value="">None/);
    assert.ok(menu.includes('value="' + code + '" selected'));
    controls.push(Object.assign(new EventTarget(), { dataset: { select: id }, value: code, isConnected: true }));
  }
  wire({ querySelectorAll: selector => selector === "select[data-select]" ? controls : [], querySelector: () => null });
  for (const control of controls) control.dispatchEvent(new Event("change"));
  const chosen = settings.getSettings();
  assert.equal(chosen.audioFallbackLang, "ja");
  assert.equal(chosen.subtitleFallbackLang, "hi");
  for (const field of ["audioFallbackLang", "subtitleFallbackLang"]) {
    assert.equal(hostSettingField(field), null);
    assert.throws(() => validatePlaybackPatch({ [field]: "en" }));
    assert.equal(settings.canonicalizeSettings({ ...chosen, [field]: [] })[field], "");
  }
  assert.doesNotMatch(JSON.stringify(mergeWebappSettingsIntoProfile({}, chosen)), /FallbackLang/);
});

test("a second subtitle language keeps its aliases, unknown files and a stable unique list", () => {
  const all = files("en", "fr", "de", "fre", "und", "", "Hindi", "hi-IN");
  const listed = player.__playerTestHooks.listedSubtitles;
  settings.updateSettings({ subtitleLang: "fr", subtitleFallbackLang: "hi", subOnlyPreferred: true });
  assert.deepEqual(listed(all).map(langOf), ["fr", "fre", "und", "", "Hindi", "hi-IN"]);
  settings.updateSettings({ subtitleFallbackLang: "fr" });
  assert.deepEqual(listed(all).map(langOf), ["fr", "fre", "und", ""]);
  settings.updateSettings({ subtitleLang: "", subtitleFallbackLang: "hi" });
  assert.deepEqual(listed(all), all);
});
