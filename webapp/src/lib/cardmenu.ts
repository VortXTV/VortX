import { displayText } from "./displayText";
// The same title menu serves poster rails, Continue Watching, saved lists and the featured Play link.
import { capturePosterViewer, posterCurrent } from "./posterOwner";
import { icon } from "./icons";
import { toggleLibrary, inLibrary, sourcePreferenceProfile } from "./store";
import type { MetaItem } from "./types";
import { onProfilesChange } from "./profiles";
import { onSessionAuthority, sessionOwner } from "./vault";
import { viewerStorageChanged } from "./viewerLocal";
import { liveLocks, LIVE_LOCKS_KEY } from "./liveLocks";
import { resolveBackendTrailer, trailerTitle, userTrailerLang } from "./trailer";
import { getSettings } from "./settings";
import { validTrailerID } from "./trailerPlayback";
import { nativePlaybackOwned } from "./desktop";

const LONG_PRESS_MS = 450;
const CARD = "a.poster, .featured-actions a[data-trailer-title]";

interface CardRef {
  href: string;
  poster: HTMLElement;
  item: MetaItem;
  current: (playing?: boolean) => boolean;
}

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
  const current = (playing = false) => {
    const detail = document.getElementById("detail-host");
    return owns() && liveLocks().allowsTitle({ type, id }) && location.hash === route && !document.hidden &&
      !poster.closest('[hidden], [inert], [aria-hidden="true"]') &&
      (!detail?.classList.contains("active") || detail.contains(poster)) &&
      (playing || document.getElementById("player")?.getAttribute("aria-hidden") !== "false") &&
      !document.getElementById("discover-preview") && !document.getElementById("source-badge-chooser") &&
      poster.isConnected && posterCurrent(poster) && poster.getAttribute("href") === href;
  };
  let name = poster.getAttribute("title") ?? "";
  const original = poster.getAttribute("data-poster-name");
  if (original !== null) {
    try {
      const value: unknown = JSON.parse(original);
      if (typeof value !== "string" || displayText(value) !== name) return null;
      name = value;
    } catch { return null; }
  }
  const image = poster.querySelector<HTMLImageElement>(".poster-art");
  const art = image?.getAttribute("data-poster-original") ?? image?.getAttribute("src") ??
    image?.getAttribute("data-poster-src") ?? undefined;
  return { href, poster, current, item: { id, type, name, poster: art } };
}

let opened: { menu: HTMLElement; card: CardRef } | undefined;
let cancelTrailer: (() => void) | undefined;

function closeMenu(restore = false): void {
  const previous = opened;
  opened = undefined;
  previous?.menu.remove();
  if (restore && previous?.card.current()) previous.card.poster.focus({ preventScroll: true });
}

// A saved poster can be shown to a local Kids profile. That alone never grants a remote lookup.
function canPlayTrailer(card: CardRef, playing = false): boolean {
  const detail = document.getElementById("detail-host");
  return card.poster.hasAttribute("data-trailer-title") && trailerTitle(card.item) &&
    !document.pictureInPictureElement && !nativePlaybackOwned() &&
    !(detail?.classList.contains("active") && detail.querySelector('[data-action="private-playback"][aria-pressed="true"], .trailer-overlay')) &&
    !!sourcePreferenceProfile(sessionOwner().session?.account.id) && card.current(playing);
}

/** Dwell and the long-press action share the exact same title and viewer restrictions. */
export function captureTrailerCard(poster: HTMLElement) {
  const card = readCard(poster);
  if (card && canPlayTrailer(card)) return { item: card.item, current: () => canPlayTrailer(card) };
}

async function playTrailer(card: CardRef): Promise<void> {
  if (!canPlayTrailer(card)) return;
  const request = new AbortController();
  const status = document.createElement("div");
  status.id = "card-trailer-status";
  status.setAttribute("role", "status");
  document.body.appendChild(status);
  status.textContent = "Loading trailer…";
  const lang = userTrailerLang(getSettings().audioLang);
  const id = card.poster.getAttribute("data-trailer-title");
  const current = () => !request.signal.aborted && status.isConnected && canPlayTrailer(card) &&
    lang === userTrailerLang(getSettings().audioLang);
  const cancel = () => {
    request.abort();
    window.clearTimeout(timer);
    status.remove();
    if (cancelTrailer === cancel) cancelTrailer = undefined;
  };
  const unavailable = () => {
    if (!current()) return cancel();
    request.abort();
    window.clearTimeout(timer);
    status.textContent = "Trailer unavailable.";
    timer = window.setTimeout(cancel, 3500);
  };
  let timer = window.setTimeout(unavailable, 12000);
  cancelTrailer = cancel;
  status.addEventListener("click", cancel);
  const { item } = card;
  try {
    const player = await import("./player");
    if (!current() || player.isPlayerOpen()) return cancel();
    const token = player.currentPlayToken();
    const url = await resolveBackendTrailer(item.id, item.type, lang, request.signal);
    if (request.signal.aborted) return;
    if (!current() || player.isPlayerOpen() || player.currentPlayToken() !== token) return cancel();
    if (!url) return unavailable();
    cancel();
    // Detail uses this same full-trailer path. No progress item, movie sources or episode actions.
    const trailerChoice = validTrailerID(id) ? { id, current: () => canPlayTrailer(card, true) &&
      card.poster.getAttribute("data-trailer-title") === id && lang === userTrailerLang(getSettings().audioLang) } : undefined;
    await player.play(url, item.name + " · Trailer", trailerChoice ? { trailer: true, trailerChoice } : { trailer: true });
  } catch { unavailable(); }
}

function openMenu(card: CardRef, x: number, y: number): void {
  cancelTrailer?.();
  closeMenu();
  const menu = document.createElement("nav");
  function buildItem(label: string, ico: string, onClick: () => void): HTMLButtonElement {
    const button = document.createElement("button");
    button.type = "button";
    button.className = "ctx-item";
    button.setAttribute("role", "menuitem");
    button.innerHTML = `${icon(ico)}<span>${label}</span>`;
    button.addEventListener("click", ev => {
      ev.stopPropagation();
      if (opened?.menu !== menu) return;
      const current = menu.isConnected && button.parentNode === menu && card.current();
      closeMenu(current);
      if (current && card.current()) onClick();
    });
    return button;
  }

  menu.id = "card-menu";
  menu.className = "ctx-menu";
  menu.setAttribute("role", "menu");
  menu.setAttribute("aria-label", displayText(card.item.name) || "Title actions");
  menu.addEventListener("click", () => { if (opened?.menu === menu) closeMenu(true); });
  const open = buildItem("Open", "play", () => {
    location.hash = card.href.replace(/^#/, "");
  });
  menu.append(
    open,
    buildItem(inLibrary(card.item.id) ? "Remove from Library" : "Add to Library", "bookmark", () => {
      toggleLibrary(card.item);
    }),
    buildItem("Copy link", "share", () => {
      const url = location.origin + location.pathname + card.href;
      void navigator.clipboard?.writeText(url).catch(() => {});
    }),
  );
  if (canPlayTrailer(card)) menu.appendChild(buildItem("Play Trailer", "trailer", () => void playTrailer(card)));

  // Measure first, then clamp into the viewport.
  menu.style.visibility = "hidden";
  document.body.appendChild(menu);
  const rect = menu.getBoundingClientRect();
  const left = Math.min(x, window.innerWidth - rect.width - 8);
  const top = Math.min(y, window.innerHeight - rect.height - 8);
  menu.style.left = `${Math.max(8, left)}px`;
  menu.style.top = `${Math.max(8, top)}px`;
  menu.style.visibility = "visible";
  opened = { menu, card };
  open.focus({ preventScroll: true });
}

/** Attach the global context-menu behavior once, before TV navigation. */
export function initCardMenu(): void {
  let pressTimer: number | undefined;
  let remote: CardRef | null = null;
  let mouse: PointerEvent | undefined;
  let released: HTMLElement | null = null;
  const cancelPress = () => {
    window.clearTimeout(pressTimer);
    pressTimer = undefined;
    remote = null;
    mouse = undefined;
  };
  const targetCard = (node: EventTarget | null) => {
    const poster = (node as HTMLElement | null)?.closest?.<HTMLElement>(CARD);
    return poster ? readCard(poster) : null;
  };
  document.addEventListener("contextmenu", ev => {
    const card = targetCard(ev.target);
    if (!card?.current()) return;
    ev.preventDefault();
    if (pressTimer !== undefined || ev.pointerType === "touch") released = card.poster;
    cancelPress();
    openMenu(card, ev.clientX, ev.clientY);
  });
  const holdAt = (card: CardRef, point: { clientX: number; clientY: number }) => {
    pressTimer = window.setTimeout(() => {
      if (card.current()) {
        released = card.poster;
        openMenu(card, point.clientX, point.clientY);
      }
      cancelPress();
    }, LONG_PRESS_MS);
  };
  document.addEventListener("touchstart", ev => {
    cancelPress();
    cancelTrailer?.();
    released = null;
    if (ev.touches.length !== 1) return;
    const card = targetCard(ev.target);
    if (card) holdAt(card, ev.touches[0]);
  }, { passive: true });
  document.addEventListener("pointerdown", ev => {
    cancelPress();
    cancelTrailer?.();
    released = null;
    if (ev.pointerType !== "mouse" || ev.button !== 0 || ev.ctrlKey || ev.altKey || ev.metaKey || ev.shiftKey) return;
    const card = targetCard(ev.target);
    if (card) { mouse = ev; holdAt(card, ev); }
  }, true);
  document.addEventListener("pointermove", ev => {
    if (mouse && (ev.pointerId !== mouse.pointerId || Math.hypot(ev.clientX - mouse.clientX, ev.clientY - mouse.clientY) > 8)) cancelPress();
  }, { passive: true });
  document.addEventListener("pointerup", () => { if (mouse) cancelPress(); }, true);
  document.addEventListener("focusout", () => { if (remote) cancelPress(); }, true);
  document.addEventListener("focusin", () => cancelTrailer?.(), true);
  document.addEventListener("touchend", ev => {
    if (released && released.contains(ev.target as Node)) ev.preventDefault();
  }, { passive: false, capture: true });
  for (const event of ["touchmove", "touchend", "touchcancel", "pointercancel", "dragstart"]) {
    document.addEventListener(event, cancelPress, { passive: true, capture: true });
  }
  document.addEventListener("click", ev => {
    if (released && released.contains(ev.target as Node)) {
      ev.preventDefault();
      ev.stopImmediatePropagation();
      released = null;
      return;
    }
    released = null;
    if (opened && !opened.menu.contains(ev.target as Node)) closeMenu();
    cancelTrailer?.();
  }, true);

  document.addEventListener("keydown", ev => {
    released = null;
    const back = ev.keyCode === 461 || ev.keyCode === 10009 ||
      ["Escape", "GoBack", "BrowserBack", "XF86Back", "Backspace"].includes(ev.key);
    const consume = () => { ev.preventDefault(); ev.stopImmediatePropagation(); };
    if (back && (opened || cancelTrailer || remote)) {
      consume();
      if (!ev.repeat) { cancelPress(); cancelTrailer?.(); closeMenu(true); }
      return;
    }
    if (ev.key !== "Enter") cancelPress();
    if (opened) {
      const { menu, card } = opened;
      if (["Enter", " ", "Tab", "ArrowDown", "ArrowUp", "ArrowLeft", "ArrowRight", "Home", "End"].includes(ev.key)) {
        consume();
        if (!card.current()) return closeMenu();
        const rows = [...menu.querySelectorAll("button")];
        const index = rows.findIndex(row => row === document.activeElement);
        if (ev.key === "Enter" || ev.key === " ") {
          if (!ev.repeat) rows[index]?.click();
          return;
        }
        const step = ev.shiftKey || ev.key === "ArrowUp" || ev.key === "ArrowLeft" ? -1 : 1;
        const next = ev.key === "Home" ? 0 : ev.key === "End" ? rows.length - 1 : (index + step + rows.length) % rows.length;
        rows[next].focus();
      }
      return;
    }
    if (ev.repeat && remote) return consume();
    if (!ev.repeat) cancelTrailer?.();
    if (ev.isComposing || ev.altKey || ev.metaKey || ev.ctrlKey) return;
    const context = ev.key === "ContextMenu" || (ev.key === "F10" && ev.shiftKey);
    if (!context && (ev.key !== "Enter" || !document.documentElement.classList.contains("tv"))) return;
    const card = targetCard(document.activeElement);
    if (!card?.current()) return;
    consume();
    if (ev.repeat) return;
    const { left, top } = card.poster.getBoundingClientRect();
    if (context) return openMenu(card, left, top);
    remote = card;
    pressTimer = window.setTimeout(() => {
      if (remote === card && card.current() && document.activeElement === card.poster) openMenu(card, left, top);
      cancelPress();
    }, LONG_PRESS_MS);
  }, true);
  document.addEventListener("keyup", ev => {
    if (ev.key !== "Enter" || !remote) return;
    ev.preventDefault();
    const card = remote;
    cancelPress();
    if (card.current() && document.activeElement === card.poster) card.poster.click();
  }, true);

  const retire = () => { cancelPress(); closeMenu(); cancelTrailer?.(); };
  onSessionAuthority(retire);
  onProfilesChange(retire);
  document.addEventListener("visibilitychange", retire);
  window.addEventListener("storage", event => {
    if (event.key === LIVE_LOCKS_KEY || viewerStorageChanged(event) || event.key?.startsWith("vortx.web.addons.")) retire();
  });
  for (const event of ["blur", "pagehide", "hashchange", "popstate", "vortx:profile-changed", "vortx:addons-changed"]) {
    window.addEventListener(event, retire);
  }
  // TV focus starts a smooth scroll that can outlive both OK down and the hold timer.
  document.addEventListener("scroll", () => { if (!remote) cancelPress(); }, { passive: true, capture: true });
  window.addEventListener("scroll", () => {
    if (!document.documentElement.classList.contains("tv")) closeMenu();
  }, { passive: true });
}
