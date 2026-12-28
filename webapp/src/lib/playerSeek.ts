/** Key labels follow the selected layout. Pair a hold with its physical release when possible. */
export type PlayerKey = { code: string; label: string };

export function playerKey(e: KeyboardEvent): PlayerKey {
  const code = e.code && e.code !== "Unidentified" && e.code.length > 1 ? e.code : "";
  const fallback = /^Key[A-Z]$/.test(code) ? code.slice(3) : code;
  const label = e.key && e.key !== "Unidentified" ? e.key : fallback;
  return { code, label: label.toLowerCase() };
}

export function sameKey(start: PlayerKey, e: KeyboardEvent): boolean {
  const end = playerKey(e);
  return start.code && end.code ? start.code === end.code : !!start.label && start.label === end.label;
}

export function isTypingTarget(target: EventTarget | null): boolean {
  if (!(target instanceof HTMLElement)) return false;
  const selector = "textarea, select, input:not([type=range]), [role=textbox], [role=searchbox], [role=combobox]";
  return target.isContentEditable || (target.closest ? !!target.closest(selector) : !!target.matches?.(selector));
}

export function editingKey(event: KeyboardEvent): boolean {
  return event.isComposing || event.keyCode === 229 || event.key === "Dead" || event.key === "Process" ||
    isTypingTarget(event.target) || isTypingTarget(document.activeElement);
}

/** Resolve the first press once per player. Repeats cannot change direction when the layout changes. */
export function playerShortcuts() {
  let held: { key: PlayerKey; action: string } | undefined;
  return (event: KeyboardEvent): string => {
    if (event.repeat) return held && sameKey(held.key, event) ? held.action : "";
    const key = playerKey(event);
    const { code, label } = key;
    // A remapped Latin letter is intentional. Fall back to its position only on other scripts.
    const mirrored = (label === "[" || label === "]") && (code === "BracketLeft" || code === "BracketRight");
    const nonLatin = /^\p{Letter}\p{Mark}*$/u.test(label) && !/^\p{Script=Latin}/u.test(label);
    let action = event.key;
    if (label === " ") action = "Space";
    else if (!event.key || event.key === "Unidentified" || mirrored ||
        (nonLatin && /^(Key[A-Z]|BracketLeft|BracketRight)$/.test(code))) action = code;
    else if (event.key.length === 1) action = label;
    held = { key, action };
    return action;
  };
}

/** Nearby taps share a target. A held key never races an idle timer before keyup. */
const TAP_WINDOW_MS = 200;

export function createKeySeek(video: HTMLVideoElement, allowed: () => boolean, preview: (time: number | null) => void,
  seek: (time: number) => void = time => { video.currentTime = time; }) {
  let pending: { key: PlayerKey; time: number; repeats: number; released: boolean } | null = null;
  let timer = 0;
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
    if (event.repeat && (!pending || pending.released || !sameKey(pending.key, event))) return false;
    const key = event.repeat && pending ? pending.key : playerKey(event);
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
    if (!request || request.released || !sameKey(request.key, event)) return;
    if (!allowed() || editingKey(event) || event.defaultPrevented || event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) {
      cancel();
      return;
    }
    request.released = true;
    const commit = () => {
      if (request !== pending) return;
      if (allowed() && !isTypingTarget(document.activeElement) && Number.isFinite(video.duration) && video.duration > 0) {
        seek(Math.min(request.time, video.duration));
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
