import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { registerHooks, stripTypeScriptTypes } from "node:module";
import { fileURLToPath } from "node:url";

// The Game controller setting on the web: one device-local field (controllerEnabled) in vortx.web.settings.v1,
// off by default, shown in Settings with the button names of the pad used last, rides in the local backup with
// the rest of the settings blob, and never written to the account (the pinned engine's parser rejects unknown
// keys and would fail the whole edit). The apps use the same key, vortx.input.controllerEnabled.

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

const fixture = JSON.parse(readFileSync(new URL("../../../scripts/fixtures/controller-actions-v1.json", import.meta.url), "utf8"));
const { getSettings, canonicalizeSettings } = await import("./settings.ts");
const pad = await import("./gamepad.ts");
const { escapeHtml } = await import("./dom.ts");
const { validatePlaybackPatch, hostSettingField } = await import("./nativeHostEdits.ts");
const { mergeWebappSettingsIntoProfile, mergeWebappSettingsPatchIntoProfile, settingsPatchFromDoc } = await import("./syncSettings.ts");
const SETTINGS_KEY = "vortx.web.settings.v1";
const FIELD = fixture.setting.webField;

test("the web field carries the shared name and is off until turned on", () => {
  assert.equal(FIELD, "controllerEnabled");
  assert.equal(getSettings()[FIELD], fixture.setting.default);
  assert.equal(fixture.setting.default, false);
});

test("the canonical form keeps true or false and reads anything else as off", () => {
  const base = getSettings();
  assert.equal(canonicalizeSettings({ ...base, [FIELD]: true })[FIELD], true);
  assert.equal(canonicalizeSettings({ ...base, [FIELD]: false })[FIELD], false);
  for (const junk of ["true", 1, null, {}, undefined]) assert.equal(canonicalizeSettings({ ...base, [FIELD]: junk })[FIELD], false, String(junk));
  const { [FIELD]: _gone, ...older } = base;
  assert.equal(canonicalizeSettings(older)[FIELD], false, "a settings blob from before the field");
});

test("a stored choice survives a reload, and junk from an old or hostile backup reads as off", async () => {
  const cases = [[{ [FIELD]: true }, true], [{ [FIELD]: false }, false], [{ subtitleLang: "fr" }, false], [{ [FIELD]: "<img>" }, false]];
  try {
    for (const [index, [saved, expected]] of cases.entries()) {
      store.set(SETTINGS_KEY, JSON.stringify(saved));
      const fresh = await import(`./settings.ts?controller=${index}`);
      assert.equal(fresh.getSettings()[FIELD], expected, JSON.stringify(saved));
    }
  } finally {
    store.delete(SETTINGS_KEY);
  }
});

test("the setting never reaches the account and rides in the local backup with the settings blob", () => {
  const chosen = { ...getSettings(), [FIELD]: true };
  for (const field of [FIELD, fixture.setting.key]) {
    assert.throws(() => validatePlaybackPatch({ [field]: true }), `${field} is not in the playback intent allowlist`);
    assert.equal(hostSettingField(field), null, `${field} is not a host setting`);
  }
  assert.doesNotMatch(JSON.stringify(mergeWebappSettingsIntoProfile({}, chosen)), /controllerEnabled|vortx\.input/);
  assert.deepEqual(mergeWebappSettingsPatchIntoProfile({}, chosen, [FIELD]), { playback: {} });
  const doc = { vortx: { updatedAt: 1, profiles: [{ id: "p1", main: true, settings: { playback: { [FIELD]: true, audioLang: "fr" } } }] } };
  const patch = settingsPatchFromDoc(doc);
  assert.equal(patch.audioLang, "fr", "the document shape is one the read-down reads");
  assert.equal(FIELD in patch, false, "read-down never sets the switch from an account document");
  for (const file of ["./account.ts", "./syncSettings.ts", "./nativeHostEdits.ts"]) {
    const source = readFileSync(new URL(file, import.meta.url), "utf8");
    assert.equal(source.includes(FIELD), false, `${file} names no sync list entry for ${FIELD}`);
    assert.equal(source.includes("vortx.input"), false, `${file} names no vortx.input key`);
  }
  const backup = readFileSync(new URL("./store.ts", import.meta.url), "utf8");
  assert.match(backup, /const BACKUP_KEYS = \[\s*"vortx\.web\.settings\.v1"/, "the whole settings blob is in the local backup");
});

/** A slice of the real Settings screen source, from `start` up to (not including) `end`. */
function viewPart(start, end) {
  const source = readFileSync(new URL("../views/settings.ts", import.meta.url), "utf8");
  const offset = source.indexOf(start), limit = source.indexOf(end, offset);
  assert.ok(offset >= 0 && limit > offset, `extraction markers remain exact: ${start}`);
  return source.slice(offset, limit);
}
const viewSource = (parts) => stripTypeScriptTypes(parts.join("\n").replace(/^export /gm, ""), { mode: "strip" });

test("Settings shows a Game controller switch that names the buttons of the pad in use", () => {
  const controllerSection = Function("escapeHtml", "controllerSettingDescription", viewSource([
    viewPart("function group(", "function row("),
    viewPart("function row(", "function profilesSection("),
    viewPart("function controllerSection(", "function backupSection("),
    viewPart("function toggle(", "/** A -/+ stepper"),
  ]) + ";return controllerSection;")(escapeHtml, pad.controllerSettingDescription);
  for (const [on, family] of [[false, null], [true, "dualsense"], [false, "nintendo"]]) {
    const markup = controllerSection(on, family);
    assert.ok(markup.includes(`<span class="settings-eyebrow t-eyebrow">Game controller</span>`));
    assert.ok(markup.includes("<span>Use a game controller</span>"));
    assert.ok(markup.includes(escapeHtml(pad.controllerSettingDescription(family))));
    assert.ok(markup.includes('data-action="toggle-controller"'));
    assert.ok(markup.includes(`aria-checked="${on}"`), `the switch reads ${on}`);
    assert.ok(markup.includes('aria-label="Use a game controller"'), "the switch has its own spoken name");
  }
  const page = viewPart("export function renderSettings(", "function group(");
  assert.match(page, /controllerSection\(s\.controllerEnabled, connectedControllerFamily\(\)\)/);
});

test("a change in Settings repaints the page and puts focus back on the control that made it", () => {
  const calls = [];
  const host = { id: "settings-host", querySelector(selector) {
    assert.equal(selector, "#settings-search");
    return { value: "" };
  } };
  const mark = { tag: "BUTTON", data: [["action", "toggle-controller"]] };
  const installed = [{ id: "test" }];
  const rerender = Function("host", "renderSettings", "markFocus", "restoreFocus", "installed", viewSource([
    viewPart("function rerender(", "function clampScale("),
  ]) + ";return rerender;")(
    host,
    (target, addons) => { assert.equal(addons, installed); calls.push(["render", target]); },
    (root) => { calls.push(["mark", root]); return mark; },
    (root, marked) => calls.push(["restore", root, marked]),
    installed,
  );
  rerender();
  assert.deepEqual(calls, [["mark", host], ["render", host], ["restore", host, mark]]);
  const noHost = Function("host", "renderSettings", "markFocus", "restoreFocus", viewSource([
    viewPart("function rerender(", "function clampScale("),
  ]) + ";return rerender;")(null, () => calls.push("render"), () => calls.push("mark"), () => calls.push("restore"));
  calls.length = 0;
  noHost();
  assert.deepEqual(calls, [], "before the screen first paints there is nothing to repaint");
});

test("pressing the switch flips the stored value", () => {
  const handleSettingsClick = Function("actionOf", "getSettings", "commit", viewSource([
    viewPart("export function handleSettingsClick(", "/** Persist a settings patch"),
  ]) + ";return handleSettingsClick;");
  const actionOf = (node) => ({ node, action: node.dataset.action });
  for (const on of [true, false]) {
    const commits = [];
    const click = handleSettingsClick(actionOf, () => ({ ...getSettings(), [FIELD]: on }), (patch) => { commits.push(patch); return true; });
    assert.equal(click({ dataset: { action: "toggle-controller" } }), true);
    assert.deepEqual(commits, [{ [FIELD]: !on }]);
  }
});
