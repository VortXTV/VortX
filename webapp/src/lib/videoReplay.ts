import type { replayCaptions } from "./replayCaptions";
import { replayMenu } from "./replayMenu";
import type { trackEditor } from "./trackPreferences";

export interface ReplaySource {
  current(): boolean;
  captions: ReturnType<typeof replayCaptions>;
  rewind?: ReturnType<typeof trackEditor>;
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
  let manual: { from: number; target: number; until: number; duration: number; timer: number;
    apply: (position: number) => boolean } | undefined;
  let manualDuration: number | undefined;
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
    if (pending || manual || stepping || video.seeking || !ready()) return;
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
    } else if (action === "rewind" && source.rewind && !video.mediaKeys && captions.canBorrow()) {
      const enabled = source.rewind.rewind();
      if (enabled === undefined || !source.rewind.save("rewindCaptions", enabled ? "off" : "on")) {
        panel.notice("Could not save your rewind preference.");
      } else if (enabled) stopManual();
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
  function stopManual() {
    if (manual) window.clearTimeout(manual.timer);
    manual = undefined;
    if (manualDuration !== undefined) captions.stopManual();
    manualDuration = undefined;
  }
  // Only transport controls call this path. Seeking events, resume, chapters and scene tools
  // cannot create a request. Keep the original end across a series of short backward steps.
  function manualSeek(target: number) {
    const from = video.currentTime, duration = video.duration;
    const previous = manual;
    if (previous) window.clearTimeout(previous.timer);
    manual = undefined;
    const continuing = previous && previous.duration === duration && Math.abs(from - previous.target) <= 0.5;
    const apply = from - target >= 1 && from - target <= 30 && source.rewind?.rewind() &&
      !document.hidden && !video.mediaKeys && !pending && !stepping && valid() &&
      (continuing || (!video.seeking && ready())) && seekRange(video, target, from) ? captions.prepare() : undefined;
    if (apply) {
      const timer = window.setTimeout(() => {
        if (manual?.timer === timer) { stopManual(); refresh(); }
      }, 15000);
      manual = { from, target, until: continuing ? previous.until : from, duration, apply, timer };
    } else stopManual();
    try {
      video.currentTime = target;
      if (manual && !video.seeking && Math.abs(video.currentTime - target) > 0.5) stopManual();
    } catch { stopManual(); flash("Cannot seek here."); }
  }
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
    stopManual();
    endStep();
    if (pending) window.clearTimeout(pending.timer);
    pending = undefined;
    captions.cancel();
    panel.render(null);
  }
  function refresh(event = "") {
    if (disposed) return;
    if (["emptied", "loadstart", "ended", "error"].includes(event)) return reset();
    if (a === undefined && !captions.active() && !manual && !stepping && !pending && menu.hidden) return;
    if (!valid()) return reset();
    const time = video.currentTime;
    const seeking = video.seeking || event === "seeking";
    // A finite, sliding playlist can lose its beginning without changing duration.
    if (!seeking && !seekRange(video, 0.25, 0.25)) return reset();
    if ((manual && manual.duration !== video.duration) || (manualDuration !== undefined && manualDuration !== video.duration) ||
        document.hidden || video.mediaKeys || (event === "storage" && !source.rewind?.rewind())) stopManual();
    if (manual && !seeking && event === "seeked") {
      const request = manual;
      window.clearTimeout(request.timer);
      manual = undefined;
      if (Math.abs(time - request.target) <= 0.5 && request.from - time >= 1 && request.from - time <= 30 &&
          seekRange(video, time, request.from) && source.rewind?.rewind() && request.apply(request.until)) {
        if (b !== undefined && request.until >= b) clear();
        manualDuration = video.duration;
      } else stopManual();
    }
    if (pending && !seeking && (event === "seeked" || event === "timeupdate")) {
      settle(Math.abs(time - pending.target) <= 0.5);
    } else if (!pending && !manual && event === "seeking") captions.stopRewind();
    if (a !== undefined && (nearEnd() || (b !== undefined && (
      time < a - 0.25 || time > b + (seeking || event === "seeked" ? 0.25 : 1.5) ||
      (!seeking && !seekRange(video, a, b)))))) clear();
    if (captions.active()) captions.sync(!seeking && !pending && !manual);
    if (a !== undefined && b !== undefined && event === "timeupdate" && time >= b &&
        !pending && !manual && !seeking && !video.paused && !scrubbing() && !document.hidden && ready()) {
      seek(a, true);
    }
    if (menu.hidden) return;
    if (!seeking && !ready()) return panel.render(null);
    const available = captions.available();
    const marks = !nearEnd(), frame = canStep();
    const onRewind = source.rewind && !video.mediaKeys && captions.canBorrow() ? source.rewind.rewind() : undefined;
    panel.render(marks || frame || available || captions.automatic() || onRewind !== undefined ? {
      a, b, marks, frame, captions: available && time > 0,
      onRewind,
      onMute: (available || captions.automatic()) && typeof video.muted === "boolean" ? captions.automatic() : undefined,
      busy: !!pending || !!manual || !!stepping || seeking,
    } : null);
  }
  return { refresh, manualSeek, stopManual, busy: () => a !== undefined || !!pending || !!manual || !!stepping,
    dispose() { disposed = true; reset(); panel.dispose(); } };
}
