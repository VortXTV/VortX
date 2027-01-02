import { trailerOffer, watchTrailerPlayback, type TrailerChoice } from "./trailerPlayback";
import { changeVolume, setPlayerVolume } from "./playerVolume";
import { playedMovie } from "./movieCoverage";
import type { StartAdvisory } from "./contentAdvisories";
import type { PreviewTarget } from "./hostedPreview";
import type { UpNext } from "./upNext";
import type { PlayerBrowse } from "./playerBrowse";
import { replayCaptions } from "./replayCaptions";
import type Hls from "hls.js";
import { browserPlaybackKeys, type BrowserPlaybackApproval } from "./browserPlaybackKeys";
import { clearAnimationManifest, clearFrameRendition } from "./animationScale";
import type { ErrorData } from "hls.js";
import { el } from "./dom";
import { cwPosition, recordProgress, captureProgressAdmission } from "./store";
import { activeProfile } from "./profiles";
import { editingKey, playerShortcuts } from "./playerSeek";
import { getSettings, onBrowserPermissionsChange, type SubtitlesMode } from "./settings";
import { subtitleInstallation, type SubtitleTrack } from "./addon";
import { seasonTrackAllowed } from "./seasonSubtitles";
import { seriesSubtitles } from "./seriesSubtitles";
import type { SourceRowFacts } from "./streamRanking";
import { titleSkipTarget } from "./titleSkip";
import { mountedSkipTimeline, type CreditScenes, type SkipTimeline } from "./skip";
import { mountControls, type PlayerController, type SkipSegment } from "./playerControls";
import type { ControllerInputEvent } from "./gamepad";
import { measureLiveTime, type LiveTimeSink } from "./liveWatchTime";
import { isLiveType, recordingHeaders, type LiveChannelLookup, type LiveGuideProgramme } from "./liveGuide";
import type { SpeedMemory } from "./playbackSpeed";
import type { NightMemory } from "./nightSound";
import type { LiveStationPanel } from "./liveStation";
import type { TimingAction } from "./playerTiming";
import { nativePlaybackOwned } from "./desktop";
import * as nativePlayer from "./nativePlayer";
import { memberMatch, readSubtitleArchive, zipSignature, type SubtitleEpisode } from "./subtitleArchive";
import { cuesToVtt, decodeSubtitleBytes, parseSubtitle, readCappedBytes, retimeCues, subtitleTextToVtt, type Cue } from "./subtitleCues";
import {
  audioPick, baseLanguage, compatibleScript, keepingPreferredSubtitleLanguages, languagePick, sdhCaption,
  trackLanguage as subtitleLanguage,
} from "./subtitleLanguageFilter";
import { trackEditor, trackPlan, type SDHChoice, type TitleTracks } from "./trackPreferences";
import { viewerLocal } from "./viewerLocal";
import { resetBingeStreak } from "./stillWatching";
import { autoSkipState, type AutoSkipState } from "./autoSkip";
import {
  AUTO_TIMING_DEFAULT,
  SUBTITLE_KEY_PREFIXES,
  TIMING_COPY,
  VIEWER_FILE_MAX_BYTES,
  WEB_MAX_PER_LANGUAGE,
  WEB_MAX_TRACKS,
  frameRatioById,
  type FrameRatio,
  type FrameRatioId,
} from "./subtitleTimingContract";
import {
  initialTiming,
  reduceTiming,
  statusText,
  type TimingContext,
  type TimingEffect,
  type TimingEvent,
  type TimingState,
} from "./subtitleTiming";
import { loadTiming, saveTiming, timingKey } from "./subtitleTimingStore";
import { readSubtitleFile, type OwnSubtitleFile, type SubtitleFileInput, type SubtitleFileResult } from "./subtitleFile";
import { END_HOLD_SECONDS, LOAD_GRACE_SECONDS, STALL_POLL_MS, decodedFloor, hopTargetIndex, observeStall, pictureClass, playingFloor, repeatedStalls, persistentBuffering, startStallClock, widthClass, type HopFacts } from "./sourceStall";
import { movingEpisodeEnd, nearCredits, preparationDue } from "./nextEpisodeTiming";
import { networkOffline, whenOnline } from "./networkUse";
import { PreparedEpisodeVideo, type EpisodeVideoOffer } from "./preparedEpisodeVideo";
import { browserOnline } from "./usenetReleaseMemory";
import type { UsenetRecovery as FileRecovery } from "./usenetRecovery";
import type { SourceMedia } from "./sourceShortlist";

/** The slim title context the player needs to record Continue Watching progress. */
interface CWItem {
  id: string;
  type: string;
  name: string;
  poster?: string;
  /** The actual played id (episode id for a series); the resume position is keyed by this, not `id`. */
  resumeId?: string;
}

/** How one source in the chain turned out: it started playing, or the element failed before it ever did
 *  (`code` is the MediaError code). Reported once per source, and only while that source is current. A file
 *  source's first frame carries its decoded picture size; an adaptive (HLS) stream's does not, since its first
 *  rung says nothing about the picture it can reach. */
export type SourceOutcome = { kind: "played"; width?: number; height?: number } | { kind: "failed"; code: number; hls?: true };

/** Everything the player needs beyond the media url, so the Detail surface can drive full-app playback:
 *  Continue Watching, subtitles, an ordered source-fallback chain (auto-advance on a decode/silent-audio
 *  failure), the intro/outro skip segments, and a next-episode hook. All optional so `play(url, title)`
 *  still works for simple callers. */
export interface EpisodeRequest {
  current: () => boolean;
  start: () => void;
}

export interface PlayOptions {
  advisory?: StartAdvisory;
  /** Explicit full trailer from Details or the title menu. */
  trailer?: boolean;
  trailerChoice?: TrailerChoice;
  /** Restore a redacted guide only after the private player has left the screen. */
  onPrivateEnded?: () => void;
  /** Resolve the current title control for a one-press Home launch. */
  returnFocus?: () => HTMLElement | null;
  /** One local film or episode. All replacement sources inherit this decision. */
  privatePlayback?: boolean;
  /** Omitted for ordinary playback. Only an explicit protected selection can carry a host permit. */
  protection?: BrowserPlaybackApproval | null;
  /** Retain identity for source continuity without using global ID-only history. */
  providerBound?: boolean;
  item?: CWItem;
  nextAfterFinish?: () => string | undefined;
  /** Live or scheduled metadata can describe a finite window on a series or movie. */
  live?: boolean;
  liveChannel?: LiveChannelLookup;
  livePanel?: (url: string) => LiveStationPanel | undefined;
  liveWatchTime?: LiveTimeSink;
  liveRecording?: import("./liveRecorder").RecordingStation;
  liveAlternatives?: LiveChannelLookup["alternatives"];
  liveProgramme?: (url: string, now: number) => LiveGuideProgramme | null | undefined;
  titleTracks?: TitleTracks;
  subtitles?: Promise<SubtitleTrack[]>;
  /** Metadata already supplied with the current direct source. No reads until a viewer selects a row. */
  streamSubtitles?: (url: string, indexed: readonly SubtitleTrack[]) => SubtitleTrack[];
  subtitleEpisode?: SubtitleEpisode;
  subtitleChoiceCurrent?: () => boolean;
  seriesSubtitleCurrent?: () => boolean;
  /** Best-first alternative sources (from streamRanking.playbackFallbacks) to auto-advance to when the
   *  current source fails to decode or plays silently. Includes the current url as its first entry. */
  fallbacks?: string[];
  /** Recheck at failure time. Next, a deliberate source choice and autoplay permission are independent. */
  badSourceAutoRetry?: () => boolean;
  /** Same-file direct links, requested only after this play fails. */
  usenetRecovery?: FileRecovery;
  /** A second press on a file that already played from this title's current listing. */
  replayFromListing?: boolean;
  /** One freshly listed, identical direct file after a network failure. */
  directRecovery?: FileRecovery & {
    expired: () => boolean;
    measuredOnly?: boolean;
    opening?: (url: string) => boolean;
    refreshOpening?: (url: string, floor: number, signal: AbortSignal, mounted: () => boolean) => Promise<string | null>;
    reopen?: (url: string) => boolean;
    unavailable?: () => boolean;
    retryNow?: () => boolean;
    rearm?: (url: string) => void;
    discard?: (url: string) => void;
  };
  /** A later episode sibling must renew against its own file identity. */
  recoveryForEpisode?: (url: string) => PlayOptions["directRecovery"];
  viewerSelectedSource?: boolean;
  /** Intro / outro segments (seconds) that render a "Skip Intro" / "Skip Outro" button while inside them. */
  skipSegments?: SkipSegment[];
  /** An already scheduled lookup can provide a later scene even for local chapter credits. */
  skipTimingPending?: boolean;
  /** Play the next episode; when present the player shows a "Next Episode" affordance (and auto-advances
   *  near the end for a series). Undefined for movies / the last episode. */
  onNextEpisode?: (reason?: "eof") => void;
  /** Keep the mounted episode if the requested episode has no sources yet. */
  onEpisodeListMiss?: (keep: (waiting?: EpisodeRequest, issue?: "limited" | "timeout") => boolean) => void;
  /** Retain the manual Next target from Detail. Confirm its exact order only for a system press. */
  systemNextAllowed?: (url: string, confirm: boolean) => boolean;
  upNext?: UpNext;
  /** Told how each source in the chain turned out (see SourceOutcome), e.g. to remember a dead link. */
  onSourceOutcome?: (url: string, outcome: SourceOutcome,
    audio?: { language: string; current: (explicit?: boolean) => boolean; hls?: true; width?: number; height?: number } | null) => void;
  /** Only the file that delivered an accepted picture can accompany its own progress. */
  continueSource?: (url: string) => string | undefined;
  /** Only the currently playing file can report its duration and in-band language codes. */
  onSourceMedia?: (url: string, media: SourceMedia) => void;
  /** Separate from the inventory. The same enabled main track must still own this direct file at EOF. */
  onMainEnglish?: (url: string, proof: { width: number; height: number; current: () => boolean }) => void;
  /** Where to start, in seconds, in place of the saved place. A source switch can explicitly request zero. Needs `item`. Used once, by the
   *  first source of this play that loads; a source that fails before loading passes it on to the next one. */
  startSeconds?: number;
  /** Previous and a specific episode selection resume. Next and automatic advance start at zero. */
  episodeStart?: "drawer" | "next";
  /** Find the next episode's sources and pick ahead of time (never opening a link). Asked once at forty percent
   *  of the play and once more near the credits (see nextEpisodeTiming); a fallback source is the same play. */
  onPrepareNextEpisode?: () => void;
  /** Separate from a listing lookup. Only admitted, playing episodes can request media. */
  onPreloadNextEpisode?: () => Promise<EpisodeVideoOffer | null>;
  /** Pin an already answered choice before retiring a failed episode's media. */
  onPreparedFailure?: (opened: boolean) => (() => boolean) | undefined;
  preloadedRow?: object;
  /** What is known about each url of `fallbacks` (its label and whether it is a P2P torrent). With it, a source
   *  that stops loading hands over, once per play, to a later source at or above the picture playing that is
   *  not P2P (see sourceStall). Without it a stall never moves the play. */
  sourceFacts?: ReadonlyMap<string, HopFacts>;
  /** A single current source from Detail. Never persisted or displayed as text. */
  momentSource?: (url: string) => { identity: string; preview?: PreviewTarget; current: () => boolean } | null;
  /** Receiver authority belongs to this row of the current listing. */
  receiverEligible?: (url: string) => boolean;
  /** Recheck the selected title and row before a local replay operation. */
  replayEligible?: (url: string) => boolean;
  /** Non-display veto from the selected source, independent of badges. */
  animationEligible?: (url: string) => boolean;
  /** Optional display facts for the current source, requested only by the settings sheet. */
  sourcePresentation?: (url: string) => SourceRowFacts | null;
  /** Reopen the current title's source list without trying another stream. */
  onShowSources?: (position?: number) => boolean;
  /** Retry the same episode. An opening retry retains the original seek point. */
  onRetryEpisode?: (seconds: number, phase?: "opening", unavailable?: () => void) => boolean;
  browse?: PlayerBrowse;
  /** Detail supplies a pre-filtered chain and the owner of this one selection. */
  continuity?: {
    minimumHeight: number | null;
    minimumFloor: number | null;
    language?: string;
    allowUnknownAudio?: boolean;
    /** Recheck changed preferences for each alternative, preserving the playing file. */
    allowsSource?: (url: string) => boolean;
    /** Only on a verified episode member. "last" already declares a different main language. */
    audioFallback?: (url: string) => "last" | "eligible" | undefined;
    /** The admitted member has the release team of the episode we watched. */
    sameTeam?: (url: string) => boolean;
    /** The ordered direct links are admitted siblings for this exact episode and release. */
    episodeSiblings?: boolean;
    /** A zero width and height request only independently verified matches
     *  for an opening file. A playing file supplies its decoded picture. */
    copies?: (width: number, height: number, language: string) => string[];
    requireMainEnglish?: boolean;
    audioChanged: () => void;
    current: () => boolean;
    /** The player accepted an episode transition while this mount was current. */
    changingEpisode?: () => boolean;
    replacing?: () => void;
    automatic: () => boolean;
    measured: (width: number, height: number) => void;
    choose: (reason?: "stall") => void;
    /** A source change or Continue Watching press must reach this time or return to choices. Never a shared link. */
    requiredStart?: number;
    /** A local preview only. Play requires a second, deliberate viewer action. */
    reviewLower?: (url: string, picture: number) => {
      resolution: number;
      current: () => boolean;
      play: (seconds: number) => void;
    } | null;
  };
}

/** Seconds before the end inside which a start or a saved place is not used, so playback never opens on the
 *  last moments of a title. */
const START_END_MARGIN_SECONDS = 10;

// The web player sink. The detail page resolves a direct/debrid HTTP(S) url and hands it here. Unlike
// the desktop player (libmpv via Tauri) the web client plays in a plain HTML5 <video> element:
//
//   - .m3u8 (HLS): hls.js attaches Media Source Extensions in browsers that support it (Chrome,
//     Firefox, Edge). Safari plays HLS natively, so we use the native path there (Safari has no MSE
//     for fMP4 HLS the way hls.js wants and its native HLS is excellent).
//   - everything else (mp4, mkv-if-the-browser-can, debrid direct links): set video.src directly and
//     let the browser's media stack handle it.
//
// hls.js is dynamically imported so its ~150KB only loads when the user actually plays something - the
// Board and Detail surfaces never pay for it (see vite.config manualChunks + this await import()).

const PLAYER_HOST_ID = "player";
const HLS_EXT = /\.m3u8(\?|$)/i;

let hls: Hls | null = null;
let dismissAdvisory: (() => boolean) | undefined;
let keyHandler: ((e: KeyboardEvent) => void) | null = null;
// Removes the one-shot unmute listeners wired by wireMobileAudio (on the PERSISTENT #player host AND on
// document, so the FIRST interaction anywhere - overlay tap, play button, keypress - restores sound). The
// listeners self-remove via { once: true } when the user interacts before teardown; otherwise teardownMedia
// calls this so they don't accumulate (and pin a stale controller closure) across every play()/advanceSource().
let audioGestureCleanup: (() => void) | null = null;
let subtitleBlobs: string[] = [];
let controller: (PlayerController & { finishOnClose?: () => void }) | null = null;
// Monotonic session id: bumped on every play() and close() so an in-flight `await import("hls.js")` can
// detect that the player was closed (or a new source started) while it was loading and bail out instead of
// attaching a stale hls.js instance to a torn-down video (which leaked a worker and threw on a null
// controller).
let playToken = 0;
// Aborts in-flight subtitle fetches when the session ends, so a slow fetch can't push a blob URL into a
// session that has already been closed.
let subAbort: AbortController | null = null;
let releaseKeys: (() => void) | null = null;
let episodeVideo: PreparedEpisodeVideo | undefined;

/** Whether a url looks like an HLS playlist. */
function isHls(url: string): boolean {
  return HLS_EXT.test(url);
}

/** Stop and release the current media session: the hls.js instance (and its worker), the control chrome's
 *  timers, the subtitle blob URLs and any in-flight subtitle fetches, the keyboard handler, and the
 *  <video> itself. Shared by play() (so re-opening or switching source never leaks the previous session)
 *  and close(). Does NOT change the overlay's visibility; the caller owns that. */
function teardownMedia(host: HTMLElement | null): void {
  dismissAdvisory?.();
  dismissAdvisory = undefined;
  nativePlayer.retireNativePostPlay?.();
  nativePlayer.retireNativeProblem?.();
  episodeVideo?.cancel();
  episodeVideo = undefined;
  receiveTiming = null;
  releaseKeys?.();
  releaseKeys = null;
  dismissLower?.();
  if (keyHandler) {
    document.removeEventListener("keydown", keyHandler);
    keyHandler = null;
  }
  // Remove the one-shot unmute listeners (host + document) if the user never triggered them (their
  // { once: true } only fires on interaction); otherwise they'd stack up and pin the old session's controller.
  if (audioGestureCleanup) {
    audioGestureCleanup();
    audioGestureCleanup = null;
  }
  // A host can be detached or replaced while a source loads. Retire only the mounted video.
  const prev = controller?.video ?? host?.querySelector<HTMLVideoElement>("video");
  controller?.dispose();
  controller = null;
  subAbort?.abort();
  subAbort = null;
  for (const u of subtitleBlobs) URL.revokeObjectURL(u);
  subtitleBlobs = [];
  // The source's own subtitle tracks and a pending cue rewrite go with it. The play session's timing goes
  // only when the session itself has ended (play() or close() moved playToken on); a source fallback keeps it.
  cancelSubtitleRewrite();
  sourceAppSubtitles = [];
  sourceOwnFileSink = null;
  if (subtitleTiming && subtitleTiming.token !== playToken) subtitleTiming = null;
  else if (subtitleTiming?.measured) subtitleTiming = withoutMeasurement(subtitleTiming);
  if (hls) {
    hls.destroy();
    hls = null;
  }
  if (stallWatch !== null) {
    window.clearInterval(stallWatch);
    stallWatch = null;
  }
  // Removing a <video> from the DOM does not pause it in Chrome; stop and unload it explicitly so it does
  // not keep decoding (and firing timeupdate -> recordProgress) in the background after teardown.
  if (prev) {
    prev.pause();
    prev.removeAttribute("src");
    prev.load();
  }
}

// The current session's ordered fallback urls + the index we're playing, so a decode/silent-audio failure
// can advance to the next source in place (see maybeAdvance). Reset on every play()/close().
let sessionFallbacks: string[] = [];
let sessionIndex = 0;
// Only Detail can admit a set of files for one episode. Keep its original seek
// through a failed opening, even if a bad file never reported a duration.
type NetworkReturn = { url: string; file: NonNullable<PlayOptions["directRecovery"]>; at: number; offset: number; quick?: boolean; opening?: boolean; duration?: number };
type ReconnectBudget = { delay: 0 | 5000 | 10000; duration: number; spot: number; opening?: boolean; pendingSkip?: boolean };
const recentRearms: number[] = [];
let episodeChain: {
  start?: number;
  requestedSeek?: number;
  proven?: { url: string; floor: number; height: number; network?: NetworkReturn };
  // Only temporarily failed, individually admitted files enter the next round.
  opening?: { pending: NetworkReturn[]; next: NetworkReturn[]; freshListing: boolean };
  interrupted?: NetworkReturn;
  slow?: string;
  returned: boolean;
  renewals: Map<string, FileRecovery>;
} | undefined;

let sessionTitle = "";
let playerLauncher: HTMLElement | null = null;
let sessionOptions: PlayOptions = {};
let trackOwner: ReturnType<typeof trackEditor> = null;
function trackSettings() {
  return trackPlan(getSettings(), trackOwner?.current() ? trackOwner.values : undefined, sessionOptions.titleTracks);
}
let sessionProgressAdmission: ReturnType<typeof captureProgressAdmission> = () => true;
// The play's start from a link (PlayOptions.startSeconds) until a source of this play loads, then null.
let sessionStartSeconds: number | null = null;
// The floor retained after this play's one stall hop. Null until a hop succeeds.
let sessionStallFloor: number | null = null;
// A saved spot this episode's file could not reach. It outlives a repair of the same play.
let keptSpot: number | undefined;
// A saved position is a hint until the opening succeeds. A viewer seek or
// an explicit link must never be mistaken for one when a new file opens.
let localOpening: number | undefined;
// A late account response must protect the saved spot without retargeting
// either the current picture or a replacement file.
let lateSpot: number | undefined;
// The account can answer after this play has already changed files.
let pendingSpot: { read: () => number | undefined; from: number; stay: boolean } | undefined;
let requiredHeight: number | null = null;
let requiredFloor = 0;
let playedHeight: number | null = null;
let playedFloor = 0;
// Whether this play has asked for the next episode to be prepared: at forty percent, and near the credits.
let sessionPrepareAsked = false;
let sessionCreditsAsked = false;
// The current source's stall watch (an interval id), cleared with its media.
let stallWatch: number | null = null;
let dismissLower: (() => void) | null = null;
let lowerOffered = false;
function keepSource(): void {
  lowerOffered = true;
  dismissLower?.();
}
// Per-source generation, bumped every time we mount a new source (play + each advanceSource). Error/silent
// handlers capture the generation of the source they were wired to and refuse to advance once it is stale,
// so a late fatal error queued against an already-superseded source can't chain-advance past the good source
// that replaced it (which would drop a source the user is now watching). playToken alone can't guard this:
// advanceSource stays within one session and deliberately does NOT bump it.
let sourceGen = 0;

/** Only a recording the viewer started can defer a terminal handoff. A stale
 *  report must never open an earlier source list over a replacement player. */
function chooseAfterFailure(guard: NonNullable<PlayOptions["continuity"]>) {
  const generation = sourceGen;
  const leave = () => {
    if (generation === sourceGen && sessionOptions.continuity === guard && sessionProgressAdmission() &&
        guard.current()) guard.choose();
  };
  if (!controller?.reviewFailure?.(leave)) leave();
}
// A fallback keeps the play token but cannot inherit delayed cues for a different release.
let initialSkipSource = 0;
let receiveTiming: ((timing: SkipTimeline) => void) | null = null;

// Recheck new addresses returned during repair as well as those present at launch.
function privateDirect(url: string, options: PlayOptions): boolean {
  return /^https?:\/\//i.test(url) && !/\.(?:torrent|nzb)(?:[?#]|$)/i.test(url) &&
    options.sourceFacts?.get(url)?.p2p !== true;
}

function episodeDirect(candidate: string, original: string, opts: PlayOptions): boolean {
  if (!privateDirect(candidate, opts) || isHls(candidate)) return false;
  try {
    const file = new URL(candidate);
    return (file.protocol === "https:" || file.origin === new URL(original).origin) &&
      !file.username && !file.password && !file.hash && !/\.(?:mpd|m3u8|torrent|nzb)$/i.test(decodeURIComponent(file.pathname));
  } catch { return false; }
}

// A direct caller need not have Detail's continuity guard.
function capturePrivateViewer(): () => boolean {
  const admitted = captureProgressAdmission();
  const { id, nativeBinding, badgeAccount } = activeProfile();
  return () => {
    if (!admitted()) return false;
    const viewer = activeProfile();
    return !viewer.kids && !viewer.restricted && viewer.id === id &&
      viewer.nativeBinding === nativeBinding && viewer.badgeAccount === badgeAccount;
  };
}

/** Open the player overlay and play `url`. `title` is shown as thin chrome over the transport. `opts` adds
 *  Continue Watching, subtitles, a source-fallback chain (D6 auto-advance on undecodable audio), skip
 *  segments, and a next-episode hook (D7 full player chrome). */
export async function play(url: string, title: string, opts: PlayOptions = {}): Promise<void> {
  const host = el(PLAYER_HOST_ID);
  if (!host) return;
  const privateAdmission = opts.privatePlayback ? capturePrivateViewer() : undefined;
  if (privateAdmission) {
    if (opts.live || opts.protection !== undefined || !opts.item || !["movie", "series"].includes(opts.item.type) ||
        !privateDirect(url, opts) || !privateAdmission() || (opts.continuity && !opts.continuity.current())) return;
    // Snapshot the choice before mounting anything. A caller, a saved profile or a
    // later fallback cannot re-enable a writer or hand off to a different episode.
    opts = {
      ...opts, privatePlayback: true, fallbacks: opts.fallbacks?.filter(address => privateDirect(address, opts)),
      advisory: undefined, browse: undefined, preloadedRow: undefined, onSourceOutcome: undefined, onSourceMedia: undefined,
      upNext: undefined, onNextEpisode: undefined, systemNextAllowed: undefined,
      onPrepareNextEpisode: undefined, onPreloadNextEpisode: undefined, onPreparedFailure: undefined,
      receiverEligible: undefined, momentSource: undefined, seriesSubtitleCurrent: undefined,
    };
  }
  // Keep the original launcher through fallback sources and automatic episode changes.
  if (host.classList.contains("hidden")) {
    const active = document.activeElement;
    playerLauncher = active instanceof HTMLElement && active !== document.body && active.isConnected &&
      !host.contains(active) ? active : null;
  }
  // Start a new session: this invalidates any previous play() still awaiting its hls.js import, and tears
  // the old session down so switching source (or re-opening) never leaks the prior hls worker, listeners,
  // or a still-decoding <video>.
  const prepared = opts.preloadedRow && opts.item?.type === "series" && opts.item.resumeId &&
    opts.startSeconds === undefined && !opts.live && !opts.protection && !isHls(url) &&
    opts.continuity?.requiredStart === undefined && sessionProgressAdmission()
    ? episodeVideo?.take(opts.preloadedRow, opts.item.resumeId, url) : undefined;
  const myToken = ++playToken;
  teardownMedia(host);
  beginSessionMemory(opts.item);
  manualAudio = null;
  subAbort = new AbortController();
  subtitleTiming = newSubtitleTimingSession(myToken, opts.privatePlayback || opts.providerBound ? undefined : opts.item);
  host.classList.remove("hidden");
  host.setAttribute("aria-hidden", "false");
  host.innerHTML = "";

  // Session state for the fallback chain: `url` is always the entry we start on. If a fallback list was
  // passed, find `url` in it so a later decode failure advances from the right place; otherwise the chain
  // is just this single url.
  sessionTitle = title;
  sessionOptions = opts;
  trackOwner = trackEditor(viewerLocal("track-preferences"));
  sessionProgressAdmission = privateAdmission ?? captureProgressAdmission(opts.live || opts.providerBound ? undefined : opts.item, !!opts.item && !opts.live && !opts.providerBound);
  const start = opts.startSeconds;
  sessionStartSeconds = start !== undefined && Number.isFinite(start) && start >= 0 ? start : null;
  sessionFallbacks = opts.fallbacks && opts.fallbacks.length ? opts.fallbacks.slice() : [url];
  episodeChain = undefined;
  if (opts.continuity?.episodeSiblings && !opts.viewerSelectedSource && !opts.live && !opts.privatePlayback &&
      opts.protection === undefined && opts.item?.type === "series" && opts.item.resumeId && !isHls(url)) {
    episodeChain = { start: opts.continuity.requiredStart, returned: false, renewals: new Map() };
    const ordered = new Set([url]);
    for (const candidate of sessionFallbacks) {
      if (ordered.size >= 9) break;
      if (opts.sourceFacts?.has(candidate) && episodeDirect(candidate, url, opts)) ordered.add(candidate);
    }
    sessionFallbacks = [...ordered];
  }
  const startAt = sessionFallbacks.indexOf(url);
  sessionIndex = startAt >= 0 ? startAt : 0;
  sessionStallFloor = null;
  lateSpot = keptSpot = localOpening = undefined;
  pendingSpot = undefined;
  lowerOffered = false;
  requiredHeight = opts.continuity?.minimumHeight ?? null;
  requiredFloor = opts.continuity?.minimumFloor ?? 0;
  // Some decoders report the padded H.264 frame instead of its visible 1080 lines.
  if (episodeChain && requiredHeight === 1088 && (requiredFloor === 1080 || requiredFloor === 1088)) {
    requiredHeight = requiredFloor = 1080;
  }
  sessionPrepareAsked = false;
  sessionCreditsAsked = false;

  initialSkipSource = sourceGen + 1;
  await mountAndLoad(beginSource(host, myToken, opts.continuity, prepared), url, title, opts);
}

/** Bind the new video and all of its callbacks to one source, including callbacks registered before load. */
function beginSource(host: HTMLElement, myToken: number, guard: PlayOptions["continuity"], prepared?: HTMLVideoElement) {
  const v = prepared ?? document.createElement("video");
  v.className = "player-video";
  v.id = "player-video";
  v.autoplay = !prepared;
  v.playsInline = true;
  // iOS Safari also reads the lowercase attribute; set both so inline playback (not the native fullscreen
  // takeover) is honored on every mobile engine - a prerequisite for our own chrome to be visible at all.
  v.setAttribute("playsinline", "");
  v.setAttribute("webkit-playsinline", "");
  if (sessionOptions.privatePlayback) {
    v.disableRemotePlayback = true;
    v.setAttribute("x-webkit-airplay", "deny");
    v.disablePictureInPicture = true;
  }
  // Do NOT force crossOrigin="anonymous" on the media element: it puts every media fetch in CORS mode, so a
  // debrid/CDN host (or a signed 302 redirect) that omits Access-Control-Allow-Origin FAILS to load - a
  // prime cause of "doesn't play on mobile" (mobile enforces this on redirected media more strictly). It was
  // newly added in the 6166c57 player rewrite; the pre-rewrite player worked without it. The Save-frame
  // snapshot loses the ability to read a CROSS-ORIGIN frame, but its handler already try/catches the
  // resulting tainted-canvas SecurityError, so it degrades cleanly - an acceptable trade for playback.
  host.appendChild(v);
  // A fallback keeps the play token, and the host can outlive its video before close().
  const myGen = ++sourceGen;
  const isCurrentSource = () => myToken === playToken && myGen === sourceGen &&
    el(PLAYER_HOST_ID) === host && host.querySelector("video") === v;
  const ownsPlay = () => isCurrentSource() && sessionProgressAdmission() && (!guard || guard.current());
  const privatePlayback = sessionOptions.privatePlayback;
  if (subAbort && (privatePlayback || (sessionOptions.item && sessionProgressAdmission()))) {
    const retire = () => { if (isCurrentSource()) close(); };
    // A new listing or a pending episode can outlive the Detail guard. Only
    // loss of the admitted local viewer should interrupt ordinary playback.
    const verify = () => {
      if (privatePlayback ? !ownsPlay() : !sessionProgressAdmission()) retire();
    };
    const events = ["vortx:profile-changed", "vortx:addons-changed", "storage"];
    for (const event of events) window.addEventListener(event, verify);
    if (privatePlayback) window.addEventListener("pagehide", retire);
    subAbort.signal.addEventListener("abort", () => {
      for (const event of events) window.removeEventListener(event, verify);
      if (privatePlayback) window.removeEventListener("pagehide", retire);
    }, { once: true });
  }
  return { host, vid: v, isCurrentSource, ownsPlay, prepared: !!prepared };
}

/** Attach source + chrome + all listeners for one source. Called by play() and by advanceSource(). */
async function mountAndLoad(
  source: ReturnType<typeof beginSource>,
  url: string,
  title: string,
  opts: PlayOptions,
  automaticRetry = false,
  recoveredPosition?: number,
  networkReturn?: ReconnectBudget,
): Promise<void> {
  const { host, vid, isCurrentSource } = source;
  const protectedPlay = opts.protection !== undefined;
  let keys: ReturnType<typeof browserPlaybackKeys> | undefined;
  let withdrawn = false;
  const item = opts.item;
  const replayId = item?.id, replayEpisode = item?.resumeId, replayType = item?.type;
  const ownsPlay = () => !withdrawn && (protectedPlay ? keys?.current() === true : source.ownsPlay() &&
    item === opts.item && item?.id === replayId && item?.resumeId === replayEpisode && item?.type === replayType);
  const refuse = (reason: "unsupported" | "denied" | "timeout") => {
    if (withdrawn) return;
    withdrawn = true;
    vid.pause();
    vid.removeAttribute("src");
    vid.load();
    if (!isCurrentSource()) return;
    hls?.destroy();
    hls = null;
    const note = reason === "timeout" ? "The protected playback check timed out." :
      reason === "denied" ? "This protected source is not authorised here." : "Protected playback is unavailable here.";
    showError(host, note + " Choose another source.");
  };
  const guard = opts.continuity;
  playedHeight = null;
  playedFloor = 0;
  const start = recoveredPosition ?? (episodeChain ? episodeChain.start : sessionIndex === 0 ? guard?.requiredStart : undefined);
  const fileRecovery = !episodeChain || url === sessionFallbacks[0] ? opts.usenetRecovery ?? opts.directRecovery :
    episodeChain.renewals.get(url) ?? opts.recoveryForEpisode?.(url);
  const retryAllowed = () => recoveredPosition !== undefined
    ? opts.badSourceAutoRetry?.() === true && fileRecovery?.current()
    : !episodeChain || !automaticRetry || opts.badSourceAutoRetry?.() !== false;
  const saved = opts.episodeStart === "drawer" && start === undefined && opts.startSeconds === undefined &&
    !opts.live && !opts.providerBound && !opts.privatePlayback && !protectedPlay && opts.item?.type === "series" &&
    opts.item.resumeId && ownsPlay() ? cwPosition(opts.item.resumeId) : 0;
  const drawerResume = Number.isFinite(saved) && saved > 5;
  // Carry the saved spot through an initial refusal just like a title-page
  // Resume. An intentional seek clears it before it can affect a replacement.
  if (drawerResume) localOpening = saved;
  let positioned = start === undefined && !drawerResume;
  let viewerPosition = false, missedResume = start !== undefined && keptSpot !== undefined;
  let manualAfterMiss: number | undefined, automaticSeek: number | undefined;
  let refused = false;
  const refuseSwitch = () => {
    if (refused || !isCurrentSource()) return;
    refused = true;
    const defer = vid.paused && !vid.ended && episodeChain && !playedHeight;
    vid.pause();
    if (ownsPlay()) {
      if (defer && recovery) recovery.refusedWhilePaused();
      else if (episodeChain && !playedHeight) advanceSource(host, "decode");
      else if (!offerInterruptedEnd()) guard?.choose();
    } else if (isCurrentSource() && !(episodeAdvance === "requested" && sessionProgressAdmission() && guard?.changingEpisode?.())) close();
  };
  let goal = start ?? (drawerResume ? saved : 0);
  if (start !== undefined) {
    const item = opts.item, id = item?.id, resumeId = item?.resumeId;
    // Only an automatic repair of this exact playhead may use the final
    // seconds. An ordinary resume still needs the full end margin.
    const repairingEnd = automaticRetry && episodeChain &&
      (start === interruptedEnd?.position || start === episodeChain.requestedSeek);
    const margin = recoveredPosition === undefined && !repairingEnd ? START_END_MARGIN_SECONDS : 0;
    const valid = () => ownsPlay() && guard?.automatic() && retryAllowed() && !!id && item === opts.item &&
      item.id === id && item.resumeId === resumeId && !vid.error &&
      Number.isFinite(goal) && (goal > 0 || (goal === 0 && (recoveredPosition !== undefined || episodeChain))) &&
      Number.isFinite(vid.duration) && goal < vid.duration - margin;
    const settled = () => {
      // Browsers can round media times, or clamp a seek to a different part of a shorter file.
      if (!valid() || vid.seeking || vid.ended || !Number.isFinite(vid.currentTime) ||
          vid.currentTime >= vid.duration - margin || Math.abs(vid.currentTime - goal) > 0.25) {
        return refuseSwitch();
      }
      positioned = true;
    };
    vid.addEventListener("loadedmetadata", () => {
      // A replacement can be shorter than the saved point. Start it at zero
      // and protect the original progress, as with a short drawer episode.
      if (localOpening === goal && ownsPlay() && Number.isFinite(vid.duration) && vid.duration > 0 &&
          goal >= vid.duration - START_END_MARGIN_SECONDS) {
        keptSpot = goal;
        missedResume = true;
        goal = 0;
        if (episodeChain) episodeChain.start = goal;
      }
      // A viewer skip made before metadata arrives uses the real end instead.
      if (networkReturn?.pendingSkip && goal >= vid.duration && vid.duration > 0 && ownsPlay()) {
        goal = Math.max(0, vid.duration - 0.25);
        if (episodeChain) episodeChain.start = goal;
      }
      if (!valid()) return refuseSwitch();
      try { if (vid.currentTime !== goal) vid.currentTime = goal; } catch { return refuseSwitch(); }
      if (vid.seeking) vid.addEventListener("seeked", settled, { once: true });
      else settled();
    }, { once: true });
  }
  const episode = opts.item?.type === "series" && !opts.live && !opts.privatePlayback && !protectedPlay;
  const liveAudio = episode || (guard?.allowUnknownAudio && !isHls(url));
  const waitForPicture = !isHls(url) && (guard?.allowUnknownAudio || guard?.requireMainEnglish || !!episodeChain);
  // Manual playback can save its position and look up a listing even on a
  // decoder that never exposes dimensions. Automatic media still needs proof.
  const credited = () => positioned && !refused && (playedHeight !== null || (start === undefined && !episodeChain && requiredHeight === null));
  let acceptedAudio: string | undefined;
  const acceptPicture = (playing: boolean): boolean => {
    if (!guard) return true;
    if (refused || !positioned) return false;
    if (!ownsPlay()) {
      if (isCurrentSource()) vid.pause();
      return false;
    }
    const height = vid.videoHeight;
    const measured = Number.isSafeInteger(height) && height > 0 && Number.isSafeInteger(vid.videoWidth) && vid.videoWidth > 0;
    const lines = episodeChain && height === 1088 && widthClass(vid.videoWidth) === 1080 ? 1080 : height;
    const floor = measured ? Math.max(decodedFloor(vid.videoWidth, height) ?? 0, lines) : 0;
    // Several TV decoders announce playback before the first size. Do not issue an
    // incomplete receipt or fail the quality check until the picture can be measured.
    if (playing && !measured && waitForPicture) return false;
    const checkAudio = !liveAudio || (playedHeight === null && (guard.requireMainEnglish || !audio.viewerChoice()));
    if (playing && start !== undefined && playedHeight === null && (!measured || !guard.automatic() || !retryAllowed())) {
      refuseSwitch();
      return false;
    }
    // The same small crop must still be acceptable on a Retry or sibling hop.
    // A full-frame source or a lower width class gets no allowance.
    const crop = (!!episodeChain || (!automaticRetry && start === undefined)) && requiredHeight !== null && guard.minimumHeight != null &&
      opts.item?.type === "series" && requiredHeight < requiredFloor && widthClass(vid.videoWidth) === requiredFloor &&
      height >= Math.floor(requiredFloor * 2 / 3) ? Math.min(16, Math.floor(requiredHeight / 100)) : 0;
    if (requiredHeight !== null && ((measured ? pictureClass(height) < pictureClass(requiredHeight - crop) ||
      pictureClass(floor) < pictureClass(requiredFloor) : playing) ||
      (playedHeight === null && (!guard.automatic() || !retryAllowed())))) {
      refuseSwitch();
      return false;
    }
    if ((guard.language || guard.allowUnknownAudio) && playing && checkAudio) {
      const matches = matchesAudio(vid, guard.language ?? "", guard.allowUnknownAudio);
      const policy = (episode || guard.copies) && measured && requiredHeight !== null && guard.language && !guard.requireMainEnglish &&
        guard.audioFallback?.(url);
      const actual = policy ? episodeAudio(vid) : undefined;
      // The listing already preferred the wanted language. Keep a working
      // main track on the admitted release when the viewer permits it.
      if ((!matches && !actual) || (guard.requireMainEnglish && (vid.currentSrc !== new URL(url).href || !mainEnglishTrack(vid)))) {
        if (requiredHeight !== null || start !== undefined) {
          refuseSwitch();
          return false;
        }
        if (!liveAudio) guard.audioChanged();
      }
      if (policy && (!matches || !actual || policy === "last")) acceptedAudio = actual;
    }
    if (playing && measured && (lines > (playedHeight ?? 0) || floor > playedFloor)) {
      localOpening = undefined;
      if (!interruptedEnd?.offered) interruptedEnd = undefined;
      guard.measured(vid.videoWidth, height);
      if (episodeChain) {
        episodeChain.slow = undefined;
        episodeChain.opening = undefined;
        episodeChain.interrupted = undefined;
        // A newer clock must never inherit an earlier file's reconnect.
        if (episodeChain.proven?.network) episodeChain.proven = undefined;
      }
      playedHeight = Math.max(playedHeight ?? 0, lines);
      playedFloor = Math.max(playedFloor, floor);
    }
    return true;
  };
  if (guard) {
    vid.addEventListener("loadedmetadata", () => acceptPicture(false));
    vid.addEventListener("resize", () => acceptPicture(playedHeight !== null));
  }
  const audio = audioSelection(vid, ownsPlay, requiredHeight === null && start === undefined ? undefined : guard?.language,
    () => livePanel?.(), guard?.allowUnknownAudio, episode);
  vid.addEventListener("loadedmetadata", audio.select);
  nativeAudio(vid)?.addEventListener?.("addtrack", audio.select);
  nativeAudio(vid)?.addEventListener?.("removetrack", audio.select);
  let manualSubtitle: TextTrack | null | undefined;
  let lastSubtitle: TextTrack | undefined;
  const originalEnds = new WeakMap<TextTrack, number>();
  let subtitleReason = "Subtitles off";
  let unlistedSubtitles = 0;
  let explainedTrack: TextTrack | null = null;
  let policyTrack: TextTrack | null = null;
  const installedChoiceCurrent = opts.live ? undefined : opts.subtitleChoiceCurrent;
  // Re-evaluate an automatic file against this source and the current preferences.
  // Keep the timing machine and any explicit selection, including Off.
  if (installedChoiceCurrent && subtitleTiming?.choice?.kind === "app" && !subtitleTiming.choice.manual) {
    subtitleTiming = { ...subtitleTiming, choice: null };
  }
  let restoreChoice = subtitleTiming?.choice ?? null;
  const seriesCurrent = opts.seriesSubtitleCurrent;
  const series = opts.live || !seriesCurrent ? undefined :
    seriesSubtitles(opts.item, opts.subtitleEpisode, () => ownsPlay() && seriesCurrent());
  let seriesPick: TextTrack | null = null;
  let listing: readonly SubtitleTrack[] = [];
  let listingKnown = !opts.subtitles;
  let filesSettled = !opts.subtitles;
  const mountedFiles: AttachedSubtitle[] = [];
  const trackKey = (track: TextTrack) => {
    if (!series || needsMemberChoice.has(track)) return;
    const language = subtitleLanguage(track.language);
    if (!/^[a-z]{2,3}(?:-[a-z0-9]{2,8}){0,3}$/.test(language) || primaryLanguage(language) === "und") return;
    const role = [language, track.kind, forcedCaption(track) ? "forced" : "normal"];
    const attached = sourceAppSubtitles.find(sub => sub.track === track);
    if (attached) {
      if (attached.archive || attached.index === undefined || !listing[attached.index]) return;
      const owner = subtitleInstallation(listing[attached.index], opts.item!.resumeId!);
      return owner && series.track(["addon", owner, ...role]);
    }
    if (!track.label?.trim() || track.label.length > 256 || /[\uD800-\uDFFF]/u.test(track.label)) return;
    return series.track(["embedded", track.label, ...role]);
  };
  const singleMatch = (key: string) => {
    const hits = selectableSubtitleTracks(vid).filter(track => trackKey(track) === key);
    return hits.length === 1 ? hits[0] : undefined;
  };
  const allowedForSeries = (track: TextTrack) => {
    const settings = trackSettings();
    return settings.subtitlesMode !== "off" && (settings.subtitlesMode !== "forced" || forcedCaption(track)) &&
      keepingPreferredSubtitleLanguages([track], settings.subtitleLang, settings.subOnlyPreferred,
        row => row.language, settings.subtitleFallbackLang, forcedCaption).length === 1;
  };
  const onlyShowing = (track: TextTrack) => {
    const showing = selectableSubtitleTracks(vid).filter(row => row.mode === "showing");
    return showing.length === 1 && showing[0] === track;
  };
  const seriesActions = (track: TextTrack | null) => {
    if (!series?.current()) return;
    const choice = series.choice;
    const key = filesSettled && track && onlyShowing(track) && allowedForSeries(track) ? trackKey(track) : undefined;
    const remember = key && key !== choice && singleMatch(key) === track ? () =>
      !!track && onlyShowing(track) && allowedForSeries(track) && singleMatch(key) === track && series.save(key) : undefined;
    const forget = choice ? () => series.choice === choice && series.save(null) : undefined;
    return remember || forget ? { remember, forget } : undefined;
  };
  const showOnly = (selected: TextTrack | null) => {
    for (const track of selectableSubtitleTracks(vid)) {
      track.mode = track === selected ? "showing" : "disabled";
    }
  };
  let encrypted = false;
  if (opts.streamSubtitles) vid.addEventListener("encrypted", () => { encrypted = true; });
  const streamTracks = new Map<TextTrack, SubtitleTrack>();
  const streamFiles = () => {
    if (!opts.streamSubtitles || !listingKnown || !ownsPlay() || !installedChoiceCurrent?.() ||
        encrypted || vid.mediaKeys || vid.src !== url || (vid.currentSrc && vid.currentSrc !== url)) return [];
    const settings = trackSettings();
    const files = opts.streamSubtitles(url, listing).map((file, slot) => ({ ...file, slot }));
    return keepingPreferredSubtitleLanguages(files, settings.subtitleLang,
      settings.subOnlyPreferred, row => row.lang, settings.subtitleFallbackLang, row => !!row.forcedLines);
  };
  const stillOffered = (file: SubtitleTrack) => streamFiles().some(row =>
    file.url === row.url && file.id === row.id && file.lang === row.lang && file.forcedLines === row.forcedLines);
  // Regular selection and temporary replay must agree on installed scripts and roles.
  // When subtitles are off, an explicit replay still asks for full dialogue.
  const installedMatch = (settings: ReturnType<typeof getSettings>) => {
    return (track: TextTrack, offered: SubtitleTrack | undefined) => {
      const tag = subtitleLanguage(track.language);
      const forced = forcedCaption(track);
      if (!offered || tag !== subtitleLanguage(offered.lang) || forced !== !!offered.forcedLines ||
          forced !== (settings.subtitlesMode === "forced") ||
          !compatibleScript(track, settings.subtitleLang, settings.subtitleFallbackLang)) return false;
      return true;
    };
  };
  const replayTrackCurrent = (track: TextTrack) => {
    const file = streamTracks.get(track);
    if (file) return stillOffered(file);
    return !installedChoiceCurrent || !sourceAppSubtitles.some(sub => sub.track === track && sub.index !== undefined) ||
      installedChoiceCurrent();
  };
  const temporary = replayCaptions(vid, preferLast => {
    const settings = trackSettings();
    if (preferLast) settings.subtitlesMode = "always";
    const matches = installedMatch(settings);
    const candidates = selectableSubtitleTracks(vid).filter(track => {
      if (needsMemberChoice.has(track) || !captionRole(track, settings.subtitlesMode) ||
          !compatibleScript(track, settings.subtitleLang, settings.subtitleFallbackLang)) return false;
      const sub = sourceAppSubtitles.find(row => row.track === track);
      if (sub) {
        if (!replayTrackCurrent(track)) return false;
        if (installedChoiceCurrent && !sub.archive && sub.index !== undefined &&
            !matches(track, streamTracks.get(track) ?? listing[sub.index])) return false;
        const element = mountedFiles.find(row => row.element.track === track)?.element ??
          ownTrackElements.get(vid)?.find(element => element.track === track);
        return !!element && element.readyState !== 3 && subtitleBlobs.includes(element.src) && !!sub.cues.length;
      }
      // Activating an alternate playlist or a remote <track> can fetch data. Use only in-band
      // cues we can already read, or a file whose parsed local blob we still own above.
      try {
        return !isHls(url) && !Array.from(vid.querySelectorAll("track")).some(element => element.track === track) &&
          !!track.cues?.length;
      } catch { return false; }
    });
    const allowed = keepingPreferredSubtitleLanguages(candidates, settings.subtitleLang, settings.subOnlyPreferred,
      track => track.language, settings.subtitleFallbackLang);
    if (preferLast && lastSubtitle && allowed.includes(lastSubtitle)) return lastSubtitle;
    return languagePick(allowed, settings.subtitleLang, settings.subtitleFallbackLang, settings.sdh, isSDH)?.track ?? allowed[0];
  }, replayTrackCurrent);
  const selectSubtitle = (selected: TextTrack | null) => {
    if (!ownsPlay() || (selected && !selectableSubtitleTracks(vid).includes(selected))) return;
    const file = selected && streamTracks.get(selected);
    if (file && !stillOffered(file)) return;
    const previous = temporary.borrowedTrack() ? undefined : selectableSubtitleTracks(vid).find(track => track.mode === "showing");
    temporary.cancel();
    subtitleSelection++;
    keepSource();
    lastSubtitle = selected ?? previous ?? lastSubtitle;
    manualSubtitle = explainedTrack = selected;
    subtitleReason = selected ? "Your choice" : "Subtitles off";
    showOnly(selected);
    syncSubtitleTiming(vid, "viewer");
    controller?.refreshSubtitles();
  };
  // A slower response cannot override Off, another choice or a replacement source.
  let pendingStream: { url: string; selection: number } | undefined;
  const chooseStreamFile = async (file: SubtitleTrack, index: number) => {
    if (!stillOffered(file) || (pendingStream?.url === file.url && pendingStream.selection === subtitleSelection)) return;
    const loaded = [...streamTracks].find(([, row]) => row.url === file.url);
    if (loaded) return selectSubtitle(loaded[0]);
    temporary.cancel();
    const selection = ++subtitleSelection;
    pendingStream = { url: file.url, selection };
    const current = () => subtitleSelection === selection && stillOffered(file);
    keepSource();
    controller?.refreshSubtitles();
    try {
      // Negative indices cannot match an installed listing entry on the next source.
      const files = await loadSubtitleFile(file, -1 - index, undefined, current, true);
      if (!current()) return;
      if (!files?.length || !files[0].vtt) {
        controller?.timingNotice("This subtitle could not be opened.");
        return;
      }
      // Only a successful pick may make room. Keep the displayed file and the earlier
      // options. An evicted source file returns to the menu as an unmounted choice.
      const language = baseLanguage(file.lang);
      const peers = mountedFiles.filter(row => baseLanguage(row.element.srclang) === language);
      if (peers.length >= WEB_MAX_PER_LANGUAGE || mountedFiles.length >= WEB_MAX_TRACKS) {
        const pool = peers.length >= WEB_MAX_PER_LANGUAGE ? peers : mountedFiles;
        const displaced = [...pool].reverse().find(row => row.element.track.mode === "disabled");
        if (!displaced) {
          controller?.timingNotice("No room for another subtitle.");
          return;
        }
        const { element } = displaced;
        mountedFiles.splice(mountedFiles.indexOf(displaced), 1);
        sourceAppSubtitles = sourceAppSubtitles.filter(sub => sub.track !== element.track);
        streamTracks.delete(element.track);
        element.remove();
        subtitleBlobs = subtitleBlobs.filter(blob => blob !== element.src);
        URL.revokeObjectURL(element.src);
      }
      const element = attachSubtitleTrack(vid, mountedFiles, listing.length + index, file, subtitleBlob(files[0].vtt));
      streamTracks.set(element.track, file);
      onAttached(appSubtitle(file, files[0], element, -1 - index), element);
      selectSubtitle(element.track);
    } finally {
      if (pendingStream?.selection === selection) pendingStream = undefined;
      if (ownsPlay()) controller?.refreshSubtitles();
    }
  };
  const hasNext = sessionIndex < sessionFallbacks.length - 1;
  const browse = !protectedPlay && !opts.live ? opts.browse : undefined;
  const changingEpisode = () => episodeAdvance === "requested" && isCurrentSource() && !withdrawn &&
    sessionProgressAdmission() && !!guard?.changingEpisode?.() && !!browse?.changingEpisode?.();
  let previousAdvance: "ready" | "stay" = "ready";
  let waitingForEpisode: AbortController | undefined;
  let endMisses = 0;
  let rearmEnd: (() => void) | undefined;
  let saveBeforeEpisode: (() => void) | undefined;
  const cancelWait = () => {
    if (!waitingForEpisode) return;
    waitingForEpisode.abort();
    waitingForEpisode = undefined;
    // A new choice replaces this one synchronously. Only resume a held file
    // repair when neither the new choice nor another source took over.
    queueMicrotask(() => recovery?.recheck());
  };
  const cancelManualWait = () => {
    if (!waitingForEpisode || vid.ended) return;
    cancelWait();
    if (ownsPlay() && episodeAdvance === "stay") {
      episodeAdvance = previousAdvance;
      endMisses = 0;
    }
  };
  if (!protectedPlay && !opts.live) opts.onEpisodeListMiss?.((waiting, issue) => {
    if (!isCurrentSource() || withdrawn || !sessionProgressAdmission() || episodeAdvance !== "requested" ||
        vid.srcObject || vid.mediaKeys || !controller || interruptedEnd?.offered) return false;
    const error = vid.error;
    if (error) {
      // Detail restores this episode's selection and listing only after keep
      // succeeds. A network error during the lookup lost its normal callback.
      const sameFailure = () => vid.error === error && transientFileFailure(error) && !vid.ended &&
        !vid.srcObject && !vid.mediaKeys && vid.currentSrc === vid.src && vid.currentSrc === new URL(url).href;
      if (!recovery || !fileRecovery || fileRecovery === opts.usenetRecovery || !sameFailure()) return false;
      // Keep the viewer's choice ahead of a pending repair. The old file
      // can resume if the episode lookup is withdrawn or finally refused.
      queueMicrotask(() => {
        if (ownsPlay() && episodeAdvance !== "requested" && sameFailure()) recovery.fail();
      });
    }
    // A brief add-on outage should not cost either an explicit choice or
    // automatic Next. Keep the current file mounted and wait out offline time.
    const automatic = bingeAdvancePending;
    const offline = networkOffline();
    const delays = issue === "limited" ? [30000, 60000] : [5000, 15000, 30000];
    const delay = waiting && !offline && (!automatic || vid.ended) ? delays[endMisses] : undefined;
    // Check at the end of discovery. The viewer can reach EOF while a
    // manual Next is in flight. Offer the new episode’s sources in that case.
    // At a real end, even an empty list must expose the next episode and
    // its retry action once the bounded retries have run out.
    // A sole source that spent its full deadline has no choices to show.
    // Keep Next available for a manual retry instead of leaving the player.
    if (vid.ended && !delay && !offline && issue !== "timeout") return false;
    if (!delay && !offline) endMisses = 0;
    episodeAdvance = vid.ended || (waiting && (offline || delay)) ? "stay" : previousAdvance;
    bingeAdvancePending = false;
    cancelWait();
    // A replay starts a fresh episode end. An extra ended event is never itself a replay.
    // Manual Next can also have crossed EOF while the listing was loading.
    const ended = vid.ended;
    if (subAbort && (ended || waiting && (offline || delay))) {
      const mount = subAbort.signal;
      const job = waitingForEpisode = new AbortController();
      mount.addEventListener("abort", cancelWait, { once:true });
      job.signal.addEventListener("abort", () => mount.removeEventListener("abort", cancelWait), { once:true });
      // Only a completed episode owns an automatic handoff.
      // Replaying it withdraws that handoff, but a fresh EOF can advance.
      const replayed = () => {
        if (job.signal.aborted || !ended || vid.ended && vid.currentTime + 0.25 >= vid.duration) return false;
        cancelWait();
        if (ownsPlay() && episodeAdvance === "stay") {
          episodeAdvance = previousAdvance;
          endMisses = 0;
          rearmEnd?.();
        }
        return true;
      };
      if (ended) for (const type of ["seeking", "seeked", "playing", "timeupdate"]) {
        vid.addEventListener(type, replayed);
        job.signal.addEventListener("abort", () => vid.removeEventListener(type, replayed), { once:true });
      }
      if (!ended) {
        // Taking control of the original episode supersedes a queued button
        // press. Do not mistake the browser's own end-of-media pause for it.
        const stayed = (event: Event) => {
          if (job.signal.aborted || vid.ended || (event.type === "pause" && vid.error)) return;
          if (event.type === "seeking" && networkReturn && !positioned && Math.abs(vid.currentTime - goal) <= 0.25) return;
          cancelManualWait();
        };
        for (const type of ["seeking", "pause"]) {
          vid.addEventListener(type, stayed);
          job.signal.addEventListener("abort", () => vid.removeEventListener(type, stayed), { once:true });
        }
      }
      if (!waiting || (!delay && !offline)) {
        controller.toast("No playable sources for that episode yet. Try again.");
        return true;
      }
      const retry = () => {
        if (job.signal.aborted || replayed()) return;
        // A timed retry can coincide with a replacement file opening. Keep
        // its resume valid until the seek lands, then honour the queued pick.
        if (networkReturn && !positioned && !vid.ended && !vid.error && !refused) {
          const landed = () => {
            if (positioned || vid.ended) retry();
          };
          for (const type of ["seeked", "playing", "timeupdate", "ended"]) {
            vid.addEventListener(type, landed);
            job.signal.addEventListener("abort", () => vid.removeEventListener(type, landed), { once:true });
          }
          return;
        }
        cancelWait();
        // Re-enter through the same gate as a button. An EOF was already
        // consumed and a newer drawer choice must not be replaced by it.
        if (mount.aborted || !ownsPlay() || episodeAdvance !== "stay") return;
        episodeAdvance = previousAdvance;
        if (!waiting.current() || (automatic && (!vid.ended || opts.upNext?.automatic() === false))) {
          endMisses = 0;
          return;
        }
        bingeAdvancePending = automatic;
        advanceTo(waiting.start, true, true);
      };
      if (delay) {
        endMisses++;
        const timer = setTimeout(() => networkOffline() ? whenOnline(job.signal, retry) : retry(), delay);
        job.signal.addEventListener("abort", () => clearTimeout(timer), { once:true });
        controller.toast("Waiting for the next episode. Retrying shortly.");
      } else {
        whenOnline(job.signal, retry);
        controller.toast("Offline. This episode will start when you reconnect.");
      }
    } else controller.toast("No playable sources for that episode yet. Try again.");
    return true;
  });
  const advanceTo = (start: () => void, navigation = false, retry = false) => {
    if ((!ownsPlay() || episodeAdvance === "requested") && !(navigation && changingEpisode())) return;
    if (!episode && guard && requiredHeight !== null && playedHeight === null) return guard.choose();
    if (guard?.language && !liveAudio &&
        !matchesAudio(vid, guard.language, guard.allowUnknownAudio)) guard.audioChanged();
    // A second choice replaces a queued retry. Its temporary hold was never a
    // request to stay here, so keep the viewer's original autoplay decision.
    if (!waitingForEpisode && episodeAdvance !== "requested") previousAdvance = episodeAdvance;
    cancelWait();
    if (!retry) endMisses = 0;
    // Detail retires this selection as soon as the new episode is requested.
    // Save the settled clock while this viewer and file still own it.
    saveBeforeEpisode?.();
    episodeAdvance = "requested";
    temporary.cancel();
    start();
  };
  const nextEpisode = opts.onNextEpisode ? () => {
    if ((!ownsPlay() && !changingEpisode()) ||
        (!bingeAdvancePending && browse?.acceptNextPress?.() === false)) return;
    advanceTo(() => opts.onNextEpisode?.(), true);
  } : undefined;
  const n = opts.subtitleEpisode?.episode;
  const season = !opts.privatePlayback && item && browse?.seasonFiles && n !== undefined &&
    browse.episode?.id === item.resumeId && browse.episode?.episode === n &&
    browse.episode.season === opts.subtitleEpisode?.season && browse.seasonFiles.season === browse.episode.season &&
    browse.seasonFiles.matches(item, n) ? browse.seasonFiles : undefined;
  const seasonCurrent = () => !!season && !!item && n !== undefined && ownsPlay() &&
    episodeAdvance !== "requested" && season.matches(item, n);
  let seasonTrack: TextTrack | undefined;
  let seasonFile: OwnSubtitleFile | undefined;
  // Only a clear, browser-loaded MediaSource rendition can opt in. Leave every direct URL,
  // native playlist, trailer, protected player and live channel on its normal presentation path.
  const animationRoute = !protectedPlay && item && (item.type === "movie" || item.type === "series") &&
    !opts.live && opts.sourcePresentation && guard && isHls(url) && /^https:\/\//i.test(url) && opts.animationEligible?.(url);
  let clearStream: Hls | null = null;
  let episodeManifest: Hls | null = null;
  let attachedPicture = "";
  const file = item && !opts.live && !isLiveType(item.type) && !/\.(?:m3u8|mpd)(?:[?#]|$)/i.test(url)
    ? opts.momentSource?.(url) : null;
  // Bookmarking a time does not authorise a picture. Require the same clear transport
  // as a receiver on every use, plus the exact file when the source is on demand.
  const playlist = isHls(url);
  const channel = opts.live || (item && isLiveType(item.type));
  const capture = !protectedPlay && guard && opts.receiverEligible && (file || channel || playlist);
  const clearPicture = () => ownsPlay() && credited() && playedHeight !== null &&
    !!opts.receiverEligible?.(url) && (!file || file.current());
  const initialSource = sourceGen === initialSkipSource;
  let scenes: CreditScenes | undefined;
  const recording = opts.liveRecording && initialSource && capture && playlist && opts.viewerSelectedSource &&
    !opts.privatePlayback ? new AbortController() : undefined;
  let recordingPicture = "";
  let timingPending = initialSource && opts.skipTimingPending === true;
  let protectedUntil = timingPending ? Infinity : 0;
  let maySkipScene: ((start: number, end: number, preview?: boolean) => boolean) | undefined;
  let refreshTiming: ((force: boolean) => SkipSegment[] | undefined) | undefined;
  let motion: { time: number; at: number } | undefined;
  const captureEnd = () => {
    if (!initialSource || !playedHeight || !motion || Date.now() - motion.at > 2000 || Date.now() < motion.at ||
        vid.currentTime < motion.time || vid.currentTime - motion.time > 1 || !ownsPlay() || !guard?.automatic() ||
        document.hidden || document.pictureInPictureElement || host.classList.contains("pl-mini") ||
        !browserOnline() || !opts.upNext?.automatic() || !opts.upNext.read()?.countdown || !opts.onPreparedFailure ||
        vid.ended || vid.seeking || fileAccessDenied(vid.error) || (vid.error?.code !== 2 && vid.error?.code !== 3) ||
        !closingEpisode(vid.currentTime, vid.duration)) return;
    refreshTiming?.(true);
    if (vid.currentTime >= protectedUntil) return opts.onPreparedFailure(episodeVideo?.readyAfterFailure() === true);
  };
  const readyAfterFailure = () => {
    const end = interruptedEnd;
    if (!end?.offered || !closingEpisode(end.position, end.duration) || !ownsPlay() ||
        !guard?.automatic() || episodeAdvance !== "ready" || !nextEpisode ||
        document.hidden || !browserOnline() || host.classList.contains("pl-mini") || !opts.upNext?.automatic() ||
        !opts.upNext.read()?.countdown || vid.seeking || vid.ended || !vid.error || fileAccessDenied(vid.error)) return false;
    // A failed return need not know its duration. Only an unplayed mount
    // can carry the original file's motion, story and exact listing proof.
    if (!initialSource) return !playedHeight && !vid.srcObject && !vid.mediaKeys &&
      vid.currentSrc === vid.src && vid.currentSrc === new URL(url).href &&
      (vid.error.code === 2 || vid.error.code === 3 || vid.error.code === 4) && end.ready?.() === true;
    if (!playedHeight || (vid.error.code !== 2 && vid.error.code !== 3) ||
        !closingEpisode(end.position, vid.duration) || vid.duration !== end.duration) return false;
    refreshTiming?.(true);
    return end.position >= protectedUntil && (episodeVideo?.readyAfterFailure() === true || end.ready?.() === true);
  };
  // Title-page Resume has no requiredStart. Pin this viewer's played id
  // before the first request so a failed range or a zero tick cannot erase it.
  const firstFile = initialSource && !channel && !protectedPlay && !opts.providerBound && !opts.episodeStart &&
    start === undefined && guard && fileRecovery && !playlist && ownsPlay();
  // Read the local starting point once. Never restart the 30-second window
  // or turn a deliberate link, Next, or a recovery offset into a new Resume.
  // A Home press supplies both the initial time and a required time. A
  // shared link or a manual file change supplies just one of those.
  const card = start !== undefined && start > 0 && sessionStartSeconds === start;
  if (initialSource && !channel && !protectedPlay && !opts.providerBound && !opts.privatePlayback &&
      opts.episodeStart !== "next" && (card || start === undefined && sessionStartSeconds === null) &&
      sessionProgressAdmission.confirmedPosition) {
    pendingSpot = { read: sessionProgressAdmission.confirmedPosition, from: card ? start : 0, stay: false };
  }
  const question = pendingSpot;
  const localSpot = (firstFile || initialSource && question) && item && sessionStartSeconds === null
    ? cwPosition(item.resumeId ?? item.id) : 0;
  if (Number.isFinite(localSpot) && localSpot > 5) {
    localOpening = localSpot;
    if (question) question.from = localSpot;
  }
  const opening = firstFile || question ? { time: sessionStartSeconds ?? localOpening, confirmed: false } : undefined;
  if (opening) {
    const landed = () => {
      if (opening.time !== undefined && !vid.error && !vid.seeking && vid.readyState > 0 &&
          // A delayed account seek can report its target and then a stale
          // clock. Wait for movement before allowing ordinary ticks again.
          vid.currentTime >= opening.time + (opening.confirmed ? 0.25 : -0.25)) opening.time = undefined;
    };
    vid.addEventListener("seeked", landed);
    vid.addEventListener("timeupdate", landed);
    if (question && subAbort) {
      const stay = () => { question.stay = true; };
      const listen = { capture: true, once: true, signal: subAbort.signal };
      host.addEventListener("pointerdown", stay, listen);
      host.addEventListener("click", stay, listen);
      document.addEventListener("keydown", stay, listen);
      // Headset controls can pause the media without any DOM input. A failed
      // element also pauses during handoff and still needs its original spot.
      vid.addEventListener("pause", () => {
        if (ownsPlay() && vid.readyState >= 1 && !vid.ended && !vid.error) stay();
      }, { signal: subAbort.signal });
      const resume = () => {
        if (question !== pendingSpot || !positioned || !ownsPlay() || vid.error || vid.ended || vid.seeking || vid.readyState < 1) return;
        const pos = question.read();
        if (pos === undefined) return;
        pendingSpot = undefined;
        if (!Number.isFinite(pos) || pos <= 5 || pos <= vid.currentTime ||
            (progressSeek?.time !== undefined && progressSeek.current() &&
              Math.abs(vid.currentTime - progressSeek.time) <= 0.25)) return;
        if (question.stay || vid.currentTime - question.from > 30) {
          lateSpot = pos;
          return;
        }
        // Guard against stale ticks and a decoder that cannot reach the spot.
        opening.confirmed = true;
        opening.time = localOpening = pos;
        if (pos >= vid.duration - START_END_MARGIN_SECONDS) return;
        try {
          vid.currentTime = pos;
          if (episodeChain) episodeChain.start = pos;
        } catch { /* Preserve the saved position until a viewer seek or catch-up. */ }
      };
      window.addEventListener?.("vortx:playback-viewer-checked", resume, { signal: subAbort.signal });
      vid.addEventListener("loadedmetadata", resume);
      vid.addEventListener("timeupdate", resume);
    }
  }
  const recovery = !protectedPlay && !opts.live && !isHls(url) && opts.item && guard && (fileRecovery || episodeChain) && subAbort
    ? wireFileRecovery(host, vid, ownsPlay, opts.item, guard, fileRecovery, subAbort.signal, () => positioned ? opening?.time : goal,
      captureEnd, () => !!waitingForEpisode && !vid.ended, networkReturn) : undefined;
  const liveStation = opts.liveChannel && opts.live && item && isLiveType(item.type) && item.id === item.resumeId &&
    !opts.subtitleEpisode && !opts.onNextEpisode && opts.startSeconds === undefined;
  const livePanel = liveStation && initialSource && !protectedPlay && !opts.privatePlayback && opts.livePanel
    ? () => !dismissLower && episodeAdvance !== "requested" && ownsPlay() && !vid.srcObject && !vid.mediaKeys &&
        !vid.error && !vid.ended && item === opts.item && item.id === replayId && item.resumeId === replayEpisode &&
        (hls ? hls.media === vid && hls.url === url && hls.latestLevelDetails?.live !== false &&
          !!attachedPicture && vid.src === attachedPicture && (!vid.currentSrc || vid.currentSrc === attachedPicture)
          : vid.src === url && (!vid.currentSrc || vid.currentSrc === url))
      ? opts.livePanel?.(url) : undefined
    : undefined;
  const timeSink = liveStation && initialSource && !protectedPlay && !opts.privatePlayback && opts.liveWatchTime;
  let timeDenied = false;
  if (timeSink && subAbort) {
    measureLiveTime(vid, subAbort.signal, () => !timeDenied && ownsPlay() && !vid.srcObject && !vid.mediaKeys &&
      !vid.error && !vid.ended && item === opts.item && item.id === replayId && item.resumeId === replayEpisode && (hls
        ? hls.media === vid && hls.url === url && hls.latestLevelDetails?.live === true &&
          !!attachedPicture && vid.src === attachedPicture && (!vid.currentSrc || vid.currentSrc === attachedPicture)
        : vid.src === new URL(url).href && vid.currentSrc === vid.src && vid.duration === Infinity), timeSink);
  }
  const localTitle = !protectedPlay && !opts.providerBound && !opts.privatePlayback && !channel && !!replayId &&
      (replayType === "movie" || (replayType === "series" && !!replayEpisode && replayEpisode !== replayId));
  const progressSeek: ProgressSeek | undefined = localTitle && (!playlist || question || lateSpot !== undefined) ? {
    current: () => !vid.srcObject && !vid.mediaKeys && !!vid.src && vid.currentSrc === vid.src &&
      (playlist && hls ? hls.media === vid && hls.url === url && attachedPicture === vid.src :
        vid.src === new URL(url, globalThis.location?.href).href),
  } : undefined;
  controller = mountControls(host, vid, {
    title,
    sameViewer: opts.item && !opts.privatePlayback && !opts.live && !opts.providerBound
      ? () => isCurrentSource() && sessionProgressAdmission() : undefined,
    dismissAdvisory: () => !!dismissAdvisory?.(),
    display: browse && item && !channel && !opts.privatePlayback && replayId && (replayType === "movie" ||
      (replayType === "series" && replayEpisode && replayEpisode !== replayId)) ? {
      id: replayId, type: replayType, dock: !!browse.allowMiniPlayer,
      current: () => ownsPlay() && positioned && credited() && !dismissLower && episodeAdvance !== "requested" &&
        !nativePlaybackOwned() && item === opts.item && item.id === replayId && item.type === replayType &&
        item.resumeId === replayEpisode && browse.item.id === replayId && browse.item.type === replayType &&
        (replayType !== "series" || browse.episode?.id === replayEpisode) && browse.current() &&
        !!vid.src && vid.currentSrc === vid.src && (hls ? hls.media === vid && hls.url === url && hls.latestLevelDetails?.live === false
          : vid.src === new URL(url, globalThis.location?.href).href),
      suspendNext: () => episodeVideo?.cancel(),
      close: () => { if (controller?.video === vid) close(); },
    } : undefined,
    watchTogether: localTitle,
    scene: localTitle ? {
      identity: [replayType, replayId, replayEpisode ?? replayId, opts.subtitleEpisode?.season ?? null,
        opts.subtitleEpisode?.episode ?? null, file?.identity ?? null, url],
      maySkip: (start, end) => maySkipScene?.(start, end) === true,
    } : undefined,
    replay: item && replayId && !channel && (replayType === "movie" || replayType === "series") ? {
      captions: temporary,
      rewind: !protectedPlay && !opts.privatePlayback ? trackOwner : null,
      current: () => ownsPlay() && positioned && credited() && episodeAdvance !== "requested" && !dismissLower &&
        item === opts.item && item.id === replayId && item.resumeId === replayEpisode && item.type === replayType &&
        !opts.live && !vid.srcObject && opts.replayEligible?.(url) !== false && (hls ? hls.media === vid && hls.url === url && hls.latestLevelDetails?.live === false :
          vid.src === url && (!vid.currentSrc || vid.currentSrc === url)),
    } : undefined,
    privatePlayback: opts.privatePlayback,
    protectedPlayback: protectedPlay,
    offlineSource: capture && file && item && !channel && !playlist && !opts.privatePlayback ? {
      url, title: item.name + (opts.subtitleEpisode ? ` · S${opts.subtitleEpisode.season} E${opts.subtitleEpisode.episode}` : ""),
      current: () => !dismissLower && episodeAdvance !== "requested" && !hls && clearPicture() &&
        opts.replayEligible?.(url) === true,
    } : undefined,
    canAdjustPicture: !protectedPlay && item && !channel && (item.type === "movie" || item.type === "series") ?
      () => ownsPlay() && positioned && credited() && !dismissLower && episodeAdvance !== "requested" &&
        (!file || file.current()) && (playlist ? !!clearStream && clearStream === hls && attachedPicture === vid.src &&
          clearFrameRendition(clearStream, vid) : vid.src === new URL(url, globalThis.location?.href).href) : undefined,
    canPreviewFrame: capture && file ? clearPicture : undefined,
    canPreviewRange: (start, end) => maySkipScene?.(start, end, true) === true,
    canSaveFrame: capture ? () => {
      if (playlist) return !!clearStream && clearStream === hls && !!attachedPicture && vid.src === attachedPicture &&
        clearPicture() && clearFrameRendition(clearStream, vid);
      const address = new URL(url);
      return /^https?:$/.test(address.protocol) && !/\.(?:m3u8|mpd)$/i.test(address.pathname) &&
        vid.src === address.href && (address.origin === location.origin || vid.crossOrigin != null) && clearPicture();
    } : undefined,
    momentSource: file && item ? {
      url, preview: capture ? file.preview : undefined,
      identity: [item.type, item.id, item.resumeId ?? item.id, opts.subtitleEpisode?.season ?? null,
        opts.subtitleEpisode?.episode ?? null, file.identity],
      current: () => ownsPlay() && credited() && playedHeight !== null && file.current(),
    } : undefined,
    canSeek: ownsPlay,
    shortcutsAllowed: () => !dismissLower && episodeAdvance !== "requested",
    onResumeFailedSource: recovery?.resume,
    onPauseFailedSource: recovery ? () => {
      if (question && ownsPlay()) question.stay = true;
      recovery.pause();
      cancelManualWait();
    } : undefined,
    reconnectPaused: recovery?.paused,
    onReconnectSkip: recovery ? delta => {
      const moved = recovery.skip(delta);
      if (moved) {
        if (question && ownsPlay()) question.stay = true;
        keptSpot = localOpening = undefined;
        cancelManualWait();
      }
      return moved;
    } : undefined,
    // Only a deliberate control movement can retarget an outstanding repair
    // seek. A decoder clamp or an unsolicited seeked event still has to match.
    onViewerSeek: progressSeek || recovery || drawerResume || question || (automaticRetry && start !== undefined) ? time => {
      if (ownsPlay()) localOpening = undefined;
      recovery?.viewerSeek(time);
      if (ownsPlay() && Number.isFinite(time) && time >= 0 && time < vid.duration) {
        if (question) question.stay = true;
        if (opening?.time !== undefined) {
          opening.confirmed = false;
          opening.time = time;
        }
        if (progressSeek && !vid.error) progressSeek.time = time;
      }
      if (vid.error) { keptSpot = undefined; cancelManualWait(); }
      if ((!positioned || missedResume) && !refused && ownsPlay() && Number.isFinite(time) && time >= 0 &&
          (time < vid.duration || (drawerResume && !Number.isFinite(vid.duration)))) {
        if (missedResume) {
          manualAfterMiss = time;
          if (positioned) return;
        }
        goal = time;
        if (drawerResume) viewerPosition = true;
        if (interruptedEnd && !interruptedEnd.offered) {
          if (closingEpisode(time, vid.duration)) interruptedEnd.position = time;
          else interruptedEnd = undefined;
        }
        if (episodeChain) episodeChain.start = time;
      }
    } : undefined,
    onAutomaticSeek: drawerResume ? time => { automaticSeek = time; } : undefined,
    receiverSource: !protectedPlay && opts.receiverEligible && guard ? {
      url, current: () => ownsPlay() && credited() && playedHeight !== null && !!opts.receiverEligible?.(url),
    } : undefined,
    animationSource: animationRoute ? () => clearStream && clearStream === hls && !dismissLower &&
      playedHeight !== null && credited() && ownsPlay() ? clearStream : null : undefined,
    onShowSources: opts.onShowSources ? () => ownsPlay() && !!opts.onShowSources?.(
      opts.privatePlayback && vid.readyState > 0 && !vid.seeking && Number.isFinite(vid.currentTime) &&
        vid.currentTime >= 0 && vid.currentTime < vid.duration - START_END_MARGIN_SECONDS ? vid.currentTime : undefined,
    ) : undefined,
    onRetryEpisode: !channel && !opts.privatePlayback && !protectedPlay && item?.type === "series" && opts.onRetryEpisode ? () => {
      if (!ownsPlay() || episodeAdvance === "requested") return false;
      const stoppedAt = interruptedEnd?.offered ? interruptedEnd.position : undefined;
      if (stoppedAt === undefined && (!vid.ended || vid.error || vid.seeking ||
          !(vid.currentTime > 0 && vid.currentTime + 0.25 < vid.duration) || !Number.isFinite(vid.duration))) return false;
      const previous = episodeAdvance;
      episodeAdvance = "requested";
      if (opts.onRetryEpisode?.(stoppedAt ?? vid.currentTime, undefined, () => {
        if (!ownsPlay() || episodeAdvance !== "requested") return;
        episodeAdvance = previous;
        controller?.atEpisodeFailure?.(true);
      })) return true;
      if (ownsPlay()) episodeAdvance = previous;
      return false;
    } : undefined,
    browse: browse ? { ...browse, changingEpisode, play: video => advanceTo(() => browse.play(video), true) } : undefined,
    address: url,
    sourcePresentation: () => ownsPlay() ? opts.sourcePresentation?.(url) ?? null : null,
    skipStep: getSettings().skipStep,
    titleSkip: !channel && !opts.privatePlayback ? titleSkipTarget(item, browse) : undefined,
    skipSegments: initialSource && !timingPending ? opts.skipSegments ?? [] : [],
    refreshSkipTiming: force => refreshTiming?.(force),
    creditScenes: browse && !opts.privatePlayback ? () => scenes : undefined,
    hasNextEpisode: !!opts.onNextEpisode,
    onNextEpisode: nextEpisode,
    systemNextDuringWait: recovery?.canAdvance,
    systemNextAllowed: localTitle && item?.type === "series" && nextEpisode && opts.systemNextAllowed ? confirm =>
      ownsPlay() && !refused && !dismissLower && episodeAdvance !== "requested" && !nativePlaybackOwned() &&
      ((credited() && (requiredHeight === null || playedHeight !== null)) ||
        (!playedHeight && !!vid.error && recovery?.canAdvance() === true)) &&
      (!guard?.language || (liveAudio && playedHeight !== null) ||
        matchesAudio(vid, guard.language, guard.allowUnknownAudio)) && !!vid.src && vid.currentSrc === vid.src &&
      (hls ? clearStream === hls && hls.media === vid && hls.url === url && hls.latestLevelDetails?.live === false
        : vid.src === new URL(url, globalThis.location?.href).href) && opts.systemNextAllowed?.(url, confirm) === true : undefined,
    upNext: !channel && !opts.privatePlayback && opts.item?.type === "series" && opts.upNext && nextEpisode ? {
      ...opts.upNext,
      read: () => {
        const card = opts.upNext?.read() ?? null;
        if (card && ownsPlay()) hadUpNextCard = true;
        return card;
      },
      choose: () => advanceTo(() => opts.upNext?.choose()),
    } : undefined,
    autoAdvance: opts.item && nextEpisode ? {
      status: () => ownsPlay() && (interruptedEnd?.offered || vid.currentTime >= protectedUntil ||
        (vid.ended && vid.currentTime + 0.25 < vid.duration)) ? episodeAdvance : null,
      interrupted: () => interruptedEnd?.offered ? interruptedEnd : undefined,
      readyAfterFailure,
      afterFailure: () => {
        if (!readyAfterFailure()) return;
        controller?.atEpisodeEnd(() => {
          if (!readyAfterFailure()) return;
          bingeAdvancePending = true;
          nextEpisode();
        });
      },
      staying: () => ownsPlay() && episodeAdvance === "stay",
      stay: keepWarm => {
        if (ownsPlay() && episodeAdvance !== "requested") {
          cancelWait();
          episodeAdvance = "stay";
          if (!keepWarm) episodeVideo?.cancel();
        }
      },
    } : undefined,
    onTryNextSource: !protectedPlay && (hasNext || guard) ? () => { if (ownsPlay()) advanceSource(host, "manual"); } : undefined,
    autoSkipMemory: sessionAutoSkipMemory,
    speedMemory: sessionSpeed,
    nightMemory: sessionNight,
    live: opts.live || isLiveType(opts.item?.type),
    livePanel,
    canDelayAudio: livePanel ? () => !!clearStream && clearStream === hls && clearStream.latestLevelDetails?.live === true &&
      vid.currentSrc === attachedPicture && clearFrameRendition(clearStream, vid) : undefined,
    liveRecording: liveStation && recording && opts.liveRecording ? { ...opts.liveRecording, url, signal: recording.signal,
        current: () => ownsPlay() && !dismissLower && episodeAdvance !== "requested" &&
          !!opts.receiverEligible?.(url) && !!opts.liveRecording?.current(),
        clear: () => !!recordingPicture && recordingPicture === vid.src && clearPicture() } : undefined,
    liveProgramme: opts.liveProgramme && opts.live && item && isLiveType(item.type) && item.id === item.resumeId &&
      !opts.subtitleEpisode && !opts.onNextEpisode && opts.startSeconds === undefined && isHls(url) && /^https:\/\//i.test(url)
      ? now => !dismissLower && episodeAdvance !== "requested" && ownsPlay() &&
          (hls ? hls.media === vid && hls.url === url : vid.src === url && (!vid.currentSrc || vid.currentSrc === url))
          ? opts.liveProgramme?.(url, now) : undefined
      : undefined,
    liveChannel: liveStation
      ? step => !dismissLower && episodeAdvance !== "requested" && ownsPlay() ? opts.liveChannel?.(step) : undefined
      : undefined,
    liveAlternatives: !protectedPlay && liveStation && opts.liveAlternatives
      ? () => !dismissLower && episodeAdvance !== "requested" && ownsPlay() ? opts.liveAlternatives?.() ?? [] : []
      : undefined,
    onSelectSubtitle: selectSubtitle,
    canReadAloud: !protectedPlay && !opts.privatePlayback && !opts.providerBound && !channel &&
      (replayType === "movie" || replayType === "series") ? track =>
      ownsPlay() && positioned && credited() && !dismissLower && episodeAdvance !== "requested" &&
      !nativePlaybackOwned() && item === opts.item && item?.id === replayId && item?.resumeId === replayEpisode &&
      !host.classList.contains("pl-mini") && manualSubtitle === track && !temporary.borrowedTrack() &&
      !!ownTrackElements.get(vid)?.some(element => element.track === track && element.readyState !== 3 &&
        subtitleBlobs.includes(element.src)) : undefined,
    onSeasonPreferencesChanged: season ? () => {
      if (!seasonTrack || !seasonCurrent()) return;
      if (manualSubtitle === seasonTrack && trackSettings().subtitlesMode === "off") selectSubtitle(null);
      else refreshEmbedded();
    } : undefined,
    onSeasonFilesChanged: season ? episodes => { if (n !== undefined && episodes.includes(n)) updateSeasonFile(); } : undefined,
    onRemoveSubtitle: track => {
      if (!ownsPlay() || !selectableSubtitleTracks(vid).includes(track)) return false;
      const session = liveSubtitleTiming();
      const elements = ownTrackElements.get(vid) ?? [];
      const element = elements.find(e => e.track === track);
      const sub = sourceAppSubtitles.find(s => s.track === track);
      if (!session || !element || !sub || !session.ownFiles.some(file => file.key === sub.key)) return false;
      const skip = track === seasonTrack;
      if (skip) seasonTrack = seasonFile = undefined;
      for (const removed of session.pendingReads) removed.add(sub.key);
      subtitleTiming = { ...session, ownFiles: session.ownFiles.filter(file => file.key !== sub.key),
        ...(skip ? { skippedSeasonFile: sub.key, seasonFileKey: undefined } : {}) };
      if (manualSubtitle === track || track.mode === "showing" ||
          (session.choice?.kind === "app" && session.choice.key === sub.key)) {
        selectSubtitle(selectableSubtitleTracks(vid).find(t => t !== track && t.mode === "showing") ?? null);
      }
      sourceAppSubtitles = sourceAppSubtitles.filter(s => s !== sub);
      ownTrackElements.set(vid, elements.filter(e => e !== element));
      const url = element.src;
      element.remove();
      subtitleBlobs = subtitleBlobs.filter(blob => blob !== url);
      URL.revokeObjectURL(url);
      controller?.refreshSubtitles();
      return true;
    },
    audioMenu: audio.menu,
    subtitleMenu: () => {
      if (!ownsPlay()) return { tracks: [], reason: "" };
      const settings = trackSettings();
      const tracks = keepingPreferredSubtitleLanguages(selectableSubtitleTracks(vid), settings.subtitleLang,
        settings.subOnlyPreferred, track => track.language, settings.subtitleFallbackLang,
        track => track.mode === "showing" || forcedCaption(track) || needsMemberChoice.has(track) ||
          sourceAppSubtitles.some(sub => sub.track === track && sub.key.startsWith(SUBTITLE_KEY_PREFIXES.file)));
      const active = tracks.find(track => track.mode === "showing") ?? null;
      let reason = active && active === temporary.borrowedTrack() ? "Temporary subtitles" :
        active === explainedTrack ? subtitleReason : active ? "Browser choice" : "Subtitles off";
      if (!active && manualSubtitle === undefined && restoreChoice?.kind !== "off" && tracks.some(t => needsMemberChoice.has(t)) &&
          !(restoreChoice?.kind === "app" && restoreChoice.archive && restoreChoice.manual)) {
        reason = "Choose a subtitle file below";
      }
      if (unlistedSubtitles) reason += `. ${unlistedSubtitles} more not shown`;
      const matches = new Map(tracks.map(track => {
        const sub = sourceAppSubtitles.find(item => item.track === track);
        const local = !!sub?.key.startsWith(SUBTITLE_KEY_PREFIXES.file);
        const origin = !sub ? "Embedded" : local ? "Your file" : streamTracks.has(track) ? "This source" :
          (sub.sourceNumber ? "Add-on " + sub.sourceNumber : "Add-on") + (sub.archive ? " · ZIP" : "");
        const streamSlot = sub?.index !== undefined && sub.index < 0 ? -1 - sub.index : undefined;
        return [track, { origin, local, streamSlot, language: subtitleLanguage(track.language, track.label),
          forced: forcedCaption(track), sdh: isSDH(track),
          endSeconds: originalEnds.get(track) }] as const;
      }));
      const offered = streamFiles().flatMap(file =>
        [...streamTracks.values()].some(row => row.url === file.url) ? [] : [{
          slot: file.slot, label: file.label || file.lang.toUpperCase(),
          loading: pendingStream?.url === file.url && pendingStream.selection === subtitleSelection,
          choose: () => chooseStreamFile(file, file.slot),
        }]);
      return { tracks, reason, matches, series: temporary.borrowedTrack() ? undefined : seriesActions(active), offered };
    },
    // A file picked or dropped on this source is read for the play session; it joins whichever source is
    // current when the read ends, and is dropped if the title ended meanwhile.
    onSubtitleFile: (file) => {
      if (ownsPlay()) { keepSource(); return addOwnSubtitleFile(file); }
    },
    // A menu can outlive its viewer even when the source has not changed.
    timing: () => (ownsPlay() ? subtitleTimingSnapshot() : null),
    onTimingAction: (action, measured) => {
      if (!ownsPlay()) return false;
      if (!measured) return subtitleTimingAction(action);
      const { duration, src, currentSrc } = vid;
      return !vid.seeking && !document.hidden && subtitleTimingAction(action,
        () => ownsPlay() && vid.src === src && vid.currentSrc === currentSrc && Object.is(vid.duration, duration));
    },
  });

  const resetMeasuredTiming = (event: Event) => {
    const session = liveSubtitleTiming();
    if (!ownsPlay() || !session?.measured || (event.type === "durationchange" && session.measured.current())) return;
    subtitleTiming = withoutMeasurement(session);
    syncSubtitleTiming(vid, "policy");
    controller?.refreshSubtitles();
  };
  for (const event of ["loadstart", "emptied", "durationchange"]) vid.addEventListener(event, resetMeasuredTiming);

  if (item && !opts.live && (item.type === "movie" || item.type === "series")) {
    let provider: SkipTimeline = { candidates: initialSource ? opts.skipSegments ?? [] : [], stories: [] };
    maySkipScene = (start, end, preview) => {
      if (timingPending || provider.incompleteStory || !ownsPlay()) return false;
      let conflict = true;
      const mounted = mountedSkipTimeline(provider, vid, spans => {
        conflict = spans.some(span => span.start < end && start < span.end &&
          (!preview || !("kind" in span) || span.kind === "credits" || span.kind === "preview"));
      });
      // A chapter may have been edited in place and no longer have a usable ending.
      return !conflict && Number.isFinite(mounted.protectedUntil);
    };
    let chapterCount = 0;
    refreshTiming = force => {
      // Browsers may append cues to an existing track without emitting an addtrack event.
      // Check only counts during normal ticks. Re-read even in-place edits at the action boundary.
      let count = 0;
      const tracks = vid.textTracks;
      for (let i = 0; i < (tracks?.length ?? 0); i++) {
        const track = tracks[i];
        if (track?.kind !== "chapters" || track.mode === "disabled") continue;
        try { count += 1 + (track.cues?.length ?? 0); } catch { /* track withdrawn */ }
      }
      if ((!force && count === chapterCount) || !ownsPlay()) return;
      chapterCount = count;
      if (force && provider.estimates && !getSettings("permissions").onlineSkipSuggestions) {
        provider = { ...provider, estimates: undefined };
      }
      const timing = mountedSkipTimeline(provider, vid);
      scenes = timing.scenes;
      protectedUntil = timingPending ? Infinity : timing.protectedUntil;
      return timingPending ? timing.segments.map(segment => {
        if (segment.kind === "intro") return { ...segment, manualOnly: true, introLeadFloor: segment.start };
        return { ...segment, manualOnly: true };
      }) : timing.segments;
    };
    const updateTiming = () => {
      const segments = refreshTiming?.(true);
      if (segments) controller?.setSkipSegments(segments);
    };
    if (initialSource && subAbort) {
      // A quick re-enable cannot restore withdrawn confirmation. Keep all scene holds.
      const off = onBrowserPermissionsChange(settings => {
        if (settings.onlineSkipSuggestions || !provider.estimates) return;
        provider = { ...provider, estimates: undefined };
        queueMicrotask(updateTiming);
      });
      subAbort.signal.addEventListener("abort", off, { once: true });
    }
    if (initialSource) receiveTiming = timing => {
      if (!ownsPlay()) return;
      timingPending = false;
      const address = opts.subtitleEpisode;
      const selected = browse?.episode;
      const matches = !timing.requestedFor || (item.type === "movie" ? !address && !selected && timing.requestedFor(item.id) :
        address?.season !== undefined && address.episode !== undefined &&
        (!browse || selected?.id === item.resumeId && selected?.season === address.season && selected.episode === address.episode) &&
        timing.requestedFor(item.id, address.season, address.episode));
      provider = matches ? timing : { candidates: [], stories: [] };
      updateTiming();
    };
    vid.addEventListener("loadedmetadata", updateTiming);
    vid.addEventListener("durationchange", updateTiming);
    vid.textTracks?.addEventListener?.("addtrack", updateTiming);
    vid.textTracks?.addEventListener?.("removetrack", updateTiming);
    vid.textTracks?.addEventListener?.("change", updateTiming);
  }
  let playedSource: string | undefined;
  let playedLanguage: string | undefined;
  let sourceLanguage: (() => string | undefined) | undefined;
  let awaitingPicture = false;
  let firstAddress: string | undefined;
  const firstFrame = () => {
    if (!outcomeReported && !vid.error && acceptPicture(true)) reportOutcome(playedOutcome(vid, url));
  };
  // Collect the frame before the same timeupdate can spend a lookup or write progress.
  if (waitForPicture) {
    const lateFrame = () => {
      if (firstAddress && !outcomeReported && !vid.paused && !vid.ended && !vid.seeking &&
          vid.currentSrc === firstAddress && firstAddress === new URL(url).href) firstFrame();
    };
    vid.addEventListener("resize", lateFrame);
    vid.addEventListener("timeupdate", lateFrame);
  }
  const fileForProgress = () => {
    // Some TV browsers dispatch playing before the decoder reports its dimensions.
    if (awaitingPicture && ownsPlay() && !vid.error && !vid.paused && !vid.ended && vid.readyState >= 2 &&
        vid.videoWidth > 0 && vid.videoHeight > 0 && vid.currentSrc === new URL(url).href && acceptPicture(true)) {
      awaitingPicture = false;
      try { playedSource = opts.continueSource?.(url); } catch { /* Optional file memory. */ }
    }
    // A late track inventory or an explicit switch changes the local
    // language preference. Do not rescan a large listing on every tick.
    if (playedSource && sourceLanguage && ownsPlay() && !vid.error) {
      const language = sourceLanguage();
      if (language && language !== playedLanguage) {
        playedLanguage = language;
        try { playedSource = opts.continueSource?.(url); } catch { /* Optional file memory. */ }
      }
    }
    return playedSource;
  };
  // A sliding live window can have a finite duration. It is never a VOD
  // playhead or completion, even when the listing uses a movie or series ID.
  if (opts.item) {
    const resumed = (confirmingPause = false) => {
      // Keep an unreachable saved spot until playback catches up or a
      // deliberate replacement seek actually lands on this media element.
      if (missedResume && !vid.error && !vid.seeking) {
        if (vid.currentTime >= (keptSpot ?? goal) || (manualAfterMiss !== undefined && Math.abs(vid.currentTime - manualAfterMiss) <= 1)) {
          missedResume = false;
          keptSpot = undefined;
        }
        manualAfterMiss = undefined;
      }
      if (lateSpot !== undefined && !vid.ended) {
        const landed = progressSeek?.time !== undefined && progressSeek.current() &&
          Math.abs(vid.currentTime - progressSeek.time) <= 0.25;
        // A confirmed pause has its own timestamp. Let the store compare it with
        // the account record even when the other device is further into the file.
        if (!landed && vid.currentTime < lateSpot && !confirmingPause) return false;
        if (!vid.seeking && !vid.error && vid.readyState >= 2) lateSpot = undefined;
      }
      return (opening?.time === undefined && !missedResume) || vid.ended;
    };
    if (!opts.episodeStart) wireResume(vid, channel || opts.providerBound ? undefined : opts.item, ownsPlay,
      source.prepared, start !== undefined, opening);
    if (!channel && !opts.providerBound && !opts.privatePlayback) controller.finishOnClose = wireProgress(vid, opts.item, ownsPlay,
      confirmingPause => resumed(confirmingPause) && !interruptedEnd?.offered && credited() &&
        (!guard || (playedHeight === null ? requiredHeight === null : acceptPicture(true))),
      () => {
        refreshTiming?.(true);
        return vid.currentTime < protectedUntil;
      }, sessionProgressAdmission.movieEnd ?? null, fileForProgress,
      time => { motion = time === undefined ? undefined : { time, at: Date.now() }; }, progressSeek,
      (reset, save) => { rearmEnd = reset; saveBeforeEpisode = save; }, opts.nextAfterFinish);
  }
  wireKeyboard(host, vid, selectSubtitle, ownsPlay, changingEpisode, nextEpisode);
  wireMobileAudio(vid, ownsPlay);
  wireAudioFailure(host, vid, ownsPlay);
  wireNextEpisodePreparation(vid, opts, () => !host.classList.contains("pl-mini") && episodeAdvance === "ready" && credited() && ownsPlay());
  const readNext = opts.onPreloadNextEpisode;
  if (readNext && opts.onNextEpisode && opts.item?.type === "series" && !opts.live && !protectedPlay) {
    const pending = new PreparedEpisodeVideo();
    episodeVideo = pending;
    let presented = false;
    vid.addEventListener("playing", () => { presented = true; }, { once: true });
    const allowed = () => !host.classList.contains("pl-mini") && episodeVideo === pending && episodeAdvance === "ready" && credited() && ownsPlay();
    const prepareVideo = () => {
      // A queued tick after a media error must not retire an already
      // answered preload. The failure countdown has its own live guards.
      if (!presented || vid.error || episodeVideo !== pending || episodeAdvance !== "ready") return;
      // Some browsers announce playback before they know the picture size. Only
      // fill that missing evidence, without reporting a second source start.
      if (guard && playedHeight === null && (vid.paused || vid.ended || vid.seeking || vid.error ||
          !vid.videoWidth || !vid.videoHeight || !allowed() || !acceptPicture(true) || playedHeight === null)) return;
      void pending.tick(vid, allowed, readNext);
    };
    vid.addEventListener("resize", prepareVideo);
    vid.addEventListener("timeupdate", prepareVideo);
  }
  let openingRead: AbortController | undefined;
  let playlistFailed = false;
  if (!protectedPlay) wireStallHop(host, vid, opts, () => !playlistFailed && ownsPlay(), recovery,
    !!guard?.copies || (!!waitForPicture && (requiredHeight !== null || start !== undefined || !!episodeChain)),
    () => !!openingRead);
  const trailer = opts.trailer && !opts.item && !opts.live && !protectedPlay;
  let offerTrailer: ReturnType<typeof trailerOffer> | undefined;
  if (trailer && subAbort) {
    const { signal } = subAbort;
    const choice = opts.trailerChoice;
    if (choice && !opts.privatePlayback && !opts.providerBound) {
      const admitted = () => sessionProgressAdmission() && !activeProfile().kids && !activeProfile().restricted &&
        !nativePlaybackOwned() && choice.current();
      const current = () => ownsPlay() && admitted() && vid.src === url && (!vid.currentSrc || vid.currentSrc === url);
      offerTrailer = trailerOffer(host, vid, choice.id, current, signal, frame => {
        const token = playToken;
        sourceGen++;
        teardownMedia(host);
        if (token !== playToken) return;
        if (!admitted()) return close();
        const lifetime = subAbort = new AbortController();
        host.innerHTML = '<div class="trailer-overlay"><button type="button" class="back trailer-close">Close</button></div>';
        const overlay = host.querySelector<HTMLElement>(".trailer-overlay")!;
        const back = overlay.querySelector<HTMLButtonElement>("button")!;
        const leave = () => { if (token === playToken && !lifetime.signal.aborted) close(); };
        const verify = () => { if (!admitted()) leave(); };
        const events = ["storage", "vortx:profile-changed", "vortx:addons-changed"];
        for (const event of events) window.addEventListener(event, verify);
        window.addEventListener("pagehide", leave);
        lifetime.signal.addEventListener("abort", () => {
          for (const event of events) window.removeEventListener(event, verify);
          window.removeEventListener("pagehide", leave);
        }, { once: true });
        const contain = (event: FocusEvent) => {
          if (!overlay.isConnected || overlay.contains(event.target as Node)) return;
          if (!admitted()) return leave();
          if ((event.target as Element | null)?.closest?.("dialog[open], .pin-prompt, .profile-picker")) return;
          back.focus({ preventScroll: true });
        };
        document.addEventListener("focusin", contain, true);
        lifetime.signal.addEventListener("abort", () => document.removeEventListener("focusin", contain, true), { once: true });
        back.addEventListener("click", leave);
        overlay.appendChild(frame);
        back.focus({ preventScroll: true });
      });
    }
    vid.addEventListener("playing", () => {
      if (signal.aborted || !ownsPlay()) return;
      const stop = watchTrailerPlayback(vid, ownsPlay, stalledAt => {
        vid.pause();
        if (ownsPlay()) controller?.toast("Trailer stopped. Press Play to try again.");
        offerTrailer?.(stalledAt);
      });
      signal.addEventListener("abort", stop, { once: true });
    }, { once: true });
  }
  // Surface a clear message when the element fails to load or decode (an expired debrid link, a 404, an
  // unsupported codec). Prefer auto-advancing to the next source; only show the terminal message when the
  // chain is exhausted. The hls.js path has its own fatal-error handler.
  // One outcome per source: a start, or a failure before it ever played (a later error is not about whether
  // the link could be loaded at all).
  let outcomeReported = false;
  const reportOutcome = (outcome: SourceOutcome) => {
    if (outcomeReported || !ownsPlay()) return;
    outcomeReported = true;
    try {
      const engine = hls, attached = vid.src;
      let retired = false;
      const ownsEpisode = () => guard?.current() === true ||
        (episodeAdvance === "requested" && guard?.changingEpisode?.() === true);
      const matches = () => isCurrentSource() && sessionProgressAdmission() && !withdrawn &&
        !vid.srcObject && !vid.mediaKeys && !!attached && vid.currentSrc === attached && vid.src === attached &&
        (!playlist || (episode && ownsEpisode() && Number.isFinite(vid.duration) && vid.duration > 0)) &&
        (engine ? engine === hls && engine === episodeManifest && engine.media === vid &&
          engine.url === url && engine.latestLevelDetails?.live === false : attached === new URL(url).href);
      const current = (explicit = false) => {
        // A manual move or a verified, already prepared next file may use the
        // picture witnessed on this mount. A failure never proves completion.
        if (!retired && matches()) return !vid.error || (explicit === true && episode && ownsEpisode());
        if (playlist) retired = true;
        return false;
      };
      // The current adaptive level can establish episode continuity. It is
      // never a fixed-file dimension for quality history or Continue Watching.
      const measured = playlist ? playedHeight !== null : outcome.kind === "played" && outcome.width && outcome.height;
      const proven = liveAudio && outcome.kind === "played" && measured && !channel && !opts.privatePlayback &&
        !protectedPlay && current();
      if (proven && episode) vid.addEventListener("emptied", () => { retired = true; }, { once: true });
      const heard = () => {
        const language = episodeAudio(vid) ?? "";
        // A replacement can lack the main track selected earlier in this
        // episode. Keep the working file and remember that explicit choice.
        if (episode && manualAudio?.language && !audio.viewerChoice()) return manualAudio.language;
        // A last-resort track is not a new series preference. A subsequent
        // deliberate switch still supplies the language actually chosen.
        const automatic = acceptedAudio !== undefined && (!acceptedAudio || !language || language === acceptedAudio);
        return automatic && !audio.viewerChoice() ? guard?.language ?? language : language;
      };
      let lastLanguage = proven ? heard() : "";
      opts.onSourceOutcome?.(url, outcome, proven ? {
        ...(playlist && { hls: true as const, width: vid.videoWidth, height: vid.videoHeight }),
        get language() {
          if (!current(true)) return "";
          if (vid.error) return manualAudio?.language ?? lastLanguage;
          lastLanguage = heard();
          return lastLanguage;
        },
        current,
      } : null);
      if (outcome.kind === "played" && opts.continueSource && !channel && !opts.privatePlayback &&
          !opts.providerBound && !protectedPlay && !isHls(url) && ownsPlay() && !vid.error &&
          vid.currentSrc === new URL(url).href) {
        sourceLanguage = () => current() ? heard() : undefined;
        playedLanguage = sourceLanguage();
        if (outcome.width && outcome.height) playedSource = opts.continueSource(url);
        else awaitingPicture = true;
      }
      if (outcome.kind === "played" && opts.advisory && item && !channel && !protectedPlay && !opts.privatePlayback &&
          ownsPlay() && !vid.paused && !vid.ended && !vid.error && vid.readyState >= 2 && vid.videoHeight > 0 && vid.videoWidth > 0) {
        dismissAdvisory = opts.advisory(host, ownsPlay, item);
      }
      if (outcome.kind === "played" && outcome.width && outcome.height && opts.onSourceMedia && !opts.live &&
          !opts.privatePlayback && !protectedPlay && ownsPlay() && vid.currentSrc === new URL(url).href) {
        // Exclude every mounted file, including a track still attaching. A stream's subtitle
        // list, local file and caption labels can never prove an embedded language.
        const attached = new Set(Array.from(vid.querySelectorAll("track"), node => node.track));
        for (const sub of sourceAppSubtitles) attached.add(sub.track);
        opts.onSourceMedia(url, {
          seconds: vid.duration, width: outcome.width, height: outcome.height,
          audio: Array.from(nativeAudio(vid) ?? [], track => subtitleLanguage(track.language ?? "")),
          captions: selectableSubtitleTracks(vid).filter(track => !attached.has(track))
            .map(track => subtitleLanguage(track.language)),
        });
        const main = opts.onMainEnglish && mainEnglishTrack(vid);
        if (main && ownsPlay()) opts.onMainEnglish?.(url, {
          width: outcome.width, height: outcome.height,
          current: () => isCurrentSource() && !vid.error && vid.currentSrc === new URL(url).href && mainEnglishTrack(vid) === main,
        });
      }
    } catch {
      // An observer must never break playback.
    }
  };
  vid.addEventListener("playing", () => {
    firstAddress = vid.currentSrc || vid.src;
    if (!positioned && vid.seeking) vid.addEventListener("seeked", firstFrame, { once: true });
    else firstFrame();
  }, { once: true });
  if (drawerResume) {
    // Wait for this file to present a picture, even on a prepared element.
    // Metadata, the first picture and the seekable range can arrive in any order.
    let requested = false;
    const resume = () => {
      // The first duration can describe just the opening segments. A longer
      // duration in the startup window can make the protected spot reachable.
      const corrected = missedResume && !requested && !viewerPosition && manualAfterMiss === undefined &&
        keptSpot === goal && vid.currentTime < 15 && goal < vid.duration - START_END_MARGIN_SECONDS;
      if ((positioned && !corrected) || refused || !firstAddress || !ownsPlay() || vid.error || vid.ended || vid.seeking ||
          vid.srcObject || vid.mediaKeys || vid.currentSrc !== firstAddress || vid.src !== firstAddress ||
          (hls ? hls.media !== vid || hls.url !== url || hls.latestLevelDetails?.live === true : firstAddress !== new URL(url).href)) return;
      const at = vid.currentTime;
      if ((requested || viewerPosition) && at >= goal - 0.25 && at <= goal + 1) {
        positioned = true;
        firstFrame();
        return;
      }
      // A short file or an ignored seek can still be playing correctly.
      // Keep that picture, but protect the saved spot until reached or ended.
      if (viewerPosition) return;
      const beyondEnd = !requested && at > 0 && vid.readyState >= 2 && Number.isFinite(vid.duration) &&
        vid.duration > 0 && goal >= vid.duration - START_END_MARGIN_SECONDS;
      if (at >= 15 || beyondEnd) {
        missedResume = positioned = true;
        keptSpot = goal;
        firstFrame();
        return;
      }
      if (requested || vid.readyState < 2 || !Number.isFinite(vid.duration) ||
          goal >= vid.duration - START_END_MARGIN_SECONDS) return;
      try {
        const ranges = vid.seekable;
        for (let i = 0; i < ranges.length; i++) {
          if (goal < ranges.start(i) || goal >= ranges.end(i)) continue;
          requested = true;
          vid.currentTime = goal;
          return;
        }
      } catch { /* A range may disappear while the source is opening. */ }
    };
    // A system transport can seek without using our buttons. A seek reported
    // after our own request still needs to land at the requested position.
    vid.addEventListener("seeking", () => {
      const automatic = automaticSeek;
      automaticSeek = undefined;
      if (requested || viewerPosition || refused || !ownsPlay() || vid.error ||
          !Number.isFinite(vid.currentTime) || vid.currentTime < 0 || automatic === vid.currentTime) return;
      if (positioned) {
        if (missedResume && vid.seeking && manualAfterMiss === undefined) manualAfterMiss = vid.currentTime;
        return;
      }
      viewerPosition = true;
      goal = vid.currentTime;
      if (episodeChain) episodeChain.start = goal;
    });
    for (const event of ["playing", "loadeddata", "durationchange", "canplay", "progress", "seeked", "timeupdate"])
      vid.addEventListener(event, resume);
  }
  if (episodeChain) vid.addEventListener("ended", () => {
    if (vid.ended && !vid.error && !vid.seeking && playedHeight === null && ownsPlay()) refuseSwitch();
  });
  vid.addEventListener("error", () => {
    if (protectedPlay) {
      if (isCurrentSource()) {
        keys?.dispose();
        refuse("unsupported");
      }
      return;
    }
    reportOutcome({ kind: "failed", code: vid.error?.code ?? 0 });
    if (!ownsPlay()) return; // the outcome observer can start another play synchronously
    if (trailer) {
      showError(host, "Trailer unavailable.");
      return offerTrailer?.();
    }
    if (recovery) return recovery.fail();
    if (!advanceSource(host, "decode"))
      showError(host, "This source could not be played. It may be offline or an unsupported format. Try another source.");
  });
  // App tracks (add-on files and the viewer's own files) attach to this source and respect an explicit CC or
  // keyboard selection. Each add-on track attaches (and refreshes the subtitle menu) as soon as its file is
  // ready. After a fallback the file the session showed before is shown again as it arrives; the language
  // policy runs only when there is none.
  const refreshSubtitles = (unlisted = unlistedSubtitles) => {
    if (!ownsPlay()) return;
    unlistedSubtitles = unlisted;
    if (!temporary.borrowedTrack()) syncSubtitleTiming(vid, "policy");
    controller?.refreshSubtitles();
  };
  let restoredAttached = false;
  const onAttached = (sub: AppSubtitle, element: HTMLTrackElement) => {
    originalEnds.set(sub.track, sub.cues.reduce((last, cue) => Math.max(last, cue.endMs), 0) / 1000);
    sourceAppSubtitles = [...sourceAppSubtitles, sub];
    element.addEventListener("error", () => {
      if (!ownsPlay() || temporary.borrowedTrack() !== sub.track) return;
      temporary.cancel();
      controller?.refreshSubtitles();
      controller?.toast("These subtitles are unavailable.");
    });
    // Cues load after the track is attached (and only once it is not disabled): time them as they arrive.
    element.addEventListener("load", () => {
      if (!ownsPlay() || !sourceAppSubtitles.includes(sub)) return;
      rewriteAppSubtitles();
      if (sub.track.mode === "showing") controller?.refreshSubtitles();
    });
    if (restoreChoice?.kind !== "app" || restoreChoice.key !== sub.key || restoreChoice.index !== sub.index ||
        (!restoreChoice.manual && needsMemberChoice.has(sub.track))) return;
    restoredAttached = true;
    if (manualSubtitle === undefined) {
      explainedTrack = sub.track;
      if (restoreChoice.manual) manualSubtitle = sub.track;
      subtitleReason = restoreChoice.manual ? "Your choice" : "Restored subtitle";
      showOnly(sub.track);
    }
  };
  const attachOwnFile = (own: OwnSubtitleFile): AppSubtitle => {
    const { sub, element } = attachOwnSubtitleTrack(vid, own);
    onAttached(sub, element);
    return sub;
  };
  // The viewer's own files belong to the play session: they attach to every source from memory, after the
  // add-on files, and the one the session showed is shown again at once. A file read while this source is
  // current attaches here (once; the same file again shows its track) and is shown.
  // A new source must recheck a season copy even within the same play. The viewer can
  // still remove it for just this play without deleting their approved offline copy.
  const session = liveSubtitleTiming();
  const ownFiles = session?.ownFiles.filter(file => file.key !== session.seasonFileKey) ?? [];
  if (session?.seasonFileKey) subtitleTiming = { ...session, ownFiles, seasonFileKey: undefined };
  for (const own of ownFiles) attachOwnFile(own);
  if (ownFiles.length) refreshSubtitles();
  sourceOwnFileSink = (own, show) => {
    if (!ownsPlay()) return;
    const sub = sourceAppSubtitles.find((attached) => attached.key === own.key) ?? attachOwnFile(own);
    if (show) selectSubtitle(sub.track);
    else controller?.refreshSubtitles();
  };
  function detachSeasonFile() {
    if (!seasonTrack || !isCurrentSource()) return;
    const elements = ownTrackElements.get(vid) ?? [];
    const element = elements.find(e => e.track === seasonTrack);
    const session = liveSubtitleTiming();
    if (session && session.seasonFileKey) {
      subtitleTiming = { ...session, seasonFileKey: undefined,
        ownFiles: session.ownFiles.filter(file => file.key !== session.seasonFileKey) };
      if (session.choice?.kind === "app" && session.choice.key === session.seasonFileKey) {
        subtitleTiming = { ...subtitleTiming, choice: null };
        if (session.machine.subtitle) dispatchTiming({ type: "subtitleOff" });
      }
    }
    if (restoreChoice?.kind === "app" && restoreChoice.key === seasonFile?.key) restoreChoice = null;
    if (manualSubtitle === seasonTrack) manualSubtitle = undefined;
    if (explainedTrack === seasonTrack) explainedTrack = null;
    seasonTrack.mode = "disabled";
    sourceAppSubtitles = sourceAppSubtitles.filter(s => s.track !== seasonTrack);
    if (element) {
      ownTrackElements.set(vid, elements.filter(e => e !== element));
      const url = element.src;
      element.remove();
      subtitleBlobs = subtitleBlobs.filter(blob => blob !== url);
      URL.revokeObjectURL(url);
    }
    seasonTrack = seasonFile = undefined;
  }
  function updateSeasonFile(initial = false) {
    if (!seasonCurrent() || n === undefined) return;
    const file = season?.read(n);
    if (!seasonCurrent() || (file && file.key === seasonFile?.key && file.lang === seasonFile.lang)) return;
    detachSeasonFile();
    const session = liveSubtitleTiming();
    if (!session || !seasonCurrent()) return;
    if (file && (!initial || session.skippedSeasonFile !== file.key) &&
        !session.ownFiles.some(row => row.key === file.key)) {
      if (session.ownFiles.length >= OWN_FILES_PER_TITLE_MAX) {
        controller?.timingNotice(TIMING_COPY.N_SUB_LIMIT);
        return;
      }
      subtitleTiming = { ...session, ownFiles: [...session.ownFiles, file], seasonFileKey: file.key, skippedSeasonFile: undefined };
      seasonFile = file;
      seasonTrack = attachOwnFile(file).track;
    }
    if (seasonTrack || !initial) refreshEmbedded();
  }
  const applyPolicy = (settled: boolean) => {
    if (!ownsPlay()) return;
    temporary.beforePolicy();
    filesSettled = settled;
    const tracks = selectableSubtitleTracks(vid);
    if (manualSubtitle !== undefined || restoreChoice?.kind === "off") {
      showOnly(manualSubtitle ?? null);
      if (!manualSubtitle) subtitleReason = "Subtitles off";
      else if (!tracks.includes(manualSubtitle)) {
        explainedTrack = null;
        subtitleReason = "Your subtitle is unavailable";
      }
      return;
    }
    if (restoreChoice?.kind === "embedded") {
      const embedded = restoreChoice;
      const matches = tracks.filter(track => !sourceAppSubtitles.some(sub => sub.track === track) &&
        track.kind === embedded.trackKind && track.label === embedded.label &&
        subtitleLanguage(track.language) === embedded.language);
      explainedTrack = matches.length === 1 ? matches[0] : null;
      subtitleReason = explainedTrack ? "Your choice" : "Your subtitle is unavailable";
      showOnly(explainedTrack);
      return;
    }
    if (restoreChoice?.kind === "app" && (restoreChoice.archive || (restoreChoice.index ?? 0) < 0) &&
        restoreChoice.manual && !restoredAttached) {
      showOnly(null);
      explainedTrack = null;
      subtitleReason = settled ? "Selected subtitle unavailable. Choose another file" : "Looking for selected subtitle";
      return;
    }
    if (restoreChoice?.kind === "app" && (!settled || restoredAttached)) return;
    const settings = trackSettings();
    for (const track of tracks) if (needsMemberChoice.has(track)) track.mode = "disabled";
    let candidates = tracks.filter(track => !needsMemberChoice.has(track) && !sourceAppSubtitles.some(sub =>
      sub.track === track && sub.key.startsWith(SUBTITLE_KEY_PREFIXES.file)));
    if (seasonTrack) seasonTrack.mode = "disabled";
    const remembered = settled && !restoreChoice && settings.subtitlesMode !== "off" ? series?.choice : undefined;
    const match = remembered ? singleMatch(remembered) : undefined;
    if (match && candidates.includes(match) && allowedForSeries(match)) {
      showOnly(match);
      seriesPick = explainedTrack = match;
      subtitleReason = "Series choice";
      return;
    }
    // A late duplicate can retire a match. Never reinterpret our own selection as a browser default.
    if (seriesPick) {
      seriesPick.mode = "disabled";
      seriesPick = null;
    }
    if (!settings.subtitleLang && settings.sdh !== "auto") {
      const active = candidates.find(track => track.mode === "showing" && captionRole(track, settings.subtitlesMode));
      if (active) {
        settings.subtitleLang = subtitleLanguage(active.language, active.label);
        settings.subtitleFallbackLang = "";
      }
    }
    if (installedChoiceCurrent && settings.subtitlesMode !== "off") {
      if (!installedChoiceCurrent()) return;
      const attached = new Map(sourceAppSubtitles.map(sub => [sub.track, sub]));
      // Only reject installed files. Embedded tracks and archive members retain
      // their own selection rules. A rejected file remains available manually.
      const matches = installedMatch(settings);
      candidates = candidates.filter(track => {
        const sub = attached.get(track);
        if (!sub || sub.archive || sub.index === undefined || matches(track, listing[sub.index])) return true;
        track.mode = "disabled";
        return false;
      });
      const authored = candidates.find(track => track !== policyTrack && !attached.has(track) &&
        track.mode === "showing" && (settings.subtitlesMode !== "forced" || forcedCaption(track)));
      // Refine an authored default only for an explicit variant, accessibility or anime choice.
      // Keep forced signs unless the viewer specifically asks for anime dialogue.
      const refine = authored && (settings.animeSubtitle || (!forcedCaption(authored) &&
        (settings.sdh !== "auto" || subtitleLanguage(settings.subtitleLang).includes("-"))));
      const preferred = refine && languagePick(candidates.filter(track => captionRole(track, settings.subtitlesMode)),
        settings.subtitleLang, settings.subtitleFallbackLang, settings.sdh, isSDH);
      if (authored && (!preferred || preferred.track === authored)) {
        for (const track of candidates) {
          if (track === policyTrack || attached.has(track) ||
              (settings.subtitlesMode === "forced" && !forcedCaption(track))) track.mode = "disabled";
        }
        policyTrack = null;
        explainedTrack = authored;
        subtitleReason = "Browser choice";
        return;
      }
    }
    const matching = languagePick(candidates.filter(track => captionRole(track, settings.subtitlesMode)),
      settings.subtitleLang, settings.subtitleFallbackLang, settings.sdh, isSDH);
    if (seasonTrack && seasonFile && seasonCurrent() && seasonTrackAllowed(seasonFile, settings) && !matching &&
        !candidates.some(track => track.mode === "showing" && track !== policyTrack)) {
      showOnly(seasonTrack);
      explainedTrack = seasonTrack;
      subtitleReason = "Saved season file";
      return;
    }
    if (settings.subtitlesMode === "always" && !matching) {
      // The old first-file fallback applies only to add-ons. Leave a browser default in place,
      // including a forced caption, and never infer a default from the first embedded track.
      const embedded = candidates.find(track => track !== policyTrack && track.mode === "showing" &&
        !sourceAppSubtitles.some(sub => sub.track === track));
      if (embedded) {
        explainedTrack = embedded;
        subtitleReason = "Browser choice";
        showOnly(embedded);
        return;
      }
      if (policyTrack && candidates.includes(policyTrack)) policyTrack.mode = "disabled";
      candidates = candidates.filter(track => sourceAppSubtitles.some(sub => sub.track === track));
    }
    subtitleReason = applySubtitlePreference(candidates, settings.subtitlesMode, settings.subtitleLang,
      settled || settings.subtitlesMode === "forced", settings.subtitleFallbackLang, settings.sdh);
    if (settings.animeSubtitle && settings.subtitlesMode !== "off") subtitleReason = "Anime · " + subtitleReason;
    explainedTrack = candidates.find(track => track.mode === "showing") ?? null;
    policyTrack = installedChoiceCurrent ? explainedTrack : null;
  };
  const refreshEmbedded = () => {
    if (!ownsPlay()) return;
    applyPolicy(filesSettled);
    refreshSubtitles();
  };
  if (season && subAbort) {
    const release = season.watch(() => {
      detachSeasonFile();
      if (ownsPlay()) controller?.refreshSubtitles();
    });
    subAbort.signal.addEventListener("abort", release, { once: true });
    updateSeasonFile(true);
  }
  vid.addEventListener("loadedmetadata", refreshEmbedded);
  vid.textTracks?.addEventListener?.("addtrack", refreshEmbedded);
  vid.textTracks?.addEventListener?.("removetrack", refreshEmbedded);
  if (opts.subtitles) {
    void opts.subtitles
      .then(async (subs) => {
        if (!ownsPlay()) return;
        listing = subs;
        listingKnown = true;
        if (opts.streamSubtitles) controller?.refreshSubtitles();
        await addSubtitleTracks(vid, listedSubtitles(subs), ownsPlay, () => true, refreshSubtitles, onAttached, subs, applyPolicy,
          opts.subtitleEpisode ?? (opts.item?.type === "series" ? {} : undefined), !!installedChoiceCurrent, mountedFiles);
      })
      .catch(() => undefined)
      .then(() => {
        if (ownsPlay() && !filesSettled) { listingKnown = true; applyPolicy(true); refreshSubtitles(); }
      });
  }

  // Mounting controls can synchronously change the viewer or start a different play.
  if ((opts.privatePlayback || (episodeChain && automaticRetry)) && !ownsPlay()) {
    if (isCurrentSource()) close();
    return;
  }
  if (episodeChain && automaticRetry && (!guard?.automatic() || opts.badSourceAutoRetry?.() === false || networkOffline())) {
    guard?.choose();
    return;
  }
  // Never hand an unapproved stream to a key system or a fallback route.
  if (protectedPlay) {
    if (automaticRetry || sessionIndex !== 0) return refuse("denied");
    keys = browserPlaybackKeys(vid, url, opts.protection ?? null, source.ownsPlay, refuse);
    releaseKeys = keys.dispose;
    if (!await keys.result || !ownsPlay()) return;
  } else {
    const unexpected = () => { if (isCurrentSource()) refuse("unsupported"); };
    const signals = ["encrypted", "waitingforkey", "webkitneedkey"];
    for (const event of signals) vid.addEventListener(event, unexpected);
    releaseKeys = () => { for (const event of signals) vid.removeEventListener(event, unexpected); };
  }

  // Direct sources (mp4 / mkv / debrid links): hand the url straight to the element.
  if (protectedPlay || !isHls(url)) {
    controller.setHls(null);
    if (!source.prepared) vid.src = url;
    else if (vid.readyState >= 1) {
      // A detached element may have passed loadedmetadata. Restore the normal metadata work
      // without dispatching fake events or assigning src a second time (which drops its buffer).
      audio.select();
      refreshEmbedded();
      const segments = refreshTiming?.(true);
      if (segments) controller?.setSkipSegments(segments);
      queueMicrotask(() => { if (ownsPlay()) acceptPicture(false); });
    }
    startPlayback(vid, ownsPlay);
    return;
  }

  // HLS. Prefer hls.js wherever it is supported, because it powers the custom Quality / Audio-track /
  // Subtitle menus. Safari / iOS defer to native HLS (more reliable, notably for fMP4).
  const ua = navigator.userAgent;
  const preferNative =
    (/iP(ad|hone|od)/.test(ua) || /^((?!chrome|android|crios|fxios).)*safari/i.test(ua)) &&
    !!vid.canPlayType("application/vnd.apple.mpegurl");
  if (!preferNative) {
    const mod = await import("hls.js");
    if (!ownsPlay()) return; // closed or replaced during import
    if ((automaticRetry && opts.badSourceAutoRetry?.() === false) ||
        (guard && requiredHeight !== null && !guard.automatic())) {
      if (guard) guard.choose();
      else showError(host, "This stream could not be played. Try another source.");
      return;
    }
    const HlsCtor = mod.default;
    if (HlsCtor.isSupported()) {
      const instance = new HlsCtor({ enableWorker: true, lowLatencyMode: false });
      hls = instance;
      instance.on(HlsCtor.Events.AUDIO_TRACKS_UPDATED, audio.select);
      if (animationRoute || capture || livePanel || (episode && opts.onSourceOutcome)) {
        let retired = false;
        const deny = () => {
          retired = true;
          clearStream = null;
          episodeManifest = null;
          if ((animationRoute || capture || livePanel) && isCurrentSource() && hls === instance) controller?.retirePicture();
        };
        instance.on(HlsCtor.Events.MANIFEST_LOADED, (_, data) => {
          if (retired || !clearAnimationManifest(data)) return deny();
          clearStream = instance;
          const request = data.networkDetails;
          episodeManifest = episode && data.url === url && request && "responseURL" in request &&
            request.responseURL === url ? instance : null;
        });
        instance.on(HlsCtor.Events.KEY_LOADING, deny);
      }
      if (recording) {
        // Record only the exact direct media playlist witnessed by the mounted
        // browser player. The local replay loader has no network response.
        instance.on(HlsCtor.Events.MANIFEST_LOADED, (_, data) => {
          const request = data.networkDetails;
          if (!request) return;
          if (data.url === url && "responseURL" in request && request.responseURL === url &&
              recordingHeaders(key => request.getResponseHeader(key)) && clearAnimationManifest(data))
            recordingPicture = vid.src;
          else recording.abort();
        });
      }
      if (recording || timeSink) {
        const deny = () => { timeDenied = true; recording?.abort(); };
        const check = (request: Response | XMLHttpRequest | null) => {
          if (request && (!("getResponseHeader" in request) || !recordingHeaders(key => request.getResponseHeader(key)))) deny();
        };
        if (timeSink) instance.on(HlsCtor.Events.MANIFEST_LOADED, (_, data) => check(data.networkDetails));
        instance.on(HlsCtor.Events.LEVEL_LOADED, (_, data) => check(data.networkDetails));
        instance.on(HlsCtor.Events.FRAG_LOADED, (_, data) => check(data.networkDetails));
        instance.on(HlsCtor.Events.KEY_LOADING, deny);
      }
      instance.loadSource(url);
      instance.attachMedia(vid);
      if (capture || livePanel || timeSink || progressSeek) attachedPicture = vid.src;
      controller.setHls(instance); // wire the Quality + Audio-track menus from this source's levels
      // Share a fixed budget across fatal network and media errors on this source.
      // Reattachment can emit playing again without advancing a single frame.
      let recoveries = 0;
      const cancelRead = () => { openingRead?.abort(); openingRead = undefined; };
      subAbort?.signal.addEventListener("abort", cancelRead, { once: true });
      vid.addEventListener("playing", cancelRead, { once: true });
      const giveUp = (code: number, choose: boolean) => {
        cancelRead();
        playlistFailed = true;
        reportOutcome({ kind: "failed", code, hls: true });
        if (hls !== instance || !ownsPlay()) return;
        controller?.problemFailed?.();
        if (choose && guard) chooseAfterFailure(guard);
        else if (choose || !advanceSource(host, "decode")) showError(host, "This stream could not be played. Try another source.");
      };
      const canRetryPlaylist = () => !playlistFailed && !outcomeReported && !playedHeight && !vid.error && !vid.ended &&
        hls === instance && instance.media === vid && instance.url === url && !vid.mediaKeys && !vid.srcObject &&
        instance.latestLevelDetails?.live !== true && episodeAdvance !== "requested" && ownsPlay();
      instance.on(HlsCtor.Events.MEDIA_ATTACHED, () => {
        if (!playlistFailed && ownsPlay() && hls === instance) startPlayback(vid, ownsPlay);
      });
      instance.on(HlsCtor.Events.ERROR, (_evt: unknown, data: ErrorData) => {
        if (!data.fatal || playlistFailed || hls !== instance || !ownsPlay()) return;
        recording?.abort();
        const choose = opts.badSourceAutoRetry?.() === false || (guard && (!guard.language || !playedHeight || !guard.automatic()));
        const network = data.type === mod.ErrorTypes.NETWORK_ERROR;
        const media = data.type === mod.ErrorTypes.MEDIA_ERROR;
        // Only the manifest or its variant playlist gets a startup wait.
        // Fragments, keys, parser failures and running streams keep their own path.
        const temporary = network && /^(?:manifest|level)Load(?:Error|TimeOut)$/.test(data.details) &&
          !/\b(?:401|403|407|unauthori[sz]ed|forbidden|access denied|authentication required)\b/i.test(
            (data.response?.text ?? "") + " " + (data.error?.message ?? "")) &&
          [data.response?.code, data.networkDetails?.status].every(code =>
            !code || code === 408 || code === 429 || (code >= 500 && code < 600));
        if (temporary && !channel && !opts.privatePlayback && !opts.providerBound && guard &&
            (item?.type === "series" || item?.type === "movie") && opts.badSourceAutoRetry?.() === true &&
            guard.automatic() && canRetryPlaylist()) {
          if (openingRead) return;
          if (recoveries < 3) {
            openingRead = new AbortController();
            const { signal } = openingRead;
            const attached = vid.src;
            const retry = (): void => {
              if (signal.aborted) return;
              if (!canRetryPlaylist() || vid.src !== attached) return cancelRead();
              if (!guard.automatic() || opts.badSourceAutoRetry?.() !== true) return giveUp(2, true);
              if (networkOffline()) return whenOnline(signal, retry);
              if (vid.paused) return vid.addEventListener("play", retry, { once: true, signal });
              if (document.hidden && document.pictureInPictureElement !== vid)
                return document.addEventListener("visibilitychange", retry, { once: true, signal });
              cancelRead();
              // startLoad needs a parsed master. Without one it never
              // requests the refused manifest again.
              if (instance.levels.length) instance.startLoad();
              else instance.loadSource(url);
            };
            const timer = window.setTimeout(retry, [1500, 5000, 10000][recoveries++]);
            signal.addEventListener("abort", () => window.clearTimeout(timer), { once: true });
            return;
          }
        }
        if (!choose && recoveries < 2 && (network || media)) {
          recoveries++;
          if (network) instance.startLoad();
          else instance.recoverMediaError();
          return;
        }
        giveUp(network ? 2 : media ? 3 : 4, !!choose);
      });
      return;
    }
  }

  // Native HLS (Safari / iOS, or hls.js unsupported): hand the playlist straight to the element.
  controller.setHls(null);
  vid.src = url;
  startPlayback(vid, ownsPlay);
}

/** Start playback, honoring browser autoplay policy. A muted <video> autoplays everywhere; an UNMUTED one
 *  is blocked on mobile without a prior user gesture. We attempt UNMUTED first (so audio just works when the
 *  gesture from tapping "Watch" still counts), and only on a rejected play() do we mute + retry so at least
 *  the video moves, then flag the chrome to show a one-tap "Tap to unmute" affordance. wireMobileAudio()
 *  restores the real volume on that tap. This is half (a) of D6: video-but-no-audio from a muted autoplay. */
function startPlayback(vid: HTMLVideoElement, ownsPlay: () => boolean): void {
  const wasMuted = vid.muted;
  vid.play().catch(error => {
    // Autoplay with audio was blocked. Mute and retry so the picture starts; mark that we auto-muted so the
    // unmute affordance appears and a later user gesture can restore sound.
    if (error?.name !== "NotAllowedError" || wasMuted || !ownsPlay()) return;
    // Flag the auto-mute BEFORE muting: the mute fires `volumechange`, and the volume UI persists on that
    // event - it must see autoMuted so it does NOT save this as a user "muted" preference (which poisoned
    // every later mobile session into a permanent silent start; see renderVolume in playerControls).
    controller?.setAutoMuted(true);
    vid.muted = true;
    vid.play().catch(() => {
      /* even muted autoplay blocked; the visible Play button lets the user start it */
    });
  });
}

/** D6 (a): once the media is actually playing, unmute on the FIRST user interaction (pointer/key anywhere in
 *  the player) if we had to auto-mute for autoplay, restoring the remembered volume. iOS Safari + Android
 *  Chrome both count a tap on the overlay as the activating gesture, so audio comes back on the first touch. */
function wireMobileAudio(vid: HTMLVideoElement, ownsPlay: () => boolean): void {
  const unmute = () => {
    if (!vid.muted || !ownsPlay()) return;
    // Only auto-restore if WE muted for autoplay; never override an explicit user mute (setAutoMuted tracks
    // that in the controller, which owns the volume UI + persistence).
    if (controller?.consumeAutoMuted()) {
      vid.muted = false;
      if (vid.volume === 0) setPlayerVolume(vid, 1);
    }
  };
  // Capture-phase, one-shot: the FIRST interaction anywhere restores sound. Bound both to the PERSISTENT
  // #player host (a tap on the overlay / the full-stage "Tap for sound" scrim) AND to document (the play
  // button, a keypress, a click anywhere) so the auto-mute is never something the user has to hunt for.
  // teardownMedia removes any that never fired (via audioGestureCleanup) so they don't leak across sessions.
  const host = el(PLAYER_HOST_ID);
  const opts = { capture: true, once: true } as const;
  host?.addEventListener("pointerdown", unmute, opts);
  host?.addEventListener("keydown", unmute, opts);
  document.addEventListener("click", unmute, opts);
  document.addEventListener("keydown", unmute, opts);
  audioGestureCleanup = () => {
    host?.removeEventListener("pointerdown", unmute, { capture: true });
    host?.removeEventListener("keydown", unmute, { capture: true });
    document.removeEventListener("click", unmute, { capture: true });
    document.removeEventListener("keydown", unmute, { capture: true });
  };
}

/** D6 (b): watch for a source that PLAYS video but produces NO decodable audio (the AC3/E-AC3/DTS/TrueHD case
 *  a browser can't decode: the picture moves but there is silence). We sample Chromium's
 *  webkitAudioDecodedByteCount ~3s after playback starts: if the video clock genuinely advanced but ZERO
 *  audio bytes were decoded, the audio codec is undecodable here - auto-advance to the next fallback source
 *  (the chain floats decodable-audio sources first). When the chain is exhausted, show the honest
 *  "can't decode this audio" message (D) instead of playing on in silence. The counter is Chromium-only;
 *  where it is absent (Firefox) we feature-detect and degrade gracefully rather than misjudge the source.
 *  This replaces the old `audioTracks.length` gate, which is UNDEFINED in Chrome and so never fired. */
function wireAudioFailure(host: HTMLElement, vid: HTMLVideoElement, ownsPlay: () => boolean): void {
  const AUDIO_PROBE_MS = 3000;
  const decodedBytes = (): number | undefined =>
    (vid as unknown as { webkitAudioDecodedByteCount?: number }).webkitAudioDecodedByteCount;
  let checked = false;
  const check = () => {
    if (checked) return;
    checked = true;
    if (typeof decodedBytes() !== "number") return; // property unsupported (Firefox): can't detect silence
    const startAt = vid.currentTime;
    window.setTimeout(() => {
      // A newer source may have replaced this one during the probe window; don't judge (or advance past) a
      // source that is no longer playing.
      if (!ownsPlay()) return;
      const advanced = vid.currentTime > startAt + 0.3; // the video clock genuinely moved (really playing)
      // Video is playing but not one audio byte decoded across the window -> the audio track is undecodable.
      if (!vid.paused && advanced && (decodedBytes() ?? 0) === 0) {
        if (!advanceSource(host, "silent")) showAudioUndecodable();
      }
    }, AUDIO_PROBE_MS);
  };
  vid.addEventListener("playing", check, { once: true });
}

/** D (honesty floor): the fallback chain is exhausted and the current source plays silently (undecodable
 *  audio). Rather than leave the user watching in silence, surface an honest on-player message telling them
 *  the browser can't decode this Dolby/DTS track and to try another source or the app. */
function showAudioUndecodable(): void {
  controller?.notice(
    "This source uses Dolby or DTS audio your browser can't decode. Try another source, or open it in the VortX app.",
  );
}

function fileAccessDenied(error: MediaError | null): boolean {
  return /\b(?:401|403|407|unauthori[sz]ed|forbidden|(?:access|permission) denied|authentication required)\b/i
    .test(error?.message?.slice(0, 1024) ?? "");
}

// Some browsers label a refused range "source not supported" even after
// playing the file. Only an explicit transient HTTP refusal qualifies then.
function interruptedFileRead(error: MediaError | null): boolean {
  return !!error && !fileAccessDenied(error) && (error.code === 2 ||
    (error.code === 4 && /\b(?:408|5\d\d)\b/.test(error.message?.slice(0, 1024) ?? "")));
}

function transientFileFailure(error: MediaError | null): boolean {
  if (!error || fileAccessDenied(error)) return false;
  const message = error.message?.slice(0, 1024).trim() ?? "";
  return (error.code === 2 && !/\b4(?!08|25|29)\d\d\b/.test(message)) || (error.code === 4 &&
    (!message || /^MEDIA_ELEMENT_ERROR:\s*Format error\.?$/i.test(message) || /\b(?:408|425|429|5\d\d)\b/.test(message)));
}

/** A direct link may expire before metadata or while paused. Remember the last
 *  settled position, but let only a failure during playback or Resume request a link. */
function wireFileRecovery(host: HTMLElement, video: HTMLVideoElement, owns: () => boolean, item: CWItem,
  guard: NonNullable<PlayOptions["continuity"]>, recovery: FileRecovery | undefined, signal: AbortSignal,
  pendingStart: () => number | undefined, captureEnd: () => (() => boolean) | undefined,
  waitingForPick: () => boolean, networkReturn?: ReconnectBudget) {
  let paused = false, failed = false, pending = false, finished = false;
  let refused = false, holding = false, waiting = false;
  let failurePause = false, movingSeconds = 0, rearmed = false;
  let heldReply: (() => boolean) | undefined;
  let chain = episodeChain;
  const url = sessionFallbacks[sessionIndex];
  const direct = recovery !== sessionOptions.usenetRecovery ? recovery as PlayOptions["directRecovery"] : undefined;
  const canDefer = !!chain || !!direct;
  const deferred = () => canDefer && (waitingForPick() || networkOffline() ||
    (document.hidden && document.pictureInPictureElement !== video));
  let width = 0;
  let language: string | undefined;
  let viewerTime: number | undefined;
  let viewerJump: number | undefined;
  let returning = false;
  let position = pendingStart() ?? sessionStartSeconds;
  let duration = networkReturn?.duration ?? video.duration;
  let resumedAt: number | null = null;
  const current = () => !finished && !signal.aborted && owns() && !interruptedEnd?.offered && episodeAdvance !== "requested";
  const remember = () => {
    if (!signal.aborted && !video.error && !video.seeking && video.readyState > 0 &&
        Number.isFinite(video.currentTime) && video.currentTime >= 0) {
      position = video.currentTime;
      if (playedHeight && guard.copies) {
        width = video.videoWidth;
        language = episodeAudio(video);
      }
      if (Number.isFinite(video.duration) && video.duration > 0) duration = video.duration;
    }
  };
  let seeking = false;
  video.addEventListener("timeupdate", () => {
    if (resumedAt !== video.currentTime) resumedAt = null;
    // Leave an exhausted stall loading. Only a moving picture on this mount
    // can restore the ordinary end path. A Play event or seek is not proof.
    if (interruptedEnd?.offered && !signal.aborted && owns() && episodeAdvance !== "requested" &&
        playedHeight && !video.error && !video.paused && !video.ended && !seeking && !video.seeking &&
        !deferred() && video.readyState >= 2 && !video.srcObject && !video.mediaKeys &&
        video.currentSrc === video.src && video.currentSrc === new URL(url).href &&
        position !== null && video.currentTime > position && video.currentTime - position <= video.playbackRate * 2) {
      interruptedEnd = undefined;
      finished = paused = false;
    }
    if (!paused || interruptedEnd?.offered) remember();
  });
  video.addEventListener("seeking", () => { seeking = true; resumedAt = null; if (failed) returning = false; });
  video.addEventListener("seeked", () => { seeking = false; viewerJump = undefined; remember(); });
  video.addEventListener("pause", () => {
    // Chrome may have already marked a failed element paused before the
    // error listener runs, then queue a pause of its own behind that error.
    if (failurePause && video.error) { failurePause = false; return; }
    if (!video.ended && (!video.error || pending || waiting || heldReply)) {
      if (!video.error) remember();
      paused = true;
    }
  });
  let answered: (() => boolean) | undefined;
  const forgetAnswer = () => {
    answered = undefined;
    if (interruptedEnd) interruptedEnd.ready = undefined;
  };
  const rememberEnd = (at: number) => {
    const length = Number.isNaN(video.duration) && video.error ? duration : video.duration;
    if (playedHeight && !video.seeking && closingEpisode(at, length)) {
      interruptedEnd = { position: at, duration: length, offered: false, ready: answered };
    }
  };
  // A failed element may never finish a seek. Only an explicit player
  // control can supply a replacement time for that broken element.
  const settled = () => (!seeking && !video.seeking) || (!!video.error && (viewerTime !== undefined || returning));
  const sameDelivery = (unopened = false) => (settled() || unopened) && !video.srcObject && !video.mediaKeys &&
    video.currentSrc === video.src && video.currentSrc === new URL(url).href &&
    sessionOptions.badSourceAutoRetry?.() === true && guard.automatic() && playbackAudioAllowed(video, guard);
  const canRepair = (unopened = false) => !fileAccessDenied(video.error) && sameDelivery(unopened);
  // A refusal of a running media URL retires that address. It cannot
  // authorize a reload, a different provider or a switch before first frame.
  const refusedFile = () => !!playedHeight && failed && !paused && !signal.aborted && owns() &&
    !sessionOptions.privatePlayback && !sessionOptions.live && sessionOptions.protection === undefined &&
    !host.classList.contains("pl-mini") && episodeAdvance !== "requested" && !video.ended &&
    !!video.error && (video.error.code === 2 || video.error.code === 4) &&
    /\b(?:401|403)\b/.test(video.error.message?.slice(0,1024) ?? "") &&
    (item.type === "movie" || item.type === "series") && sameDelivery() && direct?.current() &&
    position !== null && position > 0 && Number.isFinite(duration) && position < duration - 5;
  const showRefusal = () => {
    finished = true;
    offerFileRetry(host, signal, item.type === "movie" ? "interrupted" : "episode interrupted", () => {
      if (!finished || pending || deferred() || !browserOnline() || !refusedFile()) return false;
      // A fresh request to the installed provider is an explicit press.
      // Require an independently verified new address at the same position.
      direct?.rearm?.(url);
      finished = false;
      void retry(false, true);
      return true;
    }, () => { if (!signal.aborted && owns()) chooseAfterFailure(guard); });
    return true;
  };
  // A reopened request can hang without delivering metadata or a media error.
  // Never shorten the grace for the original load, a seek or a decoded frame.
  const silentOpening = () => !!direct && !playedHeight && !video.error && !video.seeking &&
    video.readyState === 0 && video.currentTime === 0 && video.currentSrc === video.src && video.currentSrc === new URL(url).href;
  const unanswered = () => !!networkReturn && pendingStart() !== undefined && silentOpening();
  // Only a confirmed unchanged URL gets the immediate read. Carry the
  // remaining delays to each new element, never restart on its load error.
  const reconnect = (request: NetworkReturn, later?: ReconnectBudget["delay"]) => {
    const { file, at } = request;
    // An equivalent copy was already the immediate attempt. If every
    // alternative fails, preserve the original deadline and both waits.
    // A silent read has already waited ten seconds. Spend the next attempt
    // without starting another timer, and never revive a cleared media error.
    const timedOut = request.opening ? silentOpening() : later !== undefined && unanswered();
    const immediate = timedOut || (request.opening && at <= Date.now()) || (request.quick && sessionFallbacks.length === 1);
    const delay = later ?? (immediate || request.opening ? 5000 : 10000);
    let refreshed = false;
    const available = () => file.current() && !file.expired() && (!request.opening || file.opening?.(request.url));
    const eligible = () => current() && !video.ended && canRepair(request.opening) && available();
    const open = (): boolean => {
      // A list lookup temporarily owns the controls. The old element is
      // still mounted and may need this read if the next list is refused.
      if (!finished && !signal.aborted && episodeAdvance === "requested") { heldReply = open; return true; }
      if (!current()) return false;
      if (paused || deferred()) { heldReply = open; return true; }
      if (!video.error && !(timedOut && silentOpening())) return false;
      // A signature may expire during the wait. The next live copy in
      // this round may still be current for the same viewer.
      if (request.opening && !video.ended && browserOnline() && canRepair(true) && !available() && retryOpening(delay)) return true;
      // A permanent refusal belongs to that address, not a different admitted
      // file that failed temporarily. Authorization is still checked by canRepair.
      if (!eligible() || !browserOnline() || ((!request.opening || request.url === url) &&
          (/\b(?:410|expired)\b/i.test(video.error?.message ?? "") ||
            (request.opening && !timedOut && !transientFileFailure(video.error))))) { choose(); return finished; }
      // Revalidate at the last deadline, never on the first refusal. Route
      // the reply back through this same pause, ownership and expiry check.
      if (!delay && request.opening && request.url === url && chain && sessionOptions.episodeStart === "next" && !refreshed && file.refreshOpening) {
        refreshed = pending = true;
        const valid = () => current() && !video.ended && !playedHeight && canRepair(true) &&
          (timedOut ? unanswered() : transientFileFailure(video.error));
        const finish = (target: string | null) => {
          pending = false;
          if (target && !sessionFallbacks.includes(target) && sessionOptions.recoveryForEpisode?.(target) === file &&
              episodeDirect(target, sessionFallbacks[0], sessionOptions)) request.url = target;
          open();
        };
        const floor = Math.max(requiredFloor, sessionOptions.sourceFacts?.get(url)?.resolution ?? 0);
        void file.refreshOpening(url, floor, signal, valid).then(finish, () => finish(null));
        return true;
      }
      // A skip made during an earlier wait belongs to the play, not just to
      // the first address in the next round.
      const offset = viewerTime ?? (request.opening ? pendingStart() : undefined) ?? request.offset;
      finished = true;
      rememberEnd(offset);
      if (networkReturn) networkReturn.spot = Math.max(networkReturn.spot, request.offset);
      requiredHeight = Math.max(requiredHeight ?? 1, playedHeight ?? 1);
      requiredFloor = Math.max(requiredFloor, playedFloor);
      sessionStartSeconds = null;
      if (chain) {
        chain.start = offset;
        chain.returned = true;
        chain.renewals.set(request.url, file);
        if (request.url !== url) sessionFallbacks.splice(++sessionIndex, 0, request.url);
      }
      const pendingSkip = viewerTime === undefined ? networkReturn?.pendingSkip :
        request.opening && !(Number.isFinite(video.duration) && video.duration > 0);
      return replaceSource(host, "decode", offset, true, {
        delay, duration: request.duration ?? duration, spot: networkReturn?.spot ?? request.offset,
        opening: request.opening, pendingSkip,
      });
    };
    if (!eligible()) return false;
    if (immediate) return open();
    waiting = true;
    const timer = setTimeout(() => {
      signal.removeEventListener("abort", cancel);
      waiting = false;
      open();
    }, Math.max(0, at - Date.now()));
    const cancel = () => clearTimeout(timer);
    signal.addEventListener("abort", cancel, { once: true });
    return true;
  };
  // Spend one wait per round, not per copy. A retry never resets the budget,
  // and only the remaining failures of this round may enter the following one.
  const retryOpening = (delay?: ReconnectBudget["delay"]): boolean => {
    const round = chain?.opening;
    if (!round) return false;
    let at = Date.now();
    while (round.pending.length) {
      if (reconnect({ ...round.pending.shift()!, at }, delay)) return true;
    }
    if (delay === 0 || !round.next.length) return false;
    at = delay === undefined ? round.next[0].at : at + delay;
    const later = delay === undefined ? 5000 : delay === 5000 ? 10000 : 0;
    // The last working file leads each round of temporary failures. A refusal,
    // expiry or failed eligibility check retires it just like every other row.
    if (chain?.interrupted) {
      round.next.unshift(chain.interrupted);
      chain.interrupted = undefined;
    }
    round.pending = round.next;
    round.next = [];
    while (round.pending.length) {
      if (reconnect({ ...round.pending.shift()!, at }, later)) return true;
    }
    return false;
  };
  let asking = false;
  const admitCopies = (opening: boolean) => {
    if (!chain && guard.copies && (playedHeight || opening) && direct?.current() &&
        !sessionOptions.privatePlayback && browserOnline()) {
      const live = episodeAudio(video);
      const heard = manualAudio?.language ?? (live === "" ? language ?? "" : live);
      const copies = heard === undefined ? [] : guard.copies(opening ? 0 : width || video.videoWidth, playedHeight ?? 0, heard)
        .filter(candidate => !sessionFallbacks.includes(candidate) && sessionOptions.sourceFacts?.has(candidate) &&
          episodeDirect(candidate, url, sessionOptions));
      const label = sessionOptions.sourceFacts?.get(url)?.resolution;
      if (copies.length && (playedHeight || label)) {
        chain = episodeChain = { returned: false, renewals: new Map() };
        if (opening) {
          // Preserve Resume, including before metadata. The first actual
          // decoder must meet the selected row's advertised picture class.
          requiredFloor = playingFloor(label ?? null, 0, 0)!;
          requiredHeight = 1;
          chain.start = viewerTime ?? pendingStart() ?? sessionStartSeconds ?? (video.currentTime > 0 ? video.currentTime : position ?? undefined);
        }
        sessionFallbacks.push(...new Set(copies.slice(0, 8)));
      }
    }
  };
  const choose = (loading = false, network?: NetworkReturn, teamOnly = false) => {
    if (!current()) return;
    if (!failed && playedHeight && closingEpisode(video.currentTime, video.duration)) remember();
    rememberEnd(viewerTime ?? (video.currentTime > 0 ? video.currentTime : position ?? 0));
    const opening = !playedHeight && !networkReturn && (video.currentTime === 0 || video.seeking || pendingStart() !== undefined);
    const copyFailure = failed && [2,3,4].includes(video.error?.code ?? 0);
    const refusal = refusedFile() ? showRefusal : undefined;
    if ((copyFailure || loading || network) && (refusal || canRepair(opening))) admitCopies(opening);
    if (!chain && loading && !failed && guard.copies && (asking || !(position && position > 0))) return;
    if (chain) {
      if (!advanceSource(host, failed ? "decode" : "stall", { position, viewerTime, duration, loading, network, reconnect, retryOpening, refusal, teamOnly, expired: !!direct?.expired() })) {
        holding = true;
        return;
      }
    } else if (refusal) return refusal();
    else if (network && reconnect(network)) return;
    else if (!offerInterruptedEnd()) {
      if (failed) chooseAfterFailure(guard);
      else guard.choose("stall");
    }
    if (!waiting) finished = true;
  };
  const retry = async (loading = false, renewRefused = false) => {
    if (paused || pending || waiting || heldReply || !current() || video.ended || deferred()) return;
    if (refused) return choose();
    const at = video.currentTime;
    // The episode watch has already waited a full seek grace. WebKit can
    // report future data, or leave seeking set, throughout a genuine freeze.
    const stalled = () => !video.error && video.currentTime === at &&
      (!!chain || (!video.paused && (video.readyState < 3 || loading && !!guard.copies) &&
        (!video.seeking || pendingStart() !== undefined)));
    // Visibility and connectivity govern starting and using a lookup. Losing
    // either mid-request does not change the file or revoke its valid reply.
    const mounted = () => current() && !video.ended && (failed || stalled());
    if (!mounted()) return;
    const timedOut = loading && (unanswered() || !networkReturn && silentOpening());
    if (loading && !playedHeight && guard.copies && !chain && !timedOut) {
      asking = true;
      choose(true);
      asking = false;
      if (finished || chain || holding) return;
    }
    // Chrome can report both an expired URL and a short outage as a format
    // error. Try the installed copies and the first delayed read before
    // refreshing a previously played file unless the status is explicit.
    const transient = timedOut || transientFileFailure(video.error);
    const replay = failed && !playedHeight && !chain && sessionIndex === 0 &&
      sessionOptions.replayFromListing && direct?.refreshOpening && !direct.measuredOnly && direct.opening?.(url) &&
      sameDelivery(true) && !!video.error && [2, 4].includes(video.error.code) &&
      ((!networkReturn && /\b(?:401|403|404|410)\b/i.test(video.error.message?.slice(0, 1024) ?? "")) ||
        (networkReturn?.opening && networkReturn.delay === 5000 && transient));
    if (replay && !networkReturn && canRepair(true)) {
      admitCopies(true);
      if (chain) return choose(loading);
    }
    if (failed && direct && !replay) {
      const message = video.error?.message?.slice(0, 1024) ?? "";
      const denied = fileAccessDenied(video.error);
      const expired = (video.error?.code === 4 || denied) && direct.expired();
      // Only an independently expired episode link may renew automatically.
      if (denied && !renewRefused && !(chain && expired)) return choose();
      // Chrome masks HTTP response codes as a generic format error. The
      // same-file lookup still has to confirm the listing and a fresh URL.
      const opaque = (!message && (chain || playedHeight || networkReturn || direct.opening?.(url))) ||
        /^MEDIA_ELEMENT_ERROR:\s*Format error\.?$/i.test(message.trim());
      if (!renewRefused && video.error?.code !== 2 && !(video.error?.code === 4 &&
          (expired || opaque || /\b(?:404|408|410|425|429|5\d\d|timed? out|link expired)\b/i.test(message)))) return choose();
    }
    const allowed = () => sessionOptions.badSourceAutoRetry?.() === true && guard.automatic() && recovery?.current() &&
      browserOnline() && playbackAudioAllowed(video, guard);
    // Before the first picture, try an admitted sibling immediately. Then
    // retry temporary failures together after 1.5s, 5s and 10s.
    // A failed initial range request must keep the requested resume position.
    if (!replay && (failed || timedOut) && !networkReturn && !playedHeight && transient && direct?.opening?.(url) && allowed() &&
        canRepair(true) && !direct.expired()) {
      const offset = viewerTime ?? pendingStart() ?? sessionStartSeconds ?? (at > 0 && Number.isFinite(at) ? at : position ?? 0);
      // A different release can be attempted after the watched team exhausts
      // its waits. Its final temporary error still belongs to that opening.
      if (chain?.opening && chain.returned && sessionIndex + 1 >= sessionFallbacks.length) {
        networkReturn = { delay: 0, duration, spot: offset, opening: true };
      } else return choose(loading, { url, file: direct, at: Date.now() + 1500, offset, opening: true });
    }
    if (!replay && (failed || timedOut) && networkReturn && direct && !rearmed && !renewRefused) {
      const offset = pendingStart() ?? position;
      // The first decoded picture ends the opening. A later outage uses
      // the running clock and gets its own waits, even in the first 15s.
      if (networkReturn.opening && playedHeight) {
        networkReturn = { delay: 5000, duration, spot: networkReturn.spot };
      }
      const { delay } = networkReturn;
      // A second break can arrive before the 15s renewal threshold. Earn
      // one delayed read of this address only through new, measured playback.
      // A failed read, a jump or replaying the same spot earns no credit.
      const advance = playedHeight && offset !== null ? Math.min(movingSeconds, offset - networkReturn.spot) : 0;
      const wait = delay || (advance >= 15 ? 30_000 : advance >= 5 ? 15_000 : 0);
      if (networkReturn.opening && chain?.opening && allowed()) {
        if (delay && transient && direct.opening?.(url) && !direct.expired() && canRepair(true)) {
          chain.opening.next.push({ url, file: direct, at: Date.now(), offset: viewerTime ?? offset ?? networkReturn.spot, opening: true });
        }
        if (retryOpening(delay)) return;
        if (sessionIndex + 1 < sessionFallbacks.length) return choose(loading);
      } else if (chain && !playedHeight && transient && allowed() && sessionFallbacks.some((copy, index) =>
          index > sessionIndex && (!wait || !guard.sameTeam || guard.sameTeam(copy)))) {
        // A brief interruption can affect every link. Give the release
        // that worked both waits before starting a different one.
        if (!wait) {
          // The exhausted file must not replace a fresh opening's retry budget.
          chain.proven = undefined;
          chain.opening = undefined;
          chain.slow = undefined;
          chain.returned = false;
          if (direct.opening?.(url) && !direct.expired()) {
            chain.interrupted = { url, file: direct, at: Date.now(), offset: viewerTime ?? offset ?? networkReturn.spot, opening: true };
          }
        }
        return choose(loading, undefined, wait > 0);
      } else if (wait && transient && offset !== null && offset >= 0 && allowed()) {
        const time = { at: Date.now() + wait, offset, opening: networkReturn.opening };
        if (reconnect({ url, file: direct, ...time }, delay === 5000 ? 10000 : 0)) return;
      }
      if (timedOut) video.pause();
      // A server outage can outlast all three reads. Keep a witnessed
      // file in the player with a manual retry, never a fabricated end.
      const retryAt = viewerTime ?? offset ?? networkReturn.spot;
      // If the next episode controls are available, keep both Retry and
      // Next. Films and final episodes can still retry this file in place.
      const interrupted = !networkReturn.opening && Number.isFinite(duration) && retryAt >= 0 && retryAt < duration;
      const retryable = () => !host.classList.contains("pl-mini") && allowed() && canRepair(!interrupted) &&
        !direct.expired() && (interrupted || direct.opening?.(url));
      if (!delay && transient && (interrupted || networkReturn.opening) &&
          (item.type === "series" || item.type === "movie") && retryable()) {
        if (interruptedEnd && offerInterruptedEnd()) return;
        if (interrupted && !interruptedEnd && item.type === "series" && sessionOptions.onRetryEpisode &&
            sessionOptions.onNextEpisode) {
          interruptedEnd = { position: retryAt, duration, offered: false };
          if (offerInterruptedEnd()) return;
          interruptedEnd = undefined;
        }
        finished = true;
        const active = () => !signal.aborted && owns() && episodeAdvance !== "requested";
        const kind = item.type === "series" ? "episode" : interrupted ? "interrupted" : "movie";
        offerFileRetry(host, signal, kind, () => {
          if (!active() || !retryable() || !(unanswered() || transientFileFailure(video.error))) return false;
          // Only Next and the episode drawer have a prior episode to match.
          // A first Watch or Resume has no decoded frame yet. Retry its
          // revalidated file with its original offset instead.
          if (!interrupted && chain?.opening?.freshListing && sessionOptions.episodeStart && sessionOptions.onRetryEpisode) {
            return sessionOptions.onRetryEpisode(retryAt, "opening");
          }
          return replaceSource(host, "decode", retryAt, true, networkReturn);
        }, () => { if (active()) chooseAfterFailure(guard); });
        return;
      }
      return choose();
    }
    if (!recovery || !allowed()) {
      if (failed || (chain && sessionOptions.badSourceAutoRetry?.() !== false)) choose(loading);
      return;
    }
    const label = sessionOptions.sourceFacts?.get(sessionFallbacks[sessionIndex])?.resolution ?? null;
    const floor = Math.max(requiredFloor, playedFloor, playingFloor(label, video.videoWidth, video.videoHeight) ?? 0);
    if (!floor || (direct && (label === null || direct.measuredOnly) && !playedHeight)) return choose(loading);
    const saved = !sessionOptions.providerBound && !sessionOptions.episodeStart && position === null && !(at > 0)
      ? cwPosition(item.resumeId ?? item.id) : 0;
    // A browser may report the partial seek position even when the requested resume never landed.
    const requested = pendingStart() ?? (Number.isFinite(at) && at > 0 ? at : position ?? (saved > 5 ? saved : 0));
    const readFailure = interruptedFileRead(video.error);
    const canReturn = () => (!chain || failed) && !!direct?.reopen && !!playedHeight && requested > 0 &&
      settled() && !video.srcObject && !video.mediaKeys && video.currentSrc === video.src &&
      video.currentSrc === new URL(url).href &&
      (failed ? readFailure : stalled());
    const retryAt = Date.now() + 5000;
    const use = (target: string | null): boolean => {
      if (!mounted()) {
        if (target && current()) direct?.discard?.(target);
        return false;
      }
      if (paused || deferred()) { heldReply = () => use(target); return true; }
      const offset = viewerTime ?? requested;
      const quick = failed && direct?.retryNow?.();
      const reopen = !target && canReturn() && allowed() && direct?.reopen?.(url);
      if (reopen && failed && direct) {
        const network = { url, file: direct, at: retryAt, offset, quick };
        choose(loading, network, true);
        return waiting || finished;
      }
      if (reopen) target = url;
      if (!target || !allowed() || (!reopen && sessionFallbacks.includes(target)) ||
          (chain && !episodeDirect(target, sessionFallbacks[0], sessionOptions)) ||
          (sessionOptions.privatePlayback && !privateDirect(target, sessionOptions))) {
        if (replay && !target && allowed()) {
          if (networkReturn?.opening && transient &&
              reconnect({ url, file: direct, at: retryAt, offset, opening: true }, 10000)) return true;
          finished = true;
          offerFileRetry(host, signal, item.type === "movie" ? "movie" : "episode", () => {
            if (!finished || pending || signal.aborted || !owns() || deferred() || episodeAdvance === "requested" ||
                !allowed() || !sameDelivery(true) || video.ended) return false;
            direct.rearm?.(url);
            if (!direct.opening?.(url)) return false;
            finished = false;
            void retry();
            return true;
          }, () => { if (finished && owns()) chooseAfterFailure(guard); });
          return true;
        }
        if (renewRefused) {
          finished = true;
          controller?.toast("No fresh link yet. Choose another source or try again.");
          return true;
        }
        choose(loading);
        return finished;
      }
      // Keep already admitted copies behind a freshly renewed URL. If the
      // replacement cannot read its first byte, the new element has no
      // picture or track information from which to recover them.
      if (failed && playedHeight && direct && !reopen && readFailure && canRepair()) admitCopies(false);
      rememberEnd(offset);
      finished = true;
      requiredHeight = Math.max(requiredHeight ?? 1, playedHeight ?? 1);
      requiredFloor = floor;
      sessionStartSeconds = null;
      if (chain) {
        chain.start = offset;
        chain.renewals.set(target, recovery);
        sessionFallbacks.splice(++sessionIndex, 0, target);
      } else if (!reopen) sessionIndex = sessionFallbacks.push(target) - 1;
      const outage = failed && !!playedHeight && readFailure && offset > 0;
      return replaceSource(host, failed ? "decode" : "stall", offset, true,
        replay || outage ? { delay: 5000, duration, spot: requested, opening: !!replay } : undefined);
    };
    pending = true;
    movingSeconds = 0;
    rearmed = false;
    try {
      use(replay && direct.refreshOpening ? await direct.refreshOpening(url, floor, signal, mounted) :
        await recovery.next(floor, signal, mounted));
    }
    catch { use(null); }
    finally { pending = false; }
  };
  const useHeldReply = () => {
    const use = heldReply;
    heldReply = undefined;
    return use?.() ?? false;
  };
  const resume = () => {
    if (!current()) return false;
    if (paused) resumedAt = position;
    paused = false;
    if (heldReply) return useHeldReply();
    if (!failed) return false;
    void retry();
    return true;
  };
  video.addEventListener("play", resume);
  const recheck = () => {
    if (!current() || paused || deferred()) return;
    if (heldReply) useHeldReply();
    else if (failed) void retry();
  };
  if (canDefer) {
    window.addEventListener("online", recheck);
    document.addEventListener("visibilitychange", recheck);
    video.addEventListener("enterpictureinpicture", recheck);
    signal.addEventListener("abort", () => {
      window.removeEventListener("online", recheck);
      document.removeEventListener("visibilitychange", recheck);
      video.removeEventListener("enterpictureinpicture", recheck);
    }, { once: true });
  }
  return {
    resume, recheck,
    // Chrome can lose the picture, duration and even the element on a broken range.
    // A replacement may inherit manual Next only while restoring a witnessed read.
    canAdvance: () => {
      if (!direct || !current() || waitingForPick() || video.ended || refused || !direct.current() ||
          direct.expired() || !Number.isFinite(duration) || duration <= 0) return false;
      if (playedHeight) return !seeking && !video.seeking &&
        (!video.error || (interruptedFileRead(video.error) && transientFileFailure(video.error)));
      return !!networkReturn && !networkReturn.opening && !networkReturn.pendingSkip && networkReturn.spot > 0 &&
        networkReturn.spot < duration && requiredHeight !== null && pendingStart() !== undefined &&
        viewerTime === undefined && viewerJump === undefined && failed && !!video.error &&
        transientFileFailure(video.error) && canRepair();
    },
    paused: () => failed && current() ? paused : undefined,
    pause: () => { if (failed && current()) paused = true; },
    // A failed opening has no usable playhead. Accumulate deliberate skips
    // from the requested start, even before the first retry has metadata.
    skip: (delta: number) => {
      if (!failed || playedHeight || !current() || !Number.isFinite(delta)) return false;
      const at = viewerTime ?? pendingStart() ?? position ?? 0;
      const limit = Number.isFinite(duration) && duration > 0 ? duration - 0.25 : Infinity;
      forgetAnswer();
      viewerTime = Math.max(0, Math.min(limit, at + delta));
      return true;
    },
    viewerSeek: (time: number) => {
      forgetAnswer();
      if (!current() || !Number.isFinite(time) || time < 0 ||
          (Number.isFinite(duration) && duration > 0 ? time >= duration : !failed)) return;
      if (failed) viewerTime = time;
      else viewerJump = time;
    },
    unanswered,
    stall: (loading = false) => { if (!holding || !loading) void retry(loading); },
    refusedWhilePaused: () => { paused = failed = refused = true; },
    progress: (seconds: number) => {
      if ((!chain && !direct?.rearm) || pending || heldReply || rearmed || !current() || !playedHeight) return;
      movingSeconds += seconds;
      if (movingSeconds < (networkReturn ? 15 : 60) || !guard.automatic()) return;
      if (networkReturn) {
        // A separate interruption can occur well within a minute. Require
        // movement past the broken spot, and bound repairs even on a flaky link.
        if (video.currentTime <= networkReturn.spot) return;
        const now = Date.now();
        while (recentRearms.length && now - recentRearms[0] >= 600_000) recentRearms.shift();
        if (recentRearms.length >= 4) return;
        recentRearms.push(now);
        networkReturn = undefined;
      }
      rearmed = true;
      if (chain) chain.returned = false;
      direct?.rearm?.(url);
    },
    resuming: () => resumedAt !== null && resumedAt === video.currentTime && resumedAt < video.duration,
    fail: () => {
      if (video.error?.code === 1) return;
      if (!failed) {
        failurePause = video.paused && !paused;
        if (seeking || video.seeking) {
          viewerTime ??= viewerJump;
          returning = !!networkReturn && viewerTime === undefined && pendingStart() !== undefined;
        }
        if (fileAccessDenied(video.error)) forgetAnswer();
        else if (!paused && !seeking && current()) answered = captureEnd();
      }
      failed = true;
      if (heldReply && !paused && !deferred()) useHeldReply();
      else void retry();
      if (controller?.video === video) controller.refreshRecovery?.();
    },
  };
}

function playbackAudioAllowed(video: HTMLVideoElement, guard: NonNullable<PlayOptions["continuity"]>) {
  return !guard.language || (playedHeight !== null && sessionOptions.item?.type === "series" &&
    !sessionOptions.live && !sessionOptions.privatePlayback) || matchesAudio(video, guard.language, guard.allowUnknownAudio);
}

/** Advance to the next source in the fallback chain, rebuilding media on a fresh <video> in place. Returns
 *  false (and does nothing) when the chain is exhausted, so the caller can show its terminal error. `reason`
 *  drives an honest toast so the user understands WHY the source changed. */
function advanceSource(host: HTMLElement, reason: "decode" | "silent" | "manual" | "stall",
  settled?: { position: number | null; viewerTime?: number; duration: number; loading: boolean; expired: boolean;
    network?: NetworkReturn; reconnect: (request: NetworkReturn) => boolean; retryOpening: () => boolean; refusal?: () => boolean; teamOnly?: boolean }): boolean {
  if (host.classList.contains("pl-mini")) { close(); return true; }
  if (sessionOptions.protection !== undefined) return false;
  const guard = sessionOptions.continuity;
  const choose = () => {
    if (!guard) return false;
    if (sessionProgressAdmission() && guard.current()) {
      if (settled?.refusal) return settled.refusal();
      if (reason !== "manual" && offerInterruptedEnd()) return true;
      if (reason === "decode") chooseAfterFailure(guard);
      else guard.choose(reason === "stall" ? "stall" : undefined);
    }
    return true;
  };
  if (guard && (!sessionProgressAdmission() || !guard.current())) return false;
  if (episodeChain && episodeAdvance === "requested") return true;
  if (reason !== "manual" && sessionOptions.badSourceAutoRetry?.() === false) {
    // Leave temporary stalls alone and let the audio probe explain silence. A fatal error offers Sources.
    return reason === "decode" && choose();
  }
  const opening = !!episodeChain && !playedHeight;
  if (guard && (reason === "manual" || (!playedHeight && !opening) || !guard.automatic())) return choose();
  if (!episodeChain && sessionIndex >= sessionFallbacks.length - 1) return choose();
  const old = host.querySelector<HTMLVideoElement>("video");
  // A failed element can clear its clock or leave it at the pre-seek time.
  // The viewer's pending seek, including a jump to zero, takes precedence.
  const position = settled?.viewerTime ?? (old && old.currentTime > 0 ? old.currentTime : settled?.position ?? old?.currentTime ?? 0);
  const duration = old?.error && Number.isNaN(old.duration) ? settled?.duration ?? NaN : old?.duration ?? NaN;
  if (guard && !opening && (!old || !Number.isFinite(position) || position < 0 ||
    !Number.isFinite(duration) || position >= duration - (position === interruptedEnd?.position || episodeChain && settled?.viewerTime !== undefined ? 0 : 5) ||
    !playbackAudioAllowed(old, guard))) return choose();
  if (guard || reason === "stall" || (reason !== "manual" && sessionStallFloor !== null)) {
    // A failed hop target must not send a later automatic retry to a source the hop rejected. Keep
    // those sources in order for the viewer's Try Next Source button.
    const facts = sessionOptions.sourceFacts;
    if (!facts || !old) return choose();
    const label = facts.get(sessionFallbacks[sessionIndex])?.resolution ?? null;
    const picture = playingFloor(label, old.videoWidth, old.videoHeight);
    const floor = episodeChain ? Math.max(requiredFloor, playedFloor) : guard ? Math.max(playedFloor, picture ?? 0) :
      sessionStallFloor === null ? picture : Math.max(sessionStallFloor, picture ?? 0);
    // Expiry or a conflicting listing can invalidate one copy while another opens.
    const admitted = (url: string) => {
      if (guard?.allowsSource?.(url) === false) return;
      if ((settled?.refusal || settled?.teamOnly) && guard?.sameTeam && !guard.sameTeam(url)) return;
      if (guard?.copies || settled?.refusal) {
        const file = sessionOptions.recoveryForEpisode?.(url);
        if (!file?.current() || file.expired()) return;
      }
      return facts.get(url);
    };
    const pick = (read: typeof admitted) => {
      const target = hopTargetIndex(sessionFallbacks, sessionIndex, floor, read);
      if (!episodeChain || (target >= 0 && guard?.audioFallback?.(sessionFallbacks[target]) !== "last")) return target;
      const unlabelled = sessionFallbacks.findIndex((candidate, index) => {
        if (index <= sessionIndex) return false;
        const row = read(candidate);
        return !!row && !row.p2p && row.resolution === null &&
          (target < 0 || guard?.audioFallback?.(candidate) !== "last");
      });
      return unlabelled < 0 ? target : unlabelled;
    };
    let target = pick(admitted);
    if (episodeChain) {
      const url = sessionFallbacks[sessionIndex];
      // Only stalled or temporarily disconnected files can be revisited.
      // Silence, bad media and failed identity checks never earn another try.
      const retryable = reason === "stall" || (interruptedFileRead(old.error) && !settled?.expired);
      if (!retryable && episodeChain.proven?.url === url) episodeChain.proven = undefined;
      const previous = episodeChain.proven;
      if (playedHeight && retryable && (!previous ||
          playedFloor > previous.floor || (playedFloor === previous.floor && playedHeight > previous.height))) {
        // A failed sibling may never load metadata. Keep the length from
        // the file that actually played alongside its position.
        const network = settled?.network && { ...settled.network, duration };
        episodeChain.proven = { url, floor: playedFloor, height: playedHeight, network };
      }
      if (opening && reason === "stall" && settled?.loading) episodeChain.slow ??= url;
      if (opening && !episodeChain.proven && !episodeChain.returned) {
        if (settled?.network?.opening) {
          episodeChain.opening ??= { pending: [], next: [],
            freshListing: !/\b(?:408|425|429|5\d\d)\b/.test(old.error?.message ?? "") };
          episodeChain.opening.next.push(settled.network);
        }
        const first = episodeChain.opening?.next[0];
        if (first && (target < 0 || guard?.sameTeam?.(first.url) && !guard.sameTeam(sessionFallbacks[target]))) {
          // A ranked list can interleave teams. Do not promote a known
          // last-resort soundtrack ahead of a compatible alternative.
          const teammate = target < 0 ? -1 : pick(candidate =>
            guard?.sameTeam?.(candidate) && guard.audioFallback?.(candidate) !== "last" ? admitted(candidate) : undefined);
          if (teammate >= 0) target = teammate;
          else {
            episodeChain.returned = true;
            if (settled?.retryOpening()) return true;
            if (target < 0) return choose();
          }
        }
      }
      const best = episodeChain.proven?.url ?? episodeChain.slow;
      if (target < 0 && best && !settled?.refusal && !episodeChain.returned && (best !== url || !!episodeChain.proven)) {
        episodeChain.returned = true;
        const network = episodeChain.proven?.network;
        if (network) return settled?.reconnect(network) || choose();
        target = sessionFallbacks.push(best) - 1;
      }
      if (target < 0 && opening && !interruptedEnd && reason === "stall" && settled?.loading && !old.error) {
        controller?.toast("This source keeps buffering. Try another in Sources.");
        return false;
      }
    }
    if (target < 0) return choose();
    if (guard && !opening) {
      requiredHeight = episodeChain ? Math.max(requiredHeight ?? 0, playedHeight ?? 0) : playedHeight;
      requiredFloor = episodeChain ? Math.max(requiredFloor, playedFloor) : playedFloor;
      if (episodeChain) {
        episodeChain.start = position;
        episodeChain.requestedSeek = settled?.viewerTime;
      }
    }
    if (!episodeChain && (reason === "stall" || sessionStallFloor !== null)) sessionStallFloor = floor;
    const [chosen] = sessionFallbacks.splice(target, 1);
    sessionFallbacks.splice(sessionIndex + 1, 0, chosen);
  }
  sessionIndex += 1;
  return replaceSource(host, reason, Number.isFinite(position) ? position : 0);
}

function replaceSource(host: HTMLElement, reason: "decode" | "silent" | "manual" | "stall", resumeAt: number, recovered = false, networkReturn?: ReconnectBudget) {
  if (host.classList.contains("pl-mini")) { close(); return true; }
  const guard = sessionOptions.continuity;
  const nextUrl = sessionFallbacks[sessionIndex];
  const myToken = playToken;

  if (pendingSpot && (reason === "manual" || resumeAt > 0)) pendingSpot.stay = true;
  if (reason !== "manual" && sessionProgressAdmission()) guard?.replacing?.();
  // Tear down just the media (chrome/hls/subs/listeners), keep the overlay open, then rebuild on a new video.
  teardownMedia(host);
  subAbort = new AbortController();
  host.innerHTML = "";
  const source = beginSource(host, myToken, guard);
  const { vid, ownsPlay } = source;
  if (!recovered && !episodeChain && (guard || resumeAt > 1)) {
    vid.addEventListener(
      "loadedmetadata",
      () => {
        if (!ownsPlay()) return;
        if (isFinite(vid.duration) && resumeAt < vid.duration - 5) vid.currentTime = resumeAt;
        else guard?.choose();
      },
      { once: true },
    );
  }
  void mountAndLoad(source, nextUrl, sessionTitle, sessionOptions, reason !== "manual", recovered ? resumeAt : undefined, networkReturn).then(() => {
    if (!ownsPlay() || (recovered && sessionOptions.directRecovery)) return;
    if (reason === "silent")
      controller?.toast("This source's audio can't be decoded in the browser. Switched to another source.");
    else if (reason === "decode") controller?.toast("That source failed to play. Switched to another source.");
    else if (reason === "stall") {
      controller?.toast(STALL_HOP_MESSAGE);
      if (ownsPlay()) announce(host, STALL_HOP_MESSAGE);
    } else controller?.toast("Switched to another source.");
  });
  return true;
}

/** What a source's first frame reports: a file source's decoded picture size when it has one. */
function playedOutcome(vid: HTMLVideoElement, url: string): SourceOutcome {
  const width = vid.videoWidth;
  const height = vid.videoHeight;
  if (isHls(url) || !(width > 0) || !(height > 0)) return { kind: "played" };
  return { kind: "played", width, height };
}

/** Ask for the next episode to be prepared at forty percent of this play, and once more near the credits (a
 *  play that starts in the credits asks once). Each ask is the Detail surface's to act on or skip; one that
 *  throws never stops playback. */
function wireNextEpisodePreparation(vid: HTMLVideoElement, opts: PlayOptions, admitted: () => boolean): void {
  const prepare = opts.onPrepareNextEpisode;
  if (!prepare) return;
  vid.addEventListener("timeupdate", () => {
    if (sessionCreditsAsked) return;
    const position = vid.currentTime;
    const duration = vid.duration;
    const credits = nearCredits(position, duration);
    if (!credits && (sessionPrepareAsked || !preparationDue(position, duration))) return;
    if (!admitted() || networkOffline()) return;
    sessionCreditsAsked = credits;
    sessionPrepareAsked = true;
    try {
      prepare();
    } catch {
      // An observer must never break playback.
    }
  });
}

const STALL_HOP_MESSAGE = "That source stopped loading. Switched to another source.";

/** Ordinary fallback lists permit one stall hop. An admitted episode can try its remaining files
 *  at the same position, with a fresh load grace after every seek. A direct link can also use its
 *  own same-file retry budget, even in the closing seconds. */
function wireStallHop(host: HTMLElement, vid: HTMLVideoElement, opts: PlayOptions, isCurrentSource: () => boolean,
  recovery: ReturnType<typeof wireFileRecovery> | undefined, waitForPicture: boolean, waitingForPlaylist: () => boolean): void {
  const facts = opts.sourceFacts, guard = opts.continuity;
  const url = sessionFallbacks[sessionIndex];
  const review = opts.item && !opts.live && !isLiveType(opts.item.type) && !isHls(url) ? guard?.reviewLower : undefined;
  if ((!facts && !waitForPicture) || (sessionStallFloor !== null && !guard) || typeof window.setInterval !== "function") return;
  const filePlayback = !!guard && !!opts.item && !opts.live && !isLiveType(opts.item.type) && !isHls(url);
  let starvation = persistentBuffering();
  let warned = false;
  let clock = startStallClock(Date.now());
  let openingAt = clock.loadAt;
  let repeated = repeatedStalls();
  const restart = () => {
    if (!isCurrentSource()) return;
    dismissLower?.();
    repeated = repeatedStalls();
    starvation = persistentBuffering();
    clock = startStallClock(Date.now());
    openingAt = clock.loadAt;
  };
  vid.addEventListener("seeking", restart);
  if (recovery) vid.addEventListener("play", () => {
    // A background tab may have slept through every pause sample.
    if (recovery.resuming()) clock = { ...clock, fineAt: Date.now() };
    if (recovery.unanswered()) openingAt = Date.now();
  });
  const eligible = () => isCurrentSource() && host.querySelector("video") === vid && !document.hidden &&
    !vid.paused && !vid.ended && !vid.seeking && !vid.error && browserOnline() && vid.readyState < 3 &&
    Number.isFinite(vid.currentTime) && vid.currentTime > 0 && Number.isFinite(vid.duration) &&
    vid.currentTime < vid.duration - END_HOLD_SECONDS && !playerPopupOpen(host) &&
    !host.querySelector("#pl-still:not([hidden])") && sessionProgressAdmission() && guard?.current() &&
    guard.automatic() && playbackAudioAllowed(vid, guard) &&
    !subtitleTiming?.mount?.ratioId && !subtitleTiming?.delaySeconds;
  let expired: (() => boolean) | undefined;
  const watch = window.setInterval(() => {
    if (!isCurrentSource() || (sessionStallFloor !== null && !guard)) {
      window.clearInterval(watch);
      return;
    }
    const sample = {
      now: Date.now(),
      currentTime: vid.currentTime,
      duration: vid.duration,
      paused: vid.paused,
      ended: vid.ended,
      readyState: vid.readyState,
      online: browserOnline(),
    };
    const hidden = document.hidden && (!recovery || document.pictureInPictureElement !== vid);
    const blocked = hidden || waitingForPlaylist() || !!vid.error || !!dismissLower ||
      playerPopupOpen(host) || !!host.querySelector("#pl-still:not([hidden])");
    // A hidden tab may still be playing. It can earn back a retry through
    // actual media movement, without authorizing any background lookup.
    if (recovery && playedHeight && !sample.paused && !sample.ended && !vid.error &&
        !vid.seeking && sample.online && clock.lastTime !== null) {
      const delta = sample.currentTime - clock.lastTime;
      // Count only forward playback. A jump or a sleeping tab cannot earn a
      // second renewal or return by advancing the wall clock or the playhead.
      if (delta > 0 && delta <= (vid.playbackRate ?? 1) * 2) {
        recovery.progress(Math.min(1, delta / (vid.playbackRate ?? 1)));
      }
    }
    if (blocked || (vid.playbackRate ?? 1) <= 0) sample.paused = true;
    // Some WebKit network failures leave HAVE_FUTURE_DATA set forever.
    // For an admitted episode, require the playhead itself to advance.
    const closing = !!recovery && !!playedHeight && !vid.seeking && closingEpisode(sample.currentTime, sample.duration);
    const step = observeStall(clock, episodeChain ? { ...sample, readyState: 2 } : sample, closing || recovery?.resuming());
    clock = step.clock;
    const initialCopies = !episodeChain && !!guard?.copies;
    const unanswered = recovery?.unanswered();
    if (unanswered || (waitForPicture && (playedHeight === null || (initialCopies && sample.currentTime === 0)))) {
      if (sample.paused || !sample.online || networkOffline() || sample.ended) openingAt = sample.now;
      else if (unanswered && sample.now - openingAt >= 10_000) return recovery?.stall(true);
      else if (sample.now - openingAt >= LOAD_GRACE_SECONDS * 1000) {
        if (initialCopies) {
          openingAt = sample.now;
          if ((!sample.currentTime || step.due) && opts.badSourceAutoRetry?.() === true) recovery?.stall(true);
          return;
        }
        if (opts.badSourceAutoRetry?.() === false) {
          if (sample.readyState >= 3 && guard?.current()) {
            window.clearInterval(watch);
            guard.choose("stall");
          }
          return;
        }
        if (recovery && (sample.readyState < 3 || step.due)) return recovery.stall(true);
        if (advanceSource(host, "stall")) window.clearInterval(watch);
      }
      return;
    }
    if (!facts) { window.clearInterval(watch); return; }
    const settledSample = vid.seeking ? { ...sample, paused: true } : sample;
    const starved = filePlayback && !warned && starvation(settledSample, vid.playbackRate ?? 1);
    // Let the viewer finish reviewing. Once dismissed, 30 seconds of further
    // sustained buffering still takes the normal recovery path.
    if (dismissLower && expired?.()) dismissLower();
    if (dismissLower) { clock = { ...clock, fineAt: sample.now }; return; }
    // A mirror can fail before metadata, during its resume seek, or before any
    // decoded picture. Never require a second frame receipt to return to choices.
    if (step.due && recovery) return recovery.stall();
    if (step.due && sessionStallFloor !== null && filePlayback && sessionProgressAdmission() &&
        guard.current() && opts.badSourceAutoRetry?.() !== false) {
      window.clearInterval(watch);
      guard.choose("stall");
      return;
    }
    if (step.due && sessionStallFloor === null && advanceSource(host, "stall")) {
      window.clearInterval(watch);
      return;
    }
    if (!isCurrentSource() || sample.now - clock.loadAt < LOAD_GRACE_SECONDS * 1000) return;
    if (starved && filePlayback &&
        !blocked && sessionProgressAdmission() && guard.current() && playedHeight) {
      const automatic = !opts.viewerSelectedSource && opts.badSourceAutoRetry?.() !== false && eligible();
      if (automatic && recovery) return recovery.stall();
      if (automatic && sessionStallFloor !== null) {
        window.clearInterval(watch);
        guard.choose("stall");
        return;
      }
      if (automatic && advanceSource(host, "stall")) {
        window.clearInterval(watch);
        return;
      }
      if (!warned) {
        warned = true;
        controller?.toast("This source keeps buffering. Try another in Sources.");
      }
    }
    if (!review || lowerOffered || !repeated(settledSample) || !eligible()) return;
    const label = facts.get(url);
    const picture = decodedFloor(vid.videoWidth, vid.videoHeight);
    if (!playedHeight || !picture || !label?.resolution || label.p2p) return;
    const floor = Math.min(label.resolution, picture);
    if (sessionStallFloor === null && opts.badSourceAutoRetry?.() !== false &&
        hopTargetIndex(sessionFallbacks, sessionIndex, Math.max(playedFloor, label.resolution), candidate => facts.get(candidate)) >= 0) return;
    const choice = review(url, floor);
    if (!choice || !(choice.resolution > 0 && pictureClass(choice.resolution) < pictureClass(floor))) return;
    lowerOffered = true;
    const ends = sample.now + 45_000;
    expired = () => Date.now() >= ends || !eligible() || vid.currentTime !== sample.currentTime ||
      (decodedFloor(vid.videoWidth, vid.videoHeight) ?? 0) <= choice.resolution;
    offerLower(host, choice.resolution, () => !expired!() && choice.current(), () => choice.play(vid.currentTime));
  }, STALL_POLL_MS);
  stallWatch = watch;
}

/** Leave the video and its controls intact while the viewer considers this one row.
 *  Never attach a URL to the buttons or focus them as a side effect of buffering. */
function offerLower(host: HTMLElement, resolution: number, valid: () => boolean, play: () => void): void {
  if (host.classList.contains("pl-mini")) return;
  const box = document.createElement("div");
  box.className = "pl-notice";
  box.setAttribute("role", "group");
  box.setAttribute("aria-label", "Playback quality");
  Object.assign(box.style, { pointerEvents: "auto", top: "28%", width: "max-content" });
  const message = document.createElement("p");
  message.setAttribute("role", "status");
  message.setAttribute("aria-live", "polite");
  box.appendChild(message);
  const button = (label: string) => {
    const node = document.createElement("button");
    node.type = "button";
    node.className = "chip";
    node.style.margin = "0.25rem";
    node.textContent = label;
    box.appendChild(node);
    return node;
  };
  const review = button(`Review ${resolution}p`);
  const stay = button("Keep watching");
  const confirm = button(`Play ${resolution}p`);
  confirm.hidden = true;
  const close = () => {
    if (dismissLower !== close) return;
    dismissLower = null;
    document.removeEventListener("keydown", escape, { capture: true });
    if (box.contains(document.activeElement)) host.querySelector<HTMLElement>("#pl-play")?.focus();
    box.remove();
  };
  const escape = (event: KeyboardEvent) => {
    if (dismissLower !== close || event.key !== "Escape" || event.defaultPrevented || event.isComposing) return;
    event.preventDefault();
    event.stopImmediatePropagation();
    close();
  };
  dismissLower = close;
  document.addEventListener("keydown", escape, { capture: true });
  stay.addEventListener("click", close);
  review.addEventListener("click", () => {
    if (dismissLower !== close || !valid()) return close();
    message.textContent = `Switch to ${resolution}p from this source list and resume here?`;
    review.hidden = true;
    confirm.hidden = false;
    stay.focus();
  });
  confirm.addEventListener("click", () => {
    if (dismissLower !== close || confirm.hidden || !valid()) return close();
    close();
    play();
  });
  host.appendChild(box);
  window.setTimeout(() => {
    if (dismissLower === close && confirm.hidden) {
      message.textContent = "Playback has buffered twice. A lower resolution may use less data.";
    }
  }, ANNOUNCE_DELAY_MS);
}

/** Tell a screen reader `message` through a polite status region in the player (gone with the next source). The
 *  text lands a beat after the region, so it is read as a change. */
function announce(host: HTMLElement, message: string): void {
  const region = document.createElement("div");
  region.setAttribute("role", "status");
  region.setAttribute("aria-live", "polite");
  Object.assign(region.style, {
    position: "absolute",
    width: "1px",
    height: "1px",
    overflow: "hidden",
    clipPath: "inset(50%)",
    whiteSpace: "nowrap",
  });
  host.appendChild(region);
  window.setTimeout(() => {
    region.textContent = message;
  }, ANNOUNCE_DELAY_MS);
}

/** How long after a status region is added its text is set. */
const ANNOUNCE_DELAY_MS = 100;

/** Start `video` at this play's link time, once, when its source has loaded; true when it did. The time is spent
 *  either way, so a later fallback keeps the place playback reached. A time too near the end is not used, and the
 *  saved place applies as usual. */
function startAtLinkTime(video: HTMLVideoElement, token: number): boolean {
  const start = sessionStartSeconds;
  if (start === null || token !== playToken) return false;
  sessionStartSeconds = null;
  // The link parser maps t=0 to no offer. Only an explicit source change
  // supplies zero, which must not fall through to saved progress.
  if (start === 0) {
    if (episodeChain) episodeChain.start = 0;
    return true;
  }
  if (isFinite(video.duration) && start >= video.duration - START_END_MARGIN_SECONDS) return false;
  video.currentTime = start;
  if (episodeChain) episodeChain.start = start;
  return true;
}

/** A private session may read a saved place. A live link can only use its explicit start. */
function wireResume(video: HTMLVideoElement, item: CWItem | undefined, admitted: () => boolean, prepared: boolean,
  positioned: boolean, opening?: { time?: number; confirmed?: boolean }): void {
  const token = playToken;
  const requiredResume = positioned || (!!sessionOptions.continuity && !episodeChain && sessionIndex > 0);
  const resume = () => {
    const link = sessionStartSeconds;
    if (!admitted() || requiredResume || opening?.confirmed || startAtLinkTime(video, token) || !item) return;
    // A fallback may already have resumed at this play's actual position, ahead of any saved place.
    if (sessionOptions.providerBound || video.currentTime > 1) return;
    const pos = opening && link === null ? opening.time ?? 0 : cwPosition(item.resumeId ?? item.id);
    if (pos > 5 && (!isFinite(video.duration) || pos < video.duration - START_END_MARGIN_SECONDS)) {
      if (opening) opening.time = pos;
      video.currentTime = pos;
      if (episodeChain) episodeChain.start = pos;
    } else if (opening) opening.time = undefined;
  };
  if (prepared && video.readyState >= 1) resume();
  else video.addEventListener("loadedmetadata", resume, { once: true });
}

type ProgressSeek = { time?: number; current: () => boolean };

/** Throttle normal progress. A confirmed viewer seek can be followed immediately by Back or Next. */
function wireProgress(video: HTMLVideoElement, item: CWItem, admitted: () => boolean,
  canRecord: (confirmingPause?: boolean) => boolean = () => true, storyAhead: () => boolean = () => false,
  movieEnd: (() => void) | null = captureProgressAdmission(item).movieEnd ?? null,
  source?: () => string | undefined, motion?: (time?: number) => void, seek?: ProgressSeek,
  onProgressReady?: (reset: () => void, save: () => void) => void, nextAfterFinish?: () => string | undefined): () => void {
  let last = 0;
  let offered = false;
  let completed = false;
  let atCredits = false;
  const movingEnd = item.type === "series" && sessionOptions.onNextEpisode && !sessionOptions.protection
    ? movingEpisodeEnd(video) : undefined;
  const settled = () => !video.error && !video.seeking && Number.isFinite(video.duration) && video.duration > 0 &&
    Number.isFinite(video.currentTime) && video.currentTime >= 0 && video.currentTime <= video.duration + 0.25;

  video.addEventListener("seeking", () => { atCredits = false; motion?.(); });
  if (motion) video.addEventListener("pause", () => { if (!video.error) motion(); });
  const confirmed = sessionProgressAdmission.confirmed;
  let pausedAt: { position: number; time: number } | undefined;
  const update = (afterSeek = false, leaving = false, pauseTime?: number) => {
    if (afterSeek && seek?.time === undefined) return;
    if (!admitted() || !canRecord(pauseTime !== undefined) || video.ended || !settled()) return;
    if (seek?.time !== undefined && !seek.current()) return;
    const landed = seek?.time !== undefined && Math.abs(video.currentTime - seek.time) <= 0.25;
    if ((afterSeek || (leaving && seek?.time !== undefined)) && !landed) return;
    if (leaving && (completed || video.readyState < 2)) return;
    atCredits = video.currentTime >= video.duration * 0.95;
    // Jumping into the credits isn't evidence of watching them. Wait for
    // the clock to move off the target or for an actual end.
    if (landed && (video.readyState < 2 || atCredits)) {
      atCredits = false;
      return;
    }
    if (seek) seek.time = undefined;
    if (atCredits) {
      if (movingEnd?.()) motion?.(video.currentTime);
      return;
    }
    const now = Date.now();
    if (!leaving && !completed && !landed && now - last < 5000) return;
    // Replay on the very same element starts a new resume point, without reopening the Next prompt.
    completed = false;
    last = now;
    // Repeated hide or Back events on the same paused frame aren't new viewing.
    if (!video.paused || !confirmed || confirmed()) pausedAt = undefined;
    else if (pausedAt?.position !== video.currentTime) pausedAt = { position: video.currentTime, time: now };
    recordProgress(item, video.currentTime, video.duration, admitted, source?.(), nextAfterFinish, landed, leaving,
      pauseTime ?? pausedAt?.time);
  };
  video.addEventListener("timeupdate", () => update());
  const finish = () => {
    if (!admitted() || !canRecord() || completed || !video.ended || !settled()) return;
    if (video.currentTime + 0.25 < video.duration) {
      // A corroborated end during credits can hand off, but never invent progress.
      if (!offered && movingEnd?.() && !storyAhead()) {
        offered = true;
        advanceAfterEnded(admitted);
      }
      return;
    }
    completed = true;
    if (movieEnd && !offered && playedMovie(video)) movieEnd();
    recordProgress(item, video.duration, video.duration, admitted, source?.(), nextAfterFinish);
    if (offered || !admitted()) return;
    offered = true;
    advanceAfterEnded(admitted);
  };
  let endedWhileSeeking = false;
  video.addEventListener("ended", () => {
    // Some media elements report the end before their last range seek
    // settles. Never infer completion from a seek alone or from an old play.
    if (item.type === "series" && video.seeking && video.ended && !video.error && playedHeight &&
        !completed && admitted() && video.currentTime + 0.25 >= video.duration) endedWhileSeeking = true;
    else finish();
  });
  video.addEventListener("seeked", () => {
    if (!endedWhileSeeking) return update(true);
    endedWhileSeeking = false;
    queueMicrotask(() => { if (video.currentTime + 0.25 >= video.duration) finish(); });
  });
  // Backgrounding the tab and Back can come between the five-second samples.
  const flush = () => { if (confirmed && !confirmed() && !atCredits) update(false, true); };
  onProgressReady?.(() => { completed = offered = atCredits = false; }, flush);
  if (confirmed && subAbort) {
    // A paused video has no clock ticks after the viewer is confirmed. Save
    // at the pause, then publish only that same settled frame on the first reply.
    video.addEventListener("play", () => { pausedAt = undefined; }, { signal: subAbort.signal });
    video.addEventListener("pause", flush, { signal: subAbort.signal });
    window.addEventListener("vortx:playback-viewer-checked", () => {
      if (pausedAt === undefined || !confirmed()) return;
      const { position, time } = pausedAt;
      pausedAt = undefined;
      if (video.paused && video.currentTime === position && !atCredits) update(false, true, time);
    }, { signal: subAbort.signal });
    window.addEventListener("pagehide", flush, { signal: subAbort.signal });
    document.addEventListener("visibilitychange", () => {
      if (document.visibilityState === "hidden") flush();
    }, { signal: subAbort.signal });
  }
  return () => {
    flush();
    if (completed || !atCredits || video.ended || video.readyState < 2 || !settled() ||
        video.currentTime < video.duration * 0.95 || !admitted() || !canRecord() || storyAhead()) return;
    completed = true;
    recordProgress(item, video.currentTime, video.duration, admitted, source?.(), nextAfterFinish);
  };
}

/** Roll on to the next episode, through the controls so "Still watching?" can ask first after a long run. The
 *  play that follows is marked as this advance, so the count of episodes in a row carries on into it. */
function advanceAfterEnded(admitted: () => boolean): void {
  if (controller?.host?.classList.contains("pl-mini")) return close();
  const next = sessionOptions.onNextEpisode;
  const current = () => admitted() && episodeAdvance === "ready" && (sessionOptions.upNext?.automatic() ?? true);
  if (!current()) {
    // The listing can retire independently of the player. At EOF an unreadable
    // card has no safe target, so return to Detail without dispatching stale Next.
    if (next && hadUpNextCard && admitted() && episodeAdvance === "ready" &&
        sessionOptions.upNext && !sessionOptions.upNext.read()) close();
    return;
  }
  if (!next) return controller?.atFeatureEnd?.();
  const rollOn = (): void => {
    // Continue may arrive after a viewer change, a fallback or an explicit Next.
    if (!current()) return;
    episodeAdvance = "requested";
    bingeAdvancePending = true;
    next("eof");
  };
  if (controller) controller.atEpisodeEnd(rollOn);
  else rollOn();
}

// What a play session keeps for its controls across source fallbacks. "Still watching?" counts episodes that
// started by themselves: only the play the last episode rolled on to carries the count on, and any other start, or
// leaving the player, begins a new run. Automatic skip remembers the segments the viewer cancelled or that were
// skipped, so a replacement source never skips an intro the viewer chose to watch (the apps keep the same memory).
let bingeAdvancePending = false;
// Per play, including all its fallback sources. An explicit Next remains available after Stay here.
let episodeAdvance: "ready" | "stay" | "requested" = "ready";
let hadUpNextCard = false;
// Carry only a measured episode's interrupted playhead across rejected
// mirrors. Only a failure at the end with a verified next choice can count down.
// Neither the playhead nor an answered listing counts as completion.
let interruptedEnd: { position: number; duration: number; offered: boolean; ready?: () => boolean } | undefined;
function closingEpisode(position: number, duration: number): boolean {
  return sessionOptions.item?.type === "series" && !!sessionOptions.onNextEpisode && !!sessionOptions.onRetryEpisode &&
    Number.isFinite(duration) && duration >= 600 && position >= duration - END_HOLD_SECONDS && position < duration;
}
function offerInterruptedEnd(): boolean {
  const end = interruptedEnd;
  if (!end || !controller || episodeAdvance === "requested" || !sessionProgressAdmission() ||
      !sessionOptions.continuity?.current() || !sessionOptions.upNext?.read()) return false;
  if (end.offered) return true;
  end.offered = true;
  if (!controller.atEpisodeFailure?.()) {
    end.offered = false;
    return false;
  }
  if (controller.video.error) controller.video.pause();
  return true;
}
let sessionSpeed: SpeedMemory = {};
let sessionNight: NightMemory = {};
let sessionAutoSkip: AutoSkipState = autoSkipState();
const sessionAutoSkipMemory = {
  get: (): AutoSkipState => sessionAutoSkip,
  set: (next: AutoSkipState): void => {
    sessionAutoSkip = next;
  },
};

/** A play session starts: no automatic skip memory yet, and a new run unless the last episode rolled on to this. */
function beginSessionMemory(item: CWItem | undefined): void {
  hadUpNextCard = false;
  interruptedEnd = undefined;
  recentRearms.length = 0;
  sessionSpeed = {};
  sessionNight = {};
  sessionAutoSkip = autoSkipState();
  episodeAdvance = "ready";
  // An automatic request can fail before it opens the next episode. A different title
  // or a replay of the old episode must not inherit the unfinished request.
  const previous = sessionOptions.item;
  if (!bingeAdvancePending || !item || item.id !== previous?.id || item.type !== previous.type ||
      item.resumeId === previous.resumeId) resetBingeStreak();
  bingeAdvancePending = false;
}

/** The viewer left the player (Back, Escape, the TV remote's Back, a route or account change): the next title starts
 *  a new run, and this one's automatic skip memory goes. */
function endSessionMemory(): void {
  interruptedEnd = undefined;
  recentRearms.length = 0;
  sessionSpeed = {};
  sessionNight = {};
  sessionAutoSkip = autoSkipState();
  episodeAdvance = "ready";
  bingeAdvancePending = false;
  resetBingeStreak();
}

function isPlayerControlTarget(target: EventTarget | null): boolean {
  return target instanceof HTMLElement && typeof target.matches === "function" &&
    target.matches("button, a, [role=button], [role^=menuitem], input[type=range]");
}

const KEYBOARD_SEEK_SECONDS = 10;

/** A player menu or the subtitle ear bar is open: playback shortcuts wait until it closes. */
function playerPopupOpen(host: HTMLElement): boolean {
  return !!host.querySelector(".pb-overlay") || !!host.querySelector<HTMLElement>(".pl-menu:not([hidden])") || !!host.querySelector<HTMLElement>(".pl-earbar:not([hidden])");
}

/** Global keyboard shortcuts while the player overlay is open (the native <video> controls only respond
 *  when the element is focused): Space/K play-pause, J/L fixed ten-second seek, Left/Right seek by the
 *  Skip-step setting, Up/Down volume, H temporary speed, [ / ] playback speed, M mute, F fullscreen, P picture-in-picture,
 *  C toggle preferred subtitles, T subtitles menu, S skip the active segment, I playback settings, and N
 *  next episode when the current session supplies one. Escape is reserved for the control chrome's menu
 *  dismissal and the app-level player close handler. Playback shortcuts are suspended while a player menu
 *  or the subtitle ear bar is open. Removed on close so keys don't leak to surfaces below. */
function wireKeyboard(
  host: HTMLElement,
  video: HTMLVideoElement,
  selectSubtitle: (track: TextTrack | null) => void,
  canControl: () => boolean,
  changingEpisode: () => boolean,
  nextEpisode?: () => void,
): void {
  if (keyHandler) document.removeEventListener("keydown", keyHandler);
  const clickControl = (id: string): boolean => {
    const button = host.querySelector<HTMLElement>(`#${id}`);
    if (!button) return false;
    button.click();
    return true;
  };
  const clickVisibleControl = (id: string): boolean => {
    const button = host.querySelector<HTMLElement>(`#${id}`);
    if (!button || button.hidden) return false;
    button.click();
    return true;
  };
  const keyboardShortcutKey = playerShortcuts();
  const discreteKeys = new Set(["Space", "k", "KeyK", "c", "KeyC", "m", "KeyM", "f", "KeyF", "p", "KeyP", "n", "KeyN", "s", "KeyS", "t", "KeyT", "i", "KeyI"]);
  keyHandler = (e: KeyboardEvent) => {
    if (host.classList.contains("pl-mini")) return;
    const isEscape = e.code === "Escape" || e.key === "Escape";
    // Do not steal browser/app shortcuts, text editing, or native control activation. A focused seek
    // slider is a div role=slider, so its arrows intentionally continue to use the player shortcut.
    if (e.defaultPrevented || editingKey(e) || e.altKey || e.ctrlKey || e.metaKey ||
        e.shiftKey || (!isEscape && playerPopupOpen(host)) ||
        (!isEscape && isPlayerControlTarget(e.target))) return;
    const shortcut = keyboardShortcutKey(e);
    if (!canControl() && (document.hidden || (shortcut !== "n" && shortcut !== "KeyN") || !changingEpisode())) return;
    if (controller?.shortcutKey?.(e, shortcut)) return;
    if (e.repeat && discreteKeys.has(shortcut)) return;
    let handled = true;
    switch (shortcut) {
      case "KeyH":
      case "h":
        handled = !e.repeat && (controller?.holdKey(e) ?? false);
        break;
      case "Space":
      case "k":
      case "KeyK":
        if (!clickControl("pl-play")) {
          if (video.paused) void video.play().catch(() => undefined);
          else video.pause();
        }
        break;
      case "j":
      case "KeyJ":
      case "l":
      case "KeyL":
      case "ArrowLeft":
      case "ArrowRight": {
        const step = shortcut.startsWith("Arrow") ? getSettings().skipStep : KEYBOARD_SEEK_SECONDS;
        const back = shortcut === "ArrowLeft" || shortcut === "j" || shortcut === "KeyJ";
        handled = controller?.seekKey(e, back ? -step : step) ?? false;
        break;
      }
      case "ArrowUp":
        changeVolume(video, 0.1);
        break;
      case "ArrowDown":
        changeVolume(video, -0.1);
        break;
      case "BracketRight":
      case "]":
        handled = controller?.stepSpeed(1) ?? false;
        break;
      case "BracketLeft":
      case "[":
        handled = controller?.stepSpeed(-1) ?? false;
        break;
      case "KeyC":
      case "c":
        handled = togglePreferredSubtitle(video, selectSubtitle);
        break;
      case "KeyM":
      case "m":
        if (!clickControl("pl-mute")) video.muted = !video.muted;
        break;
      case "KeyF":
      case "f":
        if (!clickControl("pl-fs")) {
          if (document.fullscreenElement) void document.exitFullscreen().catch(() => undefined);
          else if (typeof video.requestFullscreen === "function") void video.requestFullscreen().catch(() => undefined);
          else handled = false;
        }
        break;
      case "KeyP":
      case "p":
        // The mounted button owns the exact video, viewer and output checks.
        handled = clickVisibleControl("pl-pip");
        break;
      case "KeyN":
      case "n":
        // Next episode (series only; a no-op for movies / the last episode).
        if (nextEpisode) {
          if (!clickControl("pl-next")) nextEpisode();
        }
        else handled = false;
        break;
      case "KeyS":
      case "s":
        handled = clickVisibleControl("pl-skipseg") || !!controller?.manualSkip?.();
        break;
      case "KeyT":
      case "t":
        handled = clickControl("pl-subs-btn");
        break;
      case "KeyI":
      case "i":
        handled = clickControl("pl-settings-btn");
        break;
      default:
        handled = false;
    }
    if (handled) e.preventDefault();
  };
  document.addEventListener("keydown", keyHandler);
}

type SelectableSubtitleTrack = Pick<TextTrack, "language" | "mode"> & { label?: string; forced?: boolean };

function forcedCaption(track: { kind?: string; label?: string; forced?: boolean }): boolean {
  // Native players can expose a forced kind. Elsewhere the HLS flag belongs to the exact track node.
  return track.kind === "forced" || track.forced === true ||
    !!hls?.subtitleTracks?.some(row => row.forced === true && row.trackNode?.track === track) ||
    /\bforced\b/i.test(track.label ?? "");
}

function captionRole(track: { kind?: string; label?: string; forced?: boolean }, mode: SubtitlesMode): boolean {
  return !/\bcommentary\b/i.test(track.label ?? "") && forcedCaption(track) === (mode === "forced");
}

function isSDH(track: { kind?: string; label?: string; sdh?: boolean }): boolean {
  return sdhCaption(track) || !!hls?.subtitleTracks?.some(row => row.trackNode?.track === track &&
    /(?:^|,)public\.accessibility\.(?:transcribes-spoken-dialog|describes-music-and-sound)(?:,|$)/i.test(row.characteristics ?? ""));
}

function primaryLanguage(tag: string): string {
  return tag.split("-", 1)[0] ?? "";
}

/** A browser or HLS track can contradict a single advertised language. Browsers
 *  without a track API have only the installation's unambiguous audio tag. */
function matchesAudio(video: HTMLVideoElement, expected: string, allowUnknown = false): boolean {
  if (allowUnknown) {
    const audio = episodeAudio(video);
    return audio !== undefined && (!expected || audio === "" || audio === expected);
  }
  const tracks = (video as HTMLVideoElement & {
    audioTracks?: ArrayLike<{ enabled: boolean; language?: string }>;
  }).audioTracks;
  const enabled = tracks ? Array.from(tracks).filter(track => track.enabled) : [];
  const matches = (language?: string) => !!language && primaryLanguage(subtitleLanguage(language)) === expected;
  if (tracks?.length && (enabled.length !== 1 || !matches(enabled[0].language))) return false;
  return !hls?.audioTracks?.length || matches(hls.audioTracks[hls.audioTrack]?.lang);
}

type NativeAudio = { enabled: boolean; original?: boolean; language?: string; label?: string; kind?: string };
function nativeAudio(video: HTMLVideoElement) {
  return (video as HTMLVideoElement & { audioTracks?: ArrayLike<NativeAudio> & EventTarget }).audioTracks;
}

const auxiliaryAudio = /commentary|audio[ ._-]*descriptions?|descriptive[ ._-]*audio|describes-video|descriptions|main-desc\b/i;
// The enabled main track is a live language hint, not the identity of the file.
// An ambiguous inventory cannot prove a different language. An explicitly
// labelled extra is not the main rendition to select automatically.
function episodeAudio(video: HTMLVideoElement) {
  const rendition = hls?.audioTracks?.[hls.audioTrack];
  const enabled = Array.from(nativeAudio(video) ?? []).filter(track => track.enabled);
  const track = rendition ? { kind: rendition.characteristics, language: rendition.lang, label: rendition.name }
    : enabled.length === 1 ? enabled[0] : undefined;
  if (!track) return "";
  if (auxiliaryAudio.test([track.kind, track.label].join(" "))) return;
  const tag = baseLanguage(subtitleLanguage(track.language ?? ""));
  const label = baseLanguage(subtitleLanguage("", track.label));
  if (!tag || /^(?:und|mul|mis|zxx|q[a-t][a-z])$/.test(tag)) return label;
  return label && tag !== label ? "" : tag;
}

function mainEnglishTrack(video: HTMLVideoElement): NativeAudio | undefined {
  if (hls) return;
  const enabled = Array.from(nativeAudio(video) ?? []).filter(track => track.enabled === true);
  if (enabled.length !== 1) return;
  const track = enabled[0], kind = track.kind?.toLowerCase(), label = track.label ?? "";
  if (kind ? kind !== "main" && kind !== "original" : !track.original && !/^(?:main|original)$/i.test(label)) return;
  const words = label.toLowerCase().match(/\p{L}+/gu) ?? [];
  if (words.some(word => !/^(?:main|original|english|eng|en|us|gb|uk|stereo|surround|aac|opus|flac)$/.test(word))) return;
  return /^(?:eng|english|en(?:[-_][a-z0-9]{2,8})*)$/i.test(track.language ?? "") ? track : undefined;
}

// A manual correction belongs to this play, not to a numeric index that can change on the next source.
let manualAudio: { key: string; ordinal: number; language?: string } | null = null;
function audioSelection(video: HTMLVideoElement, ownsPlay: () => boolean, requiredLanguage?: string,
    station?: () => LiveStationPanel | undefined, sameRelease = false, episode = false) {
  let applied: { track: object; key: string; reason: string } | undefined;
  let rejected: object | undefined;
  const inventory = () => {
    const engine = hls;
    const native = Array.from(nativeAudio(video) ?? []);
    const rows = engine?.audioTracks?.length
      ? engine.audioTracks.map((track, i) => ({
          track, label: track.name || "", language: track.lang || "", role: track.characteristics || "",
          original: false, active: engine.audioTrack === i, enable: () => { engine.audioTrack = i; },
        }))
      : native.map(track => ({
          track, label: track.label || "", language: track.language || "", role: track.kind || "",
          original: track.original === true || track.kind === "original", active: track.enabled, enable: () => {
            track.enabled = true;
            if (track.enabled) for (const other of native) if (other !== track && other.enabled) other.enabled = false;
          },
        }));
    return rows.map(row => ({
      ...row, key: JSON.stringify([subtitleLanguage(row.language), row.label, row.role, row.original]),
      extra: auxiliaryAudio.test(row.role + " " + row.label),
    }));
  };
  type Row = ReturnType<typeof inventory>[number];
  const apply = (row: Row, reason: string, manual = false) => {
    if (!ownsPlay()) return;
    const rows = inventory();
    const current = rows.find(item => item.track === row.track && item.key === row.key);
    if (!current) return;
    try {
      if (!current.active) current.enable();
      if (!inventory().some(row => row.track === current.track && row.active)) {
        rejected = current.track;
        return;
      }
    } catch { rejected = current.track; return; }
    rejected = undefined;
    if (manual) {
      keepSource();
      // Track indexes can change across copies. Only count among identical
      // labels, roles and languages when the viewer picked a duplicate.
      const ordinal = rows.filter(item => item.key === current.key).indexOf(current);
      manualAudio = { key: current.language || current.label ? current.key : "", ordinal, language: episodeAudio(video) };
      const panel = !current.extra && station?.();
      if (panel && !document.hidden && current.language &&
          !panel.save({ language: subtitleLanguage(current.language) })) controller?.toast("Audio language changed for this playback only.");
    }
    applied = { track: current.track, key: current.key, reason };
  };
  const select = () => {
    if (!ownsPlay()) return;
    const rows = inventory();
    if (manualAudio !== null) {
      const choice = manualAudio;
      const matches = rows.filter(row => row.key === choice.key);
      const pick = matches[choice.ordinal] ?? matches[0] ?? (episode && choice.language &&
        rows.find(row => !row.extra && baseLanguage(subtitleLanguage(row.language, row.label)) === choice.language));
      if (pick) apply(pick, "Your choice");
    } else {
      const settings = trackSettings();
      const main = rows.filter(row => !row.extra);
      const language = station?.()?.read()?.language;
      const preferred = language && languagePick(main, language);
      const pick = preferred ? { track: preferred.track, reason: "Channel language" } :
        sameRelease && requiredLanguage ? languagePick(main, requiredLanguage) : audioPick(rows, settings);
      if (pick && (!requiredLanguage || baseLanguage(subtitleLanguage(pick.track.language, pick.track.label)) === requiredLanguage)) {
        apply(pick.track, pick.reason);
      }
    }
    controller?.setHls(hls);
  };
  const menu = () => {
    const rows = ownsPlay() ? inventory() : [];
    const active = rows.find(row => row.active);
    return {
      reason: rejected && rows.some(row => row.track === rejected && !row.active) ?
        "This player could not switch audio. Try a different source." :
        active && applied?.track === active.track ? applied.reason :
        !rows.length ? (document.documentElement?.classList?.contains("tv") ?
          "Audio is managed by this TV. Choose another source for a different language." :
          "Audio is managed by the browser") : active ? "Source or browser choice" : "No active track reported",
      tracks: rows.map((row, i) => {
        const tag = subtitleLanguage(row.language, row.label).toUpperCase();
        const name = row.label || tag || "Audio " + (i + 1);
        const suffix = tag.includes("-") && !name.toUpperCase().includes(tag) ? " · " + tag : "";
        const number = rows.some(r => r !== row && r.label === row.label &&
          subtitleLanguage(r.language, r.label) === tag.toLowerCase()) ? " (" + (i + 1) + ")" : "";
        return { label: name + suffix + number, active: row.active, choose: () => apply(row, "Your choice", true) };
      }),
    };
  };
  const viewerChoice = () => manualAudio !== null && inventory().some(row =>
    row.active && row.track === applied?.track && row.key === applied.key);
  return { select, menu, viewerChoice };
}

function selectableSubtitleTracks(video: HTMLVideoElement): TextTrack[] {
  return Array.from(video.textTracks).filter(track => ["subtitles", "captions", "forced"].includes(track.kind));
}

function togglePreferredSubtitle(video: HTMLVideoElement, selectSubtitle: (track: TextTrack | null) => void): boolean {
  const settings = trackSettings();
  const tracks = selectableSubtitleTracks(video).filter(track => !needsMemberChoice.has(track) &&
    captionRole(track, settings.subtitlesMode));
  const preferred = languagePick(tracks, settings.subtitleLang, settings.subtitleFallbackLang, settings.sdh, isSDH)?.track;
  if (!preferred) return false;
  selectSubtitle(preferred.mode === "showing" ? null : preferred);
  return true;
}

/** Apply the persisted subtitle policy to the tracks attached so far. `allowFallback` is false while
 *  earlier listed files may still arrive, so the first listed track is chosen only once all have settled. */
function applySubtitlePreference(
  tracks: ArrayLike<SelectableSubtitleTrack>,
  mode: SubtitlesMode,
  preferredLanguage: string,
  allowFallback = true,
  backupLanguage = "",
  sdh: SDHChoice = "auto",
): string {
  const available = Array.from(tracks);
  const candidates = available.filter(track => captionRole(track, mode) &&
    compatibleScript(track, preferredLanguage, backupLanguage));
  const pick = languagePick(candidates, preferredLanguage, backupLanguage, sdh, isSDH);
  const selected = mode === "off" ? undefined : pick?.track ?? (allowFallback ? candidates[0] : undefined);
  for (const track of available) track.mode = track === selected ? "showing" : "disabled";
  if (mode === "off") return "Subtitles off";
  if (mode === "forced") return selected ? "Forced subtitles" : "No forced subtitles available";
  return pick?.reason ?? (selected ? "First available subtitle" : "No matching subtitle");
}

/** Retain the selected add-on file even when a different language filter applies on the next source. */
function listedSubtitles(subs: SubtitleTrack[]): SubtitleTrack[] {
  const settings = trackSettings();
  const choice = liveSubtitleTiming()?.choice;
  return keepingPreferredSubtitleLanguages(subs, settings.subtitleLang, settings.subOnlyPreferred, sub => sub.lang,
    settings.subtitleFallbackLang, (sub, index) => forcedCaption(sub) || (choice?.kind === "app" && choice.index === index));
}

interface AttachedSubtitle {
  index: number;
  element: HTMLTrackElement;
}

/** A subtitle file the player attached to the current source: its key (a kind prefix and a hash of its
 *  address, never the address), language, label, the cues parsed from its text (plain text, for the timing
 *  tools), and the TextTrack the browser made from it. Timing rewrites this track's cues in place. */
export interface AppSubtitle {
  readonly key: string;
  readonly own?: OwnSubtitleFile;
  readonly sourceNumber?: number;
  readonly lang: string;
  readonly label: string;
  readonly cues: readonly Cue[];
  readonly track: TextTrack;
  readonly archive?: boolean;
  readonly index?: number; // Position in this play's unfiltered add-on list, never a browser track ID.
}

// These members are listed in the CC menu but never candidates for automatic selection.
const needsMemberChoice = new WeakSet<TextTrack>();

/** Only admitted tracks need a blob URL. Archive members render directly from their parsed cues. */
interface LoadedSubtitleFile {
  readonly member?: string;
  readonly choose?: boolean;
  readonly matched?: boolean;
  readonly vtt?: string;
  readonly cues: readonly Cue[];
  readonly key: string;
}

/** Add subtitle <track>s to the video; the player's CC menu then exposes them to pick one. Files are
 *  fetched in parallel and each track attaches as soon as its file is ready, in list order, so one slow
 *  add-on never holds up the rest. A file that is not a subtitle adds nothing. */
async function addSubtitleTracks(
  video: HTMLVideoElement,
  subs: SubtitleTrack[],
  isCurrentSource: () => boolean = () => true,
  shouldApplyPreference: (allSettled: boolean) => boolean = () => true,
  onTracksChanged: (unlisted: number) => void = () => undefined,
  onAttached: (sub: AppSubtitle, element: HTMLTrackElement) => void = () => undefined,
  original = subs,
  applyPolicy?: (settled: boolean) => void,
  episode?: SubtitleEpisode,
  showRoles = false,
  attached: AttachedSubtitle[] = [],
): Promise<void> {
  let pending = subs.length;
  const indices = subs.map(sub => original.indexOf(sub));
  const choice = liveSubtitleTiming()?.choice;
  const selected = choice?.kind === "app" && choice.manual ? choice : null;
  const languages = subs.map(sub => baseLanguage(sub.lang));
  const settings = trackSettings();
  const preferred = languagePick(subs.map((sub, index) => ({
    index, language: sub.lang, label: sub.label, forced: sub.forcedLines,
  })).filter(row => captionRole(row, settings.subtitlesMode)),
    settings.subtitleLang, settings.subtitleFallbackLang, settings.sdh)?.track.index;
  const priority = (i: number) => indices[i] === selected?.index ? 2 : i === preferred ? 1 : 0;
  const order = subs.map((_, i) => i).sort((a, b) => priority(b) - priority(a));
  // Reserve one place per original response so the fastest pack cannot crowd out other files.
  // Fill spare places in listing order only after all responses have settled.
  const reserved = new Set(order.filter((i, n) => n < WEB_MAX_TRACKS &&
    order.slice(0, n).filter(j => languages[j] === languages[i]).length < WEB_MAX_PER_LANGUAGE));
  const waiting = subs.map(() => [] as { file: LoadedSubtitleFile; position: number; priority: number }[]);
  const attachNext = (index: number) => {
    const count = attached.filter(row => baseLanguage(row.element.srclang) === languages[index]).length;
    if (attached.length >= WEB_MAX_TRACKS || count >= WEB_MAX_PER_LANGUAGE) return false;
    const next = waiting[index].shift();
    if (!next) return false;
    const { file, position } = next;
    const row = subs[index];
    const sub = file.member ? { ...row, label: file.member } :
      showRoles && row.forcedLines ? { ...row, label: (row.label || row.lang.toUpperCase()) + " · Forced" } : row;
    const element = attachSubtitleTrack(video, attached, position, sub, subtitleBlob(file.vtt ?? cuesToVtt(file.cues)));
    if (file.choose) needsMemberChoice.add(element.track);
    onAttached(appSubtitle(sub, file, element, indices[index]), element);
    return true;
  };
  const settle = (index: number, files: LoadedSubtitleFile[] | null) => {
    pending -= 1;
    if (!isCurrentSource()) return;
    if (files?.length) {
      waiting[index] = files.map((file, i) => ({
        file, position: index + i / files.length,
        priority: file.key === selected?.key ? 2 : file.matched ? 1 : 0,
      })).sort((a, b) => b.priority - a.priority);
      if (reserved.has(index)) attachNext(index);
    }
    if (!pending) for (const i of order) while (attachNext(i)) { /* fill available places */ }
    const applyPreference = shouldApplyPreference(pending === 0);
    if (applyPreference && applyPolicy) applyPolicy(pending === 0);
    else if (applyPreference) {
      const settings = trackSettings();
      const tracks = attached.map(({ element }) => element.track).filter(track => !needsMemberChoice.has(track));
      applySubtitlePreference(tracks, settings.subtitlesMode, settings.subtitleLang, pending === 0, settings.subtitleFallbackLang, settings.sdh);
    }
    if (files?.length || applyPreference) onTracksChanged(pending ? 0 : waiting.reduce((sum, group) => sum + group.length, 0));
  };
  await Promise.all(subs.map(async (sub, index) => settle(index, await loadSubtitleFile(sub, indices[index], episode, isCurrentSource))));
}

/** Attach one track before any later listed track already attached, and before the viewer's own files,
 *  starting disabled. Keep one ordered list of mounted files for indexed and direct captions.
 *  The track's source is written once. Timing changes its cues in place. */
function attachSubtitleTrack(
  video: HTMLVideoElement,
  attached: AttachedSubtitle[],
  index: number,
  sub: SubtitleTrack,
  url: string,
): HTMLTrackElement {
  const element = document.createElement("track");
  element.kind = "subtitles";
  element.srclang = sub.lang;
  element.label = sub.label || sub.lang.toUpperCase();
  element.src = url;
  const at = attached.findIndex((entry) => entry.index > index);
  // Before a later listed add-on track, else before the viewer's own files, which always end the list.
  const before = at >= 0 ? attached[at].element : ownTrackElements.get(video)?.[0];
  if (before) video.insertBefore(element, before);
  else video.appendChild(element);
  element.track.mode = "disabled";
  const position = at >= 0 ? at : attached.length;
  attached.splice(position, 0, { index, element });
  return element;
}

function appSubtitle(sub: SubtitleTrack, file: LoadedSubtitleFile, element: HTMLTrackElement, index: number): AppSubtitle {
  return Object.freeze({ index, sourceNumber: sub.sourceNumber, archive: !!file.member, key: file.key, lang: sub.lang,
    label: element.label, cues: file.cues, track: element.track });
}

function subtitleBlob(vtt: string): string {
  const url = URL.createObjectURL(new Blob([vtt], { type: "text/vtt" }));
  subtitleBlobs.push(url);
  return url;
}

async function archiveSubtitles(
  bytes: Uint8Array, sub: SubtitleTrack, index: number, episode: SubtitleEpisode | undefined,
  signal: AbortSignal, current: () => boolean,
): Promise<LoadedSubtitleFile[] | null> {
  const members = await readSubtitleArchive(bytes, signal);
  const files = [];
  for (const { name, bytes, checksum } of members) {
    if (signal.aborted || !current()) return null;
    const text = decodeSubtitleBytes(bytes);
    const parsed = text && parseSubtitle(text);
    if (!parsed) return null;
    const match = memberMatch(name, episode, sub.lang, baseLanguage);
    if (match === "exclude") continue;
    const digest = await addonSubtitleKey(JSON.stringify([sub.url, name, text]), index);
    // Without Web Crypto the # key is already session-only. A pack's index alone cannot
    // distinguish two cuts or survive an archive whose members arrive in a different order.
    const key = digest.includes("#") ? `${digest}:${checksum}:${name}` : digest;
    files.push({ member: name, cues: parsed.cues, key, match });
  }
  if (signal.aborted || !current()) return null;
  const unique = files.filter(file => file.match === "match").length === 1;
  return files.map(({ member, cues, key, match }) => ({
    member, cues, key, matched: match === "match", choose: !unique || match !== "match",
  }));
}

/** Fetch a subtitle file, convert it to WebVTT, and return a blob: URL for a <track> with the file's cues
 *  and key. Null for a failed fetch, a file over VIEWER_FILE_MAX_BYTES (refused before it is parsed), bytes
 *  that do not decode as text, text that is not SRT, WebVTT or ASS (decided from the content, not the URL),
 *  or a play session that ended meanwhile. */
async function loadSubtitleFile(
  sub: SubtitleTrack, index: number, episode: SubtitleEpisode | undefined, current: () => boolean, streamFile = false,
): Promise<LoadedSubtitleFile[] | null> {
  const abortCtrl = new AbortController();
  const timer = setTimeout(() => abortCtrl.abort(), 12_000);
  // Also abort if the player session ends while this fetch is in flight, so it can't push a stale blob URL.
  const sourceSignal = subAbort?.signal;
  const abort = () => abortCtrl.abort();
  sourceSignal?.addEventListener("abort", abort, { once: true });
  try {
    if (streamFile && !current()) return null;
    const res = await fetch(sub.url, streamFile
      ? { signal: abortCtrl.signal, credentials: "omit", redirect: "error", referrerPolicy: "no-referrer", cache: "no-store" }
      : { signal: abortCtrl.signal });
    if (!res.ok) return null;
    const bytes = await readCappedBytes(res, VIEWER_FILE_MAX_BYTES, abortCtrl.signal);
    if (!bytes || abortCtrl.signal.aborted || !current()) return null;
    if (zipSignature(bytes)) return streamFile ? null : await archiveSubtitles(bytes, sub, index, episode, abortCtrl.signal, current);
    const text = decodeSubtitleBytes(bytes);
    const vtt = text === null ? null : subtitleTextToVtt(text);
    if (text === null || vtt === null) return null;
    const key = await addonSubtitleKey(streamFile ? "stream\u0000" + sub.url : sub.url, index);
    if (abortCtrl.signal.aborted || !current()) return null;
    return [{ vtt, cues: parseSubtitle(text)?.cues ?? [], key }];
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
    sourceSignal?.removeEventListener("abort", abort);
  }
}

/** An add-on file's subtitle key: the add-on prefix and the SHA-256 of its address, so the address itself is
 *  never kept or saved. Where the browser has no Web Crypto (an insecure page), the key is the file's place
 *  in this session's list, which the timing store refuses: timing then works for this play session only. */
async function addonSubtitleKey(url: string, index: number): Promise<string> {
  const subtle = globalThis.crypto?.subtle;
  if (subtle) {
    try {
      const digest = new Uint8Array(await subtle.digest("SHA-256", new TextEncoder().encode(url)));
      return SUBTITLE_KEY_PREFIXES.addon + Array.from(digest, (byte) => byte.toString(16).padStart(2, "0")).join("");
    } catch {
      // Fall through to a key for this session only.
    }
  }
  return `${SUBTITLE_KEY_PREFIXES.addon}#${index}`;
}

// ---- Own subtitle files (design S6) ---------------------------------------------------------------------
//
// A file the viewer picks in the Subtitles menu or drops on the player is read in memory (subtitleFile.ts),
// kept in the play session so it survives a source fallback, and dropped with the session when the title
// ends. Its track is built from the WebVTT of its plain cues and named by its file name, as text. Nothing
// about it is sent or saved except its hand timing, under "file:" and the hash of its bytes.

/** Own files kept for one title; one more is refused with N_SUB_LIMIT. */
const OWN_FILES_PER_TITLE_MAX = 8;

/** Each source's own-file track elements, in the order added: add-on tracks are attached before them. */
const ownTrackElements = new WeakMap<HTMLVideoElement, readonly HTMLTrackElement[]>();
/** The current source's way to attach (once) and show an own file; set per source, cleared in teardownMedia. */
let sourceOwnFileSink: ((own: OwnSubtitleFile, show: boolean) => void) | null = null;
// Reads can finish out of order or on a fallback. A later viewer choice, including Off, wins.
let subtitleSelection = 0;

/** Read a picked or dropped file for the current play session, then attach it to the current source and show
 *  it. A refused file adds nothing and says why; the same file again shows its track; a read that ends after
 *  the title ended is dropped without a word. */
async function addOwnSubtitleFile(file: SubtitleFileInput): Promise<void> {
  const token = playToken;
  const pending = liveSubtitleTiming()?.pendingReads;
  if (!pending) return;
  const selection = ++subtitleSelection;
  const removed = new Set<string>();
  pending.add(removed);
  let result: SubtitleFileResult;
  try { result = await readSubtitleFile(file); }
  finally { pending.delete(removed); }
  const session = liveSubtitleTiming();
  if (token !== playToken || !session || !sessionProgressAdmission() ||
    (sessionOptions.continuity && !sessionOptions.continuity.current())) return;
  if (!result.ok) {
    controller?.timingNotice(result.reason === "tooBig" ? TIMING_COPY.N_FILE_TOO_BIG : TIMING_COPY.N_FILE_UNREADABLE);
    return;
  }
  if (removed.has(result.sub.key)) return;
  const own = session.ownFiles.find((kept) => kept.key === result.sub.key);
  if (!own && session.ownFiles.length >= OWN_FILES_PER_TITLE_MAX) {
    controller?.timingNotice(TIMING_COPY.N_SUB_LIMIT);
    return;
  }
  if (!own) subtitleTiming = { ...session, ownFiles: [...session.ownFiles, result.sub] };
  sourceOwnFileSink?.(own ?? result.sub, selection === subtitleSelection);
  controller?.timingNotice(TIMING_COPY.N_FILE_ADDED);
}

/** Attach an own file's track to a source's video, after every add-on track, starting disabled. Its source is
 *  a blob: URL of the file's WebVTT, released with the source, and written once. */
function attachOwnSubtitleTrack(
  video: HTMLVideoElement,
  own: OwnSubtitleFile,
): { sub: AppSubtitle; element: HTMLTrackElement } {
  const url = URL.createObjectURL(new Blob([own.vtt], { type: "text/vtt" }));
  subtitleBlobs.push(url);
  const element = document.createElement("track");
  element.kind = "subtitles";
  element.label = own.label;
  if (own.lang) element.srclang = own.lang;
  element.src = url;
  video.appendChild(element);
  element.track.mode = "disabled";
  ownTrackElements.set(video, [...(ownTrackElements.get(video) ?? []), element]);
  const { key, lang, label, cues } = own;
  const sub: AppSubtitle = Object.freeze({ key, lang, label, cues, track: element.track, own });
  return { sub, element };
}

// ---- Subtitle timing (design S5) ------------------------------------------------------------------------
//
// The timing machine (subtitleTiming.ts) runs for the whole play session, so the hand timing and the chosen
// file survive a source fallback. Its "player delay" and "mounted file" are modelled here: the delay and the
// mounted file's base (its own times or a frame rate ratio) are applied by rewriting the cue times of that
// file's track in place on the current source. The web player cannot check timing against the video and has
// no community pool, so attempts and posting never happen. Tracks the browser or hls.js own are never changed.

/** The context the timing machine runs in on the web player, apart from the setting. */
const WEB_TIMING_CONTEXT = Object.freeze({
  communityGate: false,
  playerCanCheck: false,
  delayAvailable: true,
  postsCommunity: false,
});

/** The context for a new play session. "Automatic subtitle timing" is read when a title starts. This player
 *  never checks timing itself, so the setting only changes what the Timing group says: that automatic timing
 *  is off, and "Remove my timing" in place of "Back to automatic timing". A settings object without the field
 *  reads as the default, as the canonical settings form does. */
function webTimingContext(): TimingContext {
  return { ...WEB_TIMING_CONTEXT, settingOn: getSettings().subtitleAutoTiming ?? AUTO_TIMING_DEFAULT };
}

/** A burst of timing steps waits this long after the last one, then lands as one cue rewrite. */
const TIMING_REWRITE_DEBOUNCE_MS = 120;

/** Restore a file by key, a manual embedded choice by description, or an explicit Off. */
type SubtitleChoice =
  | { kind: "app"; key: string; index?: number; manual: boolean; archive?: boolean }
  | { kind: "embedded"; language: string; label: string; trackKind: string }
  | { kind: "off" };

interface SubtitleTimingSession {
  /** The play session (playToken) this timing belongs to. */
  readonly token: number;
  /** The played id saved timings are keyed by, or "" when unknown (nothing is then saved). */
  readonly resumeId: string;
  readonly machine: TimingState;
  /** Line matches are observations about this mounted track and cut only. */
  readonly measured?: { track: TextTrack; current(): boolean };
  readonly choice: SubtitleChoice | null;
  /** The machine's player delay, in seconds on the 0.1 s grid. */
  readonly delaySeconds: number;
  /** The machine's mounted file and its base: the file's own times (ratioId null) or a frame rate ratio. */
  readonly mount: { readonly key: string; readonly ratioId: FrameRatioId | null } | null;
  /** The viewer's own files for this title, in the order added; attached to every source. */
  readonly ownFiles: readonly OwnSubtitleFile[];
  readonly seasonFileKey?: string;
  readonly skippedSeasonFile?: string;
  /** Each in-flight file read remembers only keys removed during that read, until it knows its own key. */
  readonly pendingReads: Set<Set<string>>;
}

/** The timing changes a viewer makes from the Timing menu (defined with the menu, in playerTiming.ts). */
export type { TimingAction };

/** The times and the hand value applied to one track's cues. */
export interface AppliedTiming {
  readonly ratio: FrameRatio | null;
  readonly handSeconds: number;
}

let subtitleTiming: SubtitleTimingSession | null = null;
/** The current source's app-attached subtitles; emptied with the source in teardownMedia. */
let sourceAppSubtitles: AppSubtitle[] = [];
let subtitleRewriteTimer: ReturnType<typeof setTimeout> | null = null;
/** The times each cue had when the browser loaded it from the file, recorded before its first rewrite. */
const loadedCueTimes = new WeakMap<TextTrackCue, Cue>();

function newSubtitleTimingSession(token: number, item: CWItem | undefined): SubtitleTimingSession {
  return {
    token,
    resumeId: item?.resumeId ?? item?.id ?? "",
    machine: initialTiming(webTimingContext()),
    choice: null,
    delaySeconds: 0,
    mount: null,
    ownFiles: [],
    pendingReads: new Set(),
  };
}

/** The live session's timing, or null once the play session that made it has ended. */
function liveSubtitleTiming(): SubtitleTimingSession | null {
  return subtitleTiming && subtitleTiming.token === playToken ? subtitleTiming : null;
}

/** The app file the timing machine has mounted, as attached to the current source, or null. */
function mountedAppSubtitle(session: SubtitleTimingSession): AppSubtitle | null {
  const key = session.machine.subtitle?.key;
  if (key === undefined) return null;
  return sourceAppSubtitles.find(sub => sub.key === key && sub.track.mode === "showing") ??
    sourceAppSubtitles.find(sub => sub.key === key) ?? null;
}

/** Follow what the current source shows. An app file the machine has not mounted is mounted (restoring its
 *  saved timing); the file it has mounted is only re-timed. A viewer turning subtitles off, or picking a
 *  track the browser owns, unmounts it. While a fallback waits for the session's file, nothing changes. */
function syncSubtitleTiming(video: HTMLVideoElement, origin: "viewer" | "policy"): void {
  let session = liveSubtitleTiming();
  if (!session) return;
  const showing = selectableSubtitleTracks(video).find((track) => track.mode === "showing") ?? null;
  const app = showing ? sourceAppSubtitles.find((sub) => sub.track === showing) ?? null : null;
  if (session.measured && (session.measured.track !== showing || !session.measured.current())) {
    session = subtitleTiming = withoutMeasurement(session);
  }
  if (app) {
    const manual = origin === "viewer" || (session.choice?.kind === "app" && session.choice.key === app.key &&
      session.choice.index === app.index && session.choice.manual);
    subtitleTiming = { ...session, choice: { kind: "app", key: app.key, index: app.index, manual, archive: app.archive } };
    if (session.machine.subtitle?.key === app.key) {
      rewriteAppSubtitles();
      return;
    }
    const record = loadTiming(timingKey(session.resumeId, app.key));
    const kind = app.key.startsWith(SUBTITLE_KEY_PREFIXES.file) ? "file" : "addon";
    dispatchTiming({ type: "mount", subtitleKey: app.key, kind, eligible: true, record });
    rewriteAppSubtitles();
    return;
  }
  if (origin !== "viewer") return;
  subtitleTiming = { ...session, choice: showing
    ? { kind: "embedded", language: subtitleLanguage(showing.language), label: showing.label, trackKind: showing.kind }
    : { kind: "off" } };
  if (session.machine.subtitle) dispatchTiming({ type: "subtitleOff" });
}

function withoutMeasurement(session: SubtitleTimingSession): SubtitleTimingSession {
  return { ...session, measured: undefined, mount: null, delaySeconds: 0, machine: initialTiming(session.machine.context) };
}

/** Run one timing event through the machine and its effects, in order. */
function dispatchTiming(event: TimingEvent): void {
  const session = liveSubtitleTiming();
  if (!session) return;
  const { state, effects } = reduceTiming(session.machine, event);
  const reset = event.type === "mount" || event.type === "subtitleOff" || event.type === "useOriginal" || event.type === "backToAutomatic";
  let next: SubtitleTimingSession = { ...session, machine: state, measured: reset ? undefined : session.measured };
  for (const effect of effects) next = runTimingEffect(next, effect);
  subtitleTiming = state.subtitle === null ? { ...next, mount: null } : next;
  controller?.setTimingStatus(statusText(state));
}

/** One effect on the web player: delay and mount change what the rewrite applies; save and forget go to
 *  the profile's timing store; a notice goes to the timing notice slot. Attempts and community posting cannot occur here. */
function runTimingEffect(session: SubtitleTimingSession, effect: TimingEffect): SubtitleTimingSession {
  switch (effect.effect) {
    case "resetDelay":
      return { ...session, delaySeconds: 0 };
    case "applyDelay":
      return { ...session, delaySeconds: effect.seconds };
    case "mountRaw":
    case "reselect":
      return { ...session, mount: { key: effect.subtitleKey, ratioId: null } };
    case "mountPrepared": {
      const ratio = effect.base.startsWith("ratio:") ? frameRatioById(effect.base.slice("ratio:".length)) : null;
      return ratio ? { ...session, mount: { key: effect.subtitleKey, ratioId: ratio.id } } : session;
    }
    case "showNotice":
      controller?.timingNotice(effect.text);
      return session;
    case "save":
      if (session.resumeId && !session.measured) saveTiming(timingKey(session.resumeId, effect.subtitleKey), effect.record);
      return session;
    case "forget":
      if (session.resumeId) saveTiming(timingKey(session.resumeId, effect.subtitleKey), null);
      return session;
    default:
      return session;
  }
}

/** A viewer's timing change for the app file showing on the current source. False (nothing changes) when
 *  no app file is mounted here, the player session has ended, or a frame rate fix would push a cue past the
 *  cue timeline. The status changes at once; the cue rewrite waits for the end of a burst of changes. */
function subtitleTimingAction(action: TimingAction, measured?: () => boolean): boolean {
  const session = liveSubtitleTiming();
  const active = session ? mountedAppSubtitle(session) : null;
  if (!session || !active) return false;
  if (action.type === "chooseRatio" && action.ratioId !== null) {
    const ratio = frameRatioById(action.ratioId);
    if (!ratio || retimeCues(active.cues, ratio, session.delaySeconds) === null) return false;
  }
  if (measured) {
    if (!measured() || active.track.mode !== "showing") return false;
    subtitleTiming = { ...session, measured: { track: active.track, current: measured } };
  }
  keepSource();
  dispatchTiming(action);
  scheduleSubtitleRewrite();
  controller?.refreshSubtitles();
  return true;
}

/** What the Timing menu shows: the machine state, its status line, and the app file it times here. */
function subtitleTimingSnapshot(): { state: TimingState; status: string; active: AppSubtitle | null } | null {
  const session = liveSubtitleTiming();
  return session ? { state: session.machine, status: statusText(session.machine), active: mountedAppSubtitle(session) } : null;
}

function scheduleSubtitleRewrite(): void {
  cancelSubtitleRewrite();
  subtitleRewriteTimer = setTimeout(rewriteAppSubtitles, TIMING_REWRITE_DEBOUNCE_MS);
}

function cancelSubtitleRewrite(): void {
  if (subtitleRewriteTimer !== null) clearTimeout(subtitleRewriteTimer);
  subtitleRewriteTimer = null;
}

/** Run a pending cue rewrite now. */
function flushSubtitleTiming(): void {
  if (subtitleRewriteTimer !== null) rewriteAppSubtitles();
}

/** Apply the session's timing to the mounted file's track on the current source, now. */
function rewriteAppSubtitles(): void {
  cancelSubtitleRewrite();
  const session = liveSubtitleTiming();
  const mount = session?.mount;
  if (!session || !mount || (session.measured && !session.measured.current())) return;
  const timing: AppliedTiming = {
    ratio: mount.ratioId === null ? null : frameRatioById(mount.ratioId),
    handSeconds: session.delaySeconds,
  };
  for (const sub of sourceAppSubtitles) {
    if (sub.key === mount.key && (!session.measured || (sub.track === session.measured.track && sub.track.mode === "showing"))) {
      applyAppSubtitleTiming(sub, timing);
    }
  }
}

/** Set every cue of an app-attached track to its loaded times under `timing` (ratio first, then the hand
 *  value on the 0.1 s grid), in place on the same TextTrack: the track element's source is never written, so
 *  nothing reloads. A cue moved before zero is clamped there and simply does not show. False, and nothing
 *  changes, when a cue would end past the cue timeline. Cues not loaded yet are timed by the track's load. */
function applyAppSubtitleTiming(sub: AppSubtitle, timing: AppliedTiming): boolean {
  const list = sub.track.cues;
  if (!list) return true;
  const cues: TextTrackCue[] = [];
  const loaded: Cue[] = [];
  for (let index = 0; index < list.length; index += 1) {
    const cue = list[index];
    const times = cue ? loadedTimes(cue) : null;
    if (cue && times) {
      cues.push(cue);
      loaded.push(times);
    }
  }
  const retimed = retimeCues(loaded, timing.ratio, timing.handSeconds);
  if (!retimed) return false;
  cues.forEach((cue, index) => {
    const startTime = Math.max(0, retimed[index].startMs) / 1000;
    const endTime = Math.max(0, retimed[index].endMs) / 1000;
    if (cue.startTime !== startTime) cue.startTime = startTime;
    if (cue.endTime !== endTime) cue.endTime = endTime;
  });
  return true;
}

/** A cue's times as loaded from the file, in whole milliseconds, or null for a cue that does not start at or
 *  after zero and end after it starts (it is left as the browser made it). */
function loadedTimes(cue: TextTrackCue): Cue | null {
  const known = loadedCueTimes.get(cue);
  if (known) return known;
  const startMs = Math.round(cue.startTime * 1000);
  const endMs = Math.round(cue.endTime * 1000);
  if (!(startMs >= 0) || !(endMs > startMs)) return null;
  const times: Cue = { startMs, endMs, text: "" };
  loadedCueTimes.set(cue, times);
  return times;
}

export const __playerTestHooks = {
  addSubtitleTracks,
  listedSubtitles,
  applySubtitlePreference,
  wireProgress,
  applyAppSubtitleTiming,
  subtitleTimingAction,
  subtitleTimingSnapshot,
  flushSubtitleTiming,
};

/** After the bounded reads, only a viewer action can reopen the file. */
function offerFileRetry(host: HTMLElement, signal: AbortSignal, kind: "movie" | "interrupted" | "episode" | "episode interrupted", retry: () => boolean, sources: () => void): void {
  const film = kind === "movie" || kind === "interrupted";
  const notice = document.createElement("div");
  notice.className = "pl-notice";
  notice.setAttribute("role", "group");
  notice.setAttribute("aria-label", film ? "Movie unavailable" : "Episode unavailable");
  notice.style.pointerEvents = "auto";
  const message = document.createElement("p");
  message.setAttribute("role", "status");
  message.textContent = kind === "interrupted" ? "This movie stopped playing." :
    kind === "episode interrupted" ? "This episode stopped playing." :
    film ? "This movie couldn’t start." : "This episode couldn’t start.";
  notice.appendChild(message);
  const action = (id: string, label: string, onPress: () => void) => {
    const button = document.createElement("button");
    button.type = "button";
    button.id = id;
    button.className = "chip";
    button.style.margin = "0.25rem";
    button.textContent = label;
    button.addEventListener("click", onPress);
    notice.appendChild(button);
    return button;
  };
  const button = action("pl-retry-episode", film ? "Retry this movie" : "Retry this episode", () => {
    if (!signal.aborted && !retry()) message.textContent = "Check your connection or choose another source.";
  });
  action("pl-retry-sources", "Choose source", sources);
  host.appendChild(notice);
  signal.addEventListener("abort", () => notice.remove(), { once: true });
  if (!document.hidden) button.focus({ preventScroll: true });
}

/** Render an inline error inside the player overlay (keeps the Back button reachable). */
function showError(host: HTMLElement, message: string): void {
  const existing = host.querySelector(".player-error");
  if (existing) {
    existing.textContent = message;
    return;
  }
  const note = document.createElement("p");
  note.className = "player-error";
  note.role = "alert";
  note.textContent = message;
  host.appendChild(note);
}

/** Tear down playback: destroy the hls.js instance (if any), stop the element, hide the overlay. Also ends a
 *  desktop native session, which shares this host, so route changes and Escape stop mpv too. */
export function close(): void {
  const token = playToken;
  const finish = controller?.finishOnClose;
  if (controller) delete controller.finishOnClose;
  finish?.();
  if (token !== playToken) return;
  if (nativePlaybackOwned()) nativePlayer.releaseNative();
  const host = controller?.host ?? el(PLAYER_HOST_ID);
  const launcher = sessionOptions.returnFocus ? sessionOptions.returnFocus() : playerLauncher;
  const privateEnded = sessionOptions.privatePlayback ? sessionOptions.onPrivateEnded : undefined;
  playerLauncher = null;
  const restoreFocus = launcher?.isConnected && host?.contains(document.activeElement) &&
    sessionProgressAdmission() && (sessionOptions.continuity?.current() ?? true);
  playToken++; // invalidate any play() still awaiting its hls.js import
  sourceGen++; // a retired video can still emit errors or finish a silent-audio probe
  sessionFallbacks = [];
  sessionIndex = 0;
  episodeChain = undefined;
  sessionOptions = {};
  trackOwner = null;
  if (sessionProgressAdmission.movieEnd) delete sessionProgressAdmission.movieEnd;
  manualAudio = null;
  teardownMedia(host);
  endSessionMemory();
  if (document.fullscreenElement) void document.exitFullscreen().catch(() => undefined);
  if (host) {
    host.innerHTML = "";
    host.classList.add("hidden");
    host.setAttribute("aria-hidden", "true");
  }
  try { privateEnded?.(); } catch { /* A guide must never prevent focus restoration. */ }
  if (restoreFocus && launcher.isConnected && !launcher.closest('[hidden], .hidden, [disabled], [inert], [aria-hidden="true"]')) {
    launcher.focus({ preventScroll: true });
  }
}

/** Whether the player overlay is currently open. */
export function isPlayerOpen(): boolean {
  return el(PLAYER_HOST_ID)?.classList.contains("hidden") === false;
}

/** Changing the mounted source or modal requires a fresh press, even under the same player host. */
export function playerGamepadTarget(): HTMLElement | null {
  if ((episodeAdvance === "requested" && !sessionOptions.browse?.changingEpisode?.()) ||
      (dismissLower && !controller?.isPrompting())) return null;
  return controller?.gamepadTarget() ?? null;
}

export function handlePlayerGamepad(event: ControllerInputEvent): boolean {
  if (!isPlayerOpen() || !playerGamepadTarget()) return false;
  if (pendingSpot) pendingSpot.stay = true;
  return !!controller?.gamepad(event);
}

/** Close the innermost open surface of the live player (the subtitle ear bar, a Timing view, a menu), as Escape
 *  does inside the player. False when none was open or no web player is live. For a key that is not Escape,
 *  such as a TV remote's BACK, so it closes the whole player only when nothing smaller is open. */
export function dismissPlayerSurface(): boolean {
  if (dismissLower && !controller?.isPrompting()) {
    dismissLower();
    return true;
  }
  return controller?.dismissSurface() ?? nativePlayer.dismissNativeBrowser?.() ?? false;
}

/** The token identifying the session play() most recently started. The Detail surface reads this right after
 *  calling play() so a skip-segment fetch it kicks off can prove it still belongs to THIS session before
 *  feeding the result in (a later title's play() bumps the token). */
export function currentPlayToken(): number {
  return playToken;
}

/** The original source must still own this lookup when the off-gesture request settles. */
export function setSkipSegments(token: number, segments: SkipSegment[] | SkipTimeline): void {
  if (token !== playToken || !controller) return;
  receiveTiming?.(Array.isArray(segments) ? { candidates: segments, stories: [] } : segments);
}
