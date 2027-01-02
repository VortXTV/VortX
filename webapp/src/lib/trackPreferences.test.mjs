import test from "node:test";
import assert from "node:assert/strict";
import { Storage } from "./auth-adoption.fixtures.mjs";
import { trackEditor, titleTracks, trackPlan } from "./trackPreferences.ts";
import { languagePick, trackLanguage } from "./subtitleLanguageFilter.ts";

test("full tags, script compatibility, aliases and restrained track labels", () => {
  const pick = (requested, tags, backup) => languagePick(tags.map(language => ({ language })), requested, backup)?.track.language;
  for (const [requested, tags, expected] of [
    ["pt-BR", ["pt", "por-PT", "pob"], "pob"],
    ["fr_CA", ["fr-FR", "fr", "fre_CA"], "fre_CA"],
    ["es-419", ["es-ES", "spa", "spa_419"], "spa_419"],
    ["es-419", ["es-ES", "spa"], "spa"],
    ["zh-Hant", ["zh-Hans", "zh", "zh-Hant-HK"], "zh-Hant-HK"],
    ["zh-Hant", ["zh-Hans", "zh-CN", "zh-TW"], "zh-TW"],
    ["zh-Hant", ["zh-Hans", "zh-CN"], undefined],
    ["sr-Latn", ["sr-Cyrl", "srp-Latn-RS"], "srp-Latn-RS"],
    ["en-GB", ["eng-US", "en", "fr"], "en"],
    ["es-MX", ["es-ES", "en"], "es-ES"],
    ["pt", ["unknown", "und", ""], undefined],
  ]) assert.equal(pick(requested, tags), expected, requested + " " + tags);
  assert.equal(pick("zh-Hant", ["zh-Hans", "en"], "en"), "en");
  assert.equal(pick("zh-Hant", ["zh-Hans", "en"], "zh-Hans"), "zh-Hans");
  for (const [tag, label, expected] of [
    ["por", "Portuguese (Brazil)", "pt-br"], ["pt-PT", "Portuguese (Brazil)", "pt-pt"],
    ["es", "Spanish (Latin America)", "es-419"], ["zh", "Traditional Chinese", "zh-hant"],
    ["und", "French (Canada)", "fr-ca"], ["en", "French (Canada)", "en"],
    ["en", "UK road trip", "en"], ["zh", "https://media.invalid/zh-Hant", "zh"],
    ["en", "English [US] / English [UK]", "en"],
  ]) assert.equal(trackLanguage(tag, label), expected, tag + " " + label);
});

test("a short rewind borrows captions by default without changing the dialogue language or a saved Off", () => {
  globalThis.localStorage = new Storage();
  let live = true;
  const viewer = { key: "viewer", current: () => live };
  const initial = trackEditor(viewer);
  assert.equal(initial.rewind(), true);
  assert.equal(localStorage.getItem(viewer.key), null);
  assert.equal(initial.save("rewindCaptions", "off"), true);
  assert.equal(trackEditor(viewer).rewind(), false);
  assert.equal(initial.save("audioVariant", "en-GB"), true);
  assert.equal(trackEditor(viewer).rewind(), false);
  assert.equal(trackEditor({ ...viewer, key: "other" }).rewind(), true);
  localStorage.setItem(viewer.key, JSON.stringify({ subtitleVariant: "fr-CA" }));
  assert.equal(initial.rewind(), undefined);
  assert.equal(trackEditor(viewer).rewind(), true, "an unrelated dialect is not an opt-out");
  localStorage.setItem(viewer.key, JSON.stringify({ rewindCaptions: 1 }));
  assert.equal(trackEditor(viewer), null);
  live = false;
  assert.equal(trackEditor(viewer), null);
});

test("the profile editor rejects stale writes and keeps only approved local choices", () => {
  globalThis.localStorage = new Storage();
  let live = true;
  const viewer = { key: "device-test", current: () => live };
  const editor = trackEditor(viewer), stale = trackEditor(viewer);
  assert.ok(editor.save("audioVariant", "pt-BR"));
  assert.ok(editor.save("subtitleFallback", "zh-Hant"));
  assert.ok(editor.save("animeMode", "always"));
  assert.equal(stale.save("sdh", "prefer"), false);
  for (const [key, value] of [["sdh", "true"], ["animeMode", 1], ["audioVariant", "en?private"], ["raw", "a"]]) {
    assert.equal(editor.save(key, value), false);
  }
  const settings = { audioLang: "pt", subtitleLang: "ja", subtitleFallbackLang: "de", subtitlesMode: "off" };
  const plan = trackPlan(settings, editor.values);
  assert.equal(plan.audioLang, "pt-BR");
  assert.equal(plan.subtitleFallbackLang, "zh-Hant");
  assert.equal(plan.subtitlesMode, "off");
  assert.equal(trackPlan({ ...settings, audioLang: "es" }, editor.values).audioLang, "es");
  assert.equal(trackPlan(settings, editor.values, titleTracks({ type: "movie", genres: ["anime"] })).subtitlesMode, "always");
  live = false;
  assert.equal(editor.save("sdh", "avoid"), false);
  assert.equal(trackEditor(viewer), null);
  assert.equal(trackEditor(null), null);
  assert.deepEqual([...localStorage.values.keys()], ["device-test"]);
});

test("only explicit anime and trustworthy original-language evidence affect a title", () => {
  for (const id of ["anilist:32", "kitsu:1", "mal:43", "anidb:123"]) {
    assert.equal(titleTracks({ id, type: "series" }).anime, true);
  }
  for (const meta of [{ type: "movie", name: "Anime", genres: ["Animation"] },
    { type: "movie", id: "anilist:32-other" }, { type: "tv", genres: ["Anime"] },
    { type: "series", genres: ["Japanese anime covers"], country: "JP" }]) assert.equal(titleTracks(meta).anime, false);
  assert.equal(titleTracks({ type: "movie", original_language: "fr-CA" }).original, "fr-CA");
  assert.equal(titleTracks({ type: "movie", originalLanguage: "ja", original_language: "fr" }).original, "");
  assert.equal(titleTracks({ type: "movie", language: "en" }).original, "");
});

test("a trusted add-on language label may refine a neutral tag without forwarding arbitrary text", async () => {
  const { keepSubtitleTracks } = await import("./addon.ts");
  const result = keepSubtitleTracks([
    { lang: "por", label: "Portuguese (Brazil)", url: "https://example.test/a" },
    { lang: "pt-PT", label: "Portuguese (Brazil)", url: "https://example.test/b" },
    { lang: "por", label: "Secret release pt-BR", url: "https://example.test/c" },
  ]);
  assert.deepEqual(result.map(row => row.lang.toLowerCase()), ["pt-br", "pt-pt", "por"]);
  assert.doesNotMatch(JSON.stringify(result), /secret release/i);
});

test("bounded SDH label hints respect negation and never forward the raw label", async () => {
  const { sdhCaption } = await import("./subtitleLanguageFilter.ts");
  const { keepSubtitleTracks } = await import("./addon.ts");
  for (const label of ["non-SDH", "English (Not hearing impaired)", "CC off", "NO CC", "SDH-free"]) {
    assert.equal(sdhCaption({ label }), false, label);
    assert.equal(sdhCaption({ label, sdh: true }), true, label);
  }
  const rows = keepSubtitleTracks(["English [SDH]", "private label · Non-SDH", "Private label CC"]
    .map((label, i) => ({ label, lang: "en", url: "https://example.test/" + i })));
  assert.deepEqual(rows.map(row => row.label), ["EN 1 · SDH", "EN 2", "EN 3 · SDH"]);
});
