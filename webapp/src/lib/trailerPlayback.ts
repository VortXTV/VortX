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

// Only explicitly watched progressive trailers may re-seek. Keep the very same
// element and URL, never start from zero or spend a second recovery on a bad frame.
export function watchTrailerPlayback(clip: HTMLVideoElement, current: () => boolean, failed: () => void,
  interrupted?: () => void) {
  const picture = trailerPicture(clip);
  let before = clip.currentTime;
  let retried = false, retired = false;
  const reset = () => { before = clip.currentTime; };
  // Media keys and system controls act directly on the element. Exempt only one
  // matching seek cycle for the watchdog's small, same-source picture correction.
  let correction: { target: number; started: boolean } | undefined;
  const interrupt = () => { correction = undefined; interrupted?.(); };
  const seeking = () => {
    if (correction && !correction.started && Math.abs(clip.currentTime - correction.target) <= 0.125)
      correction.started = true;
    else interrupt();
  };
  const seeked = () => {
    if (!correction?.started || Math.abs(clip.currentTime - correction.target) > 0.25) interrupt();
    correction = undefined;
    reset();
  };
  const watch = window.setInterval(() => {
    if (retired || !current() || clip.error || clip.ended) return dispose();
    if (clip.paused || document.hidden || document.pictureInPictureElement === clip || remoteSound(clip) ||
        navigator.onLine === false || clip.currentTime < before || picture.movingSince(before)) return reset();
    if (clip.seeking && !retried) return reset();

    const time = picture.latest() + 0.05;
    if (!retried && time >= 0.25 && time >= before && time < clip.duration) {
      try {
        for (let i = 0; i < clip.seekable.length; i++) {
          if (time < clip.seekable.start(i) || time >= clip.seekable.end(i)) continue;
          retried = true;
          correction = { target: time, started: false };
          clip.currentTime = time;
          return reset();
        }
      } catch { /* The host may withdraw the range while the stream stalls. */ }
    }
    dispose();
    if (current()) failed();
  }, 8000);
  clip.addEventListener("pause", interrupt);
  clip.addEventListener("seeking", seeking);
  clip.addEventListener("seeked", seeked);
  function dispose() {
    if (retired) return;
    retired = true;
    window.clearInterval(watch);
    clip.removeEventListener("pause", interrupt);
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
export function canEmbedTrailer(clip: HTMLVideoElement) {
  return window.top === window && location.origin === "https://web.vortx.tv" && !document.hidden &&
    document.hasFocus?.() !== false && navigator.onLine !== false && !document.pictureInPictureElement &&
    !clip.ended && !clip.seeking && clip.error?.code !== 1 && !remoteSound(clip);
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
  const allowed = () => !signal.aborted && current() && validTrailerID(id) &&
    canEmbedTrailer(clip) && !host.classList.contains("pl-mini");
  for (const event of ["play", "playing", "seeking", "ended"]) clip.addEventListener(event, clear);
  signal.addEventListener("abort", () => {
    clear();
    for (const event of ["play", "playing", "seeking", "ended"]) clip.removeEventListener(event, clear);
  }, { once: true });
  return () => {
    const stage = host.querySelector<HTMLElement>("#pl-stage");
    const row = stage?.querySelector<HTMLElement>(".pl-corner");
    if (!stage?.isConnected || !row || button || !allowed() || !("sandbox" in document.createElement("iframe"))) return;
    const action = document.createElement("button");
    button = action;
    action.type = "button";
    action.className = "chip trailer-alternative";
    action.textContent = "Watch a trailer on YouTube";
    action.addEventListener("click", () => {
      if (button !== action || !stage.isConnected || !stage.contains(action) || host.querySelector("#pl-stage") !== stage ||
          !allowed() || (!clip.error && !clip.paused)) return clear();
      // The embedded player cannot inherit saved volume, mute or Night Sound.
      // Leave alternate cuts paused even on devices that ignore volume assignments.
      const frame = trailerFrame(id, false);
      clear();
      if (frame) open(frame);
    });
    row.classList.add("trailer-choice");
    row.appendChild(action);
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
