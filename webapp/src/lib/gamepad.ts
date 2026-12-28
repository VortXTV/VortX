// One game controller map for every VortX app. The shared data lives in scripts/fixtures/controller-actions-v1.json
// and gamepad.test.mjs replays it against this file; Apple (ControllerActionTable.swift) and Android
// (ControllerActionTable.kt) replay the same file, so a change here lands on every platform at once.
//
// The poller reads the Gamepad API through an injected
// getGamepads, so it runs in Node tests with stand-in pads; controllerInput.ts gives it the real one.

/** A button named by position: a is the bottom face button, b the right, x the left and y the top one. */
export type ControllerButton =
  | "a" | "b" | "x" | "y" | "l1" | "r1" | "l2" | "r2" | "start" | "select" | "up" | "down" | "left" | "right";

export type ControllerAction =
  | "select" | "back" | "moveUp" | "moveDown" | "moveLeft" | "moveRight" | "playPause"
  | "seekBack" | "seekForward" | "previous" | "next" | "sources" | "tracks" | "info";

export type ControllerContext = "browse" | "player";

/** The platform whose own input handling decides which buttons VortX may claim. */
export type ControllerPlatform = "apple" | "apple-tv" | "android" | "web";

export type ControllerRepeat = "none" | "navigation" | "seek";

/** Device-local switch (vortx.web.settings.v1 field controllerEnabled). Off until the viewer turns it on. */
export const CONTROLLER_SETTING_KEY = "vortx.input.controllerEnabled";
export const CONTROLLER_WEB_FIELD = "controllerEnabled";
export const CONTROLLER_SETTING_DEFAULT = false;

export const CONTROLLER_BUTTONS: readonly ControllerButton[] = [
  "a", "b", "x", "y", "l1", "r1", "l2", "r2", "start", "select", "up", "down", "left", "right",
];

export const ACTION_TITLES: Readonly<Record<ControllerAction, string>> = {
  select: "Choose",
  back: "Back",
  moveUp: "Move up",
  moveDown: "Move down",
  moveLeft: "Move left",
  moveRight: "Move right",
  playPause: "Play or pause",
  seekBack: "Skip back",
  seekForward: "Skip forward",
  previous: "Previous chapter or episode",
  next: "Next chapter or episode",
  sources: "Sources",
  tracks: "Subtitles and audio",
  info: "Playback info",
};

const BROWSE_MAP: Partial<Record<ControllerButton, ControllerAction>> = {
  a: "select", b: "back", up: "moveUp", down: "moveDown", left: "moveLeft", right: "moveRight",
};

const PLAYER_MAP: Partial<Record<ControllerButton, ControllerAction>> = {
  ...BROWSE_MAP,
  x: "tracks", y: "sources", l1: "previous", r1: "next", l2: "seekBack", r2: "seekForward", start: "playPause", select: "info",
};

export function controllerAction(button: ControllerButton, context: ControllerContext): ControllerAction | null {
  return (context === "player" ? PLAYER_MAP : BROWSE_MAP)[button] ?? null;
}

export function actionRepeat(action: ControllerAction): ControllerRepeat {
  if (action === "seekBack" || action === "seekForward") return "seek";
  if (action === "moveUp" || action === "moveDown" || action === "moveLeft" || action === "moveRight") return "navigation";
  return "none";
}

const isDirection = (button: ControllerButton): boolean => button === "up" || button === "down" || button === "left" || button === "right";

/** True when the platform already handles this button, so VortX must leave it alone there. */
export function systemOwns(button: ControllerButton, platform: ControllerPlatform): boolean {
  return (platform === "apple-tv" || platform === "android") && (button === "a" || button === "b" || isDirection(button));
}

export function systemOwnsStick(platform: ControllerPlatform): boolean {
  return platform === "apple-tv" || platform === "android";
}

/** A held button acts once at 0 ms, then again at delayMs and every intervalMs after that. */
export interface RepeatSchedule {
  readonly delayMs: number;
  readonly intervalMs: number;
}

export const NAVIGATION_REPEAT: RepeatSchedule = { delayMs: 400, intervalMs: 150 };
export const SEEK_REPEAT: RepeatSchedule = { delayMs: 400, intervalMs: 400 };

/** Hold times in (afterMs, throughMs] at which a held button acts. */
export function repeatTimes(schedule: RepeatSchedule, afterMs: number, throughMs: number): number[] {
  const out: number[] = [];
  if (afterMs < 0 && throughMs >= 0) out.push(0);
  const { delayMs, intervalMs } = schedule;
  if (intervalMs <= 0 || throughMs < delayMs) return out;
  const first = afterMs < delayMs ? 0 : Math.floor((afterMs - delayMs) / intervalMs) + 1;
  const last = Math.floor((throughMs - delayMs) / intervalMs);
  for (let k = first; k <= last; k++) out.push(delayMs + k * intervalMs);
  return out;
}

/** The first hold time after afterMs at which the button acts again. */
export function nextRepeat(schedule: RepeatSchedule, afterMs: number): number {
  const { delayMs, intervalMs } = schedule;
  if (afterMs < delayMs || intervalMs <= 0) return Math.max(delayMs, 0);
  return delayMs + (Math.floor((afterMs - delayMs) / intervalMs) + 1) * intervalMs;
}

/** Holding a trigger seeks further the longer it is held. The step is the viewer's own seek step setting. */
export const SEEK_TIERS: readonly { heldMs: number; multiplier: number }[] = [
  { heldMs: 0, multiplier: 1 },
  { heldMs: 2000, multiplier: 3 },
  { heldMs: 5000, multiplier: 6 },
  { heldMs: 9000, multiplier: 12 },
];

export function seekMultiplier(heldMs: number): number {
  let multiplier = 1;
  for (const tier of SEEK_TIERS) if (tier.heldMs <= heldMs) multiplier = tier.multiplier;
  return multiplier;
}

/** The multiplier of every seek due in (afterMs, throughMs] of holding. */
export function seekEmissions(afterMs: number, throughMs: number): number[] {
  return repeatTimes(SEEK_REPEAT, afterMs, throughMs).map(seekMultiplier);
}

export function seekSeconds(stepSeconds: number, heldMs: number): number {
  if (!Number.isFinite(stepSeconds) || stepSeconds <= 0) return 0;
  return stepSeconds * seekMultiplier(heldMs);
}

export const TRIGGER_PRESS_AT = 0.5;
export const TRIGGER_RELEASE_AT = 0.3;
export const STICK_PRESS_AT = 0.6;
export const STICK_RELEASE_AT = 0.35;

/** Turns an analogue value into presses, with a gap between the press and release points so a trigger
 *  resting near one point never flickers. */
export class AnalogGate {
  pressed = false;
  private readonly pressAt: number;
  private readonly releaseAt: number;

  constructor(pressAt = TRIGGER_PRESS_AT, releaseAt = TRIGGER_RELEASE_AT) {
    this.pressAt = pressAt;
    this.releaseAt = releaseAt;
  }

  update(value: number): "press" | "release" | null {
    const reading = Number.isFinite(value) ? value : 0;
    if (this.pressed && reading <= this.releaseAt) {
      this.pressed = false;
      return "release";
    }
    if (!this.pressed && reading >= this.pressAt) {
      this.pressed = true;
      return "press";
    }
    return null;
  }
}

export type ShoulderTarget = { kind: "chapter"; seconds: number } | { kind: "episode" } | { kind: "none" };

export const SHOULDER_RESTART_AFTER_SECONDS = 3;
/** A seek lands a little before a chapter mark on a keyframe; within this slack it counts as that chapter. */
export const SHOULDER_LANDING_SLACK_SECONDS = 1;

/** Sorted, without repeats or values that are not times, starting at 0. */
export function normaliseChapters(chapters: readonly number[]): number[] {
  const marks = [...new Set(chapters.filter((c) => Number.isFinite(c) && c >= 0))].sort((a, b) => a - b);
  if (!marks.length) return [];
  return marks[0] > 0 ? [0, ...marks] : marks;
}

/** L1 and R1. With two or more chapters they move between chapters like a disc player: previous restarts the
 *  current chapter when more than three seconds into it. From the first or last chapter, and without chapters,
 *  they go to the previous or next episode. Live streams have neither. */
export function resolveShoulder(input: {
  direction: "previous" | "next";
  position: number;
  chapters: readonly number[];
  hasPreviousEpisode: boolean;
  hasNextEpisode: boolean;
  live: boolean;
}): ShoulderTarget {
  if (input.live) return { kind: "none" };
  const marks = normaliseChapters(input.chapters);
  const at = Number.isFinite(input.position) ? Math.max(input.position, 0) : 0;
  if (input.direction === "next") {
    const start = marks.length >= 2 ? marks.find((m) => m > at + SHOULDER_LANDING_SLACK_SECONDS) : undefined;
    if (start !== undefined) return { kind: "chapter", seconds: start };
    return input.hasNextEpisode ? { kind: "episode" } : { kind: "none" };
  }
  if (marks.length >= 2) {
    let current = 0;
    marks.forEach((m, i) => { if (m <= at + SHOULDER_LANDING_SLACK_SECONDS) current = i; });
    if (at - marks[current] > SHOULDER_RESTART_AFTER_SECONDS) return { kind: "chapter", seconds: marks[current] };
    if (current > 0) return { kind: "chapter", seconds: marks[current - 1] };
  }
  return input.hasPreviousEpisode ? { kind: "episode" } : { kind: "none" };
}

export interface ControllerInputEvent {
  atMs: number;
  action: ControllerAction;
  button: ControllerButton;
  /** For a seek, how many seek steps this event jumps. Always 1 for every other action. */
  multiplier: number;
  repeat: boolean;
}

export const SHORTCUT_HOLD_MS = 500;

type PadShortcut = {
  short?: ControllerAction;
  long?: ControllerAction;
  current: () => boolean;
};
type PadLookup = (button: ControllerButton) => PadShortcut | undefined;
const shortcuts = new WeakMap<object, PadLookup>();

/** The active stage or native handler is already the input layer's per-file identity. */
export function bindControllerShortcuts(target: object, lookup: PadLookup) {
  shortcuts.set(target, lookup);
  return () => shortcuts.delete(target);
}

interface Held {
  button: ControllerButton;
  action: ControllerAction;
  pressedAtMs: number;
  lastHeldMs: number;
}

const STICK = "stick";
const SOURCE_ORDER: readonly string[] = [...CONTROLLER_BUTTONS, STICK];

function along(direction: ControllerButton, x: number, y: number): number {
  switch (direction) {
    case "right": return x;
    case "left": return -x;
    case "down": return y;
    case "up": return -y;
    default: return 0;
  }
}

/** Raw controller input in, table actions out. Times are milliseconds from any fixed origin. The owner calls
 *  tick() at nextRepeatMs (or later) so held buttons repeat; repeats due at one tick are joined into one event. */
export class ControllerInputState {
  readonly platform: ControllerPlatform;
  private ctx: ControllerContext;
  /** Held inputs by source: a button, or "stick" for the left stick. */
  private readonly held = new Map<string, Held>();
  private readonly triggers: Partial<Record<ControllerButton, AnalogGate>> = { l2: new AnalogGate(), r2: new AnalogGate() };
  private stickDirection: ControllerButton | null = null;

  private readonly lookup?: PadLookup;
  private pending?: { button: ControllerButton; at: number; mapping: PadShortcut };

  constructor(platform: ControllerPlatform, context: ControllerContext, lookup?: PadLookup) {
    this.lookup = lookup;
    this.platform = platform;
    this.ctx = context;
  }

  get context(): ControllerContext {
    return this.ctx;
  }

  /** A new screen lets go of every held button. A trigger still squeezed must be let go before it acts again. */
  setContext(next: ControllerContext): void {
    this.ctx = next;
    this.suppressHeld();
    this.stickDirection = null;
  }

  /** Remember the physical positions sampled on entry without repeating them into a new surface. */
  suppressHeld(): void {
    this.held.clear();
    this.pending = undefined;
  }

  cancelShortcut(button?: ControllerButton): void {
    if (!button || this.pending?.button === button) this.pending = undefined;
  }

  private finishShortcut(atMs: number): ControllerInputEvent[] {
    const press = this.pending;
    this.pending = undefined;
    if (!press || !press.mapping.current()) return [];
    const action = atMs - press.at >= SHORTCUT_HOLD_MS ? press.mapping.long : press.mapping.short;
    return action ? [{ atMs, action, button: press.button, multiplier: 1, repeat: false }] : [];
  }

  press(button: ControllerButton, atMs: number): ControllerInputEvent[] {
    if (systemOwns(button, this.platform)) return [];
    if (this.pending?.button === button) return [];
    this.cancelShortcut();
    const mapping = this.ctx === "player" ? this.lookup?.(button) : undefined;
    if (mapping) {
      if (!mapping.current()) return [];
      if (mapping.long) this.pending = { button, at: atMs, mapping };
      else if (mapping.short) return [{ atMs, action: mapping.short, button, multiplier: 1, repeat: false }];
      return [];
    }
    return this.begin(button, button, atMs);
  }

  release(button: ControllerButton, atMs: number): ControllerInputEvent[] {
    if (this.pending?.button === button) return this.finishShortcut(atMs);
    this.held.delete(button);
    return [];
  }

  /** An analogue trigger value from 0 to 1. Only l2 and r2 are analogue. */
  analog(button: ControllerButton, value: number, atMs: number): ControllerInputEvent[] {
    const gate = this.triggers[button];
    if (!gate) return [];
    const edge = gate.update(value);
    if (edge === "press") return this.press(button, atMs);
    if (edge === "release") return this.release(button, atMs);
    return [];
  }

  /** The left stick, x to the right and y downwards, each from -1 to 1. It acts as the D-pad. */
  stick(x: number, y: number, atMs: number): ControllerInputEvent[] {
    if (systemOwnsStick(this.platform)) return [];
    const sx = Number.isFinite(x) ? x : 0;
    const sy = Number.isFinite(y) ? y : 0;
    if (this.stickDirection) {
      if (along(this.stickDirection, sx, sy) > STICK_RELEASE_AT) return [];
      this.stickDirection = null;
      this.held.delete(STICK);
    }
    if (Math.max(Math.abs(sx), Math.abs(sy)) < STICK_PRESS_AT) return [];
    const direction: ControllerButton = Math.abs(sx) > Math.abs(sy) ? (sx > 0 ? "right" : "left") : (sy > 0 ? "down" : "up");
    this.stickDirection = direction;
    return this.begin(STICK, direction, atMs);
  }

  tick(atMs: number): ControllerInputEvent[] {
    const out = this.pending && atMs - this.pending.at >= SHORTCUT_HOLD_MS ? this.finishShortcut(atMs) : [];
    for (const source of SOURCE_ORDER) {
      const entry = this.held.get(source);
      if (!entry) continue;
      const repeat = actionRepeat(entry.action);
      if (repeat === "none") continue;
      const heldMs = atMs - entry.pressedAtMs;
      const due = repeatTimes(repeat === "seek" ? SEEK_REPEAT : NAVIGATION_REPEAT, entry.lastHeldMs, heldMs);
      if (!due.length) continue;
      const multiplier = repeat === "seek" ? due.reduce((sum, t) => sum + seekMultiplier(t), 0) : 1;
      this.held.set(source, { ...entry, lastHeldMs: due[due.length - 1] });
      out.push({ atMs, action: entry.action, button: entry.button, multiplier, repeat: true });
    }
    return out;
  }

  /** When the soonest held button is due to act again, or null when nothing held repeats. */
  get nextRepeatMs(): number | null {
    let soonest: number | null = this.pending ? this.pending.at + SHORTCUT_HOLD_MS : null;
    for (const entry of this.held.values()) {
      const repeat = actionRepeat(entry.action);
      if (repeat === "none") continue;
      const at = entry.pressedAtMs + nextRepeat(repeat === "seek" ? SEEK_REPEAT : NAVIGATION_REPEAT, entry.lastHeldMs);
      if (soonest === null || at < soonest) soonest = at;
    }
    return soonest;
  }

  private begin(source: string, button: ControllerButton, atMs: number): ControllerInputEvent[] {
    if (this.held.has(source)) return [];
    const action = controllerAction(button, this.ctx);
    if (!action) return [];
    this.held.set(source, { button, action, pressedAtMs: atMs, lastHeldMs: 0 });
    return [{ atMs, action, button, multiplier: 1, repeat: false }];
  }
}

// ---- Glyphs: what is printed on each button of the connected pad ----

export type GlyphFamily = "xbox" | "dualsense" | "dualshock" | "nintendo" | "generic";

/** What is printed on a button (label) and what a screen reader says (spoken). */
export interface ControllerGlyph {
  label: string;
  spoken: string;
}

const face = (label: string): ControllerGlyph => ({ label, spoken: `${label} button` });

const DIRECTION_GLYPHS: Partial<Record<ControllerButton, ControllerGlyph>> = {
  up: { label: "Up", spoken: "D-pad up" },
  down: { label: "Down", spoken: "D-pad down" },
  left: { label: "Left", spoken: "D-pad left" },
  right: { label: "Right", spoken: "D-pad right" },
};

const PLAYSTATION: Partial<Record<ControllerButton, ControllerGlyph>> = {
  a: face("Cross"), b: face("Circle"), x: face("Square"), y: face("Triangle"),
  l1: face("L1"), r1: face("R1"), l2: face("L2"), r2: face("R2"), start: face("Options"),
};

const FAMILY_GLYPHS: Record<GlyphFamily, Partial<Record<ControllerButton, ControllerGlyph>>> = {
  xbox: {
    a: face("A"), b: face("B"), x: face("X"), y: face("Y"),
    l1: { label: "LB", spoken: "Left bumper" }, r1: { label: "RB", spoken: "Right bumper" },
    l2: { label: "LT", spoken: "Left trigger" }, r2: { label: "RT", spoken: "Right trigger" },
    start: face("Menu"), select: face("View"),
  },
  dualsense: { ...PLAYSTATION, select: face("Create") },
  dualshock: { ...PLAYSTATION, select: face("Share") },
  nintendo: {
    a: face("B"), b: face("A"), x: face("Y"), y: face("X"),
    l1: face("L"), r1: face("R"), l2: face("ZL"), r2: face("ZR"),
    start: { label: "+", spoken: "Plus button" }, select: { label: "-", spoken: "Minus button" },
  },
  generic: {
    a: face("A"), b: face("B"), x: face("X"), y: face("Y"),
    l1: face("L1"), r1: face("R1"), l2: face("L2"), r2: face("R2"), start: face("Start"), select: face("Select"),
  },
};

export function controllerGlyph(button: ControllerButton, family: GlyphFamily): ControllerGlyph {
  return DIRECTION_GLYPHS[button] ?? FAMILY_GLYPHS[family][button] ?? face(button.toUpperCase());
}

const MICROSOFT = 0x045e;
const SONY = 0x054c;
const NINTENDO = 0x057e;
const DUALSENSE_PRODUCTS = new Set([0x0ce6, 0x0df2]);

/** The family for a USB vendor and product id, or null for a vendor VortX has no glyphs for. */
function familyForUsb(vendor: number, product: number): GlyphFamily | null {
  if (vendor === MICROSOFT) return "xbox";
  if (vendor === SONY) return DUALSENSE_PRODUCTS.has(product) ? "dualsense" : "dualshock";
  if (vendor === NINTENDO) return "nintendo";
  return null;
}

/** The family for a Gamepad.id: the USB ids Chromium ("Vendor: 045e Product: 0b13") or Firefox and Safari
 *  ("45e-b13-Name") put in it first, then the name. */
export function glyphFamilyForGamepadId(id: string): GlyphFamily {
  const ids = /Vendor:\s*([0-9a-f]{1,4})\s+Product:\s*([0-9a-f]{1,4})/i.exec(id) ?? /^([0-9a-f]{1,4})-([0-9a-f]{1,4})-/i.exec(id);
  if (ids) {
    const family = familyForUsb(parseInt(ids[1], 16), parseInt(ids[2], 16));
    if (family) return family;
  }
  if (/xbox|xinput/i.test(id)) return "xbox";
  if (/dualsense/i.test(id)) return "dualsense";
  if (/dualshock|playstation/i.test(id)) return "dualshock";
  if (/nintendo|switch|joy-con|pro controller/i.test(id)) return "nintendo";
  return "generic";
}

/** The Settings row's description, with the button names printed on the connected pad. */
export function controllerSettingDescription(family: GlyphFamily | null): string {
  const pad = family ?? "generic";
  const key = (button: ControllerButton) => controllerGlyph(button, pad).label;
  return `Move around VortX with a gamepad. The D-pad or left stick moves, ${key("a")} chooses and ${key("b")} goes back. ` +
    `In the web player, ${key("start")} plays or pauses, ${key("x")} opens subtitles and ${key("select")} opens settings and audio. ` +
    `Where available, ${key("y")} returns to sources, ${key("l2")}/${key("r2")} seek and ${key("l1")}/${key("r1")} change chapters. ` +
    `${key("r1")} can also start the next episode after the last chapter or when there are no chapters.`;
}

// ---- The Gamepad API ----

/** W3C standard mapping: buttons by index. 16 (the home button) belongs to the system. */
export const STANDARD_BUTTONS: Readonly<Record<number, ControllerButton>> = {
  0: "a", 1: "b", 2: "x", 3: "y", 4: "l1", 5: "r1", 6: "l2", 7: "r2", 8: "select", 9: "start",
  12: "up", 13: "down", 14: "left", 15: "right",
};
const ANALOG_BUTTONS = new Set<ControllerButton>(["l2", "r2"]);

/** The parts of Gamepad the poller reads, so tests can pass plain objects. */
export interface GamepadLike {
  readonly index: number;
  readonly id: string;
  readonly mapping: string;
  readonly connected: boolean;
  readonly buttons: ReadonlyArray<{ readonly pressed: boolean; readonly value: number }>;
  readonly axes: ReadonlyArray<number>;
}

export interface GamepadPollerOptions {
  getGamepads: () => ReadonlyArray<GamepadLike | null>;
  now: () => number;
  context: () => ControllerContext;
  isEnabled: () => boolean;
  onAction: (event: ControllerInputEvent) => void;
  platform?: ControllerPlatform;
  shortcutTarget?: () => object | null | undefined;
}

export interface GamepadPoller {
  reset(): void;
  /** Read every pad once and deliver what changed. True while a usable pad is connected. */
  poll(): boolean;
  /** The glyph family of the pad used last, or null before any pad was seen. */
  readonly family: GlyphFamily | null;
}

interface PadState {
  target?: object | null;
  id: string;
  input: ControllerInputState;
  down: Set<ControllerButton>;
}

/** Only pads in the standard mapping are read: any other layout puts buttons at indexes VortX cannot know. */
export function createGamepadPoller(options: GamepadPollerOptions): GamepadPoller {
  const platform = options.platform ?? "web";
  const pads = new Map<number, PadState>();
  let family: GlyphFamily | null = null;

  function read(pad: GamepadLike, state: PadState, at: number): ControllerInputEvent[] {
    const events: ControllerInputEvent[] = [];
    for (const [index, button] of Object.entries(STANDARD_BUTTONS)) {
      const raw = pad.buttons[Number(index)];
      if (!raw) {
        // Lost samples cannot authorize a delayed press. Retain the latch until a real release.
        state.input.cancelShortcut(button);
        continue;
      }
      if (ANALOG_BUTTONS.has(button)) {
        const value = typeof raw.value === "number" && Number.isFinite(raw.value) ? raw.value : raw.pressed ? 1 : 0;
        events.push(...state.input.analog(button, value, at));
        continue;
      }
      if (raw.pressed && !state.down.has(button)) {
        state.down.add(button);
        events.push(...state.input.press(button, at));
      } else if (!raw.pressed && state.down.has(button)) {
        state.down.delete(button);
        events.push(...state.input.release(button, at));
      }
    }
    events.push(...state.input.stick(pad.axes[0] ?? 0, pad.axes[1] ?? 0, at));
    return events;
  }

  return {
    reset() {
      pads.clear();
    },
    get family() {
      return family;
    },
    poll() {
      const connected = Array.from(options.getGamepads() ?? []).filter(
        (pad): pad is GamepadLike => !!pad && pad.connected && pad.mapping === "standard",
      );
      for (const index of [...pads.keys()]) if (!connected.some((pad) => pad.index === index)) pads.delete(index);
      if (!options.isEnabled()) {
        pads.clear();
        return connected.length > 0;
      }
      const at = options.now();
      const context = options.context();
      const target = context === "player" ? options.shortcutTarget?.() : undefined;
      let interrupted = false;
      for (const pad of connected) {
        let state = pads.get(pad.index);
        if (!state || state.input.context !== context || state.target !== target || state.id !== pad.id) {
          state = { target, id: pad.id, input: new ControllerInputState(platform, context, target ? shortcuts.get(target) : undefined), down: new Set() };
          // Seed digital buttons, analogue trigger gates and the stick before accepting a fresh press.
          read(pad, state, at);
          state.input.suppressHeld();
          pads.set(pad.index, state);
          continue;
        }
        const events = [...read(pad, state, at), ...state.input.tick(at)];
        if (events.length) {
          family = glyphFamilyForGamepadId(pad.id);
          interrupted = true;
        }
        for (const event of events) options.onAction(event);
      }
      // A simultaneous Back, navigation or another pad's input cannot leave a deferred tap behind.
      if (interrupted) for (const state of pads.values()) state.input.cancelShortcut();
      return connected.length > 0;
    },
  };
}
