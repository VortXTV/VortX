// Card context menu: right-click (desktop) or long-press (touch) any poster card to act on it without
// opening the detail page first. Open, change Library or copy a link from the same menu on every
// surface that renders posterCard (Home rails, Discover, Search, Library), deriving the item straight from
// the card's existing DOM (href -> type/id, title -> name, .poster-art -> poster) so no card markup changes.

import { capturePosterViewer, posterCurrent } from "./posterOwner";
import { icon } from "./icons";
import { toggleLibrary, inLibrary } from "./store";
import type { MetaItem } from "./types";
import { onProfilesChange } from "./profiles";
import { onSessionAuthority } from "./vault";
import { viewerStorageChanged } from "./viewerLocal";

const LONG_PRESS_MS = 450;

interface CardRef {
  href: string;
  type: string;
  id: string;
  item: MetaItem;
  current: () => boolean;
}

/** Pull the item identity out of a `.poster` anchor's existing DOM (no data attributes needed). */
function readCard(poster: HTMLElement): CardRef | null {
  const href = poster.getAttribute("href") ?? "";
  const m = href.match(/^#\/detail\/([^/]+)\/(.+)$/);
  if (!m || !posterCurrent(poster)) return null;
  let type, id;
  try {
    type = decodeURIComponent(m[1]);
    id = decodeURIComponent(m[2]);
  } catch { return null; }
  const owns = capturePosterViewer();
  const route = location.hash;
  // A menu lives on the body, outside the surface that owns the original card.
  // Recheck at action time too. A storage change can precede its notification.
  const current = () => {
    return owns() && location.hash === route &&
      poster.isConnected && posterCurrent(poster) && poster.getAttribute("href") === href;
  };
  const name = poster.getAttribute("title") ?? "";
  const poster_art = poster.querySelector<HTMLImageElement>(".poster-art");
  const poster_url = poster_art?.getAttribute("src") ?? undefined;
  return { href, type, id, current, item: { id, type, name, poster: poster_url } };
}

let openMenuEl: HTMLElement | null = null;

function closeMenu(): void {
  openMenuEl?.remove();
  openMenuEl = null;
}

function openMenu(card: CardRef, x: number, y: number): HTMLButtonElement {
  closeMenu();
  const menu = document.createElement("nav");
  function buildItem(label: string, ico: string, onClick: () => void): HTMLButtonElement {
    const button = document.createElement("button");
    button.type = "button";
    button.className = "ctx-item";
    button.innerHTML = `${icon(ico)}<span>${label}</span>`;
    button.addEventListener("click", ev => {
      ev.stopPropagation();
      if (openMenuEl !== menu) return;
      const current = menu.isConnected && button.parentNode === menu && card.current();
      closeMenu();
      if (current) onClick();
    });
    return button;
  }

  menu.className = "ctx-menu";
  menu.setAttribute("role", "menu");

  const open = buildItem("Open", "play", () => {
    location.hash = card.href.replace(/^#/, "");
  });
  menu.append(
    open,
    buildItem(inLibrary(card.id) ? "Remove from Library" : "Add to Library", "bookmark", () => {
      toggleLibrary(card.item);
    }),
    buildItem("Copy link", "share", () => {
      const url = location.origin + location.pathname + card.href;
      void navigator.clipboard?.writeText(url).catch(() => {});
    }),
  );

  // Append off-screen first to measure, then clamp into the viewport so it never spills off an edge.
  menu.style.visibility = "hidden";
  document.body.appendChild(menu);
  const rect = menu.getBoundingClientRect();
  const left = Math.min(x, window.innerWidth - rect.width - 8);
  const top = Math.min(y, window.innerHeight - rect.height - 8);
  menu.style.left = `${Math.max(8, left)}px`;
  menu.style.top = `${Math.max(8, top)}px`;
  menu.style.visibility = "visible";
  openMenuEl = menu;
  return open;
}

/** Attach the global context-menu behavior once, at app start. */
export function initCardMenu(onHold?: (card: HTMLElement, open: HTMLButtonElement) => void): void {
  document.addEventListener("contextmenu", (ev) => {
    const poster = (ev.target as HTMLElement | null)?.closest<HTMLElement>(".poster");
    if (!poster) return;
    const card = readCard(poster);
    if (!card?.current()) return;
    ev.preventDefault();
    openMenu(card, ev.clientX, ev.clientY);
  });

  // Touch long-press. A move or early release cancels; otherwise open at the touch point.
  let pressTimer: number | undefined;
  let pressPoster: HTMLElement | null = null;
  const cancelPress = (): void => {
    if (pressTimer !== undefined) window.clearTimeout(pressTimer);
    pressTimer = undefined;
    pressPoster = null;
  };
  document.addEventListener(
    "touchstart",
    (ev) => {
      cancelPress();
      if (ev.touches.length !== 1) return;
      const poster = (ev.target as HTMLElement | null)?.closest<HTMLElement>(".poster");
      if (!poster) return;
      const card = readCard(poster);
      if (!card) return;
      pressPoster = poster;
      const t = ev.touches[0];
      pressTimer = window.setTimeout(() => {
        if (pressPoster !== poster) return;
        if (card.current()) {
          const open = openMenu(card, t.clientX, t.clientY);
          if (ev.isTrusted) onHold?.(poster, open);
        }
        cancelPress();
      }, LONG_PRESS_MS);
    },
    { passive: true },
  );
  for (const event of ["touchmove", "touchend", "touchcancel", "pointercancel", "scroll", "visibilitychange"]) {
    document.addEventListener(event, cancelPress, { passive: true, capture: true });
  }
  const retire = () => { cancelPress(); closeMenu(); };
  onSessionAuthority(retire);
  onProfilesChange(retire);
  window.addEventListener("storage", event => {
    if (viewerStorageChanged(event) || event.key?.startsWith("vortx.web.addons.")) retire();
  });
  for (const event of ["blur", "pagehide", "hashchange", "popstate", "vortx:profile-changed", "vortx:addons-changed"]) {
    window.addEventListener(event, retire);
  }

  // Dismiss on any outside interaction.
  document.addEventListener("click", (ev) => {
    if (openMenuEl && !(ev.target as HTMLElement).closest(".ctx-menu")) closeMenu();
  });
  document.addEventListener("keydown", (ev) => {
    if (ev.key === "Escape") closeMenu();
  });
  window.addEventListener("scroll", closeMenu, { passive: true });
}
