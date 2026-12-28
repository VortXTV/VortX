import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { registerHooks } from "node:module";
import { fileURLToPath } from "node:url";
import { createFakeDom, FakeEvent } from "./fixtures/fakeDom.mjs";

// The browser glue for game controllers: it reads the Gamepad API only while the Game controller setting is on
// and a pad is connected, hands choose, back and move to the focus layer (tvnav.controllerNavigate), shows the
// focus ring while the controller is in use and hides it again on the first pointer press. The focus layer,
// the player and the settings store are stand-ins.

const state = globalThis.__controllerInput = { enabled: false, open: false, handled: ["select", "back", "moveDown"], calls: [], listeners: [] };
const mocks = {
  "./nativePlayer": `export const nativeGamepadTarget = () => globalThis.__controllerInput.native ?? null;`,
  "./tvnav": `const s = globalThis.__controllerInput;
    export const controllerNavigate = (action) => { s.calls.push(action); return s.handled.includes(action); };`,
  "./player": `const s = globalThis.__controllerInput;
    export const isPlayerOpen = () => s.open;
    export const playerGamepadTarget = () => s.surface;
    export const handlePlayerGamepad = (event) => { s.events.push(event); return !s.reject && event.action !== "sources"; };`,
  "./settings": `const s = globalThis.__controllerInput;
    export const getSettings = () => ({ controllerEnabled: s.enabled });
    export const onSettingsChange = (fn) => { s.listeners.push(fn); return () => {}; };`,
};
registerHooks({
  resolve(specifier, context, next) {
    if (mocks[specifier] && /\/controllerInput\.ts$/.test(context.parentURL ?? "")) {
      return { url: "data:text/javascript," + encodeURIComponent(mocks[specifier]), shortCircuit: true };
    }
    if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL?.startsWith("file:")) {
      const candidate = new URL(specifier + ".ts", context.parentURL);
      if (existsSync(fileURLToPath(candidate))) return { url: candidate.href, shortCircuit: true };
    }
    return next(specifier, context);
  },
});

globalThis.HTMLElement = class extends EventTarget {};
const dom = createFakeDom({ Base: globalThis.HTMLElement });
globalThis.document = dom.document;
const windowListeners = {};
globalThis.window = { addEventListener: (type, fn) => { (windowListeners[type] ??= []).push(fn); } };
const frames = [];
globalThis.requestAnimationFrame = (fn) => { frames.push(fn); return frames.length; };
let clock = 0;
globalThis.performance = { now: () => clock };
let pads = [];
Object.defineProperty(globalThis, "navigator", { value: { getGamepads: () => pads }, configurable: true });

function pad(id = "DualSense Wireless Controller (STANDARD GAMEPAD Vendor: 054c Product: 0ce6)") {
  return { index: 0, id, mapping: "standard", connected: true, buttons: Array.from({ length: 17 }, () => ({ pressed: false, value: 0 })), axes: [0, 0, 0, 0] };
}
const tap = (p, index, pressed) => { p.buttons[index] = { pressed, value: pressed ? 1 : 0 }; };
/** Run the frames queued so far (each may queue the next), one frame per 16 ms. */
function runFrames(count = 1) {
  for (let i = 0; i < count && frames.length; i += 1) {
    clock += 16;
    frames.shift()();
  }
}
const fire = (type) => (windowListeners[type] ?? []).forEach((fn) => fn({}));
const ring = () => dom.document.documentElement.classList.contains("controller-focus");

const input = await import("./controllerInput.ts");
input.initControllerInput();
input.initControllerInput(); // idempotent

test("with the setting off nothing reads the pad, even when one connects", () => {
  pads = [pad()];
  fire("gamepadconnected");
  assert.equal(frames.length, 0);
  assert.deepEqual(state.calls, []);
});

test("turning it on starts reading, and choose, back and move go to the focus layer", () => {
  state.enabled = true;
  state.listeners.forEach((fn) => fn({ controllerEnabled: true }));
  assert.equal(frames.length, 1, "one frame is queued");
  runFrames();
  tap(pads[0], 0, true);
  runFrames();
  tap(pads[0], 0, false);
  runFrames();
  tap(pads[0], 13, true);
  runFrames();
  assert.deepEqual(state.calls, ["select", "moveDown"]);
  assert.equal(ring(), true, "the focus ring shows while the controller is in use");
  assert.equal(input.connectedControllerFamily(), "dualsense");
  tap(pads[0], 13, false);
  runFrames();
});

test("a pointer press hides the focus ring again", () => {
  dom.document.body.dispatchEvent(new FakeEvent("pointerdown", { bubbles: true }));
  assert.equal(ring(), false);
});

test("over the player the context is the player's, and an unused press leaves the ring hidden", () => {
  state.calls.length = 0;
  state.open = true;
  state.surface = {};
  state.events = [];
  runFrames();
  tap(pads[0], 3, true);
  runFrames();
  assert.deepEqual(state.events.map(e => e.action), ["sources"]);
  assert.deepEqual(state.calls, [], "nothing goes to the page underneath");
  assert.equal(ring(), false);
  tap(pads[0], 3, false);
  state.open = false;
  runFrames();
});

test("playback receives the seek repeat, but a replacement or a change of visibility needs a fresh press", () => {
  state.open = true;
  state.surface = {};
  state.events = [];
  runFrames();
  const p = pads[0];
  tap(p, 7, true);
  runFrames();
  clock += 1000;
  runFrames();
  assert.equal(state.events.length, 2);
  assert.equal(state.events[1].action, "seekForward");
  assert.ok(state.events[1].repeat && state.events[1].multiplier > 1);
  state.surface = {};
  runFrames(70);
  assert.equal(state.events.length, 2);
  fire("gamepaddisconnected");
  fire("gamepadconnected");
  runFrames(70);
  assert.equal(state.events.length, 2, "a pad can reconnect at the same index between frames");
  tap(p, 7, false); runFrames();
  for (const mode of ["blur", "hidden", "disabled"]) {
    if (mode === "blur") fire("blur");
    if (mode === "hidden") { document.hidden = true; document.dispatchEvent(new FakeEvent("visibilitychange")); }
    if (mode === "disabled") { state.enabled = false; state.listeners.forEach(fn => fn()); }
    tap(p, 7, true); runFrames();
    assert.equal(frames.length, 0);
    if (mode === "blur") fire("focus");
    if (mode === "hidden") { document.hidden = false; document.dispatchEvent(new FakeEvent("visibilitychange")); }
    if (mode === "disabled") { state.enabled = true; state.listeners.forEach(fn => fn()); }
    runFrames(70);
    assert.equal(state.events.length, 2, mode);
    tap(p, 7, false); runFrames();
  }
  tap(p, 9, true); runFrames();
  assert.equal(state.events.at(-1).action, "playPause");
  tap(p, 9, false); runFrames();
});

test("a rejected trigger cannot start seeking when the same video becomes ready mid-hold", () => {
  const p = pads[0];
  state.events = [];
  state.reject = true;
  tap(p, 7, true); runFrames();
  assert.equal(state.events.length, 1);
  state.reject = false;
  runFrames(70);
  assert.equal(state.events.length, 1);
  tap(p, 7, false); runFrames();
  tap(p, 7, true); runFrames();
  assert.equal(state.events.length, 2);
  assert.equal(state.events[1].repeat, false);
  tap(p, 7, false); runFrames();
});

test("Back retains priority over a simultaneous shortcut and blocked players never leak presses into browsing", () => {
  state.events = [];
  state.calls.length = 0;
  const p = pads[0];
  tap(p, 0, true); tap(p, 1, true); tap(p, 9, true);
  runFrames();
  assert.deepEqual(state.calls, ["back"]);
  assert.deepEqual(state.events, []);
  tap(p, 0, false); tap(p, 1, false); tap(p, 9, false);
  const dialog = document.createElement("dialog");
  dialog.setAttribute("open", "");
  document.body.appendChild(dialog);
  dialog.focus(); runFrames();
  tap(p, 1, true); tap(p, 7, true); runFrames(60);
  dialog.remove(); document.body.focus(); runFrames(60);
  assert.deepEqual(state.events, []);
  assert.deepEqual(state.calls, ["back"], "the open dialog owns Back");
  tap(p, 1, false); tap(p, 7, false);
  state.surface = null; runFrames();
  tap(p, 0, true); runFrames();
  assert.deepEqual(state.calls, ["back"]);
  assert.deepEqual(state.events, []);
  state.open = false; runFrames(3);
  assert.deepEqual(state.calls, ["back"]);
  tap(p, 0, false); runFrames();
});

test("a held trigger cannot seek a replacement native episode or leak through a dialog", () => {
  const p = pads[0];
  const first = [], second = [];
  state.open = true;
  state.surface = null;
  state.native = event => !!first.push(event);
  runFrames();
  tap(p, 7, true); runFrames();
  assert.deepEqual(first.map(e => e.action), ["seekForward"]);
  state.native = event => !!second.push(event);
  runFrames(70);
  assert.deepEqual(second, []);
  tap(p, 7, false); runFrames();
  const dialog = document.createElement("dialog");
  dialog.setAttribute("open", "");
  document.body.appendChild(dialog);
  dialog.focus(); runFrames();
  tap(p, 7, true); runFrames(70);
  dialog.remove(); document.body.focus(); runFrames(70);
  assert.deepEqual(second, []);
  tap(p, 7, false); runFrames();
  tap(p, 9, true); runFrames();
  assert.deepEqual(second.map(e => e.action), ["playPause"]);
  tap(p, 9, false);
  state.native = null; state.open = false; runFrames();
});

test("reading stops when the pad goes away or the setting is turned off", () => {
  pads = [];
  runFrames();
  assert.equal(frames.length, 0, "no pad, no frames");
  pads = [pad()];
  fire("gamepadconnected");
  assert.equal(frames.length, 1);
  state.enabled = false;
  state.listeners.forEach((fn) => fn({ controllerEnabled: false }));
  runFrames();
  assert.equal(frames.length, 0, "the loop ends once the setting is off");
  fire("gamepadconnected");
  assert.equal(frames.length, 0);
});

test("the app starts the controller glue and loads its focus ring styles", () => {
  const main = readFileSync(new URL("../main.ts", import.meta.url), "utf8");
  assert.match(main, /import "\.\/styles\/controller\.css";/);
  assert.match(main, /\n  initControllerInput\(\);/);
  const css = readFileSync(new URL("../styles/controller.css", import.meta.url), "utf8");
  assert.match(css, /\.controller-focus a:focus,[\s\S]*outline: 3px solid var\(--accent-bright\)/);
});

test("mounted controller shortcuts cannot follow a release through Back, replacement, blur or a missing button", async t => {
  const { bindControllerShortcuts } = await import("./gamepad.ts");
  const target = {}, p = pad();
  const detach = bindControllerShortcuts(target, key => key === "x"
    ? { short: "playPause", long: "seekForward", current: () => true } : undefined);
  t.after(() => {
    detach(); state.open = false; state.enabled = false;
    state.listeners.forEach(fn => fn()); runFrames();
  });
  state.enabled = true;
  state.open = true;
  state.surface = target;
  state.events = [];
  state.calls = [];
  pads = [p];
  state.listeners.forEach(fn => fn()); runFrames();
  tap(p, 2, true); runFrames();
  tap(p, 2, false); runFrames();
  assert.deepEqual(state.events.map(e => e.action), ["playPause"]);
  tap(p, 2, true); runFrames();
  tap(p, 1, true); tap(p, 2, false); runFrames();
  assert.deepEqual(state.calls, ["back"]);
  tap(p, 1, false); runFrames();
  for (const mode of ["replacement", "blur", "missing"]) {
    tap(p, 2, true); runFrames();
    if (mode === "replacement") { state.surface = {}; runFrames(); state.surface = target; }
    if (mode === "blur") { fire("blur"); fire("focus"); }
    if (mode === "missing") p.buttons[2] = undefined;
    runFrames(45);
    tap(p, 2, false); runFrames();
    assert.equal(state.events.length, 1, mode);
  }
});
