// Game controllers in the browser build and the TV packages. The Gamepad API has no events for buttons, so
// gamepad.ts is polled once a frame, but only while the Game controller setting is on and a pad is connected:
// with the setting off (the default) nothing here reads input or runs a frame.
//
// Choose, back and move go to the focus layer (tvnav.controllerNavigate), which also works off TV. The player's
// own controller actions (seek, sources, subtitles and audio, chapters) are not handled yet; over the player only
// Back is used.

import { createGamepadPoller, type GamepadPoller, type GlyphFamily } from "./gamepad";
import { isPlayerOpen } from "./player";
import { getSettings, onSettingsChange } from "./settings";
import { controllerNavigate } from "./tvnav";

/** On <html> while the controller moved focus, so the focus ring shows (focus-visible ignores gamepads). */
const FOCUS_CLASS = "controller-focus";

let poller: GamepadPoller | null = null;
let frame = 0;

const enabled = (): boolean => getSettings().controllerEnabled === true;

function step(): void {
  frame = 0;
  if (poller?.poll() && enabled()) schedule();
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
  poller = createGamepadPoller({
    getGamepads: () => navigator.getGamepads(),
    now: () => performance.now(),
    context: () => (isPlayerOpen() ? "player" : "browse"),
    isEnabled: enabled,
    onAction: (event) => {
      if (controllerNavigate(event.action)) document.documentElement.classList.add(FOCUS_CLASS);
    },
  });
  window.addEventListener("gamepadconnected", schedule);
  onSettingsChange(() => schedule());
  document.addEventListener("pointerdown", () => document.documentElement.classList.remove(FOCUS_CLASS), true);
  schedule();
}
