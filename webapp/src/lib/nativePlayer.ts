import * as desktop from "./desktop";
import { desktopMovieCoverage } from "./movieCoverage";
import { isLiveType } from "./liveGuide";
import type { StartAdvisory } from "./contentAdvisories";
import { mountUpNext } from "./upNextView";
import type { UpNext } from "./upNext";
import type { PlayerBrowse } from "./playerBrowse";
import { endPanel, showPostPlay } from "./postPlayView";
import { onSessionAuthority } from "./vault";
import { mountPlayerBrowser } from "./playerBrowseView";
import { mountActionBar, playerPanelBack } from "./playerActions";
import { mountShortcuts } from "./playbackShortcuts";
import { playbackChoices } from "./playbackChoices";
import { viewerLocal } from "./viewerLocal";
import { infoKey, openInfo } from "./playbackInfo";
import { nativeSeasonFiles } from "./nativeSeasonFiles";
import { nativeIntro } from "./nativeIntro";
import { nativeScenes } from "./nativeScenes";
import { nativeNightSound } from "./nativeNightSound";
import { soundAt, soundSettings, type PlaybackSound } from "./nightSound";
import { titleSkipTarget } from "./titleSkip";
import { mountTitleSkips } from "./titleSkipMenu";
import { bounded, nativeReplay } from "./nativeReplay";
import { mountWatchTogether } from "./watchTogether";
import { decoderCategory, nativeInfoReader } from "./nativePlaybackInfo";
import { mountPlaybackProblem } from "./playbackProblem";
import { el, escapeHtml } from "./dom";
import { captureProgressAdmission, cwPosition, recordProgress } from "./store";
import {
  captureNativePlayback,
  captureNativeReplay,
  captureNativeTracks,
  captureNativeSound,
  nativePlaybackOwned,
  nativeStatus,
  onNativeProgress,
  playTorrent,
  seekNative,
  setNativePaused,
  stopTorrent,
  torrentFile,
  type CheckedTorrentFile,
} from "./desktop";
import type { ControllerInputEvent } from "./gamepad";
import type { Stream } from "./types";
import { trackEditor, trackPlan, type TitleTracks } from "./trackPreferences";
import { nativeTracks } from "./nativeTracks";
import { mountFilePreview } from "./cuePreview";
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
  titleTracks?: TitleTracks;
  advisory?: StartAdvisory;
  live?: boolean;
  /** Native torrent playback cannot offer a private session. */
  privatePlayback?: boolean;
  browse?: PlayerBrowse;
  /** The checked file needs this ID, but its history cannot be shared across installations. */
  providerBound?: boolean;
  item?: NativeItem;
  nextAfterFinish?: () => string | undefined;
  startSeconds?: number;
  /** Previous and a specific episode selection resume. Next and automatic advance start at zero. */
  episodeStart?: "drawer" | "next";
  canControl?: () => boolean;
  checkedFile?: CheckedTorrentFile;
  introSuggestions?: boolean;
  onSourceStart?: (outcome: "started" | "desktop") => void;
  onNextEpisode?: (isCurrent: () => boolean) => void;
  upNext?: UpNext;
}

const SEEK_STEP_SECONDS = 10;
const STATUS_POLL_MS = 2000;
/** Allow three intervals of the native five-second progress reporter, including one missed sample. */
const MAX_PROGRESS_AGE_MS = 15_000;
/** Require this much progress as well as a matching native end-of-file receipt. */
const FINISHED_FRACTION = 0.95;
const HIDE_AFTER_MS = 3000;
/** The Ends at time and the clock move with the wall clock, so they are redrawn this often while shown. */
const CLOCK_TICK_MS = 1000;
/** The overlay parts that hide during playback. The status line never hides: it carries errors. */
const CHROME_SELECTOR = ".player-close, .player-title, .native-transport, .pb-sources-btn, .pb-opener";
// Inline because the player styles are shared with other work tonight; the label button keeps the chip look of
// the other transport buttons.
const TIME_TEXT_STYLE = "align-self:center;padding:0 0.5rem;font-variant-numeric:tabular-nums;white-space:nowrap";

let session = 0;
let retireWindow: (() => void) | undefined;
let paused = false;
let pausedAt: number | undefined;
let totalPaused = 0;
const playingTime = () => (pausedAt ?? performance.now()) - totalPaused;
let pauseRevision = 0;
let unlisten: (() => void) | null = null;
let statusTimer: ReturnType<typeof setInterval> | null = null;
let keyHandler: ((event: KeyboardEvent) => void) | null = null;
let offKeySeek: (() => void) | null = null;
let wiredHost: HTMLElement | null = null;
let shortcutLauncher: (() => HTMLElement | null) | undefined;
let gamepadHandler: ((event: ControllerInputEvent) => boolean) | null = null;
let browser: ReturnType<typeof mountPlayerBrowser> | undefined;
let postPlay: ReturnType<typeof showPostPlay>;
let upcoming: ReturnType<typeof mountUpNext> | undefined;

// The bridge has already stopped. Retire the remaining controls on a route or player replacement.
export function retireNativePostPlay() { postPlay?.dismiss(false); }
let info: ReturnType<typeof openInfo> | undefined;
let controlsMenu: ReturnType<typeof nativeControlsMenu> | undefined;
let replay: ReturnType<typeof nativeReplay> | undefined;
let together: ReturnType<typeof mountWatchTogether> | undefined;
let seasonFiles: ReturnType<typeof nativeSeasonFiles> | undefined;
let tracks: ReturnType<typeof nativeTracks> | undefined;
let scenes: ReturnType<typeof nativeScenes>;
let sound: ReturnType<typeof nativeNightSound> | undefined;
let titleSkips: ReturnType<typeof mountTitleSkips>;
let intro: ReturnType<typeof nativeIntro> | undefined;
let problem: ReturnType<typeof mountPlaybackProblem>;
let dismissAdvisory: (() => boolean) | undefined;

// A rejected start can leave a Back-only overlay after the bridge releases ownership.
export function retireNativeProblem() {
  problem?.dispose();
  problem = undefined;
}

const panelOpen = () => problem?.panel() || controlsMenu?.active() || info || browser?.panel();

export function dismissNativeBrowser() {
  const dialog = seasonFiles?.dialog();
  if (dialog) { dialog.back(); return true; }
  if (postPlay?.dismiss()) return true;
  if (problem?.back()) return true;
  if (info) { info.back(); return true; }
  return controlsMenu?.dismiss() || browser?.back() || upcoming?.dismiss() || !!dismissAdvisory?.();
}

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
let hideAfter = HIDE_AFTER_MS;
let offSettings: (() => void) | null = null;
let revealHandler: (() => void) | null = null;

function render(host: HTMLElement, title: string, hasNextEpisode: boolean, canBrowse: boolean): void {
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
      <button type="button" data-native-action="info" hidden aria-keyshortcuts="I" title="Playback info (I)">Playback info</button>
      <button type="button" data-native-action="more" data-player-more aria-expanded="false" aria-haspopup="menu" hidden>More</button>
      <span data-native-clock role="timer" aria-live="off" style="${TIME_TEXT_STYLE}" hidden></span>
    </div>
    ${canBrowse ? `<button type="button" class="pb-sources-btn" id="pl-sources" aria-haspopup="dialog">Sources</button>
      <button type="button" class="pb-opener" id="pl-browse" aria-label="Browse episodes and related titles" aria-haspopup="dialog">⌃</button>` : ""}
    <div class="pl-menu pa-native" role="menu" aria-label="More player controls" hidden>
      <button type="button" class="pl-menu-item" role="menuitem" aria-haspopup="dialog" data-player-edit hidden>Customize player controls</button>
      <button type="button" class="pl-menu-item" role="menuitem" aria-haspopup="dialog" data-problem-open hidden>Record a problem</button>
      <div data-native-sound hidden></div>
      <div data-player-secondary hidden></div>
    </div>
    <p class="player-error" data-native-status></p>`;
  const choices = playbackChoices(viewerLocal("playback-choices"))?.active;
  hideAfter = choices?.has("linger") ? 6000 : HIDE_AFTER_MS;
  if (choices?.has("contrast")) host.querySelector(".native-transport")?.classList.add("pl-solid-controls");
}

function nativeControlsMenu(host: HTMLElement, canControl: () => boolean) {
  const menu = host.querySelector<HTMLElement>(".pa-native")!;
  const current = () => canControl() && !document.hidden && !info && !browser?.panel();
  const active = () => !menu.hidden || !actions.panel.hidden;
  let files: ReturnType<typeof mountFilePreview> | undefined;
  const close = (restore = true) => {
    if (!active()) return;
    files?.back(false);
    titleSkips?.close();
    together?.close();
    menu.hidden = actions.panel.hidden = true;
    actions.more.setAttribute("aria-expanded", "false");
    if (restore && current()) {
      actions.more.focus();
      revealChrome(host);
    }
  };
  const viewer = viewerLocal("player-actions");
  const actions = mountActionBar(host, menu, { native: true, current, close, canEdit: () => !!viewer?.current() });
  // Until the transport is ready, only an eligible viewer's explicit recording action is available.
  actions.more.hidden = menu.querySelector<HTMLButtonElement>("[data-problem-open]")!.hidden;
  const ready = (localFiles: boolean) => {
    if (localFiles && viewer?.current()) {
      files = mountFilePreview(menu, () => current() && !!viewer.current() && !!actions.panel.hidden,
        () => position?.seconds ?? 0);
    }
    actions.more.hidden = false;
    menu.querySelector<HTMLElement>("[data-player-edit]")!.hidden = false;
    menu.querySelector<HTMLElement>("[data-player-secondary]")!.hidden = false;
  };
  const open = (focus?: HTMLElement) => {
    if (!current()) return;
    menu.hidden = false;
    together?.refresh();
    replay?.refresh();
    void tracks?.refresh();
    scenes?.refresh();
    sound?.refresh();
    titleSkips?.refresh();
    actions.more.setAttribute("aria-expanded", "true");
    revealChrome(host);
    const buttons = Array.from(menu.querySelectorAll<HTMLElement>("button:not([disabled])")).filter(button => !button.closest("[hidden]"));
    (focus && buttons.includes(focus) ? focus : buttons[0] ?? actions.more).focus();
  };
  const fromMenu = (invoker: HTMLElement) => {
    if (menu.hidden || !menu.contains(invoker) || !current()) return;
    close(false);
    return () => {
      if (!active() && (!viewer || viewer.current())) open(invoker);
    };
  };
  actions.more.addEventListener("click", () => {
    if (!current()) return;
    if (active()) close();
    else open();
  });
  function dismiss() {
    if (!active()) return false;
    if (!actions.dismissEditor() && !files?.back() && !titleSkips?.back() && !together?.back()) close();
    return true;
  }
  const navigate = (direction: number, repeat: boolean, wrap = false) => {
    const root = menu.hidden ? actions.panel : menu;
    const items = Array.from(root.querySelectorAll<HTMLElement>("button:not([disabled]), input[data-scene], input[data-together]")).filter(item => !item.closest("[hidden]"));
    const i = items.findIndex(button => button === document.activeElement);
    if (i < 0) items[0]?.focus();
    else if (direction) items[wrap ? (i + direction + items.length) % items.length : i + direction]?.focus();
    else if (!repeat) items[i].click();
  };
  const adjust = (direction: number) => !!document.activeElement?.closest(".pl-cue-preview") && files?.adjust(direction);
  const checkFiles = () => { if (!current() || !viewer?.current()) files?.back(false); };
  const key = (e: KeyboardEvent) => {
    if (!active() || e.altKey || e.ctrlKey || e.metaKey) return false;
    if ((e.key === "ArrowLeft" || e.key === "ArrowRight") && adjust(e.key === "ArrowLeft" ? -1 : 1)) return true;
    if (actions.key(e)) return true;
    if (["Escape", "GoBack", "Backspace"].includes(e.key)) {
      if (!e.repeat) dismiss();
    } else if (["Enter", "Select", " "].includes(e.key)) navigate(0, e.repeat);
    else if (e.key === "Tab") navigate(e.shiftKey ? -1 : 1, false, true);
    else if (/^Arrow(Up|Left|Down|Right)$/.test(e.key)) navigate(["ArrowLeft", "ArrowUp"].includes(e.key) ? -1 : 1, e.repeat);
    else return false;
    return true;
  };
  return { active, close, dismiss, key, navigate, ready, fromMenu, adjust, checkFiles, more: actions.more };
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

/** The same #player element is reused for other players. Capture a child of this render too. */
function captureMount(host: HTMLElement): () => boolean {
  const mine = session;
  const status = host.querySelector("[data-native-status]");
  return () => session === mine && wiredHost === host && el("player") === host && host.isConnected &&
    !host.classList.contains("hidden") && !!status && host.querySelector("[data-native-status]") === status;
}

/** While Ends at or the clock shows, redraw them every second (the shell stops reporting while paused). */
function scheduleClock(host: HTMLElement): void {
  if (clockTimer !== null) clearInterval(clockTimer);
  clockTimer = null;
  const s = getSettings();
  if (s.timeLabelMode !== "endsAt" && !s.showClock) return;
  const mounted = captureMount(host);
  clockTimer = setInterval(() => {
    if (!mounted()) return;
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
  const mounted = captureMount(host);
  hideTimer = setTimeout(() => {
    if (!mounted() || browser?.panel() || info || controlsMenu?.active()) return;
    hideTimer = null;
    setChromeHidden(host, true);
  }, hideAfter);
}

function removeKeyHandler(): void {
  offKeySeek?.();
  offKeySeek = null;
  if (keyHandler) document.removeEventListener("keydown", keyHandler, true);
  keyHandler = null;
}

function stopMonitoring(): void {
  retireWindow?.();
  unlisten?.();
  unlisten = null;
  if (statusTimer !== null) clearInterval(statusTimer);
  statusTimer = null;
}

function teardown(keepProblem = false): void {
  dismissAdvisory?.();
  dismissAdvisory = undefined;
  retireNativePostPlay();
  upcoming?.dispose();
  upcoming = undefined;
  if (!keepProblem) retireNativeProblem();
  replay?.dispose();
  replay = undefined;
  together?.dispose();
  together = undefined;
  tracks?.dispose();
  tracks = undefined;
  seasonFiles?.dispose();
  seasonFiles = undefined;
  intro?.dispose();
  intro = undefined;
  titleSkips?.dispose();
  titleSkips = undefined;
  scenes?.dispose();
  scenes = undefined;
  sound?.dispose();
  sound = undefined;
  controlsMenu?.close(false);
  controlsMenu = undefined;
  info?.dismiss(false);
  browser?.dispose();
  browser = undefined;
  gamepadHandler = null;
  shortcutLauncher = undefined;
  stopMonitoring();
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
  pausedAt = undefined;
  totalPaused = 0;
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
  const launcher = shortcutLauncher?.();
  ++session;
  teardown();
  // The shared host can belong to a web player as soon as stop is queued.
  const host = el("player");
  if (host) {
    host.innerHTML = "";
    host.classList.add("hidden");
    host.setAttribute("aria-hidden", "true");
  }
  if (launcher?.isConnected && !launcher.closest("[hidden], .hidden, [disabled], [inert], [aria-hidden=true]")) {
    launcher.focus({ preventScroll: true });
  }
  await stopTorrent();
}

async function togglePause(host: HTMLElement, current: () => boolean): Promise<void> {
  together?.interrupt();
  const ticket = ++pauseRevision;
  setPauseState(!paused);
  await setNativePaused(paused);
  if (ticket === pauseRevision && current()) renderPause(host);
}

function setPauseState(hold: boolean) {
  if (hold && !paused) pausedAt = performance.now();
  if (!hold && pausedAt !== undefined) {
    totalPaused += performance.now() - pausedAt;
    pausedAt = undefined;
  }
  paused = hold;
  upcoming?.refresh();
  if (!paused) sound?.refresh();
  problem?.sample();
}

function renderPause(host: HTMLElement) {
  intro?.refresh();
  replay?.refresh();
  seasonFiles?.refresh();
  const button = host.querySelector<HTMLButtonElement>('[data-native-action="pause"]');
  if (button) {
    button.textContent = paused ? "Play" : "Pause";
    button.setAttribute("aria-label", (paused ? "Play" : "Pause") + (button.getAttribute("data-shortcut-hint") ?? " (Space/K)"));
  }
  revealChrome(host); // paused, the overlay stays; playing again, the wait before it hides starts again
}

function isNativeControlTarget(target: EventTarget | null): boolean {
  return target instanceof HTMLElement && typeof target.matches === "function" &&
    target.matches("button, a, [role=button], input[type=range]");
}

/** A terminal failure keeps Back and the existing, viewer-gated reporting action. */
function wireBackOnly(host: HTMLElement, ownsPlayback?: () => boolean): void {
  const infoButton = host.querySelector<HTMLElement>('[data-native-action="info"]');
  if (infoButton) infoButton.hidden = true;
  const more = host.querySelector<HTMLElement>("[data-player-more]");
  if (more) more.hidden = true;
  const opener = host.querySelector<HTMLButtonElement>("[data-problem-open]");
  if (opener && !opener.hidden) {
    opener.removeAttribute("role");
    opener.classList.remove("pl-menu-item");
    host.querySelector(".native-transport")?.appendChild(opener);
  }
  const mounted = captureMount(host);
  wiredHost = host;
  host.onclick = (event) => {
    if (!mounted() || (nativePlaybackOwned() && !ownsPlayback?.())) return;
    const action = (event.target as HTMLElement | null)?.closest<HTMLElement>("[data-native-action]")?.dataset
      .nativeAction;
    if (action === "close") void closeNative();
  };
}

function wireControls(host: HTMLElement, mounted: () => boolean, current: () => boolean, changingEpisode: () => boolean,
  seekBy: (seconds: number) => void, showInfo: (from?: HTMLElement) => void, onNextEpisode?: () => void) {
  wiredHost = host;
  host.onclick = (event) => {
    if (!mounted()) return;
    const button = (event.target as HTMLElement | null)?.closest<HTMLElement>("[data-native-action]");
    const action = button?.dataset.nativeAction;
    if (action === "close") {
      if (panelOpen() ? !dismissNativeBrowser() : !upcoming?.dismiss()) void closeNative();
    } else if (action === "next") onNextEpisode?.();
    else if (!current()) return;
    else if (action === "info") showInfo(button ?? undefined);
    else if (action === "pause") void togglePause(host, current);
    else if (action === "back10") seekBy(-SEEK_STEP_SECONDS);
    else if (action === "fwd10") seekBy(SEEK_STEP_SECONDS);
    else if (action === "time-label") updateSettings({ timeLabelMode: nextTimeLabelMode(getSettings().timeLabelMode) });
  };
  const reveal = () => {
    if (mounted()) revealChrome(host);
  };
  revealHandler = reveal;
  host.addEventListener("pointermove", reveal);
  host.addEventListener("pointerdown", reveal);
  offSettings = onSettingsChange(() => {
    if (!mounted()) return;
    renderTime(host);
    renderClock(host);
    scheduleClock(host);
    upcoming?.refresh();
  });
  // The native bridge takes relative deltas. Submit the entire hold in one call on release.
  const keyboardShortcutKey = playerShortcuts();
  const discrete = new Set(["Space", "k", "KeyK", "n", "KeyN"]);
  let pending: { key: PlayerKey; seconds: number } | null = null;
  const cancel = () => { pending = null; };
  const allowed = (e: KeyboardEvent) => current() && !document.hidden && !isNativeControlTarget(e.target);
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
    if (allowed(event) && !event.defaultPrevented && !editingKey(event) && !modified(event)) seekBy(seconds);
  };
  const shortcuts = mountShortcuts(host, "native", viewerLocal("playback-shortcuts"),
    () => mounted() && current() && !pending && !problem?.panel() && !info && !browser?.panel() && !controlsMenu?.active(),
    action => {
      if (action === "playPause") void togglePause(host, current);
      else if (action === "seekBack" || action === "seekForward") seekBy(action === "seekBack" ? -SEEK_STEP_SECONDS : SEEK_STEP_SECONDS);
      else if (action === "info") showInfo();
      else if (action === "next") onNextEpisode?.();
      else if (action === "sources") browser?.open("sources", true);
    });
  document.addEventListener("keyup", release);
  document.addEventListener("focusin", cancel);
  const refreshPrompt = (event?: Event) => {
    if (mounted()) { controlsMenu?.checkFiles(); upcoming?.refresh(); intro?.refresh(event); }
  };
  const offAuthority = onSessionAuthority(() => refreshPrompt());
  document.addEventListener("visibilitychange", refreshPrompt);
  globalThis.window?.addEventListener?.("vortx:profile-changed", refreshPrompt);
  globalThis.window?.addEventListener?.("storage", refreshPrompt);
  document.addEventListener("visibilitychange", cancel);
  globalThis.addEventListener?.("blur", cancel);
  globalThis.addEventListener?.("pagehide", cancel);
  offKeySeek = () => {
    shortcuts?.dispose();
    cancel();
    document.removeEventListener("keyup", release);
    document.removeEventListener("focusin", cancel);
    offAuthority();
    document.removeEventListener("visibilitychange", refreshPrompt);
    globalThis.window?.removeEventListener?.("vortx:profile-changed", refreshPrompt);
    globalThis.window?.removeEventListener?.("storage", refreshPrompt);
    document.removeEventListener("visibilitychange", cancel);
    globalThis.removeEventListener?.("blur", cancel);
    globalThis.removeEventListener?.("pagehide", cancel);
  };
  keyHandler = (event: KeyboardEvent) => {
    if (!mounted() || event.defaultPrevented) return;
    const field = event.target instanceof HTMLElement && event.target.matches("input[data-scene], input[data-together]") &&
      !event.isComposing && ["ArrowUp", "ArrowDown", "Tab", "Escape", "GoBack"].includes(event.key);
    if (editingKey(event) && !field) return;
    if (event.repeat && (event.key === "Escape" || event.code === "Escape")) {
      event.preventDefault();
      event.stopImmediatePropagation();
      return;
    }
    if (panelOpen() && playerPanelBack(event)) {
      event.preventDefault();
      event.stopImmediatePropagation();
      if (!event.repeat) dismissNativeBrowser();
      return;
    }
    if (!panelOpen() && upcoming?.key(event, event.target instanceof HTMLElement &&
        !!event.target.closest(".native-transport"))) {
      event.preventDefault();
      event.stopImmediatePropagation();
      return;
    }
    if (problem?.key(event) || controlsMenu?.key(event) || info?.key(event) || (!info && browser?.key(event))) {
      event.preventDefault();
      event.stopImmediatePropagation();
      return;
    }
    if (panelOpen()) return;
    const isEscape = event.key === "Escape" || event.code === "Escape";
    revealChrome(host);
    if (modified(event)) return;
    const direction = event.key === "ArrowUp" ? "moveUp" : event.key === "ArrowDown" ? "moveDown" :
      ["Enter", "Select", " "].includes(event.key) ? "select" : "";
    if (direction && intro?.navigate(direction, event.repeat, event.target instanceof HTMLElement ? event.target : null)) {
      event.preventDefault();
      event.stopImmediatePropagation();
      return;
    }
    let shortcut: string | undefined;
    if (shortcuts && !isEscape && allowed(event) && !infoKey(event)) {
      shortcut = keyboardShortcutKey(event);
      if (shortcuts.key(event, shortcut)) return;
    }
    if (infoKey(event) || (event.key.toLowerCase() === "i" || event.code === "KeyI") && allowed(event)) {
      if (!event.repeat) showInfo();
      event.preventDefault();
      event.stopImmediatePropagation();
      return;
    }
    if (!isEscape && !allowed(event)) {
      if (!changingEpisode() || document.hidden || isNativeControlTarget(event.target)) return;
      shortcut ??= keyboardShortcutKey(event);
      if (shortcut !== "KeyN" && shortcut !== "n") return;
    }
    shortcut ??= keyboardShortcutKey(event);
    if (event.repeat && discrete.has(shortcut)) return;
    let handled = true;
    switch (shortcut) {
      case "Escape":
        event.stopImmediatePropagation();
        if (!upcoming?.dismiss() && !dismissAdvisory?.()) void closeNative();
        break;
      case "Space":
      case "k":
      case "KeyK":
        void togglePause(host, current);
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
      case "s":
      case "KeyS":
        handled = !event.repeat && !pending && !!intro?.activate();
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
  return shortcuts;
}

/** Play a torrent stream in native mpv inside the desktop shell. */
export async function playNative(stream: Stream, title: string, options: NativePlayOptions = {}): Promise<void> {
  if (options.privatePlayback) return;
  const file = torrentFile(stream);
  if (!file || (options.checkedFile ? !options.checkedFile.permits(file, options.item?.resumeId ?? options.item?.id)
      : options.item?.type === "series")) return;
  teardown();
  const mine = ++session;
  const host = el("player");
  if (!host) return;
  const launcher = document.activeElement;
  render(host, title, !!options.onNextEpisode, !!options.browse);
  host.classList.remove("hidden");
  host.setAttribute("aria-hidden", "false");
  setStatus(host, "Starting…");
  const live = options.live || isLiveType(options.item?.type);
  const admitted = captureProgressAdmission(live || options.providerBound ? undefined : options.item, !!options.item && !live && !options.providerBound);
  const replayViewer = viewerLocal("player-actions");
  const displayViewer = !live && options.browse?.allowMiniPlayer && viewerLocal("player-display");
  const trackViewer = trackEditor(viewerLocal("track-preferences"));
  const preferences = () => trackPlan(getSettings(), trackViewer?.current() ? trackViewer.values : undefined, options.titleTracks);
  const mounted = captureMount(host);
  let playbackCurrent: ReturnType<typeof captureNativePlayback> | undefined;
  let retired = false;
  let started = false;
  let nextGeneration = mine;
  let requestedNext = false;
  const current = () => {
    if (retired || session !== nextGeneration || !admitted()) return false;
    if (nextGeneration === mine) return mounted() && (!started || playbackCurrent?.() === true);
    // A natural end removes our controls. The next lookup can outlive that precise stop,
    // but cannot target a new bridge or a host that another player has already filled.
    return el("player") === host && host.isConnected && host.classList.contains("hidden") &&
      host.childNodes.length === 0 && playbackCurrent?.("afterStop") === true;
  };
  const canAdvance = () => started && !requestedNext && current() && options.canControl?.() !== false;
  const canControl = () => session === mine && canAdvance();
  const changingEpisode = () => session === mine && requestedNext && current() && !!options.browse?.changingEpisode?.();
  // Next and a deliberate drawer selection both belong to this file. A matching
  // EOF may finish the lookup, but Back or a replacement file revokes it.
  const advanceTo = (start: (current: () => boolean) => void, navigation = false) => {
    if (navigation && changingEpisode()) return start(current);
    if (!canAdvance()) return;
    requestedNext = true;
    retireWindow?.();
    upcoming?.clear();
    seasonFiles?.dispose();
    tracks?.dispose();
    replay?.dispose();
    together?.dispose();
    intro?.dispose();
    titleSkips?.dispose();
    scenes?.dispose();
    sound?.dispose();
    controlsMenu?.close(false);
    info?.dismiss(false);
    start(current);
  };
  const advance = () => {
    if (!options.onNextEpisode || (!canAdvance() && !changingEpisode()) ||
        options.browse?.acceptNextPress?.() === false) return false;
    advanceTo(options.onNextEpisode, true);
    return true;
  };
  // Back must remain available during startup or when the bridge disappears, never for a replacement file.
  const ownsControls = () => mounted() && (!playbackCurrent || playbackCurrent() || !nativePlaybackOwned());
  let nearEnd: { at: number; duration: number } | null = null;
  const coverage = admitted.movieEnd ? desktopMovieCoverage() : null;
  let seekRevision = 0, confirmedSeek = false;
  let seeksPending = 0;
  let previousSample: number | undefined;
  type EpisodeTime = { seconds: number; duration: number; at: number };
  let episodeClock: EpisodeTime | null = null;
  let seekLanding: EpisodeTime | null = null;
  let stayHere = false;
  let atEnd = false;
  const ownsEnd = () => session === nextGeneration && el("player") === host && host.isConnected &&
    admitted() && playbackCurrent?.("afterStop") === true && options.canControl?.() !== false;
  let observed = false;
  function reportStart(outcome: "started" | "desktop") {
    if (observed || options.live || !options.onSourceStart || !current() || options.canControl?.() === false) return;
    observed = true;
    try { options.onSourceStart(outcome); } catch { /* Observations cannot interrupt transport. */ }
  }
  // Legacy progress is suitable for the clock only. Until this file reports a
  // confirmed time, transfer the same trusted start used to open it.
  let transferTime: number | undefined;
  let misses = 0;
  let readInfo = nativeInfoReader();
  let failedMount: (() => boolean) | undefined;
  const move = async (action: () => Promise<boolean>, step?: number) => {
    // Relative commands can overlap before the next five-second report. Accumulate
    // them in input order. No estimate is usable until every command succeeds.
    const clock = seekLanding ?? episodeClock;
    const now = playingTime();
    const age = clock ? now - clock.at : 0;
    if (clock && step !== undefined && options.onNextEpisode && !options.live && !misses &&
        age >= 0 && age < MAX_PROGRESS_AGE_MS) {
      const from = Math.min(clock.duration, clock.seconds + (seeksPending ? 0 : age / 1000));
      seekLanding = { seconds: Math.max(0, Math.min(clock.duration, from + step)), duration: clock.duration, at: now };
    } else seekLanding = null;
    nearEnd = null;
    coverage?.interrupt();
    const revision = ++seekRevision;
    confirmedSeek = false;
    intro?.clear();
    episodeClock = null;
    upcoming?.clear();
    info?.update(readInfo());
    transferTime = undefined;
    previousSample = undefined;
    seeksPending++;
    seasonFiles?.setSeeking(true);
    problem?.sample();
    let moved = false;
    try {
      moved = await action();
      if (moved && seekRevision === revision) {
        awaitingResume = false;
        confirmedSeek = true;
      }
      return moved;
    } finally {
      if (!moved) seekLanding = null;
      seeksPending--;
      if (!seeksPending && canControl()) {
        if (seekLanding) seekLanding.at = playingTime();
        seasonFiles?.setSeeking(false);
        void intro?.sample();
      }
    }
  };
  const seekBy = (seconds: number) => {
    if (!canControl()) return;
    together?.interrupt();
    const tools = replay;
    const settled = tools?.seek();
    const transport = () => canControl() ? seekNative(seconds) : Promise.resolve(false);
    return move(() => tools ? tools.manualSeek(seconds, transport) : transport(), seconds).finally(() => settled?.());
  };
  let refresh: (() => void) | undefined;
  const showInfo = (from?: HTMLElement) => {
    if (!canControl() || browser?.panel() || document.hidden) return;
    if (info) return info.dismiss();
    const parent = from && controlsMenu?.fromMenu(from);
    controlsMenu?.close(false);
    revealChrome(host);
    info = openInfo(host, readInfo(), (restore, back) => {
      readInfo = nativeInfoReader();
      info = undefined;
      if (restore && ownsControls()) {
        if (back && parent) return parent();
        const invoker = host.querySelector<HTMLElement>('[data-native-action="info"]');
        (invoker?.closest("[hidden]") ? controlsMenu?.more : invoker)?.focus({ preventScroll: true });
        revealChrome(host);
      }
    });
    refresh?.();
  };
  const shortcuts = wireControls(host, ownsControls, canControl, changingEpisode, seekBy, showInfo, options.onNextEpisode ? advance : undefined);
  if (!("privatePlayback" in options && options.privatePlayback)) {
    problem = mountPlaybackProblem(host, {
      desktop: () => ({
        state: failedMount ? "Failed" : !started ? "Starting" : seeksPending ? "Seeking" :
          paused ? "Paused" : misses >= 2 ? "Unavailable" : "Transport ready",
        seconds: transferTime,
      }),
    }, {
      current: () => !requestedNext && options.canControl?.() !== false &&
        (failedMount ? admitted() && failedMount() && (!nativePlaybackOwned() || playbackCurrent?.() === true) : current()),
      beforeOpen: (_terminal, from) => {
        if (info || browser?.panel() || host.querySelector("[data-player-editor]:not([hidden])")) return false;
        const parent = from && controlsMenu?.fromMenu(from);
        controlsMenu?.close(false);
        revealChrome(host);
        if (!parent) return true;
        return () => {
          if (failedMount) host.querySelector<HTMLButtonElement>("[data-problem-open]")?.focus();
          else parent();
        };
      },
      restore: () => {
        revealChrome(host);
        host.querySelector<HTMLButtonElement>(failedMount ? "[data-problem-open]" : "[data-player-more]")?.focus();
      },
    });
  }
  controlsMenu = nativeControlsMenu(host, () => canControl() ||
    (!started && !failedMount && current() && options.canControl?.() !== false));
  clockStyle = clockStyleFor();
  renderTime(host);
  renderClock(host);
  scheduleClock(host);

  const item = options.item;
  const replayId = item?.id, replayType = item?.type, replayEpisode = item?.resumeId;
  const resume = item && !live && !options.providerBound && options.episodeStart !== "next" ? cwPosition(item.resumeId ?? item.id) : 0;
  const start = options.startSeconds;
  const initialTime = start !== undefined && Number.isFinite(start) && start >= 0 ? start : resume > 5 ? resume : 0;
  // mpv may publish the opening clock before --start has taken effect.
  let awaitingResume = options.episodeStart === "drawer" && initialTime > 0;
  const soundViewer = viewerLocal("night-sound");
  let initialSound: PlaybackSound | undefined;
  try {
    started = await playTorrent(file, initialTime, item, options.checkedFile,
      () => current() && options.canControl?.() !== false, () => {
        const settings = soundSettings(soundViewer);
        return initialSound = settings && soundAt(settings.value, "auto");
      });
  } catch {
    started = false;
  }
  if (!mounted()) return;
  if (!started) {
    reportStart("desktop");
    setStatus(host, "This source could not be played. It may have no peers right now.");
    // The overlay remains so Back still works, but a failed Windows/native start must not leave a
    // document-level shortcut handler claiming keys after the typed mpv command was rejected.
    removeKeyHandler();
    controlsMenu.close(false);
    controlsMenu = undefined;
    wireBackOnly(host);
    failedMount = captureMount(host);
    problem?.failed();
    return;
  }
  playbackCurrent = captureNativePlayback();
  problem?.sample();
  const infoButton = host.querySelector<HTMLElement>('[data-native-action="info"]');
  if (infoButton) infoButton.hidden = false;
  controlsMenu.ready(!live);
  const applySound = captureNativeSound();
  if (initialSound && soundViewer && applySound) {
    sound = nativeNightSound(host, soundViewer, initialSound, applySound, canControl);
  }
  tracks = nativeTracks(host.querySelector<HTMLElement>(".pa-native")!, captureNativeTracks(),
    () => canControl() && item === options.item && item?.id === replayId && item?.resumeId === replayEpisode &&
      item?.type === replayType && (!trackViewer || trackViewer.current()), preferences, () => replay?.render());
  if (options.upNext && options.onNextEpisode && !options.live && item?.type === "series") {
    const prompt = options.upNext;
    upcoming = mountUpNext(host, prompt, {
      desktop: true,
      clock: () => {
        if (!episodeClock || seeksPending || document.hidden) return null;
        const { seconds, duration } = episodeClock;
        if (atEnd) return ownsEnd() ? { position: duration, duration, paused: false, ended: true } : null;
        return canControl() && (!stayHere || upcoming?.held()) ? { position: seconds, duration, paused } : null;
      },
      hold: keepWarm => {
        stayHere = true;
        if (atEnd && keepWarm === undefined) postPlay?.dismiss();
      },
      restore: () => {
        if (!canControl()) return;
        revealChrome(host);
        host.querySelector<HTMLElement>('[data-native-action="pause"]')?.focus();
      },
      advance: choose => {
        if (atEnd) postPlay?.dismiss(false);
        if (choose) advanceTo(alive => prompt.choose(alive));
        else advance();
      },
    });
  }
  const tools = item && replayId && !options.live && (replayType === "movie" || replayType === "series")
    ? captureNativeReplay() : undefined;
  if (tools && item) replay = nativeReplay(host.querySelector<HTMLElement>(".pa-native")!, tools,
    () => canControl() && !!replayViewer?.current() && !options.live && item === options.item && item.id === replayId &&
      item.type === replayType && item.resumeId === replayEpisode, !!options.onNextEpisode, move, tracks.rewind, trackViewer);
  if (!live && !options.providerBound && tools && replayViewer && item &&
      (replayType === "movie" || (replayType === "series" && replayEpisode && replayEpisode !== replayId))) {
    const menu = host.querySelector<HTMLElement>(".pa-native")!;
    const available = () => canControl() && replayViewer.current() && !seeksPending && !atEnd && misses < 2 &&
      !info && !browser?.panel() && !problem?.panel() && item === options.item && item.id === replayId &&
      item.type === replayType && item.resumeId === replayEpisode;
    // A bridge command can resolve without changing playback. Only the measured state
    // of this file can confirm a guide action or change the next transport gesture.
    const read = async () => {
      const ticket = pauseRevision, seek = seekRevision;
      const point = await bounded(tools.position(), 500);
      if (!point || ticket !== pauseRevision || seek !== seekRevision || !available()) return null;
      if (paused !== point.paused) {
        setPauseState(point.paused);
        renderPause(host);
      }
      return point.startMs === undefined ? point : null;
    };
    together = mountWatchTogether(menu, {
      current: available,
      read,
      seekable: () => available(),
      async seek(target, from) {
        if (!available() || !from.paused) return false;
        const settled = replay?.seek();
        const result = await move(() => seekNative((target - from.positionMs) / 1000));
        settled?.();
        return result;
      },
      async pause(hold) {
        if (!available()) throw new Error();
        const ticket = ++pauseRevision;
        await setNativePaused(hold);
        if (ticket !== pauseRevision || !available()) throw new Error();
        const check = await read();
        if (!check || check.paused !== hold) throw new Error();
      },
      finish() { controlsMenu?.close(); },
    });
  }
  if (!options.providerBound && tools?.scenes && item && (replayType === "movie" || (replayType === "series" && replayEpisode && replayEpisode !== replayId))) {
    scenes = nativeScenes(host.querySelector<HTMLElement>(".pa-native")!, tools,
      [replayType, item.id, replayEpisode ?? item.id, file.infoHash, file.fileIdx],
      () => canControl() && !!replayViewer?.current() && !options.live && item === options.item &&
        item.id === replayId && item.type === replayType && item.resumeId === replayEpisode);
  }
  const browse = options.browse;
  const target = !options.live ? titleSkipTarget(item, browse) : undefined;
  if (target) {
    const checked = options.checkedFile;
    if (tools && browse && checked && options.introSuggestions && !live && !options.providerBound) {
      intro = nativeIntro(host, browse, tools, {
        current: () => canControl() && target.current() && checked.permits(file, replayEpisode ?? replayId),
        ready: () => !seeksPending && misses < 2 && !atEnd,
        panel: () => !!panelOpen() || !!seasonFiles?.dialog(),
        restore: () => {
          revealChrome(host);
          host.querySelector<HTMLElement>('[data-native-action="pause"]')?.focus({ preventScroll: true });
        },
        seek: seekBy,
      });
    }
    titleSkips = mountTitleSkips(host.querySelector<HTMLElement>(".pa-native")!, target, canControl, intro?.timing);
    void intro?.start(titleSkips);
  }
  const scope = browse?.seasonFiles, n = browse?.episode?.episode;
  if (tools && scope && item && n !== undefined && browse?.episode?.season === scope.season &&
      browse.episode.id === item.resumeId && scope.matches(item, n)) {
    seasonFiles = nativeSeasonFiles(host, scope, n, tools, () => canControl() && !options.live &&
      item === options.item && item.id === replayId && item.resumeId === replayEpisode && scope.matches(item, n), preferences);
  }
  if (browse) browser = mountPlayerBrowser(host, {
    ...browse,
    play: video => advanceTo(alive => browse.play(video, alive), true),
  }, {
    allowed: () => !info && !controlsMenu?.active() && (canControl() || changingEpisode()), seconds: () => transferTime ?? initialTime, show: () => revealChrome(host),
    fromMenu: controlsMenu.fromMenu,
  });
  setStatus(host, "");
  autoHide = true;
  revealChrome(host);

  if (options.canControl) gamepadHandler = ({ action, repeat, multiplier }) => {
    shortcuts?.cancel();
    if ((!canControl() && !changingEpisode()) || document.hidden || (isTypingTarget(document.activeElement) &&
        !document.activeElement?.matches("input[data-scene], input[data-together]") && !browser?.panel()?.contains(document.activeElement))) return false;
    if (seasonFiles?.dialog()?.gamepad({ action, repeat })) return true;
    if (problem?.gamepad(action, repeat)) return true;
    if (info) return info.gamepad(action, repeat);
    if (browser?.panel()) return browser.gamepad({ action, repeat });
    if (action === "previous" && !repeat && !controlsMenu?.active() && browse?.current()) {
      const previous = browse.previous?.();
      if (!previous) return false;
      advanceTo(alive => browse.play(previous, alive), true);
      return true;
    }
    if (!canControl()) {
      if (action === "next" && !repeat) return advance();
      return action === "moveDown" && !repeat && !!browser?.open("titles", true);
    }
    const move = action === "moveLeft" || action === "moveUp" ? -1 : action === "moveRight" || action === "moveDown" ? 1 : 0;
    if (controlsMenu?.active()) {
      if (!move && action !== "select") return false;
      if ((action === "moveLeft" || action === "moveRight") && controlsMenu.adjust(move)) return true;
      controlsMenu.navigate(move, repeat);
      return true;
    }
    if (upcoming?.visible() && !repeat && action === "moveUp" && host.querySelector(".native-transport")?.contains(document.activeElement)) {
      host.querySelector<HTMLElement>("#up-next-stay")?.focus();
      return true;
    }
    if (intro?.navigate(action, repeat, document.activeElement)) return true;
    if (!repeat && action === "info") { showInfo(); return true; }
    if (!repeat && action === "sources" && browser) return browser.open("sources", true);
    if (!repeat && action === "moveDown" && browser &&
        host.querySelector(".native-transport")?.contains(document.activeElement)) return browser.open("titles", true);
    const seek = action === "seekBack" || action === "seekForward";
    if (repeat && !move && !seek) return false;
    if (move || action === "select") {
      const buttons = Array.from(host.querySelectorAll<HTMLButtonElement>("button[data-native-action], .native-transport #pl-sources, .up-next-actions button"))
        .filter(button => !button.disabled && !button.closest("[hidden], [inert]"));
      const pause = buttons.find(button => button.dataset.nativeAction === "pause");
      if (!pause) return false;
      const hidden = host.querySelector<HTMLElement>(".native-transport")?.style.opacity === "0";
      const index = hidden && !document.activeElement?.closest(".up-next-actions") ? -1 : buttons.findIndex(button => button === document.activeElement);
      revealChrome(host);
      if (index < 0) pause.focus();
      else if (move) buttons[index + move]?.focus();
      else buttons[index]?.click();
      return true;
    }
    if (seek) {
      const delta = SEEK_STEP_SECONDS * multiplier;
      if (!Number.isFinite(delta) || delta <= 0) return false;
      seekBy(action === "seekBack" ? -delta : delta);
    } else if (action === "playPause") void togglePause(host, canControl);
    else if (action === "next" && options.onNextEpisode) { advance(); return true; }
    else return false;
    revealChrome(host);
    return true;
  };

  if (gamepadHandler) shortcuts?.bindPad(gamepadHandler);
  // A keyboard launch can leave the button behind the overlay focused. Do not steal focus if
  // the viewer moved it while the native file was starting, or if an editor or dialog owns it.
  if (shortcuts && launcher instanceof HTMLElement && document.activeElement === launcher &&
      !host.contains(launcher) && launcher.matches("button, a, [role=button]") && shortcuts.canFocus()) {
    const transport = host.querySelector<HTMLElement>(".native-transport")!;
    transport.tabIndex = -1;
    transport.setAttribute("role", "group");
    transport.setAttribute("aria-label", "Playback controls");
    shortcutLauncher = () => host.contains(document.activeElement) && shortcuts.canFocus() ? launcher : null;
    transport.focus({ preventScroll: true });
  }

  const ownsMonitor = () => {
    if (retired || mine !== session) return false;
    if (current() && (requestedNext || options.canControl?.() !== false)) return true;
    retired = true;
    upcoming?.dispose();
    upcoming = undefined;
    dismissAdvisory?.();
    seasonFiles?.dispose();
    tracks?.dispose(false);
    replay?.dispose();
    together?.dispose();
    intro?.dispose();
    titleSkips?.dispose();
    scenes?.dispose();
    sound?.dispose();
    retireNativeProblem();
    controlsMenu?.close(false);
    info?.dismiss(false);
    stopMonitoring();
    return false;
  };
  let advisory = options.live ? undefined : options.advisory;
  // Event registration can hang independently of the command bridge. Start polling immediately.
  void onNativeProgress((progress, sessionBound) => {
    if (!ownsMonitor() || seeksPending > 0 || progress.durationMs <= 0) return;
    position = { seconds: progress.positionMs / 1000, duration: progress.durationMs / 1000 };
    renderTime(host);
    if (!sessionBound || requestedNext) return;
    seekLanding = null;
    if (awaitingResume && position.seconds < initialTime - 0.25) return;
    const landed = confirmedSeek;
    confirmedSeek = false;
    awaitingResume = false;
    episodeClock = { ...position, at: playingTime() };
    intro?.progress({ ...progress, paused });
    upcoming?.refresh();
    // A launch or saved position alone says nothing about actual progress.
    const advanced = previousSample !== undefined && position.seconds > previousSample;
    if (advanced) reportStart("started");
    if (advanced && !retireWindow && displayViewer && browse && item && replayId &&
        (replayType === "movie" || (replayType === "series" && replayEpisode && replayEpisode !== replayId))) {
      const available = () => canControl() && displayViewer.current() && misses < 2 && !atEnd &&
        item === options.item && item.id === replayId && item.type === replayType && item.resumeId === replayEpisode &&
        browse.item.id === replayId && browse.item.type === replayType && browse.current() &&
        (replayType !== "series" || browse.episode?.id === replayEpisode);
      if (available()) {
        const menu = desktop.playerWindow(true, available);
        if (menu) {
          const off = onSessionAuthority(menu.dispose);
          retireWindow = () => { off(); menu.dispose(); retireWindow = undefined; };
        }
      }
    }
    previousSample = position.seconds;
    if (advanced && advisory && item && !paused && progress.positionMs > 0 && progress.positionMs < progress.durationMs && canControl()) {
      try { dismissAdvisory = advisory(host, canControl, item); }
      catch { /* A local notice cannot interrupt progress reporting. */ }
      advisory = undefined;
    }
    replay?.progress(progress);
    scenes?.progress(progress.durationMs);
    transferTime = position.seconds;
    coverage?.sample(position.seconds, position.duration);
    problem?.sample(true);
    // The store removes a nearly finished item. Wait for confirmed EOF before making that change.
    if (progress.positionMs / progress.durationMs >= FINISHED_FRACTION) {
      nearEnd = { at: performance.now(), duration: position.duration };
    } else {
      nearEnd = null;
      if (item && !live && !options.providerBound) recordProgress(item, position.seconds, position.duration, admitted, undefined, options.nextAfterFinish, landed);
    }
  }).then(off => {
    if (ownsMonitor()) unlisten = off;
    else off();
  });

  let pending: { expired: boolean } | null = null;
  const missed = () => {
    nearEnd = null;
    seekLanding = null;
    coverage?.interrupt();
    if (++misses === 2) {
      retireWindow?.();
      episodeClock = null;
      intro?.clear();
      upcoming?.clear();
      problem?.sample();
      setStatus(host, "Playback status unavailable. You can still use the controls or go back.");
      revealChrome(host);
    }
  };
  const pollStatus = async () => {
    if (!ownsMonitor() || seeksPending > 0) return;
    // An invoke cannot be cancelled. Discard its late reply without piling more calls behind it.
    if (pending) {
      pending.expired = true;
      info?.update(readInfo());
      missed();
      return;
    }
    const poll = { expired: false, revision: seekRevision };
    pending = poll;
    const requestedAt = performance.now();
    const panel = !document.hidden && canControl() ? info : undefined;
    const recordDetails = problem?.desktopDetails();
    const status = await nativeStatus(!!panel || !!recordDetails, !!panel).catch(() => null);
    pending = null;
    if (!ownsMonitor() || poll.expired || poll.revision !== seekRevision) return;
    if (panel && panel === info && !document.hidden && canControl()) {
      panel.update(readInfo(status?.state === "playing" && performance.now() - requestedAt < STATUS_POLL_MS
        ? status.details : undefined, paused));
    }
    if (!status || performance.now() - requestedAt >= STATUS_POLL_MS) {
      missed();
      return;
    }
    if (status.state === "playing") {
      void replay?.checkCaptions();
      void tracks?.refresh();
      const recovered = misses >= 2;
      misses = 0;
      if (recovered) {
        void intro?.sample();
        setStatus(host, "");
        revealChrome(host);
      }
      recordDetails?.(decoderCategory(status.details));
      return;
    }
    if (status.state === "failed") {
      // Legacy shells can stop the player but cannot attribute a failure to this file.
      if ("sessionId" in status && status.sessionId) reportStart("desktop");
      ++session;
      setStatus(host, "Playback stopped unexpectedly.");
      teardown(true);
      wireBackOnly(host, playbackCurrent);
      failedMount = captureMount(host);
      problem?.failed();
      return;
    }
    // A stop, initial idle or legacy state without an explicit end only dismisses the overlay.
    const finished = status.reason === "eof" && nearEnd && performance.now() - nearEnd.at < MAX_PROGRESS_AGE_MS;
    if (item && !live && !options.providerBound && finished && nearEnd && !requestedNext) {
      if (coverage?.sufficient()) admitted.movieEnd?.();
      recordProgress(item, nearEnd.duration, nearEnd.duration, admitted, undefined, options.nextAfterFinish);
    }
    const offer = finished && !requestedNext && !options.live && !options.onNextEpisode && browse?.postPlay &&
      !document.hidden && !browser?.panel() && !controlsMenu?.active() && !info && !problem?.panel();
    // A seek alone never earns completion credit. nativeStatus verifies the
    // EOF belongs to the active session before it reaches this handler.
    const elapsed = seekLanding ? playingTime() - seekLanding.at : 0;
    // mpv can confirm EOF after buffering without sending a final position while seeking.
    // Give a jump into the last step more time. A real sample or a missed status retires it.
    const tail = seekLanding ? seekLanding.duration - seekLanding.seconds : 0;
    // Compare the inclusive deadline in microseconds. A fractional clock origin
    // can otherwise put an exact 60-second interval just above 60,000 ms.
    const seekEnd = status.reason === "eof" && seekLanding !== null && elapsed >= 0 &&
      (tail <= SEEK_STEP_SECONDS ? Math.round(elapsed * 1000) <= 60_000_000 : elapsed < MAX_PROGRESS_AGE_MS) &&
      tail * 1000 <= elapsed + STATUS_POLL_MS;
    const automatic = (finished || seekEnd) && !requestedNext && options.onNextEpisode && !stayHere && !paused &&
      (options.upNext?.automatic() ?? true);
    const hide = (restore: boolean) => {
      postPlay = undefined;
      gamepadHandler = null;
      removeKeyHandler();
      if (host.childNodes.length) return;
      host.classList.add("hidden");
      host.setAttribute("aria-hidden", "true");
      if (restore && ownsEnd() && (!browse || browse.current()) && launcher instanceof HTMLElement && launcher.isConnected)
        launcher.focus({ preventScroll: true });
    };
    const present = (panel: typeof postPlay) => {
      postPlay = panel;
      if (!postPlay) return hide(false);
      gamepadHandler = postPlay.gamepad;
      keyHandler = event => {
        if (event.defaultPrevented || !postPlay?.key(event)) return;
        event.preventDefault();
        event.stopImmediatePropagation();
      };
      document.addEventListener("keydown", keyHandler, true);
    };
    // Release the file and its monitor immediately. Keep the same three buttons
    // for manual playback or a pointer press spanning the final native sample.
    if (finished && !automatic && !requestedNext && !paused && !document.hidden && !panelOpen() &&
        upcoming?.visible() && upcoming.refresh()) {
      const card = upcoming;
      upcoming = undefined;
      atEnd = true;
      nextGeneration = ++session;
      teardown();
      void stopTorrent();
      for (const node of Array.from(host.childNodes)) if (node !== card.root) node.remove();
      if (!card.refresh()) { card.dispose(); card.root.remove(); return hide(false); }
      card.root.setAttribute("role", "dialog");
      card.root.setAttribute("aria-modal", "true");
      return present(endPanel(host, card.root, card.buttons, restore => { card.dispose(); hide(restore); }));
    }
    const stopped = closeNative();
    // A manual Next may still be fetching. Only this session's natural end carries it over.
    if (status.reason === "eof") nextGeneration = session;
    if (automatic) void stopped.then(() => {
      if ((options.upNext?.automatic() ?? true) && options.onNextEpisode) advanceTo(options.onNextEpisode);
    });
    if (offer && browse) void stopped.then(() => {
      // Wait for transport teardown without holding the host. A replacement play, bridge or viewer wins.
      if (!current() || options.canControl?.() === false || !browse.current()) return;
      host.classList.remove("hidden");
      host.setAttribute("aria-hidden", "false");
      present(showPostPlay(host, browse, ownsEnd, hide));
    });
  };
  // The existing single-flight monitor owns all native samples, even when the panel is open.
  refresh = () => {
    if (pending || statusTimer === null) return;
    // A press just before the scheduled tick must still get a full response window.
    clearInterval(statusTimer);
    statusTimer = setInterval(pollStatus, STATUS_POLL_MS);
    void pollStatus();
  };
  statusTimer = setInterval(pollStatus, STATUS_POLL_MS);
}
