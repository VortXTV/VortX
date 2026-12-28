import type { ControllerInputEvent } from "./gamepad";
import type { PlayerBrowse } from "./playerBrowse";
import { onSessionAuthority } from "./vault";

/** A single offer after a confirmed end. Use text only so merely finishing a title never contacts an artwork host. */
export function showPostPlay(host: HTMLElement, model: PlayerBrowse, current: () => boolean, closed: (restore: boolean) => void) {
  const read = () => {
    try { return !document.hidden && host.isConnected && current() && model.current() ? model.postPlay?.() : undefined; }
    catch { return; } // Storage or the permissions attached to this play became unavailable.
  };
  const picks = read();
  if (!picks?.length) return;
  const root = document.createElement("div");
  root.className = "post-play";
  root.setAttribute("role", "dialog");
  root.setAttribute("aria-modal", "true");
  root.setAttribute("aria-labelledby", "post-play-title");
  root.innerHTML = '<section class="post-play-panel"><header><h2 id="post-play-title">What to watch next</h2>' +
    '<button type="button" class="post-play-dismiss" aria-keyshortcuts="Escape">Dismiss</button></header>' +
    '<div class="post-play-list"></div></section>';
  const dismissButton = root.querySelector<HTMLButtonElement>(".post-play-dismiss")!;
  const list = root.querySelector<HTMLElement>(".post-play-list")!;
  const buttons = [dismissButton];
  for (const [index, { item, collection }] of picks.entries()) {
    const { id, type, name } = item;
    const label = collection ? "Next in collection" : "More like this";
    const year = /^(?:18|19|20)\d{2}\b/.exec(item.releaseInfo ?? "")?.[0];
    const title = year ? name + " (" + year + ")" : name;
    const button = document.createElement("button");
    button.className = "post-play-choice";
    button.type = "button";
    button.setAttribute("aria-label", label + " · Open details for " + title);
    button.appendChild(document.createElement("span")).textContent = label;
    button.appendChild(document.createElement("strong")).textContent = title;
    button.addEventListener("click", () => {
      if (!host.contains(root)) return;
      // A hidden title or an intervening history change must never redirect a stale click to a new row.
      const pick = read()?.[index];
      if (!panel.dismiss(false)) return;
      if (pick && pick.item.id === id && pick.item.type === type && pick.item.name === name &&
          pick.collection === collection && model.current()) model.open(pick.item);
    });
    buttons.push(list.appendChild(button));
  }
  const panel = endPanel(host, root, buttons, closed);
  return panel;
}

/** Retire a finished player's controls together, preserving a press already in progress. */
export function endPanel(host: HTMLElement, root: HTMLElement, buttons: HTMLElement[], closed: (restore: boolean) => void) {
  const dismissButton = buttons[0];
  const background = Array.from(host.children).filter(node => node !== root && !node.hasAttribute("inert"));
  let active = true;
  const dismiss = (restore = true) => {
    if (!active) return false;
    active = false;
    off();
    window.removeEventListener("storage", changed);
    window.removeEventListener("vortx:recommendations-changed", changed);
    window.removeEventListener("vortx:profile-changed", changed);
    window.removeEventListener("vortx:addons-changed", changed);
    document.removeEventListener("visibilitychange", changed);
    root.remove();
    for (const node of background) node.removeAttribute("inert");
    closed(restore);
    return true;
  };
  const changed = () => { dismiss(false); };
  const off = onSessionAuthority(changed);
  window.addEventListener("storage", changed);
  window.addEventListener("vortx:recommendations-changed", changed);
  window.addEventListener("vortx:profile-changed", changed);
  window.addEventListener("vortx:addons-changed", changed);
  document.addEventListener("visibilitychange", changed);
  dismissButton.addEventListener("click", () => dismiss());
  root.addEventListener("click", event => {
    event.stopPropagation();
    if (event.target === root) dismiss();
  });
  for (const node of background) node.setAttribute("inert", "");
  if (!host.contains(root)) host.appendChild(root);
  if (!root.contains(document.activeElement)) dismissButton.focus({ preventScroll: true });

  const move = (delta: number, repeat: boolean, wrap = false) => {
    if (!active) return;
    const i = buttons.findIndex(button => button === document.activeElement);
    if (i < 0) dismissButton.focus();
    else if (delta) buttons[wrap ? (i + delta + buttons.length) % buttons.length : i + delta]?.focus();
    else if (!repeat) buttons[i].click();
  };
  const key = (event: KeyboardEvent) => {
    if (event.altKey || event.ctrlKey || event.metaKey) return false;
    const { key, repeat } = event;
    if (["Escape", "GoBack", "Backspace", "BrowserBack", "XF86Back"].includes(key)) {
      if (!repeat) dismiss();
    } else if (key === "Tab") move(event.shiftKey ? -1 : 1, false, true);
    else if (key === "ArrowRight" || key === "ArrowDown") move(1, repeat);
    else if (key === "ArrowLeft" || key === "ArrowUp") move(-1, repeat);
    else if (["Enter", "Select", " "].includes(key)) move(0, repeat);
    // Keep transport shortcuts from acting on the ended video under the panel.
    return true;
  };
  const gamepad = ({ action, repeat }: Pick<ControllerInputEvent, "action" | "repeat">) => {
    if (action === "moveRight" || action === "moveDown") move(1, repeat);
    else if (action === "moveLeft" || action === "moveUp") move(-1, repeat);
    else if (action === "select") move(0, repeat);
    else if (action === "back" && !repeat) dismiss();
    return true;
  };
  return { root, dismiss, key, gamepad };
}
