import { displayText } from "./displayText";
import { mountUpNext } from "./upNextView";
import type { UpNext } from "./upNext";
import type { PlayerBrowse } from "./playerBrowse";
import { mountVideoReplay, type ReplaySource } from "./videoReplay";
import { mountWatchTogether } from "./watchTogether";
import { showPostPlay } from "./postPlayView";
import { mountPlayerBrowser } from "./playerBrowseView";
import { mountActionBar, playerPanelBack, type Shortcut } from "./playerActions";
import { infoKey, openInfo } from "./playbackInfo";
import { mountPlaybackProblem } from "./playbackProblem";
import { observeHlsInfo, webInfoReader } from "./webPlaybackInfo";
import type Hls from "hls.js";
import { animationScale } from "./animationScale";
import { pictureTuning } from "./pictureTuning";
import { mountShortcuts } from "./playbackShortcuts";
import { mountOfflineSave, type OfflineSource } from "./offlinePlayer";
import { changeVolume, limitPlayerVolume, readPlayerVolume, remoteSound, setPlayerVolume, VOL_KEY } from "./playerVolume";
import { soundLimit, soundSession, type NightMemory } from "./nightSound";
import { mountReceiver, observeOutput, type ReceiverSource } from "./playerReceiver";
import { liveDVR, onLiveMemoryPurged, type LiveChannelLookup, type LiveGuideProgramme } from "./liveGuide";
import { stationMenu } from "./liveStationMenu";
import { stationDelay } from "./stationDelay";
import type { LiveStationPanel } from "./liveStation";
import { icon } from "./icons";
import { badgePackEditor, sourceBadgeSummary } from "./sourceBadges";
import type { SourceRowFacts } from "./streamRanking";
import { mountFrameSave, scrubFrames } from "./scrubFrames";
import { chapterAt, createKeySeek, editingKey, playerKey, sameKey, type PlayerKey } from "./playerSeek";
import { resolveShoulder, type ControllerInputEvent } from "./gamepad";
import { escapeHtml } from "./dom";
import { setLabel, setText } from "./domText";
import { getSettings, onSettingsChange, updateSettings } from "./settings";
import { normalSpeed, setRate, speedChoice, SPEEDS, type SpeedMemory } from "./playbackSpeed";
import { onSessionAuthority, sessionOwner } from "./vault";
import { playerWindow } from "./desktop";
import { mountMiniPlayer, type PlayerDisplay } from "./miniPlayer";
import { onProfilesChange, selectedStorageProfile } from "./profiles";
import { capturePosterViewer } from "./posterOwner";
import { mountSystemNext } from "./systemNext";
import { savedMoments, type MomentSource } from "./savedMoments";
import { playbackChoices } from "./playbackChoices";
import { openSeasonFiles } from "./seasonFilesView";
import { viewerLocal, viewerStorageChanged } from "./viewerLocal";
import { autoSkipKindSetting } from "./autoSkipKinds";
import { showSkipPrompt, titleSkipDelay, type TitleSkips, type TitleSkipTarget } from "./titleSkip";
import { mountTitleSkips } from "./titleSkipMenu";
import { captionEditor, captionRows, sample, wireCaptionPreview } from "./captionStyle";
import { maskSceneText, mountSceneCare, sceneCaptionsMasked, sceneMuted } from "./sceneCare";
import { mountCaptions } from "./captionRenderer";
import { mountReading } from "./captionReading";
import { mountCaptionTranslation } from "./captionTranslationMenu";
import { mountCaptionVoice } from "./captionVoice";
import { mountCuePreview } from "./cuePreview";
import { pickedSubtitle } from "./subtitleFile";
import { trackLanguage } from "./subtitleLanguageFilter";
import { captureLegacyTarget, hasRtl, repairLegacyCaptions } from "./legacyCaptions";
import {
  advanceAutoSkip,
  autoSkipState,
  cancelAutoSkip,
  cancelAutoSkipLabel,
  completeAutoSkip,
  invalidatePendingAutoSkip,
  isAutoSkipSuppressed,
  skipButtonView,
  type AutoSkipDecision,
  type AutoSkipState,
} from "./autoSkip";
import { creditSceneLabel, skipLabel, skipPromptAt, type CreditScenes } from "./skip";
import { NEAR_CREDITS_REMAINING_SECONDS, nearCredits } from "./nextEpisodeTiming";
import { STILL_WATCHING_COPY, STILL_WATCHING_POLL_MS, createStillWatchingGuard } from "./stillWatching";
import { createTimingSurfaces, type TimingAction, type TimingSnapshot } from "./playerTiming";
import { frameRatioById, NOTICE_SECONDS, TIMING_COPY } from "./subtitleTimingContract";
import { TIME_LABEL_COPY, clockLabel, clockStyleFor, deviceLocalTime, holdPill, nextTimeLabelMode, timeLabel } from "./playerTimeLabel";

// A full custom control chrome for the web player's <video>, replacing the bare native controls. Built in
// the app's vanilla-DOM idiom (no player library, so ~0 extra bundle and it matches the design tokens):
//   - scrubber with played + buffered fills, drag-to-seek, and a hover time tooltip
//   - play/pause + skip back/forward, the current time and a time label that cycles Total, Time left and Ends at
//     (with the credits time when it is known), and an optional clock (playerTimeLabel.ts)
//   - volume (mute + slider), remembered across sessions
//   - a settings menu: Quality (from hls.js levels), Speed, Audio track (from hls.js audio tracks)
//   - an in-player Subtitles menu (the loaded <track>s, styled by the app's subtitle settings), with the
//     subtitle Timing group, its frame rate list and line picker, and the "Sync a spoken line" bar (playerTiming.ts),
//     and "Add subtitle file" (a hidden file picker, plus a file dropped on the player)
//   - Picture in Picture, Cast (Remote Playback API), Fullscreen
//   - a buffering spinner, click-to-toggle, double-click fullscreen, and auto-hide on inactivity (any key shows it)
//   - press and hold on the picture to play at the hold speed, the wheel to seek and Shift and the wheel for volume
// player.ts owns the media (HLS attach, subtitles, resume/progress); this owns the UI. The two talk via the
// returned controller: setHls() wires the quality/audio menus once hls.js is up; refreshSubtitles() rebuilds
// the CC menu as <track>s arrive.

const ASPECT_KEY = "vortx.web.player.aspect.v1";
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
/** How long the picture is held before it plays at the hold speed, and how far the pointer may wander first. */
const HOLD_DELAY_MS = 450;
const HOLD_SLOP_PX = 10;
/** Wheel distance (in pixels) for one seek step or one volume step, and the size of a volume step. */
const WHEEL_STEP_PX = 100;
const WHEEL_VOLUME_STEP = 0.05;
/** The Ends at time and the clock move with the wall clock, so they are redrawn this often while shown. */
const CLOCK_TICK_MS = 1000;

/** Hides the bar of the player that is showing; false when it was already hidden or no player is showing. */
let hideActiveControls: (() => boolean) | null = null;

/** For a TV remote's BACK: hide the visible control bar instead of leaving the player. False when the bar was
 *  already hidden (or no player is showing), so BACK can go on to close the player. */
export function hidePlayerControls(): boolean {
  return hideActiveControls?.() ?? false;
}
/** How long a subtitle timing notice stays on screen (design 5.10). */
const TIMING_NOTICE_MS = NOTICE_SECONDS * 1000;

/** A known segment in seconds. Its kind controls the skip button label, not playback completion. */
export interface SkipSegment {
  kind: "intro" | "recap" | "credits" | "preview";
  manualOnly?: boolean;
  agreement?: "agreed" | "conflict";
  introLeadFloor?: number;
  start: number;
  end: number;
}

interface OfferedSubtitle {
  slot: number;
  label: string;
  loading: boolean;
  choose: () => Promise<void>;
}

export interface PlayerControlsCtx {
  sameViewer?: () => boolean;
  display?: PlayerDisplay;
  dismissAdvisory?: () => boolean;
  replay?: ReplaySource;
  watchTogether?: boolean;
  scene?: { identity: readonly (string | number | null)[]; maySkip(start: number, end: number): boolean };
  privatePlayback?: boolean;
  protectedPlayback?: boolean;
  browse?: PlayerBrowse;
  address?: string;
  title: string;
  skipStep: number;
  canSeek?: () => boolean;
  shortcutsAllowed?: () => boolean;
  onShowSources?: () => boolean;
  onRetryEpisode?: () => boolean;
  onResumeFailedSource?: () => boolean;
  onPauseFailedSource?: () => void;
  reconnectPaused?: () => boolean | undefined;
  onReconnectSkip?: (delta: number) => boolean;
  onViewerSeek?: (position: number) => void;
  onAutomaticSeek?: (position: number) => void;
  speedMemory?: SpeedMemory;
  nightMemory?: NightMemory;
  live?: boolean;
  liveChannel?: LiveChannelLookup;
  livePanel?: () => LiveStationPanel | undefined;
  canDelayAudio?: () => boolean;
  liveRecording?: import("./liveRecorder").RecordingSource;
  liveAlternatives?: LiveChannelLookup["alternatives"];
  liveProgramme?: (now: number) => LiveGuideProgramme | null | undefined;
  animationSource?: () => Hls | null;
  sourcePresentation?: () => SourceRowFacts | null;
  momentSource?: MomentSource;
  canAdjustPicture?: () => boolean;
  canPreviewFrame?: () => boolean;
  canPreviewRange?: (start: number, end: number) => boolean;
  canSaveFrame?: () => boolean;
  offlineSource?: OfflineSource;
  receiverSource?: ReceiverSource;
  /** Intro / outro segments for a Skip button (empty when none are known). */
  skipSegments?: SkipSegment[];
  titleSkip?: TitleSkipTarget;
  refreshSkipTiming?: (force: boolean) => SkipSegment[] | undefined;
  creditScenes?: () => CreditScenes | undefined;
  /** Show a Next Episode affordance (series with a following episode). */
  hasNextEpisode?: boolean;
  /** Play the next episode. */
  onNextEpisode?: () => void;
  /** The main browser player still owns a confirmed manual Next target. */
  systemNextAllowed?: (confirm: boolean) => boolean;
  /** The same direct episode was playing before this file interruption. */
  systemNextDuringWait?: () => boolean;
  /** A single episode's automatic advance. A retired source has no authority. */
  autoAdvance?: {
    status(): "ready" | "stay" | "requested" | null;
    interrupted?(): { position: number; duration: number } | undefined;
    readyAfterFailure?(): boolean;
    afterFailure?(): void;
    staying?(): boolean;
    stay(keepWarm?: boolean): void;
  };
  upNext?: UpNext;
  /** Manually advance to the next fallback source (present only when a fallback exists). */
  onTryNextSource?: () => void;
  /** The play session's automatic skip memory (player.ts), so a source fallback keeps the segments the viewer
   *  cancelled or that were skipped. Absent: these controls keep their own. */
  autoSkipMemory?: { get(): AutoSkipState; set(state: AutoSkipState): void };
  onSelectSubtitle: (track: TextTrack | null) => void;
  audioMenu?: () => { tracks: { label: string; active: boolean; choose: () => void }[]; reason: string };
  subtitleMenu?: () => {
    tracks: TextTrack[];
    reason: string;
    series?: { remember?: () => boolean; forget?: () => boolean };
    offered?: OfferedSubtitle[];
    matches?: ReadonlyMap<TextTrack, {
      origin: string; local: boolean; language: string; forced: boolean; sdh?: boolean; endSeconds: number | undefined; streamSlot?: number;
    }>;
  };
  onRemoveSubtitle?: (track: TextTrack) => boolean;
  /** The exact manually selected local track is still owned by the current player. */
  canReadAloud?: (track: TextTrack) => boolean;
  /** The subtitle timing for the Timing group: the machine, its status line and the app file it times. */
  timing?: () => TimingSnapshot | null;
  /** Ask for a timing change from the Timing group or a tool; false when nothing changed. */
  onTimingAction?: (action: TimingAction, measured?: boolean) => boolean;
  /** A subtitle file the viewer picked or dropped on the player, unread. Absent: no "Add subtitle file". */
  onSubtitleFile?: (file: File) => void;
  onSeasonFilesChanged?: (episodes: readonly number[]) => void;
  onSeasonPreferencesChanged?: () => void;
}

export interface PlayerController {
  readonly host: HTMLElement;
  readonly video: HTMLVideoElement;
  shortcutKey?: (event: KeyboardEvent, shortcut: string) => boolean;
  gamepadTarget(): HTMLElement | null;
  gamepad(event: ControllerInputEvent): boolean;
  isPrompting(): boolean;
  retirePicture(): void;
  problemFailed(): void;
  refreshRecovery?(): void;
  reviewFailure(leave: () => void): boolean;
  holdKey(event: KeyboardEvent): boolean;
  stepSpeed(direction: 1 | -1): boolean;
  seekKey(event: KeyboardEvent, delta: number): boolean;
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
  /** Go back one player surface, restoring its parent when opened from a menu. With no panel open,
   *  cancel a pending advance or skip. False when the remote can proceed to the control bar. */
  dismissSurface(): boolean;
  /** Update the Timing group's status line, and close a timing tool opened for a subtitle no longer showing. */
  setTimingStatus(text: string): void;
  /** Show (or update) a persistent on-player notice - the honest "browser can't decode this audio" message. */
  notice(message: string): void;
  /** Replace the intro/outro skip segments after mount (they are fetched off the click -> play gesture path
   *  so autoplay-with-sound isn't broken, then fed in here once resolved). */
  setSkipSegments(segments: SkipSegment[]): void;
  manualSkip?(): boolean;
  /** The episode ended and `next` would start the following one: roll on, or ask "Still watching?" first. */
  atEpisodeEnd(next: () => void): void;
  atEpisodeFailure?(retryFailed?: boolean): boolean;
  atFeatureEnd(): void;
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

function menuItems(rows: Array<{ label: string; value: string; active: boolean; detail?: string; busy?: boolean }>, action: string, disabled = false): string {
  return rows
    .map(
      (r) =>
        `<button class="pl-menu-item${r.detail ? " pl-menu-two" : ""}${r.active ? " is-active" : ""}" role="menuitemradio" aria-checked="${r.active}" data-action="${action}" data-value="${escapeHtml(r.value)}"${disabled ? " disabled" : ""}${r.busy ? ' aria-disabled="true"' : ""}>${escapeHtml(r.label)}` +
        (r.detail ? `<span class="pl-menu-detail">${escapeHtml(r.detail)}</span>` : "") + "</button>",
    )
    .join("");
}

export function mountControls(host: HTMLElement, video: HTMLVideoElement, ctx: PlayerControlsCtx): PlayerController {
  let hls: Hls | null = null;
  let hideTimer = 0;
  let scrubPointer: number | null = null;
  let previewTime: number | null = null;
  let previewSource: string | undefined;
  let disposed = false;
  let mini: ReturnType<typeof mountMiniPlayer> | undefined;
  let systemNext: ReturnType<typeof mountSystemNext> | undefined;
  // pause() and load() can queue events after the next source has reused the same control IDs.
  const mediaListeners: [string, EventListener][] = [];
  const onMedia = (type: string, listener: EventListener, options?: AddEventListenerOptions) => {
    video.addEventListener(type, listener, options);
    mediaListeners.push([type, listener]);
  };
  let openMenu: "settings" | "subs" | "info" | "station" | null = null;
  let info: ReturnType<typeof openInfo> | undefined;
  let hlsInfo: ReturnType<typeof observeHlsInfo>;
  let infoTimer = 0;
  let sleepTimer = 0;
  let sleepMins = 0;
  let autoMuted = false; // set when the player muted itself for autoplay (drives the tap-for-sound scrim)
  let skipSegments = ctx.skipSegments ?? []; // replaced post-mount via the controller (fetched off the gesture path)

  const stageRoot = document.createElement("div");
  stageRoot.className = "pl-stage";
  stageRoot.id = "pl-stage";
  stageRoot.innerHTML = `
      <div class="pl-touch-seek" id="pl-touch-seek" aria-hidden="true" hidden></div>
      <div class="pl-touch-volume" id="pl-touch-volume" aria-hidden="true" hidden></div>
      ${ctx.liveRecording ? '<span id="pl-recording" role="status" hidden></span>' : ""}
      <div class="pl-spinner" id="pl-spinner" aria-hidden="true"></div>

      <div class="pl-top">
        <button class="pl-icon pl-back" data-action="close-player" aria-label="${ctx.privatePlayback ? "Back, end private playback" : "Back"}" aria-keyshortcuts="Escape" title="Back (Escape)">${icon("chevron-left") || "‹"}<span>Back</span></button>
        <div class="pl-title" id="pl-title"></div>
        ${ctx.creditScenes ? '<span class="pl-credit-scene" id="pl-credit-scene" hidden></span>' : ""}
        ${ctx.browse && !ctx.live ? '<button type="button" id="pl-sources" class="pb-sources-btn" aria-haspopup="dialog">Sources</button>' : ""}
        ${ctx.privatePlayback && ctx.onShowSources ? '<button type="button" id="pl-sources" class="pb-sources-btn">Sources</button>' : ""}
        ${ctx.livePanel ? '<button type="button" id="pl-stations" class="pb-sources-btn" aria-haspopup="dialog" aria-controls="pl-station-menu" aria-expanded="false" hidden>Channels</button>' : ""}
        ${ctx.liveAlternatives ? '<button type="button" id="pl-live-alternatives" class="pb-sources-btn" aria-haspopup="menu" aria-controls="pl-menu-settings" aria-expanded="false" hidden>Backups</button>' : ""}
        ${ctx.liveChannel ? `
          <button type="button" class="pl-icon pl-channel" id="pl-channel-previous" hidden>CH−</button>
          <button type="button" class="pl-icon pl-channel" id="pl-channel-next" hidden>CH+</button>
          <span id="pl-channel-preview" aria-hidden="true" hidden></span>` : ""}
      </div>

      ${ctx.livePanel ? '<div class="pl-menu" id="pl-station-menu" role="dialog" aria-label="Live channels" hidden></div>' : ""}

      <button class="pl-unmute" id="pl-unmute" hidden aria-label="Tap for sound">${icon("volume-x") || "🔇"}<span>Tap for sound</span></button>

      <div class="pl-still" id="pl-still" role="dialog" aria-modal="true" aria-labelledby="pl-still-title" aria-describedby="pl-still-text" hidden>
        <div class="pl-still-card">
          <h2 class="pl-still-title" id="pl-still-title">Still watching?</h2>
          <p class="pl-still-text" id="pl-still-text"></p>
          <div class="pl-still-actions">
            <button class="pl-still-stop" id="pl-still-stop" aria-label="Stop watching">Stop</button>
            <button class="pl-still-go" id="pl-still-go" aria-label="Continue watching">${icon("play")}<span>Continue</span></button>
          </div>
        </div>
      </div>

      <div class="pl-corner">
        <button class="pl-skipseg" id="pl-skipseg" hidden aria-keyshortcuts="S" title="Skip segment (S)"></button>
        <button class="pl-skipseg-cancel" id="pl-skipseg-cancel" aria-keyshortcuts="Escape" hidden><span id="pl-skipseg-count"></span>${icon("close")}</button>
        ${ctx.autoAdvance ? '<button class="pl-stay" id="pl-stay" aria-label="Stay here, cancel the next episode" aria-keyshortcuts="Escape" hidden>Stay here</button>' : ""}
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
          <div class="pl-seek-tip" id="pl-tip" aria-hidden="true" style="max-width:100%;overflow:hidden;text-overflow:ellipsis"><canvas id="pl-frame" width="0" height="0" hidden></canvas><span id="pl-tip-label">0:00</span></div>
        </div>
        <div class="pl-bar">
          <button class="pl-icon" id="pl-play" aria-label="Play/pause" aria-keyshortcuts="Space K" title="Play/pause (Space/K)"></button>
          <div class="pl-vol">
            <button class="pl-icon" id="pl-mute" aria-label="Mute" aria-keyshortcuts="M" title="Mute/unmute (M)"></button>
            <input class="pl-vol-slider" id="pl-vol" type="range" min="0" max="1" step="0.05" value="1" aria-label="Volume" aria-keyshortcuts="ArrowUp ArrowDown" title="Volume (Up/Down Arrow)" />
          </div>
          <div class="pl-time"><span id="pl-cur">0:00</span> <span class="pl-time-sep">/</span> <button type="button" class="pl-time-label" id="pl-dur" style="background:none;border:0;margin:0;padding:0;color:inherit;font:inherit;cursor:pointer">0:00</button><span class="pl-time-credits" id="pl-credits" style="margin-left:0.75em;opacity:0.75" hidden></span></div>
          <div class="pl-spacer"></div>
          <span class="pl-clock" id="pl-clock" role="timer" aria-live="off" style="font-variant-numeric:tabular-nums;font-size:0.85rem;padding:0 0.5rem;white-space:nowrap" hidden></span>
          <button class="pl-icon" id="pl-subs-btn" aria-label="Subtitles" aria-haspopup="true" aria-keyshortcuts="C T" title="Subtitles (C toggles preferred track; T opens menu)">${icon("subtitles") || "CC"}</button>
          <button class="pl-icon" id="pl-snap" aria-label="Save frame">${icon("camera") || "▣"}</button>
          <button class="pl-icon" id="pl-settings-btn" data-player-more aria-label="Playback settings and more" aria-haspopup="menu" aria-expanded="false" aria-keyshortcuts="I" title="Playback settings and more (I; Escape closes menus)">${icon("settings") || "⚙"}</button>
          <button class="pl-icon" id="pl-cast" aria-label="Cast" hidden disabled>${icon("cast") || "▶"}</button>
          <button class="pl-icon" id="pl-pip" aria-label="Picture in picture" aria-keyshortcuts="P" title="Picture in picture (P)">${icon("pip") || "⧉"}</button>
          <button class="pl-icon" id="pl-fs" aria-label="Fullscreen" aria-keyshortcuts="F" title="Fullscreen (F)">${icon("fullscreen") || "⤢"}</button>
        </div>
        ${ctx.browse ? '<button type="button" class="pb-opener" id="pl-browse" aria-label="Browse episodes and related titles" aria-haspopup="dialog">⌃</button>' : ""}
      </div>

      <div class="pl-menu" id="pl-menu-settings" role="menu" aria-label="Playback settings and more" hidden>
        <button type="button" class="pl-menu-item" role="menuitem" data-action="player-info">Playback info</button>
        <button type="button" class="pl-menu-item" role="menuitem" id="pl-mini" hidden>Mini player</button>
        <button type="button" class="pl-menu-item" role="menuitem" aria-haspopup="dialog" data-player-edit>Customize player controls</button>
        <button type="button" class="pl-menu-item" role="menuitem" aria-haspopup="dialog" data-problem-open hidden>Record a problem</button>
        ${ctx.offlineSource && !ctx.privatePlayback && !ctx.live ? '<button type="button" class="pl-menu-item" role="menuitem" id="pl-offline" hidden>Save for offline</button>' : ""}
        <div data-player-secondary></div>
        <div id="pl-menu-choices"></div>
      </div>
      <div class="pl-menu" id="pl-menu-subs" role="menu" hidden></div>
      <div class="pl-earbar" id="pl-earbar" role="group" aria-labelledby="pl-earbar-prompt" hidden></div>
      <div class="pl-timing-notice" id="pl-timing-notice" role="status" aria-live="polite" hidden></div>
      <div class="pl-rate-pill" id="pl-rate" aria-hidden="true" style="position:absolute;top:4.5rem;left:50%;transform:translateX(-50%);z-index:5;padding:0.4rem 0.9rem;border-radius:999px;border:1px solid rgba(255,255,255,0.14);color:#fff;font-size:0.9rem;font-variant-numeric:tabular-nums;pointer-events:none" hidden></div>
      <div id="pl-seek-status" role="status" aria-live="polite" style="position:absolute;width:1px;height:1px;margin:-1px;padding:0;border:0;overflow:hidden;clip-path:inset(50%);white-space:nowrap"></div>
      <div id="pl-rate-status" role="status" aria-live="polite" style="position:absolute;width:1px;height:1px;margin:-1px;padding:0;border:0;overflow:hidden;clip-path:inset(50%);white-space:nowrap"></div>
      ${ctx.onSubtitleFile ? '<input class="pl-subfile" id="pl-subfile" type="file" hidden tabindex="-1" aria-hidden="true">' : ""}`;
  host.appendChild(stageRoot);
  // Set the (untrusted, add-on-supplied) title as plain text so it can never be reinterpreted as HTML.
  const titleEl = stageRoot.querySelector<HTMLElement>("#pl-title");
  if (titleEl) titleEl.textContent = (ctx.privatePlayback ? "Private playback · " : "") + displayText(ctx.title);

  const $ = <T extends HTMLElement = HTMLElement>(id: string) => host.querySelector<T>("#" + id);
  const stage = $("pl-stage")!;
  const choiceViewer = viewerLocal("playback-choices");
  const preferences = playbackChoices(choiceViewer);
  const choices = preferences?.active;
  if (choices?.has("contrast")) stage.classList.add("pl-solid-controls");
  const hideAfter = choices?.has("linger") ? 6000 : HIDE_AFTER_MS;
  const touchSeek = $("pl-touch-seek")!;
  const touchVolume = $("pl-touch-volume")!;
  touchVolume.hidden = !getSettings().verticalSwipes;
  const picture = (target: EventTarget | null) => target === stage ||
    (target === touchSeek && !touchSeek.hidden) || (target === touchVolume && !touchVolume.hidden);
  // OK launches from a still-mounted button on TV. Start on a neutral surface so the next key
  // reaches playback, while buttons and sliders keep their own keys when focused deliberately.
  stage.tabIndex = -1;
  stage.setAttribute("role", "group");
  stage.setAttribute("aria-labelledby", "pl-title");
  stage.setAttribute("aria-keyshortcuts", "H");
  const seek = $("pl-seek")!;
  const played = $("pl-played")!;
  const buffered = $("pl-buffered")!;
  const handle = $("pl-handle")!;
  const tip = $("pl-tip")!;
  const tipLabel = $("pl-tip-label")!;
  const frameOwner = !ctx.privatePlayback && (ctx.canPreviewFrame || ctx.canSaveFrame) ? viewerLocal("saved-moments") : null;
  // Deliberate seeking may preview unseen time. Chapter and personal scene protections still cover the entire tile.
  const previewAllowed = (start: number, end: number) => ctx.canPreviewRange?.(start, end) !== false &&
    (!ctx.scene || !!scenes?.mayPreview(start, end)) &&
    !skipSegments.some(s => (s.kind === "credits" || s.kind === "preview") && s.start < end && start < s.end);
  const frames = preferences && frameOwner && ctx.momentSource && ctx.canPreviewFrame && !ctx.live
    ? scrubFrames(video, $<HTMLCanvasElement>("pl-frame")!, {
      ...ctx.momentSource, current: () => frameOwner.current() && preferences.current() &&
        !!ctx.momentSource?.current() && !!ctx.canPreviewFrame?.(),
    }, !choices?.has("frames"), { ...preferences.previews, viewer: frameOwner, allow: previewAllowed,
      delay: document.documentElement.classList.contains("tv") && preferences.previews.delay > 500 ? 500 : preferences.previews.delay })
    : undefined;
  const seekStatus = $("pl-seek-status")!;
  const settingsMenu = $("pl-menu-settings")!;
  const subsMenu = $("pl-menu-subs")!;
  const earBar = $("pl-earbar")!;
  const timingNoticeEl = $("pl-timing-notice")!;

  const PLAY = icon("play") || "►";
  const PAUSE = icon("pause") || "❚❚";

  // ---- restore remembered volume ----
  const savedVolume = readPlayerVolume();
  const sound = soundSession(viewerLocal("night-sound"), () => refreshSound(), ctx.nightMemory);
  const volumeControl = limitPlayerVolume(video, soundLimit(sound.state()), savedVolume?.volume);
  if (typeof savedVolume?.muted === "boolean" && !remoteSound(video)) video.muted = savedVolume.muted;

  // ---- restore aspect (object-fit) ----
  try {
    const a = localStorage.getItem(ASPECT_KEY);
    if (a === "contain" || a === "cover" || a === "fill") video.style.objectFit = a;
  } catch {
    /* default fit */
  }

  // ---- play/pause ----
  const mounted = () => !disposed && stage.isConnected && video.isConnected !== false;
  const ownsVideo = () => mounted() && (ctx.canSeek?.() ?? true);
  if (ctx.privatePlayback) $("pl-sources")?.addEventListener("click", () => {
    if (ownsVideo() && !document.hidden && !ctx.onShowSources?.()) flash("Sources unavailable.");
  });
  const resume = () => {
    if (ownsVideo() && !ctx.onResumeFailedSource?.()) void video.play().catch(() => undefined);
  };
  const togglePlay = () => {
    if (!ownsVideo()) return;
    const waiting = ctx.reconnectPaused?.();
    if (waiting !== undefined) {
      if (waiting) ctx.onResumeFailedSource?.();
      else ctx.onPauseFailedSource?.();
      if (mounted()) renderPlay();
    } else if (video.paused || video.ended) resume();
    else video.pause();
  };
  // A failed element is already paused by the browser. During recovery the
  // transport reflects the viewer's intent, including explicit media keys.
  const recoveryKeys = new Map<"play" | "pause", MediaSession>();
  const releaseRecoveryKeys = () => {
    for (const [action, session] of recoveryKeys) {
      try { session.setActionHandler(action, null); } catch { /* Unsupported action. */ }
    }
    recoveryKeys.clear();
  };
  const canUseRecoveryKeys = () => ownsVideo() && !ctx.privatePlayback && !ctx.protectedPlayback &&
    !ctx.live && !video.mediaKeys && !video.srcObject && !remoteSound(video) && ctx.shortcutsAllowed?.() !== false;
  const renderPlay = () => {
    const waiting = ctx.reconnectPaused?.();
    if (waiting === undefined) releaseRecoveryKeys();
    else if (!recoveryKeys.size && canUseRecoveryKeys()) {
      for (const action of ["play", "pause"] as const) {
        try {
          const session = globalThis.navigator?.mediaSession;
          if (!session?.setActionHandler) break;
          session.setActionHandler(action, () => {
            if (canUseRecoveryKeys() && ctx.reconnectPaused?.() === (action === "play")) togglePlay();
          });
          recoveryKeys.set(action, session);
        } catch { /* Some browsers reject individual transport actions. */ }
      }
    }
    const paused = waiting ?? video.paused;
    const m = paused ? PLAY : PAUSE;
    const label = paused ? "Play" : "Pause";
    const playButton = $("pl-play")!;
    const bigPlayButton = $("pl-bigplay")!;
    playButton.innerHTML = m;
    bigPlayButton.innerHTML = m;
    const hint = playButton.getAttribute("data-shortcut-hint") ?? " (Space/K)";
    playButton.setAttribute("aria-label", label + hint);
    bigPlayButton.setAttribute("aria-label", label + hint);
    stage.classList.toggle("is-paused", paused);
  };
  $("pl-play")!.addEventListener("click", togglePlay);
  $("pl-bigplay")!.addEventListener("click", togglePlay);
  const manualSeek = (time: number) => {
    if (replay) replay.manualSeek(time);
    else video.currentTime = time;
    ctx.onViewerSeek?.(time);
  };
  const skipTo = (time: number, automatic = false) => {
    replay?.stopManual();
    video.currentTime = time;
    if (automatic) ctx.onAutomaticSeek?.(time);
    else ctx.onViewerSeek?.(time);
  };
  $("pl-rew")!.addEventListener("click", () => {
    if (ownsVideo() && !ctx.onReconnectSkip?.(-ctx.skipStep)) manualSeek(Math.max(0, video.currentTime - ctx.skipStep));
  });
  $("pl-ff")!.addEventListener("click", () => {
    if (ownsVideo() && !ctx.onReconnectSkip?.(ctx.skipStep)) manualSeek(Math.min(video.duration || Infinity, video.currentTime + ctx.skipStep));
  });

  // ---- seek (preview locally, commit only on release) ----
  const canSeek = () => !document.hidden && !openMenu &&
    (previewTime === null || previewSource === video.src) &&
    earBar.hidden && $("pl-still")?.hidden !== false && ownsVideo();
  const pointerTime = (clientX: number) => {
    const { width, left } = seek.getBoundingClientRect();
    const fraction = (clientX - left) / width;
    const d = video.duration;
    return width > 0 && Number.isFinite(fraction) && Number.isFinite(d) && d > 0
      ? Math.min(1, Math.max(0, fraction)) * d : null;
  };
  const renderProgress = () => {
    const d = video.duration;
    if (!isFinite(d) || d <= 0) {
      played.style.width = handle.style.left = buffered.style.width = "0%";
      seek.setAttribute("aria-valuemax", "0");
      seek.setAttribute("aria-valuenow", "0");
      seek.removeAttribute("aria-valuetext");
      return;
    }
    const time = previewTime ?? video.currentTime;
    played.style.width = `${(time / d) * 100}%`;
    handle.style.left = played.style.width;
    let end = 0;
    for (let i = 0; i < video.buffered.length; i++) {
      if (video.buffered.start(i) <= video.currentTime) end = Math.max(end, video.buffered.end(i));
    }
    buffered.style.width = `${(end / d) * 100}%`;
    seek.setAttribute("aria-valuemax", String(Math.floor(d)));
    seek.setAttribute("aria-valuenow", String(Math.floor(time)));
    seek.setAttribute("aria-valuetext", previewTime === null ? fmt(time) : `Preview ${tipLabel.textContent}`);
  };
  const showTip = (time: number) => {
    const segment = skipSegments.find(s => time >= s.start && time < s.end);
    const label = chapterAt(video, time) || (segment ? skipLabel(segment.kind).replace(/^Skip /, "") : "");
    const fraction = time / video.duration;
    frames?.show(time);
    setText(tipLabel, label ? `${fmt(time)} · ${label}` : fmt(time));
    tip.style.left = `${fraction * 100}%`;
    tip.style.transform = `translateX(-${fraction * 100}%)`;
  };
  const preview = (time: number | null) => {
    const changed = (previewTime === null) !== (time === null);
    if (previewTime === null && time !== null) previewSource = video.src;
    previewTime = time;
    if (time !== null) {
      window.clearTimeout(hideTimer);
      showTip(time);
    } else {
      previewSource = undefined;
      frames?.hide();
      setText(tipLabel, fmt(video.currentTime));
      if (!disposed) show();
    }
    setText(seekStatus, time !== null && document.activeElement !== seek ? `Preview ${tipLabel.textContent}` : "");
    tip.style.opacity = time === null ? "" : "1";
    renderProgress();
    if (changed && introPromptSeconds) paintSkip();
  };
  const keys = createKeySeek(video, () => scrubPointer === null && !holdFrom && canSeek(), preview, manualSeek);
  function cancelSeek(): boolean {
    frames?.hide();
    if (holdFrom?.swipe && holdFrom.dragging) { endHold(); return true; }
    if (scrubPointer === null) return keys.cancel();
    const pointer = scrubPointer;
    scrubPointer = null;
    if (seek.hasPointerCapture?.(pointer)) seek.releasePointerCapture(pointer);
    preview(null);
    return true;
  }
  seek.addEventListener("pointerdown", (e) => {
    if (e.button !== 0 || e.isPrimary === false || holdFrom || scrubPointer !== null || !canSeek()) return;
    const time = pointerTime(e.clientX);
    if (time === null) return;
    keys.cancel();
    try { seek.setPointerCapture(e.pointerId); } catch { return; }
    scrubPointer = e.pointerId;
    preview(time);
  });
  seek.addEventListener("pointermove", (e) => {
    if (scrubPointer !== null && e.pointerId !== scrubPointer) return;
    const time = pointerTime(e.clientX);
    if (time === null || !canSeek()) { cancelSeek(); return; }
    if (scrubPointer !== null) preview(time);
    else if (previewTime === null) showTip(time);
  });
  seek.addEventListener("pointerup", (e) => {
    if (e.pointerId !== scrubPointer) return;
    const time = pointerTime(e.clientX);
    scrubPointer = null;
    if (time !== null && canSeek() && seek.hasPointerCapture?.(e.pointerId) !== false) manualSeek(time);
    preview(null);
  });
  const lost = (e: PointerEvent) => { if (e.pointerId === scrubPointer) cancelSeek(); };
  seek.addEventListener("pointercancel", lost);
  seek.addEventListener("lostpointercapture", lost);
  seek.addEventListener("pointerleave", () => { if (previewTime === null) frames?.hide(); });
  const outsideSeek = (e: Event) => { if (!seek.contains(e.target as Node)) cancelSeek(); };
  stage.addEventListener("click", outsideSeek, true);
  document.addEventListener("focusin", outsideSeek);
  window.addEventListener?.("blur", cancelSeek);
  window.addEventListener?.("pagehide", cancelSeek);
  document.addEventListener("visibilitychange", cancelSeek);
  const cancelSeekEvents = ["emptied", "seeking", "ended", "loadstart", "durationchange"];
  for (const event of cancelSeekEvents) onMedia(event, cancelSeek);

  // ---- volume ----
  const volSlider = $<HTMLInputElement>("pl-vol")!;
  const renderVolume = (persist = true) => {
    volumeControl.observed();
    volSlider.max = String(volumeControl.available() ? volumeControl.limit() : 1);
    volSlider.disabled = !volumeControl.available();
    volSlider.setAttribute("aria-valuetext", video.muted ? "Muted" : Math.round(video.volume * 100) + "%");
    volSlider.value = String(video.muted ? 0 : video.volume);
    const off = video.muted || video.volume === 0;
    const muteButton = $("pl-mute")!;
    muteButton.innerHTML = off ? icon("volume-x") || "🔇" : video.volume < 0.5 ? icon("volume-1") || "🔉" : icon("volume-2") || "🔊";
    muteButton.setAttribute("aria-label", (off ? "Unmute" : "Mute") + (muteButton.getAttribute("data-shortcut-hint") ?? " (M)"));
    if (!persist || ctx.privatePlayback || remoteSound(video)) return;
    try {
      // Persist the user's real intent, NOT an autoplay auto-mute: while auto-muted, save muted:false so the
      // next session starts sound-on (the tap-to-unmute path still restores audio this session). A genuine
      // user mute (mute button / volume 0) has autoMuted === false and is remembered as before.
      localStorage.setItem(VOL_KEY, JSON.stringify({ volume: volumeControl.requested(), muted: autoMuted || sceneMuted(video) ? false : video.muted }));
    } catch {
      /* best-effort */
    }
  };
  $("pl-mute")!.addEventListener("click", () => {
    if (!ownsVideo()) return;
    scenes?.manualMute();
    video.muted = !video.muted;
  });
  volSlider.addEventListener("input", () => {
    if (!ownsVideo()) return;
    scenes?.manualMute();
    if (!setPlayerVolume(video, Number(volSlider.value))) return;
    video.muted = video.volume === 0;
  });

  // ---- time label + clock ----
  // The label beside the current time shows the total, the time left or the time it ends (at the playback speed,
  // and still moving while paused), as the viewer chose; pressing it moves to the next one and remembers it. A
  // live stream keeps the plain label.
  const clockStyle = clockStyleFor();
  let privateTimeLabel = ctx.privatePlayback ? getSettings().timeLabelMode : undefined;
  const timeLabelEl = $("pl-dur")!;
  // The label button is reset inline (the template is plain markup); the global button:focus-visible ring still
  // shows on it, which an inline `all: unset` would remove. The hint says what pressing it does.
  timeLabelEl.setAttribute("title", TIME_LABEL_COPY.LABEL_HINT);
  const creditsEl = $("pl-credits")!;
  const sceneBadge = $("pl-credit-scene");
  const clockEl = $("pl-clock")!;
  const renderTime = () => {
    $("pl-cur")!.textContent = fmt(video.currentTime);
    const label = timeLabel(
      {
        mode: privateTimeLabel ?? getSettings().timeLabelMode,
        positionSeconds: video.currentTime,
        durationSeconds: video.duration,
        rate: video.playbackRate,
        nowMs: Date.now(),
        segments: skipSegments,
      },
      clockStyle,
      deviceLocalTime,
    );
    // Written only on a change: this runs several times a second, and a screen reader may read a focused
    // control again whenever its name is rewritten.
    setText(timeLabelEl, label?.text ?? fmt(video.duration));
    setLabel(timeLabelEl, label?.accessibility ?? null);
    creditsEl.hidden = !label?.credits;
    setText(creditsEl, label?.credits ?? "");
    setLabel(creditsEl, label?.creditsAccessibility ?? null);
  };
  const renderClock = () => {
    const on = getSettings().showClock;
    clockEl.hidden = !on;
    if (!on) return;
    const clock = clockLabel(Date.now(), clockStyle, deviceLocalTime);
    setText(clockEl, clock.text);
    setLabel(clockEl, clock.accessibility);
  };
  // Ends at and the clock follow the wall clock, so while either shows they are redrawn every second (playback's
  // own time updates stop while paused).
  let clockTimer = 0;
  const scheduleClockTick = () => {
    window.clearTimeout(clockTimer);
    clockTimer = 0;
    const s = getSettings();
    if ((privateTimeLabel ?? s.timeLabelMode) !== "endsAt" && !s.showClock) return;
    clockTimer = window.setTimeout(() => {
      renderTime();
      renderClock();
      scheduleClockTick();
    }, CLOCK_TICK_MS);
  };
  timeLabelEl.addEventListener("click", () => {
    if (ctx.privatePlayback) {
      privateTimeLabel = nextTimeLabelMode(privateTimeLabel ?? getSettings().timeLabelMode);
      renderTime();
      scheduleClockTick();
      return;
    }
    updateSettings({ timeLabelMode: nextTimeLabelMode(getSettings().timeLabelMode) });
  });
  const captions = captionEditor();
  let reading: ReturnType<typeof mountReading>;
  const renderer = mountCaptions(video, stage, captions, () => {
    reading?.style();
    if (openMenu === "subs") buildSubsMenu();
  });
  reading = mountReading(video, stage, subsMenu, {
    mask: text => maskSceneText(video, text),
    privatePlayback: ctx.privatePlayback, current: ownsVideo, look: renderer.look,
    redraw: () => { if (!disposed && openMenu === "subs") buildSubsMenu(); },
  });
  const captionPolicy = (s: ReturnType<typeof getSettings>) =>
    JSON.stringify([s.subtitlesMode, s.subtitleLang, s.subtitleFallbackLang, s.subOnlyPreferred]);
  let previousPolicy = ctx.replay && captionPolicy(getSettings());
  const offSettings = onSettingsChange((settings) => {
    frames?.hide();
    if (ctx.replay && previousPolicy !== captionPolicy(settings)) {
      previousPolicy = captionPolicy(settings);
      ctx.replay.captions.cancel();
      ctx.onSeasonPreferencesChanged?.();
      replay?.refresh();
    }
    if (ctx.upNext) renderStay();
    if (!settings.verticalSwipes && !touchVolume.hidden) endHold();
    touchVolume.hidden = !settings.verticalSwipes;
    renderer.refresh();
    reading?.style();
    renderTime();
    renderClock();
    scheduleClockTick();
    systemNext?.refresh();
  });

  // ---- fullscreen / pip / cast ----
  const fullscreen = $("pl-fs")!, pip = $("pl-pip")!;
  const fullscreenAvailable = () => document.fullscreenEnabled !== false &&
    typeof host.requestFullscreen === "function" && typeof document.exitFullscreen === "function";
  fullscreen.hidden = !fullscreenAvailable();
  pip.hidden = true;
  fullscreen.addEventListener("click", () => {
    if (!canSeek() || !fullscreenAvailable()) return;
    if (document.fullscreenElement) void document.exitFullscreen().catch(() => undefined);
    else void host.requestFullscreen().catch(() => undefined);
  });
  const receiver = mountReceiver(video, $<HTMLButtonElement>("pl-cast")!, ctx.receiverSource,
    () => canSeek() && scrubPointer === null && previewTime === null, message => flash(message));
  const frameSave = mountFrameSave(video, $<HTMLButtonElement>("pl-snap")!,
    frameOwner && ctx.canSaveFrame ? () => frameOwner.current() && !!ctx.canSaveFrame?.() : undefined,
    () => canSeek() && scrubPointer === null && previewTime === null, message => flash(message));
  const refreshOutput = () => { frameSave?.refresh(); frames?.clear(); receiver.refresh(); };
  const offReceiver = onProfilesChange(refreshOutput);

  // ---- next episode ----
  const nextButton = $<HTMLButtonElement>("pl-next");
  const requestNextEpisode = () => {
    try { ctx.onNextEpisode?.(); }
    finally { systemNext?.refresh(); }
  };
  nextButton?.addEventListener("click", requestNextEpisode);
  const skipCorner = host.querySelector<HTMLElement>(".pl-corner");
  let upcoming: ReturnType<typeof mountUpNext> | undefined;
  let failureSeconds = 0, failureTimer: number | undefined;
  const cancelFailureTimer = () => {
    if (failureTimer === undefined) return;
    window.clearInterval(failureTimer);
    failureTimer = undefined;
    failureSeconds = 0;
    document.removeEventListener("visibilitychange", cancelFailureTimer);
    window.removeEventListener("pagehide", cancelFailureTimer);
    renderStay();
  };
  const canAdvanceAfterFailure = () => !disposed && !mini?.active() && !panelOpen() && actions.panel.hidden &&
    !stillWatching.isPrompting() && !document.pictureInPictureElement && !document.hidden &&
    !!upcoming?.visible() && upcoming.root.isConnected && !upcoming.root.hasAttribute("inert") &&
    !!ctx.autoAdvance?.readyAfterFailure?.();
  const startFailureTimer = () => {
    if (!canAdvanceAfterFailure()) return;
    failureSeconds = 10;
    failureTimer = window.setInterval(() => {
      if (failureTimer === undefined) return;
      if (!canAdvanceAfterFailure()) return cancelFailureTimer();
      if (--failureSeconds > 0) return renderStay();
      cancelFailureTimer();
      ctx.autoAdvance?.afterFailure?.();
    }, 1000);
    document.addEventListener("visibilitychange", cancelFailureTimer);
    window.addEventListener("pagehide", cancelFailureTimer);
    renderStay();
  };
  if (skipCorner && ctx.upNext && ctx.autoAdvance) {
    upcoming = mountUpNext(skipCorner, ctx.upNext, {
      clock(confirm) {
        if (confirm) skipSegments = ctx.refreshSkipTiming?.(true) ?? skipSegments;
        const state = ctx.autoAdvance?.status();
        if ((state !== "ready" && !(state === "stay" && upcoming?.held())) ||
            !ownsVideo() || previewTime !== null || stillWatching.isPrompting() || document.hidden) return null;
        const interrupted = ctx.autoAdvance?.interrupted?.();
        if (interrupted) return { ...interrupted, paused: true, interrupted: true, failureSeconds };
        if (!onDemand() || video.seeking || video.error || video.readyState < 2) return null;
        const position = video.currentTime;
        return { position, duration: video.duration, rate: video.playbackRate, ended: video.ended,
          paused: video.paused || video.readyState < 3,
          credits: skipSegments.some(s => s.kind === "credits" && position >= s.start && position < s.end) };
      },
      cancelFailureTimer,
      hold: keepWarm => { ctx.autoAdvance?.stay(keepWarm); renderSkip(); },
      restore: () => { if (mounted()) stage.focus({ preventScroll: true }); },
      sourcesOnly: !ctx.onRetryEpisode,
      retry: ctx.onRetryEpisode || ctx.onShowSources ? () => {
        if (ctx.onRetryEpisode?.() || ctx.onShowSources?.()) return true;
        flash("Sources unavailable.");
        return false;
      } : undefined,
      advance: choose => { if (choose) ctx.upNext?.choose(); else requestNextEpisode(); },
    });
  }
  const stayBtn = $("pl-stay");
  const backBtn = stage.querySelector<HTMLElement>(".pl-back");
  let backConsumed = false;
  const renderStay = () => {
    if (!stayBtn || disposed || mini?.active()) return;
    const t = video.currentTime;
    const card = upcoming?.refresh() ?? false;
    if (nextButton && nextButton.hidden !== card) {
      nextButton.hidden = card;
      stage.classList.toggle("pl-upcoming", card);
    }
    const visible = (!upcoming || !Number.isFinite(video.duration)) && !video.ended && (nearCredits(t, video.duration) ||
      skipSegments.some(s => s.kind === "credits" && t >= s.start && t < s.end)) &&
      ctx.autoAdvance?.status() === "ready";
    if (stayBtn.hidden === visible) stayBtn.hidden = !visible;
    skipCorner?.classList.toggle("up-next", visible || card);
  };
  const dismissUpcoming = (action: "back" | "stay"): boolean => {
    if (upcoming?.visible()) {
      // Back leaves an ended file. Hiding its only recovery actions would strand the viewer.
      if (action === "back" && (video.ended || ctx.autoAdvance?.interrupted?.())) return false;
      if (action === "back" && activeSeg?.kind !== "credits" && cancelCountdown()) return true;
      return upcoming.dismiss();
    }
    if (disposed || !stayBtn || stayBtn.hidden || stillWatching.isPrompting() || ctx.autoAdvance?.status() !== "ready") return false;
    const focused = [stayBtn, backBtn, skipCancel].some(button => button === document.activeElement);
    // Short episodes can offer Stay during an intro, recap or preview. Back cancels that countdown
    // first. A direct Stay press always cancels the advance, and also keeps credits playing.
    const cancelledSkip = action === "back" && activeSeg?.kind !== "credits" && cancelCountdown();
    if (!cancelledSkip) {
      ctx.autoAdvance.stay();
      renderSkip();
    }
    if (focused) stage.focus({ preventScroll: true });
    return true;
  };
  // A final-second press can start before ended and release after it. A keyboard or remote can also click directly.
  stayBtn?.addEventListener("pointerdown", (e) => {
    if (e.isPrimary && e.button === 0 && dismissUpcoming("stay")) e.preventDefault();
  });
  const panelOpen = () => openMenu || timing.earOpen() || browser?.panel() || problem?.panel() || !!seasonDialog || !!postPlay;
  const pressBack = () => panelOpen() ? dismissSurface() : dismissUpcoming("back");
  const stayKey = (e: KeyboardEvent) => {
    if (e.defaultPrevented || e.isComposing || e.repeat || (e.key !== " " && e.key !== "Enter")) return;
    if (e.currentTarget === stayBtn ? dismissUpcoming("stay") : pressBack()) e.preventDefault();
  };
  stayBtn?.addEventListener("keydown", stayKey);
  stayBtn?.addEventListener("click", () => dismissUpcoming("stay"));
  backBtn?.addEventListener("keydown", stayKey);
  backBtn?.addEventListener("pointerdown", (e) => {
    backConsumed = e.isPrimary && e.button === 0 && !panelOpen() && dismissUpcoming("back");
    if (backConsumed) e.preventDefault();
  });
  backBtn?.addEventListener("click", (e) => {
    if ((backConsumed && e.detail > 0) || pressBack()) e.stopPropagation();
    backConsumed = false;
  });

  // ---- skip intro / outro ----
  // A manual intro prompt can lead or lag a known segment. Its target stays at the original end. With
  // automatic skip on (Settings > Playback), it counts down through real playback only and then skips by itself;
  // the cancel button beside it, Escape or the TV remote's Back stops that for this segment (autoSkip.ts, the apps'
  // countdown policy). The memory lives with the play session, so a source fallback keeps it; a countdown that was
  // running starts again on the new source.
  const skipBtn = $("pl-skipseg");
  const skipCancel = $("pl-skipseg-cancel");
  let activeSeg: SkipSegment | null = null;
  let skipDisposed = false;
  const skipViewer = viewerLocal("auto-skip-kinds");
  const initialSkip = autoSkipKindSetting(skipViewer);
  let autoSkipKinds = initialSkip?.values;
  let introPromptSeconds = initialSkip?.introPromptSeconds ?? 0;
  let promptSeg: SkipSegment | null = null;
  let lastDecision: AutoSkipDecision = { kind: "idle" };
  const readSkip = () => {
    const current = viewerLocal("auto-skip-kinds");
    return current && current.key === skipViewer?.key ? autoSkipKindSetting(current) : null;
  };
  let autoSkip = invalidatePendingAutoSkip(ctx.autoSkipMemory?.get() ?? autoSkipState(ctx.title), null);
  const keepAutoSkip = (next: AutoSkipState): void => {
    autoSkip = next;
    if (!skipDisposed) ctx.autoSkipMemory?.set(next);
  };
  let shownSkip = "";
  let titlePolicy: TitleSkips | null | undefined;
  let sampledCue: SkipSegment | null = null;
  let sampledSegments = skipSegments;
  let previousDelay = 0;
  const playbackActive = () => !video.paused && !video.seeking && !video.ended && video.readyState >= 3;
  // Never auto-seek underneath a preview or after the viewer chose to stay for the credits.
  const watchingCredits = () => ctx.autoAdvance?.staying?.() ?? ctx.autoAdvance?.status() === "stay";
  const configuredSkipDelay = () => previewTime !== null ||
    (activeSeg?.kind === "credits" && watchingCredits()) ? 0 :
    titleSkipDelay(activeSeg, { delay: getSettings().autoSkipDelaySeconds, kinds: autoSkipKinds }, titlePolicy);
  const renderSkip = () => {
    if (!skipBtn || !mounted()) return;
    skipSegments = ctx.refreshSkipTiming?.(false) ?? skipSegments;
    renderStay();
    if (sceneBadge) {
      const text = creditSceneLabel(ctx.creditScenes?.(), video.currentTime);
      const hint = text && !video.ended && !video.error && ownsVideo() && ctx.browse?.current() ? text : "";
      if (sceneBadge.hidden !== !hint) sceneBadge.hidden = !hint;
      setText(sceneBadge, hint);
    }
    const t = video.currentTime;
    const atPlayhead = () => skipSegments.find(s => t >= s.start && t < s.end - 0.5) ?? null;
    activeSeg = atPlayhead();
    const evaluate = (confirm = false) => {
      // Keep ordinary samples off profile storage. Revalidate at cue entry, edits and the seek boundary.
      const cue = activeSeg ?? (introPromptSeconds ? adjustedPrompt() : null);
      if (titleSkips && (confirm || cue !== sampledCue || !settingsMenu.hidden && sampledSegments !== skipSegments)) {
        sampledCue = cue;
        sampledSegments = skipSegments;
        if (cue || !settingsMenu.hidden) titlePolicy = titleSkips.refresh();
      }
      const delaySeconds = configuredSkipDelay();
      const reset = delaySeconds !== previousDelay && autoSkip.activeSegment !== null;
      previousDelay = delaySeconds;
      return advanceAutoSkip(reset ? invalidatePendingAutoSkip(autoSkip, t) : autoSkip, {
        mediaId: ctx.title,
        segment: activeSeg,
        position: t,
        duration: video.duration,
        playbackActive: !mini?.active() && playbackActive() && (!titleSkips || !document.hidden && !panelOpen() &&
          !stillWatching.isPrompting() && document.pictureInPictureElement !== video && zoomOutput.local()),
        delaySeconds,
      });
    };
    let step = evaluate();
    if (step.decision.kind === "skip") {
      if (!ownsVideo()) return;
      const current = ctx.refreshSkipTiming?.(true);
      if (current) {
        skipSegments = current;
        activeSeg = atPlayhead();
        step = evaluate(true);
        renderStay();
      }
    }
    keepAutoSkip(step.state);
    if (step.decision.kind === "skip") {
      skipTo(step.decision.targetSeconds, true);
      activeSeg = null;
    }
    lastDecision = step.decision;
    paintSkip();
  };
  const adjustedPrompt = () => video.seeking || video.ended || video.error || previewTime !== null || !onDemand()
    ? null : skipPromptAt(skipSegments, video.currentTime, introPromptSeconds);
  const paintSkip = () => {
    if (!skipBtn || !mounted()) return;
    const adjusted = introPromptSeconds !== 0 && (!activeSeg || activeSeg.kind === "intro");
    promptSeg = lastDecision.kind === "skip" ? null : adjusted ? adjustedPrompt() : activeSeg;
    if (promptSeg && !showSkipPrompt(promptSeg, titlePolicy)) promptSeg = null;
    // When a later or hidden button would hide a countdown, keep the warning and Cancel visible together.
    const segment = promptSeg ?? (lastDecision.kind === "prompt" ? activeSeg : null);
    const view = segment
      ? skipButtonView(segment, skipLabel(segment.kind), lastDecision, isAutoSkipSuppressed(autoSkip, segment))
      : skipButtonView(null, "", lastDecision, false);
    const deferred = !promptSeg && view.cancel;
    const shifted = adjusted && promptSeg?.kind === "intro" && !view.hidden;
    const shown = JSON.stringify([view, deferred, shifted]);
    if (shown === shownSkip) return;
    shownSkip = shown;
    // Assigning currentTime may set seeking immediately. Return focus before the hidden control loses it.
    const focusLost = previewTime === null &&
      (titleSkips || skipCorner?.classList.contains("intro-prompt") || skipCancel?.classList.contains("with-count")) &&
      ((document.activeElement === skipBtn && (view.hidden || deferred)) || (document.activeElement === skipCancel && !view.cancel));
    skipBtn.hidden = view.hidden || deferred;
    if (!skipBtn.hidden) {
      skipBtn.textContent = view.text;
      skipBtn.setAttribute("aria-label", view.ariaLabel);
      skipBtn.title = view.ariaLabel;
    }
    if (skipCancel) {
      skipCancel.hidden = !view.cancel;
      skipCancel.classList.toggle("with-count", deferred);
      const count = deferred && lastDecision.kind === "prompt" ? `Skipping ${activeSeg?.kind} in ${Math.ceil(lastDecision.remainingSeconds)}s` : "";
      setText($("pl-skipseg-count")!, count);
      if (view.cancel && activeSeg) {
        const label = (count ? count + ". " : "") + cancelAutoSkipLabel(activeSeg);
        skipCancel.setAttribute("aria-label", label);
        skipCancel.title = label;
      }
    }
    // A running countdown keeps its corner on screen while the rest of the chrome hides, so a skip never comes
    // unannounced. A class, not :has(), which the browsers in older TVs drop.
    skipCorner?.classList.toggle("counting", view.cancel);
    skipCorner?.classList.toggle("intro-prompt", shifted);
    if (focusLost) (deferred && skipCancel ? skipCancel : stage).focus({ preventScroll: true });
  };
  /** Cancel a running countdown for the segment playback is in. False when none is running. */
  const cancelCountdown = (): boolean => {
    if (!activeSeg || !skipCancel || skipCancel.hidden || !ownsVideo()) return false;
    const hadFocus = document.activeElement === skipCancel;
    keepAutoSkip(cancelAutoSkip(autoSkip, activeSeg));
    renderSkip();
    if (hadFocus) $("pl-play")?.focus();
    return true;
  };
  // The menu and S remain deliberate actions when a title suppresses its floating prompt.
  const manualSkip = (pressed = activeSeg): boolean => {
    if (!titleSkips || !pressed || !ownsVideo() || video.seeking || video.ended || video.error ||
        document.hidden || previewTime !== null || !titleSkips.authorised()) return false;
    skipSegments = ctx.refreshSkipTiming?.(true) ?? skipSegments;
    const current = skipSegments.find(s => s.kind === pressed.kind && s.start === pressed.start && s.end <= pressed.end &&
      video.currentTime >= s.start && video.currentTime < s.end - 0.5);
    if (!current || !ownsVideo()) { renderSkip(); return false; }
    keepAutoSkip(completeAutoSkip(autoSkip, current));
    skipTo(current.end);
    renderSkip();
    return true;
  };
  skipBtn?.addEventListener("click", () => {
    if (!ownsVideo() || titleSkips && !titleSkips.authorised()) return;
    if (promptSeg && !skipBtn.hidden) {
      const pressed = promptSeg;
      skipSegments = ctx.refreshSkipTiming?.(true) ?? skipSegments;
      const adjusted = pressed.kind === "intro" && introPromptSeconds !== 0;
      const current = adjusted ? adjustedPrompt() :
        skipSegments.find(s => s.kind === pressed.kind && video.currentTime >= s.start && video.currentTime < s.end);
      if (!current || (adjusted && (current.kind !== pressed.kind || current.start !== pressed.start ||
          current.end !== pressed.end || readSkip()?.introPromptSeconds !== introPromptSeconds || !ownsVideo()))) {
        renderSkip();
        return;
      }
      keepAutoSkip(completeAutoSkip(autoSkip, current));
      skipTo(current.end);
    }
    renderSkip();
  });
  skipCancel?.addEventListener("click", (e) => {
    e.stopPropagation();
    cancelCountdown();
  });
  // A seek the viewer makes starts any countdown again from where playback lands.
  onMedia("seeking", () => {
    if (ownsVideo()) keepAutoSkip(invalidatePendingAutoSkip(autoSkip, video.currentTime));
    if (introPromptSeconds) paintSkip();
  });

  // ---- still watching? ----
  // The guard (stillWatching.ts) decides; this block only draws its dialog and feeds it presses and the idle poll.
  const stillDialog = $("pl-still");
  const stillGo = $<HTMLButtonElement>("pl-still-go");
  const stillWatching = createStillWatchingGuard({
    settings: () => ({ enabled: getSettings().stillWatchingPrompt, afterEpisodes: getSettings().stillWatchingAfterEpisodes }),
    now: () => Date.now(),
    isPlaying: () => playbackActive() && ownsVideo(),
    pause: () => video.pause(),
    resume,
    show: (reason) => {
      if (mini?.active()) {
        mini.expand();
        if (disposed) return;
      }
      browser?.dismiss(false);
      problem?.dismiss(false);
      info?.dismiss(false);
      endHold();
      cancelSeek();
      const text = $("pl-still-text");
      if (text) setText(text, STILL_WATCHING_COPY[reason]);
      if (stillDialog) stillDialog.hidden = false;
      stillGo?.focus();
    },
    hide: () => {
      if (stillDialog) stillDialog.hidden = true;
    },
    leave: () => {
      timing.closeEar();
      closeMenus(false);
      if (stayBtn) stayBtn.hidden = true; // Stop watching always exits, even during the credits.
      host.querySelector<HTMLElement>(".pl-back")?.click();
    },
  });
  const noteStillHere = () => { cancelFailureTimer(); stillWatching.noteInteraction(); };
  host.addEventListener("pointerdown", noteStillHere);
  document.addEventListener("keydown", noteStillHere);
  // One chained timeout, the same timer idiom as the rest of the controls; dispose stops the chain.
  let stillPoll = 0;
  const pollStillWatching = () => {
    stillWatching.tick();
    stillPoll = window.setTimeout(pollStillWatching, STILL_WATCHING_POLL_MS);
  };
  stillPoll = window.setTimeout(pollStillWatching, STILL_WATCHING_POLL_MS);
  $("pl-still-go")?.addEventListener("click", (e) => {
    e.stopPropagation();
    if (!disposed) stillWatching.continueWatching();
  });
  $("pl-still-stop")?.addEventListener("click", (e) => {
    e.stopPropagation();
    if (!disposed) stillWatching.stop();
  });
  // The dialog keeps focus on its two buttons: arrows and Tab move between Stop and Continue (keyboards and TV
  // remotes alike), and a click on the scrim neither moves focus nor reaches the picture's tap to pause.
  stillDialog?.addEventListener("keydown", (e) => {
    if (e.key !== "ArrowLeft" && e.key !== "ArrowRight" && e.key !== "Tab") return;
    e.preventDefault();
    (document.activeElement === stillGo ? $("pl-still-stop") : stillGo)?.focus();
  });
  stillDialog?.addEventListener("pointerdown", (e) => {
    if (e.target === stillDialog) e.preventDefault();
  });
  stillDialog?.addEventListener("click", (e) => e.stopPropagation());

  // ---- tap-to-unmute pill (D6 autoplay) ----
  const unmuteBtn = $("pl-unmute");
  const hideUnmute = () => {
    autoMuted = false;
    if (unmuteBtn) unmuteBtn.hidden = true;
  };
  unmuteBtn?.addEventListener("click", (e) => {
    e.stopPropagation();
    if (!ownsVideo()) return;
    video.muted = false;
    if (video.volume === 0) setPlayerVolume(video, 1);
    hideUnmute();
  });

  // ---- menus ----
  const moments = ctx.momentSource && !ctx.live ? savedMoments(video, ctx.momentSource) : null;
  let shownMoments: ReturnType<NonNullable<typeof moments>> = null;
  let momentNotice = "";
  const subtitleInvoker = () => settingsMenu.contains($("pl-subs-btn")) ? actions.more : $("pl-subs-btn")!;
  let recorder: ReturnType<typeof import("./liveRecorder").mountLiveRecorder> | undefined;
  const backups = $("pl-live-alternatives");
  const stations = $("pl-stations"), stationRoot = $("pl-station-menu");
  let stationRetired = false;
  const currentStation = () => ctx.live && !stationRetired && !ctx.privatePlayback && ownsVideo() && !sourceRetired &&
    !document.hidden && !video.error && !video.ended ? ctx.livePanel?.() : undefined;
  const stationDelayControl = stationDelay(video, () => !!ctx.canDelayAudio?.() && !!currentStation()?.read() &&
    !document.pictureInPictureElement && (!video.remote || video.remote.state === "disconnected") &&
    !(video as HTMLVideoElement & { webkitCurrentPlaybackTargetIsWireless?: boolean }).webkitCurrentPlaybackTargetIsWireless);
  const linked = () => ctx.live && ownsVideo() ? ctx.liveAlternatives?.() ?? [] : [];
  // Only the currently open surface owns a route back. A dismissal, selection or replacement drops it.
  let menuBack: (() => void) | undefined;
  let together: ReturnType<typeof mountWatchTogether> | undefined;
  let seasonDialog: ReturnType<typeof openSeasonFiles>;
  let cuePreview: ReturnType<typeof mountCuePreview>;
  const dropPreview = () => { cuePreview?.dispose(); cuePreview = undefined; };
  const canReturn = () => ownsVideo() && !document.hidden && !sourceRetired && !stillWatching.isPrompting() &&
    (!actionViewer || actionViewer.current());
  const closeMenus = (restoreFocus = true) => {
    const restore = restoreFocus && openMenu === "subs" && subtitleInvoker() === actions.more;
    menuBack = undefined;
    seasonDialog?.dispose();
    info?.dismiss(false);
    titleSkips?.close();
    together?.close();
    settingsMenu.hidden = true;
    actions.panel.hidden = true;
    actions.more.setAttribute("aria-expanded", "false");
    backups?.setAttribute("aria-expanded", "false");
    stations?.setAttribute("aria-expanded", "false");
    station?.retire();
    settingsMenu.querySelector(".pl-linked")?.remove();
    settingsMenu.querySelector(".pl-moments")?.remove();
    recorder?.dismiss();
    shownMoments = null;
    momentNotice = "";
    subsMenu.hidden = true;
    subsMenu.querySelectorAll('[data-action="caption-style"][data-value^="preset:"]').forEach(button => button.remove());
    const wasOpen = openMenu !== null;
    openMenu = null;
    dropPreview();
    translation?.close();
    timing.menuClosed();
    captionVoice?.close();
    reading?.close();
    if (restore) actions.more.focus();
    if (wasOpen) show();
  };
  const fromMenu = (invoker: HTMLElement) => {
    if (openMenu !== "settings" || settingsMenu.hidden || !settingsMenu.contains(invoker)) return;
    const back = menuBack;
    closeMenus();
    return () => {
      if (canReturn() && !openMenu && !browser?.panel() && !problem?.panel()) openSettings(undefined, back, invoker);
    };
  };
  let refreshInfo: (() => void) | undefined;
  const showInfo = (from?: HTMLElement, focusMore = false) => {
    if (document.hidden || !ownsVideo() || stillWatching.isPrompting() || timing.earOpen() ||
        previewTime !== null || pinch || holdFrom || browser?.panel()) return;
    const parent = from && fromMenu(from);
    const invoker = parent ? actions.more : from ?? stage;
    if (!parent) closeMenus();
    openMenu = "info";
    show();
    let source = hls;
    let meters = webInfoReader(video, source, hlsInfo);
    info = openInfo(stage, meters.read(), (restore, back) => {
      meters.dispose();
      refreshInfo = undefined;
      window.clearTimeout(infoTimer);
      info = undefined;
      openMenu = null;
      if (restore && ownsVideo()) {
        if (back && parent) return parent();
        invoker.focus({ preventScroll: true });
        show();
      }
    }, document.documentElement.classList.contains("tv") ? parent ?? (() => {
      if (canReturn()) openSettings(undefined, () => showInfo(from, true));
    }) : undefined);
    if (focusMore) info.options?.focus({ preventScroll: true });
    const current = info;
    const refresh = () => {
      if (info !== current) return;
      if (!ownsVideo() || document.hidden || !current.panel.isConnected) return current.dismiss(false);
      if (source !== hls) {
        source = hls;
        meters.dispose();
        meters = webInfoReader(video, source, hlsInfo);
      }
      current.update(meters.read());
      infoTimer = window.setTimeout(refresh, 1000);
    };
    refreshInfo = () => {
      window.clearTimeout(infoTimer);
      refresh();
    };
    infoTimer = window.setTimeout(refresh, 1000);
  };
  let audioChoices: (() => void)[] = [];
  let subtitleChoices: TextTrack[] = [];
  let offeredFiles: OfferedSubtitle[] = [];
  let seriesButtons: { remember?: () => boolean; forget?: () => boolean } | undefined;
  const explanation = (reason?: string) => reason ? `<div class="pl-menu-empty">${escapeHtml(reason)}</div>` : "";
  // Remove only this read-only section. Rebuilding the menu would detach the focused TV control.
  let sourceRetired = false;
  const scaling = ctx.animationSource && !ctx.live ? animationScale(host, video,
    () => !disposed && !sourceRetired && getSettings().performance !== "reduced" &&
      ctx.animationSource?.() === hls ? hls : null,
    notice => {
      if (disposed) return;
      if (openMenu === "settings" && settingsMenu.querySelector('[data-action="player-animation"]')) buildSettingsMenu();
      if (notice) {
        flash(notice);
        rateStatus.textContent = notice;
      }
    }) : null;
  const allowScaling = (source: SourceRowFacts | null | false | undefined) => !!source &&
    !source.pills.some(p => /HDR|^DV$/i.test(p)) && !!scaling?.available() && speed.current();
  const tuning = ctx.canAdjustPicture && !ctx.live && choiceViewer ? pictureTuning(video, settingsMenu,
    () => !sourceRetired && ownsVideo() && !scaling?.active() && onDemand() && zoomOutput.local() &&
      choiceViewer.current() && !!ctx.canAdjustPicture?.() && !ctx.sourcePresentation?.()?.pills.some(p => /HDR|^DV$/i.test(p)),
    () => { if (!disposed) actions.more.focus(); }) : undefined;
  if (tuning) {
    for (const event of ["encrypted", "waitingforkey", "webkitneedkey"]) onMedia(event, tuning.retire);
    for (const event of ["loadstart", "emptied", "ended", "error", "enterpictureinpicture", "webkitbeginfullscreen",
      "webkitcurrentplaybacktargetiswirelesschanged"]) onMedia(event, tuning.reset);
  }
  const checkSource = () => {
    tuning?.retire();
    refreshOutput();
    scaling?.retire();
    const section = settingsMenu.querySelector(".pl-source-details");
    if (!section || ctx.sourcePresentation?.()) return;
    sourceRetired = true;
    section.remove();
  };
  window.addEventListener?.("vortx:addons-changed", checkSource);
  window.addEventListener?.("vortx:profile-changed", checkSource);
  let restarted = false;
  let offered: LiveGuideProgramme | null | undefined;
  const livePosition = (now: number, programme: LiveGuideProgramme | null | undefined) =>
    programme !== undefined && !disposed && ctx.live && !sourceRetired && stage.isConnected && !document.hidden &&
      (ctx.canSeek?.() ?? true) && video.isConnected !== false ? liveDVR(video, hls, programme, now) : undefined;
  const buildSettingsMenu = () => {
    const focused = focusedItem(settingsMenu);
    const sections: string[] = [];
    const alternatives = linked();
    if (tuning) sections.push(tuning.markup());
    if (recorder) sections.push(recorder.menu());
    if (alternatives.length) {
      sections.push(`<div class="pl-linked"><div class="pl-menu-h">Linked channels · Open sources</div>
        ${alternatives.map(row => `<button type="button" class="pl-menu-item pl-menu-two" role="menuitem"
          data-action="player-live-alternative" data-value="${escapeHtml(row.key)}">
          <span>${row.primary ? "Return to primary" : "Backup"} · <bdi>${escapeHtml(row.label)}</bdi></span>
          <span class="pl-menu-detail">${escapeHtml(row.detail)}</span></button>`).join("")}</div>`);
    }
    const source = !sourceRetired && ctx.sourcePresentation?.();
    if (source) {
      sections.push(`<div class="pl-source-details"><div class="pl-menu-h">Reported source</div>
        <div class="sb-sample">${sourceBadgeSummary(getSettings(), source, undefined, badgePackEditor()?.pack())}</div>
        ${explanation(source.reason)}</div>`);
    }
    if (ctx.live && (ctx.liveProgramme || ctx.liveChannel)) {
      const now = Date.now();
      offered = ctx.liveProgramme?.(now);
      const position = livePosition(now, offered);
      if (restarted && position) {
        sections.push('<button class="pl-menu-item" role="menuitem" data-action="player-live-edge">Return to live</button>');
      } else if (position?.restart !== undefined && offered) {
        sections.push('<button class="pl-menu-item" role="menuitem" data-action="player-live-restart">Restart programme · ' +
          escapeHtml(offered.title) + '</button>');
      } else {
        sections.push('<div class="pl-menu-h">Programme restart unavailable for this source</div>');
      }
    }
    shownMoments = moments?.() ?? null;
    if (shownMoments) {
      const entries = shownMoments.times.map(ms => {
        const label = fmt(ms / 1000) + (ms % 1000 ? "." + String(ms % 1000).padStart(3, "0") : "");
        return `<button class="pl-menu-item" role="menuitem" data-action="player-moment-seek" data-value="${ms}">Go to ${label}</button>
          <button class="pl-menu-item" role="menuitem" data-action="player-moment-remove" data-value="${ms}">Remove ${label}</button>`;
      });
      sections.push(`<div class="pl-moments"><div class="pl-menu-h">Saved moments · This device</div>
        <button class="pl-menu-item" role="menuitem" data-action="player-moment-add">Save moment</button>
        <div role="status">${explanation(momentNotice)}</div>${entries.join("")}</div>`);
    }
    // Quality (hls levels). -1 == Auto. levels[].height gives the resolution.
    const levels = (hls?.levels ?? []) as Array<{ height?: number; bitrate?: number }>;
    if (levels.length > 1) {
      const cur = hls?.manualLevel ?? -1;
      const rows = [{ label: "Auto", value: "-1", active: cur === -1 }].concat(
        levels.map((l, i) => ({
          label: l.height ? `${l.height}p` : l.bitrate ? `${Math.round(l.bitrate / 1000)} kbps` : `Level ${i + 1}`,
          value: String(i),
          active: cur === i,
        })),
      );
      sections.push(`<div class="pl-menu-h">Quality</div>${menuItems(rows, "player-quality")}`);
    }
    const audio = ctx.audioMenu?.();
    if (audio) {
      audioChoices = audio.tracks.map(track => track.choose);
      const rows = audio.tracks.map(({ label, active }, i) => ({ label, active, value: String(i) }));
      sections.push(`<div class="pl-menu-h">Audio</div>${explanation(audio.reason)}${menuItems(rows, "player-audio")}`);
    }
    if (sound.current()) {
      const state = sound.state();
      const message = remoteSound(video) ? "Player volume is unavailable on this route. Check your device or receiver." :
        !volumeControl.available() ? "Use your device volume buttons. This player cannot limit sound here." :
        "Player limit " + Math.round(volumeControl.limit() * 100) + "%. Night sound caps this video at 50% or your lower limit.";
      const nightRows = [
        { label: "Follow schedule", value: "auto" }, { label: "On for this video", value: "on" },
        { label: "Off for this video", value: "off" },
      ].map(row => ({ ...row, active: row.value === sound.choice() }));
      sections.push('<div class="pl-menu-h">Night sound' + (volumeControl.available() ? state.night ? " · On" : " · Off" : "") +
        "</div>" + explanation(message) + (volumeControl.available() ? menuItems(nightRows, "player-night") : ""));
    }
    const rate = video.playbackRate;
    const current = speedCurrent();
    const enabled = current && onDemand();
    const speedRows = SPEEDS.map(s => ({ label: s === 1 ? "Normal" : `${s}x`, value: String(s), active: s === rate }));
    const control = (value: string, label: string, disabled: boolean, checked?: boolean) =>
      `<button type="button" class="pl-menu-item" data-action="player-speed" data-value="${value}"
        ${checked === undefined ? 'role="menuitem"' : `role="menuitemcheckbox" aria-checked="${checked}"`}${disabled ? " disabled" : ""}>${label}</button>`;
    const remember = current && speed.remembered();
    const note = !current ? "Reopen playback to change speed." : !enabled ? "Speed requires on-demand video." : speedNote;
    sections.push(`<div class="pl-menu-h">Speed · ${escapeHtml(rateText())}</div>${explanation(note)}
      ${control("slower", "Slower by 0.05×", !enabled || rate <= 0.5)}
      ${control("faster", "Faster by 0.05×", !enabled || rate >= 2)}
      ${ctx.privatePlayback ? explanation("Speed changes stay in this private playback.") :
        control("remember", "Remember speed on this device · " + (remember ? "On" : "Off"),
          !current || !speed.canSave() || (!remember && (!enabled || !normalSpeed(rate) || holdUnrestored)), remember)}
      ${control("reset", ctx.privatePlayback ? "Reset to 1×" : "Reset to 1× and forget", !current || (!enabled && !remember))}
      ${menuItems(speedRows, "player-speed", !enabled)}`);
    if (scaling && (scaling.active() || allowScaling(source))) {
      sections.push(`<div class="pl-menu-h">Picture</div>
        <button type="button" class="pl-menu-item" data-action="player-animation" role="menuitemcheckbox"
          aria-checked="${scaling.active()}">Animation upscaling · ${scaling.active() ? "On" : "Off"}</button>
        ${explanation("For this source only. Returns to normal for subtitles, seeking or slow playback.")}`);
    }
    // Aspect ratio / zoom (object-fit), mirroring the apps' Aspect Ratio panel.
    const fit = video.style.objectFit || "contain";
    const aspectRows = ASPECTS.map((a) => ({ label: a.label, value: a.value, active: fit === a.value }));
    sections.push(`<div class="pl-menu-h">Aspect Ratio</div>${menuItems(aspectRows, "player-aspect")}`);
    // Sleep timer: pause playback after the chosen delay.
    const sleepRows = SLEEPS.map((s) => ({ label: s.label, value: String(s.mins), active: sleepMins === s.mins }));
    sections.push(`<div class="pl-menu-h">Sleep Timer</div>${menuItems(sleepRows, "player-sleep")}`);
    $("pl-menu-choices")!.innerHTML = sections.join("");
    if (focused?.action === "player-speed" && ((focused.value === "faster" && rate >= 2) ||
      (focused.value === "slower" && rate <= 0.5))) focused.value = String(rate);
    // A profile change disables every speed button. Keep focus in the menu on a safe, selected item.
    if (focused?.action === "player-speed" && !current) {
      const selected = settingsMenu.querySelector<HTMLElement>('[data-action="player-aspect"][aria-checked="true"]');
      (selected ?? $("pl-settings-btn"))?.focus();
    } else refocus(settingsMenu, focused);
    if (focused?.action === "player-recording" && !settingsMenu.contains(document.activeElement)) {
      (settingsMenu.querySelector<HTMLElement>('[data-action="player-recording"]') ?? $("pl-settings-btn"))?.focus();
    }
    if (focused?.action === "player-animation" && !settingsMenu.contains(document.activeElement)) $("pl-settings-btn")?.focus();
  };
  // The Timing snapshot identifies an app file. Only its exact, sole showing track is editable.
  let repair: ReturnType<typeof repairLegacyCaptions> = null;
  let repairTarget: ReturnType<typeof captureLegacyTarget> = null;
  let repairRetired = false;
  const clearRepair = () => { repair?.restore(); repair = null; };
  const timingSnapshot = (): TimingSnapshot | null => {
    const snapshot = ctx.timing?.() ?? null;
    const active = snapshot?.active;
    if (!snapshot || !active?.track) { clearRepair(); return snapshot; }
    const showing = Array.from(video.textTracks).filter(t =>
      t.mode === "showing" && ["captions", "subtitles", "forced"].includes(t.kind));
    if (disposed || showing.length !== 1 || showing[0] !== active.track || !(ctx.canSeek?.() ?? true)) {
      clearRepair();
      return { ...snapshot, active: null };
    }
    if (repair && (repair.target.track !== active.track || !repair.target.current())) clearRepair();
    return repair ? { ...snapshot, active: { ...active, cues: repair.cues } } : snapshot;
  };
  let protectedCues = ctx.protectedPlayback || !!video.mediaKeys;
  const cueOwner = ctx.timing && !ctx.privatePlayback && !ctx.live ? viewerLocal("caption-reading") : null;
  function localCues(snapshot: TimingSnapshot | null) {
    const file = snapshot?.active?.own;
    return file && snapshot.active?.track && snapshot.active.cues === file.cues && snapshot.active.key === file.key &&
      snapshot.state.subtitle?.kind === "file" && snapshot.state.subtitle.key === file.key && pickedSubtitle(file) &&
      !protectedCues && !video.mediaKeys && !video.srcObject && !video.error && !video.ended && !repairRetired &&
      !document.hidden && !sourceRetired && ownsVideo() && cueOwner?.current() ? file : undefined;
  }
  const translation = cueOwner && reading ? mountCaptionTranslation(subsMenu, {
    pick: () => {
      if (!reading.localOutput() || sceneCaptionsMasked(video) ||
          (video as HTMLVideoElement & { webkitCurrentPlaybackTargetIsWireless?: boolean }).webkitCurrentPlaybackTargetIsWireless) return;
      const snapshot = timingSnapshot(), file = localCues(snapshot), track = snapshot?.active?.track;
      if (!file || !track || !snapshot || pickedSubtitle(file)?.issue !== "") return;
      const { phase } = snapshot.state;
      return { file, track, source: video.src + "\n" + video.currentSrc,
        hand: phase.kind === "hand" ? phase.handSeconds : 0,
        ratio: phase.kind === "hand" && phase.ratioId ? frameRatioById(phase.ratioId) : null };
    },
    available: reading.translationAvailable, display: reading.displayTranslation,
    mask: text => maskSceneText(video, text),
    clearOriginal: track => {
      if (timingSnapshot()?.active?.track !== track) return false;
      ctx.onSelectSubtitle(null);
      return track.mode !== "showing";
    },
    refresh: () => { if (!disposed && openMenu === "subs") buildSubsMenu(); },
  }) : undefined;
  const captionVoice = cueOwner && ctx.canReadAloud && !protectedCues ? mountCaptionVoice(video, subsMenu, () => {
    const snapshot = timingSnapshot(), track = snapshot?.active?.track, file = localCues(snapshot);
    return track && file && ctx.canReadAloud?.(track) ? { track, file } : undefined;
  }, text => maskSceneText(video, text), () => {
    if (!disposed && openMenu === "subs") buildSubsMenu();
  }, text => showTimingNotice(text)) : undefined;
  function closePreview() {
    dropPreview();
    if (openMenu !== "subs" || disposed) return;
    buildSubsMenu();
    if (canReturn()) (subsMenu.querySelector<HTMLElement>('[data-action="player-cue-preview"]') ??
      subsMenu.querySelector<HTMLElement>('[aria-checked="true"]'))?.focus();
  }
  function openPreview() {
    const snapshot = timingSnapshot(), file = localCues(snapshot);
    if (!snapshot || !file) return;
    const track = snapshot.active?.track, { src, currentSrc, duration } = video;
    const { phase } = snapshot.state;
    const current = () => {
      if (openMenu !== "subs" || subsMenu.hidden || video.src !== src || video.currentSrc !== currentSrc ||
          !Object.is(video.duration, duration)) return false;
      const next = timingSnapshot();
      return localCues(next) === file && next?.active?.track === track;
    };
    subsMenu.textContent = "";
    cuePreview = mountCuePreview(subsMenu, file, {
      current, position: video.currentTime, hand: phase.kind === "hand" ? phase.handSeconds : 0,
      ratio: phase.kind === "hand" && phase.ratioId ? frameRatioById(phase.ratioId) : null,
      mask: text => maskSceneText(video, text),
      step: deltaSeconds => ctx.onTimingAction?.({ type: "step", deltaSeconds }, true) === true,
      canExport: () => !!src && src === currentSrc && src === ctx.offlineSource?.url &&
        Number.isFinite(duration) && duration > 0 && ctx.offlineSource.current(),
      close: closePreview,
    });
    if (!cuePreview) closePreview();
  }
  const buildSubsMenu = () => {
    if (cuePreview?.current()) return;
    const lostPreview = !!cuePreview;
    dropPreview();
    const focused = focusedItem(subsMenu);
    const panel = translation?.panel() || reading?.panel();
    if (panel) {
      subsMenu.innerHTML = panel;
      refocus(subsMenu, focused);
      return;
    }
    if (timing.view() !== "main") {
      // A Timing view (the frame rate list or the line picker) is drawn in place of the menu's main list.
      subsMenu.innerHTML = timing.viewMarkup();
      if (!timing.afterRender()) refocus(subsMenu, focused);
      return;
    }
    const selection = ctx.subtitleMenu?.();
    const tracks = selection?.tracks ?? Array.from(video.textTracks).filter((t) => t.kind === "subtitles" || t.kind === "captions");
    // A slower file can insert ahead of the focused row. Follow the track, never the old slot.
    if (focused && (focused.action === "player-subtitle" || focused.action === "player-subtitle-remove")) {
      const next = tracks.indexOf(subtitleChoices[Number(focused.value)]);
      focused.value = String(next);
      if (next < 0) focused.action = "player-subtitle";
    }
    subtitleChoices = tracks;
    offeredFiles = selection?.offered ?? [];
    if (focused?.action === "player-subtitle-stream" && !offeredFiles.some(row => row.slot === Number(focused.value))) {
      const next = tracks.findIndex(track => selection?.matches?.get(track)?.streamSlot === Number(focused.value));
      focused.action = "player-subtitle";
      focused.value = String(next);
    }
    const offered = offeredFiles.map(row =>
      menuItems([{ label: row.label, value: String(row.slot), active: false, busy: row.loading,
        detail: row.loading ? "Loading…" : "This source" }], "player-subtitle-stream")).join("");
    seriesButtons = selection?.series;
    const series = (seriesButtons?.remember
      ? '<button class="pl-menu-item" role="menuitem" data-action="player-series-remember">Remember this subtitle for this series<span class="pl-menu-detail">On this device. Uses your preferences if unavailable.</span></button>'
      : "") + (seriesButtons?.forget
      ? '<button class="pl-menu-item" role="menuitem" data-action="player-series-forget">Forget series subtitle</button>' : "");
    const snapshot = timingSnapshot(), active = snapshot?.active;
    const own = localCues(snapshot);
    const anyShowing = tracks.some((t) => t.mode === "showing");
    const rows = menuItems([{ label: "Off", value: "-1", active: !anyShowing }], "player-subtitle") +
      tracks.map((track, i) => {
        const match = selection?.matches?.get(track);
        const tag = trackLanguage(match?.language ?? track.language);
        const lang = tag && !/^(und|mul|zxx)(-|$)/.test(tag) ? tag.toUpperCase() : "";
        const safe = track.label && track.label.length <= 128 && !/[\\/\u0000-\u001f\u202a-\u202e\u2066-\u2069]|(?:file|blob|data):/i.test(track.label);
        const name = safe ? track.label : lang || `Track ${i + 1}`;
        const label = track.label && tracks.some(t => t !== track && t.label === track.label) ? `${name} (${i + 1})` : name;
        const detail: string[] = [];
        if (match) {
          detail.push(match.origin, lang || "Language unknown");
          if (match.forced) detail.push("Forced");
          if (match.sdh) detail.push("SDH");
          if (match.endSeconds !== undefined) {
            detail.push("Original end " + fmt(match.endSeconds));
            if (!ctx.live && Number.isFinite(video.duration) && video.duration > 0) {
              detail.push((match.endSeconds > video.duration ? "past video end " : "video end ") + fmt(video.duration));
            }
          } else detail.push("Browser timing");
        }
        if (track.mode === "showing" && match) {
          if (match.origin === "Embedded") {
            // TextTrack has no codec API. Look only at text already exposed by the showing
            // track, never enabling a track or inferring a bitmap from missing cues.
            let text = false;
            try {
              text = !protectedCues && !video.mediaKeys && typeof (track.cues?.[0] as VTTCue | undefined)?.text === "string";
            } catch { /* Some browser tracks expose no cues. */ }
            detail.push(text ? "Text" : "Format unknown", "Playback only");
          } else if (active?.track === track && active.cues.length) {
            detail.push("Text", active.cues.length + " cues", "Timing available");
            if (!own) detail.push("Export unavailable");
          }
        }
        const remove = match?.local && ctx.onRemoveSubtitle
          ? `<button type="button" class="pl-menu-item" role="menuitem" data-action="player-subtitle-remove" data-value="${i}" aria-label="Remove ${escapeHtml(label)} from this playback">Remove from this playback</button>`
          : "";
        return menuItems([{ label, value: String(i), active: track.mode === "showing", detail: detail.join(" · ") }], "player-subtitle") + remove;
      }).join("");
    const preview = own ? '<button type="button" class="pl-menu-item" role="menuitem" data-action="player-cue-preview">Preview local cues and timing</button>' : "";
    repairTarget = !repairRetired && active?.track && (repair || hasRtl(active.cues))
      ? repair?.target ?? captureLegacyTarget(active.track) : null;
    const legacy = repairTarget ? `<button type="button" class="pl-menu-item" data-action="player-legacy-rtl"
      role="menuitemcheckbox" aria-checked="${!!repair}">Repair reversed Arabic or Hebrew · ${repair ? "On" : "Off"}
      <span class="pl-menu-detail">This track only. Switch off to restore the original text.</span></button>` : "";
    const s = captions.preview();
    const sizeRows = SUB_SIZES.map((z) => ({ label: z.label, value: String(z.scale), active: Math.abs(s.subtitleScale - z.scale) < 0.05 }));
    const background = s.backing === "auto" ? s.subtitleEdge !== "outline" : s.backing !== "0";
    const bgRows = [
      { label: "On", value: "box", active: background },
      { label: "Off", value: "outline", active: !background },
    ];
    // "Add subtitle file" ends the subtitle list, whether or not this source has subtitles.
    const seasonFiles = ctx.onSeasonFilesChanged && ctx.browse?.seasonFiles?.current() ?
      '<button type="button" role="menuitem" class="pl-menu-item" aria-haspopup="dialog" data-action="player-season-files">' +
      "Season " + ctx.browse.seasonFiles.season + " subtitles</button>" : "";
    const addFile = ctx.onSubtitleFile
      ? `<button class="pl-menu-item" role="menuitem" data-action="player-subtitle-file">${escapeHtml(TIMING_COPY.R_ADD_FILE)}</button>`
      : "";
    subsMenu.innerHTML =
      `<div class="pl-menu-h">Subtitles</div>${explanation(selection?.reason)}${series}${rows}${offered}${tracks.length || offeredFiles.length ? "" : '<div class="pl-menu-empty">No subtitles for this source</div>'}${seasonFiles}${addFile}` +
      (reading?.launcher() || explanation(reading || video.mediaKeys ?
        "Second captions are unavailable for protected video. Use the main subtitle track." :
        "Second captions are unavailable for this profile. Use the main subtitle track.")) +
      legacy + preview + (own ? translation?.launcher() ?? "" : "") + timing.groupMarkup(anyShowing) + (captionVoice?.markup() ?? "") +
      (ctx.privatePlayback ? explanation("Private playback uses your saved subtitle style. Timing changes stay in this player.") :
      `<div class="pl-menu-h">Size</div>${menuItems(sizeRows, "player-subsize")}` +
      `<div class="pl-menu-h">Background</div>${menuItems(bgRows, "player-subbg")}` +
      `<div class="pl-menu-h">Subtitle style</div>${sample(s)}<p class="caption-note">${renderer.status() ||
        "Horizontal web text. Your browser may override styling."} Set a position for each orientation. Manage saved presets in Settings → Subtitle Style.</p>` +
      captionRows(captions, (label, buttons) => `<div class="pl-menu-h">${label}</div>${buttons}`, !renderer.status(), true));
    if (!ctx.privatePlayback) wireCaptionPreview(subsMenu, captions, () => {
      renderer.refresh();
      reading?.style();
      buildSubsMenu();
    }, !renderer.status(), () => !disposed && openMenu === "subs" && ownsVideo());
    if (!captions.current()) {
      subsMenu.querySelectorAll<HTMLButtonElement>('[data-action="player-subsize"],[data-action="player-subbg"]')
        .forEach(button => { button.disabled = true; });
    }
    if (lostPreview && canReturn()) subsMenu.querySelector<HTMLElement>('[aria-checked="true"]')?.focus();
    else if (!timing.afterRender()) refocus(subsMenu, focused);
  };
  // The subtitle Timing group and its tools: drawn in the Subtitles menu, plus the ear bar of their own.
  const timing = createTimingSurfaces({
    video,
    menu: subsMenu,
    earBar,
    resume,
    snapshot: timingSnapshot,
    act: (action, measured) => ctx.onTimingAction?.(action, measured) ?? false,
    notice: (text) => showTimingNotice(text),
    renderMenu: () => {
      if (openMenu === "subs") buildSubsMenu();
    },
    closeMenus: () => closeMenus(),
    back: () => dismissSurface(),
    suspendMenu: () => {
      const back = menuBack;
      closeMenus(false);
      return () => { if (canReturn()) openSubtitles(back, true); };
    },
    restoreFocus: () => subtitleInvoker().focus(),
  });
  const trackChanged = () => {
    translation?.sync();
    captionVoice?.refresh();
    reading?.admission();
    if (disposed || (!repair && openMenu !== "subs")) return;
    timing.sync();
    if (openMenu === "subs") buildSubsMenu();
  };
  const retireRepair = () => {
    timing.clearMatches();
    repairRetired = true;
    repairTarget = null;
    clearRepair();
    trackChanged();
  };
  onMedia("vortx:scene-mask", () => { translation?.clear(); if (cuePreview) closePreview(); else trackChanged(); });
  for (const event of ["enterpictureinpicture", "leavepictureinpicture", "webkitbeginfullscreen",
    "webkitendfullscreen", "webkitcurrentplaybacktargetiswirelesschanged"]) onMedia(event, trackChanged);
  const hidePreview = () => {
    if (document.hidden) {
      translation?.clear();
      if (cuePreview) closePreview();
    } else if (openMenu === "subs") buildSubsMenu();
  };
  document.addEventListener("visibilitychange", hidePreview);
  for (const event of ["encrypted", "waitingforkey", "webkitneedkey"]) onMedia(event, () => {
    protectedCues = true;
    trackChanged();
  });
  for (const event of ["emptied", "loadstart", "durationchange", "error", "ended"]) onMedia(event, () => {
    translation?.clear();
    if (event !== "error" && event !== "ended") timing.clearMatches();
    if (cuePreview) closePreview();
    else if (openMenu === "subs") buildSubsMenu();
  });
  const offRepair = onSessionAuthority(retireRepair);
  window.addEventListener?.("vortx:profile-changed", retireRepair);
  window.addEventListener?.("vortx:addons-changed", trackChanged);
  video.textTracks?.addEventListener?.("change", trackChanged);
  video.textTracks?.addEventListener?.("removetrack", trackChanged);
  const openSettings = (shortcut?: Shortcut, back?: () => void, focus?: HTMLElement) => {
    endHold();
    timing.closeEar();
    closeMenus();
    syncSpeed();
    buildSettingsMenu();
    settingsMenu.hidden = false;
    openMenu = "settings";
    mini?.refresh();
    menuBack = back ?? (() => {
      const quick = shortcut && stage.querySelector<HTMLElement>(`[data-quick="${shortcut}"]`);
      (quick && !quick.closest("[hidden], [disabled]") ? quick : actions.more).focus();
    });
    scenes?.refresh();
    together?.refresh();
    titleSkips?.refresh();
    replay?.refresh();
    actions.more.setAttribute("aria-expanded", "true");
    show();
    if (focus && settingsMenu.contains(focus) && !focus.closest("[hidden], [disabled]")) focus.focus();
    else if (focus || shortcut || document.documentElement.classList.contains("tv")) {
      const target = shortcut ? `[data-action="player-${shortcut}"]:not([disabled])` : '[data-action="player-info"]';
      (settingsMenu.querySelector<HTMLElement>(target + '[role="menuitemradio"][aria-checked="true"]') ??
        settingsMenu.querySelector<HTMLElement>(target) ?? settingsMenu.querySelector<HTMLElement>("[data-player-edit]"))?.focus();
    }
  };
  $("pl-settings-btn")!.addEventListener("click", () => {
    if (openMenu === "settings") closeMenus();
    else openSettings();
  });
  backups?.addEventListener("click", () => {
    if (disposed || backups.hidden || document.hidden || !ownsVideo()) return;
    if (stage.classList.contains("pl-hidden")) return show();
    if (openMenu === "settings") return closeMenus();
    if (openMenu || stillWatching.isPrompting() || timing.earOpen() || previewTime !== null || pinch || holdFrom) return;
    if (!linked().length) return renderChannels();
    openSettings(undefined, () => (backups.hidden ? actions.more : backups).focus());
    backups.setAttribute("aria-expanded", "true");
    settingsMenu.querySelector<HTMLElement>('[data-action="player-live-alternative"]')?.focus();
  });
  const returnToStation = () => {
    if (disposed) return;
    (stations && !stations.hidden && currentStation() ? stations : stage).focus({ preventScroll: true });
  };
  const station = stationRoot && stations ? stationMenu(stationRoot, {
    current: () => openMenu === "station" && channelPlaying && !video.paused && !stillWatching.isPrompting() &&
      !video.seeking && !stage.classList.contains("pl-hidden") ? currentStation() : undefined,
    close: () => { closeMenus(false); returnToStation(); },
    tracks: () => !!ctx.audioMenu?.().tracks.length,
    settings: key => openSettings(key, () => openStation(key)),
    delay: stationDelayControl,
  }) : undefined;
  const openStation = (restore?: string) => {
    if (!station || !stations || stations.hidden || disposed || document.hidden) return;
    if (stage.classList.contains("pl-hidden")) return show();
    if (openMenu === "station") return dismissSurface();
    if (openMenu || !channelPlaying || video.paused || !canGesture() || pinch || heldRate !== null || holdFrom) return;
    openMenu = "station";
    menuBack = returnToStation;
    stations.setAttribute("aria-expanded", "true");
    show();
    station.refresh(restore);
  };
  stations?.addEventListener("click", () => openStation());
  const openSubtitles = (back?: () => void, fromEar = false) => {
    captions.refresh();
    renderer.refresh();
    buildSubsMenu();
    subsMenu.hidden = false;
    openMenu = "subs";
    menuBack = back ?? (() => subtitleInvoker().focus());
    show();
    if (fromEar || subtitleInvoker() === actions.more) {
      const row = fromEar && subsMenu.querySelector<HTMLElement>('[data-action="player-timing"][data-value="R_TAP"]');
      (row || subsMenu.querySelector<HTMLElement>("button:not([disabled])"))?.focus();
    }
  };
  $("pl-subs-btn")!.addEventListener("click", event => {
    endHold();
    timing.closeEar();
    if (openMenu === "subs") return closeMenus();
    const parent = fromMenu(event.currentTarget as HTMLElement);
    if (!parent) closeMenus();
    openSubtitles(parent);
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
    if (menu === settingsMenu && (e.key === "ArrowLeft" || e.key === "ArrowRight") &&
        tuning?.adjust(e.target, e.key === "ArrowLeft" ? -1 : 1)) return true;
    if (!menu || (e.key !== "ArrowUp" && e.key !== "ArrowDown")) return false;
    if (e.target instanceof HTMLElement && typeof e.target.matches === "function" && e.target.matches("input[type=range]") && !e.target.hasAttribute("data-picture")) return false;
    const direction = e.key === "ArrowDown" ? 1 : -1;
    const items = Array.from(menu.querySelectorAll<HTMLElement>("button:not([disabled]), input[data-scene], input[data-together], input[data-picture]")).filter(item => !item.closest("[hidden]"));
    if (items.length === 0) return false;
    const at = items.findIndex((item) => item === document.activeElement);
    const next = at < 0 ? (direction > 0 ? 0 : items.length - 1) : at + direction;
    if (next < 0 || next >= items.length) timing.extendLines(direction);
    else items[next]?.focus();
    return true;
  };

  const browser = ctx.browse && !ctx.live ? mountPlayerBrowser(stage, ctx.browse, {
    address: ctx.address, seconds: () => video.currentTime, show: () => show(), fromMenu,
    allowed: () => !disposed && !stillWatching.isPrompting() && !timing.earOpen() &&
      !openMenu && previewTime === null && !pinch && ((ctx.canSeek?.() ?? true) || !!ctx.browse?.changingEpisode?.()),
  }) : undefined;
  const problem = "privatePlayback" in ctx && ctx.privatePlayback ? undefined :
    mountPlaybackProblem(stage, { video, live: ctx.live, failed: () => !!host.querySelector(".player-error") }, {
      current: ownsVideo,
      beforeOpen: (terminal, from) => {
        // A terminal error would tear down the recorder along with these surfaces.
        // Cancel transient edits without committing a pending seek or a TV selection.
        if (terminal && !stillWatching.isPrompting()) {
          browser?.dismiss(false);
          timing.closeEar();
          endHold();
          cancelSeek();
          actions.dismissEditor();
          closeMenus();
          return ownsVideo();
        }
        if (stillWatching.isPrompting() || timing.earOpen() || browser?.panel() || info ||
            previewTime !== null || pinch || holdFrom || openMenu === "subs" || !actions.panel.hidden) return false;
        const parent = from && fromMenu(from);
        if (parent) return parent;
        closeMenus();
        return true;
      },
      restore: () => { actions.more.focus({ preventScroll: true }); show(); },
    });
  let postPlay: ReturnType<typeof showPostPlay>;
  const dismissSurface = (): boolean => {
    shortcuts?.cancel();
    if (seasonDialog) { seasonDialog.back(); return true; }
    if (postPlay?.dismiss()) return true;
    if (problem?.back()) return true;
    if (info) { info.back(); return true; }
    if (browser?.back()) return true;
    if (stillWatching.isPrompting()) {
      // Back offers Stop, but only an explicit choice can leave or resume playback.
      $("pl-still-stop")?.focus();
      return true;
    }
    if (pinch) { endHold(); return true; }
    if (cancelSeek()) return true;
    if ((openMenu || timing.earOpen()) && !canReturn()) {
      timing.closeEar();
      closeMenus(false);
      return true;
    }
    if (openMenu === "subs" && translation?.back()) return true;
    if (openMenu === "subs" && cuePreview) { closePreview(); return true; }
    if (openMenu === "subs" && reading?.back()) return true;
    if (openMenu === "subs" && captionVoice?.back()) return true;
    if (timing.escape()) return true;
    if (!openMenu) return dismissUpcoming("back") || cancelCountdown() || !!ctx.dismissAdvisory?.();
    if (actions.dismissEditor() || titleSkips?.back() || together?.back()) return true;
    const back = menuBack;
    closeMenus(false);
    back?.();
    return true;
  };

  // Escape: capture phase + immediate stop so this runs before (and suppresses) the global Escape handler in
  // main.ts whenever a surface is open. This listener is on document, as is main.ts's global player-close
  // listener; stopPropagation() alone does not prevent another listener on the same target from closing the
  // whole player too.
  const onDocKeydown = (e: KeyboardEvent) => {
    cancelFailureTimer();
    if (e.defaultPrevented) return;
    if (mini?.active()) {
      if (e.key === "Escape" && !editingKey(e) && !e.altKey && !e.ctrlKey && !e.metaKey &&
          !document.querySelector("dialog[open], [aria-modal=true]:not([hidden])")) {
        e.preventDefault();
        e.stopImmediatePropagation();
        if (!e.repeat) mini.expand();
      }
      return;
    }
    const field = e.target instanceof HTMLElement && e.target.matches("input[data-scene], input[data-together]") &&
      !e.isComposing && ["ArrowUp", "ArrowDown", "Escape"].includes(e.key) && settingsMenu.contains(e.target);
    if (editingKey(e) && !field) return;
    if (panelOpen() && playerPanelBack(e)) {
      e.preventDefault();
      e.stopImmediatePropagation();
      if (!e.repeat) dismissSurface();
      return;
    }
    if (!panelOpen() && !stillWatching.isPrompting() && upcoming?.key(e,
        document.documentElement.classList.contains("tv") && e.target instanceof HTMLElement &&
        (e.target === stage || e.target.matches(".pl-bar button")))) {
      e.preventDefault();
      e.stopImmediatePropagation();
      return;
    }
    // A TV remote starts on the picture. Reach the bar before Down opens the titles,
    // and consume a held Down so it cannot change volume or step through two surfaces.
    if (browser && e.key === "ArrowDown" && document.documentElement.classList.contains("tv") &&
        !e.altKey && !e.ctrlKey && !e.metaKey && !e.shiftKey && e.target instanceof HTMLElement &&
        !panelOpen() && !info && !stillWatching.isPrompting() && actions.panel.hidden &&
        previewTime === null && !pinch && !holdFrom &&
        (e.target === stage || (e.repeat || stage.classList.contains("pl-hidden")) &&
          stage.contains(e.target) && e.target.matches(".pl-bar button, #pl-browse"))) {
      e.preventDefault();
      e.stopImmediatePropagation();
      if (!e.repeat) {
        show();
        $("pl-play")?.focus({ preventScroll: true });
      }
      return;
    }
    if (postPlay?.key(e) || problem?.key(e) || (!stillWatching.isPrompting() && actions.key(e)) || info?.key(e) || (!info && browser?.key(e))) {
      e.preventDefault();
      e.stopImmediatePropagation();
      return;
    }
    if (problem?.panel() || info || browser?.panel()) return;
    // TV remotes without an Info key can reach Playback info via OK on the neutral picture.
    const tvOK = (e.key === "Enter" || e.key === "Select") && document.documentElement.classList.contains("tv") &&
      !e.shiftKey && !e.altKey && !e.ctrlKey && !e.metaKey;
    if (openMenu === "station" && station?.key(e)) {
      e.preventDefault();
      e.stopImmediatePropagation();
      return;
    }
    if (stations && !stations.hidden && !openMenu && !stillWatching.isPrompting() && !timing.earOpen() &&
        !e.shiftKey && !e.altKey && !e.ctrlKey && !e.metaKey && e.target instanceof HTMLElement &&
        document.documentElement.classList.contains("tv")) {
      const enter = e.key === "ArrowUp" && (e.target === stage || e.target.matches(".pl-bar button"));
      if (enter || (e.target === stations && (tvOK || e.key === "ArrowDown"))) {
        if (enter) { show(); stations.focus(); }
        else if (!tvOK) stage.focus({ preventScroll: true });
        else if (!e.repeat) stations.click();
        e.preventDefault();
        e.stopImmediatePropagation();
        return;
      }
    }
    if (tvOK && backups && e.target === backups) {
      if (!e.repeat && !backups.hidden) backups.click();
      e.preventDefault();
      e.stopImmediatePropagation();
      return;
    }
    if (!openMenu && !stillWatching.isPrompting() && !timing.earOpen() &&
        (infoKey(e) || (tvOK && e.target === stage))) {
      if (!e.repeat) showInfo();
      e.preventDefault();
      e.stopImmediatePropagation();
      return;
    }
    // TV Up reaches skip controls without stealing focus when the prompt appears.
    if ((introPromptSeconds || titleSkips) && !openMenu && !stillWatching.isPrompting() && !timing.earOpen() &&
        document.documentElement.classList.contains("tv") &&
        !e.shiftKey && !e.altKey && !e.ctrlKey && !e.metaKey && e.target instanceof HTMLElement &&
        (titleSkips || promptSeg?.kind === "intro" || activeSeg?.kind === "intro")) {
      const buttons = [skipBtn, skipCancel].filter((button): button is HTMLElement => !!button && !button.hidden);
      const index = buttons.indexOf(e.target);
      const enter = e.key === "ArrowUp" && (e.target === stage || e.target.matches(".pl-bar button")) && buttons.length;
      if (enter || (index >= 0 && (tvOK || /^Arrow(Up|Down|Left|Right)$/.test(e.key)))) {
        if (enter) buttons[0].focus();
        else if (tvOK) { if (!e.repeat) buttons[index].click(); }
        else if (e.key === "ArrowDown") stage.focus({ preventScroll: true });
        else buttons[index + (e.key === "ArrowRight" ? 1 : -1)]?.focus();
        e.preventDefault();
        e.stopImmediatePropagation();
        return;
      }
    }
    // On a focused toolbar button the media keys already yield. Keep Down for the episode drawer.
    if (!openMenu && !stillWatching.isPrompting() && !timing.earOpen() && e.target instanceof HTMLElement &&
        e.target.matches(".pl-bar button") && document.documentElement.classList.contains("tv") &&
        !e.shiftKey && !e.altKey && !e.ctrlKey && !e.metaKey && (tvOK || e.key === "ArrowLeft" || e.key === "ArrowRight")) {
      const hidden = stage.classList.contains("pl-hidden");
      show();
      const buttons = Array.from(stage.querySelectorAll<HTMLButtonElement>(".pl-bar button:not([disabled])"))
        .filter(button => !button.closest("[hidden]"));
      const index = buttons.findIndex(button => button === e.target);
      if (hidden || index < 0) actions.more.focus();
      else if (!tvOK) buttons[index + (e.key === "ArrowRight" ? 1 : -1)]?.focus();
      else if (!e.repeat) buttons[index].click();
      e.preventDefault();
      e.stopImmediatePropagation();
      return;
    }
    if (tvOK && openMenu && e.target instanceof HTMLElement && e.target.matches("button") &&
        (settingsMenu.contains(e.target) || subsMenu.contains(e.target))) {
      if (!e.repeat && !e.target.closest("[hidden]") && !e.target.hasAttribute("disabled")) e.target.click();
      e.preventDefault();
      e.stopImmediatePropagation();
      return;
    }
    // A key sent to a hidden button may reveal the bar, but must not also navigate.
    if ((e.key === "Enter" || e.key === " " || e.key === "Select") && stage.classList.contains("pl-hidden") &&
        (channelButtons.some(({ button }) => button === e.target) || (stations && e.target === stations) || (backups && e.target === backups))) {
      e.preventDefault();
      e.stopImmediatePropagation();
      show();
      return;
    }
    // Any key the remote layer has not already handled shows the bar and restarts the wait before it hides.
    show();
    if (openMenu === "subs" && e.repeat && (e.key === "Enter" || e.key === " ") &&
        e.target instanceof HTMLElement && subsMenu.contains(e.target) && e.target.dataset.action === "player-reading") {
      e.preventDefault();
      e.stopImmediatePropagation();
      return;
    }
    // Removal restores focus to Save. A held remote button must not activate that new target.
    if (openMenu === "settings" && e.repeat && (e.key === "Enter" || e.key === " ") &&
        e.target instanceof HTMLElement && settingsMenu.contains(e.target) &&
        (e.target.id === "pl-offline" || e.target.dataset.action?.startsWith("player-moment-") || e.target.dataset.action === "player-live-alternative" ||
          e.target.dataset.action === "player-recording" || e.target.hasAttribute("data-replay") || e.target.hasAttribute("data-scene") ||
          e.target.hasAttribute("data-together") ||
          e.target.hasAttribute("data-title-skip"))) {
      e.preventDefault();
      e.stopImmediatePropagation();
      return;
    }
    if (e.key !== "Escape") {
      if (navigateSurface(e)) {
        e.preventDefault();
        e.stopImmediatePropagation();
      }
      return;
    }
    if (e.repeat || dismissSurface()) {
      e.preventDefault();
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
    if (action === "player-info") {
      if (openMenu === "settings" && settingsMenu.contains(btn)) showInfo(btn);
    } else if (action === "player-recording") {
      if (disposed || document.hidden || openMenu !== "settings" || settingsMenu.hidden || !settingsMenu.contains(btn) ||
          !actions.panel.hidden || stillWatching.isPrompting()) return;
      void recorder?.act(value);
    } else if (action === "player-live-alternative") {
      if (disposed || document.hidden || openMenu !== "settings" || !settingsMenu.contains(btn) ||
          settingsMenu.hidden || !actions.panel.hidden || stillWatching.isPrompting()) return;
      const target = linked().find(row => row.key === value);
      if (!target?.open()) {
        buildSettingsMenu();
        renderChannels();
        actions.more.focus();
        flash("That channel is no longer available.");
      }
    } else if (action === "player-live-edge" || action === "player-live-restart") {
      if (disposed || openMenu !== "settings" || !settingsMenu.contains(btn) || document.hidden) return;
      const now = Date.now();
      const programme = ctx.liveProgramme?.(now);
      const position = livePosition(now, programme);
      const back = action === "player-live-edge";
      const target = back && restarted ? position?.live :
        !back && programme && programme === offered ? position?.restart : undefined;
      if (target === undefined) {
        buildSettingsMenu();
        flash("This live window has changed.");
        return;
      }
      try {
        video.currentTime = target;
        restarted = !back;
        closeMenus();
        $("pl-settings-btn")?.focus();
      } catch {
        flash("This source cannot seek there.");
      }
    } else if (action === "player-moment-add" || action === "player-moment-seek" || action === "player-moment-remove") {
      if (disposed || !shownMoments || openMenu !== "settings" || !settingsMenu.contains(btn) || document.hidden) return;
      const kind = action === "player-moment-add" ? "add" : action === "player-moment-remove" ? "remove" : "seek";
      const success = shownMoments.act(kind, Number(value));
      if (success && kind === "seek") {
        ctx.onViewerSeek?.(Number(value) / 1000);
        replay?.stopManual();
        closeMenus();
        $("pl-settings-btn")?.focus();
        return;
      }
      momentNotice = success ? (kind === "add" ? "Moment saved." : "Moment removed.") :
        (kind === "add" ? "Could not save this moment." : "Moment unavailable.");
      buildSettingsMenu();
      (settingsMenu.querySelector<HTMLElement>('[data-action="player-moment-add"]') ?? $("pl-settings-btn"))?.focus();
    } else if (action === "player-picture") {
      if (openMenu === "settings" && settingsMenu.contains(btn)) tuning?.choose(value);
    } else if (action === "player-animation") {
      if (disposed || !scaling || openMenu !== "settings" || !settingsMenu.contains(btn) || document.hidden) return;
      if (scaling.active() || allowScaling(ctx.sourcePresentation?.())) {
        resetZoom();
        tuning?.reset();
        scaling.toggle();
      }
      buildSettingsMenu();
    } else if (action === "player-quality" && hls) {
      scaling?.stop();
      hls.currentLevel = Number(value);
      buildSettingsMenu();
    } else if (action === "player-night") {
      if (openMenu === "settings" && settingsMenu.contains(btn) && canReturn() && volumeControl.available()) sound.choose(value);
    } else if (action === "player-caption-voice") {
      if (openMenu === "subs" && !subsMenu.hidden && subsMenu.contains(btn) && canReturn()) captionVoice?.click(value);
    } else if (action === "player-audio") {
      if (disposed || document.hidden || openMenu !== "settings" || !settingsMenu.contains(btn) || !ownsVideo()) return;
      audioChoices[Number(value)]?.();
      buildSettingsMenu();
    } else if (action === "player-speed") {
      if (openMenu === "settings" && settingsMenu.contains(btn) && !btn.hasAttribute("disabled")) chooseSpeed(value);
    } else if (action === "player-translate") {
      if (openMenu === "subs" && !subsMenu.hidden && subsMenu.contains(btn) && !cuePreview) translation?.click(value);
    } else if (action === "player-cue-preview") {
      if (openMenu === "subs" && !subsMenu.hidden && subsMenu.contains(btn) && !cuePreview) openPreview();
    } else if (action === "player-reading") {
      if (openMenu === "subs" && subsMenu.contains(btn) && !btn.hasAttribute("disabled")) reading?.click(value);
    } else if (action === "player-legacy-rtl") {
      if (disposed || openMenu !== "subs" || !subsMenu.contains(btn)) return;
      const active = timingSnapshot()?.active;
      if (!repairTarget || active?.track !== repairTarget.track || !repairTarget.current()) {
        buildSubsMenu();
        return;
      }
      if (repair) {
        if (repair.restore(true)) repair = null;
        else showTimingNotice("Could not restore this subtitle. Try again.");
      } else {
        repair = repairLegacyCaptions(repairTarget, active.cues);
        if (!repair) showTimingNotice("This subtitle could not be repaired.");
      }
      buildSubsMenu();
    } else if (action === "player-series-remember" || action === "player-series-forget") {
      if (disposed || openMenu !== "subs" || !subsMenu.contains(btn) || !(ctx.canSeek?.() ?? true)) return;
      const remember = action === "player-series-remember";
      const saved = (remember ? seriesButtons?.remember : seriesButtons?.forget)?.();
      showTimingNotice(saved ? (remember ? "Series choice saved." : "Series choice removed.") : "Could not update this series choice.");
      buildSubsMenu();
    } else if (action === "player-subtitle-stream") {
      if (disposed || openMenu !== "subs" || !subsMenu.contains(btn) || !(ctx.canSeek?.() ?? true)) return;
      const file = offeredFiles.find(row => row.slot === Number(value));
      if (!file || file.loading) return;
      void file.choose();
    } else if (action === "player-subtitle" || action === "player-subtitle-remove") {
      if (disposed || openMenu !== "subs" || !subsMenu.contains(btn) || !(ctx.canSeek?.() ?? true)) return;
      const track = subtitleChoices[Number(value)];
      const current = ctx.subtitleMenu?.();
      if (value === "-1" && action === "player-subtitle") ctx.onSelectSubtitle(null);
      else if (!track || !Array.from(video.textTracks).includes(track) || (current && !current.tracks.includes(track))) {
        buildSubsMenu();
        return;
      } else if (action === "player-subtitle-remove") {
        if (current?.matches?.get(track)?.local && ctx.onRemoveSubtitle?.(track)) {
          showTimingNotice("Removed from this playback. Your file is unchanged.");
        }
        buildSubsMenu();
        return;
      } else ctx.onSelectSubtitle(track);
      checkZoomOutput();
      closeMenus();
    } else if (action === "player-season-files") {
      const scope = ctx.browse?.seasonFiles;
      if (!scope || !ctx.onSeasonFilesChanged || !subsMenu.contains(btn) || seasonDialog) return;
      seasonDialog = openSeasonFiles(stage, scope, {
        current: () => !disposed && openMenu === "subs" && ownsVideo(),
        changed: ctx.onSeasonFilesChanged,
        closed(restore) {
          seasonDialog = undefined;
          if (restore && !disposed && openMenu === "subs") {
            buildSubsMenu();
            subsMenu.querySelector<HTMLElement>('[data-action="player-season-files"]')?.focus();
          }
        },
      });
    } else if (action === "player-subtitle-file") {
      closeMenus();
      subtitleFileInput?.click();
    } else if (action === "player-aspect") {
      if (disposed || document.hidden || openMenu !== "settings" || !settingsMenu.contains(btn) || !ownsVideo()) return;
      resetZoom();
      scaling?.stop();
      const fit = value === "cover" || value === "fill" ? value : "contain";
      video.style.objectFit = fit;
      try {
        if (ctx.livePanel) {
          if (!currentStation()?.save({ fit })) flash("Aspect ratio changed for this playback only.");
        } else if (!ctx.privatePlayback) localStorage.setItem(ASPECT_KEY, fit);
      } catch {
        /* best-effort */
      }
      buildSettingsMenu();
    } else if (action === "player-sleep") {
      sleepMins = Number(value);
      window.clearTimeout(sleepTimer);
      if (sleepMins > 0) sleepTimer = window.setTimeout(() => video.pause(), sleepMins * 60_000);
      buildSettingsMenu();
    } else if (action === "player-subsize" || action === "player-subbg" || action === "caption-style") {
      if (ctx.privatePlayback || skipDisposed || openMenu !== "subs" || subsMenu.hidden || document.hidden ||
          sourceRetired || !ownsVideo() || !subsMenu.contains(btn) || btn.hasAttribute("disabled") || !captions.current()) return;
      if (action === "player-subsize") captions.individual({ subtitleScale: Number(value) });
      else if (action === "player-subbg") captions.individual({ subtitleEdge: value === "box" ? "box" : "outline" });
      else captions.edit(value);
      renderer.refresh();
      reading?.style();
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
    const files = e.dataTransfer?.files;
    if (files && files.length > 1 && ctx.onSeasonFilesChanged) {
      if (!ownsVideo() || document.hidden || stillWatching.isPrompting() || browser?.panel() || problem?.panel()) return;
      if (openMenu !== "subs") $("pl-subs-btn")?.click();
      if (!seasonDialog && openMenu === "subs" && ctx.browse?.seasonFiles?.current()) {
        // Reading and timing replace the list. Restore its launcher so Back
        // from the import review returns to the actual subtitle selection.
        if (reading?.panel() || timing.view() !== "main") {
          reading?.close();
          timing.menuClosed();
          buildSubsMenu();
        }
        subsMenu.querySelector<HTMLElement>('[data-action="player-season-files"]')?.click();
      }
      void seasonDialog?.picked(files);
      return;
    }
    if (files?.[0] && !seasonDialog) ctx.onSubtitleFile?.(files[0]);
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

  const saveOffline = $<HTMLButtonElement>("pl-offline");
  const stopOffline = saveOffline && ctx.offlineSource ? mountOfflineSave(saveOffline, video, ctx.offlineSource,
    message => { seekStatus.textContent = message; flash(message); }) : undefined;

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

  // ---- stage tap / double-tap gestures ----
  // Desktop (fine pointer): click on the bare backdrop toggles play, double-click toggles fullscreen -
  // the familiar web-player behavior. Touch (coarse pointer): a single tap toggles the chrome, and a
  // double-tap on the left / right half seeks back / forward by the skip step (yt/twitch mobile idiom).
  const isTouch = typeof matchMedia === "function" && matchMedia("(pointer: coarse)").matches;
  let lastTap = 0;
  let tapTimer = 0;
  const seekBy = (delta: number) => {
    if (!canGesture() || !Number.isFinite(delta) || ctx.onReconnectSkip?.(delta) || !onDemand()) return;
    manualSeek(Math.min(video.duration, Math.max(0, video.currentTime + delta)));
    flash(delta < 0 ? `« ${Math.abs(delta)}s` : `${delta}s »`);
  };
  stage.addEventListener("click", (e) => {
    if (!picture(e.target)) return; // only the bare backdrop, not a control
    if (suppressClick) {
      // The click that ends a press and hold or dismisses Stay here is not a tap.
      suppressClick = false;
      return;
    }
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
      else hideNow();
    }, 300);
  });
  stage.addEventListener("dblclick", (e) => {
    if (!picture(e.target) || isTouch) return; // touch double-taps are handled on click above
    $("pl-fs")!.click();
  });

  // ---- auto-hide ----
  const show = () => {
    if (mini?.active()) return;
    if (stage.classList.contains("pl-hidden")) {
      stage.classList.remove("pl-hidden");
      renderer.controlsChanged();
    }
    window.clearTimeout(hideTimer);
    if (!video.paused && !openMenu && !browser?.panel() && previewTime === null) hideTimer = window.setTimeout(hideNow, hideAfter);
  };
  stage.addEventListener("pointermove", show);
  stage.addEventListener("pointerdown", show);
  stage.addEventListener("focusin", show);
  const hideNow = (): boolean => {
    if (info || browser?.panel() || openMenu === "station") return false;
    if (stage.classList.contains("pl-hidden")) return false;
    if (channelButtons.some(({ button }) => button === document.activeElement) ||
        (stations && stations === document.activeElement) || (backups && backups === document.activeElement)) stage.focus({ preventScroll: true });
    clearChannelPreview();
    window.clearTimeout(hideTimer);
    stage.classList.add("pl-hidden");
    renderer.controlsChanged();
    return true;
  };
  hideActiveControls = hideNow;

  // ---- normal playback speed ----
  const speed = ctx.speedMemory ? ctx.speedMemory.choice ??= speedChoice() : speedChoice();
  const speedCurrent = () => !disposed && (ctx.canSeek?.() ?? true) && speed.current();
  // HLS live playlists can have a finite sliding window. Wait for on-demand evidence.
  const onDemand = () => !ctx.live && Number.isFinite(video.duration) && video.duration > 0 && (!hls || hls.latestLevelDetails?.live === false);
  const rateText = () => {
    const rate = video.playbackRate;
    return Number.isFinite(rate) ? rate + "×" : "Unknown";
  };
  const actionViewer = viewerLocal("player-actions");
  const actions = mountActionBar(stage, settingsMenu, {
    native: false,
    canEdit: () => !ctx.privatePlayback && !!actionViewer?.current(),
    current: () => ownsVideo() && !document.hidden && !stillWatching.isPrompting() && !browser?.panel() && !info && !timing.earOpen(),
    close: closeMenus,
    eligible: key => {
      if (key === "speed") return speedCurrent() && onDemand();
      if (key === "audio") return !!ctx.audioMenu?.().tracks.length;
      if (key === "quality") return (hls?.levels?.length ?? 0) > 1;
      return true;
    },
    shortcut: key => {
      if (key === "info") showInfo(stage.querySelector<HTMLElement>('[data-quick="info"]')!);
      else openSettings(key);
    },
  });
  const unavailable = "That speed is unavailable.";
  let speedNote = "";
  let speedReady = false;
  let holdUnrestored = false;
  const reportSpeed = (note = "") => {
    speedNote = note;
    const message = (note ? note + " " : "") + "Playback speed " + rateText();
    rateStatus.textContent = message;
    if (openMenu === "settings") buildSettingsMenu();
    else flash(message);
  };
  const syncSpeed = (starting = false) => {
    if (disposed) return;
    actions.refresh();
    const ready = onDemand() && speedCurrent();
    touchSeek.hidden = !ready;
    if (ready === speedReady && !(starting && ready && heldRate === null)) return;
    speedReady = ready;
    endHold();
    const desired = ready ? speed.normal : 1;
    if (desired !== null && !setRate(video, desired)) reportSpeed(unavailable);
    else if (openMenu === "settings") buildSettingsMenu();
  };
  const chooseSpeed = (value: string) => {
    syncSpeed();
    if (!speedCurrent()) return;
    endHold();
    const rate = video.playbackRate;
    const failed = "Could not save this speed on this device.";
    if (value === "remember") {
      if (ctx.privatePlayback) return;
      const forget = speed.remembered();
      if (!forget && (!onDemand() || !normalSpeed(rate) || holdUnrestored)) return;
      const saved = speed.save(forget ? null : rate);
      if (saved) speed.normal = rate;
      reportSpeed(!saved ? failed : forget ? "Speed will not be remembered." : "Speed saved on this device.");
      return;
    }
    const reset = value === "reset";
    if (!onDemand() && !reset) return;
    const target = reset ? 1 : value === "faster" ? (Math.floor(rate * 20) + 1) / 20 :
      value === "slower" ? (Math.ceil(rate * 20) - 1) / 20 : SPEEDS.find(n => String(n) === value);
    if (target === undefined || !normalSpeed(target)) return;
    if (onDemand() && !setRate(video, target)) { reportSpeed(unavailable); return; }
    if (!speedCurrent()) return;
    holdUnrestored = false;
    speed.normal = target;
    const saved = ctx.privatePlayback || !speed.remembered() || speed.save(reset ? null : target);
    reportSpeed(!saved ? failed : reset ? "Speed reset." : "");
  };
  const stepSpeed = (direction: 1 | -1): boolean => {
    if (!onDemand() || !speedCurrent()) return false;
    endHold();
    const steps = direction > 0 ? SPEEDS : [...SPEEDS].reverse();
    chooseSpeed(String(steps.find(n => (n - video.playbackRate) * direction > 0) ?? steps[0]));
    return true;
  };

  // Lock a touch to one action. The opt-in right-side volume surface takes priority.
  // A horizontal drag previews one skip step per tenth of the picture's width.
  const ratePill = $("pl-rate")!;
  const rateStatus = $("pl-rate-status")!;
  let holdTimer = 0;
  let holdFrom: {
    id: number; x: number; y: number; volume: number | null; dragging: boolean; height: number;
    contact?: { target: HTMLElement; src: string };
    swipe?: { start: number; secondsPerPixel: number; src: string; duration: number };
  } | null = null;
  let heldRate: number | null = null;
  let heldKey: PlayerKey | null = null;
  let suppressClick = false;
  const canGesture = () => previewTime === null && scrubPointer === null && canSeek() && speed.current() && !video.ended;
  const speedAvailable = () => onDemand() && !video.paused && !video.seeking && (video.readyState ?? 4) >= 2;
  // Scaling the video element would also scale any browser-rendered captions. Keep those
  // at their original size, including when the browser starts showing a track after a pinch.
  type Contact = { id: number; x: number; y: number; target: HTMLElement };
  let pinch: { fingers: Contact[]; span: number; src: string; scale: number } | null = null;
  let zoom = 1;
  const applyZoom = (scale: number) => { video.style.scale = scale === 1 ? "" : String(scale); };
  const captionPlaneClear = () => {
    try {
      return !Array.from(video.textTracks).some(track =>
        track.mode === "showing" && ["captions", "subtitles", "forced"].includes(track.kind));
    } catch { return false; }
  };
  const zoomable = (src: string) => {
    if (!src || src !== video.src || !canGesture() || !onDemand() || video.seeking ||
        (video.readyState ?? 0) < 2 || document.pictureInPictureElement === video || scaling?.active()) return false;
    return zoomOutput.local() && captionPlaneClear();
  };
  const finishZoom = (commit: boolean) => {
    const gesture = pinch;
    if (!gesture) return;
    pinch = null;
    if (commit && zoomable(gesture.src)) zoom = gesture.scale;
    applyZoom(zoom);
    ratePill.hidden = true;
    for (const { target, id } of gesture.fingers) {
      if (target.hasPointerCapture?.(id)) target.releasePointerCapture(id);
    }
  };
  const resetZoom = () => {
    finishZoom(false);
    if (zoom !== 1) { zoom = 1; applyZoom(zoom); }
  };
  function refreshSound() {
    if (!mounted()) return;
    volumeControl.refresh(soundLimit(sound.state()));
    renderVolume(false);
    if (openMenu === "settings") {
      const focused = focusedItem(settingsMenu)?.action === "player-night";
      buildSettingsMenu();
      if (focused && !settingsMenu.contains(document.activeElement)) {
        (settingsMenu.querySelector<HTMLElement>('button:not([disabled])') ?? $("pl-settings-btn"))?.focus();
      }
    }
  }
  const routeSound = () => sound.current() ? sound.refresh() : refreshSound();
  const zoomOutput = observeOutput(video, () => { trackChanged(); postPlay?.dismiss(); resetZoom(); tuning?.reset(); replay?.refresh(); together?.refresh(); refreshStationOutput(); routeSound(); mini?.refresh(); systemNext?.refresh(); });
  onMedia("webkitcurrentplaybacktargetiswirelesschanged", routeSound);
  onMedia("loadedmetadata", sound.refresh);
  onMedia("play", sound.refresh);
  let replayRetired = false;
  const replay = ctx.replay && !ctx.live ? mountVideoReplay(video, settingsMenu, ctx.replay,
    () => !replayRetired && mounted() && speedCurrent() && onDemand() && zoomOutput.local() && !stillWatching.isPrompting(),
    () => previewTime !== null || scrubPointer !== null || !!pinch,
    () => ctx.autoAdvance?.status() === "ready" && (
      (video.duration > NEAR_CREDITS_REMAINING_SECONDS && nearCredits(video.currentTime, video.duration)) ||
      skipSegments.some(s => s.kind === "credits" && video.currentTime >= s.start && video.currentTime < s.end)),
    () => { closeMenus(); actions.more.focus(); }, flash) : undefined;
  if (ctx.watchTogether && ctx.replay && actionViewer && !ctx.live && !ctx.privatePlayback && !ctx.protectedPlayback) {
    const seekable = (ms: number) => {
      try {
        const ranges = video.seekable;
        if (!ranges.length || ranges.start(0) > 0.25) return false;
        for (let i = 0; i < ranges.length; i++) {
          if (ranges.start(i) <= ms / 1000 && ranges.end(i) >= ms / 1000) return true;
        }
      } catch { /* A range can disappear during a source change. */ }
      return false;
    };
    let finishMatch: (() => void) | undefined;
    onMedia("seeked", () => finishMatch?.());
    together = mountWatchTogether(settingsMenu, {
      current: () => !replayRetired && !protectedCues && !sourceRetired && ownsVideo() && actionViewer.current() &&
        openMenu === "settings" && actions.panel.hidden && !stillWatching.isPrompting() && !mini?.active() &&
        !info && !problem?.panel() && !browser?.panel() && zoomOutput.local() && !document.pictureInPictureElement &&
        onDemand() && !!ctx.replay?.current() && !video.mediaKeys && !video.srcObject && !video.error && !video.ended &&
        video.videoWidth > 0 && Number.isFinite(video.currentTime) && video.currentTime >= 0 && video.currentTime < video.duration &&
        seekable(Math.round(video.currentTime * 1000)),
      read: () => video.seeking || video.readyState < 2 || video.playbackRate !== 1 || replay?.busy() ||
        previewTime !== null || scrubPointer !== null || pinch ? null : {
          positionMs: Math.round(video.currentTime * 1000), durationMs: Math.round(video.duration * 1000), paused: video.paused,
        },
      seekable,
      seek(target) {
        if (!video.paused || video.seeking || !seekable(target)) return false;
        video.currentTime = target / 1000;
        ctx.onViewerSeek?.(target / 1000);
        if (!video.seeking) return true;
        // A browser can accept the write before the final frame is known.
        return new Promise<boolean>(resolve => {
          const done = () => {
            if (finishMatch !== done) return;
            finishMatch = undefined;
            window.clearTimeout(deadline);
            resolve(!video.seeking);
          };
          const deadline = window.setTimeout(done, 2500);
          finishMatch = done;
        });
      },
      cancelSeekCheck() { finishMatch?.(); },
      async pause(hold) {
        if (hold) video.pause();
        else await video.play();
      },
      finish() { closeMenus(); actions.more.focus(); },
    });
    for (const event of ["play", "seeking", "ratechange", "waiting", "durationchange"]) onMedia(event, together.mediaChanged);
    for (const event of ["progress", "loadeddata", "seeked", "durationchange", "ended", "error", "encrypted",
      "enterpictureinpicture", "leavepictureinpicture"]) onMedia(event, together.refresh);
    for (const event of ["emptied", "loadstart"]) onMedia(event, together.close);
  }
  const refreshReplay = (event: Event) => replay?.refresh(event.type);
  const replayTrackEvents = ["change", "addtrack", "removetrack"];
  if (replay) {
    document.addEventListener("visibilitychange", refreshReplay);
    for (const event of ["timeupdate", "progress", "seeking", "seeked", "play", "pause", "volumechange", "durationchange",
      "loadeddata", "ended", "emptied", "loadstart", "error"]) onMedia(event, refreshReplay);
    for (const event of replayTrackEvents) video.textTracks?.addEventListener?.(event, refreshReplay);
  }
  const titleSkips = ctx.titleSkip && ctx.replay && !ctx.privatePlayback && !ctx.live ?
    mountTitleSkips(settingsMenu, ctx.titleSkip, () => ownsVideo() && onDemand() && !!ctx.replay?.current(), {
      segments: () => skipSegments, active: () => activeSeg, skip: manualSkip,
      changed: () => { sampledCue = null; renderSkip(); },
    }) : undefined;
  if (titleSkips) {
    const afterAdmission = () => {
      if (titlePolicy !== null || disposed) return;
      sampledCue = null;
      renderSkip();
    };
    onMedia("playing", () => queueMicrotask(afterAdmission));
    onMedia("seeked", afterAdmission);
  }
  const scenes = ctx.scene && ctx.replay && !ctx.privatePlayback && !ctx.live ?
    mountSceneCare(video, settingsMenu, ctx.scene.identity, {
      beforeSkip: replay?.stopManual,
      changed: () => frames?.clear(),
      current: () => !replayRetired && mounted() && onDemand() && !!ctx.replay?.current(),
      automatic: () => previewTime === null && scrubPointer === null && !pinch && !holdFrom && !openMenu &&
        !browser?.panel() && !info && !problem?.panel() && !stillWatching.isPrompting() && !timing.earOpen(),
      maySkip: (start, end) => !replay?.busy() && !activeSeg && !promptSeg && !watchingCredits() &&
        !(ctx.hasNextEpisode && video.duration > NEAR_CREDITS_REMAINING_SECONDS && nearCredits(end, video.duration)) &&
        !!ctx.scene?.maySkip(start, end),
    }) : undefined;
  const checkZoomOutput = () => {
    if ((pinch || zoom !== 1) && (!zoomOutput.local() || !captionPlaneClear())) resetZoom();
  };
  const zoomTrackEvents = ["addtrack", "change"];
  for (const event of zoomTrackEvents) video.textTracks?.addEventListener?.(event, checkZoomOutput);
  const endHold = () => {
    finishZoom(false);
    window.clearTimeout(holdTimer);
    const press = holdFrom;
    if (press && (press.dragging || heldRate !== null)) suppressClick = true;
    holdFrom = null;
    if (press?.swipe && press.dragging) {
      if (touchSeek.hasPointerCapture?.(press.id)) touchSeek.releasePointerCapture(press.id);
      preview(null);
    }
    heldKey = null;
    ratePill.hidden = true;
    if (heldRate === null) return;
    const restored = setRate(video, heldRate);
    // If the original rate has become unavailable, try normal. Never offer to save a stuck hold.
    holdUnrestored = !restored && !setRate(video, 1);
    heldRate = null;
    rateStatus.textContent = "";
    if (!restored && !disposed) reportSpeed(unavailable);
  };
  const startHold = () => {
    const before = video.playbackRate || 1;
    if (!setRate(video, getSettings().holdSpeed)) {
      if (holdFrom) suppressClick = true;
      endHold();
      reportSpeed(unavailable);
      return;
    }
    heldRate = before;
    const pill = holdPill(video.playbackRate);
    ratePill.textContent = pill.text;
    ratePill.hidden = false;
    rateStatus.textContent = pill.accessibility;
  };
  // The letter H may live on a different physical key. Its label may change before release.
  const holdKey = (e: KeyboardEvent) => {
    if (heldRate !== null || holdFrom || pinch || !canGesture() || !speedAvailable()) return false;
    heldKey = playerKey(e);
    startHold();
    return true;
  };
  const releaseKey = (e: KeyboardEvent) => {
    if (holdFrom || heldRate === null) return;
    if (heldKey && sameKey(heldKey, e)) endHold();
  };
  const onHoldDown = (e: PointerEvent) => {
    const first = holdFrom;
    const pair = first && first.contact && !first.dragging && heldRate === null && e.isPrimary === false &&
      e.pointerType === "touch" && e.pointerId !== first.id && picture(e.target) && zoomable(first.contact.src);
    if (first || pinch || heldRate !== null) endHold();
    if (pair && first?.contact) {
      suppressClick = true;
      window.clearTimeout(tapTimer);
      lastTap = 0;
      const span = Math.hypot(first.x - e.clientX, first.y - e.clientY);
      if (!Number.isFinite(span) || span < 12) return;
      pinch = { span, src:first.contact.src, scale:zoom, fingers:[
        { id:first.id, x:first.x, y:first.y, target:first.contact.target },
        { id:e.pointerId, x:e.clientX, y:e.clientY, target:e.target as HTMLElement },
      ] };
      try {
        for (const {target, id} of pinch.fingers) {
          target.setPointerCapture(id);
          if (target.hasPointerCapture?.(id) === false) return endHold();
        }
      } catch { endHold(); }
      return;
    }
    if (e.isPrimary === false) return;
    // Hiding Stay here on press can retarget the release click to the bare picture.
    suppressClick = (e.target === stayBtn && stayBtn?.hidden === true) ||
      (e.target instanceof HTMLElement && e.target.id === "up-next-stay" && !upcoming?.visible());
    if (!picture(e.target) || e.button !== 0 || !canGesture()) return;
    const volume = e.pointerType === "touch" && e.target === touchVolume;
    const width = e.pointerType === "touch" && e.target === touchSeek && onDemand()
      ? stage.getBoundingClientRect().width : 0;
    const swipe = width > 0 && Number.isFinite(video.currentTime) && Number.isFinite(ctx.skipStep) && ctx.skipStep > 0
      ? { start: video.currentTime, secondsPerPixel: ctx.skipStep * 10 / width, src: video.src, duration: video.duration } : undefined;
    const speedAllowed = speedAvailable();
    if (!speedAllowed && !swipe && !volume) return;
    const target = volume ? touchVolume : swipe ? touchSeek : stage;
    holdFrom = {
      id: e.pointerId, x: e.clientX, y: e.clientY, dragging: false,
      contact: e.pointerType === "touch" ? { target: e.target as HTMLElement, src: video.src } : undefined,
      volume: volume ? video.volume : null, height: volume ? stage.getBoundingClientRect().height : 0, swipe,
    };
    if (!speedAllowed) return;
    holdTimer = window.setTimeout(() => {
      if (!holdFrom || holdFrom.id !== e.pointerId || holdFrom.dragging) return;
      if (!canGesture() || !speedAvailable()) return endHold();
      try {
        target.setPointerCapture(e.pointerId);
        if (target.hasPointerCapture?.(e.pointerId) === false) return endHold();
      } catch { return endHold(); }
      startHold();
    }, HOLD_DELAY_MS);
  };
  const onHoldMove = (e: PointerEvent) => {
    if (pinch) {
      const finger = pinch.fingers.find(point => point.id === e.pointerId);
      if (!finger) return;
      if (!zoomable(pinch.src) || finger.target.hasPointerCapture?.(finger.id) === false) return endHold();
      finger.x = e.clientX;
      finger.y = e.clientY;
      const [a, b] = pinch.fingers;
      const span = Math.hypot(a.x - b.x, a.y - b.y);
      if (!Number.isFinite(span)) return endHold();
      pinch.scale = Math.min(3, Math.max(1, zoom * span / pinch.span));
      applyZoom(pinch.scale);
      ratePill.textContent = Math.round(pinch.scale * 100) + "%";
      ratePill.hidden = false;
      return;
    }
    const press = holdFrom;
    if (!press || press.id !== e.pointerId || heldRate !== null) return;
    const dy = press.y - e.clientY;
    const dx = e.clientX - press.x;
    if (!press.dragging) {
      if (Math.hypot(dx, dy) <= HOLD_SLOP_PX) return;
      window.clearTimeout(holdTimer);
      if (press.swipe ? Math.abs(dx) <= Math.abs(dy) :
          press.volume === null || press.height <= 0 || Math.abs(dy) <= Math.abs(dx)) return endHold();
      const target = press.swipe ? touchSeek : touchVolume;
      try {
        target.setPointerCapture(e.pointerId);
        if (target.hasPointerCapture?.(e.pointerId) === false) return endHold();
      } catch { return endHold(); }
      press.dragging = true;
      lastTap = 0;
      window.clearTimeout(tapTimer);
    }
    if (press.swipe) {
      const { start, secondsPerPixel, src, duration } = press.swipe;
      const time = start + dx * secondsPerPixel;
      if (!canSeek() || !speed.current() || !onDemand() || src !== video.src || duration !== video.duration ||
          video.seeking || video.ended || !Number.isFinite(time)) return endHold();
      preview(Math.max(0, Math.min(duration, time)));
      return;
    }
    if (press.volume === null) return;
    if (!canGesture() || touchVolume.hidden) return endHold();
    const value = Math.round(Math.max(0, Math.min(1, press.volume + dy / press.height)) * 100) / 100;
    // Some mobile browsers ignore or reject volume writes. Do not unmute if the adjustment failed.
    const previous = video.volume;
    if (!setPlayerVolume(video, value)) {
      press.volume = null;
      ratePill.textContent = "Use your device volume buttons";
    } else {
      if (value === 0) video.muted = true;
      else if (value > previous) video.muted = false;
      ratePill.textContent = (video.muted ? "Muted · " : "Volume ") + Math.round(video.volume * 100) + "%";
    }
    ratePill.hidden = false;
  };
  const releasePointer = (e: PointerEvent) => {
    if (pinch?.fingers.some(point => point.id === e.pointerId)) {
      finishZoom(e.type === "pointerup");
      return;
    }
    const press = holdFrom;
    if (!press || e.pointerId !== press.id) return;
    const commit = press.swipe && press.dragging && e.type === "pointerup" && canSeek() && speed.current() &&
      onDemand() && press.swipe.src === video.src && press.swipe.duration === video.duration &&
      !video.seeking && !video.ended && touchSeek.hasPointerCapture?.(press.id) !== false ? previewTime : null;
    endHold();
    if (commit !== null) manualSeek(commit);
  };
  const focusChanged = (e: FocusEvent) => { if (e.target !== stage) endHold(); };
  stage.addEventListener("pointerdown", onHoldDown);
  stage.addEventListener("pointermove", onHoldMove);
  stage.addEventListener("pointerleave", (e) => {
    if (heldRate === null && !holdFrom?.dragging) releasePointer(e);
  });
  stage.addEventListener("pointerup", releasePointer);
  stage.addEventListener("pointercancel", releasePointer);
  stage.addEventListener("lostpointercapture", releasePointer);
  const stopEvents = ["ended", "emptied", "error", "loadstart", "seeking", "waiting"];
  const zoomResets = ["emptied", "error", "loadstart", "enterpictureinpicture"];
  for (const event of zoomResets) onMedia(event, resetZoom);
  for (const event of stopEvents) onMedia(event, endHold);
  document.addEventListener("keyup", releaseKey, true);
  document.addEventListener("focusin", focusChanged);
  document.addEventListener("visibilitychange", endHold);
  window.addEventListener?.("blur", endHold);
  window.addEventListener?.("pagehide", endHold);

  // ---- wheel ----
  // Over the picture or the bar, the wheel seeks by the skip step (up is forward), and Shift and the wheel change
  // the volume (some wheels turn sideways with Shift held). Small trackpad movements add up to a step; a step
  // takes at most one per event so a fast fling does not race away. Ctrl or Cmd and the wheel stay the browser's
  // zoom, and an open menu or the ear bar scrolls itself.
  let seekWheel = 0;
  let volumeWheel = 0;
  const wheelStep = (total: number, delta: number): { total: number; step: number } => {
    const next = Math.sign(total) === Math.sign(delta) ? total + delta : delta;
    return Math.abs(next) >= WHEEL_STEP_PX ? { total: 0, step: next < 0 ? 1 : -1 } : { total: next, step: 0 };
  };
  const onWheel = (e: WheelEvent) => {
    if (postPlay || problem?.panel() || info || browser?.panel() || e.ctrlKey || e.metaKey) return;
    const target = e.target as Node | null;
    if (target && (settingsMenu.contains(target) || actions.panel.contains(target) || subsMenu.contains(target) || earBar.contains(target))) return;
    const scale = e.deltaMode === 1 ? 40 : e.deltaMode === 2 ? 800 : 1;
    if (e.shiftKey) {
      const delta = (e.deltaY !== 0 ? e.deltaY : e.deltaX) * scale;
      if (delta === 0) return;
      e.preventDefault();
      const { total, step } = wheelStep(volumeWheel, delta);
      volumeWheel = total;
      if (step !== 0) {
        const volume = Math.round(Math.min(1, Math.max(0, video.volume + step * WHEEL_VOLUME_STEP)) * 100) / 100;
        if (!setPlayerVolume(video, volume)) return;
        // As the volume keys do: turning it up brings the sound back, reaching 0 mutes, and turning a muted
        // video down leaves it muted.
        if (step > 0 && video.muted) video.muted = false;
        if (volume === 0) video.muted = true;
      }
      show();
      return;
    }
    if (e.deltaY === 0) return;
    e.preventDefault();
    const { total, step } = wheelStep(seekWheel, e.deltaY * scale);
    seekWheel = total;
    if (step !== 0 && canSeek() && ctx.onReconnectSkip?.(step * ctx.skipStep)) return;
    if (step !== 0 && Number.isFinite(video.duration)) {
      cancelSeek();
      manualSeek(Math.min(video.duration, Math.max(0, video.currentTime + step * ctx.skipStep)));
    }
    show();
  };
  stage.addEventListener("wheel", onWheel, { passive: false });

  // Show only the neighbours that belong to this live picture. Focus reads existing guide text,
  // and a press checks the selection again before handing back to the ordinary detail route.
  let channelPlaying = false;
  const channelButtons = ctx.liveChannel ? [
    { button: $("pl-channel-previous")!, step: -1, name: "Previous channel" },
    { button: $("pl-channel-next")!, step: 1, name: "Next channel" },
  ] as const : [];
  const channelPreview = $("pl-channel-preview");
  const clearChannelPreview = () => {
    if (!channelPreview) return;
    channelPreview.hidden = true;
    channelPreview.textContent = "";
  };
  const renderChannels = () => {
    clearChannelPreview();
    if (stations) {
      stations.hidden = disposed || !channelPlaying || !currentStation()?.read();
      stage.classList.toggle("pl-has-stations", !stations.hidden);
      if (stations.hidden && !disposed) {
        if (openMenu === "station") { closeMenus(false); stage.focus({ preventScroll: true }); }
        else if (document.activeElement === stations) stage.focus({ preventScroll: true });
      }
      stationDelayControl.refresh();
      if (openMenu === "station") station?.refresh();
    }
    if (backups) {
      backups.hidden = disposed || !linked().length;
      stage.classList.toggle("pl-has-backups", !backups.hidden);
      if (backups.hidden && !disposed) {
        if (backups === document.activeElement) stage.focus({ preventScroll: true });
        const rows = settingsMenu.querySelector(".pl-linked");
        if (rows?.contains(document.activeElement)) actions.more.focus();
        rows?.remove();
      }
    }
    for (const { button, step, name } of channelButtons) {
      const target = !disposed && channelPlaying && ctx.live ? ctx.liveChannel?.(step) : undefined;
      if (!target && !disposed && button === document.activeElement) stage.focus({ preventScroll: true });
      button.hidden = !target;
      button.title = target ? name + " details · " + target.label : "";
      setLabel(button, target ? button.title : null);
    }
  };
  const releaseChannelButtons = channelButtons.map(({ button, step }) => {
    const preview = () => {
      renderChannels();
      if (!channelPreview || button.hidden || !canGesture()) return;
      channelPreview.textContent = button.title;
      channelPreview.hidden = false;
    };
    button.addEventListener("focus", preview);
    button.addEventListener("pointerenter", preview);
    button.addEventListener("blur", clearChannelPreview);
    button.addEventListener("pointerleave", clearChannelPreview);
    const activate = () => {
      if (!channelPlaying || button.hidden || !ctx.live || video.paused || !canGesture() || heldRate !== null || holdFrom) return;
      if (stage.classList.contains("pl-hidden")) return show();
      const target = ctx.liveChannel?.(step);
      if (target) target.open();
      else renderChannels();
    };
    button.addEventListener("click", activate);
    return () => {
      button.removeEventListener("focus", preview);
      button.removeEventListener("pointerenter", preview);
      button.removeEventListener("blur", clearChannelPreview);
      button.removeEventListener("pointerleave", clearChannelPreview);
      button.removeEventListener("click", activate);
    };
  });
  const hideChannels = () => {
    channelPlaying = false;
    renderChannels();
  };
  const showChannels = () => {
    channelPlaying = true;
    const saved = currentStation()?.read();
    const current = () => channelPlaying && currentStation()?.read()?.delay === saved?.delay;
    if (saved?.delay && stationDelayControl.available()) void stationDelayControl.apply(saved.delay, current).then(restored => {
      if (!restored && stationDelayControl.available() && current() && !stationDelayControl.value())
        flash("Audio delay couldn’t be restored. Adjust it in Channels.");
    });
    renderChannels();
  };
  const offStation = stations ? onLiveMemoryPurged(() => { stationRetired = true; renderChannels(); }) : undefined;
  function refreshStationOutput() {
    if (!stations || disposed) return;
    if (channelPlaying && !video.paused && !document.hidden) showChannels();
    else renderChannels();
  }
  if (stations) {
    onMedia("loadedmetadata", () => {
      const fit = currentStation()?.read()?.fit;
      if (fit) video.style.objectFit = fit;
    });
    for (const event of ["enterpictureinpicture", "leavepictureinpicture", "webkitcurrentplaybacktargetiswirelesschanged"])
      onMedia(event, refreshStationOutput);
    document.addEventListener("visibilitychange", refreshStationOutput);
  }
  if (ctx.liveChannel) {
    if (backups) renderChannels();
    onMedia("playing", showChannels);
    for (const event of [...stopEvents, "pause"]) onMedia(event, hideChannels);
  }

  // ---- buffering spinner ----
  const spinner = $("pl-spinner")!;
  const onWaiting = () => (spinner.style.opacity = "1");
  const onPlaying = () => (spinner.style.opacity = "0");

  // ---- bind video events ----
  const onTime = () => {
    tuning?.check();
    checkZoomOutput();
    if (onDemand() !== speedReady || (speedReady && (speed.normal !== null || heldRate !== null) && !speed.current())) syncSpeed();
    if (previewTime !== null && !canSeek()) cancelSeek();
    if (previewTime === null) renderProgress();
    renderTime();
    renderSkip();
  };
  onMedia("timeupdate", onTime);
  if (upcoming) document.addEventListener("visibilitychange", renderStay);
  if (upcoming) for (const event of ["pause", "playing", "waiting", "ratechange", "seeking", "error", "ended"]) {
    onMedia(event, renderStay);
  }
  onMedia("progress", renderProgress);
  onMedia("seeked", () => {
    renderStay();
    if (introPromptSeconds) paintSkip();
  });
  const refreshMoments = () => {
    if (!disposed && moments && openMenu === "settings") {
      momentNotice = "";
      buildSettingsMenu();
    }
  };
  const offMoments = moments ? onProfilesChange(refreshMoments) : undefined;
  const refreshSpeed = () => {
    if (ctx.autoAdvance?.interrupted?.()) renderStay();
    replay?.refresh();
    if (!speedCurrent()) resetZoom();
    renderChannels();
    refreshMoments();
    const wasReady = speedReady;
    syncSpeed();
    // Live playback stays at the same rate on a profile switch, but the previous opt-in must disappear.
    if (!disposed && !wasReady && !speedReady && openMenu === "settings" && !speed.current()) buildSettingsMenu();
  };
  const retireViewer = () => {
    mini?.revoke();
    if (disposed) return;
    tuning?.retire();
    frames?.retire();
    // A temporary viewer can still change speed. Repeat and borrowed captions belong
    // to the original play, even if a second notification switches straight back.
    replayRetired = true;
    together?.dispose();
    upcoming?.clear();
    if (sceneBadge) { sceneBadge.hidden = true; setText(sceneBadge, ""); }
    if (introPromptSeconds && !readSkip()) {
      introPromptSeconds = 0;
      paintSkip();
    }
    refreshSpeed();
  };
  // A sync repaint can rename another profile. Retire controls only if
  // the original mounted viewer was lost, or a viewer explicitly switched.
  const retained = (event: Event) => (event as CustomEvent).detail?.fromSync === true && ctx.sameViewer?.() === true;
  const profileChanged = (event: Event) => retained(event) ? refreshSpeed() : retireViewer();
  const refreshViewer = (event: StorageEvent) => {
    if (ctx.replay?.rewind) replay?.refresh("storage");
    if (event.key === choiceViewer?.key) frames?.clear();
    if (event.key === "vortx.web.settings.v1") frames?.hide();
    reading?.storage(event);
    if (upcoming) renderStay();
    if (skipViewer && event.key === skipViewer.key && ownsVideo()) {
      // A roster rename retires old controls. Only the original account, profile and binding may refresh this play.
      const updated = readSkip();
      if (updated) {
        const delay = configuredSkipDelay();
        const previousOffset = introPromptSeconds;
        introPromptSeconds = updated.introPromptSeconds;
        autoSkipKinds = updated.values;
        if (configuredSkipDelay() !== delay) {
          keepAutoSkip(invalidatePendingAutoSkip(autoSkip, video.currentTime));
          renderSkip();
        } else if (previousOffset !== introPromptSeconds) {
          if (titleSkips) renderSkip();
          else paintSkip();
        }
      }
    }
    if (viewerStorageChanged(event) || event.key?.startsWith("vortx.web.addons.v1") ||
        event.key?.startsWith("vortx.web.addon-order.")) {
      refreshOutput();
      tuning?.retire();
      scaling?.retire();
    }
    if (event.key?.startsWith("vortx.web.saved-moments.") || event.key?.startsWith("vortx.web.addons.v1")) refreshMoments();
    if (event.key?.startsWith("vortx.web.addons.v1") || event.key?.startsWith("vortx.web.addon-order.") ||
        event.key?.startsWith("vortx.live.lineup.") || event.key?.endsWith(".stations") ||
        event.key?.startsWith("vortx.live.recents.")) renderChannels();
    if (!viewerStorageChanged(event)) return;
    retireRepair();
    retireViewer();
    renderer.refresh();
  };
  window.addEventListener?.("storage", refreshViewer);
  onMedia("loadedmetadata", refreshSpeed);
  // A source can reset the initial rate before the first frame. Never fight later device changes on resume.
  onMedia("playing", () => syncSpeed(true), { once: true });
  window.addEventListener?.("vortx:profile-changed", profileChanged);
  window.addEventListener?.("vortx:addons-changed", refreshSpeed);
  const offSpeed = onSessionAuthority(() => {
    retireViewer();
    refreshOutput();
    scaling?.retire();
  });
  // The player validates the first picture and a required resume after mounting the controls.
  const afterAdmission = () => queueMicrotask(refreshMoments);
  const momentEvents = ["durationchange", "resize", "error", "emptied", "ended"];
  if (moments) {
    for (const event of momentEvents) onMedia(event, refreshMoments);
    onMedia("playing", afterAdmission);
    onMedia("seeked", afterAdmission);
  }
  onMedia("durationchange", () => {
    syncSpeed();
    renderStay();
    renderProgress();
    renderTime();
  });
  for (const event of ["play", "seeking", "error", "emptied", "loadstart", "enterpictureinpicture"])
    onMedia(event, () => postPlay?.dismiss());
  onMedia("play", () => {
    renderPlay();
    show();
  });
  onMedia("pause", () => {
    endHold();
    renderPlay();
    show();
  });
  onMedia("volumechange", () => {
    renderVolume();
    // A manual unmute (or the media becoming audible again) retires the tap-to-unmute pill.
    if (!video.muted) hideUnmute();
  });
  onMedia("ratechange", () => {
    renderTime();
    if (openMenu === "settings") buildSettingsMenu();
  });
  onMedia("waiting", onWaiting);
  onMedia("playing", onPlaying);
  onMedia("canplay", onPlaying);

  // Identity only, polled once a frame. Check the viewer and source at the actual press below.
  const gamepadTarget = () => {
    if (disposed || mini?.active() || !stage.isConnected || video.isConnected === false || document.hidden ||
        previewTime !== null || scrubPointer !== null || holdFrom || pinch || heldRate !== null) return null;
    if (seasonDialog) return seasonDialog.panel;
    if (postPlay) return postPlay.root;
    if (stillDialog && !stillDialog.hidden) return stillDialog;
    if (document.activeElement?.closest('input:not([type=range]),textarea,select,[contenteditable],[role=textbox]') &&
        !document.activeElement?.matches("input[data-scene], input[data-together]") && !browser?.panel()?.contains(document.activeElement)) return null;
    if (problem?.panel()) return problem.panel()!;
    if (info) return info.panel;
    if (!actions.panel.hidden) return actions.panel;
    if (timing.earOpen()) return earBar;
    if (browser?.panel()) return browser.panel();
    if (openMenu === "station" && stationRoot) return stationRoot;
    return openMenu === "subs" ? subsMenu : openMenu === "settings" ? settingsMenu : stage;
  };
  const gamepadButtons = (root: HTMLElement) => Array.from(root.querySelectorAll<HTMLButtonElement | HTMLInputElement>("button, input[data-scene], input[data-together], input[data-picture]")).filter(btn =>
    !btn.disabled && !btn.hasAttribute("disabled") && !btn.closest("[hidden]") &&
    !btn.matches('#pl-snap,#pl-pip,#pl-cast,#pl-fs,.trailer-alternative,[data-action="player-subtitle-file"]') &&
    (onDemand() || !btn.matches("#pl-ff,#pl-rew,#pl-next")) && btn.getBoundingClientRect().width > 0);

  const previousEpisode = () => {
    const browse = ctx.browse;
    if (!browse?.current() || ctx.privatePlayback || ctx.protectedPlayback) return false;
    const previous = browse.previous?.();
    if (!previous || !browse.current() || (!ownsVideo() && !browse.changingEpisode?.())) return false;
    browse.play(previous);
    return true;
  };
  const gamepad = ({ action, multiplier, repeat }: Pick<ControllerInputEvent, "action" | "multiplier" | "repeat">): boolean => {
    const root = gamepadTarget();
    if (!root) return false;
    if (!(ctx.canSeek?.() ?? true)) {
      if (!ctx.browse?.changingEpisode?.()) return false;
      if (browser?.panel()) return browser.gamepad({action, repeat});
      if (root !== stage || repeat) return false;
      try { if (Array.from(video.textTracks).some(track => track.kind === "chapters")) return false; }
      catch { return false; }
      if (action === "previous") return previousEpisode();
      if (action === "next" && ctx.onNextEpisode) { requestNextEpisode(); return true; }
      return action === "moveDown" && !!browser?.open("titles", true);
    }
    if (seasonDialog) return seasonDialog.gamepad({ action, repeat });
    if (postPlay) return postPlay.gamepad({ action, repeat });
    if (problem?.gamepad(action, repeat)) return true;
    if (info) return info.gamepad(action, repeat);
    if (browser?.panel()) return browser.gamepad({ action, repeat });
    if (!repeat && root === stage && browser) {
      if (action === "sources" && browser.open("sources", true)) return true;
      if (action === "moveDown" && !stage.classList.contains("pl-hidden") &&
          stage.querySelector(".pl-bottom")?.contains(document.activeElement) && browser.open("titles", true)) return true;
    }
    const move = action === "moveUp" || action === "moveLeft" ? -1 : action === "moveDown" || action === "moveRight" ? 1 : 0;
    const seek = action === "seekForward" || action === "seekBack";
    if (repeat && !move && !seek) return false;
    if (root !== stage && !move && action !== "select") return false;
    const hidden = root === stage && stage.classList.contains("pl-hidden");
    noteStillHere();
    show();
    if (root === stage && upcoming?.visible() && action === "moveUp" && !repeat &&
        (document.activeElement === stage || stage.querySelector(".pl-bottom")?.contains(document.activeElement))) {
      upcoming.buttons[0].focus();
      return true;
    }
    if (root === subsMenu && cuePreview && (action === "moveLeft" || action === "moveRight"))
      return cuePreview.adjust(move);
    if (root === settingsMenu && (action === "moveLeft" || action === "moveRight") &&
        tuning?.adjust(document.activeElement, move)) return true;
    if (move || action === "select") {
      const items = gamepadButtons(root);
      if (!items.length) return false;
      const index = hidden && !upcoming?.root.contains(document.activeElement)
        ? -1 : items.findIndex(btn => btn === document.activeElement);
      if (index < 0) (items.find(btn => btn.id === "pl-play") ?? items[0])?.focus();
      else if (!move) items[index]?.click();
      else if (items[index + move]) items[index + move]?.focus();
      else if (root === subsMenu) timing.extendLines(move);
      return true;
    }
    if (action === "playPause") { togglePlay(); return true; }
    if (action === "sources") return ctx.onShowSources?.() ?? false;
    if (action === "tracks" || action === "info") {
      const subs = action === "tracks";
      $(subs ? "pl-subs-btn" : "pl-settings-btn")!.click();
      gamepadButtons(subs ? subsMenu : settingsMenu)[0]?.focus();
      return true;
    }
    if (seek && canSeek() && ctx.onReconnectSkip?.((action === "seekForward" ? 1 : -1) * ctx.skipStep * multiplier)) return true;
    // A file that failed or is still opening has no length yet.
    if (!ctx.live && canSeek() && (video.error || !(video.duration > 0))) {
      if (action === "previous") return previousEpisode();
      if (action === "next" && ctx.hasNextEpisode && ctx.onNextEpisode) { requestNextEpisode(); return true; }
    }
    if (!onDemand() || !canSeek() || !Number.isFinite(video.currentTime)) return false;
    if (seek) {
      const delta = ctx.skipStep * multiplier;
      if (!Number.isFinite(delta) || delta <= 0) return false;
      manualSeek(Math.max(0, Math.min(video.duration, video.currentTime + (action === "seekForward" ? delta : -delta))));
      return true;
    }
    if (action !== "previous" && action !== "next") return false;
    // Only the first loaded chapter track. Never enable or fetch one, or interpret inaccessible cues as Next.
    const chapters: number[] = [];
    let declared = false;
    try {
      for (const track of Array.from(video.textTracks)) {
        if (track.kind !== "chapters") continue;
        declared = true;
        if (track.mode !== "hidden" && track.mode !== "showing") continue;
        const cues = track.cues;
        if (!cues?.length) continue;
        if (cues.length > 10000) return false;
        for (const cue of Array.from(cues)) {
          if (!Number.isFinite(cue.startTime) || cue.startTime < 0 || cue.startTime >= video.duration) return false;
          chapters.push(cue.startTime);
        }
        break;
      }
    } catch { return false; }
    if (declared && !chapters.length) return false;
    const target = resolveShoulder({
      direction: action, position: video.currentTime, chapters, live: false,
      hasPreviousEpisode: !!ctx.browse?.previous, hasNextEpisode: !!ctx.hasNextEpisode && !!ctx.onNextEpisode,
    });
    if (target.kind === "none") return false;
    if (target.kind === "chapter") skipTo(target.seconds);
    else if (action === "previous") return ownsVideo() && previousEpisode();
    else requestNextEpisode();
    return true;
  };

  const shortcuts = ctx.privatePlayback ? undefined : mountShortcuts(stage,
    document.documentElement.classList.contains("tv") ? "tv" : "web", viewerLocal("playback-shortcuts"),
    () => gamepadTarget() === stage && ownsVideo() && ctx.shortcutsAllowed?.() !== false,
    action => {
      if (action === "mute") $("pl-mute")!.click();
      else if (action === "volumeUp" || action === "volumeDown") changeVolume(video, action === "volumeUp" ? 0.1 : -0.1);
      else if (action === "back10" || action === "forward10") seekBy(action === "back10" ? -10 : 10);
      else if (action === "episode") { if (onDemand() && ctx.hasNextEpisode) $("pl-next")?.click(); }
      else if (action !== "none") gamepad({ action, multiplier: 1, repeat: false });
    });
  shortcuts?.bindPad(stage);

  const displayViewer = ctx.display && !ctx.privatePlayback && !ctx.live && viewerLocal("player-display");
  if (ctx.display && displayViewer) {
    mini = mountMiniPlayer(host, video, ctx.display, {
      icon, notice: flash, toggle: togglePlay,
      windowMenu: current => playerWindow(false, current),
      current: () => ownsVideo() && displayViewer.current(),
      local: () => zoomOutput.local() && !remoteSound(video),
      interactive: () => !stillWatching.isPrompting() && !timing.earOpen() && !browser?.panel() &&
        !problem?.panel() && !info && !postPlay && !seasonDialog && actions.panel.hidden &&
        (!openMenu || openMenu === "settings") && previewTime === null && !pinch && !holdFrom,
      enter() {
        closeMenus(false);
        shortcuts?.cancel();
        hideNow();
        upcoming?.clear();
      },
      restore() {
        stage.focus({ preventScroll: true });
        show();
        renderStay();
      },
    });
  } else video.disablePictureInPicture = true;

  let stopSystemNext: (() => void) | undefined;
  if (nextButton && ctx.onNextEpisode && ctx.systemNextAllowed && !ctx.privatePlayback && !ctx.protectedPlayback && !ctx.live &&
      sessionOwner().session && selectedStorageProfile()?.kids === false) {
    const viewerCurrent = capturePosterViewer();
    let loading = false, buffering = false, emptied = false;
    const ready = () => buffering || video.error
      ? !emptied && (!loading || !!video.error) && (onDemand() || Number.isNaN(video.duration)) && ctx.systemNextDuringWait?.() === true
      : !loading && !video.seeking && onDemand() && video.readyState >= 2 && video.videoWidth > 0;
    const nextAction = mountSystemNext(confirm => ownsVideo() && !host.hidden && !host.classList.contains("hidden") &&
      !mini?.active() && ready() &&
      !video.srcObject && !video.mediaKeys && zoomOutput.local() && !remoteSound(video) &&
      !document.pictureInPictureElement && !("webkitPresentationMode" in video && video.webkitPresentationMode === "picture-in-picture") &&
      !nextButton.disabled && (!nextButton.hidden || (!!upcoming?.visible() && !upcoming.held())) &&
      !stillWatching.isPrompting() && !panelOpen() && actions.panel.hidden && previewTime === null &&
      scrubPointer === null && !holdFrom && !pinch && !replay?.busy() &&
      !skipSegments.some(s => s.kind === "preview" && s.start <= video.currentTime && video.currentTime < s.end) &&
      !host.querySelector(".player-error, .advisory-notice") &&
      !document.body.querySelector(".trailer-overlay, .pin-prompt, .profile-picker, dialog[open], [aria-modal=true]:not([hidden])") &&
      ctx.shortcutsAllowed?.() !== false && viewerCurrent() && ctx.systemNextAllowed?.(confirm) === true, requestNextEpisode);
    systemNext = nextAction;
    const observer = typeof MutationObserver === "function" ? new MutationObserver(nextAction.refresh) : undefined;
    observer?.observe(document.body, {
      subtree: true, childList: true, attributes: true,
      attributeFilter: ["hidden", "open", "aria-modal", "aria-hidden", "disabled"],
    });
    const retire = () => { nextAction.dispose(); observer?.disconnect(); };
    const profileChange = (event: Event) => retained(event) ? nextAction.refresh() : retire();
    onMedia("emptied", () => { loading = emptied = true; nextAction.refresh(); });
    onMedia("loadstart", () => { loading = true; nextAction.refresh(); });
    onMedia("waiting", () => { buffering = true; nextAction.refresh(); });
    for (const event of ["loadeddata", "canplay", "playing"]) onMedia(event, () => { loading = buffering = emptied = false; nextAction.refresh(); });
    for (const event of ["timeupdate", "durationchange", "play", "pause", "ended", "error", "seeking", "seeked",
      "enterpictureinpicture", "leavepictureinpicture", "webkitpresentationmodechanged", "webkitcurrentplaybacktargetiswirelesschanged"]) {
      onMedia(event, nextAction.refresh);
    }
    for (const event of ["encrypted", "waitingforkey", "webkitneedkey"]) onMedia(event, retire);
    const storageChanged = (event: StorageEvent) => { if (viewerStorageChanged(event)) retire(); else nextAction.refresh(); };
    const offNextViewer = onSessionAuthority(retire);
    const offNextProfile = onProfilesChange(nextAction.refresh);
    document.addEventListener("visibilitychange", nextAction.refresh);
    window.addEventListener("storage", storageChanged);
    window.addEventListener("vortx:profile-changed", profileChange);
    window.addEventListener("vortx:addons-changed", nextAction.refresh);
    window.addEventListener("pagehide", retire);
    stopSystemNext = () => {
      retire();
      offNextViewer();
      offNextProfile();
      document.removeEventListener("visibilitychange", nextAction.refresh);
      window.removeEventListener("storage", storageChanged);
      window.removeEventListener("vortx:profile-changed", profileChange);
      window.removeEventListener("vortx:addons-changed", nextAction.refresh);
      window.removeEventListener("pagehide", retire);
    };
  }

  // initial paint
  syncSpeed();
  renderPlay();
  renderVolume();
  renderTime();
  renderClock();
  scheduleClockTick();
  show();
  if (stage.isConnected && !host.contains(document.activeElement)) stage.focus({ preventScroll: true });
  systemNext?.refresh();

  return {
    host, video,
    shortcutKey: shortcuts?.key,
    gamepadTarget,
    gamepad(event) { shortcuts?.cancel(); return gamepad(event); },
    isPrompting: stillWatching.isPrompting,
    holdKey,
    stepSpeed,
    seekKey: (event, delta) => (canSeek() && ctx.onReconnectSkip?.(delta)) || keys.press(event, delta),
    manualSkip,
    retirePicture() {
      frameSave?.hide();
      frames?.retire();
      tuning?.retire();
      scaling?.retire();
      if (stations) renderChannels();
    },
    problemFailed() { problem?.mediaFailed(); },
    refreshRecovery: () => { renderPlay(); systemNext?.refresh(); },
    reviewFailure(leave) { return problem?.reviewFailure(leave) ?? false; },
    setHls(next: Hls | null) {
      if (next !== hls) {
        recorder?.dispose();
        recorder = undefined;
        const source = ctx.liveRecording;
        if (source && next) void import("./liveRecorder").then(({ mountLiveRecorder }) => {
          if (disposed || next !== hls || !source.current()) return;
          recorder = mountLiveRecorder(video, next, source, (badge, message) => {
            const status = $("pl-recording");
            if (status) { status.hidden = !badge; status.textContent = badge; }
            if (message) flash(message);
            if (openMenu === "settings") buildSettingsMenu();
          }, label => {
            if (disposed || next !== hls || openMenu !== "settings") return;
            const row = settingsMenu.querySelector(".pl-segment-rate");
            if (row) row.textContent = label;
          });
          if (openMenu === "settings") buildSettingsMenu();
        }).catch(() => { /* An unavailable optional recorder never interrupts ordinary playback. */ });
        if (hls) scaling?.retire();
        hlsInfo?.dispose();
        hlsInfo = next ? observeHlsInfo(next) : undefined;
      }
      const changed = hls !== next;
      hls = next;
      systemNext?.refresh();
      if (changed) refreshInfo?.();
      syncSpeed();
      if (openMenu === "settings") buildSettingsMenu();
    },
    refreshSubtitles() {
      translation?.sync();
      captionVoice?.refresh();
      replay?.refresh();
      timing.sync();
      renderer.refresh();
      reading?.refresh();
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
      translation?.sync();
      timing.setStatus(text);
      reading?.refresh();
    },
    notice(message: string) {
      showNotice(message);
    },
    atFeatureEnd() {
      if (!ctx.browse?.postPlay || ctx.privatePlayback || ctx.hasNextEpisode || postPlay || seasonDialog || openMenu ||
          browser?.panel() || problem?.panel() || info || stillWatching.isPrompting() || timing.earOpen() ||
          !actions.panel.hidden || pinch || previewTime !== null || holdFrom) return;
      const current = () => ownsVideo() && video.ended && !video.error && !video.seeking && onDemand() &&
        zoomOutput.local() && !document.pictureInPictureElement && !video.srcObject;
      postPlay = showPostPlay(stage, ctx.browse, current, restore => {
        postPlay = undefined;
        if (restore && ownsVideo()) { stage.focus({ preventScroll: true }); show(); }
      });
    },
    atEpisodeFailure(retryFailed) {
      if (!ownsVideo() || !upcoming || !ctx.onRetryEpisode) return false;
      if (retryFailed) {
        cancelFailureTimer();
        upcoming.retryFailed();
      }
      renderStay();
      if (!retryFailed) startFailureTimer();
      return document.hidden || upcoming.visible();
    },
    atEpisodeEnd(next: () => void) {
      stillWatching.atEpisodeEnd(next);
      renderStay();
      systemNext?.refresh();
    },
    setSkipSegments(segments: SkipSegment[]) {
      frames?.hide();
      skipSegments = segments;
      renderSkip(); // re-evaluate against the current time so a Skip button can appear right away
      renderTime(); // the credits time comes from the same segments
      systemNext?.refresh();
    },
    dispose() {
      disposed = true;
      stopSystemNext?.();
      releaseRecoveryKeys();
      dropPreview();
      document.removeEventListener("visibilitychange", hidePreview);
      mini?.dispose();
      cancelFailureTimer();
      upcoming?.dispose();
      document.removeEventListener("visibilitychange", renderStay);
      sound.dispose();
      volumeControl.dispose();
      menuBack = undefined;
      postPlay?.dismiss(false);
      shortcuts?.dispose();
      station?.retire();
      offStation?.();
      document.removeEventListener("visibilitychange", refreshStationOutput);
      stationDelayControl.dispose();
      recorder?.dispose();
      problem?.dispose();
      info?.dismiss(false);
      hlsInfo?.dispose();
      browser?.dispose();
      for (const [type, listener] of mediaListeners) video.removeEventListener(type, listener);
      mediaListeners.length = 0;
      tuning?.dispose();
      scaling?.dispose();
      hideChannels();
      for (const release of releaseChannelButtons) release();
      cancelSeek();
      keys.dispose();
      stage.removeEventListener("click", outsideSeek, true);
      document.removeEventListener("focusin", outsideSeek);
      window.removeEventListener?.("blur", cancelSeek);
      window.removeEventListener?.("pagehide", cancelSeek);
      document.removeEventListener("visibilitychange", cancelSeek);
      window.clearTimeout(hideTimer);
      window.clearTimeout(sleepTimer);
      window.clearTimeout(tapTimer);
      window.clearTimeout(clockTimer);
      window.clearTimeout(stillPoll);
      skipDisposed = true;
      host.removeEventListener("pointerdown", noteStillHere);
      document.removeEventListener("keydown", noteStillHere);
      endHold();
      resetZoom();
      titleSkips?.dispose();
      // The scene editor clears mounted previews on teardown. Hand the
      // verified local sheet back before that final invalidation.
      frames?.dispose();
      scenes?.dispose();
      replay?.dispose();
      together?.dispose();
      document.removeEventListener("visibilitychange", refreshReplay);
      for (const event of replayTrackEvents) video.textTracks?.removeEventListener?.(event, refreshReplay);
      zoomOutput.dispose();
      for (const event of zoomTrackEvents) video.textTracks?.removeEventListener?.(event, checkZoomOutput);
      document.removeEventListener("keyup", releaseKey, true);
      document.removeEventListener("focusin", focusChanged);
      document.removeEventListener("visibilitychange", endHold);
      window.removeEventListener?.("blur", endHold);
      window.removeEventListener?.("pagehide", endHold);
      offSpeed();
      offMoments?.();
      window.removeEventListener?.("storage", refreshViewer);
      window.removeEventListener?.("vortx:profile-changed", profileChanged);
      window.removeEventListener?.("vortx:addons-changed", refreshSpeed);
      offSettings();
      offReceiver();
      receiver.dispose();
      frameSave?.dispose();
      stopOffline?.();
      renderer.dispose();
      translation?.clear();
      captionVoice?.dispose();
      reading?.dispose();
      window.removeEventListener?.("vortx:addons-changed", checkSource);
      window.removeEventListener?.("vortx:profile-changed", checkSource);
      if (hideActiveControls === hideNow) hideActiveControls = null;
      stage.removeEventListener("wheel", onWheel);
      hideTimingNotice();
      document.removeEventListener("keydown", onDocKeydown, true);
      seasonDialog?.dispose();
      subtitleFileInput?.removeEventListener("change", onSubtitleFilePicked);
      host.removeEventListener("dragover", onFileDragOver);
      host.removeEventListener("drop", onFileDrop);
      offRepair();
      window.removeEventListener?.("vortx:profile-changed", retireRepair);
      window.removeEventListener?.("vortx:addons-changed", trackChanged);
      video.textTracks?.removeEventListener?.("change", trackChanged);
      video.textTracks?.removeEventListener?.("removetrack", trackChanged);
      clearRepair();
      timing.dispose();
    },
  };
}
