import type Hls from "hls.js";
import { icon } from "./icons";
import { escapeHtml } from "./dom";
import { getSettings, updateSettings } from "./settings";
import { skipLabel } from "./skip";
import { createTimingSurfaces, type TimingAction, type TimingSnapshot } from "./playerTiming";
import { NOTICE_SECONDS, TIMING_COPY } from "./subtitleTimingContract";

// A full custom control chrome for the web player's <video>, replacing the bare native controls. Built in
// the app's vanilla-DOM idiom (no player library, so ~0 extra bundle and it matches the design tokens):
//   - scrubber with played + buffered fills, drag-to-seek, and a hover time tooltip
//   - play/pause + skip back/forward, current/total time
//   - volume (mute + slider), remembered across sessions
//   - a settings menu: Quality (from hls.js levels), Speed, Audio track (from hls.js audio tracks)
//   - an in-player Subtitles menu (the loaded <track>s, styled by the app's subtitle settings), with the
//     subtitle Timing group, its frame rate list and line picker, and the "Time it by ear" bar (playerTiming.ts),
//     and "Add subtitle file" (a hidden file picker, plus a file dropped on the player)
//   - Picture in Picture, Cast (Remote Playback API), Fullscreen
//   - a buffering spinner, click-to-toggle, double-click fullscreen, and auto-hide on inactivity
// player.ts owns the media (HLS attach, subtitles, resume/progress); this owns the UI. The two talk via the
// returned controller: setHls() wires the quality/audio menus once hls.js is up; refreshSubtitles() rebuilds
// the CC menu as <track>s arrive.

// v2: v1 could contain a `muted: true` written from the autoplay auto-mute (not a real user choice), which
// made every later mobile session start silently with no unmute affordance. Bumping the key drops that
// poisoned state so affected devices reset to sound-on; going forward the auto-mute is never persisted.
const VOL_KEY = "vortx.web.player.volume.v2";
const ASPECT_KEY = "vortx.web.player.aspect.v1";
const SPEEDS = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2];
// Aspect / zoom, mirroring the apps' "Aspect Ratio" panel (original / fill / stretch).
const ASPECTS: Array<{ label: string; value: "contain" | "cover" | "fill" }> = [
  { label: "Fit", value: "contain" },
  { label: "Fill (crop)", value: "cover" },
  { label: "Stretch", value: "fill" },
];
// Sleep timer presets (minutes); the player pauses when the timer elapses.
const SLEEPS: Array<{ label: string; mins: number }> = [
  { label: "Off", mins: 0 },
  { label: "15 min", mins: 15 },
  { label: "30 min", mins: 30 },
  { label: "45 min", mins: 45 },
  { label: "1 hour", mins: 60 },
];
// In-player subtitle size presets (the apps expose size in the player; web stores it in settings).
const SUB_SIZES: Array<{ label: string; scale: number }> = [
  { label: "Small", scale: 0.8 },
  { label: "Medium", scale: 1 },
  { label: "Large", scale: 1.3 },
  { label: "Huge", scale: 1.6 },
];
const HIDE_AFTER_MS = 3000;
/** How long a subtitle timing notice stays on screen (design 5.10). */
const TIMING_NOTICE_MS = NOTICE_SECONDS * 1000;

/** A known segment in seconds. Its kind controls the skip button label, not playback completion. */
export interface SkipSegment {
  kind: "intro" | "recap" | "credits" | "preview";
  start: number;
  end: number;
}

export interface PlayerControlsCtx {
  title: string;
  skipStep: number;
  /** Intro / outro segments for a Skip button (empty when none are known). */
  skipSegments?: SkipSegment[];
  /** Show a Next Episode affordance (series with a following episode). */
  hasNextEpisode?: boolean;
  /** Play the next episode. */
  onNextEpisode?: () => void;
  /** Manually advance to the next fallback source (present only when a fallback exists). */
  onTryNextSource?: () => void;
  onSelectSubtitle: (track: TextTrack | null) => void;
  /** The subtitle timing for the Timing group: the machine, its status line and the app file it times. */
  timing?: () => TimingSnapshot | null;
  /** Ask for a timing change from the Timing group or a tool; false when nothing changed. */
  onTimingAction?: (action: TimingAction) => boolean;
  /** A subtitle file the viewer picked or dropped on the player, unread. Absent: no "Add subtitle file". */
  onSubtitleFile?: (file: File) => void;
}

export interface PlayerController {
  /** Wire the Quality + Audio-track menus from an hls.js instance (call once it exists; null for direct). */
  setHls(hls: Hls | null): void;
  /** Rebuild the Subtitles menu from the video's current text tracks (call after tracks are added). */
  refreshSubtitles(): void;
  /** Flag that the player auto-muted for autoplay (shows the tap-to-unmute pill). */
  setAutoMuted(on: boolean): void;
  /** Read-and-clear the auto-muted flag: true only if WE auto-muted (so a user gesture may restore sound). */
  consumeAutoMuted(): boolean;
  /** Show a transient toast (e.g. an honest "switched source" message). */
  toast(msg: string): void;
  /** Show a subtitle timing notice (design 5.10) in its one quiet slot for NOTICE_SECONDS. A newer notice
   *  replaces the one showing and gets its own full time. */
  timingNotice(text: string): void;
  /** Close the innermost open player surface, as Escape does: the ear bar, else a Timing view inside the
   *  Subtitles menu (back to its main list), else an open menu. False when none was open. For a key that is not
   *  Escape, such as a TV remote's BACK. */
  dismissSurface(): boolean;
  /** Update the Timing group's status line, and close a timing tool opened for a subtitle no longer showing. */
  setTimingStatus(text: string): void;
  /** Show (or update) a persistent on-player notice - the honest "browser can't decode this audio" message. */
  notice(message: string): void;
  /** Replace the intro/outro skip segments after mount (they are fetched off the click -> play gesture path
   *  so autoplay-with-sound isn't broken, then fed in here once resolved). */
  setSkipSegments(segments: SkipSegment[]): void;
  /** Remove listeners + timers. */
  dispose(): void;
}

/** The data-action and data-value of the menu item that has focus, so a redrawn menu can keep it. */
function focusedItem(menu: HTMLElement): { action: string; value: string } | null {
  const active = document.activeElement;
  if (!(active instanceof HTMLElement) || !menu.contains(active) || !active.dataset.action) return null;
  return { action: active.dataset.action, value: active.dataset.value ?? "" };
}

/** Focus the redrawn item that matches the one focused before the redraw. It is where it was, so the menu is
 *  not scrolled to it: a viewer who scrolled the menu away from the focused item keeps their place. */
function refocus(menu: HTMLElement, item: { action: string; value: string } | null): void {
  if (!item) return;
  Array.from(menu.querySelectorAll<HTMLElement>("[data-action]"))
    .find((candidate) => candidate.dataset.action === item.action && (candidate.dataset.value ?? "") === item.value)
    ?.focus({ preventScroll: true });
}

/** mm:ss, or h:mm:ss past an hour. NaN/Infinity render as a stable placeholder. */
function fmt(sec: number): string {
  if (!isFinite(sec) || sec < 0) return "0:00";
  const s = Math.floor(sec % 60);
  const m = Math.floor((sec / 60) % 60);
  const h = Math.floor(sec / 3600);
  const mm = h ? String(m).padStart(2, "0") : String(m);
  return (h ? `${h}:` : "") + `${mm}:${String(s).padStart(2, "0")}`;
}

function menuItems(rows: Array<{ label: string; value: string; active: boolean }>, action: string): string {
  return rows
    .map(
      (r) =>
        `<button class="pl-menu-item${r.active ? " is-active" : ""}" role="menuitemradio" aria-checked="${r.active}" data-action="${action}" data-value="${escapeHtml(r.value)}">${escapeHtml(r.label)}</button>`,
    )
    .join("");
}

export function mountControls(host: HTMLElement, video: HTMLVideoElement, ctx: PlayerControlsCtx): PlayerController {
  let hls: Hls | null = null;
  let hideTimer = 0;
  let scrubbing = false;
  let openMenu: "settings" | "subs" | null = null;
  let sleepTimer = 0;
  let sleepMins = 0;
  let autoMuted = false; // set when the player muted itself for autoplay (drives the tap-for-sound scrim)
  let skipSegments = ctx.skipSegments ?? []; // replaced post-mount via the controller (fetched off the gesture path)

  const remotePlayback = (video as unknown as { remote?: { state?: string } }).remote;
  const canCast = typeof remotePlayback === "object" && remotePlayback !== null && "watchAvailability" in (remotePlayback as object);

  const stageRoot = document.createElement("div");
  stageRoot.className = "pl-stage";
  stageRoot.id = "pl-stage";
  stageRoot.innerHTML = `
      <div class="pl-spinner" id="pl-spinner" aria-hidden="true"></div>
      <div class="pl-toptint" aria-hidden="true"></div>
      <div class="pl-bottomtint" aria-hidden="true"></div>

      <div class="pl-top">
        <button class="pl-icon pl-back" data-action="close-player" aria-label="Back" aria-keyshortcuts="Escape" title="Back (Escape)">${icon("chevron-left") || "‹"}<span>Back</span></button>
        <div class="pl-title" id="pl-title"></div>
      </div>

      <button class="pl-unmute" id="pl-unmute" hidden aria-label="Tap for sound">${icon("volume-x") || "🔇"}<span>Tap for sound</span></button>

      <div class="pl-corner">
        <button class="pl-skipseg" id="pl-skipseg" hidden aria-keyshortcuts="S" title="Skip segment (S)"></button>
        ${ctx.hasNextEpisode ? `<button class="pl-next" id="pl-next" aria-label="Next episode" aria-keyshortcuts="N" title="Next episode (N)">${icon("fast-forward") || "⟳"}<span>Next Episode</span></button>` : ""}
      </div>

      <div class="pl-center">
        <button class="pl-icon pl-skip" id="pl-rew" aria-label="Skip back ${escapeHtml(String(ctx.skipStep))} seconds" aria-keyshortcuts="ArrowLeft J" title="Skip back (Left Arrow/J)">${icon("rewind") || "⟲"}<small>${escapeHtml(String(ctx.skipStep))}</small></button>
        <button class="pl-icon pl-bigplay" id="pl-bigplay" aria-label="Play/pause" aria-keyshortcuts="Space K" title="Play/pause (Space/K)"></button>
        <button class="pl-icon pl-skip" id="pl-ff" aria-label="Skip forward ${escapeHtml(String(ctx.skipStep))} seconds" aria-keyshortcuts="ArrowRight L" title="Skip forward (Right Arrow/L)">${icon("fast-forward") || "⟳"}<small>${escapeHtml(String(ctx.skipStep))}</small></button>
      </div>

      <div class="pl-bottom">
        <div class="pl-seek" id="pl-seek" role="slider" tabindex="0" aria-label="Seek" aria-keyshortcuts="ArrowLeft ArrowRight" aria-valuemin="0" aria-valuemax="0" aria-valuenow="0" title="Seek (Left/Right Arrow)">
          <div class="pl-seek-track"><div class="pl-seek-buffered" id="pl-buffered"></div><div class="pl-seek-played" id="pl-played"></div><div class="pl-seek-handle" id="pl-handle"></div></div>
          <div class="pl-seek-tip" id="pl-tip" aria-hidden="true">0:00</div>
        </div>
        <div class="pl-bar">
          <button class="pl-icon" id="pl-play" aria-label="Play/pause" aria-keyshortcuts="Space K" title="Play/pause (Space/K)"></button>
          <div class="pl-vol">
            <button class="pl-icon" id="pl-mute" aria-label="Mute" aria-keyshortcuts="M" title="Mute/unmute (M)"></button>
            <input class="pl-vol-slider" id="pl-vol" type="range" min="0" max="1" step="0.05" value="1" aria-label="Volume" aria-keyshortcuts="ArrowUp ArrowDown" title="Volume (Up/Down Arrow)" />
          </div>
          <div class="pl-time"><span id="pl-cur">0:00</span> <span class="pl-time-sep">/</span> <span id="pl-dur">0:00</span></div>
          <div class="pl-spacer"></div>
          <button class="pl-icon" id="pl-subs-btn" aria-label="Subtitles" aria-haspopup="true" aria-keyshortcuts="C T" title="Subtitles (C toggles preferred track; T opens menu)">${icon("subtitles") || "CC"}</button>
          <button class="pl-icon" id="pl-snap" aria-label="Save frame">${icon("camera") || "▣"}</button>
          <button class="pl-icon" id="pl-settings-btn" aria-label="Playback settings" aria-haspopup="true" aria-keyshortcuts="I" title="Playback settings (I; Escape closes menus)">${icon("settings") || "⚙"}</button>
          ${canCast ? `<button class="pl-icon" id="pl-cast" aria-label="Cast">${icon("cast") || "▶"}</button>` : ""}
          <button class="pl-icon" id="pl-pip" aria-label="Picture in picture" aria-keyshortcuts="P" title="Picture in picture (P)">${icon("pip") || "⧉"}</button>
          <button class="pl-icon" id="pl-fs" aria-label="Fullscreen" aria-keyshortcuts="F" title="Fullscreen (F)">${icon("fullscreen") || "⤢"}</button>
        </div>
      </div>

      <div class="pl-menu" id="pl-menu-settings" role="menu" hidden></div>
      <div class="pl-menu" id="pl-menu-subs" role="menu" hidden></div>
      <div class="pl-earbar" id="pl-earbar" role="group" aria-labelledby="pl-earbar-prompt" hidden></div>
      <div class="pl-timing-notice" id="pl-timing-notice" role="status" aria-live="polite" hidden></div>
      ${ctx.onSubtitleFile ? '<input class="pl-subfile" id="pl-subfile" type="file" hidden tabindex="-1" aria-hidden="true">' : ""}`;
  host.appendChild(stageRoot);
  // Set the (untrusted, add-on-supplied) title as plain text so it can never be reinterpreted as HTML.
  const titleEl = stageRoot.querySelector<HTMLElement>("#pl-title");
  if (titleEl) titleEl.textContent = ctx.title;

  const $ = <T extends HTMLElement = HTMLElement>(id: string) => host.querySelector<T>("#" + id);
  const stage = $("pl-stage")!;
  const seek = $("pl-seek")!;
  const played = $("pl-played")!;
  const buffered = $("pl-buffered")!;
  const handle = $("pl-handle")!;
  const tip = $("pl-tip")!;
  const settingsMenu = $("pl-menu-settings")!;
  const subsMenu = $("pl-menu-subs")!;
  const earBar = $("pl-earbar")!;
  const timingNoticeEl = $("pl-timing-notice")!;

  const PLAY = icon("play") || "►";
  const PAUSE = icon("pause") || "❚❚";

  // ---- restore remembered volume ----
  try {
    const v = JSON.parse(localStorage.getItem(VOL_KEY) ?? "null") as { volume?: number; muted?: boolean } | null;
    if (v && typeof v.volume === "number") video.volume = Math.min(1, Math.max(0, v.volume));
    if (v && typeof v.muted === "boolean") video.muted = v.muted;
  } catch {
    /* default volume */
  }

  // ---- restore aspect (object-fit) ----
  try {
    const a = localStorage.getItem(ASPECT_KEY);
    if (a === "contain" || a === "cover" || a === "fill") video.style.objectFit = a;
  } catch {
    /* default fit */
  }

  // ---- play/pause ----
  const togglePlay = () => {
    if (video.paused || video.ended) void video.play().catch(() => undefined);
    else video.pause();
  };
  const renderPlay = () => {
    const m = video.paused ? PLAY : PAUSE;
    const label = video.paused ? "Play" : "Pause";
    const playButton = $("pl-play")!;
    const bigPlayButton = $("pl-bigplay")!;
    playButton.innerHTML = m;
    bigPlayButton.innerHTML = video.paused ? PLAY : PAUSE;
    playButton.setAttribute("aria-label", `${label} (Space/K)`);
    bigPlayButton.setAttribute("aria-label", `${label} (Space/K)`);
    stage.classList.toggle("is-paused", video.paused);
  };
  $("pl-play")!.addEventListener("click", togglePlay);
  $("pl-bigplay")!.addEventListener("click", togglePlay);
  $("pl-rew")!.addEventListener("click", () => (video.currentTime = Math.max(0, video.currentTime - ctx.skipStep)));
  $("pl-ff")!.addEventListener("click", () => (video.currentTime = Math.min(video.duration || Infinity, video.currentTime + ctx.skipStep)));

  // ---- seek (played + buffered + drag + hover tip) ----
  const pctFromEvent = (clientX: number) => {
    const r = seek.getBoundingClientRect();
    return Math.min(1, Math.max(0, (clientX - r.left) / r.width));
  };
  const renderProgress = () => {
    const d = video.duration;
    if (!isFinite(d) || d <= 0) return;
    played.style.width = `${(video.currentTime / d) * 100}%`;
    handle.style.left = `${(video.currentTime / d) * 100}%`;
    let end = 0;
    for (let i = 0; i < video.buffered.length; i++) {
      if (video.buffered.start(i) <= video.currentTime) end = Math.max(end, video.buffered.end(i));
    }
    buffered.style.width = `${(end / d) * 100}%`;
    seek.setAttribute("aria-valuemax", String(Math.floor(d)));
    seek.setAttribute("aria-valuenow", String(Math.floor(video.currentTime)));
    seek.setAttribute("aria-valuetext", fmt(video.currentTime));
  };
  const seekTo = (clientX: number) => {
    const d = video.duration;
    if (isFinite(d) && d > 0) video.currentTime = pctFromEvent(clientX) * d;
  };
  seek.addEventListener("pointerdown", (e) => {
    scrubbing = true;
    seek.setPointerCapture(e.pointerId);
    seekTo(e.clientX);
  });
  seek.addEventListener("pointermove", (e) => {
    const d = video.duration;
    if (isFinite(d) && d > 0) {
      tip.textContent = fmt(pctFromEvent(e.clientX) * d);
      tip.style.left = `${pctFromEvent(e.clientX) * 100}%`;
    }
    if (scrubbing) seekTo(e.clientX);
  });
  const endScrub = () => (scrubbing = false);
  seek.addEventListener("pointerup", endScrub);
  seek.addEventListener("pointercancel", endScrub);

  // ---- volume ----
  const volSlider = $<HTMLInputElement>("pl-vol")!;
  const renderVolume = () => {
    volSlider.value = String(video.muted ? 0 : video.volume);
    const off = video.muted || video.volume === 0;
    const muteButton = $("pl-mute")!;
    muteButton.innerHTML = off ? icon("volume-x") || "🔇" : video.volume < 0.5 ? icon("volume-1") || "🔉" : icon("volume-2") || "🔊";
    muteButton.setAttribute("aria-label", `${off ? "Unmute" : "Mute"} (M)`);
    try {
      // Persist the user's real intent, NOT an autoplay auto-mute: while auto-muted, save muted:false so the
      // next session starts sound-on (the tap-to-unmute path still restores audio this session). A genuine
      // user mute (mute button / volume 0) has autoMuted === false and is remembered as before.
      localStorage.setItem(VOL_KEY, JSON.stringify({ volume: video.volume, muted: autoMuted ? false : video.muted }));
    } catch {
      /* best-effort */
    }
  };
  $("pl-mute")!.addEventListener("click", () => (video.muted = !video.muted));
  volSlider.addEventListener("input", () => {
    video.volume = Number(volSlider.value);
    video.muted = video.volume === 0;
  });

  // ---- time ----
  const renderTime = () => {
    $("pl-cur")!.textContent = fmt(video.currentTime);
    $("pl-dur")!.textContent = fmt(video.duration);
  };

  // ---- fullscreen / pip / cast ----
  $("pl-fs")!.addEventListener("click", () => {
    if (document.fullscreenElement) void document.exitFullscreen().catch(() => undefined);
    else void host.requestFullscreen().catch(() => undefined);
  });
  $("pl-pip")!.addEventListener("click", () => {
    if (document.pictureInPictureElement) void document.exitPictureInPicture().catch(() => undefined);
    else if (document.pictureInPictureEnabled) void video.requestPictureInPicture().catch(() => undefined);
  });
  $("pl-cast")?.addEventListener("click", () => {
    (video as unknown as { remote?: { prompt?: () => Promise<void> } }).remote?.prompt?.().catch(() => undefined);
  });

  // ---- next episode ----
  $("pl-next")?.addEventListener("click", () => ctx.onNextEpisode?.());

  // ---- skip intro / outro ----
  // The button is shown only while playback is inside a known segment; clicking it jumps past the segment.
  const skipBtn = $("pl-skipseg");
  let activeSeg: SkipSegment | null = null;
  const renderSkip = () => {
    if (!skipBtn) return;
    const t = video.currentTime;
    const seg = skipSegments.find((s) => t >= s.start && t < s.end - 0.5) ?? null;
    if (seg === activeSeg) return;
    activeSeg = seg;
    if (seg) {
      skipBtn.textContent = skipLabel(seg.kind);
      skipBtn.setAttribute("aria-label", `${skipLabel(seg.kind)} (S)`);
      skipBtn.title = `${skipLabel(seg.kind)} (S)`;
      skipBtn.hidden = false;
    } else {
      skipBtn.hidden = true;
    }
  };
  skipBtn?.addEventListener("click", () => {
    if (activeSeg) video.currentTime = activeSeg.end;
    renderSkip();
  });

  // ---- tap-to-unmute pill (D6 autoplay) ----
  const unmuteBtn = $("pl-unmute");
  const hideUnmute = () => {
    autoMuted = false;
    if (unmuteBtn) unmuteBtn.hidden = true;
  };
  unmuteBtn?.addEventListener("click", (e) => {
    e.stopPropagation();
    video.muted = false;
    if (video.volume === 0) video.volume = 1;
    hideUnmute();
  });

  // ---- menus ----
  const closeMenus = () => {
    settingsMenu.hidden = true;
    subsMenu.hidden = true;
    openMenu = null;
    timing.menuClosed();
  };
  const buildSettingsMenu = () => {
    const sections: string[] = [];
    // Quality (hls levels). -1 == Auto. levels[].height gives the resolution.
    const levels = (hls?.levels ?? []) as Array<{ height?: number; bitrate?: number }>;
    if (levels.length > 1) {
      const cur = hls ? hls.currentLevel : -1;
      const rows = [{ label: "Auto", value: "-1", active: cur === -1 }].concat(
        levels.map((l, i) => ({
          label: l.height ? `${l.height}p` : l.bitrate ? `${Math.round(l.bitrate / 1000)} kbps` : `Level ${i + 1}`,
          value: String(i),
          active: cur === i,
        })),
      );
      sections.push(`<div class="pl-menu-h">Quality</div>${menuItems(rows, "player-quality")}`);
    }
    // Audio tracks (hls). Only when there's a real choice.
    const audio = (hls?.audioTracks ?? []) as Array<{ name?: string; lang?: string }>;
    if (audio.length > 1 && hls) {
      const curA = hls.audioTrack;
      const rows = audio.map((a, i) => ({ label: a.name || a.lang || `Audio ${i + 1}`, value: String(i), active: curA === i }));
      sections.push(`<div class="pl-menu-h">Audio</div>${menuItems(rows, "player-audio")}`);
    }
    // Speed (always available).
    const rate = video.playbackRate || 1;
    const speedRows = SPEEDS.map((s) => ({ label: s === 1 ? "Normal" : `${s}x`, value: String(s), active: Math.abs(s - rate) < 0.01 }));
    sections.push(`<div class="pl-menu-h">Speed</div>${menuItems(speedRows, "player-speed")}`);
    // Aspect ratio / zoom (object-fit), mirroring the apps' Aspect Ratio panel.
    const fit = video.style.objectFit || "contain";
    const aspectRows = ASPECTS.map((a) => ({ label: a.label, value: a.value, active: fit === a.value }));
    sections.push(`<div class="pl-menu-h">Aspect Ratio</div>${menuItems(aspectRows, "player-aspect")}`);
    // Sleep timer: pause playback after the chosen delay.
    const sleepRows = SLEEPS.map((s) => ({ label: s.label, value: String(s.mins), active: sleepMins === s.mins }));
    sections.push(`<div class="pl-menu-h">Sleep Timer</div>${menuItems(sleepRows, "player-sleep")}`);
    settingsMenu.innerHTML = sections.join("");
  };
  const buildSubsMenu = () => {
    const focused = focusedItem(subsMenu);
    if (timing.view() !== "main") {
      // A Timing view (the frame rate list or the line picker) is drawn in place of the menu's main list.
      subsMenu.innerHTML = timing.viewMarkup();
      if (!timing.afterRender()) refocus(subsMenu, focused);
      return;
    }
    const tracks = Array.from(video.textTracks).filter((t) => t.kind === "subtitles" || t.kind === "captions");
    const anyShowing = tracks.some((t) => t.mode === "showing");
    const rows = [{ label: "Off", value: "-1", active: !anyShowing }].concat(
      tracks.map((t, i) => ({ label: t.label || (t.language || `Track ${i + 1}`).toUpperCase(), value: String(i), active: t.mode === "showing" })),
    );
    // In-player subtitle style (size + background), mirroring the apps' Subtitle Settings panel. These map
    // to the global subtitle settings, applied live to the video's cues via CSS vars.
    const s = getSettings();
    const sizeRows = SUB_SIZES.map((z) => ({ label: z.label, value: String(z.scale), active: Math.abs(s.subtitleScale - z.scale) < 0.05 }));
    const bgRows = [
      { label: "On", value: "box", active: s.subtitleEdge === "box" },
      { label: "Off", value: "outline", active: s.subtitleEdge !== "box" },
    ];
    // "Add subtitle file" ends the subtitle list, whether or not this source has subtitles.
    const addFile = ctx.onSubtitleFile
      ? `<button class="pl-menu-item" role="menuitem" data-action="player-subtitle-file">${escapeHtml(TIMING_COPY.R_ADD_FILE)}</button>`
      : "";
    subsMenu.innerHTML =
      `<div class="pl-menu-h">Subtitles</div>${tracks.length ? menuItems(rows, "player-subtitle") : '<div class="pl-menu-empty">No subtitles for this source</div>'}${addFile}` +
      timing.groupMarkup(anyShowing) +
      `<div class="pl-menu-h">Size</div>${menuItems(sizeRows, "player-subsize")}` +
      `<div class="pl-menu-h">Background</div>${menuItems(bgRows, "player-subbg")}`;
    if (!timing.afterRender()) refocus(subsMenu, focused);
  };
  // The subtitle Timing group and its tools: drawn in the Subtitles menu, plus the ear bar of their own.
  const timing = createTimingSurfaces({
    video,
    menu: subsMenu,
    earBar,
    snapshot: () => ctx.timing?.() ?? null,
    act: (action) => ctx.onTimingAction?.(action) ?? false,
    notice: (text) => showTimingNotice(text),
    renderMenu: () => {
      if (openMenu === "subs") buildSubsMenu();
    },
    closeMenus: () => closeMenus(),
    restoreFocus: () => $("pl-subs-btn")?.focus(),
  });
  $("pl-settings-btn")!.addEventListener("click", () => {
    const show = openMenu !== "settings";
    timing.closeEar();
    closeMenus();
    if (show) {
      buildSettingsMenu();
      settingsMenu.hidden = false;
      openMenu = "settings";
    }
  });
  $("pl-subs-btn")!.addEventListener("click", () => {
    const show = openMenu !== "subs";
    timing.closeEar();
    closeMenus();
    if (show) {
      buildSubsMenu();
      subsMenu.hidden = false;
      openMenu = "subs";
    }
  });

  // Arrows inside the open surface: Up and Down through a menu's items (past the end of the line picker's list,
  // more lines; past its first line, its search box; a pointer or touch viewer gets more lines by scrolling the
  // list), Left and Right across the ear bar. Enter is the focused button's own activation.
  const navigateSurface = (e: KeyboardEvent): boolean => {
    if (e.altKey || e.ctrlKey || e.metaKey || e.shiftKey) return false;
    if (timing.earOpen()) {
      return (e.key === "ArrowLeft" || e.key === "ArrowRight") && timing.moveEarFocus(e.key === "ArrowRight" ? 1 : -1);
    }
    const menu = openMenu === "subs" ? subsMenu : openMenu === "settings" ? settingsMenu : null;
    if (!menu || (e.key !== "ArrowUp" && e.key !== "ArrowDown")) return false;
    if (e.target instanceof HTMLElement && typeof e.target.matches === "function" && e.target.matches("input[type=range]")) return false;
    const direction = e.key === "ArrowDown" ? 1 : -1;
    const items = Array.from(menu.querySelectorAll<HTMLElement>("button:not([disabled])"));
    if (items.length === 0) return false;
    const at = items.findIndex((item) => item === document.activeElement);
    const next = at < 0 ? (direction > 0 ? 0 : items.length - 1) : at + direction;
    if (next < 0 || next >= items.length) timing.extendLines(direction);
    else items[next]?.focus();
    return true;
  };

  // The innermost open surface closes first instead of the whole player: the ear bar, then a Timing view inside
  // the Subtitles menu, then a menu.
  const dismissSurface = (): boolean => {
    if (timing.escape()) return true;
    if (!openMenu) return false;
    closeMenus();
    return true;
  };

  // Escape: capture phase + immediate stop so this runs before (and suppresses) the global Escape handler in
  // main.ts whenever a surface is open. This listener is on document, as is main.ts's global player-close
  // listener; stopPropagation() alone does not prevent another listener on the same target from closing the
  // whole player too.
  const onDocKeydown = (e: KeyboardEvent) => {
    if (e.defaultPrevented || e.isComposing) return;
    const typingTarget = e.target instanceof HTMLElement &&
      (e.target.isContentEditable || (typeof e.target.matches === "function" && e.target.matches("textarea, select, input:not([type=range]), [role=textbox]")));
    if (e.key !== "Escape") {
      if (!typingTarget && navigateSurface(e)) {
        e.preventDefault();
        e.stopImmediatePropagation();
      }
      return;
    }
    if (dismissSurface()) {
      e.preventDefault();
      e.stopImmediatePropagation();
    } else if (typingTarget) {
      // A text field may consume Escape locally; do not let main.ts close the whole player behind it.
      e.stopImmediatePropagation();
    }
  };
  document.addEventListener("keydown", onDocKeydown, true);

  // Menu item clicks (delegated on the stage so rebuilt menus stay wired).
  stage.addEventListener("click", (e) => {
    const btn = (e.target as HTMLElement).closest<HTMLElement>("[data-action]");
    if (!btn) return;
    const action = btn.dataset.action;
    const value = btn.dataset.value ?? "";
    // A keyboard or remote activation is a click with no pointer detail.
    if (action && timing.click(action, value, (e as MouseEvent).detail > 0)) return;
    if (action === "player-quality" && hls) {
      hls.currentLevel = Number(value);
      buildSettingsMenu();
    } else if (action === "player-audio" && hls) {
      hls.audioTrack = Number(value);
      buildSettingsMenu();
    } else if (action === "player-speed") {
      video.playbackRate = Number(value);
      buildSettingsMenu();
    } else if (action === "player-subtitle") {
      const tracks = Array.from(video.textTracks).filter((t) => t.kind === "subtitles" || t.kind === "captions");
      ctx.onSelectSubtitle(tracks[Number(value)] ?? null);
      closeMenus();
    } else if (action === "player-subtitle-file") {
      closeMenus();
      subtitleFileInput?.click();
    } else if (action === "player-aspect") {
      const fit = value === "cover" || value === "fill" ? value : "contain";
      video.style.objectFit = fit;
      try {
        localStorage.setItem(ASPECT_KEY, fit);
      } catch {
        /* best-effort */
      }
      buildSettingsMenu();
    } else if (action === "player-sleep") {
      sleepMins = Number(value);
      window.clearTimeout(sleepTimer);
      if (sleepMins > 0) sleepTimer = window.setTimeout(() => video.pause(), sleepMins * 60_000);
      buildSettingsMenu();
    } else if (action === "player-subsize") {
      updateSettings({ subtitleScale: Number(value) });
      buildSubsMenu();
    } else if (action === "player-subbg") {
      updateSettings({ subtitleEdge: value === "box" ? "box" : "outline" });
      buildSubsMenu();
    }
  });

  // ---- own subtitle file ----
  // The hidden picker lives in the fixed template, outside the menu, so a menu redraw never replaces it while
  // the picker is open. A picked or dropped file goes to the player unread (it reads and checks the file).
  // Only a drag that carries files is taken from the browser; dragged text or links are left alone.
  const subtitleFileInput = ctx.onSubtitleFile ? $<HTMLInputElement>("pl-subfile") : null;
  const onSubtitleFilePicked = () => {
    const file = subtitleFileInput?.files?.[0];
    if (subtitleFileInput) subtitleFileInput.value = ""; // so the same file can be picked again
    if (file) ctx.onSubtitleFile?.(file);
  };
  const carriesFiles = (e: DragEvent) => Array.from(e.dataTransfer?.types ?? []).includes("Files");
  const onFileDragOver = (e: DragEvent) => {
    if (!carriesFiles(e)) return;
    e.preventDefault();
    if (e.dataTransfer) e.dataTransfer.dropEffect = "copy";
  };
  const onFileDrop = (e: DragEvent) => {
    if (!carriesFiles(e)) return;
    e.preventDefault();
    const file = e.dataTransfer?.files?.[0];
    if (file) ctx.onSubtitleFile?.(file);
  };
  if (ctx.onSubtitleFile) {
    subtitleFileInput?.addEventListener("change", onSubtitleFilePicked);
    host.addEventListener("dragover", onFileDragOver);
    host.addEventListener("drop", onFileDrop);
  }

  // ---- snapshot / frame grab ----
  const flash = (msg: string) => {
    const n = document.createElement("div");
    n.className = "pl-flash";
    n.textContent = msg;
    stageRoot.appendChild(n);
    window.setTimeout(() => n.remove(), 2600);
  };

  // ---- subtitle timing notice (design 5.10) ----
  // One quiet slot, set as plain text: a newer notice replaces the one showing and restarts the one timer, so
  // two notices close together never draw on top of each other.
  let timingNoticeTimer = 0;
  const hideTimingNotice = () => {
    window.clearTimeout(timingNoticeTimer);
    timingNoticeTimer = 0;
    timingNoticeEl.hidden = true;
    timingNoticeEl.textContent = "";
  };
  const showTimingNotice = (text: string) => {
    window.clearTimeout(timingNoticeTimer);
    timingNoticeEl.textContent = text;
    timingNoticeEl.hidden = false;
    timingNoticeTimer = window.setTimeout(hideTimingNotice, TIMING_NOTICE_MS);
  };

  // ---- persistent notice (D honesty floor) ----
  // A centered, non-blocking card that stays put (unlike the transient toast) - used when every source left
  // in the chain plays silently, so we're honest instead of running on in silence. Set as plain text.
  let noticeEl: HTMLElement | null = null;
  const showNotice = (message: string) => {
    if (!noticeEl) {
      noticeEl = document.createElement("div");
      noticeEl.className = "pl-notice";
      noticeEl.setAttribute("role", "status");
      stageRoot.appendChild(noticeEl);
    }
    noticeEl.textContent = message;
    show(); // reveal the chrome so the notice is visible immediately
  };
  $("pl-snap")!.addEventListener("click", () => {
    try {
      const canvas = document.createElement("canvas");
      canvas.width = video.videoWidth;
      canvas.height = video.videoHeight;
      if (!canvas.width || !canvas.height) return;
      canvas.getContext("2d")?.drawImage(video, 0, 0, canvas.width, canvas.height);
      canvas.toBlob((blob) => {
        if (!blob) return;
        const url = URL.createObjectURL(blob);
        const a = document.createElement("a");
        a.href = url;
        a.download = `vortx-frame-${Math.floor(video.currentTime)}s.png`;
        a.click();
        window.setTimeout(() => URL.revokeObjectURL(url), 1000);
      }, "image/png");
      flash("Frame saved");
    } catch {
      // A canvas tainted by a non-CORS source can't be exported (browser security).
      flash("Frame grab isn't available for this source");
    }
  });

  // ---- stage tap / double-tap gestures ----
  // Desktop (fine pointer): click on the bare backdrop toggles play, double-click toggles fullscreen -
  // the familiar web-player behavior. Touch (coarse pointer): a single tap toggles the chrome, and a
  // double-tap on the left / right half seeks back / forward by the skip step (yt/twitch mobile idiom).
  const isTouch = typeof matchMedia === "function" && matchMedia("(pointer: coarse)").matches;
  let lastTap = 0;
  let tapTimer = 0;
  const seekBy = (delta: number) => {
    video.currentTime = Math.min(video.duration || Infinity, Math.max(0, video.currentTime + delta));
    flash(delta < 0 ? `« ${Math.abs(delta)}s` : `${delta}s »`);
  };
  stage.addEventListener("click", (e) => {
    if (e.target !== stage) return; // only the bare backdrop, not a control
    if (openMenu || timing.earOpen()) {
      // The first backdrop click dismisses an open menu or the ear bar.
      timing.closeEar();
      closeMenus();
      return;
    }
    if (!isTouch) {
      togglePlay();
      return;
    }
    // Touch: distinguish single tap (toggle chrome) from double tap (directional seek).
    const now = Date.now();
    if (now - lastTap < 300) {
      window.clearTimeout(tapTimer);
      lastTap = 0;
      const r = stage.getBoundingClientRect();
      seekBy((e as MouseEvent).clientX - r.left < r.width / 2 ? -ctx.skipStep : ctx.skipStep);
      return;
    }
    lastTap = now;
    tapTimer = window.setTimeout(() => {
      // Single tap: toggle chrome visibility.
      if (stage.classList.contains("pl-hidden")) show();
      else stage.classList.add("pl-hidden");
    }, 300);
  });
  stage.addEventListener("dblclick", (e) => {
    if (e.target !== stage || isTouch) return; // touch double-taps are handled on click above
    $("pl-fs")!.click();
  });

  // ---- auto-hide ----
  const show = () => {
    stage.classList.remove("pl-hidden");
    window.clearTimeout(hideTimer);
    if (!video.paused && !openMenu) hideTimer = window.setTimeout(() => stage.classList.add("pl-hidden"), HIDE_AFTER_MS);
  };
  stage.addEventListener("pointermove", show);
  stage.addEventListener("pointerdown", show);
  stage.addEventListener("focusin", show);

  // ---- buffering spinner ----
  const spinner = $("pl-spinner")!;
  const onWaiting = () => (spinner.style.opacity = "1");
  const onPlaying = () => (spinner.style.opacity = "0");

  // ---- bind video events ----
  const onTime = () => {
    if (!scrubbing) renderProgress();
    renderTime();
    renderSkip();
  };
  video.addEventListener("timeupdate", onTime);
  video.addEventListener("progress", renderProgress);
  video.addEventListener("durationchange", () => {
    renderProgress();
    renderTime();
  });
  video.addEventListener("play", () => {
    renderPlay();
    show();
  });
  video.addEventListener("pause", () => {
    renderPlay();
    show();
  });
  video.addEventListener("volumechange", () => {
    renderVolume();
    // A manual unmute (or the media becoming audible again) retires the tap-to-unmute pill.
    if (!video.muted) hideUnmute();
  });
  video.addEventListener("ratechange", () => openMenu === "settings" && buildSettingsMenu());
  video.addEventListener("waiting", onWaiting);
  video.addEventListener("playing", onPlaying);
  video.addEventListener("canplay", onPlaying);

  // initial paint
  renderPlay();
  renderVolume();
  renderTime();
  show();

  return {
    setHls(next: Hls | null) {
      hls = next;
      if (openMenu === "settings") buildSettingsMenu();
    },
    refreshSubtitles() {
      timing.sync();
      if (openMenu === "subs") buildSubsMenu();
    },
    setAutoMuted(on: boolean) {
      autoMuted = on;
      if (unmuteBtn) unmuteBtn.hidden = !on;
      if (on) show(); // reveal the chrome so the pill is visible for the user's first tap
    },
    consumeAutoMuted() {
      const was = autoMuted;
      hideUnmute();
      return was;
    },
    toast(msg: string) {
      flash(msg);
    },
    timingNotice(text: string) {
      showTimingNotice(text);
    },
    dismissSurface,
    setTimingStatus(text: string) {
      timing.setStatus(text);
    },
    notice(message: string) {
      showNotice(message);
    },
    setSkipSegments(segments: SkipSegment[]) {
      skipSegments = segments;
      renderSkip(); // re-evaluate against the current time so a Skip button can appear right away
    },
    dispose() {
      window.clearTimeout(hideTimer);
      window.clearTimeout(sleepTimer);
      window.clearTimeout(tapTimer);
      hideTimingNotice();
      document.removeEventListener("keydown", onDocKeydown, true);
      subtitleFileInput?.removeEventListener("change", onSubtitleFilePicked);
      host.removeEventListener("dragover", onFileDragOver);
      host.removeEventListener("drop", onFileDrop);
      timing.dispose();
    },
  };
}
