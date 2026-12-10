import type Hls from "hls.js";
import type { ErrorData } from "hls.js";
import { el } from "./dom";
import { cwPosition, recordProgress, captureProgressAdmission } from "./store";
import { getSettings, type SubtitlesMode } from "./settings";
import type { SubtitleTrack } from "./addon";
import { mountControls, type PlayerController, type SkipSegment } from "./playerControls";
import { nativePlaybackOwned } from "./desktop";
import { releaseNative } from "./nativePlayer";
import { decodeSubtitleBytes, readCappedBytes, subtitleTextToVtt } from "./subtitleCues";
import { VIEWER_FILE_MAX_BYTES } from "./subtitleTimingContract";

/** The slim title context the player needs to record Continue Watching progress. */
interface CWItem {
  id: string;
  type: string;
  name: string;
  poster?: string;
  /** The actual played id (episode id for a series); the resume position is keyed by this, not `id`. */
  resumeId?: string;
}

/** Everything the player needs beyond the media url, so the Detail surface can drive full-app playback:
 *  Continue Watching, subtitles, an ordered source-fallback chain (auto-advance on a decode/silent-audio
 *  failure), the intro/outro skip segments, and a next-episode hook. All optional so `play(url, title)`
 *  still works for simple callers. */
export interface PlayOptions {
  item?: CWItem;
  subtitles?: Promise<SubtitleTrack[]>;
  /** Best-first alternative sources (from streamRanking.playbackFallbacks) to auto-advance to when the
   *  current source fails to decode or plays silently. Includes the current url as its first entry. */
  fallbacks?: string[];
  /** Intro / outro segments (seconds) that render a "Skip Intro" / "Skip Outro" button while inside them. */
  skipSegments?: SkipSegment[];
  /** Play the next episode; when present the player shows a "Next Episode" affordance (and auto-advances
   *  near the end for a series). Undefined for movies / the last episode. */
  onNextEpisode?: () => void;
}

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
let keyHandler: ((e: KeyboardEvent) => void) | null = null;
// Removes the one-shot unmute listeners wired by wireMobileAudio (on the PERSISTENT #player host AND on
// document, so the FIRST interaction anywhere - overlay tap, play button, keypress - restores sound). The
// listeners self-remove via { once: true } when the user interacts before teardown; otherwise teardownMedia
// calls this so they don't accumulate (and pin a stale controller closure) across every play()/advanceSource().
let audioGestureCleanup: (() => void) | null = null;
let subtitleBlobs: string[] = [];
let controller: PlayerController | null = null;
// Monotonic session id: bumped on every play() and close() so an in-flight `await import("hls.js")` can
// detect that the player was closed (or a new source started) while it was loading and bail out instead of
// attaching a stale hls.js instance to a torn-down video (which leaked a worker and threw on a null
// controller).
let playToken = 0;
// Aborts in-flight subtitle fetches when the session ends, so a slow fetch can't push a blob URL into a
// session that has already been closed.
let subAbort: AbortController | null = null;

/** Whether a url looks like an HLS playlist. */
function isHls(url: string): boolean {
  return HLS_EXT.test(url);
}

// Variable playback speed; the control bar reflects changes via the video's ratechange event.
const SPEEDS = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2];
function stepSpeed(video: HTMLVideoElement, dir: number): void {
  const cur = video.playbackRate || 1;
  let i = SPEEDS.findIndex((s) => Math.abs(s - cur) < 0.01);
  if (i === -1) i = SPEEDS.indexOf(1);
  video.playbackRate = SPEEDS[(i + dir + SPEEDS.length) % SPEEDS.length];
}

/** Stop and release the current media session: the hls.js instance (and its worker), the control chrome's
 *  timers, the subtitle blob URLs and any in-flight subtitle fetches, the keyboard handler, and the
 *  <video> itself. Shared by play() (so re-opening or switching source never leaks the previous session)
 *  and close(). Does NOT change the overlay's visibility; the caller owns that. */
function teardownMedia(host: HTMLElement | null): void {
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
  controller?.dispose();
  controller = null;
  subAbort?.abort();
  subAbort = null;
  for (const u of subtitleBlobs) URL.revokeObjectURL(u);
  subtitleBlobs = [];
  if (hls) {
    hls.destroy();
    hls = null;
  }
  // Removing a <video> from the DOM does not pause it in Chrome; stop and unload it explicitly so it does
  // not keep decoding (and firing timeupdate -> recordProgress) in the background after teardown.
  const prev = host?.querySelector<HTMLVideoElement>("video");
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
let sessionTitle = "";
let sessionOptions: PlayOptions = {};
let sessionProgressAdmission: () => boolean = () => true;
// Per-source generation, bumped every time we mount a new source (play + each advanceSource). Error/silent
// handlers capture the generation of the source they were wired to and refuse to advance once it is stale,
// so a late fatal error queued against an already-superseded source can't chain-advance past the good source
// that replaced it (which would drop a source the user is now watching). playToken alone can't guard this:
// advanceSource stays within one session and deliberately does NOT bump it.
let sourceGen = 0;

/** Open the player overlay and play `url`. `title` is shown as thin chrome over the transport. `opts` adds
 *  Continue Watching, subtitles, a source-fallback chain (D6 auto-advance on undecodable audio), skip
 *  segments, and a next-episode hook (D7 full player chrome). */
export async function play(url: string, title: string, opts: PlayOptions = {}): Promise<void> {
  const host = el(PLAYER_HOST_ID);
  if (!host) return;
  // Start a new session: this invalidates any previous play() still awaiting its hls.js import, and tears
  // the old session down so switching source (or re-opening) never leaks the prior hls worker, listeners,
  // or a still-decoding <video>.
  const myToken = ++playToken;
  teardownMedia(host);
  subAbort = new AbortController();
  host.classList.remove("hidden");
  host.setAttribute("aria-hidden", "false");
  host.innerHTML = "";

  // Session state for the fallback chain: `url` is always the entry we start on. If a fallback list was
  // passed, find `url` in it so a later decode failure advances from the right place; otherwise the chain
  // is just this single url.
  sessionTitle = title;
  sessionOptions = opts;
  sessionProgressAdmission = captureProgressAdmission();
  sessionFallbacks = opts.fallbacks && opts.fallbacks.length ? opts.fallbacks.slice() : [url];
  const startAt = sessionFallbacks.indexOf(url);
  sessionIndex = startAt >= 0 ? startAt : 0;

  await mountAndLoad(host, video(host), url, title, opts, myToken);
}

/** Build the <video> element for a fresh session and layer the control chrome on it. Separated from the
 *  load path so an auto-advance can rebuild media on the SAME <video> without re-creating the chrome. */
function video(host: HTMLElement): HTMLVideoElement {
  const v = document.createElement("video");
  v.className = "player-video";
  v.id = "player-video";
  v.autoplay = true;
  v.playsInline = true;
  // iOS Safari also reads the lowercase attribute; set both so inline playback (not the native fullscreen
  // takeover) is honored on every mobile engine - a prerequisite for our own chrome to be visible at all.
  v.setAttribute("playsinline", "");
  v.setAttribute("webkit-playsinline", "");
  // Do NOT force crossOrigin="anonymous" on the media element: it puts every media fetch in CORS mode, so a
  // debrid/CDN host (or a signed 302 redirect) that omits Access-Control-Allow-Origin FAILS to load - a
  // prime cause of "doesn't play on mobile" (mobile enforces this on redirected media more strictly). It was
  // newly added in the 6166c57 player rewrite; the pre-rewrite player worked without it. The Save-frame
  // snapshot loses the ability to read a CROSS-ORIGIN frame, but its handler already try/catches the
  // resulting tainted-canvas SecurityError, so it degrades cleanly - an acceptable trade for playback.
  host.appendChild(v);
  return v;
}

/** Attach source + chrome + all listeners for one source. Called by play() and by advanceSource(). */
async function mountAndLoad(
  host: HTMLElement,
  vid: HTMLVideoElement,
  url: string,
  title: string,
  opts: PlayOptions,
  myToken: number,
): Promise<void> {
  // This source's generation: an error/silent handler wired below may fire late (after we've already advanced
  // to a newer source); it must ignore its advance request once its generation is stale so it can't skip past
  // the source now playing. See sourceGen.
  const myGen = ++sourceGen;
  const isCurrentSource = () => myToken === playToken && myGen === sourceGen;
  let subtitleSelectionMade = false;
  const selectSubtitle = (selected: TextTrack | null) => {
    if (!isCurrentSource()) return;
    subtitleSelectionMade = true;
    for (const track of selectableSubtitleTracks(vid)) {
      track.mode = track === selected ? "showing" : "disabled";
    }
    controller?.refreshSubtitles();
  };
  const hasNext = sessionIndex < sessionFallbacks.length - 1;
  controller = mountControls(host, vid, {
    title,
    skipStep: getSettings().skipStep,
    skipSegments: opts.skipSegments ?? [],
    hasNextEpisode: !!opts.onNextEpisode,
    onNextEpisode: opts.onNextEpisode,
    onTryNextSource: hasNext ? () => advanceSource(host, "manual") : undefined,
    onSelectSubtitle: selectSubtitle,
  });

  if (opts.item) wireProgress(vid, opts.item);
  wireKeyboard(host, vid, selectSubtitle, isCurrentSource);
  wireMobileAudio(vid);
  wireAudioFailure(host, vid, myGen);
  // Surface a clear message when the element fails to load or decode (an expired debrid link, a 404, an
  // unsupported codec). Prefer auto-advancing to the next source; only show the terminal message when the
  // chain is exhausted. The hls.js path has its own fatal-error handler.
  vid.addEventListener("error", () => {
    if (myGen !== sourceGen) return; // a newer source already replaced this one; ignore the stale error
    if (!advanceSource(host, "decode"))
      showError(host, "This source could not be played. It may be offline or an unsupported format. Try another source.");
  });
  // Add-on tracks must attach to this source and respect an explicit CC or keyboard selection. Each one
  // attaches (and refreshes the subtitle menu) as soon as its file is ready.
  if (opts.subtitles) {
    const refreshSubtitles = () => {
      if (isCurrentSource()) controller?.refreshSubtitles();
    };
    void opts.subtitles
      .then(async (subs) => {
        if (!isCurrentSource()) return;
        await addSubtitleTracks(vid, subs, isCurrentSource, () => !subtitleSelectionMade, refreshSubtitles);
      })
      .catch(() => undefined);
  }

  // Direct sources (mp4 / mkv / debrid links): hand the url straight to the element.
  if (!isHls(url)) {
    controller.setHls(null);
    vid.src = url;
    startPlayback(vid);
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
    if (!isCurrentSource()) return; // closed or source fallback while the lazy import was pending
    const HlsCtor = mod.default;
    if (HlsCtor.isSupported()) {
      const instance = new HlsCtor({ enableWorker: true, lowLatencyMode: false });
      hls = instance;
      instance.loadSource(url);
      instance.attachMedia(vid);
      controller.setHls(instance); // wire the Quality + Audio-track menus from this source's levels
      instance.on(HlsCtor.Events.MEDIA_ATTACHED, () => {
        if (isCurrentSource() && hls === instance) startPlayback(vid);
      });
      instance.on(HlsCtor.Events.ERROR, (_evt: unknown, data: ErrorData) => {
        if (!isCurrentSource() || hls !== instance || !data.fatal) return;
        switch (data.type) {
          case mod.ErrorTypes.NETWORK_ERROR:
            instance.startLoad();
            break;
          case mod.ErrorTypes.MEDIA_ERROR:
            instance.recoverMediaError();
            break;
          default:
            if (!advanceSource(host, "decode")) showError(host, "This stream could not be played. Try another source.");
            break;
        }
      });
      return;
    }
  }

  // Native HLS (Safari / iOS, or hls.js unsupported): hand the playlist straight to the element.
  controller.setHls(null);
  vid.src = url;
  startPlayback(vid);
}

/** Start playback, honoring browser autoplay policy. A muted <video> autoplays everywhere; an UNMUTED one
 *  is blocked on mobile without a prior user gesture. We attempt UNMUTED first (so audio just works when the
 *  gesture from tapping "Watch" still counts), and only on a rejected play() do we mute + retry so at least
 *  the video moves, then flag the chrome to show a one-tap "Tap to unmute" affordance. wireMobileAudio()
 *  restores the real volume on that tap. This is half (a) of D6: video-but-no-audio from a muted autoplay. */
function startPlayback(vid: HTMLVideoElement): void {
  const wasMuted = vid.muted;
  vid.play().catch(() => {
    // Autoplay with audio was blocked. Mute and retry so the picture starts; mark that we auto-muted so the
    // unmute affordance appears and a later user gesture can restore sound.
    if (wasMuted) return; // already muted by the user's saved preference; nothing to recover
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
function wireMobileAudio(vid: HTMLVideoElement): void {
  const unmute = () => {
    if (!vid.muted) return;
    // Only auto-restore if WE muted for autoplay; never override an explicit user mute (setAutoMuted tracks
    // that in the controller, which owns the volume UI + persistence).
    if (controller?.consumeAutoMuted()) {
      vid.muted = false;
      if (vid.volume === 0) vid.volume = 1;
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
function wireAudioFailure(host: HTMLElement, vid: HTMLVideoElement, gen: number): void {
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
      if (gen !== sourceGen) return;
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

/** Advance to the next source in the fallback chain, rebuilding media on a fresh <video> in place. Returns
 *  false (and does nothing) when the chain is exhausted, so the caller can show its terminal error. `reason`
 *  drives an honest toast so the user understands WHY the source changed. */
function advanceSource(host: HTMLElement, reason: "decode" | "silent" | "manual"): boolean {
  if (sessionIndex >= sessionFallbacks.length - 1) return false;
  sessionIndex += 1;
  const nextUrl = sessionFallbacks[sessionIndex];
  const myToken = playToken; // same session; we're not bumping the token, just swapping the source

  // Preserve the resume position across the swap so the new source picks up where the old one failed.
  const old = host.querySelector<HTMLVideoElement>("video");
  const resumeAt = old && isFinite(old.currentTime) ? old.currentTime : 0;

  // Tear down just the media (chrome/hls/subs/listeners), keep the overlay open, then rebuild on a new video.
  teardownMedia(host);
  subAbort = new AbortController();
  host.innerHTML = "";
  const vid = video(host);
  if (resumeAt > 1) {
    vid.addEventListener(
      "loadedmetadata",
      () => {
        if (isFinite(vid.duration) && resumeAt < vid.duration - 5) vid.currentTime = resumeAt;
      },
      { once: true },
    );
  }
  void mountAndLoad(host, vid, nextUrl, sessionTitle, sessionOptions, myToken).then(() => {
    if (reason === "silent")
      controller?.toast("This source's audio can't be decoded in the browser. Switched to another source.");
    else if (reason === "decode") controller?.toast("That source failed to play. Switched to another source.");
    else controller?.toast("Switched to another source.");
  });
  return true;
}

/** Record Continue Watching progress for `item` while it plays, and resume from the saved position.
 *  Throttled to once every 5s; passing 95% drops it from Continue Watching (treated as finished). */
function wireProgress(video: HTMLVideoElement, item: CWItem, admitted = sessionProgressAdmission): void {
  video.addEventListener(
    "loadedmetadata",
    () => {
      if (!admitted()) return;
      const pos = cwPosition(item.resumeId ?? item.id);
      if (pos > 5 && (!isFinite(video.duration) || pos < video.duration - 10)) video.currentTime = pos;
    },
    { once: true },
  );
  let last = 0;
  video.addEventListener("timeupdate", () => {
    const now = Date.now();
    if (now - last < 5000) return;
    last = now;
    recordProgress(item, video.currentTime, video.duration, admitted);
  });
  // Playback ran to the end: force a final record at full duration so the title crosses the 95%
  // "finished" threshold and drops out of Continue Watching. The 5s-throttled timeupdate above can
  // miss the last seconds, which would otherwise leave a fully-watched title stuck in the rail.
  video.addEventListener("ended", () => {
    if (!admitted()) return;
    recordProgress(item, video.duration, video.duration, admitted);
    // Auto-play the next episode of a series (the app's binge behavior), if the Detail surface supplied one.
    sessionOptions.onNextEpisode?.();
  });
}

function isTypingTarget(target: EventTarget | null): boolean {
  return target instanceof HTMLElement &&
    (target.isContentEditable || (typeof target.matches === "function" && target.matches("textarea, select, input:not([type=range]), [role=textbox]")));
}

function isPlayerControlTarget(target: EventTarget | null): boolean {
  return target instanceof HTMLElement && typeof target.matches === "function" &&
    target.matches("button, a, [role=button], [role^=menuitem], input[type=range]");
}

function changeVolume(video: HTMLVideoElement, delta: number): void {
  const current = Number.isFinite(video.volume) ? video.volume : 1;
  const next = Math.min(1, Math.max(0, current + delta));
  video.volume = next;
  if (delta > 0 && video.muted) video.muted = false;
  if (next === 0) video.muted = true;
}

const KEYBOARD_SEEK_SECONDS = 10;

function keyboardShortcutKey(e: KeyboardEvent): string {
  if (e.key === " ") return "Space";
  if (typeof e.key === "string" && e.key.length === 1) return e.key.toLowerCase();
  return e.code;
}

function playerPopupOpen(host: HTMLElement): boolean {
  return !!host.querySelector<HTMLElement>(".pl-menu:not([hidden])");
}

/** Global keyboard shortcuts while the player overlay is open (the native <video> controls only respond
 *  when the element is focused): Space/K play-pause, J/L fixed ten-second seek, Left/Right seek by the
 *  Skip-step setting, Up/Down volume, [ / ] playback speed, M mute, F fullscreen, P picture-in-picture,
 *  C toggle preferred subtitles, T subtitles menu, S skip the active segment, I playback settings, and N
 *  next episode when the current session supplies one. Escape is reserved for the control chrome's menu
 *  dismissal and the app-level player close handler. Playback shortcuts are suspended while a player menu
 *  is open. Removed on close so keys don't leak to surfaces below. */
function wireKeyboard(
  host: HTMLElement,
  video: HTMLVideoElement,
  selectSubtitle: (track: TextTrack | null) => void,
  isCurrentSource: () => boolean,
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
  const discreteKeys = new Set(["Space", "k", "KeyK", "c", "KeyC", "m", "KeyM", "f", "KeyF", "p", "KeyP", "n", "KeyN", "s", "KeyS", "t", "KeyT", "i", "KeyI"]);
  keyHandler = (e: KeyboardEvent) => {
    const isEscape = e.code === "Escape" || e.key === "Escape";
    const shortcut = keyboardShortcutKey(e);
    // Do not steal browser/app shortcuts, text editing, or native control activation. A focused seek
    // slider is a div role=slider, so its arrows intentionally continue to use the player shortcut.
    if (!isCurrentSource() || e.defaultPrevented || e.isComposing || e.altKey || e.ctrlKey || e.metaKey ||
        e.shiftKey || isTypingTarget(e.target) || (!isEscape && playerPopupOpen(host)) ||
        (!isEscape && isPlayerControlTarget(e.target)) || (e.repeat && discreteKeys.has(shortcut))) return;
    let handled = true;
    switch (shortcut) {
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
        video.currentTime = Math.max(0, video.currentTime - KEYBOARD_SEEK_SECONDS);
        break;
      case "l":
      case "KeyL":
        video.currentTime = Math.min(video.duration || Infinity, video.currentTime + KEYBOARD_SEEK_SECONDS);
        break;
      case "ArrowLeft":
        video.currentTime = Math.max(0, video.currentTime - getSettings().skipStep);
        break;
      case "ArrowRight":
        video.currentTime = Math.min(video.duration || Infinity, video.currentTime + getSettings().skipStep);
        break;
      case "ArrowUp":
        changeVolume(video, 0.1);
        break;
      case "ArrowDown":
        changeVolume(video, -0.1);
        break;
      case "BracketRight":
      case "]":
        stepSpeed(video, 1);
        break;
      case "BracketLeft":
      case "[":
        stepSpeed(video, -1);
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
        if (!clickControl("pl-pip")) {
          if (document.pictureInPictureElement) void document.exitPictureInPicture().catch(() => undefined);
          else if (document.pictureInPictureEnabled && typeof video.requestPictureInPicture === "function") {
            void video.requestPictureInPicture().catch(() => undefined);
          } else handled = false;
        }
        break;
      case "KeyN":
      case "n":
        // Next episode (series only; a no-op for movies / the last episode).
        if (sessionOptions.onNextEpisode) {
          if (!clickControl("pl-next")) sessionOptions.onNextEpisode();
        }
        else handled = false;
        break;
      case "KeyS":
      case "s":
        handled = clickVisibleControl("pl-skipseg");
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

type SelectableSubtitleTrack = Pick<TextTrack, "language" | "mode">;

// ISO 639-2 spellings of the subtitle languages offered in web Settings. Older TV
// browser locale data can leave three-letter spellings as-is.
const subtitleLanguageAliases = new Map([
  ["eng", "en"], ["spa", "es"], ["fra", "fr"], ["fre", "fr"], ["deu", "de"], ["ger", "de"],
  ["ita", "it"], ["por", "pt"], ["rus", "ru"], ["jpn", "ja"], ["kor", "ko"],
  ["zho", "zh"], ["chi", "zh"], ["hin", "hi"], ["ara", "ar"],
]);

function subtitleLanguage(value: string): string {
  const [base, ...region] = value.trim().toLowerCase().replace(/_/g, "-").split("-");
  if (!base) return "";
  const tag = [subtitleLanguageAliases.get(base) ?? base, ...region].join("-");
  try { return Intl.getCanonicalLocales(tag)[0]?.toLowerCase() ?? ""; }
  catch { return tag; }
}

function primaryLanguage(tag: string): string {
  return tag.split("-", 1)[0] ?? "";
}

function preferredSubtitleTrack<T extends SelectableSubtitleTrack>(tracks: T[], language: string): T | undefined {
  const preferred = subtitleLanguage(language);
  const primary = primaryLanguage(preferred);
  if (!primary) return undefined;
  const candidates = tracks.map((track) => ({ track, tag: subtitleLanguage(track.language) }));
  return (candidates.find(({ tag }) => tag === preferred) ??
    candidates.find(({ tag }) => primaryLanguage(tag) === primary))?.track;
}

function selectableSubtitleTracks(video: HTMLVideoElement): TextTrack[] {
  return Array.from(video.textTracks).filter((track) => track.kind === "subtitles" || track.kind === "captions");
}

function togglePreferredSubtitle(video: HTMLVideoElement, selectSubtitle: (track: TextTrack | null) => void): boolean {
  const tracks = selectableSubtitleTracks(video);
  const preferred = preferredSubtitleTrack(tracks, getSettings().subtitleLang);
  if (!preferred) return false;
  const language = primaryLanguage(subtitleLanguage(preferred.language));
  const alreadyShowing = tracks.some((track) =>
    track.mode === "showing" && primaryLanguage(subtitleLanguage(track.language)) === language);
  selectSubtitle(alreadyShowing ? null : preferred);
  return true;
}

/** Apply the persisted subtitle policy to the tracks attached so far. `allowFallback` is false while
 *  earlier listed files may still arrive, so the first listed track is chosen only once all have settled. */
function applySubtitlePreference(
  tracks: ArrayLike<SelectableSubtitleTrack>,
  mode: SubtitlesMode,
  preferredLanguage: string,
  allowFallback = true,
): void {
  const available = Array.from(tracks);
  const selected = mode === "always"
    ? preferredSubtitleTrack(available, preferredLanguage) ?? (allowFallback ? available[0] : undefined)
    : undefined;
  for (const track of available) track.mode = track === selected ? "showing" : "disabled";
}

interface AttachedSubtitle {
  index: number;
  element: HTMLTrackElement;
}

/** Add subtitle <track>s to the video; the player's CC menu then exposes them to pick one. Files are
 *  fetched in parallel and each track attaches as soon as its file is ready, in list order, so one slow
 *  add-on never holds up the rest. A file that is not a subtitle adds nothing. */
async function addSubtitleTracks(
  video: HTMLVideoElement,
  subs: SubtitleTrack[],
  isCurrentSource: () => boolean = () => true,
  shouldApplyPreference: () => boolean = () => true,
  onTracksChanged: () => void = () => undefined,
): Promise<void> {
  let attached: AttachedSubtitle[] = [];
  let pending = subs.length;
  const settle = (index: number, url: string | null) => {
    pending -= 1;
    if (!isCurrentSource()) return;
    if (url) attached = attachSubtitleTrack(video, attached, index, subs[index], url);
    if (shouldApplyPreference()) {
      const settings = getSettings();
      const tracks = attached.map(({ element }) => element.track);
      applySubtitlePreference(tracks, settings.subtitlesMode, settings.subtitleLang, pending === 0);
    }
    if (url) onTracksChanged();
  };
  await Promise.all(subs.map(async (sub, index) => settle(index, await toVttUrl(sub))));
}

/** Attach one track before any later listed track already attached, starting disabled (a browser may
 *  pick a default on its own; the caller decides). Returns the attached list in list order. */
function attachSubtitleTrack(
  video: HTMLVideoElement,
  attached: AttachedSubtitle[],
  index: number,
  sub: SubtitleTrack,
  url: string,
): AttachedSubtitle[] {
  const element = document.createElement("track");
  element.kind = "subtitles";
  element.srclang = sub.lang;
  element.label = sub.label || sub.lang.toUpperCase();
  element.src = url;
  const at = attached.findIndex((entry) => entry.index > index);
  if (at >= 0) video.insertBefore(element, attached[at].element);
  else video.appendChild(element);
  element.track.mode = "disabled";
  const position = at >= 0 ? at : attached.length;
  return [...attached.slice(0, position), { index, element }, ...attached.slice(position)];
}

export const __playerTestHooks = { addSubtitleTracks, applySubtitlePreference, wireProgress };

/** Fetch a subtitle file, convert it to WebVTT, and return a blob: URL for a <track>. Null for a failed
 *  fetch, a file over VIEWER_FILE_MAX_BYTES (refused before it is parsed), bytes that do not decode as
 *  text, or text that is not SRT, WebVTT or ASS (decided from the content, not the URL). */
async function toVttUrl(sub: SubtitleTrack): Promise<string | null> {
  const abortCtrl = new AbortController();
  const timer = setTimeout(() => abortCtrl.abort(), 12_000);
  // Also abort if the player session ends while this fetch is in flight, so it can't push a stale blob URL.
  const sourceSignal = subAbort?.signal;
  const abort = () => abortCtrl.abort();
  sourceSignal?.addEventListener("abort", abort, { once: true });
  try {
    const res = await fetch(sub.url, { signal: abortCtrl.signal });
    if (!res.ok) return null;
    const bytes = await readCappedBytes(res, VIEWER_FILE_MAX_BYTES);
    if (!bytes || abortCtrl.signal.aborted) return null;
    const text = decodeSubtitleBytes(bytes);
    const vtt = text === null ? null : subtitleTextToVtt(text);
    if (vtt === null) return null;
    const blobUrl = URL.createObjectURL(new Blob([vtt], { type: "text/vtt" }));
    subtitleBlobs.push(blobUrl);
    return blobUrl;
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
    sourceSignal?.removeEventListener("abort", abort);
  }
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
  note.textContent = message;
  host.appendChild(note);
}

/** Tear down playback: destroy the hls.js instance (if any), stop the element, hide the overlay. Also ends a
 *  desktop native session, which shares this host, so route changes and Escape stop mpv too. */
export function close(): void {
  if (nativePlaybackOwned()) releaseNative();
  playToken++; // invalidate any play() still awaiting its hls.js import
  sessionFallbacks = [];
  sessionIndex = 0;
  sessionOptions = {};
  const host = el(PLAYER_HOST_ID);
  teardownMedia(host);
  if (document.fullscreenElement) void document.exitFullscreen().catch(() => undefined);
  if (host) {
    host.innerHTML = "";
    host.classList.add("hidden");
    host.setAttribute("aria-hidden", "true");
  }
}

/** Whether the player overlay is currently open. */
export function isPlayerOpen(): boolean {
  return el(PLAYER_HOST_ID)?.classList.contains("hidden") === false;
}

/** The token identifying the session play() most recently started. The Detail surface reads this right after
 *  calling play() so a skip-segment fetch it kicks off can prove it still belongs to THIS session before
 *  feeding the result in (a later title's play() bumps the token). */
export function currentPlayToken(): number {
  return playToken;
}

/** Feed intro/outro skip segments to the live session AFTER playback has started. They are fetched OFF the
 *  click -> play() gesture path (an await there would consume the user activation and force a muted autoplay,
 *  the "no sound" bug), so they arrive a beat late; that is fine because a segment only matters minutes into
 *  playback. `token` must match the session that requested them (see currentPlayToken) so a stale fetch from
 *  a previous title can't push its segments onto the source now playing. Applies to the current source's
 *  chrome and stores them on the session so a source auto-advance rebuild keeps them. */
export function setSkipSegments(token: number, segments: SkipSegment[]): void {
  if (token !== playToken || !controller) return; // superseded session, or no live controller
  sessionOptions = { ...sessionOptions, skipSegments: segments };
  controller.setSkipSegments(segments);
}
