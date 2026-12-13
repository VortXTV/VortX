import { viewerLocal } from "./viewerLocal";

export const SPEEDS = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2];

/** Remember only the 0.05x steps the ordinary speed menu offers. A hold has its own range. */
export function normalSpeed(rate: number): boolean {
  return rate >= 0.5 && rate <= 2 && Number.isInteger(rate * 20);
}

export function setRate(video: HTMLVideoElement, rate: number): boolean {
  const before = video.playbackRate;
  try {
    if (before !== rate) video.playbackRate = rate;
    if (video.playbackRate === rate) return true;
  } catch { /* Some devices reject rates even inside the usual range. */ }
  try {
    if (video.playbackRate !== before) video.playbackRate = before;
  } catch { /* The menu reports the actual value even when the device cannot restore it. */ }
  return false;
}

export type SpeedMemory = { choice?: ReturnType<typeof speedChoice> };

/** One normal speed per play, including source fallbacks. Only a deliberate opt-in crosses plays. */
export function speedChoice() {
  const viewer = viewerLocal("playback-rate");
  let raw: string | null | undefined;
  if (viewer) {
    try {
      const text = localStorage.getItem(viewer.key);
      if (viewer.current()) raw = text;
    } catch { /* Playback still works without storage. */ }
  }
  const parsed = raw && raw.length <= 4 ? Number(raw) : NaN;
  let saved = normalSpeed(parsed) && String(parsed) === raw ? parsed : null;
  return {
    normal: saved,
    current: () => !viewer || viewer.current(),
    canSave: () => raw !== undefined && !!viewer?.current(),
    remembered: () => saved !== null,
    save(rate: number | null): boolean {
      if (!viewer?.current() || raw === undefined || (rate !== null && !normalSpeed(rate))) return false;
      try {
        // A stale menu may not overwrite a new choice on another tab.
        if (localStorage.getItem(viewer.key) !== raw || !viewer.current()) return false;
        const text = rate === null ? null : String(rate);
        if (text === null) localStorage.removeItem(viewer.key);
        else localStorage.setItem(viewer.key, text);
        if (localStorage.getItem(viewer.key) !== text || !viewer.current()) return false;
        raw = text;
        saved = rate;
        return true;
      } catch { return false; }
    },
  };
}
