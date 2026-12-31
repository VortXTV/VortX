import { canEmbedTrailer, trailerFrame, watchTrailerPlayback } from "../lib/trailerPlayback";

/** Expand the exact live element in place. Moving a video between parents can restart it
 *  on a TV. Only the presentation changes, without a second player or a progress entry. */
export function expandTrailer(layer: HTMLElement, clip: HTMLVideoElement, title: string,
  current: () => boolean, soundAllowed: () => boolean, back: () => void, stop: () => void,
  exact?: { id: string; allowed(): boolean }) {
  const bar = document.createElement("div");
  bar.className = "trailer-controls";
  bar.innerHTML = `
    <button type="button" class="chip" data-trailer-back>Back</button>
    <button type="button" class="chip" data-trailer-seek="-10" aria-label="Back 10 seconds">−10s</button>
    <button type="button" class="chip" data-trailer-pause>Pause</button>
    <button type="button" class="chip" data-trailer-seek="10" aria-label="Forward 10 seconds">+10s</button>
    <button type="button" class="chip" data-trailer-sound>Unmute</button>
    <span class="trailer-time"></span>`;
  const close = bar.querySelector<HTMLButtonElement>("[data-trailer-back]")!;
  const toggle = bar.querySelector<HTMLButtonElement>("[data-trailer-pause]")!;
  const sound = bar.querySelector<HTMLButtonElement>("[data-trailer-sound]")!;
  const time = bar.querySelector<HTMLElement>(".trailer-time")!;
  const seeks = bar.querySelectorAll<HTMLButtonElement>("[data-trailer-seek]");
  let retired = false;
  let resuming = false;
  const live = () => !retired && layer.isConnected && current();
  let frame: HTMLIFrameElement | undefined;
  let viewerInterrupted = false;
  const pressed = new Map<number | string, HTMLButtonElement>();
  const stopWatch = watchTrailerPlayback(clip, live, stalledAt => { if (!recover(stalledAt)) stop(); },
    () => { viewerInterrupted = true; });
  function recover(stalledAt?: number) {
    if (frame) return true;
    // An iframe cannot inherit the local gain limit. Never unmute, boost or
    // initiate an automatic load after the viewer has paused or sought.
    if (!exact || viewerInterrupted || pressed.size || !live() || !canEmbedTrailer(clip, stalledAt) ||
        (clip.paused && clip.error?.code !== 2) ||
        !exact.allowed() || clip.muted || clip.volume !== 1 || !Number.isFinite(clip.currentTime) ||
        clip.currentTime <= 0 || clip.currentTime >= clip.duration) return false;
    frame = trailerFrame(exact.id, true, clip.currentTime);
    if (!frame) return false;
    stopWatch();
    clip.pause();
    clip.removeAttribute("src");
    clip.load();
    clip.style.display = "none";
    layer.insertBefore(frame, bar);
    bar.textContent = "";
    bar.appendChild(close);
    close.focus({ preventScroll: true });
    return true;
  }
  function refreshSound() {
    if (frame) {
      if (!live() || !soundAllowed() || clip.muted || clip.volume !== 1) stop();
      return;
    }
    const focused = document.activeElement === sound;
    sound.hidden = !soundAllowed();
    if (sound.hidden) {
      if (!clip.muted) clip.muted = true;
      if (focused) close.focus({ preventScroll: true });
    }
    sound.textContent = clip.muted ? "Unmute" : "Mute";
  }
  const clock = (seconds: number) => Math.floor(seconds / 60) + ":" + String(Math.floor(seconds % 60)).padStart(2, "0");
  function progress() {
    const finite = Number.isFinite(clip.duration) && clip.duration > 0;
    for (const button of seeks) button.hidden = !finite;
    const label = clock(clip.currentTime) + (finite ? " / " + clock(clip.duration) : "");
    if (time.textContent !== label) time.textContent = label;
    const action = clip.paused ? "Play" : "Pause";
    if (toggle.textContent !== action) toggle.textContent = action;
  }
  const playing = () => {
    if (!live()) return stop();
    if (frame) return clip.pause();
    progress();
  };
  // The browser can report a failure between pressing a control and its click.
  // Track each press until activation or cancellation, without treating Unmute as Pause.
  const controls = [close, toggle, sound, ...seeks];
  const press = (id: number | string, target: EventTarget | null) => {
    const button = controls.find(control => control.contains(target as Node));
    if (!frame && button && !button.hidden && !button.disabled) pressed.set(id, button);
  };
  const pointer = (event: PointerEvent) => press(event.pointerId, event.target);
  const release = (event: PointerEvent | KeyboardEvent) => {
    const id = "pointerId" in event ? event.pointerId : event.key;
    const button = pressed.get(id);
    if (!button) return;
    if (clip.error) viewerInterrupted = true;
    if (event.type === "pointercancel" || !button.contains(event.target as Node)) pressed.delete(id);
  };
  const activate = (event: MouseEvent) => {
    for (const [id, button] of pressed) if (button.contains(event.target as Node)) {
      if (clip.error) viewerInterrupted = true;
      pressed.delete(id);
    }
  };
  const key = (event: KeyboardEvent) => {
    if (event.key === "MediaPause" || event.key === "MediaPlayPause") viewerInterrupted = true;
    if (event.key === " " || event.key === "Enter") press(event.key, document.activeElement);
    if (event.key === "Escape") {
      event.preventDefault();
      event.stopPropagation();
      if (!event.repeat) back();
    } else if (event.key === "Tab" && !frame) {
      const buttons = Array.from(bar.querySelectorAll<HTMLButtonElement>("button:not([hidden])"));
      const index = buttons.findIndex(button => button === document.activeElement);
      event.preventDefault();
      buttons[(index + (event.shiftKey ? -1 : 1) + buttons.length) % buttons.length]?.focus();
    }
  };
  const focus = (event: FocusEvent) => {
    if (!layer.contains(event.target as Node) && live()) close.focus({ preventScroll: true });
  };
  close.addEventListener("click", back);
  toggle.addEventListener("click", async () => {
    if (frame || !live() || resuming) return;
    viewerInterrupted = true;
    if (clip.error) return; // Pause may still be on screen while the error event is queued.
    if (!clip.paused) { clip.pause(); progress(); return; }
    resuming = true;
    try {
      await clip.play();
      // Back can return the same element to the inline presentation while play() settles.
      if (retired) { if (!clip.isConnected) clip.pause(); return; }
      if (!live()) return stop();
      progress();
    } catch { if (!retired) stop(); }
    finally { resuming = false; }
  });
  for (const button of seeks) button.addEventListener("click", () => {
    if (frame || !live() || !Number.isFinite(clip.duration) || clip.duration <= 0) return;
    viewerInterrupted = true;
    try { clip.currentTime = Math.max(0, Math.min(clip.duration, clip.currentTime + Number(button.dataset.trailerSeek))); }
    catch { button.disabled = true; }
  });
  sound.addEventListener("click", () => {
    if (frame || !live() || !soundAllowed() || (clip.muted && clip.error)) return;
    try { clip.muted = !clip.muted; } catch { sound.disabled = true; }
    refreshSound();
  });
  layer.id = "featured-expanded";
  layer.setAttribute("role", "dialog");
  layer.setAttribute("aria-modal", "true");
  layer.setAttribute("aria-label", title + " · Trailer");
  clip.removeAttribute("aria-hidden");
  layer.appendChild(bar);
  document.documentElement.classList.add("trailer-open");
  bar.addEventListener("pointerdown", pointer, true);
  bar.addEventListener("click", activate, true);
  document.addEventListener("pointerup", release, true);
  document.addEventListener("pointercancel", release, true);
  document.addEventListener("keyup", release, true);
  document.addEventListener("keydown", key, true);
  document.addEventListener("focusin", focus, true);
  for (const event of ["timeupdate", "durationchange", "pause"]) clip.addEventListener(event, progress);
  clip.addEventListener("playing", playing);
  clip.addEventListener("volumechange", refreshSound);
  progress();
  refreshSound();
  close.focus({ preventScroll: true });
  return {
    refreshSound,
    recover,
    get embedded() { return !!frame; },
    dispose() {
      frame?.remove();
      retired = true;
      stopWatch();
      bar.removeEventListener("pointerdown", pointer, true);
      bar.removeEventListener("click", activate, true);
      document.removeEventListener("pointerup", release, true);
      document.removeEventListener("pointercancel", release, true);
      document.removeEventListener("keyup", release, true);
      document.removeEventListener("keydown", key, true);
      document.removeEventListener("focusin", focus, true);
      document.documentElement.classList.remove("trailer-open");
      for (const event of ["timeupdate", "durationchange", "pause"]) clip.removeEventListener(event, progress);
      clip.removeEventListener("playing", playing);
      clip.removeEventListener("volumechange", refreshSound);
      close.removeEventListener("click", back);
      bar.remove();
      clip.setAttribute("aria-hidden", "true");
      for (const name of ["id", "role", "aria-modal", "aria-label"]) layer.removeAttribute(name);
    },
  };
}
