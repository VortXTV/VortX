import { watchTrailerPlayback } from "../lib/trailerPlayback";

/** Expand the exact live element in place. Moving a video between parents can restart it
 *  on a TV. Only the presentation changes, without a second player or a progress entry. */
export function expandTrailer(layer: HTMLElement, clip: HTMLVideoElement, title: string,
  current: () => boolean, soundAllowed: () => boolean, back: () => void, stop: () => void) {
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
  const stopWatch = watchTrailerPlayback(clip, live, stop);
  function refreshSound() {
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
    progress();
  };
  const key = (event: KeyboardEvent) => {
    if (event.key === "Escape") {
      event.preventDefault();
      event.stopPropagation();
      if (!event.repeat) back();
    } else if (event.key === "Tab") {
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
    if (!live() || resuming) return;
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
    if (!live() || !Number.isFinite(clip.duration) || clip.duration <= 0) return;
    try { clip.currentTime = Math.max(0, Math.min(clip.duration, clip.currentTime + Number(button.dataset.trailerSeek))); }
    catch { button.disabled = true; }
  });
  sound.addEventListener("click", () => {
    if (!live() || !soundAllowed()) return;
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
    dispose() {
      retired = true;
      stopWatch();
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
