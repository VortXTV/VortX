// Game controllers in the browser build and the TV packages. The Gamepad API has no events for buttons, so
// gamepad.ts is polled once a frame, but only while the Game controller setting is on and a pad is connected:
// with the setting off (the default) nothing here reads input or runs a frame.
//
// The focus layer owns browsing and Back. The mounted player handles its own presses.

import { createGamepadPoller, type ControllerInputEvent, type GamepadPoller, type GlyphFamily } from "./gamepad";
import { nativeGamepadTarget } from "./nativePlayer";
import { handlePlayerGamepad, isPlayerOpen, playerGamepadTarget } from "./player";
import { seasonFilesGamepad } from "./seasonFilesView";
import { getSettings, onSettingsChange } from "./settings";
import { controllerNavigate } from "./tvnav";

/** On <html> while the controller moved focus, so the focus ring shows (focus-visible ignores gamepads). */
const FOCUS_CLASS = "controller-focus";

let poller: GamepadPoller | null = null;
let frame = 0;
let blurred = false;
let pending: ControllerInputEvent | undefined;
const covered = Symbol("covered");
// undefined is browsing, null is a blocked player where only Back works.
function target() {
  const review = seasonFilesGamepad();
  if (review) return review;
  if (!isPlayerOpen() || document.getElementById("player")?.classList.contains("pl-mini")) return undefined;
  if (document.activeElement?.closest("dialog[open], .profile-picker")) return covered;
  return playerGamepadTarget() ?? nativeGamepadTarget();
}
let surface: ReturnType<typeof target>;

const enabled = (): boolean => !blurred && !document.hidden && getSettings().controllerEnabled === true;

function reset(): void {
  poller?.reset();
  pending = undefined;
  surface = undefined;
}

function deliver(): void {
  const event = pending;
  pending = undefined;
  if (!event || !enabled() || surface === covered || target() !== surface) return;
  const handled = surface === undefined || (event.action === "back" && surface !== seasonFilesGamepad())
    ? controllerNavigate(event.action)
    : typeof surface === "function" ? surface(event) : surface && handlePlayerGamepad(event);
  if (handled) document.documentElement.classList.add(FOCUS_CLASS);
  else if (surface) poller?.reset(); // A rejected press cannot start acting later as a repeat.
}

function step(): void {
  frame = 0;
  if (!enabled()) return reset();
  const next = target();
  if (next !== surface) poller?.reset();
  surface = next;
  if (!poller?.poll()) return reset();
  deliver();
  schedule();
}

function schedule(): void {
  if (!frame && enabled()) frame = requestAnimationFrame(step);
}

/** The glyph family of the pad used last, for Settings to name its buttons; null before any pad acted. */
export function connectedControllerFamily(): GlyphFamily | null {
  return poller?.family ?? null;
}

/** Start listening for game controllers. Idempotent; a no-op where the Gamepad API is missing. */
export function initControllerInput(): void {
  if (poller || typeof navigator === "undefined" || typeof navigator.getGamepads !== "function") return;
  blurred = document.hasFocus?.() === false;
  poller = createGamepadPoller({
    getGamepads: () => {
      try { return navigator.getGamepads(); } catch { return []; } // Browser policy may deny access.
    },
    now: () => performance.now(),
    context: () => (surface !== undefined ? "player" : "browse"),
    isEnabled: enabled,
    shortcutTarget: () => surface && surface !== covered ? surface : null,
    onAction: (event) => {
      // Back wins over a simultaneous confirmation. No second button may act through a closing menu.
      if (!pending || event.action === "back") pending = event;
    },
  });
  window.addEventListener("gamepadconnected", schedule);
  window.addEventListener("gamepaddisconnected", reset);
  window.addEventListener("blur", () => { blurred = true; reset(); });
  window.addEventListener("focus", () => { blurred = false; schedule(); });
  document.addEventListener("visibilitychange", () => { reset(); schedule(); });
  onSettingsChange(() => enabled() ? schedule() : reset());
  document.addEventListener("pointerdown", () => document.documentElement.classList.remove(FOCUS_CLASS), true);
  schedule();
}
