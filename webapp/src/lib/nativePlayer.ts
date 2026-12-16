import { el, escapeHtml } from "./dom";
import { captureProgressAdmission, cwPosition, recordProgress } from "./store";
import {
  nativePlaybackActive,
  nativeStatus,
  onNativeProgress,
  playTorrent,
  seekNative,
  setNativePaused,
  stopTorrent,
  torrentFile,
  type EpisodeFile,
  type NativeProgress,
} from "./desktop";
import type { ControllerInputEvent } from "./gamepad";
import type { Stream } from "./types";
import { setLabel, setText } from "./domText";
import { editingKey, isTypingTarget, playerKey, playerShortcuts, sameKey, type PlayerKey } from "./playerSeek";
import { getSettings, onSettingsChange, updateSettings } from "./settings";
import {
  TIME_LABEL_COPY,
  clockLabel,
  clockStyleFor,
  deviceLocalTime,
  formatMediaTime,
  nextTimeLabelMode,
  timeLabel,
  type ClockStyle,
} from "./playerTimeLabel";

// The desktop shell's native player chrome. mpv draws the video; this overlay (the same #player host the
// in-page player uses) carries Back, pause/resume, seek and a status line, and records Continue Watching
// progress from the shell's position reports with the same rules as the in-page player. Like the in-page player
// it shows the position with a time label that cycles Total, Time left and Ends at, an optional clock, and hides
// after a few seconds of playback until a key or the pointer moves.

interface NativeItem {
  id: string;
  type: string;
  name: string;
  poster?: string;
  resumeId?: string;
}

export interface NativePlayOptions {
  item?: NativeItem;
  startSeconds?: number;
  canControl?: () => boolean;
  checkedEpisode?: EpisodeFile;
  onNextEpisode?: (isCurrent: () => boolean) => void;
}

const SEEK_STEP_SECONDS = 10;
const STATUS_POLL_MS = 2000;
/** Passing this fraction counts as finished, matching the in-page player's Continue Watching rule. */
const FINISHED_FRACTION = 0.95;
const HIDE_AFTER_MS = 3000;
/** The Ends at time and the clock move with the wall clock, so they are redrawn this often while shown. */
const CLOCK_TICK_MS = 1000;
/** The overlay parts that hide during playback. The status line never hides: it carries errors. */
const CHROME_SELECTOR = ".player-close, .player-title, .native-transport";
// Inline because the player styles are shared with other work tonight; the label button keeps the chip look of
// the other transport buttons.
const TIME_TEXT_STYLE = "align-self:center;padding:0 0.5rem;font-variant-numeric:tabular-nums;white-space:nowrap";

let session = 0;
let paused = false;
let unlisten: (() => void) | null = null;
let statusTimer: ReturnType<typeof setInterval> | null = null;
let keyHandler: ((event: KeyboardEvent) => void) | null = null;
let offKeySeek: (() => void) | null = null;
let wiredHost: HTMLElement | null = null;
let gamepadHandler: ((event: ControllerInputEvent) => boolean) | null = null;

/** A different handler for every started file, even when the same overlay is reused. */
export function nativeGamepadTarget() {
  return gamepadHandler;
}

/** The shell's last position report, in seconds (it reports no speed, so Ends at assumes normal speed). */
let position: { seconds: number; duration: number } | null = null;
let clockStyle: ClockStyle | null = null;
let clockTimer: ReturnType<typeof setInterval> | null = null;
let hideTimer: ReturnType<typeof setTimeout> | null = null;
/** True once playback has started, so the overlay may hide itself. */
let autoHide = false;
let offSettings: (() => void) | null = null;
let revealHandler: (() => void) | null = null;

function render(host: HTMLElement, title: string, hasNextEpisode: boolean): void {
  host.innerHTML = `
    <button class="player-close" data-native-action="close" aria-label="Back" aria-keyshortcuts="Escape" title="Back (Escape)">Back</button>
    <div class="player-title">${escapeHtml(title)}</div>
    <div class="native-transport">
      <button data-native-action="back10" aria-label="Back ${SEEK_STEP_SECONDS} seconds" aria-keyshortcuts="ArrowLeft J" title="Back ${SEEK_STEP_SECONDS} seconds (Left Arrow/J)">-${SEEK_STEP_SECONDS}s</button>
      <button data-native-action="pause" aria-label="Pause" aria-keyshortcuts="Space K" title="Play/pause (Space/K)">Pause</button>
      <button data-native-action="fwd10" aria-label="Forward ${SEEK_STEP_SECONDS} seconds" aria-keyshortcuts="ArrowRight L" title="Forward ${SEEK_STEP_SECONDS} seconds (Right Arrow/L)">+${SEEK_STEP_SECONDS}s</button>
      ${hasNextEpisode ? `<button data-native-action="next" aria-label="Next episode" aria-keyshortcuts="N" title="Next episode (N)">Next episode</button>` : ""}
      <span style="${TIME_TEXT_STYLE}"><span data-native-position>0:00</span> /</span>
      <button type="button" data-native-action="time-label" title="${escapeHtml(TIME_LABEL_COPY.LABEL_HINT)}">0:00</button>
      <span data-native-clock role="timer" aria-live="off" style="${TIME_TEXT_STYLE}" hidden></span>
    </div>
    <p class="player-error" data-native-status></p>`;
}

function setStatus(host: HTMLElement, text: string): void {
  const node = host.querySelector<HTMLElement>("[data-native-status]");
  if (node) node.textContent = text;
}

function renderTime(host: HTMLElement): void {
  const positionNode = host.querySelector<HTMLElement>("[data-native-position]");
  const labelNode = host.querySelector<HTMLElement>('[data-native-action="time-label"]');
  if (positionNode) setText(positionNode, formatMediaTime(position?.seconds ?? 0));
  if (!labelNode) return;
  const label = timeLabel(
    {
      mode: getSettings().timeLabelMode,
      positionSeconds: position?.seconds,
      durationSeconds: position?.duration,
      rate: 1,
      nowMs: Date.now(),
    },
    clockStyle ?? clockStyleFor(),
    deviceLocalTime,
  );
  // Written only on a change, so a screen reader does not read the focused label out again on every report.
  setText(labelNode, label?.text ?? "0:00");
  setLabel(labelNode, label?.accessibility ?? null);
}

function renderClock(host: HTMLElement): void {
  const node = host.querySelector<HTMLElement>("[data-native-clock]");
  if (!node) return;
  const on = getSettings().showClock;
  node.hidden = !on;
  if (!on) return;
  const clock = clockLabel(Date.now(), clockStyle ?? clockStyleFor(), deviceLocalTime);
  // Redrawn every second, but written only when the minute changes.
  setText(node, clock.text);
  setLabel(node, clock.accessibility);
}

/** While Ends at or the clock shows, redraw them every second (the shell stops reporting while paused). */
function scheduleClock(host: HTMLElement): void {
  if (clockTimer !== null) clearInterval(clockTimer);
  clockTimer = null;
  const s = getSettings();
  if (s.timeLabelMode !== "endsAt" && !s.showClock) return;
  clockTimer = setInterval(() => {
    renderTime(host);
    renderClock(host);
  }, CLOCK_TICK_MS);
}

function setChromeHidden(host: HTMLElement, hidden: boolean): void {
  host.querySelectorAll<HTMLElement>(CHROME_SELECTOR).forEach((node) => {
    node.style.opacity = hidden ? "0" : "";
    node.style.pointerEvents = hidden ? "none" : "";
  });
}

/** Show the overlay and, while playing with nothing to report, start the wait before it hides again. */
function revealChrome(host: HTMLElement): void {
  setChromeHidden(host, false);
  if (hideTimer !== null) clearTimeout(hideTimer);
  hideTimer = null;
  const status = host.querySelector<HTMLElement>("[data-native-status]")?.textContent ?? "";
  if (!autoHide || paused || status) return;
  hideTimer = setTimeout(() => {
    hideTimer = null;
    setChromeHidden(host, true);
  }, HIDE_AFTER_MS);
}

function removeKeyHandler(): void {
  offKeySeek?.();
  offKeySeek = null;
  if (keyHandler) document.removeEventListener("keydown", keyHandler, true);
  keyHandler = null;
}

function teardown(): void {
  gamepadHandler = null;
  unlisten?.();
  unlisten = null;
  if (statusTimer !== null) clearInterval(statusTimer);
  statusTimer = null;
  removeKeyHandler();
  if (clockTimer !== null) clearInterval(clockTimer);
  clockTimer = null;
  if (hideTimer !== null) clearTimeout(hideTimer);
  hideTimer = null;
  offSettings?.();
  offSettings = null;
  if (wiredHost) {
    wiredHost.onclick = null;
    if (revealHandler) {
      wiredHost.removeEventListener("pointermove", revealHandler);
      wiredHost.removeEventListener("pointerdown", revealHandler);
    }
    // An overlay left on screen (a failed start, a stopped session) must show its Back button.
    setChromeHidden(wiredHost, false);
  }
  revealHandler = null;
  wiredHost = null;
  autoHide = false;
  position = null;
  paused = false;
}

/** End the native session without touching the overlay, for the in-page player taking over the same host.
 *  Synchronous so the caller stays inside the click's user-activation window. */
export function releaseNative(): void {
  ++session;
  teardown();
  void stopTorrent();
}

/** Close the native session and hide the overlay. */
export async function closeNative(): Promise<void> {
  ++session;
  teardown();
  // The shared host can belong to a web player as soon as stop is queued.
  const host = el("player");
  if (host) {
    host.innerHTML = "";
    host.classList.add("hidden");
    host.setAttribute("aria-hidden", "true");
  }
  await stopTorrent();
}

async function togglePause(host: HTMLElement): Promise<void> {
  const mine = session;
  paused = !paused;
  await setNativePaused(paused);
  if (mine !== session) return;
  const button = host.querySelector<HTMLButtonElement>('[data-native-action="pause"]');
  if (button) {
    button.textContent = paused ? "Play" : "Pause";
    button.setAttribute("aria-label", `${paused ? "Play" : "Pause"} (Space/K)`);
  }
  revealChrome(host); // paused, the overlay stays; playing again, the wait before it hides starts again
}

function isNativeControlTarget(target: EventTarget | null): boolean {
  return target instanceof HTMLElement && typeof target.matches === "function" &&
    target.matches("button, a, [role=button], input[type=range]");
}

/** A session that stopped on screen keeps one working control: Back, which closes the player. */
function wireBackOnly(host: HTMLElement): void {
  const mine = session;
  wiredHost = host;
  host.onclick = (event) => {
    if (mine !== session) return;
    const action = (event.target as HTMLElement | null)?.closest<HTMLElement>("[data-native-action]")?.dataset
      .nativeAction;
    if (action === "close") void closeNative();
  };
}

function wireControls(host: HTMLElement, mine: number, current: () => boolean, onNextEpisode?: () => void): void {
  wiredHost = host;
  host.onclick = (event) => {
    if (mine !== session) return;
    const action = (event.target as HTMLElement | null)?.closest<HTMLElement>("[data-native-action]")?.dataset
      .nativeAction;
    if (action === "close") void closeNative();
    else if (action === "pause") void togglePause(host);
    else if (action === "back10") void seekNative(-SEEK_STEP_SECONDS);
    else if (action === "fwd10") void seekNative(SEEK_STEP_SECONDS);
    else if (action === "next") onNextEpisode?.();
    else if (action === "time-label") updateSettings({ timeLabelMode: nextTimeLabelMode(getSettings().timeLabelMode) });
  };
  const reveal = () => {
    if (mine === session) revealChrome(host);
  };
  revealHandler = reveal;
  host.addEventListener("pointermove", reveal);
  host.addEventListener("pointerdown", reveal);
  offSettings = onSettingsChange(() => {
    if (mine !== session) return;
    renderTime(host);
    renderClock(host);
    scheduleClock(host);
  });
  // The native bridge takes relative deltas. Submit the entire hold in one call on release.
  const keyboardShortcutKey = playerShortcuts();
  const discrete = new Set(["Space", "k", "KeyK", "n", "KeyN"]);
  let pending: { key: PlayerKey; seconds: number } | null = null;
  const cancel = () => { pending = null; };
  const allowed = (e: KeyboardEvent) => mine === session && current() && host.isConnected &&
    !host.classList.contains("hidden") && !document.hidden && !isNativeControlTarget(e.target);
  const modified = (e: KeyboardEvent) => e.altKey || e.ctrlKey || e.metaKey || e.shiftKey;
  const seek = (event: KeyboardEvent, delta: number): boolean => {
    if (event.repeat) {
      if (!pending || !sameKey(pending.key, event)) return false;
      pending.seconds += delta;
    } else pending = { key: playerKey(event), seconds: delta };
    return true;
  };
  const release = (event: KeyboardEvent) => {
    if (!pending || !sameKey(pending.key, event)) return;
    const { seconds } = pending;
    cancel();
    if (allowed(event) && !event.defaultPrevented && !editingKey(event) && !modified(event)) void seekNative(seconds);
  };
  document.addEventListener("keyup", release);
  document.addEventListener("focusin", cancel);
  document.addEventListener("visibilitychange", cancel);
  globalThis.addEventListener?.("blur", cancel);
  globalThis.addEventListener?.("pagehide", cancel);
  offKeySeek = () => {
    cancel();
    document.removeEventListener("keyup", release);
    document.removeEventListener("focusin", cancel);
    document.removeEventListener("visibilitychange", cancel);
    globalThis.removeEventListener?.("blur", cancel);
    globalThis.removeEventListener?.("pagehide", cancel);
  };
  keyHandler = (event: KeyboardEvent) => {
    if (mine !== session || event.defaultPrevented) return;
    const isEscape = event.key === "Escape" || event.code === "Escape";
    if (editingKey(event)) {
      if (isEscape) event.stopImmediatePropagation();
      return;
    }
    revealChrome(host);
    if (modified(event) || (!isEscape && !allowed(event))) return;
    const shortcut = keyboardShortcutKey(event);
    if (event.repeat && discrete.has(shortcut)) return;
    let handled = true;
    switch (shortcut) {
      case "Escape":
        event.stopImmediatePropagation();
        void closeNative();
        break;
      case "Space":
      case "k":
      case "KeyK":
        void togglePause(host);
        break;
      case "ArrowLeft":
      case "j":
      case "KeyJ":
        handled = seek(event, -SEEK_STEP_SECONDS);
        break;
      case "ArrowRight":
      case "l":
      case "KeyL":
        handled = seek(event, SEEK_STEP_SECONDS);
        break;
      case "n":
      case "KeyN":
        if (onNextEpisode) onNextEpisode();
        else handled = false;
        break;
      default:
        handled = false;
    }
    if (handled) event.preventDefault();
  };
  // Capture prevents the app-level Escape listener from closing the player a second time. Returning early
  // for focused native controls still lets their own browser activation and keyboard behavior proceed.
  document.addEventListener("keydown", keyHandler, true);
}

/** Play a torrent stream in native mpv inside the desktop shell. */
export async function playNative(stream: Stream, title: string, options: NativePlayOptions = {}): Promise<void> {
  const file = torrentFile(stream, options.onNextEpisode ? undefined : options.item);
  if (!file || (options.item?.type === "series" && !options.checkedEpisode?.permits(file, options.item.resumeId))) return;
  teardown();
  const mine = ++session;
  const host = el("player");
  if (!host) return;
  render(host, title, !!options.onNextEpisode);
  host.classList.remove("hidden");
  host.setAttribute("aria-hidden", "false");
  setStatus(host, "Starting…");
  const admitted = captureProgressAdmission();
  let started = false;
  let nextGeneration = mine;
  let requestedNext = false;
  const current = () => session === nextGeneration && admitted();
  const advance = () => {
    if (!started || requestedNext || !current()) return;
    requestedNext = true;
    options.onNextEpisode?.(current);
  };
  wireControls(host, mine, () => started && !requestedNext && current() && (options.canControl?.() ?? true),
    options.onNextEpisode ? advance : undefined);
  clockStyle = clockStyleFor();
  renderTime(host);
  renderClock(host);
  scheduleClock(host);

  const item = options.item;
  const resume = item ? cwPosition(item.resumeId ?? item.id) : 0;
  const start = options.startSeconds;
  try {
    started = await playTorrent(file, start !== undefined && Number.isFinite(start) && start > 0
      ? start : resume > 5 ? resume : 0, item, options.checkedEpisode, () => current() && options.canControl?.() !== false);
  } catch {
    started = false;
  }
  if (mine !== session) return;
  if (!started) {
    setStatus(host, "This source could not be played. It may have no peers right now.");
    // The overlay remains so Back still works, but a failed Windows/native start must not leave a
    // document-level shortcut handler claiming keys after the typed mpv command was rejected.
    removeKeyHandler();
    return;
  }
  setStatus(host, "");
  autoHide = true;
  revealChrome(host);

  if (options.canControl) gamepadHandler = ({ action, repeat, multiplier }) => {
    if (mine !== session || requestedNext || !current() || !options.canControl?.() || !nativePlaybackActive() ||
        !host.isConnected || host.classList.contains("hidden") || document.hidden || isTypingTarget(document.activeElement)) return false;
    const move = action === "moveLeft" || action === "moveUp" ? -1 : action === "moveRight" || action === "moveDown" ? 1 : 0;
    const seek = action === "seekBack" || action === "seekForward";
    if (repeat && !move && !seek) return false;
    if (move || action === "select") {
      const buttons = Array.from(host.querySelectorAll<HTMLButtonElement>("button[data-native-action]"))
        .filter(button => !button.disabled && !button.closest("[hidden]"));
      const pause = buttons.find(button => button.dataset.nativeAction === "pause");
      if (!pause) return false;
      const hidden = host.querySelector<HTMLElement>(".native-transport")?.style.opacity === "0";
      const index = hidden ? -1 : buttons.findIndex(button => button === document.activeElement);
      revealChrome(host);
      if (index < 0) pause.focus();
      else if (move) buttons[index + move]?.focus();
      else buttons[index]?.click();
      return true;
    }
    if (seek) {
      const delta = SEEK_STEP_SECONDS * multiplier;
      if (!Number.isFinite(delta) || delta <= 0) return false;
      void seekNative(action === "seekBack" ? -delta : delta);
    } else if (action === "playPause") void togglePause(host);
    else if (action === "next" && options.onNextEpisode) { advance(); return true; }
    else return false;
    revealChrome(host);
    return true;
  };

  let last: NativeProgress | null = null;
  const stopListening = await onNativeProgress((progress) => {
    if (mine !== session || progress.durationMs <= 0) return;
    last = progress;
    position = { seconds: progress.positionMs / 1000, duration: progress.durationMs / 1000 };
    renderTime(host);
    if (item) recordProgress(item, progress.positionMs / 1000, progress.durationMs / 1000, admitted);
  });
  if (mine !== session) {
    stopListening();
    return;
  }
  unlisten = stopListening;

  statusTimer = setInterval(() => {
    void nativeStatus()
      .then((status) => {
        if (mine !== session || status.state === "playing") return;
        const progress = last as NativeProgress | null;
        const finished =
          !!progress && progress.durationMs > 0 && progress.positionMs / progress.durationMs >= FINISHED_FRACTION;
        if (status.state === "failed") {
          ++session; // Retire any other poll or control reply already in flight.
          setStatus(host, "Playback stopped unexpectedly.");
          teardown(); // also shows the overlay again
          wireBackOnly(host); // so Back is in reach and still closes the player
          return;
        }
        if (item && finished && progress) {
          recordProgress(item, progress.durationMs / 1000, progress.durationMs / 1000, admitted);
        }
        const stopped = closeNative();
        // A manual Next may still be fetching. Only this session's own idle
        // transition carries that request over. An explicit close still revokes it.
        nextGeneration = session;
        if (finished && !requestedNext) void stopped.then(advance);
      })
      .catch(() => undefined);
  }, STATUS_POLL_MS);
}
