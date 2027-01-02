import { hostedFrames, matchesPreviewDuration } from "./hostedPreview";
import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { onSessionAuthority } from "./vault";
import { viewerStorageChanged } from "./viewerLocal";
import type { PreviewSettings } from "./playbackChoices";
import { observeOutput } from "./playerReceiver";
import type { MomentSource } from "./savedMoments";

// Less than one megapixel at every density. Only already presented frames enter
// this memory-only sheet. A new sheet does not renew the mounted file's budget.
const grids = {
  light: { cells: 32, seconds: 20, width: 160, height: 90 },
  standard: { cells: 64, seconds: 10, width: 160, height: 90 },
  dense: { cells: 128, seconds: 5, width: 112, height: 63 },
};
const COLS = 8, WIDTH = 160, HEIGHT = 90;
const SLOW_CAPTURE_MS = 12, MAX_CAPTURE_MS = 96;
const NEAREST_SECONDS = 30;
type PreviewOptions = Partial<PreviewSettings> & {
  viewer?: { key: string; current: () => boolean };
  allow?: (start: number, end: number, hosted: boolean) => boolean;
};

// Keep one bounded atlas in this tab. A title, duration or URL alone is never file proof.
// The installation, edition and media path are digested once. Rotating query tokens are not retained.
function sheetKey(source: MomentSource, viewer: string, address: URL) {
  const target = source.preview;
  if (!target || !target.current() || address.origin.length > 1024 || address.pathname.length > 4096 || source.identity.length > 8 ||
      source.identity.some(part => typeof part === "string" && part.length > 8192)) return;
  return canonicalJSONHashSync([viewer, source.identity, target.path, target.edition, address.origin, address.pathname], "seek-sheet-v1");
}

interface SavedFrames {
  key: string; duration: number; density: string; width: number; height: number;
  sheet: HTMLCanvasElement; times: Map<number, number>; current: () => boolean;
}
let saved: SavedFrames | undefined;
function forget() {
  if (saved) saved.sheet.width = 0;
  saved = undefined;
}
if (typeof window !== "undefined") {
  onSessionAuthority(forget);
  for (const event of ["vortx:profile-changed", "vortx:addons-changed", "pagehide"]) window.addEventListener?.(event, forget);
  window.addEventListener?.("storage", e => {
    if (viewerStorageChanged(e) || e.key?.startsWith("vortx.web.addons.v1")) forget();
  });
}

export function scrubFrames(video: HTMLVideoElement, frame: HTMLCanvasElement, source: MomentSource,
  captureLocal = true, { density = "standard", delay = 0, viewer, allow = () => true }: PreviewOptions = {}) {
  if (density === "off") return;
  const { cells, seconds, width, height } = grids[density];
  const movie = source.preview?.movie ?? source.identity[0] === "movie";
  const matches = (duration: number) => matchesPreviewDuration(duration, video.duration, movie);
  let times = new Map<number, number>();
  let originalDuration: number | undefined;
  let restored = false;
  let sheet: HTMLCanvasElement | undefined;
  let captures = 0, spent = 0;
  let blocked = false, displayed: number | undefined;
  let hosted: ReturnType<typeof hostedFrames>;
  let attempted = false, reopen = false, revision = 0;
  let active: number | undefined, timer: number | undefined;
  let showingHosted: { x: number; y: number } | undefined;
  let address: string, key: string | undefined;
  try {
    const url = new URL(source.url);
    address = url.href;
    if (viewer) key = sheetKey(source, viewer.key, url);
  } catch { return; }

  function conceal() {
    frame.hidden = true;
    displayed = undefined;
    if (frame.width) frame.width = 0;
    showingHosted = undefined;
  }
  function cancel(moving = false) {
    revision++;
    if (timer !== undefined) window.clearTimeout(timer);
    timer = undefined;
    active = undefined;
    if (!moving && hosted && !hosted.ready()) {
      // A cancelled local decode can be repeated without another download.
      reopen ||= hosted.decodingSaved();
      hosted.dispose();
    }
  }
  function hide() {
    cancel();
    conceal();
  }
  function clear() {
    hide();
    // Release decoded pixels when the output or tab changes. A later scrub may
    // re-decode the verified sheet, without renewing this mount's network budget.
    if (hosted?.ready() && key) reopen = true;
    hosted?.dispose();
    hosted = undefined;
    originalDuration = undefined;
    times.clear();
    if (sheet) sheet.width = 0;
    sheet = undefined;
  }
  function retire() { blocked = true; clear(); }
  function local(ending = false) {
    return !blocked && video.isConnected && !document.hidden && !video.error && (ending || !video.ended) &&
      video.src === address && video.currentSrc === address && !video.srcObject && (!source.preview || source.preview.current()) &&
      output.local() && document.pictureInPictureElement !== video &&
      Number.isFinite(video.duration) && video.duration > 0 && video.videoWidth > 0 && video.videoHeight > 0;
  }
  function restore() {
    if (restored) return;
    restored = true;
    originalDuration = video.duration;
    if (!saved || !captureLocal || !key || key !== saved.key) return;
    if (!saved.current() || saved.density !== density || saved.width !== video.videoWidth || saved.height !== video.videoHeight ||
        !matches(saved.duration)) return forget();
    ({ sheet, times, duration: originalDuration } = saved);
    saved = undefined;
  }
  // A normal close invalidates the outgoing play token just before disposing its controls.
  // Only verified pixels and the original viewer grant may survive. No player or URL is kept.
  function finish() {
    try {
      if (sheet && times.size && key && viewer?.current() && local(true) &&
          originalDuration && matches(originalDuration)) {
        forget();
        saved = { key, duration: originalDuration, density, width: video.videoWidth, height: video.videoHeight,
          sheet, times, current: viewer.current };
        sheet = undefined;
        times = new Map();
        restored = false;
      }
    } catch { /* Discard on any lost evidence. */ }
    clear();
  }
  const sameDuration = () => originalDuration !== undefined &&
    (originalDuration === video.duration || matches(originalDuration));
  const allowedSample = (sample: number, target: number) => sample < video.duration &&
    allow(Math.min(sample, target), Math.max(sample, target) + 0.001, false);
  // The grid limits capture, not lookup. A scrub can fall just across a cell
  // boundary or just before the first picture we saw after an earlier seek.
  const near = (sample: number, time: number) => Math.abs(time - sample) <= NEAREST_SECONDS ||
    (originalDuration !== undefined && time >= originalDuration && sample < originalDuration &&
      originalDuration - sample <= NEAREST_SECONDS);
  function nearest(time: number, cue?: { start: number; end: number }) {
    let prior: number | undefined, next: number | undefined;
    for (const [cell, sample] of times) {
      if (!near(sample, time) || cue && (sample < cue.start || time < cue.end && sample >= cue.end)) continue;
      if (sample <= time) {
        if (prior === undefined || sample > times.get(prior)!) prior = cell;
      } else if (next === undefined || sample < times.get(next)!) next = cell;
    }
    if (next !== undefined && prior !== undefined && times.get(next)! - time < time - times.get(prior)!) {
      [prior, next] = [next, prior];
    }
    for (const cell of [prior, next]) {
      if (cell !== undefined && allowedSample(times.get(cell)!, time)) return cell;
    }
  }
  // Chapters can change in place without a track event or pointer movement.
  // Recheck the displayed interval without repainting or starting a read.
  function validateShown() {
    if (active === undefined) return true;
    if (!local() || !source.current()) { clear(); return false; }
    const sample = displayed === undefined ? undefined : times.get(displayed);
    if (active >= video.duration || (showingHosted && !hosted?.tile(active)) ||
        (displayed !== undefined && (sample === undefined || !allowedSample(sample, active)))) {
      hide();
      return false;
    }
    return true;
  }
  function changeDuration() {
    try {
      if (sameDuration()) validateShown();
      else clear();
    } catch { retire(); }
  }
  const interval = () => Math.max(seconds, (originalDuration ?? video.duration) / cells);
  function capture() {
    try {
      if (video.ended) return finish();
      if (!validateShown()) return;
      if (!captureLocal || captures >= cells || spent >= MAX_CAPTURE_MS || blocked || video.paused || video.seeking ||
          video.readyState < 2 || !local()) return;
      const time = video.currentTime;
      if (!Number.isFinite(time) || time < 0 || time >= video.duration) return;
      if (!restored) {
        if (!source.current()) return;
        restore();
      }
      if (originalDuration !== undefined && !sameDuration()) clear();
      originalDuration ??= video.duration;
      const cell = Math.floor(time / interval());
      const before = times.get(cell - 1), after = times.get(cell + 1);
      if (times.has(cell) || cell >= cells || (before !== undefined && time - before < seconds) ||
          (after !== undefined && after - time < seconds) || !source.current() || !allow(time, time + 0.001, false)) return;
      const began = performance.now();
      captures++;
      if (!sheet) {
        sheet = document.createElement("canvas");
        sheet.width = COLS * width;
        sheet.height = cells / COLS * height;
      }
      const context = sheet.getContext("2d");
      if (!context) return retire();
      const scale = Math.min(width / video.videoWidth, height / video.videoHeight);
      const w = video.videoWidth * scale, h = video.videoHeight * scale;
      context.drawImage(video, cell % COLS * width + (width - w) / 2,
        Math.floor(cell / COLS) * height + (height - h) / 2, w, h);
      const cost = performance.now() - began;
      spent += cost;
      if (!Number.isFinite(spent) || cost < 0 || cost >= SLOW_CAPTURE_MS) spent = MAX_CAPTURE_MS;
      times.set(cell, time);
      if (active !== undefined && timer === undefined && near(time, active)) {
        paint(active);
      }
    } catch { retire(); }
  }
  function request(time: number) {
    const token = revision, duration = video.duration;
    // Coalesce pointer events before the first request. The whole sheet follows
    // the current position through subsequent movement until the tip is hidden.
    queueMicrotask(() => {
      if (token !== revision || (attempted && !reopen) || !source.preview) return;
      try {
        const current = () => matches(duration) && local() && source.current();
        if (!current() || !allow(time, time + 0.001, true)) return;
        reopen = false;
        hosted = hostedFrames(source.preview, duration, current,
          () => { if (active !== undefined && timer === undefined) paint(active); },
          () => { if (showingHosted) conceal(); }, () => active, (start, end) => allow(start, end, true), key, () => video.duration,
          attempted || video.seeking);
        attempted ||= !!hosted;
      } catch { hosted?.dispose(); }
    });
  }
  function paint(time: number) {
    try {
      if (!local() || !source.current()) return clear();
      if (!allow(time, time + 0.001, false)) return hide();
      restore();
      if (originalDuration !== undefined && !sameDuration()) return clear();
      originalDuration ??= video.duration;
      let cell: number | undefined;
      if (source.preview && allow(time, time + 0.001, true)) {
        try {
          if (!attempted || reopen) request(time);
          const tile = hosted?.tile(time);
          // A nearby local sample fills gaps. Within this cue the viewer's
          // own picture wins, even if it arrived after the hosted sheet.
          if (sheet && tile) cell = nearest(time, tile);
          if (tile && cell === undefined) {
            if (showingHosted?.x === tile.x && showingHosted.y === tile.y) return;
            frame.width = WIDTH;
            frame.height = HEIGHT;
            const context = frame.getContext("2d");
            if (!context) return retire();
            context.drawImage(tile.image, tile.x, tile.y, tile.width, tile.height, 0, 0, WIDTH, HEIGHT);
            displayed = undefined;
            showingHosted = tile;
            frame.hidden = false;
            return;
          }
        } catch { hosted?.dispose(); conceal(); }
      }
      if (!sheet) return conceal();
      cell ??= nearest(time);
      if (cell === undefined) return conceal();
      if (displayed === cell) return;
      frame.width = WIDTH;
      frame.height = HEIGHT;
      const context = frame.getContext("2d");
      if (!context) return retire();
      context.drawImage(sheet, cell % COLS * width, Math.floor(cell / COLS) * height, width, height, 0, 0, WIDTH, HEIGHT);
      displayed = cell;
      showingHosted = undefined;
      frame.hidden = false;
    } catch { retire(); }
  }
  function show(time: number) {
    if (blocked || (!captureLocal && !source.preview)) return;
    if (!Number.isFinite(time) || time < 0 || time >= video.duration) return hide();
    if (time !== active) {
      cancel(true);
      active = time;
      if (delay) {
        conceal();
        const token = revision;
        timer = window.setTimeout(() => {
          if (token !== revision) return;
          timer = undefined;
          paint(time);
        }, delay);
        return;
      }
    }
    if (timer === undefined) paint(time);
  }
  const reset = ["emptied", "loadstart", "error", "enterpictureinpicture"];
  const settled = () => { if (active !== undefined && timer === undefined) paint(active); };
  video.addEventListener("ended", finish);
  video.addEventListener("durationchange", changeDuration);
  window.addEventListener?.("vortx:addons-changed", clear);
  for (const event of reset) video.addEventListener(event, clear);
  video.addEventListener("seeking", hide);
  video.addEventListener("seeked", settled);
  video.addEventListener("timeupdate", capture);
  const output = pictureOutput(video, clear);
  document.addEventListener("visibilitychange", clear);
  window.addEventListener?.("pagehide", clear);
  return { show, hide, clear, retire, dispose() {
    finish();
    blocked = true;
    video.removeEventListener("ended", finish);
    video.removeEventListener("durationchange", changeDuration);
    window.removeEventListener?.("vortx:addons-changed", clear);
    for (const event of reset) video.removeEventListener(event, clear);
    video.removeEventListener("seeking", hide);
    video.removeEventListener("seeked", settled);
    video.removeEventListener("timeupdate", capture);
    output.dispose();
    document.removeEventListener("visibilitychange", clear);
    window.removeEventListener?.("pagehide", clear);
  } };
}

// A browser can announce protected content before mediaKeys is attached. Protection
// retires this video for its lifetime, even if a subsequent frame reports no keys.
function pictureOutput(video: HTMLVideoElement, clear: () => void) {
  const output = observeOutput(video, clear);
  const webkit = video as HTMLVideoElement & { webkitKeys?: unknown; webkitCurrentPlaybackTargetIsWireless?: boolean };
  const protectedMedia = ["encrypted", "waitingforkey", "webkitneedkey"];
  let protectedPicture = false;
  function retire() { protectedPicture = true; clear(); }
  for (const event of protectedMedia) video.addEventListener(event, retire);
  video.addEventListener("webkitcurrentplaybacktargetiswirelesschanged", clear);
  return {
    local() {
      if (!protectedPicture && (video.mediaKeys || webkit.webkitKeys)) retire();
      return !protectedPicture && !webkit.webkitCurrentPlaybackTargetIsWireless && output.local();
    },
    dispose() {
      output.dispose();
      for (const event of protectedMedia) video.removeEventListener(event, retire);
      video.removeEventListener("webkitcurrentplaybacktargetiswirelesschanged", clear);
    },
  };
}

/** Save only the picture selected by the viewer, never a later frame or a new source.
 *  PNG encoding is asynchronous. A retired button must not publish its result. */
export function mountFrameSave(video: HTMLVideoElement, button: HTMLButtonElement,
  admitted: (() => boolean) | undefined, interactive: () => boolean, flash: (message: string) => void) {
  button.hidden = button.disabled = true;
  if (!admitted) return;
  let pending: HTMLCanvasElement | undefined;
  function cancel() {
    if (pending) pending.width = 0;
    pending = undefined;
  }
  let generation = 0;
  function hide() {
    generation++;
    cancel();
    button.hidden = button.disabled = true;
  }
  function refresh() {
    hide();
    if (!document.hidden) offer();
  }
  const output = pictureOutput(video, refresh);
  const available = () => output.local() && button.isConnected && video.isConnected && !document.hidden &&
    document.pictureInPictureElement !== video && !video.error && !video.ended && !video.seeking &&
    video.readyState >= 2 && !video.srcObject && !!video.src && video.currentSrc === video.src && admitted();
  // The player accepts its first measured picture later in the same event. Until then
  // keep the action out of the tab order, including for native or managed playlists.
  function offer() {
    const revision = ++generation;
    queueMicrotask(() => {
      if (revision !== generation) return;
      try {
        if (available()) button.hidden = button.disabled = false;
        else hide();
      } catch { hide(); }
    });
  }
  const failed = () => flash("Frame grab isn't available for this source");
  function save() {
    if (pending || button.hidden || !interactive()) return;
    try {
      const { videoWidth: width, videoHeight: height, currentTime: time, currentSrc: source } = video;
      if (!available() || !Number.isFinite(time) || time < 0 || !Number.isSafeInteger(width) ||
          !Number.isSafeInteger(height) || width < 1 || height < 1 || width * height > 8192 * 4320) return failed();
      const canvas = document.createElement("canvas");
      canvas.width = width;
      canvas.height = height;
      const context = canvas.getContext("2d");
      if (!context) return failed();
      pending = canvas;
      context.drawImage(video, 0, 0, width, height);
      canvas.toBlob(blob => {
        if (canvas !== pending) return;
        cancel();
        try {
          if (source !== video.currentSrc || !available() || !interactive()) return;
          if (!blob) return failed();
          const a = document.createElement("a");
          const url = URL.createObjectURL(blob);
          try {
            a.href = url;
            a.download = `vortx-frame-${Math.floor(time)}s.png`;
            a.click();
            flash("Frame download started");
          } finally { window.setTimeout(() => URL.revokeObjectURL(url), 1000); }
        } catch { failed(); }
      }, "image/png");
    } catch {
      // A redirect may still have tainted the canvas. Never retry the source.
      cancel();
      failed();
    }
  }
  const reset = ["emptied", "loadstart", "ended", "error", "enterpictureinpicture", "seeking"];
  const ready = ["playing", "seeked", "leavepictureinpicture"];
  for (const event of reset) video.addEventListener(event, hide);
  for (const event of ready) video.addEventListener(event, offer);
  document.addEventListener("visibilitychange", refresh);
  window.addEventListener?.("pagehide", hide);
  window.addEventListener?.("pageshow", offer);
  button.addEventListener("click", save);
  return { refresh, hide, dispose() {
    hide();
    button.removeEventListener("click", save);
    for (const event of ready) video.removeEventListener(event, offer);
    for (const event of reset) video.removeEventListener(event, hide);
    document.removeEventListener("visibilitychange", refresh);
    window.removeEventListener?.("pagehide", hide);
    window.removeEventListener?.("pageshow", offer);
    output.dispose();
  } };
}
