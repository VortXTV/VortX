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
  "./tvnav": `const s = globalThis.__controllerInput;
    export const controllerNavigate = (action) => { s.calls.push(action); return s.handled.includes(action); };`,
  "./player": "export const isPlayerOpen = () => globalThis.__controllerInput.open;",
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
  tap(pads[0], 3, true);
  runFrames();
  assert.deepEqual(state.calls, ["sources"]);
  assert.equal(ring(), false);
  tap(pads[0], 3, false);
  state.open = false;
  runFrames();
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
