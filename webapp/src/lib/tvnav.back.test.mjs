import { test } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { createFakeDom, keydown } from "./fixtures/fakeDom.mjs";

// The TV remote's BACK over the player (LG webOS and Samsung Tizen): it closes the innermost open surface first,
// then hides a visible control bar, and only then leaves the player. The player and its controls are stand-ins
// that record what BACK asked of them, so the order is checked without media.

const state = globalThis.__tvnavBack = { open: true, surface: false, bar: true, calls: [] };
const mocks = {
  "./player": `const s = globalThis.__tvnavBack;
    export const isPlayerOpen = () => s.open;
    export const dismissPlayerSurface = () => { s.calls.push("surface"); const was = s.surface; s.surface = false; return was; };
    export const close = () => { s.calls.push("close"); s.open = false; };`,
  "./playerControls": `const s = globalThis.__tvnavBack;
    export const hidePlayerControls = () => { s.calls.push("bar"); const was = s.open && s.bar; s.bar = false; return was; };`,
  "./router": "export const navigate = () => {}; export const parseRoute = () => ({ name: 'home' });",
  "./dom": "export const el = () => null;",
};
registerHooks({
  resolve(specifier, context, next) {
    if (mocks[specifier] && /\/tvnav\.ts$/.test(context.parentURL ?? "")) {
      return { url: "data:text/javascript," + encodeURIComponent(mocks[specifier]), shortCircuit: true };
    }
    return next(specifier, context);
  },
});

globalThis.HTMLElement = class extends EventTarget {};
const dom = createFakeDom({ Base: globalThis.HTMLElement });
globalThis.document = dom.document;
globalThis.window = { webOS: {}, addEventListener() {}, close() {} };
globalThis.MutationObserver = class { observe() {} };
globalThis.requestAnimationFrame = () => 0;

const { initTvPlatform } = await import("./tvnav.ts");
initTvPlatform();

const back = (keyCode = 461, repeat = false) => {
  const event = keydown("Unidentified", { keyCode, repeat });
  dom.document.body.dispatchEvent(event);
  return event;
};
const reset = (next) => Object.assign(state, { open: true, surface: false, bar: true, calls: [] }, next);

test("BACK over the player closes an open surface first and leaves the bar and the player alone", () => {
  reset({ surface: true });
  assert.equal(back().defaultPrevented, true);
  assert.deepEqual(state.calls, ["surface"]);
  assert.equal(state.open, true);
  assert.equal(state.bar, true, "the bar stays up");
});

test("with no surface open, BACK hides a visible control bar and keeps playing", () => {
  reset();
  back(10009);
  assert.deepEqual(state.calls, ["surface", "bar"]);
  assert.equal(state.bar, false);
  assert.equal(state.open, true, "the player stays open");
});

test("with the bar already hidden, BACK leaves the player", () => {
  reset({ bar: false });
  back();
  assert.deepEqual(state.calls, ["surface", "bar", "close"]);
  assert.equal(state.open, false);
});

test("one BACK at a time: surface, then bar, then the player", () => {
  reset({ surface: true });
  back();
  back();
  assert.equal(state.open, true);
  back();
  assert.equal(state.open, false);
  assert.deepEqual(state.calls, ["surface", "surface", "bar", "surface", "bar", "close"]);
});

test("holding BACK after dismissing an episode advance does not leave playback", () => {
  for (const code of [461, 10009]) {
    reset({ surface: true, bar: false });
    back(code);
    assert.equal(back(code, true).defaultPrevented, true);
    assert.deepEqual(state.calls, ["surface"]);
    assert.equal(state.open, true);
    back(code);
    assert.equal(state.open, false, "a fresh press still leaves");
  }
});
