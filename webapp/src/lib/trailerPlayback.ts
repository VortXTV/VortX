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
export function watchTrailerPlayback(clip: HTMLVideoElement, current: () => boolean, failed: () => void) {
  const picture = trailerPicture(clip);
  let before = clip.currentTime;
  let retried = false, retired = false;
  const reset = () => { before = clip.currentTime; };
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
          clip.currentTime = time;
          return reset();
        }
      } catch { /* The host may withdraw the range while the stream stalls. */ }
    }
    dispose();
    if (current()) failed();
  }, 8000);
  clip.addEventListener("seeked", reset);
  function dispose() {
    if (retired) return;
    retired = true;
    window.clearInterval(watch);
    clip.removeEventListener("seeked", reset);
    picture.dispose();
  }
  return dispose;
}
