import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { registerHooks, stripTypeScriptTypes } from "node:module";
import { fileURLToPath } from "node:url";

// Trailer language on the web: the Playback "Trailer language" row the Apple and Android apps share
// (stremiox.trailerLanguage, default empty). Empty keeps today's choice (the audio language, then the browser's
// language, then English); a chosen language wins over both. The web field is trailerLanguage, on this browser only.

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
globalThis.document = {
  documentElement: { dataset: {}, style: { setProperty: () => undefined, removeProperty: () => undefined } },
};
Object.defineProperty(globalThis, "navigator", { value: { language: "es-ES", languages: ["es-ES"] }, configurable: true });

const settings = await import("./settings.ts");
const { userTrailerLang, resolveBackendTrailer } = await import("./trailer.ts");
const { AUTO_SKIP_CHOICES } = await import("./autoSkip.ts");
const { STILL_WATCHING_EPISODE_CHOICES } = await import("./stillWatching.ts");
const { escapeHtml } = await import("./dom.ts");
const { validatePlaybackPatch, hostSettingField } = await import("./nativeHostEdits.ts");
const { mergeWebappSettingsIntoProfile, mergeWebappSettingsPatchIntoProfile, settingsPatchFromDoc } = await import("./syncSettings.ts");

/** A slice of the real Settings screen source, from `start` up to (not including) `end`. */
function viewPart(start, end) {
  const source = readFileSync(new URL("../views/settings.ts", import.meta.url), "utf8");
  const offset = source.indexOf(start), limit = source.indexOf(end, offset);
  assert.ok(offset >= 0 && limit > offset, `extraction markers remain exact: ${start}`);
  return source.slice(offset, limit);
}

test("opaque, mismatched and live IDs stay out of trailer requests", async t => {
  const original = globalThis.fetch;
  t.after(() => { globalThis.fetch = original; });
  let requests = 0;
  globalThis.fetch = async () => { requests++; return Response.json({}); };
  for (const [id, type] of [["private:opaque", "movie"], ["tmdb:tv:42", "movie"],
    ["tt0000000", "series"], ["tt1234567", "channel"], ["tt1234567:1:2", "series"]]) {
    assert.equal(await resolveBackendTrailer(id, type, "en"), null);
  }
  assert.equal(requests, 0);
});

test("trailer language starts empty and keeps only a language the web offers", () => {
  assert.equal(settings.getSettings().trailerLanguage, "");
  const base = settings.getSettings();
  for (const code of settings.TRAILER_LANGUAGE_IDS) {
    assert.equal(settings.canonicalizeSettings({ ...base, trailerLanguage: code }).trailerLanguage, code);
  }
  for (const junk of [undefined, null, 7, "xx", "fil", "EN", "<script>", "en-US-x"]) {
    assert.equal(settings.canonicalizeSettings({ ...base, trailerLanguage: junk }).trailerLanguage, "", String(junk));
  }
});

test("the offered languages are the ones the Audio language row offers", () => {
  const langs = Function(stripTypeScriptTypes(viewPart("const LANGS", "const SKIP_STEPS"), { mode: "strip" }) + ";return LANGS;")();
  assert.deepEqual([...settings.TRAILER_LANGUAGE_IDS], langs.map((l) => l.code).filter(Boolean));
});

test("a chosen trailer language wins; empty keeps the audio language, then the browser's", () => {
  assert.equal(userTrailerLang("de", "fr"), "fr");
  assert.equal(userTrailerLang("", "ja"), "ja");
  assert.equal(userTrailerLang("de", ""), "de");
  assert.equal(userTrailerLang("", ""), "es");
  assert.equal(userTrailerLang(undefined, ""), "es");
});

test("without a second argument the trailer language comes from the saved setting", () => {
  settings.updateSettings({ trailerLanguage: "" });
  assert.equal(userTrailerLang("de"), "de");
  settings.updateSettings({ trailerLanguage: "it" });
  try {
    assert.equal(userTrailerLang("de"), "it");
  } finally {
    settings.updateSettings({ trailerLanguage: "" });
  }
});

test("trailer language never reaches the account", () => {
  const chosen = { ...settings.getSettings(), trailerLanguage: "ko" };
  assert.throws(() => validatePlaybackPatch({ trailerLanguage: "ko" }));
  assert.equal(hostSettingField("trailerLanguage"), null);
  assert.doesNotMatch(JSON.stringify(mergeWebappSettingsIntoProfile({}, chosen)), /trailerLanguage/);
  assert.deepEqual(mergeWebappSettingsPatchIntoProfile({}, chosen, ["trailerLanguage"]), { playback: {} });
  const doc = { vortx: { updatedAt: 1, profiles: [{ id: "p1", main: true, settings: { playback: { trailerLanguage: "ko", audioLang: "fr" } } }] } };
  const patch = settingsPatchFromDoc(doc);
  assert.equal(patch.audioLang, "fr");
  assert.equal("trailerLanguage" in patch, false);
  for (const file of ["./account.ts", "./syncSettings.ts", "./nativeHostEdits.ts"]) {
    assert.equal(readFileSync(new URL(file, import.meta.url), "utf8").includes("trailerLanguage"), false, file);
  }
});

const viewSource = (parts) => stripTypeScriptTypes(parts.join("\n").replace(/^export /gm, ""), { mode: "strip" });

test("Playback shows a labelled Trailer language choice with Automatic first and the saved one selected", () => {
  const playbackSection = Function("activeProfile", "previewRow", "escapeHtml", "TIME_LABEL_COPY", "HOLD_SPEED_CHOICES", "holdPill", "AUTO_SKIP_CHOICES", "STILL_WATCHING_EPISODE_CHOICES", viewSource([
    viewPart("const LANGS", "const SKIP_STEPS"),
    viewPart("const SKIP_STEPS", "const MAX_QUALITY_OPTS"),
    viewPart("function group(", "function row("),
    viewPart("function row(", "function profilesSection("),
    "const previewSettings = null;",
    viewPart("function previewTuning(", "function previewRow("),
    viewPart("function playbackSection(", "function notificationsSection("),
    viewPart("function segmented(", "function toggle("),
    viewPart("function toggle(", "/** A -/+ stepper"),
  ]) + ";return playbackSection;")(() => ({}), () => "", escapeHtml, { SETTING_TIME_LABEL: "Time", SETTING_TIME_LABEL_DESCRIPTION: "", MODE_TOTAL: "Total",
    MODE_REMAINING: "Left", MODE_ENDS_AT: "Ends", SETTING_CLOCK: "Clock", SETTING_CLOCK_DESCRIPTION: "", SETTING_HOLD_SPEED: "Hold",
    SETTING_HOLD_SPEED_DESCRIPTION: "" }, [2], () => ({ text: "2x" }), AUTO_SKIP_CHOICES, STILL_WATCHING_EPISODE_CHOICES);
  const markup = playbackSection(false, 10, 0, true, { ...settings.getSettings(), trailerLanguage: "ja" });
  const select = markup.slice(markup.indexOf('<select class="settings-select" id="trailer-lang"'), markup.indexOf("</select>", markup.indexOf('id="trailer-lang"')));
  assert.match(select, /data-select="trailer-lang"/);
  assert.match(select, /aria-label="Trailer language"/);
  assert.match(select, /^[^]*?<option value="">Automatic<\/option>/);
  assert.match(select, /<option value="ja" selected>Japanese<\/option>/);
  assert.equal((select.match(/ selected>/g) ?? []).length, 1);
  assert.match(markup, /<span>Trailer language<\/span>/);
});

test("trailer preview controls expose the selected delay, framing and focal position to a remote", () => {
  const render = Function("row", "segmented", viewSource([
    viewPart("function trailerPresentationRows(", "function trailerLanguageRow("),
  ]) + ";return trailerPresentationRows;")((_, content) => content,
    (items, action, key, label) => JSON.stringify([action, key, label, items.filter(item => item.on).map(item => item.value)]) + "\n");
  const groups = render({ trailerDelay: 3, trailerFraming: "zoom", trailerFocus: "bottom" }).trim().split("\n").map(JSON.parse);
  assert.deepEqual(groups, [
    ["set-trailer-delay", "delay", "Trailer delay", ["3"]],
    ["set-trailer-framing", "framing", "Trailer framing", ["zoom"]],
    ["set-trailer-focus", "focus", "Trailer focal point", ["bottom"]],
  ]);
});
