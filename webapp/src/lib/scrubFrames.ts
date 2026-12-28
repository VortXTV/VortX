import { hostedFrames } from "./hostedPreview";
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
type PreviewOptions = Partial<PreviewSettings> & {
  allow?: (start: number, end: number, hosted: boolean) => boolean;
};

export function scrubFrames(video: HTMLVideoElement, frame: HTMLCanvasElement, source: MomentSource,
  captureLocal = true, { density = "standard", delay = 0, allow = () => true }: PreviewOptions = {}) {
  if (density === "off") return;
  const { cells, seconds, width, height } = grids[density];
  const times = new Map<number, number>();
  let sheet: HTMLCanvasElement | undefined;
  let captures = 0, spent = 0;
  let blocked = false, displayed: number | undefined;
  let hosted: ReturnType<typeof hostedFrames>;
  let attempted = false, revision = 0;
  let active: number | undefined, timer: number | undefined;
  let showingHosted: { x: number; y: number } | undefined;
  let address: string;
  try { address = new URL(source.url).href; } catch { return; }

  function conceal() {
    frame.hidden = true;
    displayed = undefined;
    if (frame.width) frame.width = 0;
    showingHosted = undefined;
  }
  function cancel() {
    revision++;
    if (timer !== undefined) window.clearTimeout(timer);
    timer = undefined;
    active = undefined;
    if (hosted && !hosted.ready()) hosted.dispose();
  }
  function hide() {
    cancel();
    conceal();
  }
  function clear() {
    hide();
    hosted?.dispose();
    hosted = undefined;
    times.clear();
    if (sheet) sheet.width = 0;
    sheet = undefined;
  }
  function retire() { blocked = true; clear(); }
  function local() {
    const link = (navigator as Navigator & { connection?: { saveData?: boolean } }).connection;
    return !link?.saveData && !blocked && video.isConnected && !document.hidden && !video.error && !video.ended &&
      video.src === address && video.currentSrc === address && !video.srcObject &&
      output.local() && document.pictureInPictureElement !== video &&
      Number.isFinite(video.duration) && video.duration > 0 && video.videoWidth > 0 && video.videoHeight > 0;
  }
  const interval = () => Math.max(seconds, video.duration / cells);
  function capture() {
    try {
      if (active !== undefined) {
        if (!local() || !source.current()) return clear();
        if (video.seeking || active >= video.duration) return hide();
        // Chapters can change in place without a track event or pointer movement.
        // Recheck the entire displayed interval without repainting or starting a read.
        if (showingHosted && !hosted?.tile(active)) return hide();
        if (displayed !== undefined) {
          const sample = times.get(displayed);
          if (sample === undefined || !allow(sample, active + 0.001, false)) return hide();
        }
      }
      if (!captureLocal || captures >= cells || spent >= MAX_CAPTURE_MS || blocked || video.paused || video.seeking ||
          video.readyState < 2 || !local()) return;
      const time = video.currentTime;
      if (!Number.isFinite(time) || time < 0 || time >= video.duration) return;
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
    } catch { retire(); }
  }
  function request(time: number) {
    const token = revision, duration = video.duration;
    // Coalesce multiple pointer events in one turn before spending the only
    // hosted attempt. A change during a read aborts it, without a second try.
    queueMicrotask(() => {
      if (token !== revision || attempted || !source.preview) return;
      try {
        const current = () => duration === video.duration && !video.seeking && local() && source.current();
        if (!current() || !allow(time, time + 0.001, true)) return;
        hosted = hostedFrames(source.preview, duration, current,
          () => { if (token === revision) paint(time); },
          () => { if (showingHosted) conceal(); }, time, (start, end) => allow(start, end, true));
        attempted = !!hosted;
      } catch { hosted?.dispose(); }
    });
  }
  function paint(time: number) {
    try {
      if (!local() || !source.current()) return clear();
      if (video.seeking || !allow(time, time + 0.001, false)) return hide();
      if (source.preview && allow(time, time + 0.001, true)) {
        try {
          if (!attempted) request(time);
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
      // Never borrow a future picture or cross a protected range.
      if (sample === undefined || sample > time || time - sample > 30 || !allow(sample, time + 0.001, false)) return conceal();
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
    if (blocked || (!sheet && !source.preview)) return;
    if (!Number.isFinite(time) || time < 0 || time >= video.duration || video.seeking) return hide();
    if (time !== active) {
      cancel();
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
  const reset = ["emptied", "loadstart", "durationchange", "ended", "error", "enterpictureinpicture"];
  for (const event of reset) video.addEventListener(event, clear);
  video.addEventListener("seeking", hide);
  video.addEventListener("timeupdate", capture);
  const output = pictureOutput(video, clear);
  document.addEventListener("visibilitychange", clear);
  window.addEventListener?.("pagehide", clear);
  return { show, hide, clear, retire, dispose() {
    retire();
    for (const event of reset) video.removeEventListener(event, clear);
    video.removeEventListener("seeking", hide);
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
