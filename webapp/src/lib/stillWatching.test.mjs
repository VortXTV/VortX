import { test, beforeEach } from "node:test";
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { registerHooks, stripTypeScriptTypes } from "node:module";
import { fileURLToPath } from "node:url";

// "Still watching?" on the web: the apps' vortx.stillWatchingPrompt (default on) and vortx.stillWatchingAfterEpisodes
// (choices 2, 3, 4, 5, 6, 8 and 10, default 4, never below 1). After that many episodes in a row that started by
// themselves with no press or click, or after 4 hours with no activity while playing, the player pauses and asks.
// Continue rolls on (or resumes); Stop leaves the player. The web fields keep the apps' names, on this browser only.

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

const still = await import("./stillWatching.ts");
const settings = await import("./settings.ts");
const { escapeHtml } = await import("./dom.ts");
const { AUTO_SKIP_CHOICES } = await import("./autoSkip.ts");
const { validatePlaybackPatch, hostSettingField } = await import("./nativeHostEdits.ts");
const { mergeWebappSettingsIntoProfile, mergeWebappSettingsPatchIntoProfile, settingsPatchFromDoc } = await import("./syncSettings.ts");

const HOUR = 60 * 60 * 1000;

/** A guard over a fake player: a clock, a playing flag and a log of what the guard asked the player to do. */
function harness({ enabled = true, afterEpisodes = 4, playing = true } = {}) {
  const world = { now: 0, playing, enabled, afterEpisodes, log: [] };
  const guard = still.createStillWatchingGuard({
    settings: () => ({ enabled: world.enabled, afterEpisodes: world.afterEpisodes }),
    now: () => world.now,
    isPlaying: () => world.playing,
    pause: () => world.log.push("pause"),
    resume: () => world.log.push("resume"),
    show: (reason) => world.log.push(`show:${reason}`),
    hide: () => world.log.push("hide"),
    leave: () => world.log.push("leave"),
  });
  const next = () => world.log.push("next");
  return { world, guard, next };
}

beforeEach(() => still.resetBingeStreak());

test("the choices and defaults are the apps' own", () => {
  assert.deepEqual([...still.STILL_WATCHING_EPISODE_CHOICES], [2, 3, 4, 5, 6, 8, 10]);
  assert.equal(still.DEFAULT_STILL_WATCHING_AFTER_EPISODES, 4);
  assert.equal(still.STILL_WATCHING_IDLE_MS, 4 * HOUR);
  assert.equal(still.STILL_WATCHING_POLL_MS, 15_000);
  assert.equal(settings.getSettings().stillWatchingPrompt, true);
  assert.equal(settings.getSettings().stillWatchingAfterEpisodes, 4);
});

test("a stored episode count is a whole number of at least 1, and anything that is not a number reads as 4", () => {
  const cases = [[4, 4], [10, 10], [0, 1], [-3, 1], [2.6, 3], [500, 100], [Number.NaN, 4], [Infinity, 4], ["6", 4], [null, 4], [true, 4]];
  for (const [raw, expected] of cases) assert.equal(still.parseStillWatchingEpisodes(raw), expected, String(raw));
  const base = settings.getSettings();
  const odd = settings.canonicalizeSettings({ ...base, stillWatchingPrompt: "no", stillWatchingAfterEpisodes: "<x>" });
  assert.equal(odd.stillWatchingPrompt, true);
  assert.equal(odd.stillWatchingAfterEpisodes, 4);
  const chosen = settings.canonicalizeSettings({ ...base, stillWatchingPrompt: false, stillWatchingAfterEpisodes: 2 });
  assert.equal(chosen.stillWatchingPrompt, false);
  assert.equal(chosen.stillWatchingAfterEpisodes, 2);
});

test("the binge boundary counts this advance, then asks once the count reaches the setting", () => {
  assert.deepEqual(still.bingeBoundary(0, true, 4), { streak: 1, prompt: false });
  assert.deepEqual(still.bingeBoundary(3, true, 4), { streak: 4, prompt: true });
  assert.deepEqual(still.bingeBoundary(3, false, 4), { streak: 4, prompt: false });
  assert.deepEqual(still.bingeBoundary(0, true, 0), { streak: 1, prompt: true }, "a count below 1 reads as 1");
});

test("three episodes roll straight on and the fourth in a row pauses and asks first", () => {
  const { world, guard, next } = harness();
  for (let i = 0; i < 3; i++) guard.atEpisodeEnd(next);
  assert.deepEqual(world.log, ["next", "next", "next"]);
  guard.atEpisodeEnd(next);
  assert.deepEqual(world.log.slice(3), ["pause", "show:binge"]);
  assert.equal(guard.isPrompting(), true);
  guard.continueWatching();
  assert.deepEqual(world.log.slice(5), ["hide", "next"], "Continue rolls on to the episode that was waiting");
  assert.equal(still.bingeStreak(), 0, "and the count starts again");
});

test("the count lives across episodes, since every episode mounts a new player", () => {
  for (let i = 0; i < 3; i++) {
    const { world, guard, next } = harness();
    guard.atEpisodeEnd(next);
    assert.deepEqual(world.log, ["next"]);
  }
  const { world, guard, next } = harness();
  guard.atEpisodeEnd(next);
  assert.deepEqual(world.log, ["pause", "show:binge"]);
});

test("any press, click or key starts the count again", () => {
  const { world, guard, next } = harness();
  for (let i = 0; i < 3; i++) guard.atEpisodeEnd(next);
  guard.noteInteraction();
  for (let i = 0; i < 3; i++) guard.atEpisodeEnd(next);
  assert.deepEqual(world.log, Array(6).fill("next"));
});

test("with the prompt off, episodes always roll on and a long idle stretch never interrupts", () => {
  const { world, guard, next } = harness({ enabled: false });
  for (let i = 0; i < 12; i++) guard.atEpisodeEnd(next);
  world.now = 10 * HOUR;
  guard.tick();
  assert.deepEqual(world.log, Array(12).fill("next"));
});

test("four hours of playing with no activity pauses and asks; Continue resumes the same title", () => {
  const { world, guard } = harness();
  world.now = 4 * HOUR - 1;
  guard.tick();
  assert.deepEqual(world.log, []);
  world.now = 4 * HOUR;
  guard.tick();
  guard.tick();
  assert.deepEqual(world.log, ["pause", "show:idle"], "asks once, not on every poll");
  guard.continueWatching();
  assert.deepEqual(world.log.slice(2), ["hide", "resume"]);
  world.now = 6 * HOUR;
  guard.tick();
  assert.equal(world.log.length, 4, "Continue counts as activity, so the next ask is four hours away");
});

test("a paused or buffering title is never interrupted, and activity pushes the deadline out", () => {
  const { world, guard } = harness({ playing: false });
  world.now = 5 * HOUR;
  guard.tick();
  assert.deepEqual(world.log, []);
  guard.noteInteraction();
  world.playing = true;
  world.now = 8 * HOUR;
  guard.tick();
  assert.deepEqual(world.log, [], "the deadline moved to 9 hours");
  world.now = 9 * HOUR;
  guard.tick();
  assert.deepEqual(world.log, ["pause", "show:idle"]);
});

test("Stop leaves the player and never starts the waiting episode", () => {
  const { world, guard, next } = harness({ afterEpisodes: 2 });
  guard.atEpisodeEnd(next);
  guard.atEpisodeEnd(next);
  guard.stop();
  assert.deepEqual(world.log, ["next", "pause", "show:binge", "hide", "leave"]);
  assert.equal(guard.isPrompting(), false);
});

test("the prompt copy names what happened", () => {
  assert.equal(still.STILL_WATCHING_COPY.title, "Still watching?");
  assert.equal(still.STILL_WATCHING_COPY.idle, "Playback paused after a long stretch with no activity.");
  assert.equal(still.STILL_WATCHING_COPY.binge, "Paused before the next episode, after several in a row.");
});

test("the player controls own the guard and its accessible dialog; the player hands episode ends to it", () => {
  const controls = readFileSync(new URL("./playerControls.ts", import.meta.url), "utf8");
  assert.match(controls, /createStillWatchingGuard\(/);
  assert.match(controls, /id="pl-still"[^>]*role="dialog"[^>]*aria-modal="true"[^>]*hidden/);
  assert.match(controls, /aria-label="Stop watching"/);
  assert.match(controls, /aria-label="Continue watching"/);
  assert.match(controls, /atEpisodeEnd\(next: \(\) => void\): void;/);
  const player = readFileSync(new URL("./player.ts", import.meta.url), "utf8");
  assert.match(player, /const finish = \(\) => \{[\s\S]*?advanceAfterEnded\(admitted\);[\s\S]*?\n  \};/);
  assert.match(player, /video\.addEventListener\("ended", \(\) => \{[\s\S]*?else finish\(\);[\s\S]*?\}\);/);
  assert.match(player, /function advanceAfterEnded\(admitted: \(\) => boolean\): void \{/);
  assert.doesNotMatch(player, /sessionOptions\.onNextEpisode\?\.\(\);/, "the end of an episode no longer rolls on unasked");
});

test("the prompt settings never reach the account", () => {
  const chosen = { ...settings.getSettings(), stillWatchingPrompt: false, stillWatchingAfterEpisodes: 2 };
  assert.throws(() => validatePlaybackPatch({ stillWatchingPrompt: false }));
  assert.throws(() => validatePlaybackPatch({ stillWatchingAfterEpisodes: 2 }));
  assert.equal(hostSettingField("stillWatchingPrompt"), null);
  assert.doesNotMatch(JSON.stringify(mergeWebappSettingsIntoProfile({}, chosen)), /stillWatching/);
  assert.deepEqual(mergeWebappSettingsPatchIntoProfile({}, chosen, ["stillWatchingPrompt", "stillWatchingAfterEpisodes"]), { playback: {} });
  const doc = { vortx: { updatedAt: 1, profiles: [{ id: "p1", main: true, settings: { playback: { stillWatchingPrompt: false, audioLang: "fr" } } }] } };
  const patch = settingsPatchFromDoc(doc);
  assert.equal(patch.audioLang, "fr");
  assert.equal("stillWatchingPrompt" in patch, false);
  for (const file of ["./account.ts", "./syncSettings.ts", "./nativeHostEdits.ts"]) {
    assert.equal(readFileSync(new URL(file, import.meta.url), "utf8").includes("stillWatching"), false, file);
  }
});

/** A slice of the real Settings screen source, from `start` up to (not including) `end`. */
function viewPart(start, end) {
  const source = readFileSync(new URL("../views/settings.ts", import.meta.url), "utf8");
  const offset = source.indexOf(start), limit = source.indexOf(end, offset);
  assert.ok(offset >= 0 && limit > offset, `extraction markers remain exact: ${start}`);
  return source.slice(offset, limit);
}

test("Playback shows the prompt switch, and the episode count only while the prompt is on", () => {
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
  const playbackSection = Function("activeProfile", "previewRow", "escapeHtml", "TIME_LABEL_COPY", "HOLD_SPEED_CHOICES", "holdPill", "AUTO_SKIP_CHOICES",
    "STILL_WATCHING_EPISODE_CHOICES", source + ";return playbackSection;")(() => ({}), () => "", escapeHtml, copy, [2], () => ({ text: "2x" }),
    AUTO_SKIP_CHOICES, still.STILL_WATCHING_EPISODE_CHOICES);

  const on = playbackSection(false, 10, 0, true, { ...settings.getSettings(), stillWatchingAfterEpisodes: 6 });
  assert.match(on, /<span>Still watching prompt<\/span>/);
  assert.ok(on.includes(`role="switch" aria-checked="true" aria-label="Still watching prompt" data-action="toggle-still-watching"`));
  assert.match(on, /<span>Ask after this many episodes<\/span>/);
  for (const n of [2, 3, 4, 5, 6, 8, 10]) {
    const selected = n === 6 ? " selected" : "";
    assert.ok(on.includes(`<button class="seg${selected}" aria-pressed="${selected ? "true" : "false"}" data-action="set-still-watching-after" data-episodes="${n}">${n}</button>`), `${n} chip`);
  }
  const off = playbackSection(false, 10, 0, true, { ...settings.getSettings(), stillWatchingPrompt: false });
  assert.ok(off.includes(`aria-checked="false" aria-label="Still watching prompt"`));
  assert.doesNotMatch(off, /Ask after this many episodes/);

  const click = Function("actionOf", "getSettings", "commit", "parseStillWatchingEpisodes", stripTypeScriptTypes(
    viewPart("export function handleSettingsClick(", "/** Persist a settings patch").replace(/^export /gm, ""), { mode: "strip" }) +
    ";return handleSettingsClick;")((node) => ({ node, action: node.dataset.action }), settings.getSettings, (patch) => patch,
    still.parseStillWatchingEpisodes);
  assert.deepEqual(click({ dataset: { action: "toggle-still-watching" } }), { stillWatchingPrompt: false });
  assert.deepEqual(click({ dataset: { action: "set-still-watching-after", episodes: "8" } }), { stillWatchingAfterEpisodes: 8 });
  assert.deepEqual(click({ dataset: { action: "set-still-watching-after", episodes: "junk" } }), { stillWatchingAfterEpisodes: 4 });
});
