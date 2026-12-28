import {
  bindControllerShortcuts, controllerAction, controllerGlyph, SHORTCUT_HOLD_MS,
  type ControllerAction, type ControllerButton, type GlyphFamily,
} from "./gamepad";
import { editingKey, isTypingTarget, playerKey, sameKey, type PlayerKey } from "./playerSeek";
import type { viewerLocal } from "./viewerLocal";

export type PlayerMode = "web" | "native" | "tv";
const labels = {
  playPause: "Play or pause", seekBack: "Skip back", seekForward: "Skip forward", mute: "Mute or unmute",
  volumeUp: "Volume up", volumeDown: "Volume down", tracks: "Subtitles", info: "Playback settings and audio",
  sources: "Sources", previous: "Previous chapter", next: "Next chapter or episode", episode: "Next episode",
  back10: "Back 10 seconds", forward10: "Forward 10 seconds", none: "No action",
};
export type ShortcutAction = keyof typeof labels;
export type Assignment = { short: ShortcutAction; long: ShortcutAction };
export type Assignments = Record<string, Assignment>;
type Viewer = ReturnType<typeof viewerLocal>;

export function actionLabel(mode: PlayerMode, action: ShortcutAction) {
  if (mode === "native" && action === "info") return "Playback info";
  if (mode === "native" && action === "next") return "Next episode";
  if (mode === "native" && action === "seekBack") return labels.back10;
  if (mode === "native" && action === "seekForward") return labels.forward10;
  return labels[action];
}

const padButtons = ["x", "y", "l1", "r1", "l2", "r2", "start", "select"] as const;
const positions = ["Left face", "Top face", "Left shoulder", "Right shoulder", "Left trigger", "Right trigger", "Start", "Select"];
const padActions: ShortcutAction[] = ["playPause", "seekBack", "seekForward", "info", "sources", "next"];
const directions = {
  ArrowLeft: "seekBack", ArrowRight: "seekForward", ArrowUp: "volumeUp", ArrowDown: "volumeDown",
} as const;

/** The packaged TVs only guarantee the D-pad, OK and Back. OK and Back always retain navigation. */
export function shortcutKeys(mode: PlayerMode, family: GlyphFamily | null = null) {
  const native = mode === "native";
  const keys: Record<string, ShortcutAction> = mode === "tv" ? directions : {
    Space: "playPause", KeyK: "playPause", ArrowLeft: "seekBack", ArrowRight: "seekForward",
    KeyJ: native ? "seekBack" : "back10", KeyL: native ? "seekForward" : "forward10",
    KeyI: "info", KeyN: native ? "next" : "episode",
    ...(!native ? { ArrowUp: "volumeUp", ArrowDown: "volumeDown", KeyM: "mute", KeyT: "tracks" } as const : {}),
  };
  const pad: ShortcutAction[] = native ? padActions : [...padActions, "tracks", "previous"];
  const actions: ShortcutAction[] = native ? pad : [...pad, "mute", "volumeUp", "volumeDown", "back10", "forward10", "episode"];
  const inputs = Object.entries(keys).map(([id, stock]) => ({
    id, stock, pad: false, label: id.replace(/^Key/, "").replace(/^Arrow/, ""), actions,
  }));
  for (const [i, button] of padButtons.entries()) {
    const action = controllerAction(button, "player") as ShortcutAction;
    const glyph = family && family !== "generic" ? controllerGlyph(button, family) : null;
    inputs.push({ id: "pad-" + button, stock: pad.includes(action) ? action : "none", pad: true,
      label: glyph ? glyph.label + " · " + positions[i] : positions[i], actions: pad });
  }
  return inputs;
}

export const conflicts = (pair: Assignment) => pair.short !== "none" && pair.short === pair.long;

function decode(mode: PlayerMode, raw: string | null) {
  const result: Assignments = {};
  if (!raw || raw.length > 4096) return result;
  try {
    const parsed = JSON.parse(raw);
    for (const { id, stock, actions } of shortcutKeys(mode)) {
      const pair = parsed?.[id];
      if (!pair || conflicts(pair) || (pair.short === stock && pair.long === "none")) continue;
      if ([pair.short, pair.long].every(action => action === "none" || actions.includes(action))) {
        result[id] = { short: pair.short, long: pair.long };
      }
    }
  } catch { /* Keep defaults until the viewer explicitly saves a new map. */ }
  return result;
}

/** Separate records for each player and each positively selected adult. Nothing enters account settings. */
export function shortcutRecord(viewer: Viewer, mode: PlayerMode) {
  if (!viewer?.current()) return null;
  const key = viewer.key + "." + mode;
  try {
    let raw = localStorage.getItem(key);
    if (!viewer.current()) return null;
    const current = () => {
      try { return viewer.current() && localStorage.getItem(key) === raw && viewer.current(); }
      catch { return false; }
    };
    return {
      saved: decode(mode, raw), current,
      save(draft: Assignments) {
        if (!current()) return "changed";
        const text = Object.keys(draft).length ? JSON.stringify(draft) : null;
        if (text && Object.keys(decode(mode, text)).length !== Object.keys(draft).length) return "failed";
        try {
          if (text === null) localStorage.removeItem(key);
          else localStorage.setItem(key, text);
          if (!viewer.current() || localStorage.getItem(key) !== text || !viewer.current()) return "failed";
          raw = text;
          return "saved";
        } catch { return "failed"; }
      },
    };
  } catch { return null; }
}

function updateHints(host: HTMLElement, mode: PlayerMode, saved: Assignments) {
  if (!Object.keys(saved).some(id => !id.startsWith("pad-"))) return;
  const controls: [string, string, ShortcutAction[]][] = mode === "native" ? [
    ['[data-native-action="pause"]', "Play or pause", ["playPause"]],
    ['[data-native-action="back10"]', "Back 10 seconds", ["seekBack"]],
    ['[data-native-action="fwd10"]', "Forward 10 seconds", ["seekForward"]],
    ['[data-native-action="next"]', "Next episode", ["next"]],
    ['[data-native-action="info"]', "Playback info", ["info"]],
  ] : [
    ["#pl-play, #pl-bigplay", "Play or pause", ["playPause"]], ["#pl-mute", "Mute or unmute", ["mute"]],
    ["#pl-rew", "Skip back", ["seekBack", "back10"]], ["#pl-ff", "Skip forward", ["seekForward", "forward10"]],
    ["#pl-vol", "Volume", ["volumeUp", "volumeDown"]], ["#pl-next", "Next episode", ["episode"]],
    ["#pl-subs-btn", "Subtitles", ["tracks"]], ["#pl-settings-btn", "Playback settings and audio", ["info"]],
  ];
  controls.push(["#pl-sources", "Sources", ["sources"]]);
  const keys = shortcutKeys(mode).filter(input => !input.pad);
  for (const [selector, title, actions] of controls) {
    const taps: string[] = [], hints: string[] = [];
    for (const { id, stock, label } of keys) {
      const { short, long } = saved[id] ?? { short: stock, long: "none" };
      const name = id.startsWith("Arrow") && mode !== "tv" ? label + " Arrow" : label;
      if (actions.includes(short)) {
        taps.push(id.replace(/^Key/, ""));
        hints.push(name);
      }
      if (actions.includes(long)) hints.push("Hold " + name);
    }
    if (selector === "#pl-subs-btn" && mode === "web") {
      taps.push("C");
      hints.push("C toggles preferred track");
    }
    for (const control of host.querySelectorAll<HTMLElement>(selector)) {
      const hint = hints.length ? " (" + hints.join(" · ") + ")" : "";
      control.setAttribute("data-shortcut-hint", hint);
      control.setAttribute("title", title + hint);
      if (taps.length) control.setAttribute("aria-keyshortcuts", taps.join(" "));
      else control.removeAttribute("aria-keyshortcuts");
    }
  }
}

function interactive(target: EventTarget | null) {
  return target instanceof HTMLElement && !!target.closest?.(
    "button,a,input,textarea,select,[contenteditable],[role=button],[role=slider],[role^=menuitem],[role=dialog],[role=tab],[role=switch]",
  );
}

/** Only overrides enter this path. Stock keyboard repeat, seek previews and controller acceleration stay intact. */
export function mountShortcuts(host: HTMLElement, mode: PlayerMode, viewer: Viewer, available: () => boolean,
  run: (action: ShortcutAction) => void) {
  const record = shortcutRecord(viewer, mode);
  if (!record || !Object.keys(record.saved).length) return;
  const { saved, current } = record;
  updateHints(host, mode, saved);
  let generation = 0;
  let unbind: (() => void) | undefined;
  let pending: { key: PlayerKey; pair: Assignment; at: number; fired: boolean } | undefined;
  const clock = typeof window === "undefined" ? globalThis : window;
  let timer = 0;
  const clear = () => {
    generation++;
    if (timer) clock.clearTimeout(timer);
    timer = 0;
    pending = undefined;
  };
  const safe = () => host.isConnected && !document.hidden && !document.documentElement.querySelector("dialog[open], .profile-picker, [aria-modal=true]:not([hidden])") &&
    !isTypingTarget(document.activeElement) && available() && current();
  const keyboard = () => !interactive(document.activeElement) && safe();
  const onOtherKey = (e: KeyboardEvent) => {
    if (!pending || !sameKey(pending.key, e) || editingKey(e) || e.ctrlKey || e.altKey || e.metaKey || e.shiftKey) clear();
  };
  const release = (e: KeyboardEvent) => {
    const press = pending;
    if (!press || !sameKey(press.key, e)) return;
    clear();
    if (e.defaultPrevented || e.altKey || e.ctrlKey || e.metaKey || e.shiftKey || editingKey(e) ||
        interactive(e.target) || !keyboard()) return;
    e.preventDefault();
    if (press.fired) return;
    const action = press.pair.long !== "none" && performance.now() - press.at >= SHORTCUT_HOLD_MS
      ? press.pair.long : press.pair.short;
    if (action !== "none") run(action);
  };
  document.addEventListener("keydown", onOtherKey, true);
  document.addEventListener("keyup", release);
  const interruptions = ["focusin", "pointerdown", "visibilitychange", "compositionstart"];
  for (const type of interruptions) document.addEventListener(type, clear, true);
  const exits = ["blur", "pagehide", "vortx:profile-changed"];
  for (const type of exits) clock.addEventListener?.(type, clear);
  return {
    cancel: clear,
    canFocus: () => Object.keys(saved).some(id => !id.startsWith("pad-")) && safe(),
    bindPad(target: object) {
      unbind = bindControllerShortcuts(target, (button: ControllerButton) => {
        const pair = saved["pad-" + button];
        if (!pair) return;
        clear();
        const start = generation;
        return {
          short: pair.short === "none" ? undefined : pair.short as ControllerAction,
          long: pair.long === "none" ? undefined : pair.long as ControllerAction,
          current: () => generation === start && safe(),
        };
      });
    },
    key(e: KeyboardEvent, shortcut: string) {
      const id = /^[a-z]$/.test(shortcut) ? "Key" + shortcut.toUpperCase() : shortcut;
      const pair = saved[id];
      if (!pair || id.startsWith("pad-") || !Object.prototype.hasOwnProperty.call(saved, id)) return false;
      // A focused seek slider still owns its stock arrow behavior.
      if (e.target instanceof HTMLElement && e.target.id === "pl-seek" && id.startsWith("Arrow")) return false;
      if (interactive(e.target) || !keyboard()) return true;
      e.preventDefault();
      if (e.repeat || (pending && sameKey(pending.key, e))) return true;
      clear();
      const press = { key: playerKey(e), pair, at: performance.now(), fired: false };
      pending = press;
      if (pair.long !== "none") timer = clock.setTimeout(() => {
        if (pending !== press) return;
        press.fired = true;
        if (keyboard()) run(pair.long);
      }, SHORTCUT_HOLD_MS);
      return true;
    },
    dispose() {
      clear();
      unbind?.();
      document.removeEventListener("keydown", onOtherKey, true);
      document.removeEventListener("keyup", release);
      for (const type of interruptions) document.removeEventListener(type, clear, true);
      for (const type of exits) clock.removeEventListener?.(type, clear);
    },
  };
}
