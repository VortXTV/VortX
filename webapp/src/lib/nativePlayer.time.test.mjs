import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { registerHooks } from "node:module";
import { fileURLToPath } from "node:url";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

// The desktop shell's native player overlay: the same time label as the in-page player (Total, Time left, Ends
// at, remembered), the optional clock, and a bar that hides after three seconds of playback and comes back on
// any key or pointer movement. The shell bridge and host lookup are stand-ins. Progress storage, settings and
// the time label helpers are the real ones.

const bridge = globalThis.__nativeTime = { progress: null, paused: [], seeks: [] };
const mocks = {
  "./desktop": `const s = globalThis.__nativeTime;
    export const torrentFile = stream => stream;
    export const nativePlaybackOwned = () => true;
    export const captureNativePlayback = () => () => true;
    export const playTorrent = async () => true;
    export const stopTorrent = async () => {};
    export const seekNative = async value => { s.seeks.push(value); return s.pendingSeek; };
    export const setNativePaused = async (value) => { s.paused.push(value); };
    export const nativeStatus = async () => { s.onPoll?.(); return s.terminal ?? { state: s.state ?? "playing" }; };
    export const onNativeProgress = async (callback) => { s.progress = callback; return () => { s.progress = null; }; };`,
  "./dom": `export const el = () => globalThis.__nativeTime.host;
    export const escapeHtml = (value) => String(value).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]);`,
};
registerHooks({
  resolve(specifier, context, next) {
    if (mocks[specifier] && /\/nativePlayer\.ts$/.test(context.parentURL ?? "")) {
      return { url: "data:text/javascript," + encodeURIComponent(mocks[specifier]), shortCircuit: true };
    }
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

store.set("vortx.web.profiles.v1", JSON.stringify([{ id: "owner", name: "Owner" }]));
store.set("vortx.web.activeProfile.v1", "owner");
const { cwPosition, cwResumeId } = await import("./store.ts");
const { playNative, closeNative } = await import("./nativePlayer.ts");
const { getSettings, updateSettings } = await import("./settings.ts");
const label = await import("./playerTimeLabel.ts");
const at = (hour, minute) => label.formatClock(hour, minute, label.clockStyleFor());

/** Timers run only when a test says so; the real ones come back afterwards. */
async function withTimers(run) {
  const real = { setTimeout, clearTimeout, setInterval, clearInterval };
  const timers = new Map();
  let nextId = 1;
  const add = (fn, ms, repeat) => { const id = nextId++; timers.set(id, { fn, ms, repeat }); return id; };
  Object.assign(globalThis, {
    setTimeout: (fn, ms) => add(fn, ms, false),
    setInterval: (fn, ms) => add(fn, ms, true),
    clearTimeout: (id) => timers.delete(id),
    clearInterval: (id) => timers.delete(id),
  });
  const pending = (ms) => [...timers.entries()].filter(([, t]) => t.ms === ms);
  const fire = (ms) => {
    for (const [id, t] of pending(ms)) {
      if (!t.repeat) timers.delete(id);
      t.fn();
    }
  };
  try {
    await run({ pending, fire });
  } finally {
    await closeNative(); // a failed check must not leave a session whose timers outlive the fakes
    Object.assign(globalThis, real);
  }
}

async function open(canControl) {
  now = NOW;
  const host = dom.document.createElement("div");
  host.id = "player";
  dom.document.body.appendChild(host);
  bridge.host = host;
  await playNative({ infoHash: "a".repeat(40) }, "Clock", { canControl, item: { id: "tt1", type: "movie", name: "Clock" } });
  bridge.progress({ positionMs: 600_000, durationMs: 3_000_000 });
  const chrome = () => host.querySelectorAll(".player-close, .player-title, .native-transport");
  return {
    host,
    /** A press on an overlay control, through the overlay's own click handler (it listens with host.onclick). */
    press(node) { host.onclick({ target: node }); },
    pause() { this.press(host.querySelector('[data-native-action="pause"]')); },
    label: () => host.querySelector('[data-native-action="time-label"]'),
    position: () => host.querySelector("[data-native-position]"),
    clock: () => host.querySelector("[data-native-clock]"),
    hidden: () => chrome().every((node) => node.style.opacity === "0" && node.style.pointerEvents === "none"),
    shown: () => chrome().every((node) => node.style.opacity !== "0" && node.style.pointerEvents !== "none"),
    status: () => host.querySelector("[data-native-status]"),
    async close() { await closeNative(); host.remove(); },
  };
}

const reset = () => updateSettings({ timeLabelMode: "total", showClock: false });
/** Let the shell bridge's promises settle (setImmediate is not one of the faked timers). */
const flush = () => new Promise((resolve) => setImmediate(resolve));

test("the overlay's time label cycles Total, Time left and Ends at and remembers the choice", async () => {
  reset();
  await withTimers(async () => {
    const ui = await open();
    assert.equal(ui.position().textContent, "10:00");
    const button = ui.label();
    assert.equal(button.localName, "button");
    assert.equal(button.getAttribute("title"), label.TIME_LABEL_COPY.LABEL_HINT);
    assert.equal(button.textContent, "50:00");
    assert.equal(button.getAttribute("aria-label"), "Total time 50 minutes");
    ui.press(button);
    assert.equal(ui.label().textContent, "-40:00");
    assert.equal(getSettings().timeLabelMode, "remaining");
    ui.press(ui.label());
    assert.equal(ui.label().textContent, `Ends ${at(21, 40)}`);
    assert.equal(ui.label().getAttribute("aria-label"), `Ends at ${at(21, 40)}`);
    bridge.progress({ positionMs: 900_000, durationMs: 3_000_000 });
    assert.equal(ui.position().textContent, "15:00");
    assert.equal(ui.label().textContent, `Ends ${at(21, 35)}`, "the label follows the shell's position");
    await ui.close();
  });
});

test("a progress report that changes nothing leaves the label's spoken name alone", async () => {
  reset();
  await withTimers(async () => {
    const ui = await open();
    const button = ui.label();
    const writes = [];
    const setAttribute = button.setAttribute.bind(button);
    button.setAttribute = (name, value) => { writes.push(name); setAttribute(name, value); };
    bridge.progress({ positionMs: 601_000, durationMs: 3_000_000 });
    bridge.progress({ positionMs: 602_000, durationMs: 3_000_000 });
    assert.deepEqual(writes, [], "the total did not change");
    assert.equal(ui.position().textContent, "10:02");
    await ui.close();
  });
});

/** Record every write of a node's text or accessible name. */
function recordWrites(node) {
  const writes = [];
  const setAttribute = node.setAttribute.bind(node);
  node.setAttribute = (name, value) => { writes.push(name); setAttribute(name, value); };
  let proto = Object.getPrototypeOf(node);
  while (proto && !Object.getOwnPropertyDescriptor(proto, "textContent")) proto = Object.getPrototypeOf(proto);
  const text = Object.getOwnPropertyDescriptor(proto, "textContent");
  Object.defineProperty(node, "textContent", {
    configurable: true,
    get() { return text.get.call(this); },
    set(value) { writes.push("text"); text.set.call(this, value); },
  });
  return writes;
}

test("the overlay clock is rewritten only when the minute changes", async () => {
  reset();
  updateSettings({ showClock: true });
  await withTimers(async ({ fire }) => {
    const ui = await open();
    const clock = ui.clock();
    assert.equal(clock.textContent, at(21, 0));
    const writes = recordWrites(clock);
    for (let second = 0; second < 5; second += 1) {
      now += 1000;
      fire(1000);
    }
    assert.deepEqual(writes, [], "the same minute leaves the clock and its spoken name alone");
    now += 60_000;
    fire(1000);
    assert.equal(clock.textContent, at(21, 1));
    assert.equal(clock.getAttribute("aria-label"), `Current time ${at(21, 1)}`);
    assert.deepEqual(writes, ["text", "aria-label"], "a new minute writes each once");
    await ui.close();
  });
});

test("paused, Ends at moves with the clock; the clock shows when it is on", async () => {
  reset();
  updateSettings({ timeLabelMode: "endsAt" });
  await withTimers(async ({ fire }) => {
    const ui = await open();
    assert.equal(ui.clock().hidden, true, "the clock is off by default");
    ui.pause();
    now += 5 * 60_000;
    fire(1000);
    assert.equal(ui.label().textContent, `Ends ${at(21, 45)}`);
    updateSettings({ showClock: true });
    assert.equal(ui.clock().hidden, false);
    assert.equal(ui.clock().textContent, at(21, 5));
    assert.equal(ui.clock().getAttribute("aria-label"), `Current time ${at(21, 5)}`);
    now += 60_000;
    fire(1000);
    assert.equal(ui.clock().textContent, at(21, 6));
    await ui.close();
  });
});

test("the overlay hides after three seconds of playback and any key or pointer movement brings it back", async () => {
  reset();
  await withTimers(async ({ pending, fire }) => {
    const ui = await open();
    assert.equal(ui.shown(), true);
    fire(3000);
    assert.equal(ui.hidden(), true, "hidden after three seconds");
    assert.equal(ui.status().style.opacity, undefined, "the status line is never hidden");

    dom.document.body.dispatchEvent(keydown("Shift", { shiftKey: true }));
    assert.equal(ui.shown(), true, "any key shows it");
    assert.equal(pending(3000).length, 1, "and starts one new wait");
    fire(3000);
    ui.host.dispatchEvent(new FakeEvent("pointermove", { bubbles: true }));
    assert.equal(ui.shown(), true, "moving the pointer shows it");

    ui.pause();
    await flush();
    assert.equal(pending(3000).length, 0, "paused, it stays");
    ui.pause();
    await flush();
    assert.equal(pending(3000).length, 1, "playing again, the wait starts again");
    await ui.close();
    assert.equal(pending(3000).length, 0, "closing stops the wait");
    assert.equal(pending(1000).length, 0);
  });
});

test("a session that stops unexpectedly shows the overlay again and its Back button still closes the player", async () => {
  reset();
  await withTimers(async ({ fire }) => {
    const ui = await open();
    fire(3000);
    assert.equal(ui.hidden(), true, "hidden during playback");
    bridge.state = "failed";
    try {
      fire(2000);
      await flush();
    } finally {
      bridge.state = undefined;
    }
    assert.equal(ui.status().textContent, "Playback stopped unexpectedly.");
    assert.equal(ui.shown(), true, "the overlay shows again, Back included");
    assert.equal(typeof ui.host.onclick, "function", "Back still has a handler");
    const pauses = bridge.paused.length;
    ui.press(ui.host.querySelector('[data-native-action="pause"]'));
    await flush();
    assert.equal(bridge.paused.length, pauses, "the stopped session's other controls send nothing to the shell");
    assert.equal(ui.host.classList.contains("hidden"), false);
    ui.press(ui.host.querySelector('[data-native-action="close"]'));
    await flush();
    assert.equal(ui.host.classList.contains("hidden"), true, "Back closes the player");
    assert.equal(ui.host.getAttribute("aria-hidden"), "true");
    ui.host.remove();
  });
});

test("native keyboard uses local letters and commits one seek on release, never after focus or source changes", async () => {
  await withTimers(async () => {
    await open();
    bridge.paused.length = bridge.seeks.length = 0;
    const down = (key, code, repeat = false) => document.body.dispatchEvent(keydown(key, { code, repeat }));
    const up = (key, code) => document.body.dispatchEvent(new FakeEvent("keyup", { key, code, bubbles: true }));
    down("л", "KeyK");
    down("л", "KeyK", true);
    down("x", "KeyK");
    assert.deepEqual(bridge.paused, [true]);
    down("д", "KeyL");
    down("j", "KeyL", true);
    up("д", "KeyJ");
    assert.deepEqual(bridge.seeks, []);
    up("l", "KeyL");
    up("l", "KeyL");
    assert.deepEqual(bridge.seeks, [20]);
    down("j", "");
    up("j", "");
    assert.deepEqual(bridge.seeks, [20, -10]);
    down("j", "KeyJ");
    const editor = document.createElement("textarea");
    document.body.appendChild(editor);
    editor.focus();
    try {
      let received = 0;
      editor.addEventListener("keydown", () => { received++; });
      editor.dispatchEvent(keydown("Escape"));
      assert.equal(received, 1, "Escape reaches the native overlay's focused editor");
      up("j", "KeyJ");
      down("k", "KeyK");
      assert.deepEqual(bridge.paused, [true]);
    } finally {
      editor.blur();
      editor.remove();
    }
    down("д", "KeyL");
    let current = true;
    await open(() => current);
    down("l", "KeyL", true);
    up("l", "KeyL");
    assert.deepEqual(bridge.seeks, [20, -10]);
    down("l", "KeyL");
    current = false;
    up("l", "KeyL");
    current = true;
    down("l", "KeyL");
    document.dispatchEvent(new FakeEvent("visibilitychange"));
    up("l", "KeyL");
    down("l", "KeyL");
    await closeNative();
    up("l", "KeyL");
    assert.deepEqual(bridge.seeks, [20, -10], "revocation, hiding and close retire pending input");
  });
});

for (const mode of ["back10", "fwd10", "miss", "pending seek", "fresh"]) {
  test("desktop EOF needs fresh end evidence after " + mode, async () => {
    await withTimers(async ({ fire }) => {
      const host = bridge.host = dom.document.createElement("div");
      dom.document.body.appendChild(host);
      const item = { id: "tt98765", type: "series", name: "Check", resumeId: "tt98765:1:2" };
      const file = { infoHash: "a".repeat(40), fileIdx: 2 };
      let advances = 0;
      const tick = async () => {
        fire(2000);
        await new Promise(resolve => setImmediate(resolve));
      };
      try {
        await playNative(file, "Check", { item, onNextEpisode: () => advances++,
          checkedFile: { permits: (row, id) => row === file && id === item.resumeId } });
        const position = positionMs => bridge.progress({ positionMs, durationMs: 100_000 }, true);
        position(50_000);
        position(96_000);
        let release;
        if (mode === "pending seek") bridge.pendingSeek = new Promise(resolve => { release = resolve; });
        if (mode === "miss") {
          bridge.terminal = Promise.resolve(null);
          await tick();
        } else {
          const action = mode === "fwd10" ? "fwd10" : "back10";
          const before = bridge.seeks.length;
          host.onclick({ target: host.querySelector('[data-native-action="' + action + '"]') });
          assert.equal(bridge.seeks.length, before + 1);
          if (mode === "pending seek") {
            let polls = 0;
            bridge.onPoll = () => polls++;
            position(98_000);
            await tick();
            release();
            assert.equal(polls, 0, "a status request cannot span the unacknowledged seek");
          }
          await new Promise(resolve => setImmediate(resolve));
          if (mode === "fresh") position(99_000);
        }
        bridge.terminal = { state: "idle", reason: "eof", sessionId: "2" };
        await tick();
        assert.equal(cwPosition(item.resumeId), mode === "fresh" ? 0 : 50);
        assert.equal(advances, mode === "fresh" ? 1 : 0);
      } finally {
        delete bridge.pendingSeek;
        delete bridge.onPoll;
        delete bridge.terminal;
        host.remove();
      }
    });
  });
}

test("a confirmed desktop end clears just the played episode", async () => {
  await withTimers(async ({ fire }) => {
    const host = dom.document.createElement("div");
    bridge.host = host;
    dom.document.body.appendChild(host);
    const item = { id: "tt44444", type: "series", name: "Synthetic" };
    for (const [episode, positionMs] of [[5, 50_000], [2, 95_000]]) {
      const resumeId = item.id + ":1:" + episode;
      const file = { infoHash: "a".repeat(40), fileIdx: episode };
      await playNative(file, "Synthetic", { item: { ...item, resumeId },
        checkedFile: { permits: (row, id) => row === file && id === resumeId } });
      bridge.progress({ positionMs: 50_000, durationMs: 100_000 }, true);
      if (episode === 5) {
        await closeNative();
        continue;
      }
      bridge.progress({ positionMs, durationMs: 100_000 }, true);
      assert.equal(cwPosition(resumeId), 50, "a late sample alone cannot finish an episode");
      bridge.terminal = { state: "idle", reason: "eof", sessionId: "2" };
      try {
        fire(2000);
        await Promise.resolve();
        await Promise.resolve();
      } finally {
        delete bridge.terminal;
      }
    }
    host.remove();
    assert.equal(cwPosition("tt44444:1:2"), 0);
    assert.equal(cwResumeId(item.id), "tt44444:1:5");
    assert.equal(cwPosition("tt44444:1:5"), 50);
  });
});
