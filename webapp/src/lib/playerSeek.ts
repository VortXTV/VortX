/** Nearby taps share a target. A held key never races an idle timer before keyup. */
const TAP_WINDOW_MS = 200;

export function createKeySeek(video: HTMLVideoElement, allowed: () => boolean, preview: (time: number | null) => void) {
  let pending: { key: string; time: number; repeats: number; released: boolean } | null = null;
  let timer = 0;
  const keyOf = (event: KeyboardEvent) => (event.key || event.code || "").toLowerCase();
  function cancel(): boolean {
    if (!pending) return false;
    pending = null;
    window.clearTimeout(timer);
    preview(null);
    return true;
  }
  function press(event: KeyboardEvent, delta: number): boolean {
    if (!allowed() || !Number.isFinite(video.duration) || video.duration <= 0 || !Number.isFinite(video.currentTime) ||
        !Number.isFinite(delta) || delta === 0) return false;
    const key = keyOf(event);
    if (event.repeat && (!pending || pending.released || pending.key !== key)) return false;
    const repeats = event.repeat && pending ? pending.repeats + 1 : 0;
    const stride = repeats >= 12 ? 4 : repeats >= 4 ? 2 : 1;
    const target = (pending?.time ?? video.currentTime) + delta * stride;
    window.clearTimeout(timer);
    pending = { key, time: Math.min(video.duration, Math.max(0, target)), repeats, released: false };
    preview(pending.time);
    return true;
  }
  function release(event: KeyboardEvent): void {
    const request = pending;
    if (!request || request.released || request.key !== keyOf(event)) return;
    if (!allowed() || event.isComposing || event.defaultPrevented || event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) {
      cancel();
      return;
    }
    request.released = true;
    const commit = () => {
      if (request !== pending) return;
      if (allowed() && Number.isFinite(video.duration) && video.duration > 0) {
        video.currentTime = Math.min(request.time, video.duration);
      }
      cancel();
    };
    if (request.repeats) commit();
    else timer = window.setTimeout(commit, TAP_WINDOW_MS);
  }
  document.addEventListener("keyup", release);
  return {
    press, cancel,
    dispose() {
      document.removeEventListener("keyup", release);
      cancel();
    },
  };
}

/** Read a loaded chapter title only. Never enable a track or interpret cue text as markup or a URL. */
export function chapterAt(video: HTMLVideoElement, time: number): string {
  for (let index = 0; index < video.textTracks.length; index++) {
    const track = video.textTracks[index];
    if (track.kind !== "chapters" || track.mode === "disabled") continue;
    let cues: TextTrackCueList | null;
    try { cues = track.cues; } catch { continue; }
    if (!cues) continue;
    for (let i = 0; i < cues.length; i++) {
      const cue = cues[i] as VTTCue;
      if (cue.startTime > time) break;
      if (time < cue.endTime && typeof cue.text === "string") return cue.text.trim().slice(0, 80);
    }
  }
  return "";
}
