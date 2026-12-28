// v2: v1 could contain a `muted: true` written from the autoplay auto-mute (not a real user choice), which
// made every later mobile session start silently with no unmute affordance. Bumping the key drops that
// poisoned state so affected devices reset to sound-on; going forward the auto-mute is never persisted.
export const VOL_KEY = "vortx.web.player.volume.v2";

// A storage event can carry an earlier mute even after a newer value has been saved.
export function readPlayerVolume(eventValue?: string | null): { volume?: number; muted?: boolean } | null {
  try {
    const raw = eventValue === undefined ? localStorage.getItem(VOL_KEY) : eventValue;
    return JSON.parse(raw ?? "null");
  } catch {
    return null;
  }
}

export function changeVolume(video: HTMLVideoElement, delta: number): void {
  const current = Number.isFinite(video.volume) ? video.volume : 1;
  const next = Math.min(1, Math.max(0, current + delta));
  video.volume = next;
  if (delta > 0 && video.muted) video.muted = false;
  if (next === 0) video.muted = true;
}
