/** Keep concealed art and text out of the DOM, including image requests and accessible names.
 *  A reveal belongs to one button on this draw. It never survives a season or viewer change. */
export function bindEpisodeCovers(host: HTMLElement, covers: Map<string, () => string>, current: () => boolean) {
  let shown: HTMLButtonElement | undefined;
  let conceal: (() => void) | undefined;
  if (!covers.size) return;
  const list = host.querySelector(".episodes");
  if (!list) return;
  for (const card of list.querySelectorAll<HTMLButtonElement>(".episode")) {
    const render = covers.get(card.dataset.videoId ?? "");
    if (!render) continue;
    const cover = card.innerHTML;
    let touch = false;
    const hide = () => {
      if (shown !== card) return;
      card.innerHTML = cover;
      shown = conceal = undefined;
    };
    const reveal = () => {
      if (shown === card || !host.contains(card) || !current()) return;
      conceal?.();
      card.innerHTML = render();
      shown = card;
      conceal = hide;
    };
    // A restored TV seat or the browser's first focus has no previous control here.
    card.addEventListener("focus", event => {
      if (!touch && event.relatedTarget instanceof HTMLElement && host.contains(event.relatedTarget)) reveal();
    });
    card.addEventListener("blur", hide);
    card.addEventListener("pointermove", event => { if (event.pointerType === "mouse") reveal(); });
    card.addEventListener("pointerleave", event => { if (event.pointerType === "mouse") hide(); });
    card.addEventListener("pointerdown", event => { touch = event.pointerType !== "mouse" && shown !== card; });
    card.addEventListener("pointercancel", () => { touch = false; });
    card.addEventListener("touchstart", () => { touch = shown !== card; }, { passive: true });
    card.addEventListener("touchcancel", () => { touch = false; });
    card.addEventListener("mousedown", event => {
      if (document.activeElement === card) event.preventDefault();
    });
    // Consume before the normal detail action bubbles. Some touch browsers focus
    // before click, others never focus a button on tap.
    card.addEventListener("click", event => {
      if (!touch && shown === card) return;
      touch = false;
      event.preventDefault();
      event.stopPropagation();
      card.focus({ preventScroll: true });
      reveal();
    });
  }
}
