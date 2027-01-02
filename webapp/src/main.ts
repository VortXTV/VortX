import "./styles/app.css";
import "./styles/catalogDashboard.css";
import "./styles/offline.css";
import "./styles/playerBrowse.css";
import "./styles/contentAdvisories.css";
import "./styles/traktReader.css";
import "./styles/cinemaIntro.css";
import "./styles/tv.css"; // 10-foot presentation; scoped under html.tv, inert unless the TV layer turns on
import "./styles/controller.css"; // game controller focus ring; scoped under html.controller-focus

import "./styles/viewLayout.css";
import { initViewLayout } from "./lib/viewLayout";
import type { Addon } from "./lib/types";
import { loadInstalledAddons } from "./lib/store";
import { actionOf, el } from "./lib/dom";
import { clearProgress, removeFromLibrary, hideRail, clearHiddenRails, hiddenRailCount, setAccountWatchlist, nativeWatchlistItems } from "./lib/store";
import { adoptWatchPath, hashFor, navigate, onRouteChange, parseRoute, replaceRoute, type Route } from "./lib/router";
import { editingKey } from "./lib/playerSeek";
import { installMiniPlayerNavigation, keepMiniPlayer } from "./lib/miniPlayer";
import { close as closePlayer, isPlayerOpen } from "./lib/player";
import { isDesktop, nativePlaybackOwned, primeTorrentServer, torrentsAvailable } from "./lib/desktop";
import { icon } from "./lib/icons";
import { initCardMenu } from "./lib/cardmenu";
import { bindFocusLookup } from "./lib/focusLookup";
import { disposeFeatured, initSavedPosters, loadBoard, renderBoardShell } from "./views/board";
import {
  discoverTypes,
  disposeDiscover,
  loadDiscover,
  loadMoreDiscover,
  renderDiscoverShell,
  selectDiscoverCatalog,
} from "./views/discover";
import { bindSearchForm, disposeSearch, loadMoreSearch, loadSearch, renderSearchShell } from "./views/search";
import { renderAddons, wireAddons } from "./views/addons";
import { disposeLibrary, renderLibrary } from "./views/library";
import { renderOffline } from "./views/offline";
import type { SearchVisit } from "./lib/searchIntent";
import type { ResumeVisit } from "./views/homeWatch";
import type { QueueVisit } from "./lib/playbackQueue";
import type { MixVisit } from "./views/seriesMixes";
import { liveChannelLookup, loadLive, observeLiveStorage, renderLive } from "./views/live";
import { closeDetail, handleDetailClick, openDetail, refreshDesktopSources, retainSyncedEpisode } from "./views/detail";
import { disposeSettingsHistory, handleSettingsClick, renderSettings } from "./views/settings";
import { startServiceHealth } from "./views/serviceHealth";
import { handleLoginClick, renderLogin, disposeLogin } from "./views/login";
import { renderApprove, handleApproveClick, disposeApprove } from "./views/approve";
import { initLocalTheme } from "./lib/localTheme";
import { ensureValidSession, startAccountSync, subscribe } from "./lib/account";
import { onSessionAuthority, sessionOwner, startSessionAuthority, type Session } from "./lib/vault";
import { startEpisodeAlerts } from "./lib/episodeAlerts";
import { initTvPlatform } from "./lib/tvnav";
import { initControllerInput } from "./lib/controllerInput";
import { activeScope } from "./lib/profiles";
import { setReleaseAccount, setReleaseScope } from "./lib/usenetReleaseMemory";

// VortX web client entry point. Flow: load installed add-ons (Cinemeta + user stream add-ons) ->
// hash-routed surfaces (Home board, Discover grid, Search, Detail, Add-ons). Detail resolves streams
// straight from the add-on protocol and plays direct/debrid/HLS sources in an HTML5 <video> (hls.js
// for .m3u8). This is the browser-only counterpart to the native apps + the Tauri desktop shell - no
// engine, no streaming server, so it is direct/debrid/HLS-first by design (see README).

let addons: Addon[] = [];
let focusLookup: ReturnType<typeof bindFocusLookup>;
let addonReloadGeneration = 0;
let openingResume: ResumeVisit | undefined;
let playbackRefresh: MutationObserver | undefined;

// Web video and the desktop player share this overlay. A sync while
// watching gets one redraw after Back, never during episode handoff.
function deferPlaybackRefresh(): boolean {
  const host = el("player");
  if (!host || !isPlayerOpen()) return false;
  if (!playbackRefresh) {
    const observer = new MutationObserver(() => {
      if (observer !== playbackRefresh || isPlayerOpen()) return;
      void reloadAddonsAndRender(true);
    });
    observer.observe(host, { attributeFilter: ["aria-hidden"] });
    playbackRefresh = observer;
  }
  return true;
}

function clearPlaybackRefresh(): void {
  playbackRefresh?.disconnect();
  playbackRefresh = undefined;
}

// The first current manifest load owns the initial route, even if it came from a sync reload.
let startRouting: (() => void) | undefined;
let disposeOffline: (() => void) | undefined;

let queueReturn: QueueVisit["returning"] | undefined;
let pendingMix: MixVisit | undefined;
let mixReturn: MixVisit["returning"] | undefined;
function playbackBusy() { return isPlayerOpen() || nativePlaybackOwned() || !!document.pictureInPictureElement; }
function showLibrary() {
  renderLibrary(mainHost(), addons, {
    busy: playbackBusy, returning: mixReturn,
    open(visit) { pendingMix = visit; navigate(visit.route); },
  }, {
    busy: playbackBusy, returning: queueReturn,
    open(visit) {
      if (playbackBusy() || document.hidden || !visit.current()) return false;
      // Keep the selection in this activation. A replayed URL never owns a queue row.
      try { history.pushState(null, "", hashFor(visit.route)); }
      catch { return false; }
      void renderRoute(visit.route, undefined, undefined, visit);
      return true;
    },
  });
  queueReturn = undefined;
  mixReturn = undefined;
}

const APP_SHELL = `
  <a class="skip-link" href="#main">Skip to content</a>
  <header class="brandbar">
    <a class="brand" href="#/" aria-label="VortX home">Vort<svg class="brand-mark" viewBox="-8 -8 116 116" xmlns="http://www.w3.org/2000/svg" aria-hidden="true"><defs><linearGradient id="bm-b" x1="0" y1="0" x2="0.25" y2="1"><stop offset="0" stop-color="#fbbf24"/><stop offset="0.5" stop-color="#f59e0b"/><stop offset="1" stop-color="#d97706"/></linearGradient><linearGradient id="bm-d" x1="0" y1="0" x2="0.25" y2="1"><stop offset="0" stop-color="#b45309"/><stop offset="1" stop-color="#7c2d12"/></linearGradient></defs><path d="M9.2,4 C43.3,29.2 56.7,70.8 90.8,96" stroke="url(#bm-d)" stroke-width="18" stroke-linecap="round" fill="none"/><path d="M90.8,4 C56.7,29.2 43.3,70.8 9.2,96" stroke="url(#bm-b)" stroke-width="18" stroke-linecap="round" fill="none"/><circle cx="50" cy="50" r="7.2" fill="#fdf6e3"/></svg></a>
  </header>
  <main class="content" id="main"></main>
  <div id="episode-reminder" role="status" aria-live="polite"></div>
  <div class="overlay detail-overlay" id="detail-host"></div>
  <div class="overlay player-overlay hidden" id="player" aria-hidden="true"></div>
  <nav class="tabbar" aria-label="Primary">
    <a class="tab" data-nav="home" href="#/">${icon("home")}<span>Home</span></a>
    <a class="tab" data-nav="discover" href="#/discover/movie">${icon("discover")}<span>Discover</span></a>
    <a class="tab" data-nav="live" href="#/live">${icon("live")}<span>Live</span></a>
    <a class="tab" data-nav="library" href="#/library">${icon("library")}<span>Library</span></a>
    <a class="tab" data-nav="search" href="#/search/">${icon("search")}<span>Search</span></a>
    <a class="tab" data-nav="addons" href="#/addons">${icon("addons")}<span>Add-ons</span></a>
    <a class="tab" data-nav="settings" href="#/settings">${icon("settings")}<span>Settings</span></a>
  </nav>`;

/** The main content host (everything except the Detail + Player overlays). */
function mainHost(): HTMLElement {
  return el("main") as HTMLElement;
}

/** Update the shell background and active top-nav link for the current route. */
function markActiveNav(route: Route): void {
  el("app")?.classList.toggle("settings-open", route.name === "settings");
  const active =
    route.name === "discover"
      ? "discover"
      : route.name === "search"
        ? "search"
        : route.name === "addons"
          ? "addons"
          : route.name === "library" || route.name === "offline"
            ? "library"
            : route.name === "live"
              ? "live"
              : route.name === "settings"
                ? "settings"
                : route.name === "home"
                  ? "home"
                  : "";
  document.querySelectorAll<HTMLElement>(".tab").forEach((link) => {
    link.classList.toggle("active", link.dataset.nav === active);
  });
}

/** Show or hide the Detail overlay (Detail is an overlay so it sits over the current surface). */
function setDetailVisible(visible: boolean): void {
  const host = el("detail-host");
  if (!host) return;
  host.classList.toggle("active", visible);
  if (!visible) {
    host.innerHTML = "";
    closeDetail();
  }
}

/** The browser tab / history / shared-link title for a route. Detail sets its own (the title name) once
 *  the meta loads, so it falls through to the bare brand here. */
function pageTitle(route: Route): string {
  switch (route.name) {
    case "discover":
      return "Discover · VortX";
    case "search":
      return route.query ? `${route.query} · Search · VortX` : "Search · VortX";
    case "library":
      return "Library · VortX";
    case "offline":
      return "Offline · VortX";
    case "addons":
      return "Add-ons · VortX";
    default:
      return "VortX";
  }
}

installMiniPlayerNavigation({
  parseRoute, hashFor,
  browse: route => void renderRoute(route),
  restore(route) {
    disposeFeatured();
    disposeSearch();
    disposeDiscover();
    disposeLibrary();
    markActiveNav(route);
  },
  release: () => setDetailVisible(false),
});

/** Render a route. Async surfaces paint a shell synchronously, then stream content in. */
async function renderRoute(route: Route, resume?: ResumeVisit, search?: SearchVisit, queue?: QueueVisit): Promise<void> {
  if (queue && playbackBusy()) return replaceRoute({ name: "library" });
  if (route.name !== "library") queueReturn = queue?.returning;
  const incoming = pendingMix;
  pendingMix = undefined;
  const mix = incoming && route.name === "detail" && route.type === "series" && route.id === incoming.route.id &&
    route.season === incoming.route.season && route.episode === incoming.route.episode &&
    route.startSeconds === undefined && !route.play ? incoming : undefined;
  // Playback can start between an explicit preview choice and the hashchange event.
  if (mix && playbackBusy()) return replaceRoute({ name: "library" });
  if (route.name !== "library") mixReturn = mix?.returning;
  openingResume = undefined;
  const focused = focusLookup.take(route);
  disposeLogin(); disposeApprove(); disposeSettingsHistory();
  // An explicit mini player retains its own hidden Detail and the original media.
  // Every other navigation revokes playback before drawing the next surface.
  const browsing = isPlayerOpen() && keepMiniPlayer(route);
  if (!browsing) {
    clearPlaybackRefresh();
    if (isPlayerOpen()) closePlayer();
  }

  markActiveNav(route);
  document.title = pageTitle(route);

  // Leaving Detail for any non-detail route tears the overlay down.
  if (!browsing && route.name !== "detail") setDetailVisible(false);

  // Stop the Home featured-hero rotation before painting any route; the Home case re-arms it. Without
  // this the rotation interval keeps firing against a detached DOM after the user navigates away.
  disposeFeatured();
  // Detail can cover still-mounted lists. Free their readers before starting the next route.
  disposeSearch();
  disposeDiscover();
  disposeLibrary();
  disposeOffline?.();
  disposeOffline = undefined;

  switch (route.name) {
    case "home": {
      const order = renderBoardShell(mainHost(), addons);
      await loadBoard(addons, order, visit => {
        if (playbackBusy() || document.hidden || !visit.current()) return false;
        const { type, id } = visit.entry;
        const target = { name: "detail", type, id } as const;
        // Deliver the press synchronously. Back, reload and shared links carry only the plain title.
        try { history.pushState(null, "", hashFor(target)); }
        catch { navigate(target); return; }
        void renderRoute(target, visit);
      });
      return;
    }
    case "discover": {
      const types = discoverTypes(addons);
      const type = types.includes(route.type) ? route.type : (types[0] ?? "movie");
      renderDiscoverShell(mainHost(), addons, type);
      await loadDiscover(addons, type);
      return;
    }
    case "search": {
      renderSearchShell(mainHost(), route.query, route.bingecat);
      wireSearchForm();
      if (route.query) await loadSearch(addons, route.query);
      return;
    }
    case "addons": {
      const host = mainHost();
      renderAddons(host, addons, checked => void reloadAddonsAndRender(false, checked));
      wireAddons(host);
      return;
    }
    case "offline": {
      disposeOffline = renderOffline(mainHost());
      return;
    }
    case "library": {
      showLibrary();
      return;
    }
    case "live": {
      // Live TV: its own page (channels grid, or a clean empty state when no live add-on is installed).
      const host = mainHost();
      renderLive(host, addons);
      await loadLive(addons);
      return;
    }
    case "settings": {
      renderSettings(mainHost(), addons);
      return;
    }
    case "login": {
      renderLogin(mainHost());
      return;
    }
    case "approve": {
      renderApprove(mainHost());
      return;
    }
    case "detail": {
      const host = el("detail-host");
      if (!host) return;
      setDetailVisible(true);
      openingResume = resume;
      try {
        await openDetail(host, addons, route.type, route.id, undefined, liveChannelLookup(route.type, route.id), focused, mix, resume, search, queue);
      } finally {
        if (openingResume === resume) openingResume = undefined;
      }
      return;
    }
  }
}

/** Reload the installed add-ons (after an install/remove) and re-render the current route. */
async function reloadAddonsAndRender(preservePlayback = false, checked?: Addon): Promise<void> {
  clearPlaybackRefresh();
  const generation = ++addonReloadGeneration;
  // Sync withdraws the old posters before the new catalogues arrive. Keep
  // only the space they occupied so the click cannot land on another row.
  const host = mainHost();
  if (preservePlayback && !isPlayerOpen() && parseRoute().name === "home" &&
      host?.querySelector("#home-viewing a.poster") && !host.classList.contains("home-refresh")) {
    const height = host.querySelector<HTMLElement>(".board")?.offsetHeight;
    if (height && host.querySelector("#featured:not([hidden])")) {
      host.style.setProperty("--previous-board-height", height + "px");
      host.classList.add("home-refresh");
    }
  }
  try {
    await refreshRoute(generation, preservePlayback, checked);
  } finally {
    if (generation === addonReloadGeneration && host?.classList.contains("home-refresh")) {
      host.classList.remove("home-refresh");
      host.style.removeProperty("--previous-board-height");
    }
  }
}

async function refreshRoute(generation: number, preservePlayback: boolean, checked?: Addon): Promise<void> {
  disposeSearch(true);
  const loaded = await loadInstalledAddons(checked);
  if (generation !== addonReloadGeneration) return;
  addons = loaded;
  if (startRouting) return startRouting();
  // Home has already navigated to Detail. Redrawing it during source lookup
  // would drop the press. Real viewer, item and progress changes revoke it.
  if (preservePlayback && (deferPlaybackRefresh() || disposeOffline || openingResume?.current())) return;
  const route = parseRoute();
  if (preservePlayback && route.name === "detail" && retainSyncedEpisode(route.type, route.id, loaded)) return;
  // An account pull can finish while Login owns a pending adoption/recovery surface.
  if (preservePlayback && (route.name === "login" || route.name === "approve")) return;
  // A refresh can replace the viewer or the eligible add-ons. Never replay an earlier query to them.
  if (route.name === "search" && route.query) {
    const blank = { ...route, query: "" };
    replaceRoute(blank);
    return renderRoute(blank);
  }
  await renderRoute(route);
}

/** Wire the search box: let the form recheck the current installations before a delayed lookup. */
function wireSearchForm(): void {
  bindSearchForm(() => addons, query => navigate({ name: "search", query }), visit => {
    if (document.hidden || playbackBusy() || !visit.current()) return false;
    // Pass only this press to Detail. Neither history nor shared links carry the installation.
    const target = { name: "detail", type: visit.type, id: visit.id } as const;
    try { history.pushState(null, "", hashFor(target)); } catch { return false; }
    void renderRoute(target, undefined, visit);
    return true;
  });
}

/** Global click delegation: Detail overlay clicks, player close, Escape-like back affordances. */
function wireGlobalClicks(): void {
  document.body.addEventListener("click", (ev) => {
    // The player overlay owns its own close button.
    const hit = actionOf(ev.target);
    if (hit?.action === "close-player") {
      ev.preventDefault();
      closePlayer();
      return;
    }
    if (hit?.action === "remove-saved") {
      // The × on a Continue Watching / Library card: drop it from the store and yank the card from the DOM
      // (no full re-render, so the rest of the rail stays put).
      ev.preventDefault();
      const id = hit.node.dataset.id;
      if (id) {
        if (hit.node.dataset.kind === "watchlist") {
          const item = nativeWatchlistItems().find((row) => row.id === id && row.type === hit.node.dataset.type);
          if (!item || !setAccountWatchlist(item, false)) return;
        } else if (hit.node.dataset.kind === "cw") clearProgress(id, hit.node.dataset.type);
        else if (!removeFromLibrary(id)) return;
        hit.node.closest(".card-wrap")?.remove();
      }
      return;
    }
    if (hit?.action === "hide-rail") {
      // The × on a Home rail header: hide that catalog row (persisted) and yank the section from the DOM,
      // then surface the "Show N hidden rows" control without a full re-render.
      ev.preventDefault();
      const key = hit.node.dataset.railKey;
      if (key) {
        hideRail(key);
        hit.node.closest(".rail-section")?.remove();
        const btn = document.getElementById("rail-unhide");
        if (btn) {
          const n = hiddenRailCount();
          btn.textContent = `Show ${n} hidden row${n === 1 ? "" : "s"}`;
          btn.hidden = n === 0;
        }
      }
      return;
    }
    if (hit?.action === "show-hidden") {
      // Restore every hidden rail and re-render Home.
      ev.preventDefault();
      clearHiddenRails();
      void renderRoute(parseRoute());
      return;
    }
    if (hit?.action === "discover-more") {
      // The Discover "Load more" control: append the selected catalog's next page.
      ev.preventDefault();
      void loadMoreDiscover(hit.node);
      return;
    }
    if (hit?.action === "discover-catalog") {
      // A Discover catalog chip: switch the shown catalog (no route change).
      ev.preventDefault();
      const key = hit.node.dataset.key;
      if (key) void selectDiscoverCatalog(key);
      return;
    }
    if (hit?.action === "search-more" || hit?.action === "search-retry") {
      ev.preventDefault();
      void loadMoreSearch(hit.action === "search-retry", hit.node);
      return;
    }
    if (hit?.action === "nav-home") {
      // Anchor already sets the hash; nothing extra needed, but stop the Detail handler eating it.
      return;
    }
    // Settings + Login are normal content routes (not overlays), so route their action clicks by route.
    if (parseRoute().name === "settings" && handleSettingsClick(ev.target)) {
      ev.preventDefault();
      return;
    }
    if (parseRoute().name === "login" && handleLoginClick(ev.target)) {
      ev.preventDefault();
      return;
    }
    if (parseRoute().name === "approve" && handleApproveClick(ev.target)) {
      ev.preventDefault();
      return;
    }
    // While the Detail overlay is active, route its action clicks to the Detail handler.
    if (el("detail-host")?.classList.contains("active")) {
      void handleDetailClick(ev.target);
    }
  });

  // Escape closes the player, then the detail overlay.
  document.addEventListener("keydown", (ev) => {
    if (ev.key !== "Escape" || ev.defaultPrevented || ev.repeat) return;
    if (isPlayerOpen()) {
      if (editingKey(ev) || el("player")?.classList.contains("pl-mini")) return;
      closePlayer();
      return;
    }
    if (el("detail-host")?.classList.contains("active")) {
      const back = el("detail-host")?.querySelector<HTMLButtonElement>("[data-cast-return]") ??
        el("detail-host")?.querySelector<HTMLButtonElement>("[data-on-demand-episode]");
      if (back) {
        (el("detail-host")?.querySelector<HTMLButtonElement>('.trailer-overlay [data-action="close-trailer"]') ?? back).click();
        return;
      }
      navigate({ name: el("detail-host")?.querySelector("[data-on-demand-return]") ? "live" :
        el("detail-host")?.querySelector("[data-mix-return], [data-queue-return]") ? "library" : "home" });
    }
  });
}

/** Dismiss the branded splash (in index.html, painted before any JS). Mirrors the website's
 *  Splash.astro: the CSS `splashOut` keyframe lifts it on its own (~2.25s), so JS only gates it to
 *  once per session and removes the node after the animation; reduced motion / a repeat load skip it. */
function dismissSplash(): void {
  const splash = document.getElementById("splash");
  if (!splash) return;
  const reduced = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
  let seen = false;
  try { seen = !!sessionStorage.getItem("vx-splash"); } catch { /* the splash cannot block startup when storage is denied */ }
  if (reduced || seen) {
    splash.remove();
    return;
  }
  try { sessionStorage.setItem("vx-splash", "1"); } catch { /* optional once-per-tab hint */ }
  window.setTimeout(() => splash.remove(), 3000);
}

/** QR sign-in compatibility (#153). The tvOS/iOS joiner historically encoded the approval link as the real
 *  path /approve?c=..&k=.. (params in the query string), but this client is hash-routed, so that URL boots
 *  on the default Home route and the approve view never renders, so the signing-in device waits forever.
 *  If we booted on the /approve path with no hash route, fold the path + query into the #/approve?c=..&k=..
 *  hash the router understands. beta.7 encodes the hash form directly (pathname "/"), so this only rescues
 *  links already in the field and a hand-typed vortx.tv/approve visit. */
function normalizeApproveEntry(): void {
  if (!/\/approve\/?$/.test(location.pathname)) return; // not the legacy /approve path
  if (location.hash && location.hash !== "#" && location.hash !== "#/") return; // a hash route was given; leave it
  const query = location.search.replace(/^\?/, "");
  history.replaceState(null, "", location.pathname + (query ? `#/approve?${query}` : "#/approve"));
}

async function start(): Promise<void> {
  startSessionAuthority();
  // Remembered usenet links are kept per account and profile; leaving an account forgets them for every one.
  setReleaseScope(activeScope);
  setReleaseAccount(sessionOwner().session?.account.id ?? null);
  const app = el("app");
  if (!app) return;
  normalizeApproveEntry(); // rescue the legacy /approve?c=..&k=.. path form into the hash route (#153)
  adoptWatchPath(location, history); // a shared vortx.tv/watch/... link opens its title page
  initLocalTheme(); // Apply presets and this viewer's local colours before first paint.
  dismissSplash();
  app.innerHTML = APP_SHELL;
  initViewLayout();
  wireGlobalClicks();
  initSavedPosters();
  focusLookup = bindFocusLookup(() => addons);
  initCardMenu(); // right-click / long-press context menu on poster cards
  startServiceHealth();
  initTvPlatform(); // D-pad + OK + BACK remote input on webOS/Tizen; no-op in the browser
  startEpisodeAlerts(el("episode-reminder")!);
  initControllerInput(); // game controllers; reads nothing until Settings > Game controller is turned on

  window.addEventListener("pageshow", event => {
    if (event.persisted && disposeOffline) void renderRoute(parseRoute());
  });
  // A bookmark can open this device's shelf without starting any online work.
  // Only leaving it resumes normal account, desktop and add-on discovery.
  if (location.hash && parseRoute().name === "offline") {
    const leave = () => {
      if (parseRoute().name === "offline") return;
      window.removeEventListener("hashchange", leave);
      disposeOffline?.();
      disposeOffline = undefined;
      void startConnected();
    };
    window.addEventListener("hashchange", leave);
    return renderRoute({ name: "offline" });
  }
  return startConnected();
}

async function startConnected(): Promise<void> {
  // Install receiving listeners before the first async load so a fast account GET cannot be missed.
  observeLiveStorage(() => void reloadAddonsAndRender(true));
  window.addEventListener("vortx:addons-changed", () => void reloadAddonsAndRender(true));
  window.addEventListener("vortx:watchlist-changed", () => { if (parseRoute().name === "library") showLibrary(); });
  window.addEventListener("vortx:profile-changed", (event) => {
    const fromSync = event instanceof CustomEvent && event.detail?.fromSync === true;
    if (fromSync && deferPlaybackRefresh()) return;
    void reloadAddonsAndRender(fromSync);
  });
  let accountRevision = sessionOwner().revision;
  let addonOwner: Session | null = sessionOwner().session;
  subscribe((next) => {
    const { revision, mode } = sessionOwner();
    if (accountRevision === revision) return;
    setReleaseAccount(next?.account.id ?? null);
    const sameData = addonOwner && next && addonOwner.account.id === next.account.id &&
      addonOwner.dataKey.length === next.dataKey.length && addonOwner.dataKey.every((byte, index) => byte === next.dataKey[index]);
    const dataRetired = !sameData || mode === "blocked";
    accountRevision = revision;
    addonOwner = next;
    ++addonReloadGeneration;
    addons = [];
    if (dataRetired) {
      if (isPlayerOpen()) closePlayer();
      setDetailVisible(false);
    }
    void reloadAddonsAndRender(true);
  });
  // Validate the token in the background, then pull the account sync doc so a returning (already signed-in)
  // user's add-ons, library, and Continue Watching refresh on load - not only on a fresh sign-in. Never
  // blocks first paint; applySyncDoc fires vortx:addons-changed to re-render when something merges.
  void ensureValidSession().then(() => startAccountSync(), () => startAccountSync());
  // A slow desktop shell must never hold the first route. A resolved capability belongs
  // to this bridge, while a pending discovery can repaint only the viewer who started it.
  if (isDesktop()) {
    let pending: AbortController | undefined;
    let suspended = false;
    const discover = () => {
      pending?.abort();
      if (suspended || torrentsAvailable()) return;
      const request = pending = new AbortController();
      void primeTorrentServer(request.signal).then(ready => {
        if (ready && !request.signal.aborted && torrentsAvailable()) refreshDesktopSources();
      });
    };
    window.addEventListener("pagehide", () => { suspended = true; pending?.abort(); });
    window.addEventListener("pageshow", event => {
      if (!suspended || !event.persisted) return;
      suspended = false;
      discover();
    });
    window.addEventListener("vortx:profile-changed", discover);
    onSessionAuthority(discover);
    discover();
  }
  const generation = ++addonReloadGeneration;
  const initialAddons = loadInstalledAddons();
  startRouting = () => {
    startRouting = undefined;
    let first = true;
    onRouteChange((route) => {
      // The immediate subscription notification must not tear down active playback.
      const initial = first;
      first = false;
      if (initial && isPlayerOpen()) return;
      void renderRoute(route);
    });
  };
  const loaded = await initialAddons;
  if (generation !== addonReloadGeneration) return;
  addons = loaded;
  startRouting();
}

void start();
