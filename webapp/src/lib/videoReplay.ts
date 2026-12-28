import type { replayCaptions } from "./replayCaptions";
import { replayMenu } from "./replayMenu";

export interface ReplaySource {
  current(): boolean;
  captions: ReturnType<typeof replayCaptions>;
}

function seekRange(video: HTMLVideoElement, from: number, to: number): boolean {
  try {
    const ranges = video.seekable;
    for (let i = 0; i < ranges.length; i++) {
      if (ranges.start(i) <= from && ranges.end(i) >= to) return true;
    }
  } catch { /* An evicted range is no longer seekable. */ }
  return false;
}

export function mountVideoReplay(video: HTMLVideoElement, menu: HTMLElement, source: ReplaySource,
  current: () => boolean, scrubbing: () => boolean, upcoming: () => boolean, close: () => void,
  flash: (message: string) => void) {
  const captions = source.captions;
  const driver = video as HTMLVideoElement & { seekToNextFrame?: () => Promise<void> };
  let a: number | undefined, b: number | undefined;
  let disposed = false, stepFailed = false;
  let stepping: Promise<void> | undefined;
  let stepTimer: number | undefined;
  let pending: { target: number; repeat: boolean; timer: number } | undefined;
  const valid = () => !disposed && current() && source.current() && !video.error && !video.ended &&
    Number.isFinite(video.duration) && video.duration > 0 && Number.isFinite(video.currentTime) &&
    video.currentTime >= 0 && video.currentTime < video.duration;
  const canAct = () => valid() && !menu.hidden && !document.hidden && !scrubbing();
  const canStep = () => !stepFailed && video.paused && !video.mediaKeys && video.duration - video.currentTime > 2 &&
    typeof driver.seekToNextFrame === "function";
  const nearEnd = () => video.currentTime >= video.duration * 0.95 || video.duration - video.currentTime <= 2 || upcoming();
  const panel = replayMenu(menu, canAct, action => {
    if (action === "clear") {
      if (pending?.repeat) settle(true);
      clear();
      return refresh();
    }
    if (pending || stepping || video.seeking || !ready()) return;
    const time = video.currentTime;
    if (action === "a" && !nearEnd()) {
      a = time;
      b = undefined;
    } else if (action === "b" && a !== undefined && !nearEnd()) {
      if (time - a < 2) return panel.notice("Set B at least 2 seconds after A.");
      if (!seekRange(video, a, time)) return panel.notice("This section is not seekable.");
      // A repeat ending inside the rewind must not pin temporary subtitles on.
      captions.stopRewind();
      b = time;
      seek(a, true);
    } else if (action === "captions" && captions.available()) {
      const target = Math.max(0, time - 10);
      if (target === time || !seekRange(video, target, time)) return panel.notice("Cannot rewind here.");
      if (!captions.rewind(time)) return panel.notice("These subtitles are unavailable.");
      if (a !== undefined && b !== undefined && (target < a || time >= b)) clear();
      if (seek(target, false)) close();
    } else if (action === "mute" && (captions.automatic() || captions.available())) {
      if (!captions.toggle()) panel.notice("These subtitles are unavailable.");
    } else if (action === "frame" && canStep()) {
      try {
        const task = stepping = driver.seekToNextFrame!();
        const done = (success: boolean) => {
          if (task !== stepping) return;
          endStep();
          if (!valid()) return reset();
          if (!success || (video.paused && video.currentTime <= time)) frameFailure();
          refresh();
        };
        stepTimer = window.setTimeout(() => done(false), 5000);
        void task.then(() => done(true), () => done(false));
      } catch { frameFailure(); }
    }
    refresh();
  });
  function endStep() {
    stepping = undefined;
    if (stepTimer !== undefined) window.clearTimeout(stepTimer);
    stepTimer = undefined;
  }
  function frameFailure() {
    endStep();
    stepFailed = true;
    panel.notice("Frame stepping is unavailable for this video.");
  }
  function ready() {
    return video.readyState >= 2 && video.videoWidth > 0 && seekRange(video, 0.25, 0.25) &&
      seekRange(video, video.currentTime, video.currentTime);
  }
  function clear() { a = b = undefined; }
  function settle(success: boolean) {
    if (!pending) return;
    const { timer, repeat } = pending;
    pending = undefined;
    window.clearTimeout(timer);
    if (success) return;
    if (repeat) clear();
    else captions.stopRewind();
    if (!valid()) return;
    const message = repeat ? "Could not repeat this section." : "Could not rewind this video.";
    if (menu.hidden) flash(message);
    else panel.notice(message);
  }
  function seek(target: number, repeat: boolean) {
    const timer = window.setTimeout(() => {
      if (pending?.timer === timer) { settle(false); refresh(); }
    }, 15000);
    pending = { target, repeat, timer };
    try {
      video.currentTime = target;
      if (video.seeking || Math.abs(video.currentTime - target) <= 0.25) return true;
    } catch { /* Rejected seek. */ }
    settle(false);
    return false;
  }
  function reset() {
    clear();
    endStep();
    if (pending) window.clearTimeout(pending.timer);
    pending = undefined;
    captions.cancel();
    panel.render(null);
  }
  function refresh(event = "") {
    if (disposed) return;
    if (["emptied", "loadstart", "ended", "error"].includes(event)) return reset();
    if (a === undefined && !captions.active() && !stepping && !pending && menu.hidden) return;
    if (!valid()) return reset();
    const time = video.currentTime;
    const seeking = video.seeking || event === "seeking";
    // A finite, sliding playlist can lose its beginning without changing duration.
    if (!seeking && !seekRange(video, 0.25, 0.25)) return reset();
    if (pending && !seeking && (event === "seeked" || event === "timeupdate")) {
      settle(Math.abs(time - pending.target) <= 0.5);
    } else if (!pending && event === "seeking") captions.stopRewind();
    if (a !== undefined && (nearEnd() || (b !== undefined && (
      time < a - 0.25 || time > b + (seeking || event === "seeked" ? 0.25 : 1.5) ||
      (!seeking && !seekRange(video, a, b)))))) clear();
    if (captions.active()) captions.sync(!seeking && !pending);
    if (a !== undefined && b !== undefined && event === "timeupdate" && time >= b &&
        !pending && !seeking && !video.paused && !scrubbing() && !document.hidden && ready()) {
      seek(a, true);
    }
    if (menu.hidden) return;
    if (!seeking && !ready()) return panel.render(null);
    const available = captions.available();
    const marks = !nearEnd(), frame = canStep();
    panel.render(marks || frame || available || captions.automatic() ? {
      a, b, marks, frame, captions: available && time > 0,
      onMute: (available || captions.automatic()) && typeof video.muted === "boolean" ? captions.automatic() : undefined,
      busy: !!pending || !!stepping || seeking,
    } : null);
  }
  return { refresh, busy: () => a !== undefined || !!pending || !!stepping, dispose() { disposed = true; reset(); panel.dispose(); } };
}
