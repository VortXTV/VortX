import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { registerHooks } from "node:module";
import { fileURLToPath } from "node:url";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

// The web Timing surfaces (design S2, S3 and S5, task W5), driven through the real player controls on a
// small DOM: the Timing group, the frame rate list, the line picker and the ear bar. A stand-in for the
// player runs the real timing machine, so each test checks what the viewer would see and what the player is
// asked to do.

registerHooks({
  resolve(specifier, context, next) {
    if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
      const candidate = new URL(specifier + ".ts", context.parentURL);
      if (existsSync(fileURLToPath(candidate))) return { url: candidate.href, shortCircuit: true };
    }
    return next(specifier, context);
  },
});

globalThis.HTMLElement = class extends EventTarget {};
const dom = createFakeDom({ Base: globalThis.HTMLElement });
globalThis.document = dom.document;
// Auto-hide and toast timers never need to fire here.
globalThis.window = Object.assign(new EventTarget(), { setTimeout: () => 0, clearTimeout: () => {} });

const { mountControls } = await import("./playerControls.ts");
const { initialTiming, reduceTiming, statusText } = await import("./subtitleTiming.ts");
const { NOTICE_SECONDS, TIMING_COPY } = await import("./subtitleTimingContract.ts");

const CONTEXT = { settingOn: true, communityGate: false, playerCanCheck: false, delayAvailable: true, postsCommunity: false };
const fill = (id, values) => Object.entries(values).reduce((text, [name, value]) => text.replaceAll(`{${name}}`, value), TIMING_COPY[id]);

class FakeVideo extends EventTarget {
  currentTime = 0; duration = 7200; paused = false; muted = false; volume = 1; playbackRate = 1; plays = 0; style = {};
  textTracks = [{ kind: "subtitles", language: "fr", label: "FR", mode: "showing" }];
  play() { this.plays += 1; this.paused = false; this.dispatchEvent(new Event("play")); return Promise.resolve(); }
  pause() { if (this.paused) return; this.paused = true; this.dispatchEvent(new Event("pause")); }
  seek(seconds) { this.currentTime = seconds; this.dispatchEvent(new Event("seeking")); }
}

/** Real controls over a stand-in player: actions run through the timing machine as player.ts runs them. */
function mount(cues, { key = "addon:one", onSubtitleFile, canSeek } = {}) {
  const host = dom.document.createElement("div");
  dom.document.body.appendChild(host);
  const video = new FakeVideo();
  const actions = [];
  const notices = [];
  let machine = reduceTiming(initialTiming(CONTEXT), { type: "mount", subtitleKey: key, kind: "addon", eligible: true, record: null }).state;
  let active = { key, cues };
  let controller = null;
  controller = mountControls(host, video, {
    title: "Timing",
    skipStep: 10,
    onSelectSubtitle() {},
    onSubtitleFile, canSeek,
    timing: () => ({ state: machine, status: statusText(machine), active }),
    onTimingAction(action) {
      actions.push(action);
      const result = reduceTiming(machine, action);
      machine = result.state;
      for (const effect of result.effects) if (effect.effect === "showNotice") notices.push(effect.text);
      controller.setTimingStatus(statusText(machine));
      controller.refreshSubtitles();
      return true;
    },
  });
  const menu = host.querySelector("#pl-menu-subs");
  const bar = host.querySelector("#pl-earbar");
  const ui = {
    host, video, actions, notices, menu, bar, controller,
    setActive(next) { active = next; },
    status: () => statusText(machine),
    toasts: () => host.querySelectorAll(".pl-flash").map((toast) => toast.textContent),
    /** The timing notices on screen: the one slot's text while it shows. */
    timingNotices: () => host.querySelectorAll(".pl-timing-notice:not([hidden])").map((notice) => notice.textContent),
    openMenu() { if (menu.hidden) host.querySelector("#pl-subs-btn").click(); },
    row: (id) => menu.querySelector(`[data-action="player-timing"][data-value="${id}"]`),
    rows: () => menu.querySelectorAll('[data-action="player-timing"]').map((row) => row.dataset.value),
    lines: () => menu.querySelectorAll('[data-action="player-timing-line"]'),
    line: (index) => menu.querySelector(`[data-action="player-timing-line"][data-value="${index}"]`),
    pauseControl: () => menu.querySelector('[data-action="player-timing-pause"]'),
    search: () => menu.querySelector('input[data-action="player-timing-search"]'),
    clearSearch: () => menu.querySelector('[data-action="player-timing-search-clear"]'),
    searchStatus: () => menu.querySelector("#pl-line-search-status"),
    listed: () => menu.querySelectorAll('[data-action="player-timing-line"]').map((line) => Number(line.dataset.value)),
    best: () => menu.querySelectorAll('[data-action="player-timing-line"][aria-current="true"]').map((line) => Number(line.dataset.value)),
    /** Types `text` into the line search box as the browser would: the box keeps focus and its value. */
    type(text) {
      const box = ui.search();
      box.focus();
      box.value = text;
      box.dispatchEvent(new FakeEvent("input", { bubbles: true }));
    },
    /** Moves focus to `element` as a keyboard or remote does, with the focusin the browser sends. */
    focusOn(element) {
      element.focus();
      element.dispatchEvent(new FakeEvent("focusin", { bubbles: true }));
    },
    earButton: (value) => bar.querySelector(`[data-value="${value}"]`),
    pointerClick(element) { element.dispatchEvent(new FakeEvent("click", { bubbles: true, detail: 1 })); },
    dispose() { controller.dispose(); host.remove(); },
  };
  return ui;
}

const LINES = [
  { startMs: 60_000, endMs: 62_000, text: "First line" },
  { startMs: 69_000, endMs: 70_500, text: "Second line" },
  { startMs: 400_000, endMs: 401_000, text: "Much later" },
];

test("the Timing group shows the status line and the machine's rows; a step changes the hand value and keeps focus", () => {
  const ui = mount(LINES);
  ui.openMenu();
  const headers = ui.menu.querySelectorAll(".pl-menu-h").map((header) => header.textContent);
  assert.deepEqual(headers, ["Subtitles", TIMING_COPY.H_TIMING, "Size", "Background", "Subtitle style",
    "Preview and position", "Text colour", "Caption position", "Background colour", "Bold text", "Outline",
    "Text opacity", "Background opacity", "Style 1", "Style 2",
    "Reset style"], "Timing sits after the subtitle list and before the appearance controls");
  assert.equal(ui.menu.querySelector("#pl-timing-status").textContent, TIMING_COPY.ST_ORIGINAL_PLAYER);
  assert.deepEqual(ui.rows(), ["R_STEP_EARLIER_COARSE", "R_STEP_LATER_COARSE", "R_STEP_EARLIER_FINE", "R_STEP_LATER_FINE", "R_LINE", "R_TAP", "R_RATIO"]);
  assert.equal(ui.row("R_LINE").querySelector(".pl-menu-detail").textContent, "Pause on a line, pick it");
  assert.equal(ui.row("R_STEP_EARLIER_COARSE").textContent, TIMING_COPY.R_STEP_EARLIER_COARSE);

  ui.row("R_STEP_LATER_COARSE").focus();
  ui.row("R_STEP_LATER_COARSE").click();
  ui.row("R_STEP_EARLIER_FINE").focus();
  ui.row("R_STEP_EARLIER_FINE").click();
  assert.deepEqual(ui.actions, [{ type: "step", deltaSeconds: 0.5 }, { type: "step", deltaSeconds: -0.1 }]);
  assert.equal(ui.menu.querySelector("#pl-timing-status").textContent, fill("ST_HAND", { d: "+0.4" }));
  assert.equal(ui.row("R_BACK_AUTO")?.textContent, TIMING_COPY.R_BACK_AUTO, "a hand value offers the way back");
  assert.equal(dom.document.activeElement, ui.row("R_STEP_EARLIER_FINE"), "focus stays on the row after the menu is redrawn");

  ui.row("R_BACK_AUTO").click();
  assert.deepEqual(ui.actions.at(-1), { type: "backToAutomatic" });
  assert.equal(ui.status(), TIMING_COPY.ST_ORIGINAL_PLAYER);
  assert.deepEqual(ui.notices, [TIMING_COPY.N_NO_AUTO], "the web player says automatic timing is not here");
  ui.dispose();
});

test("a track the browser owns shows the fixed timing lines and no rows; with subtitles off there is no Timing group", () => {
  const ui = mount(LINES);
  ui.setActive(null);
  ui.openMenu();
  const statuses = ui.menu.querySelectorAll(".pl-menu-status").map((line) => line.textContent);
  assert.deepEqual(statuses, [TIMING_COPY.ST_FIXED, TIMING_COPY.ST_FIXED_HINT]);
  assert.deepEqual(ui.rows(), []);
  assert.equal(ui.menu.querySelector("#pl-timing-status"), null, "the fixed lines never follow the machine's status");
  ui.controller.setTimingStatus(TIMING_COPY.ST_ORIGINAL);
  assert.equal(ui.menu.querySelector(".pl-menu-status").textContent, TIMING_COPY.ST_FIXED);

  ui.video.textTracks[0].mode = "disabled";
  ui.controller.refreshSubtitles();
  assert.equal(ui.menu.querySelectorAll(".pl-menu-h").some((header) => header.textContent === TIMING_COPY.H_TIMING), false);
  ui.dispose();
});

test("the line tool anchors on a pause, never on the open moment, and resumes only after its own pause", () => {
  const ui = mount(LINES);
  ui.video.currentTime = 75;
  ui.openMenu();
  ui.row("R_LINE").click();
  assert.equal(ui.menu.querySelector(".pl-menu-status").textContent, TIMING_COPY.T_LINE_PROMPT);
  assert.equal(ui.lines().length, 0, "opened while playing: no list yet, so no line can be picked");
  assert.equal(dom.document.activeElement, ui.pauseControl());
  assert.deepEqual(ui.actions, [], "nothing is computed from the open moment");

  // The viewer pauses with the player's own controls: the list shows, the nearest line focused.
  ui.video.currentTime = 70;
  ui.video.pause();
  assert.deepEqual(ui.lines().map((line) => line.querySelector(".pl-line-time").textContent), ["1:00", "1:09"]);
  assert.equal(dom.document.activeElement, ui.line(1));
  ui.line(1).click();
  // 70 s paused, less the reaction time, against a line shown at 69 s: +0.75 s on the 0.1 s grid.
  assert.deepEqual(ui.actions, [{ type: "toolDelta", tool: "line", deltaSeconds: 0.8 }]);
  assert.deepEqual(ui.notices, [fill("N_HAND", { d: "+0.8" })]);
  assert.equal(ui.menu.hidden, true, "picking a line closes the picker");
  assert.equal(ui.video.paused, true, "the viewer's own pause is not undone");

  // The tool's own Pause control: a seek drops the anchor, and a pick resumes playback.
  ui.video.play();
  ui.video.currentTime = 70.3;
  ui.openMenu();
  ui.row("R_LINE").click();
  ui.pauseControl().click();
  assert.equal(ui.video.paused, true);
  assert.equal(ui.lines().length, 2);
  ui.video.seek(200);
  assert.ok(ui.pauseControl(), "a seek sends the tool back to waiting");
  ui.video.play();
  ui.video.currentTime = 70.6;
  ui.pauseControl().click();
  const plays = ui.video.plays;
  ui.line(1).click();
  // Shown at 69.8 s with the +0.8 s hand value; paused at 70.6 s: 70 350 - 69 800 = +0.55 s, so +0.6 more.
  assert.deepEqual(ui.actions.at(-1), { type: "toolDelta", tool: "line", deltaSeconds: 0.6 });
  assert.equal(ui.status(), fill("ST_HAND", { d: "+1.4" }));
  assert.equal(ui.video.plays, plays + 1, "the tool's own pause is resumed");
  assert.equal(ui.video.paused, false);
  ui.dispose();
});

test("opened while paused the list shows at once; a seek since the pause makes it wait for a new pause", () => {
  const ui = mount(LINES);
  ui.video.currentTime = 62;
  ui.video.pause();
  ui.openMenu();
  ui.row("R_LINE").click();
  assert.equal(ui.pauseControl(), null);
  assert.equal(dom.document.activeElement, ui.line(0), "the line nearest the paused position");
  dom.document.activeElement.dispatchEvent(keydown("Escape"));

  ui.video.seek(65);
  ui.row("R_LINE").click();
  assert.ok(ui.pauseControl(), "after a seek the paused position is not a line the viewer heard");
  ui.dispose();
});

test("two matched lines far enough apart apply the frame rate fix they measure, with the notice", () => {
  // A 25 fps file on 24 fps video: every line shows at its file time x 25 / 24.
  const ui = mount([
    { startMs: 100_000, endMs: 101_000, text: "Early" },
    { startMs: 1_000_000, endMs: 1_001_000, text: "Late" },
  ]);
  const pauseAt = (seconds) => { ui.video.currentTime = seconds; ui.video.play(); ui.video.pause(); };
  ui.openMenu();
  pauseAt(104.417); // the early line starts at 104.167 s in the video
  ui.row("R_LINE").click();
  ui.line(0).click();
  assert.deepEqual(ui.actions, [{ type: "toolDelta", tool: "line", deltaSeconds: 4.2 }], "one line only moves the delay");

  pauseAt(1041.917); // the late line starts at 1041.667 s in the video
  ui.openMenu();
  ui.row("R_LINE").click();
  ui.line(1).click();
  assert.deepEqual(ui.actions.slice(1), [{ type: "chooseRatio", ratioId: "r25_24" }, { type: "step", deltaSeconds: -4.2 }]);
  assert.equal(ui.status(), fill("ST_HAND_RATIO", { d: "+0.0", label: "25 to 24 fps" }));
  assert.deepEqual(ui.timingNotices(), [fill("N_RATIO", { label: "25 to 24 fps" })], "the frame rate notice is a timing notice");
  assert.deepEqual(ui.toasts(), [], "never the frame-grab toast");

  ui.openMenu();
  ui.row("R_RATIO").click();
  const ratios = ui.menu.querySelectorAll('[data-action="player-timing-ratio"]');
  assert.deepEqual(ratios.map((row) => row.textContent), [TIMING_COPY.R_RATIO_OFF, "25 to 23.976 fps", "23.976 to 25 fps", "24 to 23.976 fps", "23.976 to 24 fps", "25 to 24 fps", "24 to 25 fps"]);
  assert.equal(dom.document.activeElement, ratios[5], "the fix in effect is checked and focused");
  ratios[0].click();
  assert.deepEqual(ui.actions.at(-1), { type: "chooseRatio", ratioId: null });
  assert.equal(ui.status(), TIMING_COPY.ST_HAND_ORIGINAL, "Off keeps the hand value on the file's own times");
  assert.equal(dom.document.activeElement, ui.row("R_RATIO"), "back on the Timing group");
  ui.dispose();
});

test("Back must not rebuild subtitle tools after a source loses control", () => {
  for (const id of ["R_LINE", "R_RATIO", "R_TAP"]) {
    let current = true;
    const ui = mount(LINES, { canSeek: () => current });
    try {
      ui.openMenu();
      ui.row(id).click();
      current = false;
      assert.equal(ui.controller.dismissSurface(), true);
      assert.equal(ui.menu.hidden, true, id);
      assert.equal(ui.bar.hidden, true, id);
      assert.equal(ui.controller.dismissSurface(), false);
      assert.deepEqual(ui.actions, []);
    } finally { ui.dispose(); }
  }
});

test("Escape while typing in retired subtitle search cannot restore a previous menu", () => {
  let current = true;
  const ui = mount(LINES, { canSeek: () => current });
  try {
    ui.video.currentTime = 62;
    ui.video.pause();
    ui.openMenu();
    ui.row("R_LINE").click();
    ui.type("First");
    current = false;
    ui.search().dispatchEvent(keydown("Escape"));
    assert.equal(ui.menu.hidden, true);
    assert.deepEqual(ui.actions, []);
  } finally { ui.dispose(); }
});

test("automatic timing unavailable gives a real manual action, and clears when a hand adjustment is set", () => {
  const ui = mount(LINES);
  ui.openMenu();
  assert.match(ui.menu.textContent, /Choose .Sync a spoken line. to adjust timing manually/);
  ui.row("R_STEP_LATER_COARSE").click();
  assert.doesNotMatch(ui.menu.textContent, /adjust timing manually/);
  ui.dispose();
});

test("a paused player cannot record two marks at the same frozen position", async () => {
  const ui = mount(LINES);
  ui.video.pause();
  ui.openMenu();
  ui.row("R_TAP").click();
  assert.equal(dom.document.activeElement?.textContent, TIMING_COPY.T_EAR_PLAY);
  assert.equal(ui.bar.querySelector(".pl-earbar-prompt").textContent, TIMING_COPY.T_EAR_PROMPT_PAUSED);
  ui.earButton("play").click();
  assert.equal(ui.video.plays, 1);
  assert.equal(ui.actions.length, 0);
  assert.equal(dom.document.activeElement?.textContent, "First press");
  ui.video.currentTime = 23;
  ui.earButton("mark").click();
  assert.equal(dom.document.activeElement?.textContent, "Second press");
  ui.video.pause();
  assert.equal(dom.document.activeElement?.textContent, TIMING_COPY.T_EAR_PLAY);
  assert.equal(ui.bar.querySelector(".pl-earbar-prompt").textContent, TIMING_COPY.T_EAR_PROMPT_PAUSED);
  ui.earButton("play").click();
  assert.equal(dom.document.activeElement?.textContent, "First press");
  assert.ok(ui.actions.every(action => action.type === "toolRefused"));
  ui.dispose();
});

test("the ear bar: two buttons by pointer, Mark and a question by keyboard, refusals keep it open", () => {
  const ui = mount(LINES);
  ui.openMenu();
  ui.pointerClick(ui.row("R_TAP"));
  assert.equal(ui.menu.hidden, true);
  assert.equal(ui.bar.hidden, false);
  assert.equal(ui.bar.querySelector(".pl-earbar-prompt").textContent, TIMING_COPY.T_EAR_PROMPT_TOUCH);
  ui.video.currentTime = 50;
  ui.pointerClick(ui.earButton("see"));
  assert.equal(ui.earButton("see").getAttribute("aria-pressed"), "true");
  assert.equal(ui.bar.querySelector(".pl-earbar-prompt").textContent, TIMING_COPY.T_EAR_PROMPT_HEAR);
  assert.equal(ui.actions.length, 0, "one mark cannot change the timing");
  ui.video.currentTime = 51.2;
  ui.pointerClick(ui.earButton("hear"));
  assert.deepEqual(ui.actions, [{ type: "toolDelta", tool: "ear", deltaSeconds: 1.2 }], "heard 1.2 s after it showed");
  assert.equal(ui.bar.hidden, true, "a result closes the bar");
  assert.equal(dom.document.activeElement, ui.host.querySelector("#pl-subs-btn"));

  ui.openMenu();
  ui.row("R_TAP").click();
  assert.equal(ui.bar.querySelector(".pl-earbar-prompt").textContent, TIMING_COPY.T_EAR_PROMPT_REMOTE);
  const mark = dom.document.activeElement;
  assert.equal(mark.textContent, TIMING_COPY.T_EAR_MARK);
  ui.video.currentTime = 10;
  mark.click();
  assert.equal(dom.document.activeElement, mark, "no focus move between the two presses");
  assert.equal(mark.textContent, TIMING_COPY.T_EAR_MARK_AGAIN);
  assert.equal(ui.bar.querySelector(".pl-earbar-prompt").textContent, TIMING_COPY.T_EAR_PROMPT_AGAIN);
  assert.equal(ui.actions.length, 1, "the first press only marks a moment");
  ui.video.currentTime = 10.4;
  mark.click();
  assert.equal(ui.bar.querySelector(".pl-earbar-prompt").textContent, TIMING_COPY.T_EAR_QUESTION);
  assert.equal(ui.actions.length, 1, "two presses still need the order");
  assert.equal(dom.document.activeElement.textContent, TIMING_COPY.T_EAR_SOUND);
  dom.document.activeElement.dispatchEvent(keydown("ArrowRight"));
  assert.equal(dom.document.activeElement.textContent, TIMING_COPY.T_EAR_SUBTITLE, "arrows move across the bar");
  ui.earButton("sound").click();
  assert.deepEqual(ui.actions.at(-1), { type: "toolDelta", tool: "ear", deltaSeconds: -0.4 }, "the sound came 0.4 s before the subtitle");
  assert.equal(ui.status(), fill("ST_HAND", { d: "+0.8" }));

  ui.openMenu();
  ui.pointerClick(ui.row("R_TAP"));
  ui.video.currentTime = 100;
  ui.pointerClick(ui.earButton("hear"));
  assert.equal(ui.bar.querySelector(".pl-earbar-prompt").textContent, TIMING_COPY.T_EAR_PROMPT_SEE);
  ui.video.currentTime = 125;
  ui.pointerClick(ui.earButton("see"));
  assert.deepEqual(ui.actions.at(-1), { type: "toolRefused", reason: "N_TAPS_APART" });
  assert.equal(ui.bar.hidden, false, "a refusal starts the tool over and keeps the bar");
  assert.equal(ui.earButton("hear").getAttribute("aria-pressed"), "false");
  ui.pointerClick(ui.earButton("hear"));
  ui.video.seek(140);
  assert.deepEqual(ui.actions.at(-1), { type: "toolRefused", reason: "N_TAPS_APART" }, "a seek between the presses");
  assert.equal(ui.notices.filter((text) => text === TIMING_COPY.N_TAPS_APART).length, 2);
  ui.dispose();
});

/** A clock for window timers: `advance(ms)` runs every timer that falls due, in order. */
function withClock(run) {
  const { setTimeout, clearTimeout } = window;
  const timers = new Map();
  let now = 0;
  let nextId = 1;
  Object.assign(window, {
    setTimeout(callback, delay = 0) { const id = nextId++; timers.set(id, { at: now + delay, callback }); return id; },
    clearTimeout(id) { timers.delete(id); },
  });
  const advance = (ms) => {
    const until = now + ms;
    for (;;) {
      const due = [...timers.entries()].filter(([, timer]) => timer.at <= until).sort(([, a], [, b]) => a.at - b.at)[0];
      if (!due) break;
      timers.delete(due[0]);
      now = due[1].at;
      due[1].callback();
    }
    now = until;
  };
  try {
    run(advance);
  } finally {
    Object.assign(window, { setTimeout, clearTimeout });
  }
}

test("timing notices share one quiet slot: the newest replaces the older, and each shows for NOTICE_SECONDS", () => {
  const target = window;
  withClock((advance) => {
    assert.equal(window, target, "the clock must keep the player's existing window listeners");
    const ui = mount(LINES);
    const slots = () => ui.host.querySelectorAll(".pl-timing-notice");
    assert.equal(slots().length, 1, "one slot, built with the controls");
    const slot = slots()[0];
    assert.equal(slot.getAttribute("role"), "status");
    assert.equal(slot.getAttribute("aria-live"), "polite");
    assert.equal(slot.hidden, true, "nothing to say yet");

    ui.controller.timingNotice(TIMING_COPY.N_FILE_ADDED);
    assert.deepEqual(ui.timingNotices(), [TIMING_COPY.N_FILE_ADDED]);
    advance(1_000);
    ui.controller.timingNotice(fill("N_HAND", { d: "+0.8" }));
    assert.equal(slots().length, 1, "a second notice never adds an element");
    assert.deepEqual(ui.timingNotices(), [fill("N_HAND", { d: "+0.8" })], "the newer notice replaces the older one");
    assert.deepEqual(ui.toasts(), [], "no stacking toast");
    advance(NOTICE_SECONDS * 1000 - 1);
    assert.equal(slot.hidden, false, "the older notice's timer no longer runs: the newer one gets its full time");
    advance(1);
    assert.equal(slot.hidden, true, "gone after NOTICE_SECONDS");
    assert.deepEqual(ui.timingNotices(), []);

    ui.controller.timingNotice(TIMING_COPY.N_TAPS_APART);
    ui.dispose();
    advance(NOTICE_SECONDS * 1000);
    assert.equal(slot.hidden, true, "closed controls leave no notice behind");
  });
});

test("a timing tool opened for one subtitle closes with no change when another shows", () => {
  const ui = mount(LINES);
  ui.video.currentTime = 70;
  ui.video.pause();
  ui.openMenu();
  ui.row("R_LINE").click();
  ui.setActive({ key: "addon:two", cues: LINES });
  ui.controller.refreshSubtitles();
  assert.ok(ui.row("R_LINE"), "the menu is back on its main list");

  ui.pointerClick(ui.row("R_TAP"));
  ui.pointerClick(ui.earButton("play"));
  ui.pointerClick(ui.earButton("hear"));
  ui.setActive(null);
  ui.controller.setTimingStatus(TIMING_COPY.ST_ORIGINAL);
  assert.equal(ui.bar.hidden, true);
  assert.deepEqual(ui.actions, []);
  ui.dispose();
});

test("past either end of the line list the arrows add lines, up to the file's last line", () => {
  const cues = Array.from({ length: 100 }, (_, index) => ({ startMs: index * 10_000, endMs: index * 10_000 + 2_000, text: `Line ${index}` }));
  const ui = mount(cues);
  ui.video.currentTime = 500.3;
  ui.video.pause();
  ui.openMenu();
  ui.row("R_LINE").click();
  const shown = () => ui.lines().map((line) => Number(line.dataset.value));
  assert.deepEqual([shown()[0], shown().at(-1)], [42, 59], "the window around the pause");
  assert.equal(dom.document.activeElement, ui.line(50));
  ui.line(59).focus();
  dom.document.activeElement.dispatchEvent(keydown("ArrowDown"));
  assert.equal(shown().at(-1), 99, "later lines are added");
  assert.equal(dom.document.activeElement, ui.line(60), "focus moves on to the next line");
  ui.line(42).focus();
  dom.document.activeElement.dispatchEvent(keydown("ArrowUp"));
  assert.equal(dom.document.activeElement, ui.search(), "Up from the first line is the search box");
  assert.equal(shown()[0], 42, "no lines are added on the way to the box");
  const up = keydown("ArrowUp");
  ui.search().dispatchEvent(up);
  assert.equal(up.defaultPrevented, true);
  assert.equal(shown()[0], 2, "Up from the box adds earlier lines");
  assert.equal(dom.document.activeElement, ui.line(41), "and moves on to the line before the first");
  ui.line(2).focus();
  dom.document.activeElement.dispatchEvent(keydown("ArrowUp"));
  ui.search().dispatchEvent(keydown("ArrowUp"));
  assert.equal(shown()[0], 0, "up to the file's first line");
  assert.equal(dom.document.activeElement, ui.line(1));
  ui.line(0).focus();
  dom.document.activeElement.dispatchEvent(keydown("ArrowUp"));
  const atTop = keydown("ArrowUp");
  ui.search().dispatchEvent(atTop);
  assert.equal(atTop.defaultPrevented, false, "past the file's first line Up is the box's own");
  assert.equal(dom.document.activeElement, ui.search());
  ui.dispose();
});

test("a keyboard or remote reaches the search box in one press from any line, however far into the file", () => {
  const cues = Array.from({ length: 700 }, (_, index) => ({ startMs: index * 10_000, endMs: index * 10_000 + 2_000, text: `Line ${index}` }));
  const ui = mount(cues);
  ui.video.currentTime = 3600.3;
  ui.video.pause();
  ui.openMenu();
  ui.row("R_LINE").click();
  const first = ui.listed()[0];
  assert.ok(first > 0, "the list does not start at the file's first line");
  assert.equal(ui.search().getAttribute("value"), "", "no search typed");

  ui.focusOn(ui.line(first));
  dom.document.activeElement.dispatchEvent(keydown("ArrowUp"));
  assert.equal(dom.document.activeElement, ui.search(), "one Up from the first listed line");
  assert.equal(ui.listed()[0], first, "nothing added on the way");
  const down = keydown("ArrowDown");
  ui.search().dispatchEvent(down);
  assert.equal(down.defaultPrevented, true);
  assert.equal(dom.document.activeElement, ui.line(first), "Down goes back to the line the viewer left");

  const middle = ui.listed()[4];
  ui.focusOn(ui.line(middle));
  const left = keydown("ArrowLeft");
  dom.document.activeElement.dispatchEvent(left);
  assert.equal(left.defaultPrevented, true, "Left is the picker's own while a line is in focus");
  assert.equal(dom.document.activeElement, ui.search(), "Left from any line is the search box");
  ui.search().dispatchEvent(keydown("ArrowDown"));
  assert.equal(dom.document.activeElement, ui.line(middle));
  ui.dispose();
});


const SPOKEN = [
  { startMs: 60_000, endMs: 61_000, text: "Where are you going?" },
  { startMs: 62_000, endMs: 63_000, text: "Don\u2019t go to the CAF\u00c9." },
  { startMs: 64_000, endMs: 65_000, text: "Fine." },
  { startMs: 66_000, endMs: 67_000, text: "Go on then." },
  { startMs: 68_000, endMs: 69_000, text: "Stay here." },
];

test("the line search lists only the matching lines, keeps the viewer's line, and says when none match", () => {
  const ui = mount(SPOKEN);
  ui.video.currentTime = 68.3;
  ui.video.pause();
  ui.openMenu();
  ui.row("R_LINE").click();
  const box = ui.search();
  assert.ok(box, "a search box over the lines");
  assert.equal(box.getAttribute("type"), "search");
  assert.equal(box.getAttribute("aria-label"), TIMING_COPY.T_LINE_SEARCH);
  assert.equal(box.getAttribute("placeholder"), TIMING_COPY.T_LINE_SEARCH);
  assert.equal(box.getAttribute("spellcheck"), "false", "names and made-up words are never marked as mistakes");
  assert.equal(ui.clearSearch().hidden && ui.clearSearch().disabled, true, "nothing to clear yet");
  assert.equal(ui.clearSearch().getAttribute("aria-label"), TIMING_COPY.T_LINE_SEARCH_CLEAR);
  assert.equal(ui.searchStatus().getAttribute("role"), "status");
  assert.equal(ui.searchStatus().textContent, "");
  assert.deepEqual(ui.listed(), [0, 1, 2, 3, 4]);
  assert.deepEqual(ui.best(), [4], "the line nearest the pause is the one marked");
  assert.equal(dom.document.activeElement, ui.line(4));

  ui.type("GO");
  assert.equal(ui.search(), box, "the box is kept while typing, so the caret and any composition stay");
  assert.equal(dom.document.activeElement, box);
  assert.deepEqual(ui.listed(), [0, 1, 3], "case and punctuation are ignored");
  assert.deepEqual(ui.best(), [3], "the match nearest the viewer's line is marked");
  assert.equal(ui.clearSearch().hidden || ui.clearSearch().disabled, false, "the search can be cleared");
  const down = keydown("ArrowDown");
  box.dispatchEvent(down);
  assert.equal(down.defaultPrevented, true);
  assert.equal(dom.document.activeElement, ui.line(3), "Down in the box goes to the marked line");

  ui.type("cafe");
  assert.deepEqual(ui.listed(), [1], "accents are ignored");
  ui.type("dont");
  assert.deepEqual(ui.listed(), [1], "apostrophes are ignored");
  box.dispatchEvent(keydown("Enter"));
  assert.equal(dom.document.activeElement, ui.line(1), "Enter in the box goes to the marked line");

  ui.type("nobody");
  assert.deepEqual(ui.listed(), []);
  assert.equal(ui.searchStatus().textContent, TIMING_COPY.T_LINE_NO_MATCH, "a search with no match says so");

  box.dispatchEvent(keydown("Escape", { keyCode: 229 }));
  assert.deepEqual(ui.listed(), [], "IME dismissal leaves the search alone");
  box.dispatchEvent(keydown("Escape"));
  assert.equal(ui.menu.hidden, false, "Escape clears the search first");
  assert.deepEqual(ui.listed(), [0, 1, 2, 3, 4]);
  assert.equal(ui.search().getAttribute("value"), "");
  assert.equal(ui.searchStatus().textContent, "");
  assert.equal(dom.document.activeElement, ui.search(), "the cleared box keeps focus");
  assert.deepEqual(ui.best(), [4], "clearing returns to the viewer's line");

  ui.type("go to the");
  ui.search().dispatchEvent(keydown("ArrowDown"));
  ui.line(1).click();
  assert.equal(ui.actions.at(-1)?.type, "toolDelta", "a line found by its words is picked as any other");
  assert.equal(ui.menu.hidden, true);
  ui.dispose();
});

test("arrows go between the search box and the lines; a search adds no lines; a pointer clears it", () => {
  const cues = Array.from({ length: 100 }, (_, index) => ({ startMs: index * 10_000, endMs: index * 10_000 + 2_000, text: `Line ${index}` }));
  const ui = mount(cues);
  ui.video.currentTime = 500.3;
  ui.video.pause();
  ui.openMenu();
  ui.row("R_LINE").click();
  assert.deepEqual([ui.listed()[0], ui.listed().at(-1)], [42, 59]);
  ui.focusOn(ui.line(45));
  ui.type("Line 4");
  assert.deepEqual(ui.listed(), [42, 43, 44, 45, 46, 47, 48, 49]);
  assert.deepEqual(ui.best(), [45], "the line the viewer moved to stays marked while it matches");
  ui.type("line 5");
  assert.deepEqual(ui.best(), [50], "a search that hides it marks the match nearest to it");

  ui.focusOn(ui.line(59));
  dom.document.activeElement.dispatchEvent(keydown("ArrowDown"));
  assert.equal(ui.listed().at(-1), 59, "no lines are added under a search");
  ui.menu.scrollTop = 0;
  ui.menu.dispatchEvent(new FakeEvent("scroll"));
  assert.equal(ui.listed()[0], 50, "a scroll adds no lines under a search either");
  ui.focusOn(ui.line(50));
  dom.document.activeElement.dispatchEvent(keydown("ArrowUp"));
  assert.equal(dom.document.activeElement, ui.clearSearch(), "Up from the first line reaches the clear control");
  dom.document.activeElement.dispatchEvent(keydown("ArrowUp"));
  assert.equal(dom.document.activeElement, ui.search(), "and then the box");

  ui.pointerClick(ui.clearSearch());
  assert.deepEqual([ui.listed()[0], ui.listed().at(-1)], [42, 59], "clearing lists the lines again");
  assert.equal(dom.document.activeElement, ui.search());
  assert.equal(ui.clearSearch().hidden, true);
  assert.equal(ui.menu.hidden, false, "a click in the picker never closes the menu");
  ui.pointerClick(ui.search());
  assert.equal(ui.menu.hidden, false, "nor does a click in the box");
  ui.dispose();
});

test("on a TV, Enter on the search box is the TV's, so it can raise its keyboard; elsewhere it goes to the line", () => {
  const ui = mount(SPOKEN);
  ui.video.currentTime = 68.3;
  ui.video.pause();
  ui.openMenu();
  ui.row("R_LINE").click();
  const empty = keydown("Enter");
  ui.search().focus();
  ui.search().dispatchEvent(empty);
  assert.equal(empty.defaultPrevented, false, "an empty box keeps its Enter");
  assert.equal(dom.document.activeElement, ui.search());

  dom.document.documentElement.classList.add("tv");
  try {
    ui.type("go");
    const onTv = keydown("Enter");
    ui.search().dispatchEvent(onTv);
    assert.equal(onTv.defaultPrevented, false, "a TV's Enter is left to the TV");
    assert.equal(dom.document.activeElement, ui.search(), "focus stays in the box");
    ui.search().dispatchEvent(keydown("ArrowDown"));
    assert.equal(dom.document.activeElement, ui.line(3), "Down still goes from the words to the line");
  } finally {
    dom.document.documentElement.classList.remove("tv");
  }
  ui.type("go");
  const typed = keydown("Enter");
  ui.search().dispatchEvent(typed);
  assert.equal(typed.defaultPrevented, true);
  assert.equal(dom.document.activeElement, ui.line(3), "off a TV, Enter after a search goes to the marked line");
  ui.dispose();
});

test("scrolling the line list near either end adds lines on that side, keeps the reading place, and never moves focus", () => {
  const cues = Array.from({ length: 100 }, (_, index) => ({ startMs: index * 10_000, endMs: index * 10_000 + 2_000, text: `Line ${index}` }));
  const ui = mount(cues);
  // The menu as a browser lays it out: a header and one row per line, 30 px each, in a 300 px tall box.
  const ROW = 30;
  Object.defineProperty(ui.menu, "scrollHeight", { configurable: true, get: () => (ui.lines().length + 1) * ROW });
  ui.menu.clientHeight = 300;
  ui.menu.scrollTop = 0;
  const scrollTo = (top) => { ui.menu.scrollTop = top; ui.menu.dispatchEvent(new FakeEvent("scroll")); };
  const shown = () => ui.lines().map((line) => Number(line.dataset.value));

  ui.openMenu();
  scrollTo(0);
  assert.ok(ui.row("R_LINE"), "scrolling the menu's main list adds nothing");
  ui.video.currentTime = 500.3;
  ui.row("R_LINE").click();
  scrollTo(0);
  assert.ok(ui.pauseControl(), "while the tool waits for a pause a scroll adds nothing");
  ui.video.pause();
  assert.deepEqual([shown()[0], shown().at(-1)], [42, 59], "the window around the pause");

  // A pointer or touch viewer: focus is not in the list, and a scroll never pulls it there.
  dom.document.body.focus();
  scrollTo((ui.menu.scrollHeight - ui.menu.clientHeight) / 2);
  assert.deepEqual([shown()[0], shown().at(-1)], [42, 59], "a scroll in the middle adds nothing");
  const atEnd = ui.menu.scrollHeight - ui.menu.clientHeight;
  scrollTo(atEnd);
  assert.deepEqual([shown()[0], shown().at(-1)], [42, 99], "the next 40 lines are added after the end");
  assert.equal(shown().length, 58);
  assert.equal(dom.document.activeElement, dom.document.body, "focus stays where it was");
  assert.equal(ui.menu.scrollTop, atEnd, "the lines already read stay where they were");
  scrollTo(ui.menu.scrollHeight - ui.menu.clientHeight);
  assert.equal(shown().at(-1), 99, "nothing past the file's last line");

  // A keyboard viewer who scrolls: the focused line keeps focus, and the list does not jump.
  ui.line(50).focus();
  const before = ui.menu.scrollHeight;
  scrollTo(10);
  assert.deepEqual([shown()[0], shown().at(-1)], [2, 99], "the previous 40 lines are added before the start");
  assert.equal(dom.document.activeElement, ui.line(50), "the focused line keeps focus");
  assert.equal(ui.menu.scrollTop, 10 + (ui.menu.scrollHeight - before), "the reading place moves down by the rows added above it");
  scrollTo(0);
  assert.equal(shown()[0], 0, "and on to the file's first line");

  dom.document.activeElement.dispatchEvent(keydown("Escape"));
  scrollTo(0);
  assert.ok(ui.row("R_LINE"), "back on the main list, a scroll adds nothing");
  ui.dispose();
});

// A viewer's own subtitle file (design S6, task W6): "Add subtitle file" ends the subtitle list, whether or
// not the source has subtitles, and opens a hidden file picker; a file picked there or dropped on the player
// goes to the player as it is, and nothing is read here.
test("Add subtitle file ends the subtitle list and opens the hidden picker; a picked or dropped file goes to the player", () => {
  const files = [];
  const ui = mount(LINES, { onSubtitleFile: (file) => files.push(file) });
  ui.video.textTracks = [];
  ui.openMenu();
  assert.equal(ui.menu.querySelector(".pl-menu-empty")?.textContent, "No subtitles for this source");
  const add = ui.menu.querySelector('[data-action="player-subtitle-file"]');
  assert.equal(add?.textContent, TIMING_COPY.R_ADD_FILE, "the row is there even with no subtitles");
  ui.video.textTracks = [{ kind: "subtitles", language: "fr", label: "FR", mode: "showing" }];
  ui.controller.refreshSubtitles();
  const buttons = ui.menu.querySelectorAll("button[data-action]").map((button) => button.dataset.action);
  assert.deepEqual(buttons.slice(0, 3), ["player-subtitle", "player-subtitle", "player-subtitle-file"], "Off, the track, then the row");
  const input = ui.host.querySelector("#pl-subfile");
  assert.equal(input.localName, "input");
  assert.equal(input.getAttribute("type"), "file");
  assert.equal(input.hidden, true, "the picker input is never shown");
  assert.equal(ui.menu.contains(input), false, "a redrawn menu never replaces the input while the picker is open");
  let opened = 0;
  input.click = () => { opened += 1; };
  const row = ui.menu.querySelector('[data-action="player-subtitle-file"]');
  row.focus();
  row.click();
  assert.equal(opened, 1, "the row opens the picker, by keyboard as by pointer");
  assert.equal(ui.menu.hidden, true, "the menu closes while the picker is open");

  const picked = { name: "picked.srt", size: 10, arrayBuffer: () => Promise.resolve(new ArrayBuffer(0)) };
  input.files = [picked];
  input.value = "C:\\fakepath\\picked.srt";
  input.dispatchEvent(new FakeEvent("change", { bubbles: true }));
  assert.deepEqual(files, [picked], "the picked file goes to the player as it is");
  assert.equal(input.value, "", "cleared, so the same file can be picked again");
  input.files = [];
  input.dispatchEvent(new FakeEvent("change", { bubbles: true }));
  assert.equal(files.length, 1, "a cancelled picker changes nothing");

  const stage = ui.host.querySelector("#pl-stage");
  const over = new FakeEvent("dragover", { bubbles: true, dataTransfer: { types: ["Files"], files: [], dropEffect: "none" } });
  stage.dispatchEvent(over);
  assert.equal(over.defaultPrevented, true, "a file dragged over the player can be dropped");
  assert.equal(over.dataTransfer.dropEffect, "copy");
  const dropped = { name: "dropped.vtt", size: 10, arrayBuffer: () => Promise.resolve(new ArrayBuffer(0)) };
  const drop = new FakeEvent("drop", { bubbles: true, dataTransfer: { types: ["Files"], files: [dropped, picked] } });
  stage.dispatchEvent(drop);
  assert.equal(drop.defaultPrevented, true, "the browser does not open the dropped file");
  assert.deepEqual(files, [picked, dropped], "the first dropped file goes to the player");
  const textOver = new FakeEvent("dragover", { bubbles: true, dataTransfer: { types: ["text/plain"], files: [] } });
  stage.dispatchEvent(textOver);
  assert.equal(textOver.defaultPrevented, false, "dragged text is left alone");
  const textDrop = new FakeEvent("drop", { bubbles: true, dataTransfer: { types: ["text/plain"], files: [] } });
  stage.dispatchEvent(textDrop);
  assert.equal(textDrop.defaultPrevented, false);
  assert.equal(files.length, 2);

  const host = ui.host;
  ui.dispose();
  const late = new FakeEvent("drop", { bubbles: true, dataTransfer: { types: ["Files"], files: [dropped] } });
  host.dispatchEvent(late);
  assert.equal(late.defaultPrevented, false, "closed controls take no drop");
  assert.equal(files.length, 2);
});

test("without a file handler there is no Add subtitle file row and a drop is left to the browser", () => {
  const ui = mount(LINES);
  ui.openMenu();
  assert.equal(ui.menu.querySelector('[data-action="player-subtitle-file"]'), null);
  const drop = new FakeEvent("drop", { bubbles: true, dataTransfer: { types: ["Files"], files: [{ name: "x.srt" }] } });
  ui.host.querySelector("#pl-stage").dispatchEvent(drop);
  assert.equal(drop.defaultPrevented, false);
  ui.dispose();
});

const driftCues = [
  { startMs: 100_000, endMs: 101_000, text: "Early" },
  { startMs: 1_000_000, endMs: 1_001_000, text: "Late" },
];
function matchAt(ui, seconds, index) {
  ui.video.currentTime = seconds;
  ui.video.play();
  ui.video.pause();
  ui.openMenu();
  ui.row("R_LINE").click();
  ui.line(index).click();
}

test("the timing menu explains the two-line measurement and reports original drift for this video only", () => {
  const ui = mount(driftCues);
  try {
    ui.openMenu();
    assert.match(ui.menu.textContent, /two lines.*5 min/i);
    matchAt(ui, 104.417, 0);
    ui.openMenu();
    assert.match(ui.menu.textContent, /another line.*5 min/i);
    matchAt(ui, 1041.917, 1);
    ui.openMenu();
    assert.match(ui.menu.textContent, /37\.5 s early.*15:00/);
    assert.match(ui.menu.textContent, /this video only/i);
    ui.row("R_BACK_AUTO").click();
    assert.doesNotMatch(ui.menu.textContent, /37\.5 s early/);
  } finally { ui.dispose(); }
});

test("equal subtitle keys cannot carry drift anchors or pending picks across changed tracks, cuts or timelines", () => {
  for (const change of ["cues", "track", "source", "duration", "off", "reset", "viewer"]) {
    const ui = mount(driftCues);
    try {
      const track = ui.video.textTracks[0];
      ui.video.src = "file-a";
      ui.setActive({ key: "addon:one", cues: driftCues, track });
      matchAt(ui, 104.417, 0);
      if (change === "cues") ui.setActive({ key: "addon:one", cues: [...driftCues], track });
      if (change === "track") {
        ui.video.textTracks[0] = { ...track };
        ui.setActive({ key: "addon:one", cues: driftCues, track: ui.video.textTracks[0] });
      }
      if (change === "source") ui.video.src = "file-b";
      if (change === "duration") ui.video.duration++;
      if (change === "off") {
        ui.setActive(null);
        ui.controller.refreshSubtitles();
        ui.setActive({ key: "addon:one", cues: driftCues, track });
      }
      if (change === "reset") { ui.openMenu(); ui.row("R_BACK_AUTO").click(); }
      if (change === "viewer") window.dispatchEvent(new Event("vortx:profile-changed"));
      matchAt(ui, 1041.917, 1);
      assert.equal(ui.actions.some(a => a.type === "chooseRatio"), false, change);
    } finally { ui.dispose(); }
  }
  const ui = mount(driftCues);
  try {
    ui.video.currentTime = 104.417;
    ui.video.pause();
    ui.openMenu();
    ui.row("R_LINE").click();
    const first = ui.line(0);
    ui.setActive({ key: "addon:one", cues: [...driftCues] });
    first.click();
    assert.deepEqual(ui.actions, []);
  } finally { ui.dispose(); }
});

test("an imprecise rate near a known ratio changes the chosen line only", () => {
  const ui = mount(driftCues);
  try {
    matchAt(ui, 104.417, 0);
    matchAt(ui, 1041.507, 1);
    assert.deepEqual(ui.actions.map(a => a.type), ["toolDelta", "toolDelta"]);
    ui.openMenu();
    assert.match(ui.menu.textContent, /no reliable frame rate/i);
  } finally { ui.dispose(); }
});
