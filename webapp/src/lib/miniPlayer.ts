import type { Route } from "./router";

interface Navigation {
  parseRoute(): Route;
  hashFor(route: Route): string;
  browse(route: Route): void;
  restore(route: Route): void;
  release(): void;
}

let navigation: Navigation | undefined;
let dock: { current(): boolean } | undefined;

export function installMiniPlayerNavigation(actions: Navigation) {
  navigation = actions;
}

/** Only the four catalogue surfaces can keep a hidden Detail owner. In particular
 *  a malformed hash which the router treats as Home is not a playback route. */
function catalogue(route: Route, actions: Navigation) {
  return (route.name === "home" || route.name === "library" ||
    (route.name === "search" && !route.bingecat) ||
    (route.name === "discover" && ["movie", "series"].includes(route.type))) &&
    location.hash === actions.hashFor(route);
}

export function keepMiniPlayer(route: Route) {
  return !!dock && !!navigation && catalogue(route, navigation) && dock.current();
}

type Video = HTMLVideoElement & {
  webkitPresentationMode?: string;
  webkitSupportsPresentationMode?(mode: string): boolean;
  webkitSetPresentationMode?(mode: string): void;
};

export interface PlayerDisplay {
  id: string;
  type: string;
  dock: boolean;
  current(): boolean;
  suspendNext(): void;
  close(): void;
}

interface Controls {
  local(): boolean;
  current(): boolean;
  interactive(): boolean;
  windowMenu(current: () => boolean): { refresh(): void; dispose(): void } | undefined;
  enter(): void;
  restore(): void;
  toggle(): void;
  icon(name: string): string;
  notice(message: string): void;
}

/** Keep the original video, tracks, audio processing and progress owner mounted. Never
 *  reparent a playing element or rebuild the original Detail page to restore it. */
export function mountMiniPlayer(host: HTMLElement, video: Video, source: PlayerDisplay, controls: Controls) {
  const actions = navigation;
  const detail = document.getElementById("detail-host");
  const stage = host.querySelector<HTMLElement>("#pl-stage")!;
  const button = host.querySelector<HTMLButtonElement>("#pl-mini")!;
  const pip = host.querySelector<HTMLButtonElement>("#pl-pip")!;
  const bar = document.createElement("div");
  bar.id = "pl-mini-controls";
  bar.hidden = true;
  bar.setAttribute("role", "group");
  bar.setAttribute("aria-label", "Mini player");
  bar.innerHTML = '<button type="button" id="pl-mini-play"></button>' +
    '<button type="button" id="pl-mini-restore" aria-label="Restore player" title="Restore player (Escape)" aria-keyshortcuts="Escape">' +
    controls.icon("fullscreen") + '<span>Restore</span></button>' +
    '<button type="button" id="pl-mini-close" aria-label="Close player" title="Close player">' + controls.icon("close") + '</button>';
  const play = bar.querySelector<HTMLButtonElement>("#pl-mini-play")!;
  const restore = bar.querySelector<HTMLButtonElement>("#pl-mini-restore")!;
  const stop = bar.querySelector<HTMLButtonElement>("#pl-mini-close")!;
  host.appendChild(bar);
  let disposed = false, presented = false, pending = false, unavailable = false, revoked = false;
  let origin: Route | undefined;
  let originalTitle = "";
  const owner = { current: (): boolean => active() && eligible() && inline() };
  const active = () => !disposed && dock === owner;
  const mounted = () => !disposed && host.isConnected && host.contains(video) && host.contains(stage) &&
    document.getElementById("player") === host && !host.classList.contains("hidden");
  const playingHere = () => document.pictureInPictureElement === video || video.webkitPresentationMode === "picture-in-picture";
  const inline = () => !document.pictureInPictureElement && (!video.webkitPresentationMode || video.webkitPresentationMode === "inline");
  const eligible = () => !revoked && mounted() && presented && controls.current() && source.current() && controls.local() &&
    !video.srcObject && !video.mediaKeys && !video.error && !video.ended &&
    video.videoWidth > 0 && video.videoHeight > 0 && Number.isFinite(video.duration) && video.duration > 0;
  const ready = () => eligible() && !document.hidden && !video.seeking && video.readyState >= 2;
  const desktopPiP = () => document.pictureInPictureEnabled && typeof video.requestPictureInPicture === "function" &&
    typeof document.exitPictureInPicture === "function";
  function canPiP() {
    try {
      return !unavailable && !video.disablePictureInPicture && (desktopPiP() ||
        typeof video.webkitSetPresentationMode === "function" && video.webkitSupportsPresentationMode?.("picture-in-picture") === true);
    } catch { return false; }
  }
  function fromDetail() {
    if (!source.dock || !actions || !detail?.isConnected || !detail.classList.contains("active") ||
        document.getElementById("detail-host") !== detail || typeof globalThis.history?.replaceState !== "function") return;
    const route = actions.parseRoute();
    if (route.name === "detail" && route.type === source.type && route.id === source.id &&
        location.hash === actions.hashFor(route)) return route;
  }
  const menu = controls.windowMenu(() => !active() && !pending && inline() && !!fromDetail() && eligible());
  const transport = () => {
    const label = video.paused ? "Play" : "Pause";
    if (play.getAttribute("aria-label") === label) return;
    play.setAttribute("aria-label", label);
    play.title = label;
    play.innerHTML = controls.icon(label.toLowerCase());
  };
  const leavePicture = () => {
    try {
      if (document.pictureInPictureElement === video) void document.exitPictureInPicture().catch(() => {});
      else if (video.webkitPresentationMode === "picture-in-picture") video.webkitSetPresentationMode?.("inline");
    } catch { /* Teardown must still stop and unload this exact element. */ }
  };
  const remove = (returning: boolean) => {
    if (dock !== owner) return;
    dock = undefined;
    host.classList.remove("pl-mini");
    stage.inert = false;
    stage.removeAttribute("aria-hidden");
    bar.hidden = true;
    if (!returning && document.getElementById("detail-host") === detail) actions?.release();
  };
  function current() {
    if (!active()) return false;
    if (actions && detail?.isConnected && document.getElementById("detail-host") === detail &&
        catalogue(actions.parseRoute(), actions) && owner.current()) return true;
    source.close();
    return false;
  }
  function refresh() {
    if (disposed) return;
    menu?.refresh();
    if (active()) {
      if (video.ended) return; // Give the normal progress observer the confirmed EOF first.
      if (current()) transport();
      return;
    }
    const valid = eligible();
    const own = playingHere();
    if (own && !valid) leavePicture();
    button.hidden = pending || !valid || !inline() || !fromDetail();
    pip.hidden = !valid || (!own && (!inline() || !canPiP()));
    if (pip.getAttribute("aria-pressed") === String(own)) return;
    pip.setAttribute("aria-pressed", String(own));
    const label = own ? "Exit picture in picture" : "Picture in picture";
    pip.setAttribute("aria-label", label);
    pip.title = label + " (P)";
  }
  const canEnter = () => !dock && ready() && !pending && controls.interactive() && inline();
  async function enter() {
    const route = fromDetail();
    if (!actions || !detail || !route || !canEnter() || button.hidden || button.closest("[hidden]")) return;
    if (document.fullscreenElement) {
      if (document.fullscreenElement !== host) return;
      pending = true;
      try { await document.exitFullscreen(); }
      catch { if (mounted()) controls.notice("Exit fullscreen to use the mini player."); return; }
      finally { pending = false; refresh(); }
      if (!canEnter() || document.fullscreenElement || !fromDetail() || button.closest("[hidden]")) return;
    }
    const home = { name: "home" } as const;
    try {
      history.replaceState(null, "", actions.hashFor(home));
      if (!catalogue(home, actions)) throw Error();
    } catch { return controls.notice("Mini player is unavailable here."); }
    originalTitle = document.title;
    origin = route;
    dock = owner;
    menu?.refresh();
    source.suspendNext();
    controls.enter();
    host.classList.add("pl-mini");
    detail.classList.remove("active");
    stage.inert = true;
    bar.hidden = false;
    transport();
    restore.focus({ preventScroll: true });
    stage.setAttribute("aria-hidden", "true");
    actions.browse(home);
  }
  function expand() {
    if (!current() || !actions || !origin || !detail) return;
    if (document.hidden) return source.close();
    try {
      history.replaceState(null, "", actions.hashFor(origin));
      if (location.hash !== actions.hashFor(origin)) throw Error();
    } catch { return source.close(); }
    remove(true);
    detail.classList.add("active");
    document.title = originalTitle;
    actions.restore(origin);
    controls.restore();
    refresh();
  }
  async function picture() {
    if (pending || !mounted() || !controls.interactive() || dock || document.hidden) return;
    if (playingHere()) return leavePicture();
    if (!canEnter() || !canPiP() || pip.hidden) return;
    pending = true;
    menu?.refresh();
    button.hidden = true;
    try {
      if (desktopPiP()) await video.requestPictureInPicture();
      else video.webkitSetPresentationMode!("picture-in-picture");
      if (!eligible() || dock) leavePicture();
    } catch (error) {
      if (mounted() && eligible()) {
        const name = (error as Error)?.name;
        if (name === "NotSupportedError" || name === "SecurityError") unavailable = true;
        if (name !== "AbortError") controls.notice("Picture in picture is unavailable for this video.");
      }
    } finally { pending = false; refresh(); }
  }

  const frame = () => { presented = true; refresh(); };
  const retire = () => {
    if (disposed) return;
    presented = false;
    if (active() || playingHere() || pending) source.close();
    else refresh();
  };
  const revoke = () => {
    revoked = true;
    menu?.dispose();
    video.disablePictureInPicture = true;
    retire();
  };
  const ended = () => {
    if (!active()) return refresh();
    queueMicrotask(() => { if (active() && video.ended) source.close(); });
  };
  const changed = () => { if (active() || playingHere() || !button.hidden || !pip.hidden) refresh(); };
  const events: [EventTarget, string, () => void][] = [
    [button, "click", enter], [pip, "click", picture], [restore, "click", expand],
    [play, "click", () => { if (current() && !document.hidden) controls.toggle(); }],
    [stop, "click", () => { if (active()) source.close(); }],
    [video, "playing", frame], [video, "ended", ended], [window, "pagehide", revoke],
    [video, "sinkchange", revoke], [window, "vortx:addons-changed", refresh], [window, "storage", refresh],
  ];
  for (const name of ["loadstart", "emptied", "encrypted", "waitingforkey", "webkitneedkey", "error"])
    events.push([video, name, retire]);
  for (const name of ["play", "pause", "seeked", "durationchange", "resize", "enterpictureinpicture",
    "leavepictureinpicture", "webkitpresentationmodechanged", "webkitcurrentplaybacktargetiswirelesschanged"])
    events.push([video, name, refresh]);
  events.push([video, "timeupdate", changed]);
  for (const [target, name, handler] of events) target.addEventListener(name, handler);
  const observer = typeof MutationObserver === "function" ? new MutationObserver(() => {
    if (!mounted() || (active() && !detail?.isConnected)) revoke();
  }) : undefined;
  observer?.observe(host, { childList: true });
  if (host.parentElement) observer?.observe(host.parentElement, { childList: true });
  refresh();
  return {
    refresh, revoke, expand, active,
    dispose() {
      for (const [target, name, handler] of events) target.removeEventListener(name, handler);
      menu?.dispose();
      observer?.disconnect();
      const focused = active() && bar.contains(document.activeElement);
      remove(false);
      disposed = true;
      leavePicture();
      bar.remove();
      if (focused && !document.hidden) document.querySelector<HTMLElement>(".tab.active")?.focus({ preventScroll: true });
    },
  };
}
