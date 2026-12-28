import type { CinemaCard } from "../lib/cinemaIntro";
import { observeAdvisoryViewer } from "../lib/contentAdvisories";
import { icon } from "../lib/icons";

/** A single Watch gesture owns this layer. Keep it outside Detail so late metadata paints
 *  cannot replace the focused button or restart a timer. No media element until Preview. */
export function showCinemaIntro(cards: CinemaCard[], trailer: string | undefined, current: () => boolean,
  finished: (result: "play" | "back" | "retire") => void) {
  const root = document.createElement("section");
  root.id = "cinema-intro";
  root.setAttribute("role", "dialog");
  root.setAttribute("aria-modal", "true");
  root.setAttribute("aria-labelledby", "cinema-label");
  root.setAttribute("aria-describedby", "cinema-card");
  root.innerHTML = `
    <div class="cinema-stage">
      <p id="cinema-label">Cinema intro</p>
      <div id="cinema-card" role="status" aria-atomic="true"></div>
    </div>
    <div class="cinema-actions">
      <button type="button" class="btn-primary" data-cinema="skip">${icon("play")}Skip to film</button>
      ${trailer ? '<button type="button" class="chip" data-cinema="trailer" aria-label="Preview trailer, 15 seconds without sound">Preview trailer</button>' : ""}
      <button type="button" class="chip" data-cinema="cancel" aria-keyshortcuts="Escape">Back</button>
    </div>`;
  const skip = root.querySelector<HTMLButtonElement>('[data-cinema="skip"]')!;
  const offer = root.querySelector<HTMLButtonElement>('[data-cinema="trailer"]');
  const back = root.querySelector<HTMLButtonElement>('[data-cinema="cancel"]')!;
  const status = root.querySelector<HTMLElement>("#cinema-card")!;
  const app = document.getElementById("app");
  const lock = app && !app.hasAttribute("inert") ? app : null;
  let timer: number | undefined;
  let clip: HTMLVideoElement | undefined;
  let closed = false;
  let deadline = 0;

  function live() {
    try {
      return !closed && root.isConnected && !document.hidden && Date.now() <= deadline && current();
    } catch { return false; }
  }
  function finish(result: "play" | "back" | "retire") {
    if (closed) return;
    closed = true;
    window.clearTimeout(timer);
    stopViewer();
    playerChanges?.disconnect();
    for (const name of exits) window.removeEventListener(name, retire);
    window.removeEventListener("storage", check);
    document.removeEventListener("visibilitychange", check);
    document.removeEventListener("keydown", keys, true);
    document.removeEventListener("focusin", focus, true);
    if (clip) {
      try { clip.pause(); } catch { /* Continue detaching on an interrupted TV player. */ }
      clip.removeAttribute("src");
      try { clip.load(); } catch { /* No media failure may trap the viewer in the modal. */ }
    }
    root.remove();
    lock?.removeAttribute("inert");
    finished(result);
  }
  const retire = () => finish("retire");
  const check = () => { if (!live()) retire(); };
  const play = () => finish(live() ? "play" : "retire");
  function arm(ms: number, next: () => void) {
    window.clearTimeout(timer);
    // A suspended tab or sleeping device cannot restart a long-forgotten request.
    deadline = Date.now() + ms + 2000;
    const id = timer = window.setTimeout(() => {
      if (closed || timer !== id) return;
      if (!live()) return retire();
      next();
    }, ms);
  }
  function focus() {
    if (!root.contains(document.activeElement)) skip.focus();
  }
  function keys(event: KeyboardEvent) {
    if (event.isComposing || event.ctrlKey || event.metaKey || event.altKey) return;
    if (["Escape", "Backspace", "BrowserBack", "GoBack", "XF86Back"].includes(event.key)) {
      event.preventDefault();
      event.stopPropagation();
      if (!event.repeat) back.click();
    } else if (event.key === "Tab") {
      event.preventDefault();
      const buttons = [...root.querySelectorAll<HTMLButtonElement>("button")];
      const index = buttons.indexOf(document.activeElement as HTMLButtonElement);
      buttons[(index + buttons.length + (event.shiftKey ? -1 : 1)) % buttons.length].focus();
    } else if (event.repeat && (event.key === "Enter" || event.key === " ")) {
      event.preventDefault();
    }
  }

  function card(index: number) {
    const item = cards[index];
    status.innerHTML = '<h2></h2><div></div><p class="cinema-timing"></p>';
    status.querySelector("h2")!.textContent = item.title;
    const body = status.querySelector("div")!;
    for (const line of item.lines) body.appendChild(document.createElement("p")).textContent = line;
    status.querySelector(".cinema-timing")!.textContent = "Film starts in " + (cards.length - index) * 5 + " seconds";
    arm(5000, () => index + 1 === cards.length ? play() : card(index + 1));
  }
  if (offer && trailer) offer.addEventListener("click", () => {
    if (clip || closed) return;
    if (!live()) return retire();
    offer.remove();
    skip.focus();
    status.textContent = "Trailer preview · Up to 15 seconds without sound";
    const video = clip = document.createElement("video");
    video.muted = true;
    video.playsInline = true;
    video.disablePictureInPicture = true;
    video.disableRemotePlayback = true;
    video.setAttribute("aria-label", "Trailer preview");
    video.addEventListener("ended", play);
    video.addEventListener("error", play);
    video.addEventListener("timeupdate", check);
    status.appendChild(video);
    arm(15000, play);
    try {
      video.src = trailer;
      void video.play().catch(play);
    } catch { play(); }
  });
  skip.addEventListener("click", play);
  back.addEventListener("click", () => finish(live() ? "back" : "retire"));
  const exits = ["blur", "pagehide", "popstate", "hashchange", "vortx:profile-changed", "vortx:addons-changed"];
  const stopViewer = observeAdvisoryViewer(check);
  const player = document.getElementById("player");
  const playerChanges = player && typeof MutationObserver !== "undefined" ? new MutationObserver(check) : undefined;
  if (player) playerChanges?.observe(player, { attributes: true, attributeFilter: ["class", "aria-hidden"] });
  for (const name of exits) window.addEventListener(name, retire);
  window.addEventListener("storage", check);
  document.addEventListener("visibilitychange", check);
  document.addEventListener("keydown", keys, true);
  document.addEventListener("focusin", focus, true);
  document.body.appendChild(root);
  lock?.setAttribute("inert", "");
  card(0);
  skip.focus();
  return retire;
}
