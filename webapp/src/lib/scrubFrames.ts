import type { MomentSource } from "./savedMoments";

// One 8 × 8 sheet of small, already presented pictures. No extra player, seeks, readback,
// persistent cache, requests or playback clock. Unseen moments keep the normal text tip.
const SIDE = 8, WIDTH = 160, HEIGHT = 90;

export function scrubFrames(video: HTMLVideoElement, frame: HTMLCanvasElement, source: MomentSource) {
  const times = new Map<number, number>();
  let sheet: HTMLCanvasElement | undefined;
  let blocked = false, displayed: number | undefined;
  let address: string;
  try { address = new URL(source.url).href; } catch { return; }

  function hide() {
    frame.hidden = true;
    displayed = undefined;
  }
  function clear() {
    hide();
    times.clear();
    if (sheet) sheet.width = 0;
    sheet = undefined;
    frame.width = 0;
  }
  function retire() { blocked = true; clear(); }
  function local() {
    const link = (navigator as Navigator & { connection?: { saveData?: boolean } }).connection;
    return !link?.saveData && !blocked && video.isConnected && !document.hidden && !video.error && !video.ended &&
      video.src === address && video.currentSrc === address && !video.srcObject && !video.mediaKeys &&
      (!video.remote || video.remote.state === "disconnected") && document.pictureInPictureElement !== video &&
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
    if (!sheet) return;
    try {
      if (!local() || !source.current()) return clear();
      const cell = Math.floor(time / interval());
      const sample = times.get(cell);
      // Never borrow a future picture or present a very old still as the seek destination.
      if (sample === undefined || sample > time || time - sample > 30) return hide();
      if (displayed === cell) return;
      frame.width = WIDTH;
      frame.height = HEIGHT;
      const context = frame.getContext("2d");
      if (!context) return retire();
      context.drawImage(sheet, cell % SIDE * WIDTH, Math.floor(cell / SIDE) * HEIGHT, WIDTH, HEIGHT, 0, 0, WIDTH, HEIGHT);
      displayed = cell;
      frame.hidden = false;
    } catch { retire(); }
  }
  const reset = ["emptied", "loadstart", "durationchange", "ended", "error", "enterpictureinpicture"];
  for (const event of reset) video.addEventListener(event, clear);
  video.addEventListener("encrypted", retire);
  video.addEventListener("timeupdate", capture);
  video.remote?.addEventListener?.("connecting", clear);
  video.remote?.addEventListener?.("connect", clear);
  document.addEventListener("visibilitychange", clear);
  window.addEventListener?.("pagehide", clear);
  return { show, hide, clear, dispose() {
    retire();
    for (const event of reset) video.removeEventListener(event, clear);
    video.removeEventListener("encrypted", retire);
    video.removeEventListener("timeupdate", capture);
    video.remote?.removeEventListener?.("connecting", clear);
    video.remote?.removeEventListener?.("connect", clear);
    document.removeEventListener("visibilitychange", clear);
    window.removeEventListener?.("pagehide", clear);
  } };
}
