import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { registerHooks } from "node:module";
import { fileURLToPath } from "node:url";
import { createFakeDom, FakeEvent, keydown, waitForElement } from "./fixtures/fakeDom.mjs";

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
    export const captureNativeTracks = () => undefined, captureNativeReplay = () => s.tools;
    export const captureNativeSound = () => s.applySound;
    export const playTorrent = async (...args) => { s.startSeconds = args[1]; if (s.applySound) s.launchSound = args[5]?.(); return true; };
    export const stopTorrent = async () => {};
    export const seekNative = async value => { s.seeks.push(value); if (s.tools) { s.point.positionMs += Math.round(value * 1000); return true; } return s.pendingSeek; };
    export const setNativePaused = async (value) => { s.paused.push(value); if (s.tools) s.point.paused = value; };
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
globalThis.sessionStorage = { getItem: () => null };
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
    assert.equal(ui.clock().hidden, true, "the saved clock setting is off");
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

test("native More edits only supported actions and keeps Info, Back and transport reachable", async () => {
  const key = "vortx.web.player.native-actions.v1";
  store.delete(key);
  try {
    await withTimers(async ({ fire }) => {
      const ui = await open(() => true);
      const find = selector => ui.host.querySelector(selector);
      const more = find("[data-player-more]");
      assert.ok(more && !more.hidden);
      more.click();
      find("[data-player-edit]").click();
      const editor = find("[data-player-editor]");
      assert.ok(editor.contains(document.activeElement));
      assert.equal(editor.querySelector('[data-control="speed"]'), null);
      const info = find('[data-native-action="info"]');
      editor.querySelector('[data-organize="hide"][data-control="info"]').click();
      assert.equal(find(".native-transport").contains(info), false);
      fire(3000);
      assert.equal(ui.shown(), true);
      document.activeElement.dispatchEvent(keydown("Escape"));
      assert.equal(document.activeElement, find("[data-player-edit]"));
      assert.ok(find(".pl-menu").contains(info));
      ui.press(info);
      assert.ok(find(".pl-info"));
      document.activeElement.dispatchEvent(keydown("Escape"));
      assert.equal(find(".pa-native").hidden, false);
      assert.equal(document.activeElement, info);
      ui.press(info);
      const back = find(".player-close");
      back.focus();
      back.dispatchEvent(keydown("Enter"));
      assert.equal(find(".pa-native").hidden, false);
      assert.equal(document.activeElement, info);
      ui.press(back);
      assert.equal(find(".pa-native").hidden, true);
      assert.equal(document.activeElement, more);
      assert.ok(find(".native-transport").contains(find('[data-native-action="pause"]')));
      await ui.close();
      const again = await open(() => true);
      const bar = again.host.querySelector(".native-transport");
      assert.equal(bar.querySelector('[data-native-action="info"]'), null);
      const pad = (await import("./nativePlayer.ts")).nativeGamepadTarget();
      const press = action => pad({ action, repeat: false, multiplier: 1 });
      const button = again.host.querySelector("[data-player-more]");
      button.focus();
      press("select");
      press("select");
      assert.ok(again.host.querySelector("[data-player-editor]").contains(document.activeElement));
      again.host.querySelector('[data-organize="reset"]').focus();
      press("select");
      assert.ok(bar.querySelector('[data-native-action="info"]'));
      assert.equal(store.has(key), false);
      await again.close();
    });
  } finally { store.delete(key); }
});

test("native controls stop editing when the profile becomes restricted", async () => {
  const roster = "vortx.web.profiles.v1", key = "vortx.web.player.native-actions.v1";
  const before = store.get(roster);
  store.delete(key);
  try {
    await withTimers(async () => {
      const ui = await open(() => true);
      ui.host.querySelector("[data-player-more]").click();
      ui.host.querySelector("[data-player-edit]").click();
      const hide = ui.host.querySelector('[data-organize="hide"][data-control="info"]');
      assert.ok(hide);
      store.set(roster, JSON.stringify([{ id: "owner", name: "Owner", restricted: true }]));
      hide.click();
      assert.equal(store.has(key), false);
      assert.equal((await import("./nativePlayer.ts")).dismissNativeBrowser(), true);
      assert.equal(ui.host.querySelector(".pa-native").hidden, true);
      assert.equal(ui.host.querySelector("[data-player-editor]").hidden, true);
      await ui.close();
      const blocked = await open(() => true);
      blocked.host.querySelector("[data-player-more]").click();
      assert.ok(blocked.host.querySelector("[data-player-edit]").disabled);
      await blocked.close();
    });
  } finally { store.set(roster, before); store.delete(key); }
});

test("desktop Sources restores its More button only on a nested Back, including controller dismissal", async () => {
  const key = "vortx.web.player.native-actions.v1";
  store.set(key, JSON.stringify({ bar: [], more: ["sources", "info"] }));
  globalThis.window = new EventTarget();
  dom.FakeElement.prototype.append = function (...nodes) { for (const node of nodes) this.appendChild(node); };
  try {
    await withTimers(async () => {
      const host = bridge.host = document.body.appendChild(document.createElement("div"));
      host.id = "player";
      const browse = { current: () => true, sources: () => [], item: { id: "series", name: "Series" } };
      let valid = true;
      await playNative({}, "Title", { browse, canControl: () => valid });
      const { dismissNativeBrowser, nativeGamepadTarget } = await import("./nativePlayer.ts");
      const find = selector => host.querySelector(selector);
      const menu = find(".pa-native");
      const sources = find("#pl-sources");
      find("[data-player-more]").click();
      sources.click();
      assert.ok(find(".pb-sources"));
      assert.equal(dismissNativeBrowser(), true);
      assert.equal(menu.hidden, false);
      assert.equal(document.activeElement, sources);
      assert.equal(dismissNativeBrowser(), true);
      assert.ok(nativeGamepadTarget()({ action: "sources", repeat: false }));
      assert.equal(dismissNativeBrowser(), true);
      assert.equal(menu.hidden, true);
      find("[data-player-more]").click();
      host.onclick({ target: find('[data-native-action="info"]') });
      assert.ok(find(".pl-info"));
      valid = false;
      assert.equal(dismissNativeBrowser(), true);
      assert.equal(menu.hidden, true);
      await closeNative();
      host.remove();
    });
  } finally { store.delete(key); delete dom.FakeElement.prototype.append; delete globalThis.window; }
});

test("held Escape dismisses desktop More without stopping playback via the global fallback", async () => {
  const { nativeGamepadTarget } = await import("./nativePlayer.ts");
  const { readFileSync } = await import("node:fs");
  const { stripTypeScriptTypes } = await import("node:module");
  const { editingKey } = await import("./playerSeek.ts");
  const source = readFileSync(new URL("../main.ts", import.meta.url), "utf8");
  const start = source.indexOf("function wireGlobalClicks()");
  const body = source.slice(start, source.indexOf("/** Dismiss the branded splash", start));
  let escape;
  const capture = { body: { addEventListener() {} }, addEventListener(name, listener) { if (name === "keydown") escape = listener; } };
  const active = () => !!nativeGamepadTarget() && !!bridge.progress;
  Function("document", "isPlayerOpen", "editingKey", "closePlayer", "el", stripTypeScriptTypes(body) + "\nwireGlobalClicks();")(
    capture, active, editingKey, closeNative, () => null);
  assert.equal(typeof escape, "function");
  await withTimers(async () => {
    const ui = await open(() => true);
    document.addEventListener("keydown", escape);
    try {
      const more = ui.host.querySelector("[data-player-more]");
      more.focus();
      more.click();
      const menu = ui.host.querySelector(".pa-native");
      assert.equal(menu.hidden, false);
      more.dispatchEvent(keydown("Escape"));
      assert.ok(menu.hidden);
      assert.equal(document.activeElement, more);
      assert.ok(active());
      more.dispatchEvent(keydown("Escape", { repeat: true }));
      await flush();
      assert.ok(active());
    } finally {
      document.removeEventListener("keydown", escape);
      await ui.close();
    }
  });
});

test("desktop transport uses this viewer’s longer timeout and solid backdrop only for opted-in plays", async () => {
  const { viewerLocal } = await import("./viewerLocal.ts");
  const key = viewerLocal("playback-choices").key;
  store.set(key, JSON.stringify({ revision: 1, applied: ["linger", "contrast"] }));
  try {
    await withTimers(async ({ fire }) => {
      const ui = await open();
      assert.ok(ui.host.querySelector(".native-transport").classList.contains("pl-solid-controls"));
      fire(3000);
      assert.ok(ui.shown());
      fire(6000);
      assert.ok(ui.hidden());
      await ui.close();
      store.delete(key);
      const next = await open();
      assert.ok(!next.host.querySelector(".native-transport").classList.contains("pl-solid-controls"));
      fire(3000);
      assert.ok(next.hidden());
      await next.close();
    });
  } finally { store.delete(key); }
});

test("desktop after credits choices need a fresh bound EOF and retire with the original player", async t => {
  const old = globalThis.window;
  globalThis.window = new EventTarget();
  t.after(() => { globalThis.window = old; delete bridge.terminal; });
  const { nativeGamepadTarget, dismissNativeBrowser } = await import("./nativePlayer.ts");
  await withTimers(async ({ fire }) => {
    for (const mode of ["early", "unbound", "next", "dismiss", "revoked", "open"]) {
      const host = bridge.host = dom.document.body.appendChild(dom.document.createElement("div"));
      const item = { id: "localFilm", type: "movie", name: "Feature" };
      const pick = { id: "otherFilm", type: "movie", name: "After" };
      let active = true;
      const opened = [];
      const browse = { item, current: () => active, open: choice => opened.push(choice),
        postPlay: () => [{ item: pick, collection: false }] };
      await playNative({ infoHash: "b".repeat(40), fileIdx: 1 }, "Feature",
        { item, browse, canControl: () => active, onNextEpisode: mode === "next" ? () => {} : undefined });
      bridge.progress({ positionMs: mode === "early" ? 94000 : 99000, durationMs: 100000 }, mode !== "unbound");
      assert.equal(host.querySelector(".post-play"), null);
      bridge.terminal = { state: "idle", reason: "eof", sessionId: "2" };
      fire(2000);
      await flush();
      const pickButton = host.querySelector(".post-play-choice");
      if (["early", "unbound", "next"].includes(mode)) assert.equal(pickButton, null);
      else {
        assert.ok(pickButton, mode);
        assert.equal(bridge.progress, null, "the finished file is no longer monitored");
        assert.equal(host.querySelector(".native-transport"), null);
        if (mode === "dismiss") assert.equal(dismissNativeBrowser(), true);
        if (mode === "revoked") active = false;
        if (mode === "open") {
          nativeGamepadTarget()({ action: "moveRight" });
          nativeGamepadTarget()({ action: "select" });
        }
        pickButton.click();
        assert.equal(host.querySelector(".post-play"), null);
        assert.deepEqual(opened, mode === "open" ? [pick] : []);
      }
      await closeNative();
      host.remove();
    }
  });
});

test("native playback shortcuts use the desktop callbacks and retire a pending hold when the file changes", async t => {
  const { viewerLocal } = await import("./viewerLocal.ts");
  const key = viewerLocal("playback-shortcuts").key + ".native";
  t.after(() => store.delete(key));
  store.set(key, JSON.stringify({ KeyK: { short: "seekForward", long: "playPause" } }));
  await withTimers(async ({ fire }) => {
    const launcher = document.body.appendChild(document.createElement("button"));
    t.after(() => launcher.remove());
    launcher.focus();
    const press = () => document.activeElement.dispatchEvent(keydown("k"));
    const up = () => document.activeElement.dispatchEvent(new FakeEvent("keyup", { key: "k", code: "KeyK", bubbles: true }));
    const ui = await open(() => true);
    assert.ok(ui.host.contains(document.activeElement));
    bridge.paused = []; bridge.seeks = [];
    press();
    assert.deepEqual(bridge.paused, []);
    up();
    assert.deepEqual(bridge.seeks, [10]);
    press();
    fire(500);
    up();
    await flush();
    assert.deepEqual(bridge.paused, [true]);
    assert.deepEqual(bridge.seeks, [10]);
    assert.equal(ui.host.querySelector('[data-native-action="pause"]').getAttribute("aria-keyshortcuts"), "Space");
    press();
    await ui.close();
    assert.equal(document.activeElement, launcher);
    const replacement = await open(() => true);
    fire(500);
    up();
    assert.deepEqual(bridge.paused, [true]);
    assert.deepEqual(bridge.seeks, [10]);
    await replacement.close();
  });
});

test("native I can be reassigned without taking the dedicated Info key or the open panel's input", async t => {
  const { viewerLocal } = await import("./viewerLocal.ts");
  const key = viewerLocal("playback-shortcuts").key + ".native";
  t.after(() => store.delete(key));
  store.set(key, JSON.stringify({ KeyI: { short: "playPause", long: "none" } }));
  await withTimers(async () => {
    const ui = await open(() => true);
    document.body.focus();
    bridge.paused = [];
    const press = () => {
      document.body.dispatchEvent(keydown("i"));
      document.body.dispatchEvent(new FakeEvent("keyup", { key: "i", code: "KeyI", bubbles: true }));
    };
    press();
    assert.deepEqual(bridge.paused, [true]);
    assert.equal(ui.host.querySelector(".pl-info"), null);
    document.body.dispatchEvent(keydown("Info", { keyCode: 457 }));
    assert.ok(ui.host.querySelector(".pl-info"));
    press();
    assert.deepEqual(bridge.paused, [true]);
    await ui.close();
  });
});

test("the native shortcut surface leaves text, dialog and deliberately focused transport controls alone", async t => {
  const { viewerLocal } = await import("./viewerLocal.ts");
  const key = viewerLocal("playback-shortcuts").key + ".native";
  t.after(() => store.delete(key));
  store.set(key, JSON.stringify({ KeyK: { short: "seekForward", long: "none" } }));
  await withTimers(async () => {
    const editor = document.body.appendChild(document.createElement("input"));
    t.after(() => editor.remove());
    editor.focus();
    const first = await open(() => true);
    assert.equal(document.activeElement, editor);
    await first.close();
    const dialog = document.body.appendChild(document.createElement("dialog"));
    dialog.setAttribute("open", "");
    const modalButton = dialog.appendChild(document.createElement("button"));
    modalButton.focus();
    const second = await open(() => true);
    assert.equal(document.activeElement, modalButton);
    dialog.remove();
    const transport = second.host.querySelector('[data-native-action="pause"]');
    transport.focus();
    const event = keydown("k");
    transport.dispatchEvent(event);
    assert.equal(event.defaultPrevented, false);
    await second.close();
  });
});

test("Up next desktop uses only bound playback samples and keeps Watch credits, explicit sources and autoplay distinct", async t => {
  const previous = globalThis.window;
  globalThis.window = new EventTarget();
  t.after(() => { globalThis.window = previous; });
  for (const mode of ["stay", "source", "off", "next", "retire"]) await withTimers(async ({ fire }) => {
    const host = dom.document.createElement("div");
    bridge.host = host;
    dom.document.body.appendChild(host);
    const events = [];
    let active = true;
    const upNext = { read: () => active ? { code: "S1E2", autoplay: mode !== "off", countdown: true } : null,
      automatic: () => active && mode !== "off", choose: () => events.push("sources") };
    try {
      await playNative({ infoHash: "a".repeat(40), fileIdx: 1 }, "Synthetic", {
        item: { id: "tt654", type: "series", name: "Synthetic", resumeId: "tt654:1:1" },
        checkedFile: { permits: () => true }, canControl: () => active, upNext, onNextEpisode: () => events.push("play"),
      });
      const card = () => host.querySelector("#up-next");
      const sample = (ms, bound) => bridge.progress({ positionMs: ms, durationMs: 1200_000 }, bound);
      sample(1190_000, false);
      assert.equal(card()?.hidden, true);
      sample(1190_000, true);
      assert.equal(card()?.hidden, false);
      assert.equal(host.querySelector("#up-next-time").textContent, mode === "off" ? "" : "10s");
      if (mode === "stay") host.querySelector("#up-next-stay").click();
      if (mode === "source") host.querySelector("#up-next-source").click();
      if (mode === "retire") { active = false; sample(1195_000, true); assert.notEqual(card()?.hidden, false); }
      bridge.terminal = { state: "idle", reason: "eof", sessionId: "2" };
      fire(2000);
      await flush();
      assert.deepEqual(events, mode === "next" ? ["play"] : mode === "source" ? ["sources"] : [], mode);
    } finally {
      delete bridge.terminal;
      host.remove();
    }
  });
});

test("Up next desktop preserves both manual actions at EOF, including a pointer gesture straddling EOF", async t => {
  const previous = globalThis.window;
  globalThis.window = new EventTarget();
  t.after(() => { globalThis.window = previous; });
  const { dismissNativeBrowser, nativeGamepadTarget } = await import("./nativePlayer.ts");
  for (const mode of ["manual", "source", "press", "cancel", "retire", "hidden"]) await withTimers(async ({ fire }) => {
    const host = bridge.host = dom.document.body.appendChild(dom.document.createElement("div"));
    const events = [];
    let active = true;
    const upNext = { read: () => active ? { code: "S1E2", title: "Daybreak", autoplay: mode === "press", countdown: true } : null,
      automatic: () => active && mode === "press", choose: current => { if (current()) events.push("sources"); } };
    try {
      await playNative({ infoHash: "a".repeat(40), fileIdx: 1 }, "Synthetic", {
        item: { id: "tt654", type: "series", name: "Synthetic", resumeId: "tt654:1:1" },
        checkedFile: { permits: () => true }, canControl: () => active, upNext,
        onNextEpisode: current => { if (current()) events.push("play"); },
      });
      bridge.progress({ positionMs: 1190_000, durationMs: 1200_000 }, true);
      const card = host.querySelector("#up-next");
      const source = host.querySelector("#up-next-source");
      if (mode === "hidden") {
        document.hidden = true;
        document.dispatchEvent(new FakeEvent("visibilitychange"));
        assert.equal(card.hidden, true);
        assert.doesNotMatch(card.textContent, /Daybreak/);
        document.hidden = false;
        document.dispatchEvent(new FakeEvent("visibilitychange"));
        assert.equal(card.hidden, false);
        active = false;
        window.dispatchEvent(new Event("vortx:profile-changed"));
        assert.equal(card.hidden, true);
        return;
      }
      if (mode === "press") source.dispatchEvent(new FakeEvent("pointerdown", { bubbles: true, isPrimary: true, button: 0 }));
      bridge.terminal = { state: "idle", reason: "eof", sessionId: "2" };
      fire(2000);
      await flush();
      assert.equal(bridge.progress, null);
      assert.equal(host.querySelector(".native-transport"), null);
      assert.equal(host.querySelector("#up-next"), card);
      assert.equal(host.querySelector("#up-next-stay").textContent, "Dismiss");
      assert.deepEqual(events, []);
      if (mode === "manual") {
        nativeGamepadTarget()({ action: "moveRight", repeat: false });
        nativeGamepadTarget()({ action: "moveRight", repeat: false });
        nativeGamepadTarget()({ action: "select", repeat: false });
      } else if (mode === "cancel") assert.equal(dismissNativeBrowser(), true);
      else {
        if (mode === "retire") { active = false; window.dispatchEvent(new Event("vortx:profile-changed")); }
        source.click();
      }
      source.click();
      assert.equal(host.querySelector("#up-next"), null);
      assert.deepEqual(events, mode === "manual" ? ["play"] : ["source", "press"].includes(mode) ? ["sources"] : [], mode);
    } finally {
      document.hidden = false;
      delete bridge.terminal;
      host.remove();
    }
  });
});

test("native night sound is applied before start and updated only for the open file", async t => {
  const changes = [];
  bridge.applySound = async sound => { changes.push(sound); return true; };
  const { viewerLocal } = await import("./viewerLocal.ts");
  const viewer = viewerLocal("night-sound");
  const raw = JSON.stringify({ enabled: true, start: 1320, end: 420, ceiling: 80, codecs: 4 });
  store.set(viewer.key, raw);
  t.after(() => { delete bridge.applySound; store.delete(viewer.key); });
  await withTimers(async ({ fire }) => {
    const ui = await open();
    const find = value => ui.host.querySelector('[data-native-night="' + value + '"]');
    assert.deepEqual(bridge.launchSound, { night: false, ceiling: 80, codecs: 4 });
    now += 3600_000;
    fire(60_000);
    await flush();
    assert.deepEqual(changes.at(-1), { night: true, ceiling: 80, codecs: 4 });
    ui.host.querySelector("[data-player-more]").click();
    assert.equal(find("auto")?.getAttribute("aria-checked"), "true");
    find("off").click();
    await flush();
    assert.equal(changes.at(-1).night, false);
    assert.equal(find("off").getAttribute("aria-checked"), "true");
    assert.equal(store.get(viewer.key), raw);
    await ui.close();
    const count = changes.length;
    find("on")?.click();
    fire(60_000);
    await flush();
    assert.equal(changes.length, count);
  });
});

test("a missing native gain receipt always forces confirmation when returning to the schedule", async t => {
  const { viewerLocal } = await import("./viewerLocal.ts");
  const viewer = viewerLocal("night-sound");
  store.set(viewer.key, JSON.stringify({ enabled: true, start: 1200, end: 420, ceiling: 100, codecs: 0 }));
  t.after(() => { delete bridge.applySound; store.delete(viewer.key); });
  for (const pending of [true, false]) await withTimers(async () => {
    let release;
    const calls = [];
    bridge.applySound = async sound => {
      calls.push(sound.night);
      if (calls.length > 1) return true;
      return new Promise(resolve => { release = () => resolve(false); });
    };
    const ui = await open();
    const choice = value => ui.host.querySelector('[data-native-night="' + value + '"]').click();
    const status = () => ui.host.querySelector('[data-native-sound] [role="status"]').textContent;
    ui.host.querySelector("[data-player-more]").click();
    choice("off");
    if (pending) choice("auto");
    release();
    await flush();
    if (!pending) {
      assert.match(status(), /retry/i);
      choice("auto");
      await flush();
    }
    assert.deepEqual(calls, [false, true]);
    assert.match(status(), /On.*50%/);
    await ui.close();
  });
});

test("an automatic native transition retries a missing receipt twice and retires with its file", async t => {
  const { viewerLocal } = await import("./viewerLocal.ts");
  const viewer = viewerLocal("night-sound");
  store.set(viewer.key, JSON.stringify({ enabled: true, start: 1320, end: 420, ceiling: 100, codecs: 0 }));
  t.after(() => { delete bridge.applySound; store.delete(viewer.key); });
  for (const closeEarly of [true, false]) await withTimers(async ({ fire, pending }) => {
    const calls = [];
    bridge.applySound = async sound => { calls.push(sound.night); return false; };
    const ui = await open();
    now += 3600_000;
    fire(60_000);
    await flush();
    assert.deepEqual(calls, [true]);
    assert.equal(pending(500).length, 1);
    if (closeEarly) await ui.close();
    fire(500);
    await flush();
    fire(1000);
    await flush();
    if (!closeEarly) {
      assert.match(ui.host.querySelector('[data-native-sound] [role="status"]').textContent, /choose again/i);
      assert.equal(pending(500).length, 0);
      assert.equal(pending(1000).filter(([,timer]) => !timer.repeat).length, 0);
      await ui.close();
    }
    assert.deepEqual(calls, closeEarly ? [true] : [true, true, true]);
  });
});

test("native desktop shows shared film preferences, explains absent timing and never seeks for a setting", async t => {
  const previous = globalThis.window;
  globalThis.window = new EventTarget();
  t.after(() => { globalThis.window = previous; });
  await withTimers(async () => {
    const host = document.createElement("div");
    bridge.host = host;
    document.body.appendChild(host);
    const item = { id: "tt0043210", name: "Film", type: "movie" };
    const browse = { item, current: () => true, sources: () => [] };
    bridge.seeks.length = 0;
    await playNative({ infoHash: "a".repeat(40) }, "Film", { item, browse, canControl: () => true });
    host.querySelector("[data-player-more]").click();
    const row = key => host.querySelector('[data-title-skip="' + key + '"]');
    assert.ok(row("open"));
    row("open").click();
    assert.match(row("credits-note").textContent, /unavailable|no .*timing/i);
    row("credits").click();
    row("credits-auto").click();
    assert.match(row("credits").textContent, /auto/i);
    bridge.progress({ positionMs: 2950000, durationMs: 3000000 }, true);
    assert.deepEqual(bridge.seeks, []);
    row("reset").click();
    await closeNative();
    host.remove();
  });
});

test("provider-bound desktop playback leaves the general resume point and completion untouched", async () => {
  const { recordProgress } = await import("./store.ts");
  await withTimers(async ({ fire }) => {
    const host = bridge.host = dom.document.createElement("div");
    dom.document.body.appendChild(host);
    const item = { id: "local-film", type: "movie", name: "Another film" };
    recordProgress(item, 45, 100);
    assert.equal(cwPosition(item.id), 45);
    try {
      await playNative({ infoHash: "a".repeat(40), fileIdx: 2 }, "Film", { item, providerBound: true });
      assert.equal(bridge.startSeconds, 0);
      bridge.progress({ positionMs: 65000, durationMs: 100000 }, true);
      assert.equal(cwPosition(item.id), 45);
      bridge.progress({ positionMs: 98000, durationMs: 100000 }, true);
      bridge.terminal = { state: "idle", reason: "eof", sessionId: "2" };
      fire(2000);
      await new Promise(resolve => setImmediate(resolve));
      assert.equal(cwPosition(item.id), 45);
    } finally {
      delete bridge.terminal;
      await closeNative();
      host.remove();
    }
  });
});

test("native More keeps a local sidecar separate and Back restores its launcher before closing the menu", async () => {
  await withTimers(async () => {
    const ui = await open(() => true);
    const { dismissNativeBrowser, nativeGamepadTarget } = await import("./nativePlayer.ts");
    const find = selector => ui.host.querySelector(selector);
    const seeks = bridge.seeks.length, pauses = bridge.paused.length;
    find("[data-player-more]").click();
    const launcher = find("[data-cue-pick]");
    assert.ok(launcher);
    launcher.click();
    const input = find("[data-cue-file]");
    input.files = [new File(["00:10:00,000 --> 00:10:01,000\nLocal words"], "private.srt")];
    input.dispatchEvent(new FakeEvent("change"));
    const cue = await waitForElement(find, "[data-cue-text]");
    assert.equal(cue.textContent, "Local words");
    document.activeElement.dispatchEvent(keydown("ArrowLeft"));
    assert.match(find("[data-cue-total]").textContent, /-0\.1/);
    assert.equal(nativeGamepadTarget()({ action: "moveRight", repeat: false }), true);
    assert.match(find("[data-cue-total]").textContent, /\+0\.0/);
    assert.equal(bridge.seeks.length, seeks);
    assert.equal(bridge.paused.length, pauses);
    assert.equal(dismissNativeBrowser(), true);
    assert.equal(document.activeElement, launcher);
    assert.equal(find(".pa-native").hidden, false);
    assert.equal(find("[data-cue-text]"), null);
    assert.equal(dismissNativeBrowser(), true);
    assert.equal(find(".pa-native").hidden, true);
    await ui.close();
  });
});

test("in-person desktop controls use the negotiated file clock, never coarse progress or a replaced bridge", async t => {
  const previousWindow = globalThis.window;
  globalThis.window = Object.assign(new EventTarget(), { setTimeout, clearTimeout });
  t.after(() => { if (previousWindow) globalThis.window = previousWindow; else delete globalThis.window; });
  await withTimers(async () => {
    Object.assign(globalThis.window, { setTimeout, clearTimeout });
    bridge.point = { positionMs: 32_000, durationMs: 3_000_000, paused: false };
    bridge.tools = { position: async () => ({ ...bridge.point }) };
    let current = true;
    const ui = await open(() => current);
    const find = key => ui.host.querySelector('[data-together="' + key + '"]');
    try {
      ui.host.querySelector("[data-player-more]").click();
      await flush();
      assert.ok(find("tools") && !find("tools").closest("[hidden]"));
      find("tools").click(); await flush();
      find("capture").click(); await flush();
      assert.equal(find("time").value, "0:32");
      assert.equal(bridge.point.paused, true);
      find("time").value = "1:13";
      find("ahead").click();
      find("match").click(); await flush();
      assert.equal(bridge.seeks.at(-1), 41.25);
      assert.equal(bridge.point.positionMs, 73_250);
      find("start").click(); await flush();
      assert.match(find("status").textContent, /3/);
      ui.pause(); await flush();
      ui.pause(); await flush();
      assert.match(find("status").textContent, /cancel/i, "a manual transport action retires a pending countdown");
      current = false;
      const count = bridge.seeks.length;
      find("time").value = "9:00"; find("match").click(); await flush();
      assert.equal(bridge.seeks.length, count);
    } finally {
      bridge.tools = undefined;
      await closeNative(); ui.host.remove();
    }
    const legacy = await open(() => true);
    legacy.host.querySelector("[data-player-more]").click();
    assert.equal(legacy.host.querySelector('[data-together="tools"]'), null);
    legacy.host.remove();
  });
});

async function desktopTogether(t, check) {
  const previousWindow = globalThis.window;
  t.after(() => { if (previousWindow) globalThis.window = previousWindow; else delete globalThis.window; });
  await withTimers(async clock => {
    globalThis.window = Object.assign(new EventTarget(), { setTimeout, clearTimeout });
    bridge.point = { positionMs: 32_000, durationMs: 3_000_000, paused: false };
    bridge.tools = { position: async () => ({ ...bridge.point }) };
    const ui = await open(() => true);
    const find = key => ui.host.querySelector('[data-together="' + key + '"]');
    const press = async key => { find(key).click(); await flush(); };
    try {
      ui.host.querySelector("[data-player-more]").click(); await flush();
      await press("tools");
      await check({ ui, find, press, clock });
    } finally {
      bridge.tools = undefined;
      await ui.close();
    }
  });
}

test("in-person desktop capture never leaves a rejected pause on the transport", async t => {
  await desktopTogether(t, async ({ ui, find, press }) => {
    Object.defineProperty(bridge.point, "paused", { enumerable: true, get: () => false, set() {} });
    await press("capture");
    const button = ui.host.querySelector('[data-native-action="pause"]');
    assert.equal(button.textContent, "Pause");
    assert.match(button.getAttribute("aria-label"), /^Pause/);
    assert.equal(find("time").value, "");
    assert.match(find("status").textContent, /pause/i);
    ui.pause(); await flush();
    assert.equal(bridge.paused.at(-1), true, "next manual gesture still requests pause");
  });
});

test("in-person desktop matching reports the measured landing and requires an agreed correction", async t => {
  await desktopTogether(t, async ({ ui, find, press, clock }) => {
    await press("capture");
    let position = bridge.point.positionMs;
    Object.defineProperty(bridge.point, "positionMs", {
      enumerable: true, get: () => position, set: ms => { position = Math.floor(ms / 2000) * 2000; },
    });
    find("time").value = "1:13";
    await press("ahead");
    const seeks = bridge.seeks.length;
    await press("match");
    assert.equal(position, 72_000);
    assert.match(find("status").textContent, /1:12/);
    assert.match(find("status").textContent, /1:13\.250/);
    assert.match(find("status").textContent, /reset offset/i);
    assert.equal(find("time").value, "1:13", "the agreement cannot change silently");
    await press("start");
    assert.match(find("status").textContent, /Match the time/);
    assert.match(find("status").textContent, /1:12/);
    assert.equal(bridge.point.paused, true);
    assert.equal(bridge.seeks.length, seeks + 1, "no automatic hunt for the requested point");
    await press("reset"); await press("capture");
    assert.equal(find("time").value, "1:12");
    await press("start");
    assert.match(find("status").textContent, /Playing in 3/);
    ui.host.querySelector("[data-player-edit]").click();
    assert.match(find("status").textContent, /cancel/i);
    clock.fire(1000);
    assert.equal(bridge.point.paused, true);
  });
});

test("in-person desktop manual transport supersedes pending Match and Start reads", async t => {
  await desktopTogether(t, async ({ ui, find, press }) => {
    await press("capture");
    const delayedRead = async action => {
      const current = bridge.tools.position;
      const sample = { ...bridge.point };
      let respond;
      bridge.tools.position = () => {
        bridge.tools.position = current;
        return new Promise(resolve => { respond = () => resolve(sample); });
      };
      await press(action);
      return async () => { respond(); await flush(); };
    };
    find("time").value = "1:00";
    const seekReply = await delayedRead("match");
    ui.press(ui.host.querySelector('[data-native-action="fwd10"]')); await flush();
    assert.equal(bridge.point.positionMs, 42_000);
    await seekReply();
    assert.equal(bridge.point.positionMs, 42_000);
    const resumeReply = await delayedRead("match");
    ui.pause(); await flush();
    await resumeReply();
    assert.equal(bridge.point.positionMs, 42_000);
    assert.equal(bridge.point.paused, false);
    await press("capture");
    const startReply = await delayedRead("start");
    ui.pause(); await flush();
    ui.pause(); await flush();
    await startReply();
    assert.equal(bridge.point.paused, true);
    assert.doesNotMatch(find("start").textContent, /cancel/i);
    assert.doesNotMatch(find("status").textContent, /playing in/i);
  });
});

for (const mode of ["drawer", "next", "user zero", "user forward", "failed seek"]) {
  test("episode start on Desktop preserves the target until a bound sample or deliberate seek (" + mode + ")", async () => {
    const { recordProgress } = await import("./store.ts");
    await withTimers(async () => {
      const host = bridge.host = dom.document.createElement("div");
      dom.document.body.appendChild(host);
      const item = { id:"tt98766", type:"series", name:"Harbour", resumeId:"tt98766:1:2" };
      recordProgress(item,417.5,1500);
      try {
        await playNative({ infoHash:"a".repeat(40), fileIdx:2 }, item.name, {
          item, checkedFile:{ permits:(_,id) => id === item.resumeId }, episodeStart:mode === "next" ? "next" : "drawer", canControl:() => true,
        });
        assert.equal(bridge.startSeconds,mode === "next" ? 0 : 417.5);
        const sample = (ms, bound = true) => bridge.progress({ positionMs:ms, durationMs:1500_000 },bound);
        sample(422_000,false);
        sample(5_000);
        if (mode === "next") return assert.equal(cwPosition(item.resumeId),5);
        assert.equal(cwPosition(item.resumeId),417.5);
        if (mode.startsWith("user") || mode === "failed seek") {
          sample(10_000);
          assert.equal(bridge.tools,undefined);
          let acknowledge;
          bridge.pendingSeek = new Promise(resolve => { acknowledge = resolve; });
          const before = bridge.seeks.length;
          const forward = mode === "user forward", seconds = forward ? 20 : 0;
          const action = forward ? "fwd10" : "back10";
          host.onclick({ target:host.querySelector('[data-native-action="' + action + '"]') });
          assert.deepEqual(bridge.seeks.slice(before),[forward ? 10 : -10]);
          sample(seconds * 1000);
          assert.equal(cwPosition(item.resumeId),417.5, "wait for the transport acknowledgement");
          acknowledge(mode !== "failed seek");
          await new Promise(resolve => setImmediate(resolve));
          sample(seconds * 1000);
          assert.equal(cwPosition(item.resumeId),mode === "failed seek" ? 417.5 : seconds);
        }
        sample(423_000);
        assert.equal(cwPosition(item.resumeId),423);
      } finally {
        delete bridge.pendingSeek;
        await closeNative();
        host.remove();
      }
    });
  });
}
