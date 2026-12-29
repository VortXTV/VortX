// 10-foot remote-input layer for the LG webOS + Samsung Tizen TV packages. This is ADDITIVE and inert
// on the browser build: initTvPlatform() no-ops unless isTvPlatform() is true (a webOS/Tizen user agent,
// the tizen/webOS globals, or an explicit `?tv=1` / localStorage override for desktop testing). So
// web.vortx.tv behaves exactly as before; only a real TV (or a forced test session) turns this on.
//
// What it adds on a TV:
//   - D-pad (arrow keys) spatial focus over the EXISTING focusable elements (the poster anchors, tabbar
//     tabs, detail buttons, settings controls). Nothing in the views changes: every card is already an
//     <a>/<button>, so a geometry-based "nearest focusable in the pressed direction" walk drives them.
//   - OK / Enter activates the focused element (synthesizes a click, which the app's delegated body click
//     handler + native anchors already handle).
//   - BACK (webOS keyCode 461, Tizen 10009) is context-aware: in the player it closes an open menu, then hides
//     a visible control bar, then closes the player; else leave Detail, else head to Home, else exit the app to
//     the launcher. Mirrors the app's own Escape handling in main.ts.
//   - A `tv` class on <html> so tv.css applies the overscan-safe, 10-foot presentation.
//
// The HTML5 <video> + hls.js playback path is untouched: while the player overlay is open this layer
// yields the arrow / OK keys to the player's own keyboard handler (Space/seek/volume in player.ts) and
// only keeps BACK, so playback on the TV works through the same socketless path as the browser.

import { el } from "./dom";
import { isPlayerOpen, dismissPlayerSurface, close as closePlayer } from "./player";
import { hidePlayerControls } from "./playerControls";
import { navigate, parseRoute } from "./router";

// TV remote key codes that are not the standard arrows/Enter. webOS and Tizen each send their own BACK.
const KEY_BACK_WEBOS = 461;
const KEY_BACK_TIZEN = 10009;

type Dir = "up" | "down" | "left" | "right";

interface TizenApp {
  getCurrentApplication(): { exit(): void };
}
interface TvGlobals {
  tizen?: { application?: TizenApp };
  webOS?: { platformBack?: () => void };
  webOSSystem?: unknown;
}

let active = false;

/** Whether we are running as a TV app (or a forced test session). Kept liberal on purpose: a false
 *  positive only means the TV focus layer turns on, which degrades gracefully with a mouse anyway. */
export function isTvPlatform(): boolean {
  try {
    const ua = navigator.userAgent || "";
    if (/web0s|webos|tizen|smart-?tv|netcast|nettv|hbbtv/i.test(ua)) return true;
    const w = window as unknown as TvGlobals;
    if (w.tizen || w.webOS || w.webOSSystem) return true;
    const q = new URLSearchParams(location.search);
    if (q.get("tv") === "1") return true;
    if (localStorage.getItem("vortx.tv.force") === "1") return true;
  } catch {
    /* non-browser globals missing; treat as not-TV */
  }
  return false;
}

/** True for elements that consume typed characters (an on-screen keyboard field): we must not hijack
 *  their Left/Right (caret) or Enter (submit / IME), only let Up/Down move focus out of the field. */
function isTextInput(node: EventTarget | null): boolean {
  if (!(node instanceof HTMLElement)) return false;
  if (node.tagName === "TEXTAREA") return true;
  if (node.tagName === "INPUT") {
    const type = (node as HTMLInputElement).type;
    return !["button", "checkbox", "radio", "range", "submit", "reset", "color", "file"].includes(type);
  }
  return node.isContentEditable;
}

function miniControls() {
  const player = el("player");
  return player?.classList.contains("pl-mini") ? el("pl-mini-controls") : null;
}

/** The focus scope for the current surface. Player open -> [] (yield entirely). A chooser, preview or Detail overlay ->
 *  just the overlay (so the D-pad can't wander onto the surface behind it). Otherwise the persistent
 *  shell: brand, main content, and the tabbar. */
function scopeRoots(): HTMLElement[] {
  if (isPlayerOpen() && !miniControls()) return [];
  const intro = el("cinema-intro");
  if (intro) return [intro];
  const recordings = el("live-recordings");
  if (recordings) return [recordings];
  const comments = el("trakt-reader");
  if (comments) return [comments];
  const menu = el("card-menu");
  if (menu) return [menu];
  const chooser = el("source-badge-chooser");
  if (chooser) return [chooser];
  const preview = el("discover-preview");
  if (preview) return [preview];
  const trailer = el("featured-expanded");
  if (trailer) return [trailer];
  const multiview = el("live-multiview");
  if (multiview) return [multiview];
  const detail = el("detail-host");
  if (detail && detail.classList.contains("active")) return [detail];
  const roots: HTMLElement[] = [];
  const brand = document.querySelector<HTMLElement>(".brandbar");
  const main = el("main");
  const tabbar = document.querySelector<HTMLElement>(".tabbar");
  if (brand) roots.push(brand);
  if (main) roots.push(main);
  if (tabbar) roots.push(tabbar);
  const mini = miniControls();
  if (mini) roots.push(mini);
  return roots;
}

const FOCUSABLE = 'a[href], button:not([disabled]), input:not([disabled]), textarea:not([disabled]), select:not([disabled]), [tabindex]:not([tabindex="-1"])';

/** Is `node` laid out and not hidden? Rect-based so it also works for the position:fixed tabbar/brandbar
 *  (which have no offsetParent). Off-screen-but-scrollable rail cards intentionally still count. */
function isDisplayed(node: HTMLElement): boolean {
  if (node.hidden || node.closest("[hidden]")) return false;
  const r = node.getBoundingClientRect();
  if (r.width <= 0 || r.height <= 0) return false;
  return getComputedStyle(node).visibility !== "hidden";
}

function focusablesIn(roots: HTMLElement[]): HTMLElement[] {
  const out: HTMLElement[] = [];
  for (const root of roots) {
    if (root.matches(FOCUSABLE) && isDisplayed(root)) out.push(root);
    root.querySelectorAll<HTMLElement>(FOCUSABLE).forEach((node) => {
      if (isDisplayed(node)) out.push(node);
    });
  }
  return out;
}

/** 1-D overlap length between [aMin,aMax] and [bMin,bMax] (0 when disjoint). */
function overlap(aMin: number, aMax: number, bMin: number, bMax: number): number {
  return Math.max(0, Math.min(aMax, bMax) - Math.max(aMin, bMin));
}

/** Directional cost from `a` to `b`: primary = center distance along the travel axis (must be positive
 *  in the pressed direction, else Infinity); cross = misalignment on the other axis, weighted so an
 *  in-row / in-column candidate always beats a diagonal one. Lowest cost wins. */
function cost(a: DOMRect, b: DOMRect, dir: Dir): number {
  const acx = a.left + a.width / 2;
  const acy = a.top + a.height / 2;
  const bcx = b.left + b.width / 2;
  const bcy = b.top + b.height / 2;
  const EPS = 1;
  if (dir === "left" || dir === "right") {
    const primary = dir === "right" ? bcx - acx : acx - bcx;
    if (primary <= EPS) return Infinity;
    const cross = overlap(a.top, a.bottom, b.top, b.bottom) > 0 ? 0 : Math.abs(bcy - acy);
    return primary + cross * 4;
  }
  const primary = dir === "down" ? bcy - acy : acy - bcy;
  if (primary <= EPS) return Infinity;
  const cross = overlap(a.left, a.right, b.left, b.right) > 0 ? 0 : Math.abs(bcx - acx);
  return primary + cross * 4;
}

/** Focus without the browser's abrupt default scroll, then bring the target fully into view (tv.css sets
 *  scroll-margin so it clears the fixed brand/tab bars). */
function focusEl(node: HTMLElement): void {
  node.focus({ preventScroll: true });
  node.scrollIntoView({ block: "nearest", inline: "nearest" });
}

/** A provisional seat is one we only land on because nothing better exists yet (the brand wordmark on the
 *  empty first-paint shell). queueReseat upgrades off it as soon as real content renders. */
function isProvisional(node: HTMLElement | null): boolean {
  return !!node && node.classList.contains("brand");
}

/** The element to seat focus on when nothing valid is focused. Prefers a natural 10-foot entry point -
 *  the featured hero Play, else the first real poster, else the active tab - over the first raw focusable
 *  (which would be a rail's hide-x). Falls back to any focusable, brand wordmark last. */
function preferredFocus(roots: HTMLElement[]): HTMLElement | null {
  const pick = (sel: string): HTMLElement | null => {
    for (const root of roots) {
      const found = root.querySelectorAll<HTMLElement>(sel);
      for (const node of found) if (isDisplayed(node)) return node;
    }
    return null;
  };
  const detailActive = el("detail-host")?.classList.contains("active");
  if (!detailActive) {
    const entry = pick(".featured .btn-primary") ?? pick("a.poster");
    if (entry) return entry;
  } else {
    // The title page opens on Play (or the episode to play), not on whatever comes first, such as Episodes.
    const play = pick(".btn-primary:not([disabled])");
    if (play) return play;
  }
  const activeTab = document.querySelector<HTMLElement>(".tab.active");
  if (activeTab && roots.some((root) => root.contains(activeTab)) && isDisplayed(activeTab)) return activeTab;
  return focusablesIn(roots)[0] ?? null;
}

/** The focused element when it is on the surface the viewer sees (inside the current scope and displayed), else
 *  null: nothing focused, a node torn out by a repaint, or a poster left behind under the title page. */
function seatedIn(roots: HTMLElement[]): HTMLElement | null {
  const ae = document.activeElement;
  if (!(ae instanceof HTMLElement) || ae === document.body) return null;
  return roots.some((r) => r.contains(ae)) && isDisplayed(ae) ? ae : null;
}

/** Ensure a sane focus target exists inside the current scope (so the first D-pad press lands somewhere).
 *  Returns the currently focused element when it is still valid. */
function ensureSeated(roots: HTMLElement[]): HTMLElement | null {
  const seated = seatedIn(roots);
  if (seated) return seated;
  const target = preferredFocus(roots);
  if (target) focusEl(target);
  return target;
}

/** Move focus one step in `dir` to the lowest-cost candidate in scope. */
function move(dir: Dir): void {
  const roots = scopeRoots();
  if (!roots.length) return;
  const current = ensureSeated(roots);
  if (!current) return;
  if (current.matches('#library-music [data-music="seek"]') && (dir === "left" || dir === "right")) {
    const seek = current as HTMLInputElement;
    seek.value = String(Math.max(0, Math.min(Number(seek.max), Number(seek.value) + (dir === "left" ? -5 : 5))));
    seek.dispatchEvent(new Event("input"));
    return;
  }
  // Left and right move the caret. Traverse every field in reading order, including
  // adjacent columns, with just the two remaining remote or controller directions.
  const index = current.closest<HTMLElement>("#discover-index");
  if (index && (dir === "up" || dir === "down")) {
    const title = index.querySelector<HTMLElement>('[data-browse="title"]');
    const person = index.querySelector<HTMLElement>('[data-browse="person"]');
    const role = index.querySelector<HTMLElement>('[data-browse="role"][aria-pressed="true"]');
    const target = dir === "down" ? current === title ? person : current === person ? role : null
      : current === person ? title : current.dataset.browse === "role" ? person : null;
    if (target) { focusEl(target); return; }
  }
  const filters = current.closest<HTMLElement>("#discover-editor");
  if (filters && (dir === "up" || dir === "down")) {
    const save = filters.querySelector<HTMLElement>('[data-discover="save"]:not([disabled])');
    const shelf = filters.querySelector<HTMLElement>('[data-discover="shelf"]:not([disabled]):not([hidden])');
    const name = filters.querySelector<HTMLElement>('[data-filter="name"]');
    if (current === name && dir === "down" && save) { focusEl(save); return; }
    if (current === save && dir === "up" && name) { focusEl(name); return; }
    if (current === save && dir === "down" && shelf) { focusEl(shelf); return; }
    if (current === shelf && dir === "up" && save) { focusEl(save); return; }
    const fields = [...filters.querySelectorAll<HTMLElement>(".discover-taste input, .discover-fields input")];
    const index = fields.indexOf(current);
    const entry = filters.querySelector<HTMLElement>('[data-value][aria-pressed="true"]');
    const target = index >= 0 ? (dir === "up" ? fields[index - 1] : fields[index + 1] ?? entry)
      : dir === "up" && current.hasAttribute("data-value") ? fields[fields.length - 1] : null;
    if (target) { focusEl(target); return; }
  }
  // A long comment needs several remote presses before the next control.
  if ((dir === "up" || dir === "down") && (current.hasAttribute("data-trakt-body") || current.hasAttribute("data-detail-reader"))) {
    const distance = Math.max(1, Math.floor(current.clientHeight * 0.8));
    const end = current.scrollHeight - current.clientHeight;
    if (dir === "up" ? current.scrollTop > 0 : current.scrollTop < end - 1) {
      current.scrollTop += dir === "up" ? -distance : distance;
      return;
    }
  }
  const mini = miniControls();
  if (mini?.contains(current)) {
    // Keep adjacent compact controls predictable, even over dense poster rails.
    const row = Array.from(mini.querySelectorAll<HTMLElement>("button"));
    const i = row.indexOf(current);
    if (dir === "left" || dir === "right") {
      const delta = (dir === "right" ? 1 : -1) * (getComputedStyle(mini).direction === "rtl" ? -1 : 1);
      const button = row[i + delta];
      if (button) { button.focus({ preventScroll: true }); return; }
    } else if (dir === "down") {
      const tab = document.querySelector<HTMLElement>(".tab.active");
      if (tab) { focusEl(tab); return; }
    }
  }
  const from = current.getBoundingClientRect();
  const candidates = focusablesIn(roots);
  let best: HTMLElement | null = null;
  let bestCost = Infinity;
  for (const cand of candidates) {
    if (cand === current) continue;
    const c = cost(from, cand.getBoundingClientRect(), dir);
    if (c < bestCost) {
      bestCost = c;
      best = cand;
    }
  }
  if (best) focusEl(best);
}

/** BACK: close the player's innermost open surface (a menu, a subtitle timing tool), else hide its visible
 *  control bar (as a TV viewer expects, so one press never ends playback they only wanted to tidy), else the
 *  player, else leave Detail, else head to Home, else exit to the launcher. Mirrors the Escape handling in
 *  playerControls.ts and main.ts, extended with the top-level exit a TV Back button needs. `canExit` is false in
 *  a browser tab, where Home has nowhere further back; the return says whether anything happened. */
function back(canExit = true): boolean {
  if (isPlayerOpen() && !miniControls()) {
    if (!dismissPlayerSurface() && !hidePlayerControls()) closePlayer();
    return true;
  }
  const intro = el("cinema-intro")?.querySelector<HTMLElement>('[data-cinema="cancel"]');
  if (intro) { intro.click(); return true; }
  const tripClose = '[data-trip="toggle"][aria-expanded="true"]';
  const recordingsBack = el("live-recordings")?.querySelector<HTMLElement>(tripClose) ??
    el("live-recordings")?.querySelector<HTMLElement>('[data-record="close"]');
  if (recordingsBack) { recordingsBack.click(); return true; }
  const comments = el("trakt-reader")?.querySelector<HTMLElement>("[data-trakt-close]");
  if (comments) { comments.click(); return true; }
  const menu = el("card-menu") ?? el("card-trailer-status");
  if (menu) { menu.click(); return true; }
  const keep = el("source-badge-chooser")?.querySelector<HTMLElement>('[data-choice="keep"]');
  if (keep) { keep.click(); return true; }
  const previewBack = el("discover-preview")?.querySelector<HTMLElement>('[data-preview="back"]');
  if (previewBack) { previewBack.click(); return true; }
  const trailerBack = el("featured-expanded")?.querySelector<HTMLElement>("[data-trailer-back]");
  if (trailerBack) { trailerBack.click(); return true; }
  const detail = el("detail-host");
  if (detail && detail.classList.contains("active")) {
    const cancelMarks = detail.querySelector<HTMLButtonElement>("[data-cancel-prefix]");
    if (cancelMarks) { cancelMarks.click(); return true; }
    const numbering = detail.querySelector<HTMLButtonElement>("[data-numbering-back]");
    if (numbering && !detail.querySelector(".trailer-overlay")) { numbering.click(); return true; }
    const trip = detail.querySelector<HTMLButtonElement>(tripClose);
    if (trip && !detail.querySelector(".trailer-overlay")) { trip.click(); return true; }
    const guide = detail.querySelector<HTMLButtonElement>('[data-action="advisory-edit"][aria-expanded="true"]') ??
      detail.querySelector<HTMLButtonElement>('[data-action="advisory-reveal"][aria-pressed="true"]');
    if (guide && !detail.querySelector(".trailer-overlay")) { guide.click(); return true; }
    const reader = detail.querySelector<HTMLButtonElement>("#detail-reader-back");
    if (reader && !detail.querySelector(".trailer-overlay")) { reader.click(); return true; }
    const chart = detail.querySelector<HTMLButtonElement>('[data-action="season-chart"][aria-expanded="true"]');
    if (chart) {
      const trailer = detail.querySelector<HTMLButtonElement>('.trailer-overlay [data-action="close-trailer"]');
      (trailer ?? chart).click();
      return true;
    }
    const shuffle = detail.querySelector<HTMLButtonElement>('[data-shuffle="toggle"][aria-expanded="true"]');
    const clear = detail.querySelector<HTMLButtonElement>(".episode-clear:not([hidden])");
    const labels = detail.querySelector<HTMLButtonElement>('[data-action="episode-options"][aria-expanded="true"]');
    const back = detail.querySelector<HTMLButtonElement>("[data-cast-return]") ??
      detail.querySelector<HTMLButtonElement>("[data-on-demand-episode]");
    if (shuffle || clear || labels || back) {
      const trailer = detail.querySelector<HTMLButtonElement>('.trailer-overlay [data-action="close-trailer"]');
      (trailer ?? shuffle ?? clear ?? labels ?? back)?.click();
      return true;
    }
    navigate({ name: detail.querySelector("[data-on-demand-return]") ? "live" :
      detail.querySelector("[data-mix-return], [data-queue-return]") ? "library" : "home" });
    return true;
  }
  // Several Settings editors can coexist. The focused one (or its opener)
  // owns Back before any other expanded section or route navigation.
  const main = el("main");
  const badges = main?.querySelector<HTMLElement>('[data-badge-editor]:not([hidden])');
  const editors = [
    [el("playback-shortcuts"), '[data-shortcut-op="back"]'],
    [el("portable-setup"), '[data-setup="cancel"]'],
    [el("simple-view-preview"), '[data-view="cancel"]'],
    [el("settings-order-editor"), '[data-section-op="done"]'],
    [el("forget-comment-id"), "[data-health-keep]"],
    [el("service-health"), "[data-health-close]"],
    [el("release-calendar"), '[data-cal="close"]'],
    [el("video-shelf"), "[data-video-back]"],
    [el("history-stats"), "[data-stats-back]"],
    [el("playback-check"), "[data-check-close]"],
    [el("profile-copy"), "[data-copy-cancel]"],
    [el("search-refinements"), '[data-refine="close"]'],
    [el("library-music"), '[data-music="close"]'],
    [el("playback-queue"), '[data-queue="cancel"]'],
    [el("series-mixes"), '[data-mix="cancel"]'],
    [main?.querySelector<HTMLElement>(".trip-planner"), tripClose],
    [main?.querySelector<HTMLElement>("[data-episode-reset]:not([hidden])"), '[data-action="cancel-episode-reset"]'],
    [main?.querySelector<HTMLElement>("[data-player-editor]:not([hidden])"), '[data-organize="done"]'],
    [badges, badges?.querySelector('[data-badge-op="cancel"]:not([hidden])') ? '[data-badge-op="cancel"]:not([hidden])' : '[data-badge-op="done"]'],
  ] as const;
  let fallback: HTMLElement | undefined;
  for (const [panel, selector] of editors) {
    if (!panel || panel.closest("[hidden]")) continue;
    const dismiss = panel.querySelector<HTMLElement>(selector);
    if (!dismiss || dismiss.closest("[hidden]")) continue;
    if (panel.contains(document.activeElement) ||
        (panel.id && panel.id === document.activeElement?.getAttribute?.("aria-controls"))) {
      dismiss.click();
      return true;
    }
    fallback ??= dismiss;
  }
  const index = el("discover-index");
  if (index && !index.hidden && parseRoute().name === "discover") {
    index.querySelector<HTMLElement>('[data-browse="cancel"]')?.click();
    return true;
  }
  const filters = el("discover-editor");
  if (filters && !filters.hidden && parseRoute().name === "discover") {
    filters.querySelector<HTMLElement>('[data-discover="cancel"]')?.click();
    return true;
  }

  const clear = el("discover-filters")?.querySelector<HTMLElement>('[data-browse="clear"]');
  if (clear && !clear.hidden && parseRoute().name === "discover") { clear.click(); return true; }
  if (fallback) { fallback.click(); return true; }
  const restore = miniControls()?.querySelector<HTMLButtonElement>("#pl-mini-restore");
  if (restore) { restore.click(); return true; }
  if (parseRoute().name === "offline") {
    const cancel = el("main")?.querySelector<HTMLElement>("[data-offline-cancel]:not([hidden]), [data-offline-stop]");
    if (cancel) cancel.click();
    else navigate({ name: "library" });
    return true;
  }
  if (parseRoute().name === "live") {
    const wallBack = el("live-multiview")?.querySelector<HTMLElement>('[data-wall="back"]');
    if (wallBack) { wallBack.click(); return true; }
    const close = el("live-programme")?.querySelector<HTMLElement>('[data-action="live-close"]') ?? el("live-clear");
    if (close && !close.hidden) { close.click(); return true; }
  }
  if (parseRoute().name !== "home") {
    navigate({ name: "home" });
    return true;
  }
  const edit = el("edit-catalogs");
  if (edit?.getAttribute("aria-expanded") === "true") {
    const cancel = el("catalog-dashboard")?.querySelector<HTMLElement>("[data-genre-cancel]");
    (cancel ?? edit).click();
    return true;
  }
  const folder = el("main")?.querySelector<HTMLElement>('[data-home-folder][aria-expanded="true"]');
  if (folder) { folder.click(); return true; }
  if (!canExit) return false;
  exitApp();
  return true;
}

/** Return to the platform launcher from Home. Each TV exposes its own exit; window.close() is the webOS
 *  web-app fallback. */
function exitApp(): void {
  try {
    const w = window as unknown as TvGlobals;
    if (w.tizen?.application) {
      w.tizen.application.getCurrentApplication().exit();
      return;
    }
    if (w.webOS?.platformBack) {
      w.webOS.platformBack();
      return;
    }
    window.close();
  } catch {
    /* no launcher hook available (e.g. a forced desktop test session): stay in the app */
  }
}

function onKeydown(e: KeyboardEvent): void {
  if (!active) return;
  const editing = isTextInput(document.activeElement);
  if (editing && (e.isComposing || e.keyCode === 229) &&
      (document.activeElement?.classList.contains("episode-query") || document.activeElement?.closest("#discover-editor, #discover-index"))) return;

  // BACK first, on every surface (including over the player).
  if (
    e.keyCode === KEY_BACK_WEBOS ||
    e.keyCode === KEY_BACK_TIZEN ||
    e.key === "XF86Back" ||
    e.key === "GoBack" ||
    e.key === "BrowserBack" ||
    (e.key === "Backspace" && !editing) // desktop-test affordance
  ) {
    e.preventDefault();
    e.stopPropagation();
    // A held Back dismisses only one layer, even if the first press changed the route.
    if (!e.repeat) back();
    return;
  }

  // While the player is open it owns the arrows / OK (seek, volume, play-pause); we only kept BACK above.
  if (isPlayerOpen() && !miniControls()) return;

  switch (e.key) {
    case "ArrowUp":
    case "ArrowDown":
      e.preventDefault();
      e.stopPropagation();
      move(e.key === "ArrowUp" ? "up" : "down");
      return;
    case "ArrowLeft":
    case "ArrowRight":
      if (editing) return; // caret movement inside the field
      e.preventDefault();
      e.stopPropagation();
      move(e.key === "ArrowLeft" ? "left" : "right");
      return;
    case "Enter":
      if (editing) return; // native submit / on-screen keyboard
      e.preventDefault();
      e.stopPropagation();
      // OK activates once per press. A redraw can move focus or restore it to a switch.
      if (e.repeat) return;
      (document.activeElement as HTMLElement | null)?.click();
      return;
    default:
      return;
  }
}

const CONTROLLER_DIRECTIONS: Readonly<Record<string, Dir>> = { moveUp: "up", moveDown: "down", moveLeft: "left", moveRight: "right" };

/** A game controller's choose, back and move presses (controllerInput.ts). Unlike the remote keys above this
 *  works in the browser build too, so it never waits for the TV layer; only Back from Home leaves the app, and
 *  only on a TV. Over the player this layer only handles Back. A press that finds focus off the surface the
 *  viewer sees (nothing focused yet, a repainted page, or
 *  a poster left behind when its title page opened over it) only seats focus, so it never presses something hidden.
 *  Returns whether the press was used. */
export function controllerNavigate(action: string): boolean {
  // At the end of a rail the controller produces neither a DOM key nor a focus change.
  const preview = el("featured")?.classList;
  if (preview?.contains("preview-playing") || preview?.contains("preview-on-poster")) {
    window.dispatchEvent(new Event("vortx:controller-input"));
  }
  if (action === "back") return back(active);
  if (isPlayerOpen() && !miniControls()) return false;
  const roots = scopeRoots();
  if (!roots.length) return false;
  const dir = CONTROLLER_DIRECTIONS[action];
  if (action !== "select" && !dir) return false;
  if ((dir === "left" || dir === "right") && isTextInput(document.activeElement)) return false; // caret movement
  const current = seatedIn(roots);
  if (!current) return !!ensureSeated(roots);
  if (action === "select") current.click();
  else move(dir);
  return true;
}

/** Re-seat focus after a surface re-render tore the focused node out of the DOM. Debounced to a frame so
 *  a burst of mutations (a route paint, then its async rails) settles first. */
let reseatQueued = false;
function queueReseat(): void {
  if (reseatQueued) return;
  reseatQueued = true;
  requestAnimationFrame(() => {
    reseatQueued = false;
    const roots = scopeRoots();
    if (!roots.length) return; // player owns focus
    const ae = document.activeElement as HTMLElement | null;
    const valid = ae && ae !== document.body && ae.isConnected && roots.some((r) => r.contains(ae)) && isDisplayed(ae);
    // Keep a user-chosen focus, but upgrade off a provisional brand seat once real content has rendered.
    if (valid && !isProvisional(ae)) return;
    const target = preferredFocus(roots);
    if (target && target !== ae) focusEl(target);
  });
}

/** Turn on the TV remote-input layer. Idempotent, and a no-op off-TV so the browser build is unchanged. */
export function initTvPlatform(): void {
  if (active || !isTvPlatform()) return;
  active = true;
  document.documentElement.classList.add("tv");

  // Capture phase so we can claim the D-pad before the page scrolls and before the app's own document
  // keydown handlers (player shortcuts, the Escape handler) see keys we fully handle.
  document.addEventListener("keydown", onKeydown, true);

  // Re-seat focus when a surface repaints (route change) or the Detail overlay opens/closes.
  const observed = [el("main"), el("detail-host")].filter((n): n is HTMLElement => !!n);
  const mo = new MutationObserver(queueReseat);
  for (const node of observed) mo.observe(node, { childList: true, subtree: true, attributes: true, attributeFilter: ["class"] });
  window.addEventListener("hashchange", queueReseat);

  // Seat an initial focus once the shell has painted.
  queueReseat();
}
