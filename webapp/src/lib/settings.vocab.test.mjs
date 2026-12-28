// Drift guard + legacy-shim test for the six SYNCED playback enums.
//
// WHY THIS FILE EXISTS. These six fields are written by the webapp into the account doc and read back RAW by
// the Apple app (syncSettings.mergeWebappSettingsIntoProfile -> doc.profileEdits...playback.* ->
// Profiles.playbackPrefs -> applyPlaybackPrefs -> live UserDefaults). Nothing in either toolchain links the
// two vocabularies: the app's ids are Swift string literals, the webapp's are TS string-literal unions, and
// TypeScript cannot see Swift. So the webapp drifted ("moderate", "on", "shadow", "none", "cyan", "mint",
// "mono") and every shipped web build silently corrupted real accounts, with nothing failing loudly. A
// one-time cleanup does not fix that; only a test that FAILS on the next drift does.
//
// So this exercises the REAL exported helpers (following vault.crypto.test.mjs, which imports vault.ts rather
// than re-implementing it) and PARSES the REAL Swift sources for the app's ids (following
// ExternalSyncToggleSyncTests.testShimMatchesRealEnum). The app is the source of truth in both directions:
// if someone adds a subtitle colour to SubtitleStyle.swift, or renames one, this test fails until the webapp
// follows. It is deliberately NOT a mirrored constant table: a table would drift the same way the code did.
//
// Run: `npm test` (wired into package.json) or `node --test src/lib/settings.vocab.test.mjs`.

import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync, existsSync } from "node:fs";
import { join } from "node:path";
import { registerHooks } from "node:module";
import { fileURLToPath } from "node:url";

// syncSettings.ts imports `./settings` WITHOUT an extension. Vite resolves that; Node's ESM resolver does
// not, so importing the real module would fail on the specifier alone. Teach the resolver the one rule Vite
// applies here (extensionless relative -> .ts) rather than rewriting app source to suit the test runner: the
// source is correct for its bundler, and the test exists to follow the code, not to reshape it.
// (vault.crypto.test.mjs never needed this because vault.ts has no relative imports.)
registerHooks({
  resolve(specifier, context, next) {
    if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
      const candidate = new URL(specifier + ".ts", context.parentURL);
      if (existsSync(fileURLToPath(candidate))) return { url: candidate.href, shortCircuit: true };
    }
    return next(specifier, context);
  },
});

// settings.ts touches localStorage at module scope on first read; stub it BEFORE importing (same reason and
// shape as vault.crypto.test.mjs).
const store = new Map();
globalThis.localStorage = {
  getItem: (k) => (store.has(k) ? store.get(k) : null),
  setItem: (k, v) => store.set(k, String(v)),
  removeItem: (k) => store.delete(k),
  clear: () => store.clear(),
};

const {
  SUB_MODE_IDS,
  SAFETY_IDS,
  SUB_FONT_IDS,
  SUB_COLOR_IDS,
  SUB_EDGE_IDS,
  SUB_MIN,
  SUB_MAX,
  canonSubMode,
  canonSafety,
  canonSubFont,
  canonSubColor,
  canonSubEdge,
  canonSubScale,
  canonicalizeSettings,
  getSettings,
} = await import("./settings.ts");

const { mergeWebappSettingsIntoProfile, settingsPatchFromDoc } = await import("./syncSettings.ts");

// MARK: - The app's vocabulary, read out of the real Swift sources.

const APP = join(import.meta.dirname, "..", "..", "..", "app");
const swift = (p) => readFileSync(join(APP, p), "utf8");
const SUBTITLE_STYLE = swift("Sources/Player/SubtitleStyle.swift");
const TRACK_PREFS = swift("Sources/Player/TrackPreferences.swift");
const SOURCE_PREFS = swift("SourcesShared/SourcePreferences.swift");

/** Ids from a `static let NAME: [(id: String, ...)] = [ ("id", "Label"...), ... ]` table: first string of
 *  each tuple. Anchored to the named declaration so an unrelated array cannot satisfy it. */
function swiftTupleIds(src, name) {
  const decl = new RegExp(`static let ${name}[^=]*=\\s*\\[([\\s\\S]*?)\\n\\s*\\]`).exec(src);
  assert.ok(decl, `could not find SubtitleStyle.${name} - did the declaration move or get renamed?`);
  return [...decl[1].matchAll(/\(\s*"([^"]+)"/g)].map((m) => m[1]);
}

/** Ids from a `static let NAME: [String] = ["a", "b"]` array. */
function swiftStringArray(src, name) {
  const decl = new RegExp(`static let ${name}\\s*:\\s*\\[String\\]\\s*=\\s*\\[([^\\]]*)\\]`).exec(src);
  assert.ok(decl, `could not find ${name} - did the declaration move or get renamed?`);
  return [...decl[1].matchAll(/"([^"]+)"/g)].map((m) => m[1]);
}

/** Case names of a `enum NAME: String, ...` whose cases take the implicit raw value (case x -> "x"). */
function swiftEnumCases(src, name) {
  const decl = new RegExp(`enum ${name}\\s*:\\s*String[^{]*\\{([\\s\\S]*?)\\n\\s{4}\\}`).exec(src);
  assert.ok(decl, `could not find enum ${name} - did the declaration move or get renamed?`);
  return [...decl[1].matchAll(/^\s*case\s+([a-zA-Z]+)\s*(?:\/\/.*)?$/gm)].map((m) => m[1]);
}

test("parser actually found the app's ids (guards against a regex that silently matches nothing)", () => {
  // If a declaration is renamed, the helpers above assert. But a regex that matches an EMPTY list would let
  // every drift check below pass vacuously, so pin the shape: each list is non-empty and contains a value we
  // know is real. This is the test that keeps the other tests honest.
  assert.ok(swiftTupleIds(SUBTITLE_STYLE, "fonts").includes("modern"));
  assert.ok(swiftTupleIds(SUBTITLE_STYLE, "colors").includes("white"));
  assert.ok(swiftTupleIds(SUBTITLE_STYLE, "backgrounds").includes("outline"));
  assert.ok(swiftStringArray(SOURCE_PREFS, "safetyModes").includes("off"));
  assert.ok(swiftEnumCases(TRACK_PREFS, "ForcedPolicy").includes("forced"));
});

// MARK: - Drift guards. The webapp's vocabulary must EQUAL the app's, exactly.

test("subtitle font ids match SubtitleStyle.fonts", () => {
  assert.deepEqual([...SUB_FONT_IDS], swiftTupleIds(SUBTITLE_STYLE, "fonts"));
});

test("subtitle colour ids match SubtitleStyle.colors", () => {
  assert.deepEqual([...SUB_COLOR_IDS], swiftTupleIds(SUBTITLE_STYLE, "colors"));
});

test("subtitle background ids match SubtitleStyle.backgrounds", () => {
  assert.deepEqual([...SUB_EDGE_IDS], swiftTupleIds(SUBTITLE_STYLE, "backgrounds"));
});

test("safety filter ids match SourcePreferences.safetyModes", () => {
  assert.deepEqual([...SAFETY_IDS], swiftStringArray(SOURCE_PREFS, "safetyModes"));
});

test("subtitles-mode ids match TrackPreferences.ForcedPolicy", () => {
  assert.deepEqual([...SUB_MODE_IDS], swiftEnumCases(TRACK_PREFS, "ForcedPolicy"));
});

test("subtitle scale bounds match SubtitleStyle.sizeScaleRange", () => {
  // `static let sizeScaleRange: ClosedRange<Double> = 0.60...1.80`
  const m = /sizeScaleRange\s*:\s*ClosedRange<Double>\s*=\s*([\d.]+)\s*\.\.\.\s*([\d.]+)/.exec(SUBTITLE_STYLE);
  assert.ok(m, "could not find SubtitleStyle.sizeScaleRange");
  assert.equal(SUB_MIN, Number(m[1]), "web slider floor must equal the app's, or the web re-clamps an app value");
  assert.equal(SUB_MAX, Number(m[2]));
});

// MARK: - The legacy shim. Real accounts already hold these; reading must MIGRATE, never reject.

test("legacy web ids migrate to the user's closest app-side intent", () => {
  assert.equal(canonSafety("moderate"), "balanced");
  assert.equal(canonSubMode("on"), "always");
  assert.equal(canonSubEdge("shadow"), "shaded");
  assert.equal(canonSubEdge("none"), "outline"); // no app equivalent -> row default
  assert.equal(canonSubColor("cyan"), "white"); // no app equivalent -> row default
  assert.equal(canonSubColor("mint"), "white");
  assert.equal(canonSubFont("mono"), "modern");
});

test("canonical app ids pass through untouched", () => {
  for (const id of SAFETY_IDS) assert.equal(canonSafety(id), id);
  for (const id of SUB_MODE_IDS) assert.equal(canonSubMode(id), id);
  for (const id of SUB_FONT_IDS) assert.equal(canonSubFont(id), id);
  for (const id of SUB_COLOR_IDS) assert.equal(canonSubColor(id), id);
  for (const id of SUB_EDGE_IDS) assert.equal(canonSubEdge(id), id);
});

test("unknown values are undefined, not guesses (caller keeps what it had)", () => {
  for (const fn of [canonSafety, canonSubMode, canonSubFont, canonSubColor, canonSubEdge]) {
    assert.equal(fn("nonsense"), undefined);
    assert.equal(fn(""), undefined);
    assert.equal(fn(undefined), undefined);
    assert.equal(fn(null), undefined);
    assert.equal(fn(42), undefined); // a number is not an id; must not become "42"
    assert.equal(fn({}), undefined);
  }
});

test("subtitle scale clamps into the app's range", () => {
  assert.equal(canonSubScale(0.7), 0.7);
  assert.equal(canonSubScale(0.1), SUB_MIN); // below floor
  assert.equal(canonSubScale(9), SUB_MAX); // above ceiling
  assert.equal(canonSubScale(0.6), 0.6); // the app value the old 0.7 web floor could not express
});

// MARK: - The corruption path itself: web -> doc -> app.

test("canonicalizeSettings heals a settings object full of legacy ids", () => {
  const corrupt = {
    ...getSettings(),
    safetyFilter: "moderate",
    subtitlesMode: "on",
    subtitleFont: "mono",
    subtitleColor: "cyan",
    subtitleEdge: "shadow",
    subtitleScale: 0.7,
  };
  const healed = canonicalizeSettings(corrupt);
  assert.equal(healed.safetyFilter, "balanced");
  assert.equal(healed.subtitlesMode, "always");
  assert.equal(healed.subtitleFont, "modern");
  assert.equal(healed.subtitleColor, "white");
  assert.equal(healed.subtitleEdge, "shaded");
});

test("a write-up can never put a foreign id into the account doc", () => {
  // The actual regression that corrupted users: a Settings object holding legacy ids reaching the doc. Even
  // when handed pre-fix values directly, the write path must emit only ids the app can parse.
  const corrupt = {
    ...getSettings(),
    safetyFilter: "moderate",
    subtitlesMode: "on",
    subtitleFont: "mono",
    subtitleColor: "mint",
    subtitleEdge: "none",
    subtitleScale: 42,
  };
  const { playback } = mergeWebappSettingsIntoProfile({}, corrupt);
  assert.ok(SAFETY_IDS.includes(playback.safetyMode), `safetyMode leaked: ${playback.safetyMode}`);
  assert.ok(SUB_MODE_IDS.includes(playback.forced), `forced leaked: ${playback.forced}`);
  assert.ok(SUB_FONT_IDS.includes(playback.subFont), `subFont leaked: ${playback.subFont}`);
  assert.ok(SUB_COLOR_IDS.includes(playback.subColor), `subColor leaked: ${playback.subColor}`);
  assert.ok(SUB_EDGE_IDS.includes(playback.subBackground), `subBackground leaked: ${playback.subBackground}`);
  assert.ok(playback.subSizeScale >= SUB_MIN && playback.subSizeScale <= SUB_MAX);
});

test("write-up preserves app/dashboard keys the webapp does not model", () => {
  // The vocabulary fix must not become a data-loss fix. subSize/isKids are app-owned and web-invisible.
  const existing = { isKids: true, playback: { subSize: "xl", keywordsAreRegex: true } };
  const out = mergeWebappSettingsIntoProfile(existing, getSettings());
  assert.equal(out.isKids, true);
  assert.equal(out.playback.subSize, "xl");
  assert.equal(out.playback.keywordsAreRegex, true);
});

/** A doc in the real shape effectiveMainSettings() reads: the app mirror lives at `vortx.profiles[].settings`,
 *  and the web/dashboard overlay at `profileEdits.roster[]` applies only when it is NEWER than the mirror. */
const docWithPlayback = (playback, { viaOverlay = false } = {}) =>
  viaOverlay
    ? {
        vortx: { updatedAt: 1, profiles: [{ id: "p1", main: true, settings: {} }] },
        profileEdits: { editedAt: 2, roster: [{ id: "p1", settings: { playback } }] },
      }
    : { vortx: { updatedAt: 1, profiles: [{ id: "p1", main: true, settings: { playback } }] } };

const LEGACY_PLAYBACK = { safetyMode: "moderate", forced: "on", subFont: "mono", subColor: "cyan", subBackground: "shadow" };

test("read-down migrates a doc this browser corrupted before the fix (app mirror)", () => {
  // An account whose doc still holds the old web spellings must read back as the user's INTENT, not be
  // dropped (dropping silently reverts a real choice to whatever the browser last had).
  const patch = settingsPatchFromDoc(docWithPlayback(LEGACY_PLAYBACK));
  assert.equal(patch.safetyFilter, "balanced");
  assert.equal(patch.subtitlesMode, "always");
  assert.equal(patch.subtitleFont, "modern");
  assert.equal(patch.subtitleColor, "white");
  assert.equal(patch.subtitleEdge, "shaded");
});

test("read-down migrates legacy ids arriving via the profileEdits overlay too", () => {
  // The overlay is the path the webapp's OWN past writes came back through, so it is the likeliest place a
  // corrupted value actually sits on a real account.
  const patch = settingsPatchFromDoc(docWithPlayback(LEGACY_PLAYBACK, { viaOverlay: true }));
  assert.equal(patch.safetyFilter, "balanced");
  assert.equal(patch.subtitlesMode, "always");
  assert.equal(patch.subtitleEdge, "shaded");
});

test("read-down leaves unknown junk alone rather than inventing a value", () => {
  const patch = settingsPatchFromDoc(docWithPlayback({ safetyMode: "wat", subColor: "puce" }));
  assert.equal(patch.safetyFilter, undefined);
  assert.equal(patch.subtitleColor, undefined);
});

// MARK: - Automatic subtitle timing: one device-local switch, never part of the account.
//
// Design S1 and 5.9: the web field subtitleAutoTiming has the contract's default (on), keeps only a real
// boolean, and stays on this device: it is not in the playback intent allowlist, not a host setting and never
// written up to the account document. The Settings screen shows it in "Audio & Subtitles" with the contract's
// name, description and the web-only extra line.

const { stripTypeScriptTypes } = await import("node:module");
const { escapeHtml } = await import("./dom.ts");
const { AUTO_TIMING_DEFAULT, AUTO_TIMING_SETTING_FIELD, TIMING_COPY } = await import("./subtitleTimingContract.ts");
const { validatePlaybackPatch, hostSettingField, createHostIntent } = await import("./nativeHostEdits.ts");
const { mergeWebappSettingsPatchIntoProfile } = await import("./syncSettings.ts");
const SETTINGS_KEY = "vortx.web.settings.v1";

test("automatic subtitle timing is on by default, under the contract's field name", () => {
  assert.equal(AUTO_TIMING_SETTING_FIELD, "subtitleAutoTiming");
  assert.equal(getSettings()[AUTO_TIMING_SETTING_FIELD], AUTO_TIMING_DEFAULT);
  assert.equal(getSettings().subtitleAutoTiming, true);
});

test("the canonical form keeps a real on or off and reads anything else as the default", () => {
  const base = getSettings();
  assert.equal(canonicalizeSettings({ ...base, subtitleAutoTiming: false }).subtitleAutoTiming, false);
  assert.equal(canonicalizeSettings({ ...base, subtitleAutoTiming: true }).subtitleAutoTiming, true);
  for (const junk of ["false", "off", "", 0, 1, null, undefined, {}, [false]]) {
    assert.equal(canonicalizeSettings({ ...base, subtitleAutoTiming: junk }).subtitleAutoTiming, AUTO_TIMING_DEFAULT, String(junk));
  }
  const { subtitleAutoTiming: _dropped, ...older } = base;
  assert.equal(canonicalizeSettings(older).subtitleAutoTiming, AUTO_TIMING_DEFAULT, "a settings blob from before the field");
});

test("a stored off survives a reload, and a stored blob without the field or with junk reads as on", async () => {
  const cases = [
    [{ subtitleAutoTiming: false }, false],
    [{ subtitleAutoTiming: true }, true],
    [{ subtitleLang: "fr" }, true],
    [{ subtitleAutoTiming: "false" }, true],
  ];
  try {
    for (const [index, [saved, expected]] of cases.entries()) {
      store.set(SETTINGS_KEY, JSON.stringify(saved));
      const fresh = await import(`./settings.ts?subtitle-auto-timing=${index}`);
      assert.equal(fresh.getSettings().subtitleAutoTiming, expected, JSON.stringify(saved));
    }
  } finally {
    store.delete(SETTINGS_KEY);
  }
});

test("the switch never reaches the account: not a playback intent field, not a host setting, never written up", () => {
  const off = { ...getSettings(), subtitleAutoTiming: false };
  for (const field of [AUTO_TIMING_SETTING_FIELD, "autoSubtitleTiming"]) {
    assert.throws(() => validatePlaybackPatch({ [field]: false }), `${field} is not in the playback intent allowlist`);
    assert.throws(() => validatePlaybackPatch({ subtitleLang: "en", [field]: true }));
    assert.equal(hostSettingField(field), null);
  }
  const target = { scope: "scope", ownerProfileId: "owner", profileId: "owner", binding: "" };
  const actor = "00000000-0000-4000-8000-000000000001";
  assert.throws(() => createHostIntent(target, { "stremiox.tracks.autoSubtitleTiming": false }, true, actor),
    "the native key cannot be authored from the web");
  assert.throws(() => createHostIntent(target, { playback: { subtitleAutoTiming: false } }, false, actor));

  assert.doesNotMatch(JSON.stringify(mergeWebappSettingsIntoProfile({}, off)), /subtitleAutoTiming|autoSubtitleTiming/);
  assert.deepEqual(mergeWebappSettingsPatchIntoProfile({}, off, [AUTO_TIMING_SETTING_FIELD]), { playback: {} });
  const patch = settingsPatchFromDoc(docWithPlayback({ subtitleAutoTiming: false, autoSubtitleTiming: false }));
  assert.equal(AUTO_TIMING_SETTING_FIELD in patch, false, "read-down never sets it from an account document");

  for (const file of ["./account.ts", "./syncSettings.ts", "./nativeHostEdits.ts"]) {
    const source = readFileSync(new URL(file, import.meta.url), "utf8");
    assert.equal(source.includes(AUTO_TIMING_SETTING_FIELD), false, `${file} names no sync list entry for it`);
  }
});

/** A slice of the real Settings screen source, from `start` up to (not including) `end`. */
function viewPart(start, end) {
  const source = readFileSync(new URL("../views/settings.ts", import.meta.url), "utf8");
  const offset = source.indexOf(start), limit = source.indexOf(end, offset);
  assert.ok(offset >= 0 && limit > offset, `extraction markers remain exact: ${start}`);
  return source.slice(offset, limit);
}
const viewSource = (parts) => stripTypeScriptTypes(parts.join("\n").replace(/^export /gm, ""), { mode: "strip" });
const audioSubtitlesSection = Function("escapeHtml", "TIMING_COPY", viewSource([
  viewPart("const LANGS:", "const SKIP_STEPS"),
  viewPart("function group(", "function row("),
  viewPart("function row(", "function profilesSection("),
  viewPart("function audioSubtitlesSection(", "function subtitleStyleSection("),
  viewPart("function segmented(", "function toggle("),
  viewPart("function toggle(", "/** A -/+ stepper"),
  viewPart("function langSelect(", "/** The source-type priority list"),
]) + ";return audioSubtitlesSection;")(escapeHtml, TIMING_COPY);

test("Audio & Subtitles shows the switch with the contract's name, description and web-only extra line", () => {
  for (const on of [true, false]) {
    const markup = audioSubtitlesSection("en", "fr", "always", on);
    const at = markup.indexOf(escapeHtml(TIMING_COPY.S_NAME));
    assert.ok(at > markup.indexOf("Subtitles</span>"), "after the Subtitles row");
    const timingRow = markup.slice(markup.lastIndexOf('<div class="settings-row">', at), markup.indexOf("</section>"));
    assert.ok(timingRow.includes(`<span class="settings-row-sub">${escapeHtml(TIMING_COPY.S_DESCRIPTION)}</span>`));
    assert.ok(timingRow.includes(`<span class="settings-row-sub">${escapeHtml(TIMING_COPY.S_WEB_EXTRA)}</span>`));
    assert.ok(timingRow.indexOf(TIMING_COPY.S_DESCRIPTION) < timingRow.indexOf(TIMING_COPY.S_WEB_EXTRA), "the extra line comes below");
    assert.ok(timingRow.includes(`data-action="toggle-sub-timing"`));
    assert.ok(timingRow.includes(`aria-checked="${on}"`), `the switch reads ${on}`);
  }
});

test("pressing the switch turns automatic subtitle timing off and on again", () => {
  const handleSettingsClick = Function("actionOf", "getSettings", "commit", viewSource([
    viewPart("export function handleSettingsClick(", "/** Persist a settings patch"),
  ]) + ";return handleSettingsClick;");
  const actionOf = (node) => ({ node, action: node.dataset.action });
  for (const current of [true, false]) {
    const commits = [];
    const click = handleSettingsClick(actionOf, () => ({ ...getSettings(), subtitleAutoTiming: current }), (patch) => { commits.push(patch); return true; });
    assert.equal(click({ dataset: { action: "toggle-sub-timing" } }), true);
    assert.deepEqual(commits, [{ subtitleAutoTiming: !current }]);
  }
});

// MARK: - Source list settings. None written to the account.
//
// keywordsAreRegex, preferKeywords, minResolution, hideUnknownResolution, preferredAudioOnly, defaultSourceSort
// compactLabels and showSourceExplanations use the apps' names and start off. The account's playback parser rejects keys it does not
// take from the web, so none of them is a playback intent field, a host setting or a sync list entry. Seven stay
// on this device and read-down never sets them. keywordsAreRegex is read down on purpose: it says how the synced
// Hide and Require words read, so while signed in this browser follows the account's switch (an account profile
// without it reads as off, as in the apps). They all ride in the local backup with the rest of the settings blob.

const SOURCE_LIST_DEFAULTS = {
  keywordsAreRegex: false, preferKeywords: "", minResolution: 0, hideUnknownResolution: false,
  preferredAudioOnly: false, defaultSourceSort: "addon", compactLabels: false, showSourceExplanations: false,
};
const SOURCE_LIST_SET = {
  keywordsAreRegex: true, preferKeywords: "remux, imax", minResolution: 1080, hideUnknownResolution: true,
  preferredAudioOnly: true, defaultSourceSort: "seeders", compactLabels: true, showSourceExplanations: true,
};
const SOURCE_LIST_FIELDS = Object.keys(SOURCE_LIST_DEFAULTS);

test("the source list settings start off, under the apps' key names", () => {
  const settings = getSettings();
  for (const [field, value] of Object.entries(SOURCE_LIST_DEFAULTS)) assert.equal(settings[field], value, field);
});

test("the canonical form keeps real values and reads anything else as the default", () => {
  const base = getSettings();
  assert.deepEqual(Object.fromEntries(SOURCE_LIST_FIELDS.map((f) => [f, canonicalizeSettings({ ...base, ...SOURCE_LIST_SET })[f]])),
    SOURCE_LIST_SET);
  for (const minResolution of [0, 720, 1080, 2160]) {
    assert.equal(canonicalizeSettings({ ...base, minResolution }).minResolution, minResolution);
  }
  for (const sort of ["addon", "best", "size", "seeders"]) {
    assert.equal(canonicalizeSettings({ ...base, defaultSourceSort: sort }).defaultSourceSort, sort);
  }
  const junk = { keywordsAreRegex: "true", preferKeywords: 7, minResolution: 1440, hideUnknownResolution: 1,
    preferredAudioOnly: null, defaultSourceSort: "Size", compactLabels: "yes", showSourceExplanations: "true" };
  assert.deepEqual(Object.fromEntries(SOURCE_LIST_FIELDS.map((f) => [f, canonicalizeSettings({ ...base, ...junk })[f]])),
    SOURCE_LIST_DEFAULTS);
  for (const minResolution of [480, -1, 4000, "1080", NaN]) {
    assert.equal(canonicalizeSettings({ ...base, minResolution }).minResolution, 0, String(minResolution));
  }
  const older = Object.fromEntries(Object.entries(base).filter(([key]) => !SOURCE_LIST_FIELDS.includes(key)));
  assert.deepEqual(Object.fromEntries(SOURCE_LIST_FIELDS.map((f) => [f, canonicalizeSettings(older)[f]])), SOURCE_LIST_DEFAULTS,
    "a settings blob from before the fields");
});

test("saved source list settings survive a reload, and junk reads as the default", async () => {
  try {
    store.set(SETTINGS_KEY, JSON.stringify(SOURCE_LIST_SET));
    const saved = (await import("./settings.ts?source-list=saved")).getSettings();
    for (const [field, value] of Object.entries(SOURCE_LIST_SET)) assert.equal(saved[field], value, field);
    store.set(SETTINGS_KEY, JSON.stringify({ minResolution: 999, defaultSourceSort: "random", compactLabels: "on" }));
    const healed = (await import("./settings.ts?source-list=junk")).getSettings();
    assert.equal(healed.minResolution, 0);
    assert.equal(healed.defaultSourceSort, "addon");
    assert.equal(healed.compactLabels, false);
  } finally {
    store.delete(SETTINGS_KEY);
  }
});

test("the source list settings never reach the account", () => {
  const set = { ...getSettings(), ...SOURCE_LIST_SET };
  for (const field of SOURCE_LIST_FIELDS) {
    assert.throws(() => validatePlaybackPatch({ [field]: SOURCE_LIST_SET[field] }), `${field} is not a playback intent field`);
    assert.throws(() => validatePlaybackPatch({ subtitleLang: "en", [field]: SOURCE_LIST_SET[field] }));
    assert.equal(hostSettingField(field), null);
  }
  const written = JSON.stringify(mergeWebappSettingsIntoProfile({}, set));
  for (const field of SOURCE_LIST_FIELDS) assert.equal(written.includes(`"${field}"`), false, `${field} is never written up`);
  assert.deepEqual(mergeWebappSettingsPatchIntoProfile({}, set, SOURCE_LIST_FIELDS), { playback: {} });
  const patch = settingsPatchFromDoc(docWithPlayback({ ...SOURCE_LIST_SET, preferKeywords: "from-account" }));
  for (const field of SOURCE_LIST_FIELDS.filter((f) => f !== "keywordsAreRegex")) {
    assert.equal(field in patch, false, `read-down never sets ${field}`);
  }

  const account = readFileSync(new URL("./account.ts", import.meta.url), "utf8");
  const listed = (start) => account.slice(account.indexOf(start), account.indexOf("];", account.indexOf(start)) + 2);
  const scoped = account.slice(account.indexOf("const ACCOUNT_SCOPED_SETTING_DEFAULTS"),
    account.indexOf("};", account.indexOf("const ACCOUNT_SCOPED_SETTING_DEFAULTS")));
  for (const block of [scoped, listed("const PLAYBACK_SETTING_KEYS"), listed("const PROFILE_SCOPED_SETTING_KEYS")]) {
    assert.ok(block.length > 40, "the sync lists were found");
    for (const field of SOURCE_LIST_FIELDS) assert.equal(block.includes(field), false, `${field} is in no account sync list`);
  }
});

test("Match words as patterns is read down from the account, so the synced words read the same everywhere", () => {
  assert.equal(settingsPatchFromDoc(docWithPlayback({ excludeKeywords: "cam|ts", keywordsAreRegex: true })).keywordsAreRegex, true);
  assert.equal(settingsPatchFromDoc(docWithPlayback({ keywordsAreRegex: true }, { viaOverlay: true })).keywordsAreRegex, true,
    "from a newer web or dashboard overlay too");
  assert.equal(settingsPatchFromDoc(docWithPlayback({ keywordsAreRegex: false })).keywordsAreRegex, false);
  assert.equal(settingsPatchFromDoc(docWithPlayback({ excludeKeywords: "cam, ts" })).keywordsAreRegex, false,
    "an account profile without the switch reads as off, as the apps read it");
  assert.equal(settingsPatchFromDoc(docWithPlayback({ keywordsAreRegex: "true" })).keywordsAreRegex, false,
    "anything but a real true or false reads as off");
  assert.equal("keywordsAreRegex" in settingsPatchFromDoc({}), false, "no account profile leaves this browser's choice");
  const account = readFileSync(new URL("./account.ts", import.meta.url), "utf8");
  const reset = account.slice(account.indexOf("const ACCOUNT_READ_SETTING_DEFAULTS"),
    account.indexOf("};", account.indexOf("const ACCOUNT_READ_SETTING_DEFAULTS")));
  assert.match(reset, /keywordsAreRegex: false/, "an account change resets it with the account's other settings");
});

test("the local backup carries the source list settings and restores them", async () => {
  const previous = { document: globalThis.document, window: globalThis.window, matchMedia: globalThis.matchMedia };
  globalThis.document ??= { documentElement: { dataset: {}, style: { setProperty() {}, removeProperty() {} } } };
  globalThis.window ??= new EventTarget();
  globalThis.matchMedia ??= () => ({ matches: false });
  try {
    const { exportBackup, importBackup } = await import("./store.ts");
    store.set(SETTINGS_KEY, JSON.stringify({ ...SOURCE_LIST_SET, mdblistKey: "secret" }));
    const backup = JSON.parse(exportBackup());
    for (const [field, value] of Object.entries(SOURCE_LIST_SET)) assert.deepEqual(backup.data[SETTINGS_KEY][field], value, field);
    store.delete(SETTINGS_KEY);
    assert.equal(importBackup(JSON.stringify(backup)), true);
    const restored = JSON.parse(store.get(SETTINGS_KEY));
    for (const [field, value] of Object.entries(SOURCE_LIST_SET)) assert.deepEqual(restored[field], value, field);
  } finally {
    store.delete(SETTINGS_KEY);
    for (const [key, value] of Object.entries(previous)) {
      if (value === undefined) delete globalThis[key];
      else globalThis[key] = value;
    }
  }
});

// The Streams group on the real Settings screen: plain labels, each control off at first, and every press saved
// on this browser only.
class ScreenElement {
  innerHTML = "";
  dataset;
  constructor(dataset = {}) { this.dataset = dataset; }
  closest() { return this; }
  querySelector() { return null; }
  querySelectorAll() { return []; }
}

/** The real Settings screen, with the few browser globals it touches stubbed (settings.remembered-usenet does
 *  the same). */
async function settingsScreen() {
  globalThis.document ??= { documentElement: { dataset: {}, style: { setProperty() {}, removeProperty() {} } } };
  globalThis.window ??= new EventTarget();
  globalThis.matchMedia ??= () => ({ matches: false });
  globalThis.HTMLElement ??= ScreenElement;
  assert.equal(globalThis.HTMLElement, ScreenElement, "the screen reads clicks from this stub");
  return { ...(await import("../views/settings.ts")), Element: ScreenElement };
}

/** The rendered Streams group, up to the next group's heading. */
function streamsGroup(html) {
  const start = html.indexOf('t-eyebrow">Streams</span>');
  assert.ok(start >= 0, "the Streams group is on the screen");
  return html.slice(start, html.indexOf('t-eyebrow">', start + 1));
}

/** One labelled row of the Streams group in the rendered markup. */
function streamsRow(html, label) {
  const streams = streamsGroup(html);
  const at = streams.indexOf(`<span>${escapeHtml(label)}</span>`);
  assert.ok(at >= 0, `the Streams group has a ${label} row`);
  const end = streams.indexOf('<div class="settings-row">', at);
  return streams.slice(streams.lastIndexOf('<div class="settings-row">', at), end < 0 ? undefined : end);
}

test("Streams shows the source list settings with plain labels, each off at first", async () => {
  store.delete(SETTINGS_KEY);
  const { renderSettings, Element } = await settingsScreen();
  const { updateSettings } = await import("./settings.ts");
  updateSettings(SOURCE_LIST_DEFAULTS);
  const host = new Element();
  renderSettings(host);
  const html = host.innerHTML;
  const prefer = streamsRow(html, "Prefer words");
  assert.match(prefer, /data-text-input="prefer"/);
  assert.match(prefer, /aria-label="Prefer words"/);
  assert.match(prefer, /never hidden/);
  for (const [label, action] of [["Match words as patterns", "toggle-keyword-patterns"],
    ["Hide sources without a stated quality", "toggle-unknown-quality"], ["Only my audio language", "toggle-my-audio"],
    ["Compact source rows", "toggle-compact-rows"], ["Show source explanations", "toggle-source-explanations"]]) {
    const row = streamsRow(html, label);
    assert.match(row, new RegExp(`role="switch" aria-checked="false" data-action="${action}"`), label);
  }
  const minimum = streamsRow(html, "Minimum quality");
  for (const [value, name] of [["0", "Off"], ["720", "720p"], ["1080", "1080p"], ["2160", "4K"]]) {
    const selected = value === "0" ? " selected" : "";
    assert.ok(minimum.includes(`<button class="seg${selected}" aria-pressed="${selected ? "true" : "false"}" data-action="set-minq" data-minq="${value}">${name}</button>`), name);
  }
  const sort = streamsRow(html, "Sort sources by");
  for (const [value, name] of [["addon", "Add-on"], ["best", "Best"], ["size", "Size"], ["seeders", "Seeders"]]) {
    const selected = value === "addon" ? " selected" : "";
    assert.ok(sort.includes(`<button class="seg${selected}" aria-pressed="${selected ? "true" : "false"}" data-action="set-source-sort" data-sort="${value}">${name}</button>`), name);
  }
  assert.match(html, /stay on this browser/, "the group says which settings do not travel with the account");
  assert.match(html, /Match words as patterns follows your account while you are signed in/);
  assert.doesNotMatch(html, /Patterns, Prefer words/, "patterns are no longer said to stay on this browser");
  const patterns = streamsRow(html, "Match words as patterns");
  assert.doesNotMatch(patterns, /disabled/, "signed out, the switch is this browser's own");
  assert.doesNotMatch(patterns, /Follows your VortX account/);
  assert.doesNotMatch(streamsGroup(html), /[\u2013\u2014]/,
    "no en or em dashes in the Streams copy");
});

test("pressing each source list control saves it on this browser", async () => {
  const { renderSettings, handleSettingsClick, Element } = await settingsScreen();
  const { updateSettings } = await import("./settings.ts");
  updateSettings(SOURCE_LIST_DEFAULTS);
  const host = new Element();
  renderSettings(host);
  const press = (action, data = {}) => assert.equal(handleSettingsClick(new Element({ action, ...data })), true, action);
  try {
    for (const [action, field] of [["toggle-keyword-patterns", "keywordsAreRegex"], ["toggle-unknown-quality", "hideUnknownResolution"],
      ["toggle-my-audio", "preferredAudioOnly"], ["toggle-compact-rows", "compactLabels"],
      ["toggle-source-explanations", "showSourceExplanations"]]) {
      press(action);
      assert.equal(getSettings()[field], true, field);
      assert.match(streamsRow(host.innerHTML, {
        keywordsAreRegex: "Match words as patterns", hideUnknownResolution: "Hide sources without a stated quality",
        preferredAudioOnly: "Only my audio language", compactLabels: "Compact source rows",
        showSourceExplanations: "Show source explanations" }[field]), /aria-checked="true"/);
      press(action);
      assert.equal(getSettings()[field], false, field);
    }
    press("set-minq", { minq: "1080" });
    assert.equal(getSettings().minResolution, 1080);
    press("set-minq", { minq: "999" });
    assert.equal(getSettings().minResolution, 0, "a value off the list reads as off");
    press("set-source-sort", { sort: "seeders" });
    assert.equal(getSettings().defaultSourceSort, "seeders");
    press("set-source-sort", { sort: "newest" });
    assert.equal(getSettings().defaultSourceSort, "addon");
    const stored = JSON.parse(store.get(SETTINGS_KEY));
    assert.equal(stored.defaultSourceSort, "addon");

    // The Prefer words field saves on change, trimmed, like Hide and Require words.
    const listeners = {};
    const input = { dataset: { textInput: "prefer" }, value: "  remux, imax ", addEventListener: (type, fn) => { listeners[type] = fn; } };
    const wired = new Element();
    wired.querySelectorAll = (selector) => (selector === "input[data-text-input]" ? [input] : []);
    renderSettings(wired);
    listeners.change();
    assert.equal(getSettings().preferKeywords, "remux, imax");
  } finally {
    updateSettings(SOURCE_LIST_DEFAULTS);
    store.delete(SETTINGS_KEY);
  }
});
