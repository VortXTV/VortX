import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { registerHooks, stripTypeScriptTypes } from "node:module";
import { fileURLToPath } from "node:url";

// Automatic skip on the web: the apps' "Auto-skip intro, recap & credits" (stremiox.autoSkipDelaySeconds, choices
// Off, 5, 10, 15 and 30 seconds, default 5). Only real playback spends the countdown: pause, buffering and seeks
// never do. A cancelled or finished segment never fires again for the same title. The countdown policy is the web
// twin of AutoSkipCountdownPolicy (Apple, SkipSegments.swift). The web field is autoSkipDelaySeconds, on this
// browser only.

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

const auto = await import("./autoSkip.ts");
const settings = await import("./settings.ts");
const { escapeHtml } = await import("./dom.ts");
const { STILL_WATCHING_EPISODE_CHOICES } = await import("./stillWatching.ts");
const { validatePlaybackPatch, hostSettingField } = await import("./nativeHostEdits.ts");
const { mergeWebappSettingsIntoProfile, mergeWebappSettingsPatchIntoProfile, settingsPatchFromDoc } = await import("./syncSettings.ts");

const intro = { kind: "intro", start: 30, end: 90 };
const credits = { kind: "credits", start: 1300, end: 1400 };

/** Feed positions one after another, all with the same flags, and return the last state and decision. */
function run(state, positions, { segment = intro, active = true, delay = 5, media = "ep1", duration = 1400, kinds } = {}) {
  let decision = { kind: "idle" };
  for (const position of positions) {
    ({ state, decision } = auto.advanceAutoSkip(state, { mediaId: media, segment, position, duration, playbackActive: active, delaySeconds: delay, kinds }));
  }
  return { state, decision };
}
const steps = (from, to, by = 0.25) => Array.from({ length: Math.round((to - from) / by) + 1 }, (_, i) => from + i * by);

test("the choices and default are the apps' own", () => {
  assert.deepEqual([...auto.AUTO_SKIP_CHOICES], [0, 5, 10, 15, 30]);
  assert.equal(auto.DEFAULT_AUTO_SKIP_DELAY_SECONDS, 5);
  assert.equal(settings.getSettings().autoSkipDelaySeconds, 5);
});

test("a stored delay is rounded into 0 to 120 seconds, and anything that is not a number reads as the default", () => {
  const cases = [[5, 5], [0, 0], [7.4, 7], [200, 120], [-3, 0], [Infinity, 5], [Number.NaN, 5], ["10", 5], [null, 5], [undefined, 5], [true, 5]];
  for (const [raw, expected] of cases) assert.equal(auto.parseAutoSkipDelay(raw), expected, String(raw));
  const base = settings.getSettings();
  assert.equal(settings.canonicalizeSettings({ ...base, autoSkipDelaySeconds: 30 }).autoSkipDelaySeconds, 30);
  assert.equal(settings.canonicalizeSettings({ ...base, autoSkipDelaySeconds: "<x>" }).autoSkipDelaySeconds, 5);
});

test("playing through the segment counts down and then skips to its end", () => {
  const start = auto.autoSkipState();
  const half = run(start, steps(30, 32.5));
  assert.equal(half.decision.kind, "prompt");
  assert.equal(half.decision.remainingSeconds, 2.5);
  const done = run(half.state, steps(32.75, 35));
  assert.deepEqual(done.decision, { kind: "skip", targetSeconds: 90 });
  assert.equal(auto.isAutoSkipSuppressed(done.state, intro), true, "a finished segment never fires again");
  assert.equal(run(done.state, steps(35.25, 40)).decision.kind, "idle");
});

test("pause and buffering never spend the countdown", () => {
  const paused = run(auto.autoSkipState(), steps(30, 40), { active: false });
  assert.equal(paused.decision.kind, "prompt");
  assert.equal(paused.decision.remainingSeconds, 5);
});

test("a jump of more than two seconds is a seek: the wait starts again, the segment is not cancelled", () => {
  const some = run(auto.autoSkipState(), steps(30, 33));
  assert.equal(some.decision.remainingSeconds, 2);
  const jumped = run(some.state, [40]);
  assert.equal(jumped.decision.kind, "prompt");
  assert.equal(jumped.decision.remainingSeconds, 5);
  const back = run(jumped.state, [35]);
  assert.equal(back.decision.remainingSeconds, 5, "a backward move also restarts the wait");
});

test("the skip target never passes the end of the title", () => {
  const end = run(auto.autoSkipState(), steps(1300, 1305), { segment: credits, duration: 1320 });
  assert.deepEqual(end.decision, { kind: "skip", targetSeconds: 1320 });
});

test("intro and recap opt-outs limit only automation and preserve each episode's real times", () => {
  const recap = { kind: "recap", start: 4, end: 26 };
  for (const [segment, other] of [[intro, recap], [recap, intro]]) {
    const kinds = { intro: true, recap: true, [segment.kind]: false };
    const manual = run(auto.autoSkipState(), steps(segment.start, segment.start + 18), { segment, kinds, delay: 17 });
    assert.equal(manual.decision.kind, "idle");
    assert.equal(auto.isAutoSkipSuppressed(manual.state, segment), false);
    assert.equal(auto.skipButtonView(segment, "Skip", manual.decision, false).hidden, false);
    for (const current of [other, credits]) {
      const positions = steps(current.start, current.start + 17);
      assert.deepEqual(run(auto.autoSkipState(), positions, { segment: current, delay: 17, kinds }).decision,
        { kind: "skip", targetSeconds: current.end });
      assert.equal(run(auto.autoSkipState(), positions, { segment: current, delay: 0, kinds }).decision.kind, "idle");
    }
  }
});

test("Off keeps the manual button and never skips by itself", () => {
  const off = run(auto.autoSkipState(), steps(30, 60), { delay: 0 });
  assert.equal(off.decision.kind, "idle");
  assert.deepEqual(auto.skipButtonView(intro, "Skip Intro", off.decision, false), { hidden: false, text: "Skip Intro", ariaLabel: "Skip Intro (S)", cancel: false });
});

test("cancelling hides the prompt and the segment never fires again for this title, but does for the next one", () => {
  const counting = run(auto.autoSkipState(), steps(30, 31));
  const cancelled = auto.cancelAutoSkip(counting.state, intro);
  assert.equal(auto.isAutoSkipSuppressed(cancelled, intro), true);
  const later = run(cancelled, steps(31.25, 40));
  assert.equal(later.decision.kind, "idle");
  assert.equal(auto.skipButtonView(intro, "Skip Intro", later.decision, auto.isAutoSkipSuppressed(later.state, intro)).hidden, true);
  const next = run(later.state, steps(30, 31), { media: "ep2" });
  assert.equal(next.decision.kind, "prompt", "a new title starts with no memory");
});

test("pressing Skip finishes the segment so it cannot fire again", () => {
  const counting = run(auto.autoSkipState(), steps(30, 31));
  const done = auto.completeAutoSkip(counting.state, intro);
  assert.equal(auto.isAutoSkipSuppressed(done, intro), true);
});

test("leaving the segment clears the countdown; coming back starts it again", () => {
  const counting = run(auto.autoSkipState(), steps(30, 32));
  const outside = run(counting.state, [32.25], { segment: null });
  assert.equal(outside.decision.kind, "idle");
  const again = run(outside.state, [32.5], { segment: intro });
  assert.equal(again.decision.remainingSeconds, 4.75, "only the quarter second played since coming back counts");
});

test("a manual seek invalidates a pending countdown but keeps what was cancelled", () => {
  const cancelled = auto.cancelAutoSkip(run(auto.autoSkipState(), steps(30, 31)).state, intro);
  const sought = auto.invalidatePendingAutoSkip(cancelled, 50);
  assert.equal(auto.isAutoSkipSuppressed(sought, intro), true);
  const pending = run(auto.autoSkipState(), steps(30, 33));
  const reset = auto.invalidatePendingAutoSkip(pending.state, 33);
  assert.equal(run(reset, [33.25]).decision.remainingSeconds, 4.75);
});

test("the button counts down in whole seconds and offers a labelled cancel", () => {
  assert.deepEqual(auto.skipButtonView(intro, "Skip Intro", { kind: "prompt", remainingSeconds: 4.2 }, false),
    { hidden: false, text: "Skip Intro in 5s", ariaLabel: "Skip Intro now (S)", cancel: true });
  assert.equal(auto.skipButtonView(intro, "Skip Intro", { kind: "prompt", remainingSeconds: 0.1 }, false).text, "Skip Intro in 1s");
  assert.equal(auto.skipButtonView(credits, "Skip Credits", { kind: "prompt", remainingSeconds: 3 }, false).text, "Skip Credits in 3s");
  assert.equal(auto.skipButtonView(null, "", { kind: "idle" }, false).hidden, true);
  assert.equal(auto.cancelAutoSkipLabel(intro), "Cancel automatic skip for intro");
});

test("the player controls read the setting, mark the cancel button and count only real playback", () => {
  const source = readFileSync(new URL("./playerControls.ts", import.meta.url), "utf8");
  assert.match(source, /id="pl-skipseg-cancel"[^>]*hidden/);
  assert.match(source, /getSettings\(\)\.autoSkipDelaySeconds/);
  assert.match(source, /advanceAutoSkip\(/);
  assert.match(source, /kinds: autoSkipKinds/);
  assert.match(source, /cancelAutoSkip\(/);
  assert.match(source, /completeAutoSkip\(/);
});

test("the delay never reaches the account", () => {
  const chosen = { ...settings.getSettings(), autoSkipDelaySeconds: 30 };
  assert.throws(() => validatePlaybackPatch({ autoSkipDelaySeconds: 30 }));
  assert.equal(hostSettingField("autoSkipDelaySeconds"), null);
  assert.doesNotMatch(JSON.stringify(mergeWebappSettingsIntoProfile({}, chosen)), /autoSkip/);
  assert.deepEqual(mergeWebappSettingsPatchIntoProfile({}, chosen, ["autoSkipDelaySeconds"]), { playback: {} });
  const doc = { vortx: { updatedAt: 1, profiles: [{ id: "p1", main: true, settings: { playback: { autoSkipDelaySeconds: 30, audioLang: "fr" } } }] } };
  const patch = settingsPatchFromDoc(doc);
  assert.equal(patch.audioLang, "fr");
  assert.equal("autoSkipDelaySeconds" in patch, false);
  for (const file of ["./account.ts", "./syncSettings.ts", "./nativeHostEdits.ts"]) {
    assert.equal(readFileSync(new URL(file, import.meta.url), "utf8").includes("autoSkip"), false, file);
  }
});

/** A slice of the real Settings screen source, from `start` up to (not including) `end`. */
function viewPart(start, end) {
  const source = readFileSync(new URL("../views/settings.ts", import.meta.url), "utf8");
  const offset = source.indexOf(start), limit = source.indexOf(end, offset);
  assert.ok(offset >= 0 && limit > offset, `extraction markers remain exact: ${start}`);
  return source.slice(offset, limit);
}

test("Playback shows the auto-skip choices with the saved one selected, and a press stores a parsed delay", () => {
  const source = stripTypeScriptTypes([
    viewPart("const LANGS", "const SKIP_STEPS"),
    viewPart("const SKIP_STEPS", "const MAX_QUALITY_OPTS"),
    viewPart("function group(", "function row("),
    viewPart("function row(", "function profilesSection("),
    "const previewSettings = null;",
    viewPart("function previewTuning(", "function previewRow("),
    viewPart("function playbackSection(", "function notificationsSection("),
    viewPart("function segmented(", "function toggle("),
    viewPart("function toggle(", "/** A -/+ stepper"),
  ].join("\n").replace(/^export /gm, ""), { mode: "strip" });
  const copy = { SETTING_TIME_LABEL: "Time", SETTING_TIME_LABEL_DESCRIPTION: "", MODE_TOTAL: "Total", MODE_REMAINING: "Left",
    MODE_ENDS_AT: "Ends", SETTING_CLOCK: "Clock", SETTING_CLOCK_DESCRIPTION: "", SETTING_HOLD_SPEED: "Hold", SETTING_HOLD_SPEED_DESCRIPTION: "" };
  const playbackSection = Function("activeProfile", "previewRow", "escapeHtml", "TIME_LABEL_COPY", "HOLD_SPEED_CHOICES", "holdPill", "AUTO_SKIP_CHOICES", "STILL_WATCHING_EPISODE_CHOICES",
    source + ";return playbackSection;")(() => ({}), () => "", escapeHtml, copy, [2], () => ({ text: "2x" }), auto.AUTO_SKIP_CHOICES, STILL_WATCHING_EPISODE_CHOICES);
  const markup = playbackSection(false, 10, 0, true, { ...settings.getSettings(), autoSkipDelaySeconds: 15 });
  assert.match(markup, /<span>Auto-skip intro, recap &amp; credits<\/span>/);
  for (const [value, label] of [[0, "Off"], [5, "5s"], [10, "10s"], [15, "15s"], [30, "30s"]]) {
    const selected = value === 15 ? " selected" : "";
    assert.ok(markup.includes(`<button class="seg${selected}" aria-pressed="${selected ? "true" : "false"}" data-action="set-auto-skip" data-delay="${value}">${label}</button>`), `${value} chip`);
  }

  const click = Function("actionOf", "getSettings", "commit", "parseAutoSkipDelay", stripTypeScriptTypes(
    viewPart("export function handleSettingsClick(", "/** Persist a settings patch").replace(/^export /gm, ""), { mode: "strip" }) +
    ";return handleSettingsClick;")((node) => ({ node, action: node.dataset.action }), settings.getSettings, (patch) => patch, auto.parseAutoSkipDelay);
  assert.deepEqual(click({ dataset: { action: "set-auto-skip", delay: "30" } }), { autoSkipDelaySeconds: 30 });
  assert.deepEqual(click({ dataset: { action: "set-auto-skip", delay: "0" } }), { autoSkipDelaySeconds: 0 });
  assert.deepEqual(click({ dataset: { action: "set-auto-skip", delay: "junk" } }), { autoSkipDelaySeconds: 5 });
});

test("cancelling a cue also covers the equivalent replacement cut, without suppressing a different chapter", () => {
  const cancelled = auto.cancelAutoSkip(run(auto.autoSkipState(), steps(30, 31)).state, intro);
  const aligned = { kind: "intro", start: 31, end: 92 };
  const disjoint = { kind: "intro", start: 120, end: 160 };
  assert.equal(auto.isAutoSkipSuppressed(cancelled, aligned), true);
  assert.equal(run(cancelled, steps(35, 42), { segment: aligned }).decision.kind, "idle");
  assert.equal(run(cancelled, steps(120, 125), { segment: disjoint }).decision.kind, "skip");
  assert.equal(run(cancelled, steps(31, 36), { segment: aligned, media: "ep2" }).decision.kind, "skip");
});
