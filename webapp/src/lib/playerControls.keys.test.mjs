import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { registerHooks } from "node:module";
import { fileURLToPath } from "node:url";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

// The web player chrome's time label, clock, keyboard reveal, press and hold speed and wheel, driven through
// the real controls on a small DOM with a hand-run timer queue and a fixed clock (UTC), so each test checks
// what the viewer sees and what the video is asked to do.

registerHooks({
  resolve(specifier, context, next) {
    if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
      const candidate = new URL(specifier + ".ts", context.parentURL);
      if (existsSync(fileURLToPath(candidate))) return { url: candidate.href, shortCircuit: true };
    }
    return next(specifier, context);
  },
});

process.env.TZ = "UTC";
const NOW = Date.UTC(2026, 11, 13, 21, 0, 0);
let now = NOW;
Date.now = () => now;

globalThis.HTMLElement = class extends EventTarget {};
const dom = createFakeDom({ Base: globalThis.HTMLElement });
globalThis.document = dom.document;
dom.document.documentElement.style = { setProperty() {}, removeProperty() {} };
const store = new Map();
globalThis.localStorage = {
  getItem: (k) => (store.has(k) ? store.get(k) : null),
  setItem: (k, v) => store.set(k, String(v)),
  removeItem: (k) => store.delete(k),
};

/** Timers run only when a test says so. */
let timers = new Map();
let nextTimer = 1;
globalThis.window = Object.assign(new EventTarget(), {
  setTimeout(fn, ms) { const id = nextTimer++; timers.set(id, { fn, ms }); return id; },
  clearTimeout(id) { timers.delete(id); },
});
const pending = (ms) => [...timers.entries()].filter(([, t]) => ms === undefined || t.ms === ms);
const fire = (ms) => {
  const due = pending(ms);
  assert.ok(due.length > 0, `a ${ms} ms timer is waiting`);
  for (const [id, t] of due) { timers.delete(id); t.fn(); }
};
/** Fire every waiting timer of no more than a second, as a second of wall time passing does. */
const tick = () => { for (const [id, t] of pending()) if (t.ms <= 1000) { timers.delete(id); t.fn(); } };

globalThis.sessionStorage = { getItem: () => null };
store.set("vortx.web.profiles.v1", JSON.stringify([{ id: "viewer", name: "Viewer", look: {} }]));
store.set("vortx.web.activeProfile.v1", "viewer");
(await import("./vault.ts")).startSessionAuthority();
const { mountControls } = await import("./playerControls.ts");
const { getSettings, updateSettings } = await import("./settings.ts");
const label = await import("./playerTimeLabel.ts");
const style = label.clockStyleFor();
const at = (hour, minute) => label.formatClock(hour, minute, style);

class FakeVideo extends EventTarget {
  currentTime = 600; duration = 3000; paused = false; muted = false; volume = 0.5; playbackRate = 1; style = {};
  textTracks = [];
  buffered = { length: 0, start: () => 0, end: () => 0 };
  play() { this.paused = false; this.dispatchEvent(new Event("play")); return Promise.resolve(); }
  pause() { if (this.paused) return; this.paused = true; this.dispatchEvent(new Event("pause")); }
}

function mount({ segments = [], paused = false, duration = 3000, media = {}, context = {} } = {}) {
  timers = new Map();
  now = NOW;
  store.delete("vortx.web.player.volume.v2");
  const host = dom.document.createElement("div");
  dom.document.body.appendChild(host);
  const video = Object.assign(new FakeVideo(), media);
  video.paused = paused;
  video.duration = duration;
  const controller = mountControls(host, video, { title: "Clock", skipStep: 10, skipSegments: segments, onSelectSubtitle() {}, ...context });
  const stage = host.querySelector("#pl-stage");
  return {
    host, video, controller, stage,
    label: () => host.querySelector("#pl-dur"),
    credits: () => host.querySelector("#pl-credits"),
    clock: () => host.querySelector("#pl-clock"),
    pill: () => host.querySelector("#pl-rate"),
    rateStatus: () => host.querySelector("#pl-rate-status"),
    hidden: () => stage.classList.contains("pl-hidden"),
    pointer(type, init = {}) {
      const event = new FakeEvent(type, { bubbles: true, button: 0, isPrimary: true, pointerId: 1, clientX: 50, clientY: 50, ...init });
      (init.target ?? stage).dispatchEvent(event);
      return event;
    },
    wheel(init) {
      const event = new FakeEvent("wheel", { bubbles: true, deltaX: 0, deltaY: 0, deltaMode: 0, ...init });
      (init.target ?? stage).dispatchEvent(event);
      return event;
    },
    dispose() { controller.dispose(); host.remove(); },
  };
}

function reset() {
  updateSettings({ timeLabelMode: "total", showClock: false, holdSpeed: 2 });
}

test("the time label is a button that cycles Total, Time left and Ends at, and remembers the choice", () => {
  reset();
  const ui = mount();
  const button = ui.label();
  assert.equal(button.localName, "button", "Enter and the remote's OK press it like any control");
  assert.equal(button.getAttribute("type"), "button");
  assert.equal(button.getAttribute("title"), label.TIME_LABEL_COPY.LABEL_HINT);
  assert.equal(button.textContent, "50:00");
  assert.equal(button.getAttribute("aria-label"), "Total time 50 minutes");

  button.click();
  assert.equal(button.textContent, "-40:00");
  assert.equal(button.getAttribute("aria-label"), "Time left 40 minutes");
  assert.equal(getSettings().timeLabelMode, "remaining");

  button.click();
  assert.equal(button.textContent, `Ends ${at(21, 40)}`);
  assert.equal(button.getAttribute("aria-label"), `Ends at ${at(21, 40)}`);
  assert.equal(getSettings().timeLabelMode, "endsAt");

  button.click();
  assert.equal(button.textContent, "50:00");
  assert.equal(getSettings().timeLabelMode, "total");
  ui.dispose();

  updateSettings({ timeLabelMode: "remaining" });
  const again = mount();
  assert.equal(again.label().textContent, "-40:00", "a new player opens on the remembered mode");
  again.dispose();
});

test("Ends at follows the playback rate and keeps moving while paused; credits ahead get their own time", () => {
  reset();
  updateSettings({ timeLabelMode: "endsAt" });
  const ui = mount({ segments: [{ kind: "intro", start: 30, end: 90 }, { kind: "credits", start: 2520, end: 2600 }] });
  assert.equal(ui.label().textContent, `Ends ${at(21, 40)}`);
  assert.equal(ui.credits().hidden, false);
  assert.equal(ui.credits().textContent, `Credits ${at(21, 32)}`);
  assert.equal(ui.credits().getAttribute("aria-label"), `Credits start at ${at(21, 32)}`);

  ui.video.playbackRate = 2;
  ui.video.dispatchEvent(new Event("ratechange"));
  assert.equal(ui.label().textContent, `Ends ${at(21, 20)}`, "at double speed it ends sooner");
  assert.equal(ui.credits().textContent, `Credits ${at(21, 16)}`);

  ui.video.pause();
  now += 5 * 60_000;
  tick();
  assert.equal(ui.label().textContent, `Ends ${at(21, 25)}`, "paused, the end time moves with the clock");

  ui.video.currentTime = 2600;
  ui.video.dispatchEvent(new Event("timeupdate"));
  assert.equal(ui.credits().hidden, true, "no credits time once the credits have started");

  ui.label().click();
  assert.equal(ui.credits().hidden, true, "Total shows no credits time");
  ui.dispose();
});

test("playback updates leave an unchanged label alone, so a focused label is not read out again", () => {
  reset();
  const ui = mount();
  const button = ui.label();
  const writes = [];
  const setAttribute = button.setAttribute.bind(button);
  button.setAttribute = (name, value) => { writes.push(name); setAttribute(name, value); };
  for (const time of [601, 602, 603]) {
    ui.video.currentTime = time;
    ui.video.dispatchEvent(new Event("timeupdate"));
  }
  assert.deepEqual(writes, [], "the total and its spoken form did not change");
  assert.equal(button.getAttribute("aria-label"), "Total time 50 minutes");
  ui.dispose();
});

test("a live stream keeps a plain label", () => {
  reset();
  const ui = mount({ duration: Number.POSITIVE_INFINITY });
  assert.equal(ui.label().textContent, "0:00");
  ui.dispose();
});

test("the clock shows the time of day when it is on, and follows the setting", () => {
  reset();
  const ui = mount();
  assert.equal(ui.clock().hidden, true, "the saved clock setting is off");
  updateSettings({ showClock: true });
  assert.equal(ui.clock().hidden, false);
  assert.equal(ui.clock().textContent, at(21, 0));
  assert.equal(ui.clock().getAttribute("aria-label"), `Current time ${at(21, 0)}`);
  now += 61_000;
  tick();
  assert.equal(ui.clock().textContent, at(21, 1), "it keeps time");
  updateSettings({ showClock: false });
  assert.equal(ui.clock().hidden, true);
  ui.dispose();
});

test("any key shows the bar and restarts the three second wait; a key another layer handled does not", () => {
  reset();
  const ui = mount();
  fire(3000);
  assert.equal(ui.hidden(), true, "the bar hides after three seconds of playback");

  dom.document.body.dispatchEvent(keydown("x"));
  assert.equal(ui.hidden(), false, "a key shows it");
  assert.equal(pending(3000).length, 1, "and starts one new wait");
  fire(3000);
  assert.equal(ui.hidden(), true);

  const handled = keydown("Unidentified", { keyCode: 461 });
  handled.preventDefault();
  dom.document.body.dispatchEvent(handled);
  assert.equal(ui.hidden(), true, "a TV BACK the remote layer already handled leaves the bar hidden");
  ui.dispose();
});

test("press and hold plays at the hold speed with a pill, and letting go restores the speed without pausing", () => {
  reset();
  const ui = mount();
  ui.video.playbackRate = 1.25;
  ui.pointer("pointerdown");
  assert.equal(ui.video.playbackRate, 1.25, "nothing changes before the hold delay");
  fire(450);
  assert.equal(ui.video.playbackRate, 2);
  assert.equal(ui.pill().hidden, false);
  assert.equal(ui.pill().textContent, "2x");
  assert.equal(ui.rateStatus().textContent, "Playing at 2 times speed");

  ui.pointer("pointerup");
  ui.stage.dispatchEvent(new FakeEvent("click", { bubbles: true, detail: 1 }));
  assert.equal(ui.video.playbackRate, 1.25, "the speed before the hold comes back");
  assert.equal(ui.pill().hidden, true);
  assert.equal(ui.video.paused, false, "the click that ends a hold does not pause");

  ui.stage.dispatchEvent(new FakeEvent("click", { bubbles: true, detail: 1 }));
  assert.equal(ui.video.paused, true, "a plain click still pauses");
  ui.video.play();

  updateSettings({ holdSpeed: 3 });
  ui.pointer("pointerdown");
  fire(450);
  assert.equal(ui.video.playbackRate, 3, "the chosen hold speed");
  ui.pointer("pointercancel");
  assert.equal(ui.video.playbackRate, 1.25, "a cancelled pointer also lets go");

  ui.pointer("pointerdown");
  ui.pointer("pointermove", { clientX: 90 });
  assert.equal(pending(450).length, 0, "moving away first is not a hold");

  ui.pointer("pointerdown", { button: 2 });
  assert.equal(pending(450).length, 0, "only the main button holds");
  ui.pointer("pointerdown", { target: ui.label() });
  assert.equal(pending(450).length, 0, "a hold on a control is the control's");

  ui.video.pause();
  ui.pointer("pointerdown");
  assert.equal(pending(450).length, 0, "not while paused");
  ui.dispose();

  const live = mount({ duration: Number.POSITIVE_INFINITY });
  live.pointer("pointerdown");
  assert.equal(pending(450).length, 0, "not on a live stream");
  live.dispose();
});

test("a screen reader hears each hold: a status that is always there gets the spoken speed, and loses it on letting go", () => {
  reset();
  const ui = mount();
  const status = ui.rateStatus();
  assert.ok(status, "a spoken status for the hold speed");
  assert.equal(status.hidden, false, "always rendered, so a change to its text is announced");
  assert.equal(status.getAttribute("role"), "status");
  assert.equal(status.getAttribute("aria-live"), "polite");
  assert.equal(status.textContent, "");
  assert.equal(ui.pill().getAttribute("aria-hidden"), "true", "the visible pill is not read a second time");
  assert.equal(ui.pill().getAttribute("role"), null);

  ui.pointer("pointerdown");
  fire(450);
  assert.equal(status.textContent, "Playing at 2 times speed");
  ui.pointer("pointerup");
  assert.equal(status.textContent, "", "cleared on letting go, so the next hold is a change again");

  ui.pointer("pointerdown");
  fire(450);
  assert.equal(status.textContent, "Playing at 2 times speed", "the next hold is announced again");
  ui.dispose();
});

test("a hold whose release never reaches the picture still ends: a lost pointer, another window or a hidden page", () => {
  reset();
  const ui = mount();
  const captured = [];
  ui.stage.setPointerCapture = (id) => captured.push(id);
  ui.video.playbackRate = 1.25;

  ui.pointer("pointerdown", { pointerId: 7, pointerType: "mouse" });
  ui.pointer("pointerleave", { pointerId: 8 });
  assert.equal(pending(450).length, 1, "another pointer cannot cancel the press");
  ui.pointer("pointerleave", { pointerId: 7 });
  assert.equal(pending(450).length, 0, "leaving before capture cancels the pending hold");
  ui.stage.hasPointerCapture = () => false;
  ui.pointer("pointerdown", { pointerId: 7 });
  fire(450);
  assert.equal(ui.video.playbackRate, 1.25, "a browser that ignored capture must not leave speed stuck");
  delete ui.stage.hasPointerCapture;
  captured.length = 0;

  ui.pointer("pointerdown", { pointerId: 7 });
  assert.deepEqual(captured, [], "a press that is not yet a hold leaves the pointer alone");
  fire(450);
  assert.deepEqual(captured, [7], "the hold keeps its pointer, so a release off the picture still comes back to it");
  ui.pointer("pointerleave", { pointerId: 7 });
  assert.equal(ui.video.playbackRate, 2, "leaving the picture is not a release");
  ui.stage.dispatchEvent(new FakeEvent("lostpointercapture", { pointerId: 7 }));
  assert.equal(ui.video.playbackRate, 1.25, "losing the pointer lets go");
  assert.equal(ui.pill().hidden, true);
  ui.pointer("pointerup", { pointerId: 7 });
  ui.stage.dispatchEvent(new FakeEvent("click", { bubbles: true, detail: 1 }));
  assert.equal(ui.video.paused, false, "the release that follows is still the end of a hold, not a tap");

  ui.pointer("pointerdown");
  fire(450);
  assert.equal(ui.video.playbackRate, 2);
  window.dispatchEvent(new Event("blur"));
  assert.equal(ui.video.playbackRate, 1.25, "switching to another window lets go");
  assert.equal(ui.pill().hidden, true);

  ui.pointer("pointerdown");
  fire(450);
  dom.document.dispatchEvent(new FakeEvent("visibilitychange"));
  assert.equal(ui.video.playbackRate, 1.25, "hiding the page lets go");
  assert.equal(ui.pill().hidden, true);

  window.dispatchEvent(new Event("blur"));
  dom.document.dispatchEvent(new FakeEvent("visibilitychange"));
  ui.video.playbackRate = 1.5;
  window.dispatchEvent(new Event("blur"));
  assert.equal(ui.video.playbackRate, 1.5, "with no hold going, leaving the window changes nothing");

  ui.pointer("pointerdown");
  ui.pointer("pointerup");
  ui.stage.dispatchEvent(new FakeEvent("click", { bubbles: true, detail: 1 }));
  assert.equal(ui.video.paused, true, "a plain click after all that still pauses");
  ui.dispose();
});

test("a hold that is still going when the player closes gives the speed back", () => {
  reset();
  const ui = mount();
  ui.pointer("pointerdown");
  fire(450);
  assert.equal(ui.video.playbackRate, 2);
  ui.dispose();
  assert.equal(ui.video.playbackRate, 1);
});

test("the wheel seeks by the skip step, Shift and the wheel changes the volume, and an open menu keeps its wheel", () => {
  reset();
  const ui = mount();
  const up = ui.wheel({ deltaY: -100 });
  assert.equal(up.defaultPrevented, true, "the page does not scroll under the player");
  assert.equal(ui.video.currentTime, 610, "wheel up goes forward one skip step");
  ui.wheel({ deltaY: 100, target: ui.host.querySelector("#pl-play") });
  assert.equal(ui.video.currentTime, 600, "over the bar too");
  ui.wheel({ deltaY: 3, deltaMode: 1 });
  assert.equal(ui.video.currentTime, 590, "a line-based wheel notch is one step");
  for (const delta of [30, 30, 30]) ui.wheel({ deltaY: delta });
  assert.equal(ui.video.currentTime, 590, "a trackpad's small movements add up first");
  ui.wheel({ deltaY: 30 });
  assert.equal(ui.video.currentTime, 580);

  ui.wheel({ deltaY: -100, shiftKey: true });
  assert.equal(ui.video.volume, 0.55);
  ui.wheel({ deltaX: 100, shiftKey: true });
  assert.equal(ui.video.volume, 0.5, "Shift turns some wheels sideways; that still changes the volume");
  assert.equal(ui.video.currentTime, 580, "and does not seek");
  ui.video.volume = 0.05;
  ui.wheel({ deltaY: 100, shiftKey: true });
  assert.equal(ui.video.volume, 0);
  assert.equal(ui.video.muted, true);
  ui.wheel({ deltaY: -100, shiftKey: true });
  assert.equal(ui.video.muted, false, "turning it up unmutes");
  ui.video.volume = 0.8;
  ui.video.muted = true;
  ui.wheel({ deltaY: 100, shiftKey: true });
  assert.equal(ui.video.volume, 0.75);
  assert.equal(ui.video.muted, true, "turning a muted video down keeps it muted, as the volume keys do");
  ui.wheel({ deltaY: -100, shiftKey: true });
  assert.equal(ui.video.muted, false, "turning it up brings the sound back");

  ui.wheel({ deltaY: -100, ctrlKey: true });
  assert.equal(ui.video.currentTime, 580, "Ctrl and the wheel stay the browser's zoom");

  ui.host.querySelector("#pl-settings-btn").click();
  const inMenu = ui.wheel({ deltaY: 100, target: ui.host.querySelector("#pl-menu-settings") });
  assert.equal(inMenu.defaultPrevented, false, "an open menu scrolls itself");
  assert.equal(ui.video.currentTime, 580);
  ui.dispose();

  const live = mount({ duration: Number.POSITIVE_INFINITY });
  live.video.currentTime = 50;
  live.wheel({ deltaY: -100 });
  assert.equal(live.video.currentTime, 50, "a live stream does not seek");
  live.wheel({ deltaY: -100, shiftKey: true });
  assert.equal(live.video.volume, 0.55, "but the volume still changes");
  live.dispose();
});

const padPress = (ui, action, multiplier = 1, repeat = false) => ui.controller.gamepad({ action, repeat, multiplier });

test("gamepad actions affect the actual video, respect the seek step and stop with the session", () => {
  let admitted = true, shown = 0, tried = 0;
  const ui = mount({ context: {
    skipStep: 15, canSeek: () => admitted, onTryNextSource: () => tried++,
    onShowSources: () => { shown++; return true; },
  } });
  try {
    assert.equal(ui.controller.gamepadTarget(), ui.stage);
    assert.equal(padPress(ui, "playPause"), true);
    assert.equal(ui.video.paused, true);
    assert.equal(padPress(ui, "playPause", 1, true), false);
    assert.equal(ui.video.paused, true);
    padPress(ui, "playPause");
    assert.equal(ui.video.paused, false);
    padPress(ui, "seekForward", 4, true);
    assert.equal(ui.video.currentTime, 660);
    padPress(ui, "seekBack", 80, true);
    assert.equal(ui.video.currentTime, 0);
    padPress(ui, "seekForward", 300, true);
    assert.equal(ui.video.currentTime, 3000);
    assert.equal(padPress(ui, "sources"), true);
    admitted = false;
    for (const command of ["playPause", "sources", "seekBack", "tracks", "info", "select"]) {
      assert.equal(padPress(ui, command), false, command);
    }
    assert.equal(ui.video.currentTime, 3000);
    assert.equal(shown, 1);
    assert.equal(tried, 0);
    admitted = true;
  } finally { ui.dispose(); }
  assert.equal(ui.controller.gamepadTarget(), null);
  assert.equal(padPress(ui, "playPause"), false);
});

test("gamepad shoulders prefer chapters, use the real next episode and refuse live or unreadable tracks", () => {
  let advanced = 0;
  const context = { hasNextEpisode: true, onNextEpisode: () => advanced++ };
  const ui = mount({ context });
  try {
    const chapters = { kind: "chapters", mode: "hidden", cues: [{ startTime: 0 }, { startTime: 340 }, { startTime: 720 }] };
    ui.video.textTracks = [chapters];
    padPress(ui, "previous");
    assert.equal(ui.video.currentTime, 340);
    padPress(ui, "next");
    assert.equal(ui.video.currentTime, 720);
    assert.equal(advanced, 0);
    padPress(ui, "next");
    assert.equal(advanced, 1);
    ui.video.textTracks = [{ kind: "chapters", mode: "hidden", get cues() { throw Error("not readable"); } }];
    assert.equal(padPress(ui, "next"), false);
    for (const [mode, cues] of [["disabled", null], ["hidden", []], ["showing", null]]) {
      const unavailable = { kind: "chapters", mode, cues };
      ui.video.textTracks = [unavailable];
      assert.equal(padPress(ui, "next"), false, mode);
      assert.equal(advanced, 1, "declared chapters are not an invitation to start the next episode");
      assert.equal(ui.video.currentTime, 720);
      assert.equal(unavailable.mode, mode, "the controller never enables a track");
    }
    ui.video.textTracks = [];
    assert.equal(padPress(ui, "previous"), false, "no previous episode action exists");
    assert.equal(padPress(ui, "next"), true);
    assert.equal(advanced, 2);
  } finally { ui.dispose(); }
  const live = mount({ context: { ...context, live: true } });
  try {
    for (const command of ["next", "previous", "seekForward", "seekBack"]) assert.equal(padPress(live, command), false);
    assert.equal(live.video.currentTime, 600);
    assert.equal(advanced, 2);
  } finally { live.dispose(); }
});

test("Previous uses the drawer's current target only when the chapter action reaches an episode boundary", () => {
  const episode = { id: "show:2:1", season: 2, episode: 1 };
  const previous = { id: "show:1:8", season: 1, episode: 8 };
  let valid = true, target = previous;
  const plays = [];
  const browse = {
    item: { type: "series", id: "show", name: "Show" }, episode, current: () => valid,
    episodes: () => [previous, episode], previous: () => target, play: picked => plays.push(picked),
  };
  const ui = mount({ context: { browse } });
  try {
    ui.video.textTracks = [{ kind: "chapters", mode: "hidden", cues: [{ startTime: 0 }, { startTime: 120 }] }];
    assert.equal(padPress(ui, "previous"), true);
    assert.equal(ui.video.currentTime, 120);
    assert.deepEqual(plays, []);
    ui.video.currentTime = 1;
    assert.equal(padPress(ui, "previous"), true);
    assert.deepEqual(plays, [previous]);
    ui.video.textTracks = [{ kind: "chapters", mode: "disabled", cues: [] }];
    assert.equal(padPress(ui, "previous"), false);
    ui.video.textTracks = [];
    assert.equal(padPress(ui, "previous"), true);
    target = undefined;
    assert.equal(padPress(ui, "previous"), false);
    target = previous;
    valid = false;
    assert.equal(padPress(ui, "previous"), false);
    assert.deepEqual(plays, [previous, previous]);
  } finally { ui.dispose(); }
});

test("a focused volume range still allows controller navigation, while a text editor owns the input", () => {
  const ui = mount();
  try {
    ui.host.querySelector("#pl-vol").focus();
    assert.equal(padPress(ui, "seekForward"), true);
    assert.equal(ui.video.currentTime, 610);
    assert.equal(padPress(ui, "moveLeft"), true);
    assert.equal(document.activeElement.id, "pl-play");
    const field = document.createElement("input");
    ui.stage.appendChild(field);
    field.focus();
    assert.equal(ui.controller.gamepadTarget(), null);
    assert.equal(padPress(ui, "seekForward"), false);
    assert.equal(ui.video.currentTime, 610);
    ui.host.querySelector("#pl-play").focus();
    assert.equal(ui.controller.gamepadTarget(), ui.stage);
  } finally { ui.dispose(); }
});

test("gamepad focus stays in the active player surface and never chooses a hidden button", () => {
  const ui = mount();
  try {
    const play = ui.host.querySelector("#pl-play");
    play.focus();
    fire(3000);
    assert.equal(ui.hidden(), true);
    assert.equal(padPress(ui, "select"), true);
    assert.equal(ui.video.paused, false);
    assert.equal(document.activeElement, play);
    padPress(ui, "select");
    assert.equal(ui.video.paused, true);
    const prompt = ui.host.querySelector("#pl-still");
    prompt.hidden = false;
    assert.equal(ui.controller.gamepadTarget(), prompt);
    for (const command of ["playPause", "seekForward", "tracks", "info", "sources"]) assert.equal(padPress(ui, command), false);
    padPress(ui, "select");
    assert.equal(document.activeElement.id, "pl-still-stop");
    padPress(ui, "moveRight");
    assert.equal(document.activeElement.id, "pl-still-go");
    assert.equal(ui.video.paused, true);
  } finally { ui.dispose(); }
});

test("gamepad track and info buttons open the real subtitle and audio menus, which own subsequent presses", () => {
  const track = { label: "English", kind: "captions", mode: "disabled", language: "en" };
  let selected, audio;
  const ui = mount({ context: {
    subtitleMenu: () => ({ tracks: [track], reason: "" }),
    onSelectSubtitle: item => { selected = item; },
    audioMenu: () => ({ reason: "", tracks: [{ label: "Audio", active: false, choose: () => { audio = true; } }] }),
  } });
  try {
    ui.video.textTracks = [track];
    assert.equal(padPress(ui, "tracks"), true);
    const menu = ui.host.querySelector("#pl-menu-subs");
    assert.equal(ui.controller.gamepadTarget(), menu);
    assert.equal(document.activeElement.dataset.value, "-1");
    for (const command of ["info", "playPause", "seekForward", "next", "sources"]) assert.equal(padPress(ui, command), false);
    assert.equal(ui.video.currentTime, 600);
    assert.equal(ui.video.paused, false);
    padPress(ui, "moveDown");
    padPress(ui, "select");
    assert.equal(selected, track);
    if (!menu.hidden) ui.controller.dismissSurface();
    assert.equal(padPress(ui, "info"), true);
    assert.equal(ui.controller.gamepadTarget(), ui.host.querySelector("#pl-menu-settings"));
    ui.host.querySelector('[data-action="player-audio"]').focus();
    padPress(ui, "select");
    assert.equal(audio, true);
  } finally { ui.dispose(); }
});

test("track menus explain the applied rule and choose the displayed track even when rows are filtered", () => {
  const manual = { label: "Selected", kind: "captions", language: "hi", mode: "showing" };
  const other = { label: "Hidden", kind: "subtitles", language: "de", mode: "disabled" };
  let chosen, audio;
  const ui = mount({ context: {
    audioMenu: () => ({ reason: "Backup audio language", tracks: [
      { label: "EN", active: false, choose: () => { audio = "en"; } },
      { label: "ES", active: true, choose: () => { audio = "es"; } },
    ] }),
    subtitleMenu: () => ({ reason: "Your choice", tracks: [manual] }),
    onSelectSubtitle: track => { chosen = track; }, onSubtitleFile() {},
  } });
  try {
    ui.video.textTracks = [other, manual];
    ui.host.querySelector("#pl-settings-btn").click();
    assert.match(ui.host.textContent, /Backup audio language/);
    ui.host.querySelector('[data-action="player-audio"][data-value="0"]').click();
    assert.equal(audio, "en");
    ui.host.querySelector("#pl-subs-btn").click();
    assert.match(ui.host.textContent, /Your choice/);
    assert.doesNotMatch(ui.host.textContent, /Hidden/);
    assert.ok(ui.host.querySelector('[data-action="player-subtitle-file"]'));
    assert.ok(ui.host.querySelector('[data-action="player-subtitle"][data-value="-1"]'));
    ui.host.querySelector('[data-action="player-subtitle"][data-value="0"]').click();
    assert.equal(chosen, manual);
  } finally { ui.dispose(); }
});

test("the subtitle picker follows the focused match as files arrive and offers removal only for local additions", () => {
  const own = { kind: "subtitles", label: "My <img> file", language: "", mode: "showing" };
  const zip = { kind: "subtitles", label: "Episode", language: "fr", mode: "disabled" };
  const tracks = [own], removed = [];
  const matches = new Map([
    [own, { origin: "Your file", local: true, endSeconds: 125 }],
    [zip, { origin: "Add-on 2 · ZIP", forced: true, endSeconds: 70 }],
  ]);
  const ui = mount({ context: {
    subtitleMenu: () => ({ tracks: tracks.slice(), reason: "Your choice", matches }),
    onRemoveSubtitle(track) { removed.push(track); tracks.splice(tracks.indexOf(track), 1); return true; },
  } });
  try {
    ui.video.textTracks = tracks;
    ui.video.duration = 100;
    ui.host.querySelector("#pl-subs-btn").click();
    const menu = ui.host.querySelector("#pl-menu-subs");
    const remove = () => menu.querySelector('[data-action="player-subtitle-remove"]');
    const first = remove();
    first.focus();
    tracks.unshift(zip);
    ui.controller.refreshSubtitles();
    assert.equal(document.activeElement, remove());
    assert.equal(remove().dataset.value, "1");
    assert.equal(menu.querySelectorAll('[data-action="player-subtitle-remove"]').length, 1);
    assert.match(menu.textContent, /Add-on 2 · ZIP · FR · Forced/);
    assert.match(menu.textContent, /Your file · Language unknown/);
    assert.match(menu.textContent, /2:05.*past video end/);
    assert.equal(menu.querySelector("img"), null);
    first.click();
    assert.deepEqual(removed, []);
    remove().click();
    assert.deepEqual(removed, [own]);
    assert.equal(remove(), null);
    assert.equal(menu.hidden, false);
    assert.equal(document.activeElement, menu.querySelector('[data-action="player-subtitle"][data-value="-1"]'));
    assert.match(menu.textContent, /Episode/);
  } finally { ui.dispose(); }
});

test("playback settings show only reported source badges on demand, without adding focus targets", async () => {
  const { STYLE } = await import("./sourceBadgeSettings.ts");
  const before = getSettings()[STYLE];
  let reads = 0;
  let fact = {quality:"720p",pills:["DV","SECRET"],facts:["HEVC","SECRET","ZZ ZZ"],factsLine:"SECRET",showsCached:false};
  updateSettings({[STYLE]:"tinted"});
  const ui = mount({context:{sourcePresentation:()=>{ reads++; return fact; }}});
  const open = () => ui.host.querySelector("#pl-settings-btn").click();
  const menu = ui.host.querySelector("#pl-menu-settings");
  try {
    assert.equal(reads,0);
    open();
    assert.equal(reads,1);
    assert.ok(menu.querySelector('[data-badge="quality.720p"]'));
    assert.equal(menu.querySelector('[data-badge="range.dv"]').getAttribute("aria-label"),"Dolby Vision");
    assert.match(menu.textContent,/Reported source/);
    assert.doesNotMatch(menu.innerHTML,/SECRET|ZZ ZZ|cached\.cached/);
    const buttons = menu.querySelectorAll("button").length;
    open();
    updateSettings({[STYLE]:"classic"});
    open();
    assert.equal(menu.querySelector(".source-badge"),null);
    assert.match(menu.textContent,/720p.*DV.*HEVC/);
    assert.doesNotMatch(menu.innerHTML,/SECRET|ZZ ZZ/);
    open();
    fact = {quality:"SECRET",pills:[],facts:[],factsLine:"SECRET",showsCached:false};
    open();
    assert.match(menu.textContent,/No source details reported/);
    assert.doesNotMatch(menu.innerHTML,/SECRET|quality\.720p/);
    open();
    fact = null;
    open();
    assert.doesNotMatch(menu.innerHTML,/Reported source|No source details reported/);
    assert.equal(menu.querySelectorAll("button").length,buttons);
  } finally { ui.dispose(); updateSettings({[STYLE]:before}); }
});

for (const event of ["vortx:profile-changed","vortx:addons-changed"]) {
  test(`an open playback menu drops revoked facts on ${event} without disturbing playback or focus`, () => {
    const fact = { quality:"720p", pills:["DV"], facts:["HEVC"], factsLine:"HEVC", showsCached:false };
    let allowed = true, reads = 0;
    const ui = mount({context:{sourcePresentation:()=>{ reads++; return allowed ? fact : null; }}});
    const menu = ui.host.querySelector("#pl-menu-settings");
    const notify = () => window.dispatchEvent(new Event(event));
    try {
      notify();
      assert.equal(reads,0,"the closed sheet does not parse optional details");
      ui.host.querySelector("#pl-settings-btn").click();
      // The closed-sheet profile change already retired the speed controls.
      const profile = event === "vortx:profile-changed";
      const selector = profile ? '[data-action="player-aspect"][aria-checked="true"]' : '[data-action="player-speed"]';
      const button = menu.querySelector(selector);
      assert.equal(button.disabled, false);
      button.focus();
      notify();
      assert.match(menu.textContent,/Reported source/,"still admitted");
      allowed = false;
      notify();
      assert.doesNotMatch(menu.innerHTML,/Reported source|720p|HEVC/);
      const active = menu.querySelector(selector);
      assert.equal(document.activeElement, active);
      assert.ok(active.isConnected && !active.disabled);
      if (!profile) assert.equal(active, button, "removing only the source section keeps the original control");
      assert.equal(menu.hidden,false);
      assert.equal(ui.video.paused,false);
      assert.equal(ui.video.currentTime,600);
      allowed = true;
      ui.video.dispatchEvent(new Event("ratechange"));
      assert.doesNotMatch(menu.innerHTML,/Reported source|720p|HEVC/,"an obsolete menu cannot regain its lease");
    } finally { ui.dispose(); }
    const final = reads;
    notify();
    assert.equal(reads,final);
  });
}

test("the subtitle picker remembers and forgets a series without accepting retired buttons", () => {
  const track = { label: "English", language: "en", mode: "showing", kind: "subtitles" };
  const actions = [];
  let remembered = false;
  const ui = mount({ context: {
    subtitleMenu: () => ({ tracks: [track], reason: "Your choice", series: remembered
      ? { forget() { actions.push("forget"); remembered = false; return true; } }
      : { remember() { actions.push("remember"); remembered = true; return true; } } }),
  } });
  try {
    ui.video.textTracks = [track];
    ui.host.querySelector("#pl-subs-btn").click();
    const remember = ui.host.querySelector('[data-action="player-series-remember"]');
    remember.click();
    remember.click();
    assert.deepEqual(actions, ["remember"]);
    ui.host.querySelector('[data-action="player-series-forget"]').click();
    assert.deepEqual(actions, ["remember", "forget"]);
  } finally { ui.dispose(); }
});

test("right-side touch volume requires opt-in and a single vertical drag, separate from holds and taps", () => {
  reset();
  const ui = mount();
  const surface = ui.host.querySelector("#pl-touch-volume");
  const drag = (type, init = {}) => ui.pointer(type, { target: surface, pointerType: "touch", clientX: 300, clientY: 180, ...init });
  ui.stage.getBoundingClientRect = () => ({ width: 400, height: 360, left: 0, top: 0 });
  assert.ok(surface?.hidden);
  updateSettings({ verticalSwipes: true });
  try {
    assert.equal(surface.hidden, false);
    drag("pointerdown");
    drag("pointermove", { clientY: 175 });
    assert.equal(ui.video.volume, 0.5);
    drag("pointermove", { clientX: 240 });
    drag("pointermove", { clientY: 0 });
    drag("pointerup");
    assert.equal(ui.video.volume, 0.5, "horizontal movement stays outside the gesture");
    drag("pointerdown");
    drag("pointermove", { clientY: 90 });
    assert.equal(pending(450).length, 0);
    assert.ok(ui.video.volume > 0.5 && ui.video.volume < 1);
    assert.match(ui.pill().textContent, /Volume .*%/);
    drag("pointermove", { clientY: 600 });
    assert.equal(ui.video.volume, 0);
    assert.ok(ui.video.muted);
    drag("pointermove", { clientY: -200 });
    assert.equal(ui.video.volume, 1);
    assert.equal(ui.video.muted, false);
    drag("pointerup");
    assert.equal(ui.pill().hidden, true);
    surface.dispatchEvent(new FakeEvent("click", { bubbles: true, detail: 1 }));
    assert.equal(ui.video.paused, false, "swiping does not also toggle playback");
    drag("pointerdown");
    fire(450);
    drag("pointermove", { clientY: 330 });
    assert.equal(ui.video.volume, 1, "a speed hold owns the press");
    drag("pointerup");
    assert.equal(ui.video.playbackRate, 1);
    for (const cancel of [
      () => drag("pointercancel"),
      () => drag("lostpointercapture"),
      () => drag("pointerdown", { pointerId: 2, isPrimary: false }),
      () => window.dispatchEvent(new Event("blur")),
      () => dom.document.dispatchEvent(new FakeEvent("visibilitychange")),
    ]) {
      drag("pointerdown");
      cancel();
      drag("pointermove", { clientY: 350 });
      assert.equal(ui.video.volume, 1);
      assert.equal(pending(450).length, 0);
    }
    drag("pointerdown");
    updateSettings({ verticalSwipes: false });
    drag("pointermove", { clientY: 350 });
    assert.ok(surface.hidden);
    assert.equal(ui.video.volume, 1);
  } finally {
    updateSettings({ verticalSwipes: false });
    ui.dispose();
  }
});

test("a browser that fixes media volume leaves mute alone and directs viewers to device buttons", () => {
  updateSettings({ verticalSwipes: true });
  const ui = mount();
  const surface = ui.host.querySelector("#pl-touch-volume");
  try {
    ui.video.muted = true;
    for (const set of [() => {}, () => { throw new Error("read only"); }]) {
      Object.defineProperty(ui.video, "volume", { configurable: true, get: () => 0.5, set });
      ui.pointer("pointerdown", { target: surface, pointerType: "touch" });
      ui.pointer("pointermove", { target: surface, pointerType: "touch", clientY: 0 });
      assert.equal(ui.video.muted, true);
      assert.match(ui.pill().textContent, /device/i);
      ui.pointer("pointerup", { target: surface, pointerType: "touch" });
    }
  } finally {
    updateSettings({ verticalSwipes: false });
    ui.dispose();
  }
});

test("only a receiver for the mounted source can be invoked and disposal retires its chooser", async () => {
  let current = true, calls = 0, notify;
  const src = "https://media.example.com/watch.mp4";
  const remote = Object.assign(new EventTarget(), {
    state: "disconnected",
    async watchAvailability(callback) { notify = callback; return 2; },
    async cancelWatchAvailability(id) { assert.equal(id, 2); },
    async prompt() { ++calls; },
  });
  const ui = mount({ media: { remote, currentSrc: src, src, readyState: 3, videoWidth: 700, isConnected: true },
    context: { receiverSource: { url: src, current: () => current } } });
  const button = ui.host.querySelector("#pl-cast");
  assert.equal(button.hidden, true);
  notify(true);
  assert.equal(button.hidden, false);
  button.click();
  assert.equal(calls, 1);
  await Promise.resolve();
  current = false;
  button.click();
  assert.equal(calls, 1);
  assert.equal(button.hidden, true);
  ui.dispose();
  notify(true);
  assert.equal(button.hidden, true);
});

test("unsupported display controls stay hidden and programmatic clicks cannot invoke missing methods", () => {
  const ui = mount();
  for (const selector of ["#pl-cast", "#pl-fs", "#pl-pip"]) {
    const button = ui.host.querySelector(selector);
    assert.equal(button.hidden, true);
    button.click();
  }
  ui.dispose();
});

function withScrubFrames(run, { live = false, media = {}, admitted = true, context = {} } = {}) {
  const create = dom.document.createElement.bind(dom.document);
  const draws = [], atlases = [], writes = [];
  let current = true, position = 600;
  const src = "https://media.example.com/film.mp4";
  const fakeCanvas = canvas => {
    canvas.getContext = kind => {
      assert.equal(kind, "2d");
      return { drawImage: (...args) => draws.push(args), clearRect() {} };
    };
    return canvas;
  };
  dom.document.createElement = tag => {
    if (tag === "video" || tag === "img") throw Error("no extra media");
    if (tag !== "canvas") return create(tag);
    const sheet = fakeCanvas(create(tag));
    atlases.push(sheet);
    return sheet;
  };
  const ui = mount({
    media: { src, currentSrc: src, isConnected: true, videoWidth: 1920, videoHeight: 1080, readyState: 4, ...media },
    context: { live, momentSource: admitted ? { url: src, identity: ["item"], current: () => current } : undefined,
      canPreviewFrame: () => admitted && current, ...context },
  });
  const frame = ui.host.querySelector("#pl-frame");
  if (frame) fakeCanvas(frame);
  const seek = ui.host.querySelector("#pl-seek");
  seek.getBoundingClientRect = () => ({ left: 0, width: 3000 });
  const scrub = (type, clientX) => ui.pointer(type, { target: seek, clientX });
  Object.defineProperty(ui.video, "currentTime", { get: () => position, set: t => writes.push(t) });
  const sample = t => { position = t; ui.video.dispatchEvent(new Event("timeupdate")); };
  try {
    run({ ui, frame, draws, atlases, writes, sample, scrub, revoke() { current = false; } });
  } finally { ui.dispose(); dom.document.createElement = create; }
}

test("a scrub paints only already decoded frames within one fixed sheet and commits one seek on release", () => {
  withScrubFrames(({ ui, frame, draws, atlases, writes, sample, scrub, revoke }) => {
    for (const t of [600, 601, 602]) sample(t);
    assert.equal(draws.length, 1, "one draw in each time bucket");
    assert.equal(draws[0][0], ui.video);
    scrub("pointerdown", 607);
    assert.equal(frame.hidden, false);
    assert.equal(draws.at(-1)[0], atlases[0]);
    scrub("pointermove", 2000);
    assert.equal(frame.hidden, true, "unseen video has only a time preview");
    assert.match(ui.host.querySelector("#pl-tip").textContent, /33:20/);
    scrub("pointermove", 598);
    assert.equal(frame.hidden, false, "the nearest decoded picture can be just ahead of the pointer");
    scrub("pointermove", 609);
    assert.equal(frame.hidden, false);
    assert.deepEqual(writes, []);
    scrub("pointerup", 609);
    scrub("pointerup", 612);
    assert.deepEqual(writes, [609]);
    assert.equal(frame.hidden, true);
    for (let t = 0; t < 3000; t += 5) sample(t);
    assert.equal(atlases.length, 1);
    assert.ok(atlases[0].width * atlases[0].height <= 1024 * 1024);
    assert.ok(draws.filter(([from]) => from === ui.video).length <= 64);
    scrub("pointermove", 609);
    assert.equal(frame.hidden, false);
    revoke();
    window.dispatchEvent(new Event("vortx:profile-changed"));
    assert.equal(frame.hidden, true);
    assert.equal(atlases[0].width, 0, "the retired viewer's sheet has been erased");
    scrub("pointermove", 609);
    assert.equal(frame.hidden, true);
  });
});

test("a stationary scrub picks up a new local frame immediately and keeps it during a pending seek", () => {
  withScrubFrames(({ ui, frame, draws, sample, scrub, writes }) => {
    scrub("pointermove", 562);
    assert.ok(frame.hidden);
    sample(565);
    assert.equal(frame.hidden, false, "a sample in the next cell repaints without a second pointer event");
    assert.equal(draws.length, 2);
    ui.video.seeking = true;
    scrub("pointermove", 535);
    assert.equal(frame.hidden, false, "a saved picture remains valid at the 30 second boundary");
    sample(538);
    assert.equal(draws.length, 2, "never draw a new video frame until the seek settles");
    scrub("pointermove", 534);
    assert.ok(frame.hidden);
    assert.deepEqual(writes, []);
  });
});

test("scrub thumbnails stay off for unavailable, encrypted, external, live or unowned pictures", () => {
  for (const options of [{ live: true }, { admitted: false }, { media: { mediaKeys: {} } },
    { media: { currentSrc: "blob:another" } }, { media: { remote: { state: "connected" } } },
    { media: { webkitKeys: {} } }, { media: { webkitCurrentPlaybackTargetIsWireless: true } }]) {
    withScrubFrames(({ sample, scrub, draws, frame }) => {
      sample(600);
      scrub("pointermove", 605);
      assert.equal(frame?.hidden ?? true, true);
      assert.equal(draws.length, 0);
    }, options);
  }
  for (const event of ["encrypted", "waitingforkey", "webkitneedkey", "vortx:profile-changed"]) {
    withScrubFrames(({ ui, sample, scrub, frame, atlases }) => {
      sample(600);
      scrub("pointermove", 605);
      assert.equal(frame.hidden, false);
      (event === "vortx:profile-changed" ? window : ui.video).dispatchEvent(new Event(event));
      sample(660);
      scrub("pointermove", 660);
      assert.equal(frame.hidden, true, event);
      assert.equal(atlases[0].width, 0);
    });
  }
});

test("local thumbnails use existing pictures regardless of browser data preference, with no network request", () => {
  const original = Object.getOwnPropertyDescriptor(navigator, "connection");
  const fetch = globalThis.fetch;
  const requests = [];
  globalThis.fetch = (...args) => { requests.push(args); throw Error(); };
  try {
    Object.defineProperty(navigator, "connection", { configurable: true, value: { saveData: true } });
    withScrubFrames(({ draws, sample, scrub }) => {
      sample(600);
      scrub("pointermove", 608);
      assert.equal(draws.length, 2);
      navigator.connection.saveData = false;
      sample(600);
      scrub("pointermove", 608);
      assert.equal(draws.length, 2);
    });
    assert.deepEqual(requests, []);
  } finally {
    globalThis.fetch = fetch;
    if (original) Object.defineProperty(navigator, "connection", original);
    else delete navigator.connection;
  }
});

test("denied receiver inspection and partial event surfaces leave ordinary web playback usable", () => {
  Object.defineProperty(FakeVideo.prototype, "remote", { configurable: true, get() { throw new DOMException("Denied", "SecurityError"); } });
  try {
    withScrubFrames(({ ui, sample, scrub, draws }) => {
      sample(600);
      scrub("pointermove", 602);
      assert.deepEqual(draws, []);
      ui.host.querySelector("#pl-play").click();
      assert.equal(ui.video.paused, true);
    });
  } finally { delete FakeVideo.prototype.remote; }
  withScrubFrames(({ sample, draws }) => {
    sample(600);
    assert.deepEqual(draws, []);
  }, { media: { remote: { state: "disconnected", addEventListener: "unavailable" } } });
});

test("foreign storage updates preserve a frame while a receiver replacement retires the observed output", () => {
  const remote = new EventTarget();
  remote.state = "disconnected";
  const removed = [];
  remote.removeEventListener = (name, fn) => {
    removed.push(name);
    EventTarget.prototype.removeEventListener.call(remote,name,fn);
  };
  withScrubFrames(({ ui, frame, sample, scrub }) => {
    sample(600);
    const storage = Object.assign(new Event("storage"), {key:"vortx.web.progress.v1"});
    window.dispatchEvent(storage);
    scrub("pointermove", 605);
    assert.equal(frame.hidden, false);
    ui.video.remote = Object.assign(new EventTarget(), { state:"disconnected" });
    scrub("pointermove", 605);
    assert.equal(frame.hidden, true);
  }, { media: { remote } });
  assert.ok(removed.filter(name => name === "connecting").length >= 2);
});

test("a horizontal picture swipe previews relative to the press, reverses and commits exactly once", () => {
  const ui = mount({paused:true,media:{readyState:4,src:"play-1"}});
  try {
    ui.stage.getBoundingClientRect=()=>({left:0,width:1000,height:500});
    const target=ui.host.querySelector("#pl-touch-seek");
    assert.ok(target);
    const move=(type,clientX)=>ui.pointer(type,{target,pointerType:"touch",clientX,clientY:200});
    const writes=[];
    Object.defineProperty(ui.video,"currentTime",{get:()=>600,set:t=>writes.push(t)});
    move("pointerdown",500);
    move("pointermove",700);
    assert.equal(ui.host.querySelector("#pl-seek").getAttribute("aria-valuenow"),"620");
    move("pointermove",300);
    assert.equal(ui.host.querySelector("#pl-seek").getAttribute("aria-valuenow"),"580");
    assert.equal(ui.controller.gamepadTarget(),null);
    assert.deepEqual(writes,[]);
    move("pointerup",300);
    move("pointerup",300);
    target.dispatchEvent(new FakeEvent("click",{bubbles:true,detail:1}));
    assert.equal(ui.video.paused,true);
    assert.deepEqual(writes,[580]);
  } finally {ui.dispose();}
});

test("source, owner, modal, pinch, capture and visibility changes discard a pending picture swipe", () => {
  let admitted=true;
  const ui=mount({media:{readyState:4,src:"play-1"},context:{canSeek:()=>admitted}});
  try {
    ui.stage.getBoundingClientRect=()=>({left:0,width:1000,height:500});
    const target=ui.host.querySelector("#pl-touch-seek");
    assert.ok(target);
    const move=(type,extra={})=>ui.pointer(type,{target,pointerType:"touch",clientX:400,clientY:200,...extra});
    for (const cancel of [
      ()=>move("pointercancel"),
      ()=>move("lostpointercapture"),
      ()=>move("pointerdown",{isPrimary:false,pointerId:2}),
      ()=>{ui.video.src="play-2";},
      ()=>{admitted=false;},
      ()=>ui.controller.dismissSurface(),
      ()=>window.dispatchEvent(new Event("blur")),
      ()=>ui.video.dispatchEvent(new Event("durationchange")),
      ()=>ui.host.querySelector("#pl-settings-btn").click(),
    ]) {
      admitted=true;
      ui.video.src="play-1";
      move("pointerdown");
      move("pointermove",{clientX:600});
      assert.equal(pending(450).length,0);
      assert.equal(ui.host.querySelector("#pl-seek").getAttribute("aria-valuenow"),"620");
      cancel();
      move("pointerup",{clientX:600});
      assert.equal(ui.video.currentTime,600);
      assert.equal(ui.host.querySelector("#pl-seek").getAttribute("aria-valuenow"),"600");
    }
  } finally {ui.dispose();}
});

test("picture swipes never take a live timeline, vertical drag, speed hold or mouse pointer", () => {
  for (const live of [false,true]) {
    const ui=mount({context:{live}});
    try {
      ui.stage.getBoundingClientRect=()=>({width:1000,height:500});
      const target=ui.host.querySelector("#pl-touch-seek");
      assert.ok(target);
      assert.equal(target.hidden,live);
      const move=(type,extra={})=>ui.pointer(type,{target,pointerType:"touch",clientX:400,clientY:200,...extra});
      move("pointerdown");
      move("pointermove",{clientY:350});
      move("pointerup",{clientX:600});
      move("pointerdown",{pointerType:"mouse"});
      move("pointermove",{pointerType:"mouse",clientX:600});
      move("pointerup",{pointerType:"mouse",clientX:600});
      move("pointerdown");
      if(!live)fire(450);
      move("pointermove",{clientX:600});
      move("pointerup",{clientX:600});
      assert.equal(ui.video.currentTime,600);
      assert.equal(ui.video.playbackRate,1);
    } finally {ui.dispose();}
  }
});

function pinchPicture(ui) {
  const target = ui.host.querySelector("#pl-touch-seek");
  ui.stage.getBoundingClientRect = () => ({ left: 0, width: 1000, height: 500 });
  const send = (type, pointerId, clientX) => ui.pointer(type, {
    pointerType: "touch", target, pointerId, isPrimary: pointerId === 1, clientX, clientY: 200,
  });
  return {
    start() { send("pointerdown", 1, 100); send("pointerdown", 2, 200); },
    move(x) { send("pointermove", 2, x); },
    end() { send("pointerup", 2, 200); send("pointerup", 1, 100); },
    send,
  };
}

test("pinching adjusts only the picture continuously, clamps, and starts the next pinch at that zoom", () => {
  const ui = mount({ media:{ readyState:4, src:"source" } });
  try {
    const gesture = pinchPicture(ui);
    gesture.start();
    gesture.move(225);
    assert.equal(ui.video.style.scale, "1.25");
    assert.equal(ui.pill().textContent, "125%");
    assert.equal(ui.controller.gamepadTarget(), null);
    assert.equal(pending(450).length, 0);
    gesture.move(275);
    assert.equal(ui.video.style.scale, "1.75");
    gesture.move(560);
    assert.equal(ui.video.style.scale, "3");
    gesture.end();
    assert.equal(ui.video.style.scale, "3");
    gesture.start();
    gesture.move(150);
    assert.equal(ui.video.style.scale, "1.5");
    gesture.end();
    gesture.start();
    gesture.move(125);
    gesture.end();
    assert.ok(!ui.video.style.scale);
    assert.ok(!ui.stage.style.scale);
    assert.equal(ui.video.currentTime, 600);
    assert.equal(ui.video.playbackRate, 1);
    assert.equal(ui.video.volume, 0.5);
    assert.ok(ui.pill().hidden);
  } finally { ui.dispose(); }
});

test("a pinch rolls back on cancellation and never survives owner, media, or aspect replacement", () => {
  let admitted = true;
  const ui = mount({ paused:true, media:{ readyState:4, src:"source" }, context:{ canSeek:()=>admitted } });
  try {
    const gesture = pinchPicture(ui);
    for (const cancel of [
      () => gesture.send("pointercancel", 1, 100),
      () => gesture.send("lostpointercapture", 2, 300),
      () => gesture.send("pointerdown", 3, 150),
      () => window.dispatchEvent(new Event("blur")),
      () => ui.controller.dismissSurface(),
      () => { admitted = false; },
      () => { ui.video.src = "new"; },
      () => ui.video.dispatchEvent(new Event("loadstart")),
    ]) {
      admitted = true;
      ui.video.src = "source";
      gesture.start(); gesture.move(300);
      assert.equal(ui.video.style.scale, "2");
      cancel(); gesture.end();
      assert.ok(!ui.video.style.scale);
    }
    admitted = true;
    gesture.start(); gesture.move(300); gesture.end();
    ui.host.querySelector("#pl-settings-btn").click();
    ui.host.querySelector('[data-action="player-aspect"]').click();
    assert.ok(!ui.video.style.scale);
    ui.controller.dismissSurface();
    gesture.start(); gesture.move(300); gesture.end();
    ui.video.dispatchEvent(new Event("emptied"));
    assert.ok(!ui.video.style.scale);
    assert.equal(ui.video.currentTime, 600);
    assert.equal(ui.video.paused,true);
  } finally { ui.dispose(); }
});

test("two contacts cannot zoom a live or cast picture or a disabled timeline", () => {
  for (const options of [{ context:{live:true} }, { media:{remote:{state:"connected"}} }, { context:{canSeek:()=>false} }]) {
    const ui = mount({ ...options, media:{ readyState:4, src:"source", ...options.media } });
    try {
      const gesture = pinchPicture(ui);
      gesture.start(); gesture.move(350); gesture.end();
      assert.ok(!ui.video.style.scale);
      assert.equal(ui.video.currentTime,600);
    } finally { ui.dispose(); }
  }
});

test("the browser keeps its own caption plane at native size, including forced and late tracks", () => {
  for (const kind of ["captions", "subtitles", "forced"]) {
    const row = { kind, mode:"showing", default:true };
    const tracks = Object.assign(new EventTarget(), { 0:row, length:1 });
    const ui = mount({ media:{ readyState:4, src:"source", textTracks:tracks } });
    try {
      const gesture = pinchPicture(ui);
      gesture.start(); gesture.move(350); gesture.end();
      assert.ok(!ui.video.style.scale);
      row.mode = "disabled";
      tracks.dispatchEvent(new Event("change"));
      gesture.start(); gesture.move(300); gesture.end();
      assert.equal(ui.video.style.scale, "2");
      row.mode = "showing";
      tracks.dispatchEvent(new Event("change"));
      assert.ok(!ui.video.style.scale);
      row.mode = "disabled";
      gesture.start(); gesture.move(300);
      assert.equal(ui.video.style.scale, "2");
      row.mode = "showing";
      tracks.dispatchEvent(new Event("addtrack"));
      gesture.end();
      assert.ok(!ui.video.style.scale);
    } finally { ui.dispose(); }
  }
});

test("keyboard speed cannot interrupt pinch and a connected receiver clears committed zoom", () => {
  const remote = Object.assign(new EventTarget(), { state:"disconnected" });
  const ui = mount({ media:{ readyState:4, src:"source", remote } });
  try {
    const gesture = pinchPicture(ui);
    gesture.start(); gesture.move(300);
    assert.equal(ui.controller.holdKey({key:"h",code:"KeyH"}),false);
    assert.equal(ui.video.playbackRate,1);
    gesture.end();
    assert.equal(ui.video.style.scale,"2");
    remote.state = "connected";
    remote.dispatchEvent(new Event("connect"));
    assert.ok(!ui.video.style.scale);
  } finally { ui.dispose(); }
});

test("reported source honours local category order and visibility without changing source facts", async () => {
  const {badgePackEditor} = await import("./sourceBadges.ts");
  const editor = badgePackEditor({id:"viewer"});
  const pack = {version:1,style:"plain",order:["codec","range","audio","sourceType","quality","direct","size","seeders","languages"],hidden:["range"],tints:{}};
  assert.ok(editor.save(pack));
  const fact = Object.freeze({quality:"720p",pills:["DV"],facts:["HEVC"],factsLine:"HEVC",showsCached:false});
  const ui = mount({context:{sourcePresentation:()=>fact}});
  try {
    ui.host.querySelector("#pl-settings-btn").click();
    const info = ui.host.querySelector(".pl-source-details");
    assert.match(info.innerHTML,/codec.hevc.*quality.720p/);
    assert.doesNotMatch(info.innerHTML,/range.dv/);
    assert.deepEqual(fact.pills,["DV"]);
  } finally { ui.dispose(); editor.save(null); }
});

test("Playback info measures the element only while visible and keeps release names out of the panel", () => {
  let samples = 0;
  const ui = mount({ media: {
    videoWidth: 1280, videoHeight: 720, readyState: 4, sinkId: "device-secret",
    currentSrc: "https://media.invalid/secret/2160p.Atmos.HEVC.mkv?token=a",
    buffered: { length: 2, start: i => [570, 640][i], end: i => [605.5, 800][i] },
    getVideoPlaybackQuality() { samples++; return { totalVideoFrames: 180, droppedVideoFrames: 2 }; },
  } });
  try {
    assert.equal(samples, 0);
    assert.equal(padPress(ui, "info"), true);
    const item = ui.host.querySelector('[data-action="player-info"]');
    assert.equal(item?.textContent, "Playback info");
    assert.equal(document.activeElement, item, "Info then OK on a controller");
    padPress(ui, "select");
    const panel = ui.host.querySelector(".pl-info");
    assert.ok(panel?.contains(document.activeElement));
    assert.equal(ui.controller.gamepadTarget(), panel);
    assert.match(panel.textContent, /1280 × 720/);
    assert.match(panel.textContent, /5\.5 s/);
    assert.match(panel.textContent, /Dropped.*2/);
    assert.doesNotMatch(panel.textContent, /secret|2160|Atmos|HEVC|mkv|https|Hardware|Software|passthrough/i);
    assert.equal(samples, 1);
    const focus = document.activeElement;
    ui.video.videoWidth = 1920;
    ui.video.videoHeight = 1080;
    ui.video.buffered = { length: 0 };
    tick();
    assert.equal(samples, 2);
    assert.equal(document.activeElement, focus);
    assert.match(panel.textContent, /1920 × 1080/);
    assert.doesNotMatch(panel.textContent, /1280|5\.5 s/);
    ui.wheel({ target: panel, deltaY: 150 });
    focus.dispatchEvent(keydown("ArrowDown"));
    assert.equal(ui.video.currentTime, 600);
    assert.equal(ui.video.paused, false);
    assert.equal(ui.controller.dismissSurface(), true);
    assert.equal(panel.isConnected, false);
    assert.ok(document.activeElement.isConnected);
    tick();
    assert.equal(samples, 2, "closing stops all measurement");
  } finally { ui.dispose(); }
});

test("TV Info, visibility and source disposal dismiss the panel without capturing playback controls", () => {
  const ui = mount({ media: {
    videoWidth: NaN, videoHeight: 1080, readyState: 4, getVideoPlaybackQuality() { throw Error("private path"); },
  } });
  try {
    const remote = () => ui.stage.dispatchEvent(keydown("Unidentified", { keyCode: 457 }));
    remote();
    const panel = ui.host.querySelector(".pl-info");
    assert.ok(panel);
    assert.match(panel.textContent, /HTML video/);
    assert.doesNotMatch(panel.textContent, /private|NaN|1080|Dropped/);
    document.hidden = true;
    document.dispatchEvent(new FakeEvent("visibilitychange"));
    assert.equal(panel.isConnected, false);
    document.hidden = false;
    remote();
    assert.ok(ui.host.querySelector(".pl-info"));
    document.activeElement.dispatchEvent(keydown("Escape"));
    assert.equal(ui.host.querySelector(".pl-info"), null);
    assert.equal(ui.video.paused, false);
    remote();
    ui.controller.dispose();
    assert.equal(ui.host.querySelector(".pl-info"), null);
  } finally { document.hidden = false; ui.host.remove(); }
});

test("HLS info follows the playing fragment, never a future level, unparsed declaration or previous audio", () => {
  const ui = mount({ media: { readyState: 4, videoWidth: 1280, videoHeight: 720 } });
  const listeners = new Map();
  class Hls {
    static Events = { FRAG_PARSING_INIT_SEGMENT: "init", FRAG_CHANGED: "playing", FRAG_BUFFERED: "buffered",
      AUDIO_TRACK_SWITCHING: "switch", MEDIA_DETACHING: "detach" };
    media = ui.video;
    currentLevel = 0;
    audioTrack = -1;
    levels = [{ videoCodec: "av01", audioCodec: "ec-3", videoRange: "SDR", bitrate: 99_000_000,
      attrs: { "VIDEO-RANGE": "PQ" } }, { videoCodec: "vp09" }];
    on(event, fn) { listeners.set(event, fn); }
    off(event, fn) { if (listeners.get(event) === fn) listeners.delete(event); }
    emit(event, data) { listeners.get(event)?.(event, data); }
  }
  const hls = new Hls();
  try {
    ui.controller.setHls(hls);
    const frag = { type: "main", level: 0, cc: 7, start: 599, duration: 4, stats: { loaded: 750000, total: 750000 } };
    hls.emit("init", { frag, tracks: {
      video: { codec: "avc1.42E01E", levelCodec: "av01", container: "video/mp4" },
      audio: { codec: "mp4a.40.2", metadata: { channelCount: 2 } },
    } });
    hls.emit("buffered", { frag });
    hls.emit("playing", { frag });
    hls.emit("init", { frag: { ...frag, start: 603, level: 1 }, tracks: { video: { codec: "vp09" } } });
    ui.host.querySelector("#pl-settings-btn").click();
    ui.host.querySelector('[data-action="player-info"]')?.click();
    const panel = ui.host.querySelector(".pl-info");
    assert.ok(panel);
    assert.match(panel.textContent, /H\.264/);
    assert.match(panel.textContent, /AAC/);
    assert.match(panel.textContent, /2 ch/);
    assert.match(panel.textContent, /MP4/);
    assert.match(panel.textContent, /1\.5 Mb\/s/);
    assert.match(panel.textContent, /PQ/);
    assert.doesNotMatch(panel.textContent, /AV1|E-AC-3|VP9|99 Mb|SDR/);
    hls.emit("switch", {});
    hls.audioTrack = 1;
    hls.audioTracks = [{}, { url: "https://private.invalid/audio" }];
    tick();
    assert.doesNotMatch(panel.textContent, /AAC|2 ch|private/);
    const alternate = { ...frag, type: "audio", level: 1 };
    hls.emit("init", { frag: alternate, tracks: { audio: { codec: "ec-3", metadata: { channelCount: 6 } } } });
    hls.emit("buffered", { frag: alternate });
    tick();
    assert.match(panel.textContent, /E-AC-3.*6 ch/);
    hls.emit("switch", {});
    hls.emit("buffered", { frag: { ...alternate } });
    tick();
    assert.doesNotMatch(panel.textContent, /E-AC-3|6 ch/, "a reused audio group ID needs fresh parsed metadata");
    ui.video.currentTime = 604;
    tick();
    assert.doesNotMatch(panel.textContent, /H\.264|PQ/);
    ui.controller.setHls(null);
    assert.equal(listeners.size, 0);
    tick();
    assert.doesNotMatch(panel.textContent, /HLS|MP4/);
  } finally { ui.dispose(); }
});

test("a detached info button cannot dismiss, strand or refresh a newer panel", () => {
  let samples = 0;
  const ui = mount({ media: { readyState: 4, getVideoPlaybackQuality() { ++samples; } } });
  try {
    const remote = () => ui.stage.dispatchEvent(keydown("Info"));
    remote();
    const stale = document.activeElement;
    stale.click();
    remote();
    const current = ui.host.querySelector(".pl-info");
    assert.equal(samples, 2);
    stale.click();
    assert.equal(ui.controller.gamepadTarget(), current);
    assert.ok(current?.contains(document.activeElement));
    tick();
    assert.equal(samples, 3);
    assert.equal(ui.controller.dismissSurface(), true);
    assert.equal(current.isConnected, false);
  } finally { ui.dispose(); }
});

test("interval estimates ignore seeks and pause, and remote output never exposes a device ID", () => {
  const clock = globalThis.performance;
  let time = 10_000, frames = 250;
  globalThis.performance = { now: () => time };
  const ui = mount({ media: {
    readyState: 4, remote: { state: "connected" }, sinkId: "private-sink", webkitVideoDecodedByteCount: 1000,
    getVideoPlaybackQuality() { return { totalVideoFrames: frames, droppedVideoFrames: 0 }; },
  } });
  try {
    ui.stage.dispatchEvent(keydown("Info"));
    const panel = ui.host.querySelector(".pl-info");
    assert.match(panel.textContent, /Remote playback/);
    assert.doesNotMatch(panel.textContent, /private-sink|fps|Mb\/s/);
    time += 1000;
    frames += 24;
    ui.video.currentTime++;
    ui.video.webkitVideoDecodedByteCount += 1_000_000;
    tick();
    assert.match(panel.textContent, /24 fps/);
    assert.match(panel.textContent, /8 Mb\/s/);
    time += 1000;
    ui.video.currentTime += 120;
    tick();
    assert.doesNotMatch(panel.textContent, /fps|Mb\/s/);
    ui.video.paused = true;
    time += 1000;
    tick();
    assert.doesNotMatch(panel.textContent, /fps|Mb\/s/);
    ui.video.seeking = true;
    tick();
    assert.doesNotMatch(panel.textContent, /Dropped/);
  } finally { ui.dispose(); globalThis.performance = clock; }
});

test("Play, the picture button and gamepad can resume a failed source without replaying its expired address", () => {
  let admitted = true, expired = true, requests = 0;
  const ui = mount({ paused: true, context: {
    canSeek: () => admitted, onResumeFailedSource: () => { requests++; return expired; },
  } });
  try {
    ui.host.querySelector("#pl-play").click();
    ui.host.querySelector("#pl-bigplay").click();
    padPress(ui, "playPause");
    assert.equal(requests, 3);
    assert.equal(ui.video.paused, true);
    admitted = false;
    ui.host.querySelector("#pl-play").click();
    assert.equal(requests, 3);
    admitted = true;
    expired = false;
    padPress(ui, "playPause");
    assert.equal(ui.video.paused, false, "an ordinary resume still plays the original video");
  } finally { ui.dispose(); }
});

const actionKey = "vortx.web.player.actions.v1";
const arrange = (root, op, key) => root.querySelector('[data-organize="' + op + '"]' + (key ? '[data-control="' + key + '"]' : ""));

test("the player edits real toolbar buttons, keeps More and transport, and restores the stock layout", () => {
  store.delete(actionKey);
  const ui = mount();
  try {
    const find = selector => ui.host.querySelector(selector);
    const bar = find(".pl-bar");
    const stock = bar.querySelectorAll("button").map(button => button.id);
    const subtitles = find("#pl-subs-btn");
    const more = find("[data-player-more]");
    assert.equal(more, find("#pl-settings-btn"), "the existing gear remains the entry point");
    more.click();
    find("[data-player-edit]").click();
    const editor = find("[data-player-editor]");
    assert.equal(editor.hidden, false);
    assert.ok(editor.contains(document.activeElement));
    arrange(editor, "show", "sleep").click();
    arrange(editor, "up", "sleep").click();
    assert.equal(document.activeElement.dataset.control, "sleep");
    assert.ok(bar.querySelector('[data-quick="sleep"]'));
    arrange(editor, "hide", "subtitles").click();
    assert.equal(bar.contains(subtitles), false);
    assert.ok(bar.contains(more));
    assert.ok(bar.contains(find("#pl-play")));
    assert.ok(find("#pl-seek"));
    assert.ok(find(".pl-back"));
    assert.equal(ui.controller.dismissSurface(), true);
    assert.equal(document.activeElement, find("[data-player-edit]"));
    assert.ok(find("#pl-menu-settings").contains(subtitles));
    subtitles.click();
    assert.equal(find("#pl-menu-subs").hidden, false);
    assert.ok(find("#pl-menu-subs").contains(document.activeElement));
    assert.equal(ui.controller.dismissSurface(), true);
    assert.equal(find("#pl-menu-settings").hidden, false);
    assert.equal(document.activeElement, subtitles);
    assert.equal(ui.controller.dismissSurface(), true);
    assert.equal(document.activeElement, more);
    more.click();
    subtitles.click();
    const off = find('[data-action="player-subtitle"][data-value="-1"]');
    off.focus();
    off.click();
    assert.equal(document.activeElement.id, "pl-settings-btn", "a selection cannot leave focus on a hidden track");
    bar.querySelector('[data-quick="sleep"]').click();
    assert.equal(document.activeElement.dataset.action, "player-sleep");
    find('[data-action="player-sleep"][data-value="15"]').click();
    fire(15 * 60_000);
    assert.equal(ui.video.paused, true);
    assert.equal(ui.video.currentTime, 600);
    find("[data-player-edit]").click();
    arrange(editor, "reset").click();
    assert.equal(store.has(actionKey), false);
    assert.deepEqual(bar.querySelectorAll("button").map(button => button.id), stock);
    assert.equal(find("#pl-subs-btn"), subtitles, "reset keeps the wired control");
  } finally { ui.dispose(); store.delete(actionKey); }
});

test("all optional actions can live in More without exposing unsupported controls or losing gamepad input", () => {
  store.set(actionKey, JSON.stringify({ bar: [], more: ["sources", "subtitles", "frame", "cast", "pip"] }));
  const ui = mount({ context: { live: true } });
  try {
    const find = selector => ui.host.querySelector(selector);
    const menu = find("#pl-menu-settings");
    assert.equal(find(".pl-bar").contains(find("#pl-subs-btn")), false);
    assert.equal(padPress(ui, "info"), true);
    assert.equal(document.activeElement.dataset.action, "player-info");
    padPress(ui, "moveDown");
    assert.equal(document.activeElement, find("[data-player-edit]"));
    padPress(ui, "select");
    const editor = find("[data-player-editor]");
    assert.equal(ui.controller.gamepadTarget(), editor);
    assert.equal(arrange(editor, "show", "speed"), null);
    assert.equal(arrange(editor, "show", "audio"), null);
    assert.equal(arrange(editor, "show", "sources"), null);
    assert.equal(arrange(editor, "show", "pip"), null);
    assert.equal(arrange(editor, "show", "frame"), null);
    assert.equal(arrange(editor, "show", "cast"), null);
    assert.equal(padPress(ui, "playPause"), false);
    arrange(editor, "show", "subtitles").focus();
    padPress(ui, "select");
    assert.equal(find(".pl-bar").contains(find("#pl-subs-btn")), true);
    assert.equal(ui.controller.dismissSurface(), true);
    assert.equal(ui.controller.gamepadTarget(), menu);
    assert.equal(ui.controller.dismissSurface(), true);
    assert.equal(ui.video.paused, false);
    assert.equal(ui.video.currentTime, 600);
  } finally { ui.dispose(); store.delete(actionKey); }
});

test("remote OK still opens info and leads to More, keyboard edits respect held OK and stale sessions", () => {
  store.delete(actionKey);
  document.documentElement.classList.add("tv");
  let current = true;
  const ui = mount({ context: { canSeek: () => current } });
  try {
    const key = (name, init) => document.activeElement.dispatchEvent(keydown(name, init));
    key("Enter");
    const info = ui.host.querySelector(".pl-info");
    assert.ok(info?.contains(document.activeElement));
    key("ArrowRight");
    assert.equal(document.activeElement.textContent, "More");
    key("Select");
    const menu = ui.host.querySelector("#pl-menu-settings");
    assert.ok(menu.contains(document.activeElement));
    key("ArrowDown");
    key("Select");
    const editor = ui.host.querySelector("[data-player-editor]");
    assert.ok(editor.contains(document.activeElement));
    key("ArrowDown");
    assert.equal(document.activeElement.dataset.control, "subtitles");
    key("Enter", { repeat: true });
    assert.equal(store.has(actionKey), false);
    key("Enter");
    assert.equal(document.activeElement.dataset.organize, "show");
    assert.ok(menu.contains(ui.host.querySelector("#pl-subs-btn")));
    key("Escape");
    assert.equal(editor.hidden, true);
    assert.equal(document.activeElement, ui.host.querySelector("[data-player-edit]"));
    key("Select");
    const old = arrange(editor, "show", "subtitles");
    const saved = store.get(actionKey);
    current = false;
    old.click();
    assert.equal(store.get(actionKey), saved);
    key("Escape");
    assert.equal(editor.hidden, true);
    assert.equal(menu.hidden, true, "a retired source cannot restore More");
    assert.equal(ui.controller.dismissSurface(), false);
    assert.equal(ui.video.paused, false);
    assert.equal(ui.video.currentTime, 600);
  } finally { ui.dispose(); store.delete(actionKey); document.documentElement.classList.remove("tv"); }
});

test("pinned shortcuts follow media eligibility, recheck the owner and use the original audio and speed actions", () => {
  store.set(actionKey, JSON.stringify({ bar: ["speed", "audio", "aspect", "quality", "speed", "invalid"], more: ["audio"] }));
  let chosen = 0, allowed = true;
  const ui = mount({ context: { canSeek: () => allowed, audioMenu: () => ({
    reason: "", tracks: [{ label: "English", active: true, choose() { chosen++; } }],
  }) } });
  try {
    const quick = name => ui.host.querySelector('[data-quick="' + name + '"]');
    assert.equal(ui.host.querySelectorAll('[data-quick="speed"]').length, 1);
    assert.equal(quick("quality")?.hidden ?? true, true);
    assert.equal(quick("invalid"), null);
    assert.equal(quick("audio").hidden, false);
    quick("audio").click();
    assert.equal(document.activeElement.dataset.action, "player-audio");
    document.activeElement.click();
    assert.equal(chosen, 1);
    ui.controller.dismissSurface();
    quick("speed").click();
    assert.equal(document.activeElement.dataset.action, "player-speed");
    ui.host.querySelector('[data-action="player-speed"][data-value="1.5"]').click();
    assert.equal(ui.video.playbackRate, 1.5);
    ui.controller.dismissSurface();
    ui.video.duration = Infinity;
    ui.video.dispatchEvent(new Event("durationchange"));
    assert.equal(quick("speed")?.hidden ?? true, true);
    allowed = false;
    quick("audio").click();
    assert.equal(ui.host.querySelector("#pl-menu-settings").hidden, true);
    assert.equal(chosen, 1);
  } finally { ui.dispose(); store.delete(actionKey); }
});

test("scrolling the editor leaves media alone and dismissing the menu resumes auto-hide", () => {
  const ui = mount();
  try {
    const more = ui.host.querySelector("[data-player-more]");
    more.click();
    ui.host.querySelector("[data-player-edit]").click();
    const editor = ui.host.querySelector("[data-player-editor]");
    for (const shiftKey of [true, false]) {
      const wheel = ui.wheel({ target: editor, shiftKey, deltaY: 160 });
      assert.equal(wheel.defaultPrevented, false);
    }
    assert.equal(ui.video.currentTime, 600);
    assert.equal(ui.video.volume, 0.5);
    assert.equal(pending(3000).length, 0, "editing holds the controls on screen");
    arrange(editor, "done").click();
    more.click();
    fire(3000);
    assert.equal(ui.hidden(), true);
  } finally { ui.dispose(); }
});

test("TV Down reaches transport then titles without changing volume or skipping a layer on hold", () => {
  document.documentElement.classList.add("tv");
  dom.FakeElement.prototype.append = function (...nodes) {
    for (const node of nodes) this.appendChild(node);
  };
  const ui = mount({ context: { browse: {
    item: { type: "series", id: "tt0000001", name: "Series" }, current: () => true,
    metadataKey: () => "", episodes: () => [], related: async () => [], sources: () => [],
  } } });
  const down = init => {
    const event = keydown("ArrowDown", init);
    document.activeElement.dispatchEvent(event);
    return event.defaultPrevented;
  };
  try {
    const active = () => document.activeElement.id;
    ui.stage.focus();
    assert.ok(down(), "the first Down belongs to the transport, never the volume shortcut");
    assert.equal(active(), "pl-play");
    assert.equal(ui.host.querySelector(".pb-titles"), null);
    assert.ok(down({ repeat: true }));
    assert.equal(ui.host.querySelector(".pb-titles"), null);
    assert.ok(down());
    assert.ok(ui.host.querySelector(".pb-titles"));
    assert.equal(ui.controller.dismissSurface(), true);
    assert.equal(active(), "pl-browse");
    fire(3000);
    assert.ok(ui.hidden());
    assert.ok(down());
    assert.equal(ui.hidden(), false);
    assert.equal(ui.host.querySelector(".pb-titles"), null, "first wake never opens a drawer");
    assert.equal(active(), "pl-play");
    ui.stage.focus();
    document.documentElement.classList.remove("tv");
    assert.equal(down(), false, "the desktop volume shortcut is still available");
    assert.equal(ui.video.volume, 0.5);
    assert.equal(ui.video.currentTime, 600);
  } finally {
    ui.dispose(); document.documentElement.classList.remove("tv");
    delete dom.FakeElement.prototype.append;
  }
});

test("TV can reach a pinned action on the visible bar, Sources returns to More and Down still opens titles", () => {
  store.set(actionKey, JSON.stringify({ bar: ["sleep"], more: ["sources", "subtitles", "frame", "cast", "pip"] }));
  document.documentElement.classList.add("tv");
  dom.FakeElement.prototype.append = function (...nodes) {
    for (const node of nodes) this.appendChild(node);
  };
  const ui = mount({ context: { browse: {
    item: { type: "series", id: "tt0000001", name: "Series" }, current: () => true,
    metadataKey: () => "", episodes: () => [], related: async () => [], sources: () => [],
  } } });
  try {
    const key = name => document.activeElement.dispatchEvent(keydown(name));
    const more = ui.host.querySelector("[data-player-more]");
    const sources = ui.host.querySelector("#pl-sources");
    more.click();
    assert.ok(ui.host.querySelector("#pl-menu-settings").contains(sources));
    sources.click();
    assert.ok(ui.host.querySelector(".pb-sources"));
    assert.equal(ui.controller.dismissSurface(), true);
    assert.equal(ui.host.querySelector("#pl-menu-settings").hidden, false);
    assert.equal(document.activeElement, sources);
    key("Escape");
    assert.equal(document.activeElement, more);
    key("ArrowLeft");
    assert.equal(document.activeElement.dataset.quick, "sleep");
    key("Select");
    assert.equal(document.activeElement.dataset.action, "player-sleep");
    key("Escape");
    assert.equal(document.activeElement.dataset.quick, "sleep");
    key("ArrowDown");
    assert.ok(ui.host.querySelector(".pb-titles"));
    assert.equal(ui.controller.dismissSurface(), true);
    assert.equal(document.activeElement, ui.host.querySelector("#pl-browse"));
    assert.equal(ui.video.volume, 0.5);
    assert.equal(ui.video.currentTime, 600);
  } finally {
    ui.dispose(); store.delete(actionKey); document.documentElement.classList.remove("tv");
    delete dom.FakeElement.prototype.append;
  }
});

test("Back retraces TV Info, More and moved Subtitles, one layer per press", () => {
  store.set(actionKey, JSON.stringify({ bar: [], more: ["subtitles"] }));
  document.documentElement.classList.add("tv");
  const ui = mount();
  const find = selector => ui.host.querySelector(selector);
  const key = (name, init) => document.activeElement.dispatchEvent(keydown(name, init));
  try {
    key("Select");
    key("ArrowRight");
    key("Enter");
    const settings = find("#pl-menu-settings");
    const subtitles = find("#pl-subs-btn");
    subtitles.click();
    key("Escape");
    assert.equal(settings.hidden, false);
    assert.equal(document.activeElement, subtitles);
    key("Escape", { repeat: true });
    assert.equal(settings.hidden, false);
    const info = find('[data-action="player-info"]');
    info.click();
    assert.ok(find(".pl-info"));
    assert.equal(ui.controller.dismissSurface(), true);
    assert.equal(settings.hidden, false);
    assert.equal(document.activeElement, info);
    key("Escape");
    assert.ok(find(".pl-info")?.contains(document.activeElement));
    assert.equal(document.activeElement.textContent, "More");
    key("Escape");
    assert.equal(document.activeElement, ui.stage);
    assert.equal(ui.controller.dismissSurface(), false);
    assert.equal(ui.video.currentTime, 600);
  } finally { ui.dispose(); store.delete(actionKey); document.documentElement.classList.remove("tv"); }
});

test("on-screen Back consumes a nested panel click, while explicit Close ends the menu path", () => {
  const ui = mount();
  const find = selector => ui.host.querySelector(selector);
  const settings = find("#pl-menu-settings");
  const info = find('[data-action="player-info"]');
  let exits = 0;
  ui.host.addEventListener("click", event => { if (event.target === find(".pl-back")) exits++; });
  try {
    find("#pl-settings-btn").click();
    info.click();
    ui.pointer("pointerdown", { target: find(".pl-back") });
    ui.pointer("click", { target: find(".pl-back"), detail: 1 });
    assert.equal(exits, 0);
    assert.equal(settings.hidden, false);
    assert.equal(document.activeElement, info);
    info.click();
    find(".pl-back").focus();
    const enter = keydown("Enter");
    document.activeElement.dispatchEvent(enter);
    assert.equal(enter.defaultPrevented, true);
    assert.equal(settings.hidden, false);
    assert.equal(document.activeElement, info);
    info.click();
    find(".pl-info button").click();
    assert.equal(settings.hidden, true);
    assert.equal(ui.controller.dismissSurface(), false);
    find(".pl-back").click();
    assert.equal(exits, 1);
  } finally { ui.dispose(); }
});

test("browser Back keys pop a moved Subtitles panel once without leaving playback", () => {
  store.set(actionKey, JSON.stringify({ bar: [], more: ["subtitles"] }));
  const ui = mount();
  const find = selector => ui.host.querySelector(selector);
  try {
    for (const key of ["GoBack", "BrowserBack", "XF86Back", "Backspace"]) {
      find("#pl-settings-btn").click();
      find("#pl-subs-btn").click();
      const back = keydown(key);
      document.activeElement.dispatchEvent(back);
      assert.equal(back.defaultPrevented, true, key);
      assert.equal(document.activeElement, find("#pl-subs-btn"));
      document.activeElement.dispatchEvent(keydown(key, { repeat: true }));
      assert.equal(find("#pl-menu-settings").hidden, false);
      document.activeElement.dispatchEvent(keydown(key));
      assert.equal(find("#pl-menu-settings").hidden, true);
      assert.equal(ui.controller.dismissSurface(), false);
    }
  } finally { ui.dispose(); store.delete(actionKey); }
});

test("a direct shortcut never invents More and Back cannot restore a retired menu", () => {
  store.set(actionKey, JSON.stringify({ bar: ["info"], more: ["subtitles"] }));
  let current = true;
  const ui = mount({ context: { canSeek: () => current } });
  const find = selector => ui.host.querySelector(selector);
  try {
    const quick = find('[data-quick="info"]');
    quick.click();
    assert.ok(ui.controller.dismissSurface());
    assert.equal(find("#pl-menu-settings").hidden, true);
    assert.equal(document.activeElement, quick);
    padPress(ui, "tracks");
    assert.ok(ui.controller.dismissSurface());
    assert.equal(find("#pl-menu-settings").hidden, true, "direct Tracks while the button lives in More");
    find("#pl-settings-btn").click();
    find('[data-action="player-info"]').click();
    current = false;
    assert.ok(ui.controller.dismissSurface());
    current = true;
    assert.equal(find("#pl-menu-settings").hidden, true);
    assert.equal(ui.controller.dismissSurface(), false);
    find("#pl-settings-btn").click();
    find("#pl-subs-btn").click();
    window.dispatchEvent(new Event("vortx:profile-changed"));
    ui.controller.dismissSurface();
    assert.equal(find("#pl-menu-settings").hidden, true);
  } finally { ui.dispose(); store.delete(actionKey); }
});

test("a switched or kids viewer keeps playback and More but cannot change the device layout", () => {
  const roster = "vortx.web.profiles.v1";
  const saved = store.get(roster);
  store.delete(actionKey);
  const ui = mount();
  try {
    ui.host.querySelector("#pl-settings-btn").click();
    ui.host.querySelector("[data-player-edit]").click();
    const button = arrange(ui.host, "hide", "subtitles");
    store.set(roster, JSON.stringify([{ id: "viewer", name: "Viewer", look: {}, kids: true }]));
    button.click();
    assert.equal(store.has(actionKey), false);
    arrange(ui.host, "done").click();
    assert.equal(ui.host.querySelector("#pl-menu-settings").hidden, true, "Done retires the old editor");
    ui.dispose();
    const child = mount();
    try {
      child.host.querySelector("#pl-settings-btn").click();
      const edit = child.host.querySelector("[data-player-edit]");
      assert.ok(edit.disabled);
      edit.click();
      assert.ok(child.host.querySelector("[data-player-editor]").hidden);
      assert.equal(child.controller.dismissSurface(), true);
      child.host.querySelector("#pl-subs-btn").click();
      assert.equal(child.host.querySelector("#pl-menu-subs").hidden, false);
    } finally { child.dispose(); }
  } finally {
    if (ui.host.isConnected) ui.dispose();
    store.set(roster, saved); store.delete(actionKey);
  }
});

test("the Speed shortcut focuses the current rate even when Remember is checked", () => {
  store.set(actionKey, JSON.stringify({ bar: ["speed"], more: [] }));
  const ui = mount();
  try {
    const speed = ui.host.querySelector('[data-quick="speed"]');
    const options = ui.host.querySelector("#pl-menu-settings");
    speed.click();
    options.querySelector('[data-action="player-speed"][data-value="remember"]').click();
    assert.equal(options.querySelector('[data-value="remember"]').getAttribute("aria-checked"), "true");
    ui.controller.dismissSurface();
    speed.click();
    assert.equal(document.activeElement.dataset.value, "1");
    assert.equal(document.activeElement.getAttribute("role"), "menuitemradio");
    options.querySelector('[data-action="player-speed"][data-value="reset"]').click();
  } finally { ui.dispose(); store.delete(actionKey); }
});

test("the episode drawer keeps the search field, controller and touch drags inside the current play", t => {
  const { FakeElement } = dom;
  FakeElement.prototype.append = function (...children) { for (const child of children) this.appendChild(child); };
  FakeElement.prototype.replaceChildren = function (...children) { this.textContent = ""; this.append(...children); };
  const focus = FakeElement.prototype.focus;
  t.mock.method(FakeElement.prototype, "focus", function () {
    const prior = document.activeElement;
    if (prior === this) return;
    prior?.onblur?.();
    focus.call(this);
    this.onfocus?.({ relatedTarget: prior });
  });
  const videos = Array.from({ length: 305 }, (_, i) => ({
    id: "opaque-" + i, season: 1, episode: i + 1, title: i === 142 ? "Le marché" : "Snow",
    overview: i === 142 ? "A city awakes" : "Hiver",
  }));
  let reads = 0;
  const played = [], ui = mount({ context: { browse: {
    item: { type: "series", name: "Show", id: "tt1111111" }, episode: videos[99],
    episodes: () => videos, current: () => true, metadataKey: () => "", related: async () => [],
    watched: () => { reads++; return new Set(["opaque-142"]); }, play: video => played.push(video),
  } } });
  const query = selector => ui.host.querySelector(selector);
  try {
    query("#pl-browse").click();
    const field = query(".episode-query");
    assert.ok(field);
    const range = query("[data-episode-page]");
    assert.ok(range);
    assert.equal(ui.wheel({ target: field, deltaY: 120 }).defaultPrevented, false);
    assert.equal(ui.wheel({ target: range, deltaY: 120, shiftKey: true }).defaultPrevented, false);
    assert.equal(ui.video.currentTime, 600);
    assert.equal(ui.video.volume, .5);
    assert.match(document.activeElement.textContent, /S1 E101/);
    padPress(ui, "moveLeft");
    assert.match(document.activeElement.textContent, /S1 E100/);
    padPress(ui, "moveRight");
    assert.match(document.activeElement.textContent, /S1 E101/);
    padPress(ui, "moveUp");
    padPress(ui, "moveUp");
    assert.equal(document.activeElement, field);
    assert.equal(ui.controller.gamepadTarget(), query(".pb-overlay"));
    field.value = "marche";
    field.dispatchEvent(new FakeEvent("input", { bubbles: true }));
    assert.equal(reads, 1);
    assert.equal(ui.host.querySelectorAll(".pb-episode").length, 1);
    const result = query(".pb-episode");
    assert.match(result.textContent, /S1 E143/);
    assert.match(result.textContent, /A city awakes/);
    field.dispatchEvent(keydown("Enter", { isComposing: true }));
    assert.equal(document.activeElement, field);
    field.dispatchEvent(keydown("ArrowLeft"));
    assert.equal(document.activeElement, field);
    padPress(ui, "moveDown");
    assert.equal(document.activeElement, result);
    const touch = { target: result, pointerType: "touch" };
    ui.pointer("pointerdown", touch);
    ui.pointer("pointermove", { ...touch, clientX: 150 });
    ui.pointer("pointerup", { ...touch, clientX: 150 });
    const drag = new FakeEvent("click", { bubbles: true, detail: 1 });
    if (result.dispatchEvent(drag)) result.onclick(drag);
    assert.deepEqual(played, []);
    assert.equal(ui.video.currentTime, 600);
    assert.equal(ui.video.paused, false);
    assert.equal(ui.controller.dismissSurface(), true);
    result.onclick();
    assert.deepEqual(played, []);
    assert.equal(document.activeElement, query("#pl-browse"));
    for (const key of ["Enter", "Select", " "]) {
      const held = keydown(key, { repeat: true });
      document.activeElement.dispatchEvent(held);
      assert.equal(held.defaultPrevented, true, "holding OK cannot reopen the drawer");
    }
    query("#pl-browse").click();
    assert.equal(query(".episode-query").value, "");
    window.dispatchEvent(new Event("vortx:profile-changed"));
    assert.equal(query(".pb-overlay"), null);
    assert.equal(played.length, 0);
  } finally {
    ui.dispose();
    delete FakeElement.prototype.append;
    delete FakeElement.prototype.replaceChildren;
  }
});

test("device choices affect the real bar and local capture without changing the seek target", async () => {
  const { viewerLocal } = await import("./viewerLocal.ts");
  const key = viewerLocal("playback-choices").key;
  store.set(key, JSON.stringify({ revision: 1, applied: ["linger", "contrast", "frames"] }));
  try {
    withScrubFrames(({ ui, sample, scrub, draws, atlases, writes }) => {
      assert.ok(ui.stage.classList.contains("pl-solid-controls"));
      assert.equal(pending(3000).length, 0);
      fire(6000);
      assert.ok(ui.hidden());
      sample(600);
      scrub("pointerdown", 605);
      scrub("pointerup", 605);
      assert.deepEqual(writes, [605]);
      assert.deepEqual(draws, []);
      assert.deepEqual(atlases, []);
    });
    store.set(key, '{"revision":2,"applied":["linger","unsafe"]}');
    const ui = mount();
    try {
      assert.ok(!ui.stage.classList.contains("pl-solid-controls"));
      fire(3000);
      assert.ok(ui.hidden());
    } finally { ui.dispose(); }
  } finally { store.delete(key); }
});

test("night sound clamps before playback, honours local boundaries and restores a manual choice on a new title", async t => {
  const viewer = (await import("./viewerLocal.ts")).viewerLocal("night-sound");
  assert.ok(viewer);
  const prefs = JSON.stringify({ enabled: true, start: 1320, end: 420, ceiling: 75, codecs: 0 });
  store.set(viewer.key, prefs);
  t.after(() => store.delete(viewer.key));
  const ui = mount({ media: { volume: .9 } });
  t.after(() => ui.dispose());
  const find = selector => ui.host.querySelector(selector);
  const choice = value => find('[data-action="player-night"][data-value="' + value + '"]');
  assert.equal(ui.video.volume, .75, "normal cap applies before play");
  assert.equal(find("#pl-vol").max, "0.75");
  ui.host.querySelector("#pl-settings-btn").click();
  assert.equal(choice("auto")?.getAttribute("aria-checked"), "true");
  now += 60 * 60_000;
  fire(60_000);
  assert.equal(ui.video.volume, .5, "inclusive start");
  ui.video.dispatchEvent(new Event("volumechange"));
  assert.equal(JSON.parse(store.get("vortx.web.player.volume.v2")).volume, .9, "the automatic cap is never a saved preference");
  choice("off").focus();
  choice("off").click();
  assert.equal(document.activeElement, choice("off"));
  assert.equal(ui.video.volume, .75);
  now += 2 * 60 * 60_000;
  window.dispatchEvent(new Event("pageshow"));
  assert.equal(ui.video.volume, .75, "manual choice survives sleep and midnight");
  choice("auto").click();
  assert.equal(ui.video.volume, .5);
  now += 7 * 60 * 60_000;
  document.dispatchEvent(new FakeEvent("visibilitychange"));
  assert.equal(ui.video.volume, .75, "exclusive end checked on wake");
  choice("on").click();
  assert.equal(ui.video.volume, .5);
  assert.equal(store.get(viewer.key), prefs);
  ui.dispose();
  const next = mount({ media: { volume: .9 } });
  assert.equal(next.video.volume, .75, "manual choice belongs only to the old player");
  next.dispose();
});

test("the ceiling covers private slider, wheel, keys, touch, mute and resumed local output without persisting", async t => {
  updateSettings({ verticalSwipes: true });
  const viewer = (await import("./viewerLocal.ts")).viewerLocal("night-sound");
  const { changeVolume } = await import("./playerVolume.ts");
  const prefs = JSON.stringify({ enabled: false, start: 0, end: 0, ceiling: 35, codecs: 0 });
  store.set(viewer.key, prefs);
  const remote = Object.assign(new EventTarget(), { state: "disconnected" });
  const ui = mount({ media: { remote, volume: .2 }, context: { privatePlayback: true } });
  t.after(() => { ui.dispose(); store.delete(viewer.key); updateSettings({ verticalSwipes: false }); });
  const slider = ui.host.querySelector("#pl-vol");
  assert.equal(ui.video.volume, .2, "never raise a quieter selection");
  slider.value = "1";
  slider.dispatchEvent(new FakeEvent("input"));
  assert.equal(ui.video.volume, .35);
  changeVolume(ui.video, .1);
  ui.wheel({ deltaY: -100, shiftKey: true });
  assert.equal(ui.video.volume, .35);
  const target = ui.host.querySelector("#pl-touch-volume");
  ui.stage.getBoundingClientRect = () => ({ height: 100, width: 200 });
  target.setPointerCapture = () => {};
  ui.pointer("pointerdown", { target, pointerType: "touch", clientY: 90 });
  ui.pointer("pointermove", { target, pointerType: "touch", clientY: 5 });
  ui.pointer("pointerup", { target, pointerType: "touch", clientY: 5 });
  assert.equal(ui.video.volume, .35);
  ui.video.volume = 0;
  ui.video.muted = true;
  ui.controller.setAutoMuted(true);
  ui.host.querySelector("#pl-unmute").click();
  assert.equal(ui.video.volume, .35);
  remote.state = "connected";
  remote.dispatchEvent(new Event("connect"));
  ui.video.volume = .9;
  ui.video.dispatchEvent(new Event("volumechange"));
  changeVolume(ui.video, -.1);
  assert.equal(ui.video.volume, .9, "leave receiver volume alone");
  remote.state = "disconnected";
  remote.dispatchEvent(new Event("disconnect"));
  assert.equal(ui.video.volume, .35, "reapply on return before another gesture");
  ui.video.volume = .95;
  ui.video.dispatchEvent(new Event("volumechange"));
  assert.equal(ui.video.volume, .35, "native browser adjustment is reconciled");
  assert.equal(store.get(viewer.key), prefs);
  assert.equal(store.has("vortx.web.player.volume.v2"), false);
});

test("night sound on a fixed-volume browser explains the limitation and keeps mute intact", async t => {
  const viewer = (await import("./viewerLocal.ts")).viewerLocal("night-sound");
  const ui = mount({ media: { muted: true, volume: .8 } });
  t.after(() => { ui.dispose(); store.delete(viewer.key); });
  Object.defineProperty(ui.video, "volume", { get: () => .8, set() { throw Error("fixed"); } });
  ui.host.querySelector("#pl-settings-btn").click();
  ui.host.querySelector('[data-action="player-night"][data-value="on"]').click();
  assert.match(ui.host.querySelector("#pl-menu-settings").textContent, /device volume/i);
  assert.equal(ui.video.muted, true);
  assert.equal(ui.video.volume, .8);
  assert.equal(ui.host.querySelector('[data-action="player-night"]'), null);
});

test("a fixed browser never offers night controls even when the normal limit equals its read-only volume", t => {
  const create = document.createElement;
  t.after(() => { document.createElement = create; });
  document.createElement = function (tag) {
    const node = create.call(this, tag);
    if (tag === "audio") Object.defineProperty(node, "volume", { get: () => 1, set() {} });
    return node;
  };
  const ui = mount({ media: { muted: true, volume: 1 } });
  t.after(() => ui.dispose());
  ui.host.querySelector("#pl-settings-btn").click();
  window.dispatchEvent(new Event("pageshow"));
  assert.equal(ui.host.querySelector('[data-action="player-night"]'), null);
  assert.equal(ui.host.querySelector("#pl-vol").disabled, true);
  assert.equal(ui.video.muted, true);
});

test("a deferred browser volume event cannot discard a quieter choice on a schedule change", async t => {
  const viewer = (await import("./viewerLocal.ts")).viewerLocal("night-sound");
  const prefs = JSON.stringify({ enabled: true, start: 1320, end: 420, ceiling: 80, codecs: 0 });
  store.set(viewer.key, prefs);
  const ui = mount({ media: { volume: .9 } });
  t.after(() => { ui.dispose(); store.delete(viewer.key); });
  ui.video.volume = .15;
  now += 60 * 60_000;
  fire(60_000);
  assert.equal(ui.video.volume, .15);
  ui.video.dispatchEvent(new Event("volumechange"));
  assert.equal(JSON.parse(store.get("vortx.web.player.volume.v2")).volume, .15);
});

test("Live meters isolate the contiguous buffer, short frame history, route and callback lifecycle", () => {
  const original = performance;
  let wall = 10000, seq = 0, drops = 2, total = 180;
  globalThis.performance = { now: () => wall };
  const callbacks = new Map();
  const ui = mount({ media: {
    readyState: 4, videoWidth: 640, videoHeight: 360, sinkId: "",
    buffered: { length: 2, start: i => [580, 700][i], end: i => [606.25, 900][i] },
    getVideoPlaybackQuality: () => ({ totalVideoFrames: total, droppedVideoFrames: drops }),
    requestVideoFrameCallback(fn) { callbacks.set(++seq, fn); return seq; },
    cancelVideoFrameCallback(id) { callbacks.delete(id); },
  } });
  function frame(n, at) {
    assert.equal(callbacks.size, 1);
    const fn = callbacks.get(seq);
    callbacks.delete(seq);
    fn(at + 5, { presentedFrames: n, presentationTime: at });
  }
  try {
    assert.equal(callbacks.size, 0);
    ui.stage.dispatchEvent(keydown("Info"));
    const panel = ui.host.querySelector(".pl-info");
    const button = document.activeElement;
    assert.match(panel.textContent, /Buffered range580 to 606\.3 s/);
    assert.doesNotMatch(panel.textContent, /700|900|p95|NaN/);
    for (let i = 0; i <= 20; i++) frame(i + 1, wall + i * 40);
    frame(23, wall + 995); // skipped callback is not a frame-time observation
    wall += 1000; ui.video.currentTime++; total += 23; drops++;
    tick();
    assert.match(panel.textContent, /Frame interval.*p50.*p95.*40.0 .*40.0 ms/);
    assert.match(panel.textContent, /Buffer low.*high5.3 .*6.3 s/);
    assert.match(panel.textContent, /Output drops1(?!\d)/);
    assert.ok(panel.querySelector(".pl-history")?.children.length >= 2);
    assert.equal(panel.querySelector(".pl-history").getAttribute("aria-hidden"), "true");
    assert.equal(document.activeElement, button);
    ui.video.sinkId = "private-speaker";
    tick();
    assert.doesNotMatch(panel.textContent, /p95|Buffer low|private-speaker|Output drops/);
    const prior = callbacks.get(seq);
    ui.video.dispatchEvent(new Event("seeking"));
    prior(wall, { presentedFrames: 1, presentationTime: wall });
    assert.equal(callbacks.size, 1, "a cancelled frame cannot schedule a second callback");
    for (let i = 0; i <= 20; i++) frame(i + 1, wall + i * 30);
    wall += 1000; ui.video.currentTime++; tick();
    assert.match(panel.textContent, /30.0 .*30.0 ms/);
    wall += 31000; ui.video.currentTime += 31; tick();
    assert.doesNotMatch(panel.textContent, /p95|Buffer low|Output drops/);
    ui.video.dispatchEvent(new Event("emptied"));
    const late = callbacks.get(seq);
    document.hidden = true;
    document.dispatchEvent(new FakeEvent("visibilitychange"));
    assert.equal(callbacks.size, 0);
    late(wall, { presentedFrames: 2, presentationTime: wall });
    assert.equal(callbacks.size, 0);
  } finally { document.hidden = false; globalThis.performance = original; ui.dispose(); }
});

test("HLS meters count completed active media bytes only, never playlist bitrate, local replay or a retired loader", () => {
  const original = performance;
  let wall = 10000;
  globalThis.performance = { now: () => wall };
  const ui = mount({ media: { readyState: 4, videoWidth: 1280, videoHeight: 720 } });
  const listeners = new Map();
  class Hls {
    static Events = { FRAG_LOADED: "load", MANIFEST_LOADING: "manifest", MEDIA_DETACHING: "detach" };
    media = ui.video;
    levels = [{ bitrate: 90000000 }];
    on(name, fn) { listeners.set(name, fn); }
    off(name, fn) { if (listeners.get(name) === fn) listeners.delete(name); }
  }
  try {
    ui.controller.setHls(new Hls());
    assert.equal(listeners.has("load"), false);
    ui.stage.dispatchEvent(keydown("Info"));
    const panel = ui.host.querySelector(".pl-info");
    const load = listeners.get("load");
    assert.equal(typeof load, "function");
    const stats = { loaded: 1250000, loading: { start: wall + 100, end: wall + 600 } };
    const event = { frag: { type: "main", stats }, networkDetails: { responseURL: "private" } };
    wall += 1000;
    for (const invalid of [
      { ...event, networkDetails: null },
      { ...event, frag: {type:"subtitle", stats} },
      { ...event, frag: {type:"main", stats:{...stats, aborted:true}} },
      { ...event, frag: {type:"main", stats:{...stats, loaded:Infinity}} },
      { ...event, frag: {type:"main", stats:{...stats, loading:{start:1, end:2}}} },
    ]) load("load", invalid);
    tick();
    assert.doesNotMatch(panel.textContent, /Mb\/s|private|NaN/);
    load("load", event);
    load("load", event);
    wall += 1000;
    load("load", {...event, part: {stats:{loaded:250000, loading:{start:11300, end:11800}}}});
    tick();
    assert.match(panel.textContent, /Last HLS load4.00 Mb\/s/);
    assert.match(panel.textContent, /HLS received1.50 MB/);
    assert.doesNotMatch(panel.textContent, /private|90.00 Mb/);
    ui.video.dispatchEvent(new Event("playing"));
    tick();
    assert.match(panel.textContent, /HLS received1.50 MB/, "resuming the same source retains current transfer history");
    listeners.get("detach")();
    tick();
    assert.doesNotMatch(panel.textContent, /Mb\/s|HLS received/);
    wall += 1000;
    load("load", {...event, part: {stats:{ loaded: 500000, loading:{start:12200,end:12800} }}});
    tick();
    assert.match(panel.textContent, /HLS received0.50 MB/);
    listeners.get("manifest")();
    tick();
    assert.doesNotMatch(panel.textContent, /Mb\/s|HLS received/);
    ui.controller.setHls(null);
    assert.equal(listeners.size, 0);
    load("load", event);
    tick();
    assert.doesNotMatch(panel.textContent, /HLS|Mb\/s/);
    ui.controller.setHls(new Hls());
    tick();
    assert.equal(listeners.has("load"), true);
    ui.controller.dismissSurface();
    assert.equal(listeners.size, 0);
  } finally { globalThis.performance = original; ui.dispose(); }
});

test("direct playback labels decoded byte deltas separately and shows an empty buffer while stalled", () => {
  const original = performance;
  let wall = 10000;
  globalThis.performance = {now:()=>wall};
  const ui = mount({media:{
    readyState:4, webkitVideoDecodedByteCount:20000000, webkitAudioDecodedByteCount:4000000,
    buffered:{length:1,start:()=>500,end:()=>610},
  }});
  try {
    ui.stage.dispatchEvent(keydown("Info"));
    const panel = ui.host.querySelector(".pl-info");
    wall += 1000; ui.video.currentTime++;
    ui.video.webkitVideoDecodedByteCount += 1250000;
    ui.video.webkitAudioDecodedByteCount += 250000;
    tick();
    assert.match(panel.textContent,/Video decoded1.25 MB/);
    assert.match(panel.textContent,/Audio decoded0.25 MB/);
    assert.doesNotMatch(panel.textContent,/HLS received|Player input/);
    ui.video.buffered = {length:1,start:()=>700,end:()=>800};
    ui.video.readyState = 1;
    wall += 1000; tick();
    assert.match(panel.textContent,/Buffered ahead0 s/);
    assert.doesNotMatch(panel.textContent,/Buffered range|700|800/);
    ui.video.dispatchEvent(new Event("seeking"));
    ui.video.readyState = 4;
    wall += 1000; tick();
    assert.doesNotMatch(panel.textContent,/Video decoded|Audio decoded/);
  } finally { globalThis.performance = original; ui.dispose(); }
});

test("preview density controls the bounded atlas, delay follows the latest pointer, and Off keeps the time", async () => {
  const { viewerLocal } = await import("./viewerLocal.ts");
  const key = viewerLocal("playback-choices").key;
  const tune = (density, delay) => store.set(key, JSON.stringify({ revision: 1, applied: [], previews: { density, delay } }));
  try {
    for (const [density, limit] of [["off", 0], ["light", 32], ["standard", 64], ["dense", 128]]) {
      tune(density, 500);
      withScrubFrames(({ ui, sample, scrub, draws, atlases, frame, writes }) => {
        for (let t = 0; t < 3000; t += 2) sample(t);
        assert.equal(draws.length, limit, density);
        assert.ok(atlases.every(a => a.width * a.height <= 1024 ** 2));
        scrub("pointermove", 5);
        assert.equal(frame.hidden, true);
        assert.match(ui.host.querySelector("#pl-tip-label").textContent, /0:05/);
        if (!limit) {
          assert.equal(pending(500).length, 0);
          return;
        }
        const first = pending(500)[0][1];
        scrub("pointermove", 13);
        first.fn();
        assert.equal(frame.hidden, true, "a superseded seek timer cannot paint");
        fire(500);
        assert.equal(frame.hidden, false);
        scrub("pointermove", 15);
        assert.equal(frame.hidden, true);
        scrub("pointerleave", 15);
        assert.equal(pending(500).length, 0);
        scrub("pointerdown", 11);
        scrub("pointerup", 11);
        assert.deepEqual(writes, [11]);
        assert.equal(pending(500).length, 0);
      });
    }
    for (const cantShow of ["private", "protected", "credits", "preview"]) {
      tune("standard", 0);
      withScrubFrames(({ sample, scrub, draws, frame }) => {
        sample(600);
        scrub("pointermove", 603);
        assert.equal(frame.hidden, true, cantShow);
        assert.deepEqual(draws, [], cantShow);
      }, { context: { privatePlayback: cantShow === "private",
        canPreviewRange: () => cantShow !== "protected",
        skipSegments: ["credits", "preview"].includes(cantShow) ? [{ kind: cantShow, start: 590, end: 625 }] : [] } });
    }
  } finally { store.delete(key); }
});

test("seeking, permission changes and profile changes cancel delayed previews and erase old pixels", async () => {
  const { viewerLocal } = await import("./viewerLocal.ts");
  const key = viewerLocal("playback-choices").key;
  try {
    for (const cause of ["profile", "mode", "seeking", "withdraw", "scene"]) {
      let protectedScene = false;
      store.set(key, JSON.stringify({ revision: 1, applied: [], previews: { density: "standard", delay: 250 } }));
      withScrubFrames(({ ui, frame, atlases, sample, scrub, revoke }) => {
        sample(600);
        scrub("pointermove", 604);
        const delayed = pending(250)[0][1];
        assert.equal(frame.hidden, true);
        if (cause === "profile") window.dispatchEvent(new Event("vortx:profile-changed"));
        if (cause === "mode") {
          store.set(key, JSON.stringify({ revision: 2, applied: [], previews: { density: "off", delay: 250 } }));
          window.dispatchEvent(Object.assign(new Event("storage"), { key }));
        }
        if (cause === "seeking") ui.video.dispatchEvent(new Event("seeking"));
        if (cause === "withdraw") revoke();
        if (cause === "scene") protectedScene = true;
        delayed.fn();
        assert.equal(frame.hidden, true, cause);
        if (["profile", "withdraw", "mode"].includes(cause)) assert.equal(atlases[0].width, 0);
      }, { context: { canPreviewRange: () => !protectedScene } });
    }
  } finally { store.delete(key); }
});

function withPicture(run, { media = {}, context = {}, supported = true } = {}) {
  const src = "https://media.invalid/film.mp4";
  const oldCss = globalThis.CSS;
  globalThis.CSS = { supports: property => property === "filter" && supported };
  const ui = mount({ media: { src, currentSrc: src, videoWidth: 1920, videoHeight: 1080,
    readyState: 4, isConnected: true, style: { filter: "" }, ...media },
    context: { canAdjustPicture: () => true, ...context } });
  const get = selector => ui.host.querySelector(selector);
  const preset = value => get(`[data-action="player-picture"][data-value="${value}"]`);
  const slider = name => get(`input[data-picture="${name}"]`);
  try {
    get("#pl-settings-btn").click();
    run({ ui, preset, slider, get });
  } finally {
    ui.dispose();
    globalThis.CSS = oldCss;
  }
  return ui.video;
}

test("picture presets and sliders affect only the mounted video and reset without saving", () => {
  const before = [...store.entries()];
  const video = withPicture(({ ui, preset, slider, get }) => {
    assert.equal(preset("original")?.getAttribute("aria-checked"), "true");
    for (const name of ["cinema", "vivid", "night"]) {
      preset(name).focus();
      preset(name).click();
      assert.equal(document.activeElement, preset(name));
      assert.equal(preset(name).getAttribute("aria-checked"), "true");
      assert.match(ui.video.style.filter, /^brightness\(\d+%\) contrast\(\d+%\) saturate\(\d+%\)$/);
      assert.ok(!ui.stage.style.filter);
      assert.ok(!get("#pl-menu-settings").style.filter);
    }
    const brightness = slider("brightness");
    assert.equal(brightness.getAttribute("aria-label"), "Brightness");
    brightness.value = "114";
    brightness.dispatchEvent(new FakeEvent("input", { bubbles: true }));
    assert.match(ui.video.style.filter, /^brightness\(114%\)/);
    assert.equal(brightness.getAttribute("aria-valuetext"), "114%");
    assert.equal(preset("night").getAttribute("aria-checked"), "false");
    assert.equal(get('[data-picture-value="brightness"]').textContent, "114%");
    for (const value of ["-100", "400", "url(unsafe)", "NaN"]) {
      brightness.value = value;
      brightness.dispatchEvent(new FakeEvent("input", { bubbles: true }));
      assert.match(ui.video.style.filter, /^brightness\(114%\)/);
    }
    preset("original").click();
    assert.equal(ui.video.style.filter, "");
    assert.equal(String(slider("brightness").value), "100");
    preset("vivid").click();
  });
  assert.equal(video.style.filter, "", "closing restores the video");
  assert.deepEqual([...store.entries()], before);
});

test("picture slider arrows adjust without seeking and traverse controls on TV and gamepad", () => {
  document.documentElement.classList.add("tv");
  try {
    withPicture(({ ui, slider }) => {
      const brightness = slider("brightness");
      assert.ok(brightness);
      brightness.focus();
      const right = keydown("ArrowRight");
      brightness.dispatchEvent(right);
      assert.ok(right.defaultPrevented);
      assert.equal(String(brightness.value), "101");
      brightness.dispatchEvent(keydown("ArrowDown"));
      assert.equal(document.activeElement, slider("contrast"));
      const pad = action => ui.controller.gamepad({ action, repeat: false, multiplier: 1 });
      assert.ok(pad("moveLeft"));
      assert.equal(String(slider("contrast").value), "99");
      assert.ok(pad("moveDown"));
      assert.equal(document.activeElement, slider("saturation"));
      assert.equal(ui.video.currentTime, 600);
      assert.equal(ui.video.volume, 0.5);
      slider("saturation").dispatchEvent(keydown("Escape"));
      assert.equal(document.activeElement, ui.host.querySelector("#pl-settings-btn"));
    });
  } finally { document.documentElement.classList.remove("tv"); }
});

test("picture adjustments retire on source, viewer, protected video and output changes", () => {
  for (const cause of ["profile", "encrypted", "output", "source", "owner", "retired", "pagehide"]) {
    let allowed = true;
    const remote = Object.assign(new EventTarget(), { state: "disconnected" });
    withPicture(({ ui, preset }) => {
      assert.ok(preset("night"));
      preset("night").click();
      assert.ok(ui.video.style.filter);
      const stale = preset("vivid");
      if (cause === "profile") window.dispatchEvent(new Event("vortx:profile-changed"));
      if (cause === "encrypted") ui.video.dispatchEvent(new Event("encrypted"));
      if (cause === "output") { remote.state = "connected"; remote.dispatchEvent(new Event("connect")); }
      if (cause === "source") { ui.video.src = "another"; ui.video.dispatchEvent(new Event("loadstart")); }
      if (cause === "owner") { allowed = false; ui.video.dispatchEvent(new Event("timeupdate")); }
      if (cause === "retired") ui.controller.retirePicture();
      if (cause === "pagehide") window.dispatchEvent(new Event("pagehide"));
      assert.equal(ui.video.style.filter, "", cause);
      stale.click();
      assert.equal(ui.video.style.filter, "", cause);
    }, { media: { remote }, context: { canAdjustPicture: () => allowed } });
  }
  for (const opts of [{ supported: false }, { media: { mediaKeys: {} } },
      { context: { canAdjustPicture: () => false } }, { context: { sourcePresentation: () => ({ pills: ["HDR10"], facts: [] }) } }]) {
    withPicture(({ preset }) => assert.equal(preset("original"), null), opts);
  }
});

test("nearby capture buckets cannot spend two draws across one split second", () => {
  withScrubFrames(({ sample, draws }) => {
    sample(46.8);
    sample(46.9);
    assert.equal(draws.length, 1);
    sample(57);
    assert.equal(draws.length, 2);
    sample(140.7);
    sample(140.5);
    assert.equal(draws.length, 3, "the same minimum applies after a backward seek");
  });
});

test("a deliberate seek requests unseen thumbnails even with episode spoilers hidden, and respects withdrawal", async () => {
  const { previewEditor, previewTarget } = await import("./hostedPreview.ts");
  const src = "https://media.invalid/film.mp4";
  const target = previewTarget({ id: "tt1234567", type: "movie" }, undefined,
    { url: src, behaviorHints: { videoHash: "0123456789abcdef", videoSize: 42 } });
  const before = globalThis.fetch;
  const calls = [];
  globalThis.fetch = (_url, options) => {
    calls.push(options);
    return new Promise((_resolve, reject) =>
      options.signal.addEventListener("abort", () => reject(Error("cancelled")), { once: true }));
  };
  const turn = () => new Promise(resolve => setImmediate(resolve));
  updateSettings({ spoilerSafe: true });
  assert.ok(previewEditor("viewer").allow("https://tiles.invalid"));
  const played = { length: 1, start: () => 0, end: () => 300 };
  const ui = mount({ media: { src, currentSrc: src, isConnected: true, videoWidth: 1920, videoHeight: 1080, readyState: 4, played },
    context: { momentSource: { url: src, preview: target, identity: ["film"], current: () => true }, canPreviewFrame: () => true } });
  try {
    const seek = ui.host.querySelector("#pl-seek");
    seek.getBoundingClientRect = () => ({ left: 0, width: 3000 });
    ui.pointer("pointermove", { target: seek, clientX: 600 });
    const deadline = performance.now() + 1000;
    while (!calls.length && performance.now() < deadline) await turn();
    assert.equal(calls.length, 1);
    window.dispatchEvent(Object.assign(new Event("storage"), { key: "vortx.web.settings.v1" }));
    assert.ok(calls[0].signal.aborted);
  } finally { ui.dispose(); previewEditor("viewer")?.stop(); globalThis.fetch = before; }
});

test("editing personal scenes erases old pictures and guards the entire preview interval", () => {
  const captions = { active: () => false, available: () => false, automatic: () => false, cancel() {} };
  withScrubFrames(({ ui, sample, scrub, draws, frame, atlases }) => {
    const get = action => ui.host.querySelector('[data-scene="' + action + '"]');
    ui.video.dispatchEvent(new Event("playing"));
    sample(600);
    scrub("pointermove", 604);
    assert.equal(frame.hidden, false);
    ui.host.querySelector("#pl-settings-btn").click();
    get("tools").click();
    get("start").value = "602";
    get("end").value = "606";
    get("warn").click();
    assert.ok(get("remove-0"));
    ui.host.querySelector("#pl-settings-btn").click();
    assert.equal(atlases[0].width, 0);
    assert.equal(frame.hidden, true);
    const before = draws.length;
    sample(604);
    assert.equal(draws.length, before, "no capture inside a warning");
    sample(600);
    scrub("pointermove", 604);
    assert.equal(frame.hidden, true);
    scrub("pointermove", 608);
    assert.equal(frame.hidden, true, "a nearby sample cannot cross the protected interval");
    scrub("pointermove", 601);
    assert.equal(frame.hidden, false);
    ui.host.querySelector("#pl-settings-btn").click();
    get("remove-0").click();
    ui.host.querySelector("#pl-settings-btn").click();
    sample(604);
    scrub("pointermove", 605);
    assert.equal(frame.hidden, false);
  }, { context: { replay: { current: () => true, captions },
    scene: { identity: ["movie", "scene-check"], maySkip: () => true } } });
});

for (const surface of ["TV", "controller"]) {
  test(surface + " keeps the paused cross-origin trailer out of remote navigation", async t => {
    const { trailerOffer } = await import("./trailerPlayback.ts");
    const saved = { create: document.createElement, location: globalThis.location, top: window.top };
    const ui = mount({ paused: true, media: { error: { code: 2 } } });
    const original = globalThis.MutationObserver;
    const observers = new Map();
    globalThis.MutationObserver = class {
      constructor(refresh) { this.refresh = refresh; }
      observe(node) { observers.set(node, this); }
      disconnect() { observers.clear(); }
    };
    t.after(() => { globalThis.MutationObserver = original; });
    const request = new AbortController();
    t.after(() => {
      request.abort();
      document.createElement = saved.create;
      globalThis.location = saved.location;
      window.top = saved.top;
      document.documentElement.classList.remove(mode);
      ui.dispose();
    });
    window.top = window;
    globalThis.location = { origin: "https://web.vortx.tv" };
    document.createElement = tag => tag === "iframe" ? Object.assign(new dom.FakeElement(tag), { sandbox: {} }) :
      saved.create.call(document, tag);
    const opened = [];
    ui.stage.focus();
    const mode = surface === "TV" ? "tv" : "controller-focus";
    document.documentElement.classList.add(mode);
    trailerOffer(ui.host, ui.video, "abcdefghijk", () => true, request.signal, frame => opened.push(frame))();
    assert.equal(ui.stage.querySelector(".trailer-alternative"), null);
    assert.equal(document.activeElement, ui.stage);
    assert.equal(opened.length, 0);
    document.documentElement.classList.remove(mode);
    observers.get(document.documentElement)?.refresh();
    const choice = ui.stage.querySelector(".trailer-alternative");
    assert.ok(choice?.closest(".pl-corner.trailer-choice"));
    choice.focus();
    if (surface === "controller") {
      // The first press is delivered before controller-focus is set.
      ui.controller.gamepad({ action: "select", repeat: false, multiplier: 1 });
      assert.equal(opened.length, 0);
      choice.focus();
    }
    document.documentElement.classList.add(mode);
    observers.get(document.documentElement)?.refresh();
    assert.equal(document.activeElement, ui.stage);
    assert.equal(choice.isConnected, false);
    choice.click();
    assert.equal(opened.length, 0);
    request.abort();
    assert.equal(observers.size, 0);
  });
}
