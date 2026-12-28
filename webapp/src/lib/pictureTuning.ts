// Only fixed CSS functions with bounded integer percentages reach the mounted video.
// No stored style, user-provided filter expression, extra decoder or canvas.
const controls = [
  { field: "brightness", name: "Brightness", min: 65, max: 135 },
  { field: "contrast", name: "Contrast", min: 70, max: 130 },
  { field: "saturation", name: "Saturation", min: 0, max: 150 },
] as const;
type Levels = Record<typeof controls[number]["field"], number>;
const presets = [
  { id: "original", name: "Original", levels: { brightness: 100, contrast: 100, saturation: 100 } },
  { id: "cinema", name: "Cinema", levels: { brightness: 97, contrast: 108, saturation: 94 } },
  { id: "vivid", name: "Vivid", levels: { brightness: 104, contrast: 110, saturation: 122 } },
  { id: "night", name: "Night", levels: { brightness: 78, contrast: 94, saturation: 88 } },
];
const filter = (levels: Levels) =>
  `brightness(${levels.brightness}%) contrast(${levels.contrast}%) saturate(${levels.saturation}%)`;

/** The settings menu can redraw while a keyboard, touch or remote adjustment is in
 * progress. Update values in place on input and restore the original video on exit. */
export function pictureTuning(video: HTMLVideoElement, menu: HTMLElement, available: () => boolean, restoreFocus: () => void) {
  if (!video.style || !globalThis.CSS?.supports?.("filter", filter(presets[1].levels))) return;
  const original = video.style.filter;
  if (original && original !== "none") return;
  const webkit = video as HTMLVideoElement & {
    webkitKeys?: unknown; webkitCurrentPlaybackTargetIsWireless?: boolean; webkitDisplayingFullscreen?: boolean;
  };
  let applied = original, levels: Levels = presets[0].levels;
  let retired = false, source = "";
  const chosen = () => presets.find(p => controls.every(c => levels[c.field] === p.levels[c.field]))?.id;
  function current() {
    try {
      return !retired && video.style.filter === applied && !document.hidden && !video.ended && !video.error &&
        !video.mediaKeys && !webkit.webkitKeys && !webkit.webkitDisplayingFullscreen &&
        !webkit.webkitCurrentPlaybackTargetIsWireless && document.pictureInPictureElement !== video &&
        !video.srcObject && video.src && video.src === video.currentSrc && (!source || video.src === source) &&
        video.readyState >= 2 && video.videoWidth > 0 && video.videoHeight > 0 && available();
    } catch { return false; }
  }
  function reset() {
    if (video.style.filter === applied && applied !== original) video.style.filter = original;
    levels = presets[0].levels;
    applied = original;
    source = "";
    const section = menu.querySelector("[data-picture-tools]");
    const focused = section?.contains(document.activeElement);
    section?.remove();
    if (focused && !menu.hidden) restoreFocus();
  }
  function retire() {
    retired = true;
    reset();
  }
  function check() {
    if (source && (applied !== original || !menu.hidden) && !current()) reset();
  }
  function markup() {
    if (!current()) { check(); return ""; }
    source = video.src;
    const preset = chosen();
    const buttons = presets.map(p => `<button type="button" class="pl-menu-item${p.id === preset ? " is-active" : ""}"
      data-action="player-picture" data-value="${p.id}" role="menuitemradio" aria-checked="${p.id === preset}">${p.name}</button>`).join("");
    const sliders = controls.map(({ field, name, min, max }) => `<label class="pl-picture-level">
      <span>${name}</span><span data-picture-value="${field}" aria-hidden="true">${levels[field]}%</span>
      <input type="range" min="${min}" max="${max}" step="1" value="${levels[field]}" aria-label="${name}"
        aria-valuetext="${levels[field]}%" data-picture="${field}" data-action="player-picture-level" data-value="${field}">
      </label>`).join("");
    return `<div data-picture-tools role="group" aria-label="Picture">
      <div class="pl-menu-h">Picture</div>
      <div class="pl-menu-status">For this video only. Choose Original to reset.</div>
      ${buttons}${sliders}</div>`;
  }
  function apply(next: Levels) {
    if (menu.hidden || !source || !current()) return reset();
    levels = next;
    const preset = chosen();
    video.style.filter = preset === "original" ? original : filter(next);
    applied = video.style.filter;
    for (const button of menu.querySelectorAll<HTMLElement>('[data-action="player-picture"]')) {
      const checked = button.dataset.value === preset;
      button.classList.toggle("is-active", checked);
      button.setAttribute("aria-checked", String(checked));
    }
    for (const { field } of controls) {
      const slider = menu.querySelector<HTMLInputElement>(`input[data-picture="${field}"]`);
      const label = menu.querySelector(`[data-picture-value="${field}"]`);
      if (!slider || !label) continue;
      slider.value = String(next[field]);
      label.textContent = next[field] + "%";
      slider.setAttribute("aria-valuetext", label.textContent);
    }
  }
  function adjust(target: EventTarget | null, delta?: number) {
    if (!(target instanceof HTMLElement) || !menu.contains(target) || menu.hidden) return false;
    const control = controls.find(c => c.field === target.dataset.picture);
    if (!control) return false;
    const { min, max, field } = control;
    const value = delta === undefined ? Number((target as HTMLInputElement).value) :
      Math.min(max, Math.max(min, levels[field] + delta));
    if (Number.isInteger(value) && value >= min && value <= max) apply({ ...levels, [field]: value });
    return true;
  }
  function input(event: Event) { adjust(event.target); }
  menu.addEventListener("input", input);
  window.addEventListener("pagehide", retire);
  document.addEventListener("visibilitychange", check);
  return {
    markup, adjust, check, reset, retire,
    choose(id: string) {
      const next = presets.find(p => p.id === id);
      if (next) apply(next.levels);
    },
    dispose() {
      menu.removeEventListener("input", input);
      window.removeEventListener("pagehide", retire);
      document.removeEventListener("visibilitychange", check);
      retire();
    },
  };
}
