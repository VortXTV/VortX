import { hasArchive } from "./archiveSource";
import type { MetaItem } from "./types";
import { remoteSound } from "./playerVolume";

// The audio clock can advance for the entire clip while its picture is stuck.
// Prefer a frame submitted for display, then frame counters on older TVs, then the clock.
export function trailerPicture(clip: HTMLVideoElement) {
  let id: number | undefined, picture = NaN;
  let tracking = !!clip.requestVideoFrameCallback && !!clip.cancelVideoFrameCallback;
  const watch = () => {
    if (!tracking) return;
    try {
      id = clip.requestVideoFrameCallback((_, frame) => {
        picture = frame.mediaTime;
        watch();
      });
    } catch { tracking = false; }
  };
  watch();
  let delivered = 0;
  const latest = () => {
    if (tracking) return picture;
    try {
      const stats = clip.getVideoPlaybackQuality?.();
      const count = stats && stats.totalVideoFrames - stats.droppedVideoFrames;
      if (count > 0 && Number.isFinite(count)) {
        if (delivered !== count) picture = clip.currentTime;
        delivered = count;
        return picture;
      }
    } catch { /* Some TVs expose the API but reject playback statistics. */ }
    return clip.currentTime;
  };
  if (!tracking) latest();
  return {
    latest,
    movingSince(before: number) {
      const time = latest();
      return clip.currentTime > before && time > before && Math.abs(clip.currentTime - time) < 1.5;
    },
    dispose() {
      tracking = false;
      if (id !== undefined) {
        try { clip.cancelVideoFrameCallback(id); } catch { /* Already detached. */ }
      }
    },
  };
}

function covers(ranges: TimeRanges, time: number, ahead = 0) {
  for (let i = 0; i < ranges.length; i++) {
    if (time >= ranges.start(i) && time + ahead < ranges.end(i)) return true;
  }
  return false;
}

// Only explicitly watched progressive trailers may re-seek. Keep the very same
// element and URL, never start from zero or spend a second recovery on a bad frame.
export function watchTrailerPlayback(clip: HTMLVideoElement, current: () => boolean, failed: (stalledAt?: number) => void,
  interrupted?: () => void) {
  const picture = trailerPicture(clip);
  let before = clip.currentTime;
  let retried = false, retired = false;
  const reset = () => { before = clip.currentTime; };
  // Media keys and system controls act directly on the element. Exempt only one
  // matching seek cycle for the watchdog's small, same-source picture correction.
  let correction: { target: number; observed?: number } | undefined;
  const interrupt = () => { correction = undefined; interrupted?.(); };
  // A network error can mark the element paused and queue its own pause
  // before or after the error event. Never forgive an earlier or second pause.
  let networkPause = false;
  const paused = () => {
    if (!networkPause && clip.paused && clip.error?.code === 2) networkPause = true;
    else interrupt();
  };
  const seeking = () => {
    if (correction && correction.observed === undefined && Math.abs(clip.currentTime - correction.target) <= 0.125)
      correction.observed = clip.currentTime;
    else interrupt();
  };
  const seeked = () => {
    if (correction?.observed === undefined || Math.abs(clip.currentTime - correction.target) > 0.25) interrupt();
    correction = undefined;
    reset();
  };
  const watch = window.setInterval(() => {
    if (retired || !current() || clip.ended) return dispose();
    if (clip.error) {
      // Keep observing queued controls until the expanded error handler disposes us.
      if (!interrupted) dispose();
      return;
    }
    if (clip.paused) { interrupt(); return reset(); }
    if (document.hidden || document.pictureInPictureElement === clip || remoteSound(clip) ||
        navigator.onLine === false || clip.currentTime < before || picture.movingSince(before)) return reset();
    if (clip.seeking && !retried) return reset();

    const time = picture.latest() + 0.05;
    if (!retried && time >= 0.25 && time >= before && time < clip.duration) {
      try {
        // A seekable tail can extend far beyond the last buffered picture.
        if (covers(clip.seekable, time) && covers(clip.buffered, time, 0.25)) {
          retried = true;
          correction = { target: time };
          clip.currentTime = time;
          return reset();
        }
      } catch { /* The host may withdraw the range while the stream stalls. */ }
    }
    // Only a witnessed, unfinished seek to our precise correction can be
    // stuck here. A second seek or a changed position belongs to the viewer.
    const stalledAt = clip.seeking && correction?.observed === clip.currentTime
      ? clip.currentTime : undefined;
    dispose();
    if (current()) failed(stalledAt);
  }, 8000);
  clip.addEventListener("pause", paused);
  clip.addEventListener("seeking", seeking);
  clip.addEventListener("seeked", seeked);
  function dispose() {
    if (retired) return;
    retired = true;
    window.clearInterval(watch);
    clip.removeEventListener("pause", paused);
    clip.removeEventListener("seeking", seeking);
    clip.removeEventListener("seeked", seeked);
    picture.dispose();
  }
  return dispose;
}

export const validTrailerID = (value: unknown): value is string =>
  typeof value === "string" && /^[A-Za-z0-9_-]{11}$/.test(value);

export type TrailerChoice = { id: string; current: () => boolean };

// Only the top-level hosted Web client (including Desktop) has the referrer and frame policy
// we support. Never send the playback address, provider metadata or a title to the iframe.
export function canEmbedTrailer(clip: HTMLVideoElement, stalledAt?: number) {
  return window.top === window && location.origin === "https://web.vortx.tv" && !document.hidden &&
    document.hasFocus?.() !== false && navigator.onLine !== false && !document.pictureInPictureElement &&
    !clip.ended && (!clip.seeking || (stalledAt !== undefined && clip.currentTime === stalledAt)) && clip.error?.code !== 1 && !remoteSound(clip);
}

export function trailerFrame(id: string, autoplay: boolean, position = 0) {
  if (!validTrailerID(id)) return;
  const frame = document.createElement("iframe");
  if (!("sandbox" in frame)) return;
  const start = Number.isFinite(position) && position >= 1 ? "&start=" + Math.floor(position) : "";
  frame.className = "trailer-frame";
  frame.title = "YouTube trailer";
  frame.setAttribute("allow", autoplay ? "autoplay; encrypted-media; fullscreen" : "autoplay 'none'; encrypted-media; fullscreen");
  frame.setAttribute("sandbox", "allow-scripts allow-same-origin allow-presentation");
  frame.setAttribute("allowfullscreen", "");
  frame.setAttribute("referrerpolicy", "strict-origin");
  frame.src = "https://www.youtube-nocookie.com/embed/" + id + "?autoplay=" + Number(autoplay) + "&rel=0" + start;
  return frame;
}

// A title lookup does not identify the cut. Offer the metadata trailer on a fresh click,
// never transferring the clock or assuming that a language or edit is the same.
export function trailerOffer(host: HTMLElement, clip: HTMLVideoElement, id: string,
  current: () => boolean, signal: AbortSignal, open: (frame: HTMLIFrameElement) => void) {
  let button: HTMLButtonElement | undefined;
  const clear = () => {
    const focused = button && document.activeElement === button;
    button?.closest(".pl-corner")?.classList.remove("trailer-choice");
    button?.remove();
    button = undefined;
    if (focused && !signal.aborted && current()) host.querySelector<HTMLElement>("#pl-stage")?.focus({ preventScroll: true });
  };
  // Keep the failure tied to its original stage. A temporary loss of focus,
  // network or local playback may hide the choice without consuming it.
  let stage: HTMLElement | undefined, stalledAt: number | undefined;
  const retire = () => { stage = undefined; stalledAt = undefined; clear(); };
  const allowed = () => !signal.aborted && current() && validTrailerID(id) &&
    canEmbedTrailer(clip, stalledAt) && !host.classList.contains("pl-mini") &&
    // The paused cross-origin player needs a pointer or Tab to reach Play.
    !document.documentElement.classList.contains("tv") && !document.documentElement.classList.contains("controller-focus");
  const refresh = () => {
    if (!stage) return;
    // A queued error can follow the watchdog. Preserve only the same unfinished correction.
    if (stalledAt !== undefined && (!clip.seeking || clip.currentTime !== stalledAt || !current())) stalledAt = undefined;
    const row = stage.querySelector<HTMLElement>(".pl-corner");
    if (!stage.isConnected || !row || host.querySelector("#pl-stage") !== stage ||
        clip.ended || (!clip.error && !clip.paused)) return retire();
    if (!allowed()) return clear();
    if (button || !("sandbox" in document.createElement("iframe"))) return;
    const action = document.createElement("button");
    button = action;
    action.type = "button";
    action.className = "chip trailer-alternative";
    action.textContent = "Watch a trailer on YouTube";
    action.addEventListener("click", () => {
      if (button !== action) return;
      if (!stage?.isConnected || !stage.contains(action) || host.querySelector("#pl-stage") !== stage ||
          !allowed() || (!clip.error && !clip.paused)) return refresh();
      // The embedded player cannot inherit saved volume, mute or Night Sound.
      // Leave alternate cuts paused even on devices that ignore volume assignments.
      const frame = trailerFrame(id, false);
      retire();
      if (frame) open(frame);
    });
    row.classList.add("trailer-choice");
    row.appendChild(action);
  };
  const verify = () => { if (stage && !current()) retire(); else refresh(); };
  let observing = false;
  const observe = () => {
    observing = true;
    const changes: [EventTarget, string[], () => void][] = [
      [clip, ["play", "playing", "seeking", "ended"], retire],
      [clip, ["enterpictureinpicture", "leavepictureinpicture", "webkitcurrentplaybacktargetiswirelesschanged"], refresh],
      [window, ["online", "offline", "focus", "blur"], refresh],
      [window, ["storage", "vortx:profile-changed", "vortx:addons-changed"], verify],
      [document, ["visibilitychange"], refresh],
    ];
    try {
      if (clip.remote) changes.push([clip.remote, ["connecting", "connect", "disconnect"], refresh]);
    } catch { /* canEmbedTrailer already refuses inaccessible output state. */ }
    const observer = typeof MutationObserver === "undefined" ? undefined : new MutationObserver(refresh);
    for (const element of [host, document.documentElement]) observer?.observe(element, { attributes: true, attributeFilter: ["class"] });
    for (const [target, events, update] of changes) for (const event of events) target.addEventListener(event, update);
    signal.addEventListener("abort", () => {
      observer?.disconnect();
      for (const [target, events, update] of changes) for (const event of events) target.removeEventListener(event, update);
      retire();
    }, { once: true });
  };
  return (correction?: number) => {
    if (signal.aborted) return;
    if (!observing) observe();
    stage ??= host.querySelector<HTMLElement>("#pl-stage") ?? undefined;
    if (correction !== undefined) stalledAt = correction;
    refresh();
  };
}

export function trailerYouTubeID(meta: MetaItem): string | undefined {
  // Validate against the exact 11-char YouTube id format so an add-on-supplied trailerStreams.ytId can't
  // smuggle anything into the iframe src (defense-in-depth on top of encodeURIComponent).
  const candidate =
    (Array.isArray(meta.trailerStreams) ? meta.trailerStreams : []).find(s => s && !hasArchive(s) && validTrailerID(s.ytId))?.ytId ??
    youTubeID((Array.isArray(meta.links) ? meta.links : []).find(l => typeof l?.category === "string" && l.category.toLowerCase() === "trailer")?.name ?? "");
  return validTrailerID(candidate) ? candidate : undefined;
}

function youTubeID(value: string): string | undefined {
  if (typeof value !== "string") return;
  const trimmed = value.trim();
  try {
    const url = new URL(trimmed);
    const host = url.hostname.toLowerCase();
    if (host === "youtu.be" || host.endsWith(".youtu.be")) return url.pathname.slice(1) || undefined;
    if (host === "youtube.com" || host.endsWith(".youtube.com")) {
      const v = url.searchParams.get("v");
      if (v) return v;
      return url.pathname.split("/").filter(Boolean).pop() || undefined;
    }
  } catch {
    // not a URL - fall through to the bare-id check
  }
  return /^[A-Za-z0-9_-]{11}$/.test(trimmed) ? trimmed : undefined;
}
