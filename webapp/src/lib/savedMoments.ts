import type { PreviewTarget } from "./hostedPreview";
import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { viewerLocal } from "./viewerLocal";

export interface MomentSource {
  preview?: PreviewTarget;
  url: string;
  identity: readonly (string | number | null)[];
  current: () => boolean;
}

// Capture the viewer with the video, never on a later menu tap. Only opaque device-local keys
// and sorted positions in milliseconds are stored. No URL, title, progress or account sync field.
export function savedMoments(video: HTMLVideoElement, source: MomentSource) {
  const viewer = viewerLocal("saved-moments");
  if (!viewer) return null;
  return () => {
    const { duration, videoWidth, videoHeight } = video;
    const eligible = () => viewer.current() && source.current() && video.isConnected &&
      !video.error && !video.ended && video.readyState >= 2 && Number.isFinite(duration) && duration > 0 &&
      video.duration === duration && videoWidth > 0 && videoHeight > 0 &&
      video.videoWidth === videoWidth && video.videoHeight === videoHeight &&
      video.currentSrc === video.src && video.src === new URL(source.url).href &&
      video.seekable.length === 1 && video.seekable.start(0) === 0 &&
      Number.isFinite(video.seekable.end(0)) && video.seekable.end(0) > 0;
    try {
      if (!eligible()) return null;
      const digest = canonicalJSONHashSync([viewer.key, source.identity, source.url, duration, videoWidth, videoHeight],
        "saved-moment-file-v1");
      const key = viewer.key + "." + digest;
      const raw = localStorage.getItem(key);
      if (!eligible() || (raw && raw.length > 16_384)) return null;
      const times: number[] = raw === null ? [] : JSON.parse(raw);
      if (!Array.isArray(times) || !times.every((ms, index) => Number.isSafeInteger(ms) && ms >= 0 &&
        ms < duration * 1000 && (!index || ms > times[index - 1]))) return null;
      return {
        times,
        act(action: "add" | "seek" | "remove", at: number): boolean {
          try {
            if (!eligible() || video.seeking || localStorage.getItem(key) !== raw || !eligible()) return false;
            if (action !== "add" && !times.includes(at)) return false;
            if (action === "seek") {
              if (at / 1000 >= video.seekable.end(0)) return false;
              video.currentTime = at / 1000;
              return true;
            }
            let next: number[];
            if (action === "remove") next = times.filter(ms => ms !== at);
            else {
              const ms = Math.floor(video.currentTime * 1000);
              if (!Number.isSafeInteger(ms) || ms < 0 || ms >= duration * 1000 || ms >= video.seekable.end(0) * 1000) return false;
              if (times.includes(ms)) return true;
              next = [...times, ms].sort((a, b) => a - b);
            }
            const text = next.length ? JSON.stringify(next) : null;
            if (text === null) localStorage.removeItem(key);
            else if (text.length <= 16_384) localStorage.setItem(key, text);
            else return false;
            return localStorage.getItem(key) === text && eligible();
          } catch { return false; }
        },
      };
    } catch { return null; }
  };
}
