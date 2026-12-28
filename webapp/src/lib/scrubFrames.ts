import { hostedFrames } from "./hostedPreview";
import { observeOutput } from "./playerReceiver";
import type { MomentSource } from "./savedMoments";

// One local 8 × 8 sheet of already presented pictures. The optional hosted
// sheet never enters the local capture, saved moments or frame export path.
const SIDE = 8, WIDTH = 160, HEIGHT = 90;

export function scrubFrames(video: HTMLVideoElement, frame: HTMLCanvasElement, source: MomentSource, captureLocal = true) {
  const times = new Map<number, number>();
  let sheet: HTMLCanvasElement | undefined;
  let blocked = false, displayed: number | undefined;
  let hosted: ReturnType<typeof hostedFrames>;
  // Visibility, output and duration events retire pictures. Only mounting a
  // new source may renew the budget for a hosted index and its single JPEG.
  let attempted = false;
  let active: number | undefined;
  let showingHosted: { x: number; y: number } | undefined;
  let address: string;
  try { address = new URL(source.url).href; } catch { return; }

  function conceal() {
    frame.hidden = true;
    displayed = undefined;
    if (showingHosted) frame.width = 0;
    showingHosted = undefined;
  }
  function hide() {
    active = undefined;
    conceal();
  }
  function clear() {
    hide();
    hosted?.dispose();
    hosted = undefined;
    times.clear();
    if (sheet) sheet.width = 0;
    sheet = undefined;
    frame.width = 0;
  }
  function retire() { blocked = true; clear(); }
  function local() {
    const link = (navigator as Navigator & { connection?: { saveData?: boolean } }).connection;
    return !link?.saveData && !blocked && video.isConnected && !document.hidden && !video.error && !video.ended &&
      video.src === address && video.currentSrc === address && !video.srcObject &&
      output.local() && document.pictureInPictureElement !== video &&
      Number.isFinite(video.duration) && video.duration > 0 && video.videoWidth > 0 && video.videoHeight > 0;
  }
  const interval = () => Math.max(1, video.duration / (SIDE * SIDE));
  function capture() {
    try {
      if (blocked || video.paused || video.seeking || video.readyState < 2 || !local()) return;
      const time = video.currentTime;
      if (!Number.isFinite(time) || time < 0 || time >= video.duration) return;
      const cell = Math.floor(time / interval());
      if (times.has(cell) || cell >= SIDE * SIDE || !source.current()) return;
      if (!sheet) {
        sheet = document.createElement("canvas");
        sheet.width = SIDE * WIDTH;
        sheet.height = SIDE * HEIGHT;
      }
      const context = sheet.getContext("2d");
      if (!context) return retire();
      const scale = Math.min(WIDTH / video.videoWidth, HEIGHT / video.videoHeight);
      const w = video.videoWidth * scale, h = video.videoHeight * scale;
      context.drawImage(video, cell % SIDE * WIDTH + (WIDTH - w) / 2,
        Math.floor(cell / SIDE) * HEIGHT + (HEIGHT - h) / 2, w, h);
      times.set(cell, time);
    } catch { retire(); }
  }
  function show(time: number) {
    if (!sheet && !source.preview) return;
    try {
      if (!local() || !source.current()) return clear();
      const duration = video.duration;
      if (!Number.isFinite(time) || time < 0 || time >= duration) return hide();
      active = time;
      if (source.preview) {
        try {
          if (!attempted) {
            hosted = hostedFrames(source.preview, duration,
              () => video.duration === duration && local() && source.current(),
              () => { if (active !== undefined) show(active); },
              () => { if (showingHosted) conceal(); });
            attempted = !!hosted;
          }
          const tile = hosted?.tile(time);
          if (tile) {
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
      const cell = Math.floor(time / interval());
      const sample = times.get(cell);
      // Never borrow a future picture or present a very old still as the seek destination.
      if (sample === undefined || sample > time || time - sample > 30) return conceal();
      if (displayed === cell) return;
      frame.width = WIDTH;
      frame.height = HEIGHT;
      const context = frame.getContext("2d");
      if (!context) return retire();
      context.drawImage(sheet, cell % SIDE * WIDTH, Math.floor(cell / SIDE) * HEIGHT, WIDTH, HEIGHT, 0, 0, WIDTH, HEIGHT);
      displayed = cell;
      showingHosted = undefined;
      frame.hidden = false;
    } catch { retire(); }
  }
  const reset = ["emptied", "loadstart", "durationchange", "ended", "error", "enterpictureinpicture"];
  for (const event of reset) video.addEventListener(event, clear);
  if (captureLocal) video.addEventListener("timeupdate", capture);
  const output = pictureOutput(video, clear);
  document.addEventListener("visibilitychange", clear);
  window.addEventListener?.("pagehide", clear);
  return { show, hide, clear, dispose() {
    retire();
    for (const event of reset) video.removeEventListener(event, clear);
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
