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

// Some mobile and television browsers expose volume but ignore assignments. Probe a
// detached, source-free element, never a playing video, audio device or global mixer.
export function canAdjustVolume() {
  try {
    const media = document.createElement("audio");
    media.volume = .5;
    return media.volume === .5;
  } catch { return false; }
}

// Keyboard, controller, wheel, touch and autoplay recovery must clamp before writing.
// The requested level survives a temporary limit without being copied to another viewer.
const controls = new WeakMap<HTMLVideoElement, (value: number) => boolean>();

function writeLevel(video: HTMLVideoElement, value: number) {
  if (!Number.isFinite(value)) return false;
  try {
    if (video.volume !== value) video.volume = value;
    return Math.abs(video.volume - value) <= .0001;
  } catch { return false; }
}

export function remoteSound(video: HTMLVideoElement & { webkitCurrentPlaybackTargetIsWireless?: boolean }) {
  try {
    return !!video.webkitCurrentPlaybackTargetIsWireless || !!video.remote && video.remote.state !== "disconnected";
  } catch { return true; }
}

export function limitPlayerVolume(video: HTMLVideoElement, limit: number, initial?: number) {
  let requested = Number.isFinite(initial) ? Math.max(0, Math.min(1, initial!)) : video.volume;
  let last = video.volume, fixed = !canAdjustVolume(), wireless = remoteSound(video);
  const apply = () => {
    if (remoteSound(video)) { wireless = true; return false; }
    if (wireless) { wireless = false; fixed = !canAdjustVolume(); }
    if (fixed) return false;
    fixed = !writeLevel(video, Math.min(requested, limit));
    last = video.volume;
    return !fixed;
  };
  const write = (level: number) => {
    if (remoteSound(video) || !Number.isFinite(level)) return false;
    const previous = requested;
    requested = Math.max(0, Math.min(limit, level));
    if (apply()) return true;
    requested = previous;
    return false;
  };
  controls.set(video, write);
  apply();
  return {
    available: () => !fixed && !remoteSound(video),
    limit: () => limit,
    requested: () => requested,
    refresh(next: number) {
      // A native slider may already have changed while its volumechange event
      // is queued. Do not adopt a receiver's level when returning to this player.
      if (!wireless && !fixed && !remoteSound(video) && last !== video.volume && Number.isFinite(video.volume))
        requested = Math.min(video.volume, limit);
      limit = next;
      apply();
    },
    observed() {
      if (remoteSound(video) || last === video.volume || !Number.isFinite(video.volume)) return;
      requested = Math.min(video.volume, limit);
      apply();
    },
    dispose() { if (controls.get(video) === write) controls.delete(video); },
  };
}

export function setPlayerVolume(video: HTMLVideoElement, level: number) {
  const write = controls.get(video);
  return write ? write(level) : !remoteSound(video) && writeLevel(video, Math.min(1, Math.max(0, level)));
}

export function changeVolume(video: HTMLVideoElement, delta: number): void {
  const current = Number.isFinite(video.volume) ? video.volume : 1;
  const next = Math.min(1, Math.max(0, current + delta));
  if (!setPlayerVolume(video, next)) return;
  if (delta > 0 && video.muted) video.muted = false;
  if (next === 0) video.muted = true;
}
