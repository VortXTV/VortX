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
