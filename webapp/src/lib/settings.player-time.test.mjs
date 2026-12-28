import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { registerHooks, stripTypeScriptTypes } from "node:module";
import { fileURLToPath } from "node:url";

// The player time label, clock and hold speed settings on the web: three device-local fields in
// vortx.web.settings.v1 with the shared defaults, shown in Settings > Playback, and never written to the
// account (the pinned engine's playback parser rejects unknown keys and would fail the whole edit).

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

const vectors = JSON.parse(
  readFileSync(new URL("../../../scripts/tests/fixtures/player-time-label-vectors.json", import.meta.url), "utf8"),
);
const { getSettings, canonicalizeSettings } = await import("./settings.ts");
const label = await import("./playerTimeLabel.ts");
const { AUTO_SKIP_CHOICES } = await import("./autoSkip.ts");
const { STILL_WATCHING_EPISODE_CHOICES } = await import("./stillWatching.ts");
const { escapeHtml } = await import("./dom.ts");
const { validatePlaybackPatch, hostSettingField } = await import("./nativeHostEdits.ts");
const { mergeWebappSettingsIntoProfile, mergeWebappSettingsPatchIntoProfile, settingsPatchFromDoc } = await import("./syncSettings.ts");
const SETTINGS_KEY = "vortx.web.settings.v1";
const FIELDS = ["timeLabelMode", "showClock", "holdSpeed"];

test("the web fields carry the shared names and defaults", () => {
  assert.deepEqual(Object.values(label.PLAYER_TIME_WEB_FIELDS), FIELDS);
  const s = getSettings();
  assert.equal(s.timeLabelMode, vectors.keys.timeLabelMode.default);
  assert.equal(s.showClock, vectors.keys.showClock.default);
  assert.equal(s.holdSpeed, vectors.keys.holdSpeed.default);
});

test("the canonical form keeps a known value and reads anything else as the default", () => {
  const base = getSettings();
  for (const v of vectors.parseMode) assert.equal(canonicalizeSettings({ ...base, timeLabelMode: v.raw }).timeLabelMode, v.mode, v.id);
  for (const v of vectors.parseShowClock) assert.equal(canonicalizeSettings({ ...base, showClock: v.raw }).showClock, v.showClock, v.id);
  for (const v of vectors.parseHoldSpeed) assert.equal(canonicalizeSettings({ ...base, holdSpeed: v.raw }).holdSpeed, v.holdSpeed, v.id);
  const { timeLabelMode: _m, showClock: _c, holdSpeed: _h, ...older } = base;
  const healed = canonicalizeSettings(older);
  assert.deepEqual([healed.timeLabelMode, healed.showClock, healed.holdSpeed], ["total", false, 2], "a settings blob from before the fields");
});

test("a stored choice survives a reload, and junk from an old or hostile backup reads as the default", async () => {
  const cases = [
    [{ timeLabelMode: "endsAt", showClock: true, holdSpeed: 3 }, ["endsAt", true, 3]],
    [{ timeLabelMode: "remaining", showClock: false, holdSpeed: 1.5 }, ["remaining", false, 1.5]],
    [{ subtitleLang: "fr" }, ["total", false, 2]],
    [{ timeLabelMode: "<img>", showClock: "yes", holdSpeed: 16 }, ["total", false, 2]],
  ];
  try {
    for (const [index, [saved, expected]] of cases.entries()) {
      store.set(SETTINGS_KEY, JSON.stringify(saved));
      const fresh = await import(`./settings.ts?player-time=${index}`);
      const s = fresh.getSettings();
      assert.deepEqual([s.timeLabelMode, s.showClock, s.holdSpeed], expected, JSON.stringify(saved));
    }
  } finally {
    store.delete(SETTINGS_KEY);
  }
});

test("the three fields never reach the account: not playback intent fields, not host settings, never written up", () => {
  const chosen = { ...getSettings(), timeLabelMode: "endsAt", showClock: true, holdSpeed: 3 };
  for (const field of [...FIELDS, ...Object.values(label.PLAYER_TIME_KEYS)]) {
    assert.throws(() => validatePlaybackPatch({ [field]: chosen[field] ?? true }), `${field} is not in the playback intent allowlist`);
    assert.equal(hostSettingField(field), null, `${field} is not a host setting`);
  }
  assert.doesNotMatch(JSON.stringify(mergeWebappSettingsIntoProfile({}, chosen)), /timeLabelMode|showClock|holdSpeed|vortx\.player/);
  assert.deepEqual(mergeWebappSettingsPatchIntoProfile({}, chosen, FIELDS), { playback: {} });
  const playback = { timeLabelMode: "endsAt", showClock: true, holdSpeed: 3, audioLang: "fr" };
  const docs = [
    { vortx: { updatedAt: 1, profiles: [{ id: "p1", main: true, settings: { playback } }] } },
    {
      vortx: { updatedAt: 1, profiles: [{ id: "p1", main: true, settings: {} }] },
      profileEdits: { editedAt: 2, roster: [{ id: "p1", settings: { playback } }] },
    },
  ];
  for (const doc of docs) {
    const patch = settingsPatchFromDoc(doc);
    assert.equal(patch.audioLang, "fr", "the document shape is one the read-down reads");
    for (const field of FIELDS) assert.equal(field in patch, false, `read-down never sets ${field} from an account document`);
  }
  for (const file of ["./account.ts", "./syncSettings.ts", "./nativeHostEdits.ts"]) {
    const source = readFileSync(new URL(file, import.meta.url), "utf8");
    for (const field of FIELDS) assert.equal(source.includes(field), false, `${file} names no sync list entry for ${field}`);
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
]) + ";return playbackSection;")(() => ({}), () => "", escapeHtml, label.TIME_LABEL_COPY, label.HOLD_SPEED_CHOICES, label.holdPill, AUTO_SKIP_CHOICES, STILL_WATCHING_EPISODE_CHOICES);

const rowOf = (markup, name) => {
  const at = markup.indexOf(`<span>${escapeHtml(name)}</span>`);
  assert.ok(at >= 0, `${name} row is shown`);
  const start = markup.lastIndexOf('<div class="settings-row">', at);
  const end = markup.indexOf('<div class="settings-row">', at);
  return markup.slice(start, end < 0 ? markup.indexOf("</section>") : end);
};

test("Playback shows the time label, clock and hold speed rows with the shared copy", () => {
  const C = label.TIME_LABEL_COPY;
  for (const [mode, clock, speed] of [["total", false, 2], ["endsAt", true, 3], ["remaining", false, 1.5]]) {
    const markup = playbackSection(false, 10, 0, true, { timeLabelMode: mode, showClock: clock, holdSpeed: speed });
    const modeRow = rowOf(markup, C.SETTING_TIME_LABEL);
    assert.ok(modeRow.includes(escapeHtml(C.SETTING_TIME_LABEL_DESCRIPTION)));
    const modes = [["total", C.MODE_TOTAL], ["remaining", C.MODE_REMAINING], ["endsAt", C.MODE_ENDS_AT]];
    for (const [value, name] of modes) {
      const selected = value === mode ? " selected" : "";
      assert.ok(modeRow.includes(`<button class="seg${selected}" aria-pressed="${selected ? "true" : "false"}" data-action="set-time-label" data-mode="${value}">${escapeHtml(name)}</button>`), `${value} chip`);
    }
    const clockRow = rowOf(markup, C.SETTING_CLOCK);
    assert.ok(clockRow.includes(escapeHtml(C.SETTING_CLOCK_DESCRIPTION)));
    assert.ok(clockRow.includes('data-action="toggle-player-clock"'));
    assert.ok(clockRow.includes(`aria-checked="${clock}"`), `the switch reads ${clock}`);
    const speedRow = rowOf(markup, C.SETTING_HOLD_SPEED);
    assert.ok(speedRow.includes(escapeHtml(C.SETTING_HOLD_SPEED_DESCRIPTION)));
    for (const choice of label.HOLD_SPEED_CHOICES) {
      const selected = choice === speed ? " selected" : "";
      assert.ok(speedRow.includes(`<button class="seg${selected}" aria-pressed="${selected ? "true" : "false"}" data-action="set-hold-speed" data-speed="${choice}">${label.holdPill(choice).text}</button>`), `${choice} chip`);
    }
  }
});

test("pressing the rows stores a parsed mode, flips the clock and stores a listed speed", () => {
  const handleSettingsClick = Function("actionOf", "getSettings", "commit", "parseTimeLabelMode", "parseHoldSpeed", viewSource([
    viewPart("export function handleSettingsClick(", "/** Persist a settings patch"),
  ]) + ";return handleSettingsClick;");
  const actionOf = (node) => ({ node, action: node.dataset.action });
  for (const clock of [true, false]) {
    const commits = [];
    const click = handleSettingsClick(actionOf, () => ({ ...getSettings(), showClock: clock }), (patch) => { commits.push(patch); return true; },
      label.parseTimeLabelMode, label.parseHoldSpeed);
    assert.equal(click({ dataset: { action: "set-time-label", mode: "endsAt" } }), true);
    assert.equal(click({ dataset: { action: "set-time-label", mode: "bogus" } }), true);
    assert.equal(click({ dataset: { action: "toggle-player-clock" } }), true);
    assert.equal(click({ dataset: { action: "toggle-vertical-swipes" } }), true);
    assert.equal(click({ dataset: { action: "set-hold-speed", speed: "2.5" } }), true);
    assert.equal(click({ dataset: { action: "set-hold-speed", speed: "9" } }), true);
    assert.deepEqual(commits, [
      { timeLabelMode: "endsAt" },
      { timeLabelMode: "total" },
      { showClock: !clock },
      { verticalSwipes: true },
      { holdSpeed: 2.5 },
      { holdSpeed: 2 },
    ]);
  }
});

test("vertical volume swipes are local, explicitly enabled, and offered with the hold key hint", () => {
  const base = getSettings();
  assert.equal(base.verticalSwipes, false);
  assert.equal(canonicalizeSettings({ ...base, verticalSwipes: "true" }).verticalSwipes, false);
  const enabled = canonicalizeSettings({ ...base, verticalSwipes: true });
  assert.equal(enabled.verticalSwipes, true);
  assert.doesNotMatch(JSON.stringify(mergeWebappSettingsIntoProfile({}, enabled)), /verticalSwipes/);
  const rows = playbackSection(false, 10, 0, true, enabled);
  assert.match(rowOf(rows, "Swipe to change volume"), /data-action="toggle-vertical-swipes"/);
  assert.match(rowOf(rows, "Swipe to change volume"), /aria-checked="true"/);
  assert.match(rowOf(rows, label.TIME_LABEL_COPY.SETTING_HOLD_SPEED), /Hold H/);
});
