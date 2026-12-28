import { escapeHtml } from "../lib/dom";
import { hiddenRecommendations, displayPick, pickFailure, type PickList } from "../lib/hiddenRecommendations";
import { blockHeldActivation } from "./sourceBadgeControls";

export function hiddenPicksPanel(): string {
  return `<div data-hidden-picks>
    <div class="settings-actions">
      <button class="chip" type="button" data-manage-picks aria-expanded="false" aria-controls="hidden-picks-list">View hidden titles</button>
    </div>
    <p class="settings-footer" role="status"></p>
    <ol id="hidden-picks-list" hidden></ol>
  </div>`;
}

/** Keep the private title list out of Settings search and the DOM until explicitly opened. */
export function wireHiddenPicks(host: HTMLElement, id: string, binding?: string) {
  const root = host.querySelector<HTMLElement>("[data-hidden-picks]");
  if (!root) return;
  const manage = root.querySelector<HTMLButtonElement>("[data-manage-picks]")!;
  const list = root.querySelector<HTMLElement>("ol")!;
  const status = root.querySelector<HTMLElement>('[role="status"]')!;
  const viewer = hiddenRecommendations();
  let painted: PickList | null = null;
  let disposed = false;

  function draw(open: boolean) {
    const before = list.contains(document.activeElement) ? document.activeElement : null;
    const focus = before?.getAttribute("data-restore-pick");
    const index = before ? Array.from(list.querySelectorAll("button")).findIndex(b => b === before) : -1;
    painted = !disposed && root?.isConnected && viewer?.id === id && viewer.binding === binding ? viewer.read() : null;
    manage.disabled = !painted;
    const visible = open && !!painted;
    manage.setAttribute("aria-expanded", String(visible));
    manage.textContent = visible ? "Close hidden titles" : "View hidden titles";
    list.hidden = !visible;
    list.textContent = "";
    status.textContent = !painted ? "Reopen Settings for this profile." :
      visible && !painted.entries.length ? "No hidden titles." : "";
    if (!painted || !visible) return;
    list.innerHTML = painted.entries.map(row => {
      const label = escapeHtml(displayPick(row.label)), type = row.type === "movie" ? "Movie" : "Series";
      return `<li><span><bdi>${label}</bdi> · ${type}</span>
        <button class="chip" type="button" data-restore-pick="${row.key}" aria-label="Restore ${label} · ${type}">Restore</button></li>`;
    }).join("");
    if (index >= 0) {
      const next = Array.from(list.querySelectorAll("button"));
      (next.find(b => b.dataset.restorePick === focus) ?? next[Math.min(index, next.length - 1)] ?? manage).focus();
    }
  }
  const refresh = () => draw(!list.hidden);
  const close = () => draw(false);
  const stop = viewer?.observe(refresh);
  window.addEventListener("pagehide", close);
  root.addEventListener("keydown", blockHeldActivation);
  manage.addEventListener("click", () => draw(!!list.hidden));
  list.addEventListener("click", event => {
    const button = (event.target as HTMLElement).closest<HTMLButtonElement>("[data-restore-pick]");
    if (disposed || !painted || !button?.isConnected || !list.contains(button) || list.hidden) return;
    button.focus({ preventScroll: true });
    const saved = painted.restore(button.dataset.restorePick!);
    if (!saved) refresh();
    if (painted) status.textContent = !saved ? pickFailure :
      painted.entries.length ? "Title restored." : "Title restored. No hidden titles.";
  });
  close();
  return () => {
    disposed = true;
    stop?.();
    window.removeEventListener("pagehide", close);
    close();
  };
}
