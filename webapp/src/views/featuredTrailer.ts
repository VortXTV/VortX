import { trailerPicture, validTrailerID } from "../lib/trailerPlayback";
import { networkUse, watchNetworkUse } from "../lib/networkUse";
import { captureTrailerCard } from "../lib/cardmenu";
import { expandTrailer } from "./expandedTrailer";
import { autoplayTrailerUrl } from "../lib/autoplayTrailer";
import { backendTrailerVideoUrl } from "../lib/trailer";
import { nativePlaybackOwned } from "../lib/desktop";
import { canAdjustVolume, readPlayerVolume, remoteSound, VOL_KEY } from "../lib/playerVolume";
import { soundAt, soundLimit, soundSession, soundSettings } from "../lib/nightSound";
import { viewerLocal } from "../lib/viewerLocal";
import { type Settings, getSettings, onBrowserPermissionsChange, onSettingsChange, updateSettings } from "../lib/settings";
import type { MetaItem } from "../lib/types";
import { onSessionAuthority } from "../lib/vault";

// A missing first-run volume is ordinary. An unreadable mute must fail silent.
function previewVolume() {
  try {
    const raw = localStorage.getItem(VOL_KEY);
    if (raw === null) return {};
    const saved = readPlayerVolume(raw);
    if (!saved || typeof saved !== "object" || Array.isArray(saved) ||
        (saved.muted !== undefined && typeof saved.muted !== "boolean") ||
        (saved.volume !== undefined && !Number.isFinite(saved.volume))) return null;
    return saved;
  } catch { return null; }
}

function hasAudio(clip: HTMLVideoElement) {
  const media = clip as HTMLVideoElement & { mozHasAudio?: boolean; audioTracks?: { length: number } };
  return media.mozHasAudio !== false && media.audioTracks?.length !== 0;
}

function framePreview(clip: HTMLVideoElement) {
  const { trailerFraming, trailerFocus } = getSettings();
  const position = trailerFocus === "left" || trailerFocus === "right" ? trailerFocus + " center" : "center " + trailerFocus;
  clip.setAttribute("data-framing", trailerFraming);
  clip.style.objectPosition = trailerFraming === "fit" ? "center" : position;
  clip.style.transformOrigin = position;
}

const remoteFocus = () => document.documentElement.classList.contains("tv") ||
  document.documentElement.classList.contains("controller-focus");

const choosing = () => !!(document.getElementById("card-menu") || document.getElementById("card-trailer-status"));
function covered(host: HTMLElement) {
  const detail = document.getElementById("detail-host");
  const inDetail = !!detail?.contains(host);
  return choosing() || !!detail?.classList.contains("active") !== inDetail ||
    (inDetail && !!detail?.querySelector(".trailer-overlay, dialog[open], [aria-modal=true]:not([hidden])")) ||
    document.getElementById("player")?.getAttribute("aria-hidden") === "false" ||
    !!document.getElementById("discover-preview") || !!document.getElementById("source-badge-chooser");
}

/** The painted hero and the focused poster share one preview. Neither records watch progress. */
export function previewFeatured(host: HTMLElement, item: MetaItem, current: () => boolean, onFinished?: () => void): () => void {
  if (typeof IntersectionObserver === "undefined") return () => {};
  const surface = host.closest<HTMLElement>(".board, .discover");
  let stop: (() => void) | undefined;
  let disposed = false;
  let suspended = false;
  let finished = false;
  const motion = window.matchMedia("(prefers-reduced-motion: reduce)");
  const blocked = () => suspended || document.hidden || document.hasFocus?.() === false || motion.matches ||
    covered(host) || !!document.pictureInPictureElement || nativePlaybackOwned();
  const target = (node: EventTarget | null) => (node as HTMLElement | null)?.closest?.<HTMLElement>("a.poster");
  const focused = remoteFocus() && surface?.contains(document.activeElement) ? target(document.activeElement) : null;
  let poster = focused ?? undefined;
  let selection: ReturnType<typeof captureTrailerCard>;
  let backdrop: HTMLElement | undefined;
  let pointing = false;
  const clear = () => {
    stop = undefined;
    host.classList.remove("preview-on-poster");
    backdrop?.remove();
    backdrop = undefined;
  };
  const release = () => {
    const old = stop;
    clear();
    old?.();
  };
  // A late media event must never retire a newer poster. A completed or rejected
  // clip stays finished until the viewer actually changes the selection.
  const retired = (owner: () => void, terminal: boolean) => {
    if (owner !== stop) return;
    finished = terminal;
    if (terminal) onFinished?.();
    // Preserve the selection across carousel ticks, without leaving a backdrop behind.
    if (terminal && poster) host.classList.add("preview-settled-on-poster");
    clear();
    // Reobserve a suspended selection when scrolling back without another focus event.
    if (!terminal) queueMicrotask(restore);
  };
  const restore = () => {
    if (disposed || finished || stop || blocked() || !host.isConnected || !current() || networkUse().pauseTrailers) return;
    const prefs = getSettings("permissions");
    if (stop || prefs.autoplayTrailers !== true || prefs.trailerAutoplayAllowed !== true ||
        prefs.performance === "reduced") return;
    if (!poster) {
      stop = mountPreview(host, item, current, prefs, retired);
      return;
    }
    // Keep the original viewer and route checks across a temporary suspension.
    const card = selection ??= captureTrailerCard(poster);
    if (!card || !surface?.contains(poster)) return;
    const anchor = poster;
    const owns = () => poster === anchor && (pointing ? document.activeElement === document.body : document.activeElement === anchor) &&
      host.isConnected && surface.contains(anchor) && current() && card.current();
    if (!owns()) return;
    // The carousel may be scrolled completely offscreen. Keep the same poster and its
    // focus ring in place while the actual visible card owns a single decorative layer.
    host.classList.add("preview-on-poster");
    backdrop = document.createElement("div");
    backdrop.className = "featured featured-poster-preview";
    backdrop.setAttribute("aria-hidden", "true");
    document.body.appendChild(backdrop);
    stop = mountPreview(backdrop, card.item, owns, prefs, retired, anchor);
  };
  const select = (anchor?: HTMLElement, mouse = false) => {
    if (poster === anchor && (!anchor || pointing === mouse)) return restore();
    release();
    finished = false;
    host.classList.remove("preview-settled-on-poster");
    poster = anchor;
    selection = undefined;
    pointing = mouse;
    restore();
  };
  const focus = (event: FocusEvent) => {
    select(remoteFocus() ? target(event.target) ?? undefined : undefined);
  };
  const blur = (event: FocusEvent) => {
    if (pointing || !poster || poster !== target(event.target) || blocked()) return;
    const next = target(event.relatedTarget);
    // The following focusin seats the new card. Do not remount the hero between arrow presses.
    if (!next || !surface?.contains(next)) select();
  };
  const pointer = (event: PointerEvent) => {
    if (event.pointerType !== "mouse" || event.buttons || document.activeElement !== document.body) return;
    const card = target(event.target);
    if (card && card !== target(event.relatedTarget)) select(card, true);
  };
  const leave = (event: PointerEvent) => {
    if (pointing && poster && poster === target(event.target) && poster !== target(event.relatedTarget)) select();
  };
  surface?.addEventListener("focusin", focus);
  surface?.addEventListener("focusout", blur);
  surface?.addEventListener("pointerover", pointer);
  surface?.addEventListener("pointerout", leave);
  // These listeners belong to the selection, not its disposable player. They
  // must still see Back or a returning window when no video remains mounted.
  const refresh = () => { if (blocked()) release(); else restore(); };
  const suspend = (event: Event) => {
    // Focusing the cross-origin player blurs the parent window too.
    if (event.type === "blur" && document.hasFocus?.() && document.activeElement &&
        document.activeElement === host.querySelector("#featured-expanded .trailer-frame")) return;
    suspended = true;
    release();
  };
  const resume = () => { suspended = false; refresh(); };
  let wasCovered = covered(host);
  const overlay = typeof MutationObserver !== "undefined" ? new MutationObserver(() => {
    const next = covered(host);
    if (wasCovered === next) return;
    wasCovered = next;
    refresh();
  }) : undefined;
  const player = document.getElementById("player");
  const slot = document.getElementById("discover-preview-slot");
  const detail = document.getElementById("detail-host");
  if (player) overlay?.observe(player, { attributes: true, attributeFilter: ["aria-hidden"] });
  if (slot) overlay?.observe(slot, { childList: true });
  if (detail) overlay?.observe(detail, { attributes: true, attributeFilter: ["class"], childList: detail.contains(host) });
  overlay?.observe(document.body, { childList: true });
  const offPermissions = onBrowserPermissionsChange(next => {
    if (next.autoplayTrailers !== true || next.trailerAutoplayAllowed !== true) release();
    else restore();
  });
  restore();
  const off = watchNetworkUse(next => {
    // An explicitly expanded trailer belongs to the viewer until they go back.
    if (!next.pauseTrailers) restore();
    else if (!host.classList.contains("preview-expanded")) release();
  });
  // Keep the owner until disposal even when a constrained host has no mounted preview.
  const offOwner = onSessionAuthority(dispose);
  window.addEventListener("vortx:profile-changed", dispose);
  window.addEventListener("vortx:addons-changed", dispose);
  document.addEventListener("visibilitychange", refresh);
  window.addEventListener("pagehide", suspend);
  window.addEventListener("blur", suspend);
  window.addEventListener("pageshow", resume);
  window.addEventListener("focus", resume);
  motion.addEventListener?.("change", refresh);
  function dispose() {
    disposed = true;
    host.classList.remove("preview-settled-on-poster");
    overlay?.disconnect();
    offPermissions();
    offOwner();
    off();
    document.removeEventListener("visibilitychange", refresh);
    window.removeEventListener("pagehide", suspend);
    window.removeEventListener("blur", suspend);
    window.removeEventListener("pageshow", resume);
    window.removeEventListener("focus", resume);
    motion.removeEventListener?.("change", refresh);
    window.removeEventListener("vortx:profile-changed", dispose);
    window.removeEventListener("vortx:addons-changed", dispose);
    surface?.removeEventListener("focusin", focus);
    surface?.removeEventListener("focusout", blur);
    surface?.removeEventListener("pointerover", pointer);
    surface?.removeEventListener("pointerout", leave);
    release();
  }
  return dispose;
}

function mountPreview(host: HTMLElement, item: MetaItem, current: () => boolean, prefs: Settings,
  retired: (owner: () => void, terminal: boolean) => void, anchor = host): () => void {
  const motion = window.matchMedia("(prefers-reduced-motion: reduce)");

  const request = new AbortController();
  const player = document.getElementById("player");
  const detail = document.getElementById("detail-host");
  const visible = () => getSettings("permissions").trailerAutoplayAllowed === true && !request.signal.aborted &&
    host.isConnected && !anchor.closest('[hidden], [inert], [aria-hidden="true"]') && !document.hidden &&
    document.hasFocus?.() !== false && !covered(host) && !motion.matches &&
    !document.pictureInPictureElement && !nativePlaybackOwned() && current();
  let timer: number | undefined;
  let video: HTMLVideoElement | undefined;
  const volumeOwner = viewerLocal("night-sound");
  const sound = soundSession(volumeOwner, () => { if (video) lowerVolume(video); });
  let mute: HTMLButtonElement | undefined;
  let expand: HTMLButtonElement | undefined;
  let layer: HTMLElement | undefined;
  let expanded: ReturnType<typeof expandTrailer> | undefined;
  let releaseOverlay: (() => void) | undefined;
  let wakePreview: (() => void) | undefined;
  let soundAllowed = prefs.trailerAutoplaySound === true;
  let mostlyVisible = false;
  const observer = new IntersectionObserver(entries => {
    for (const entry of entries) {
      mostlyVisible = entry.isIntersecting && entry.intersectionRatio >= 0.5;
      if (!mostlyVisible) wakePreview?.();
      if (!entry.isIntersecting || entry.intersectionRatio < 0.25) {
        if (timer !== undefined) retire(false);
      } else if (timer === undefined && visible()) {
        host.classList.add("preview-pending");
        timer = window.setTimeout(() => void start(), prefs.trailerDelay * 1000 || (anchor === host ? 500 : 900));
      }
    }
  }, { threshold: [0.25, 0.5] });
  const check = () => { if (!visible()) retire(false); };
  const ownership = typeof MutationObserver !== "undefined" ? new MutationObserver(check) : undefined;
  ownership?.observe(anchor, { attributes: true, attributeFilter: ["hidden", "aria-hidden", "inert", "href"] });
  const offSettings = onSettingsChange(next => {
    if (video) framePreview(video);
    if (next.performance === "reduced" || next.trailerDelay !== prefs.trailerDelay ||
        next.trailerAutoplayOrder !== prefs.trailerAutoplayOrder || next.trailerAutoplayTeasersOnly !== prefs.trailerAutoplayTeasersOnly ||
        next.trailerLanguage !== prefs.trailerLanguage || next.audioLang !== prefs.audioLang || next.tmdbKey !== prefs.tmdbKey) stop();
  });
  const offPermissions = onBrowserPermissionsChange(next => {
    if (next.trailerAutoplaySound !== true) silence();
  });

  function silence() {
    soundAllowed = false;
    if (video) video.muted = true;
    mute?.remove();
    expanded?.refreshSound();
    wakePreview?.();
  }

  // A moving preview keeps its place through the end. Never request fullscreen, create
  // a second player or consume the input that brings the catalogue back.
  function followPreview(clip: HTMLVideoElement) {
    // Older TV browsers do not support a parent selector. Raise only this
    // Details surface above the navigation while its own clip fills the screen.
    const idleOverlay = detail?.contains(host) ? detail : undefined;
    const contrast = window.matchMedia("(prefers-contrast: more), (forced-colors: active), (prefers-reduced-transparency: reduce)");
    const inputs = ["pointerdown", "pointermove", "touchstart", "touchmove", "wheel", "scroll", "keydown", "focusin", "focusout", "input", "click"];
    const interruptions = ["pause", "waiting", "seeking", "stalled"];
    let retired = false;
    let playing = true;
    let audible = false;
    let idle: number | undefined;
    const advancing = () => playing && !clip.paused && !clip.ended && !clip.seeking && clip.readyState >= 3;
    const canHide = () => {
      const active = document.activeElement;
      // TV navigation automatically seats focus on Play. Ordinary keyboard and accessibility
      // focus must stay visible, including while editing a field on Discover.
      return (!active || active === document.body || (remoteFocus() && active.matches("a.poster, .featured-actions a, .hero-actions .btn-primary"))) &&
        !contrast.matches && mostlyVisible && !choosing() && document.hasFocus?.() !== false &&
        !host.classList.contains("is-swapping");
    };
    // The browser can pause on an attempted unmute. Never retry play or persist the temporary mute.
    const expand = () => {
      host.classList.add("preview-idle");
      idleOverlay?.classList.add("detail-preview-idle");
      if (!soundAllowed || !hasAudio(clip) || getSettings("permissions").trailerAutoplaySound !== true) return;
      const saved = previewVolume();
      if (!saved || saved.muted === true || saved.volume === 0) return silence();
      lowerVolume(clip, saved?.volume);
      if (!soundAllowed || clip.volume <= 0 || !advancing() || !visible()) return;
      audible = true;
      try { clip.muted = false; } catch { return silence(); }
      if (clip.muted || !advancing()) silence();
    };

    // A replayed media event may wake the catalogue but cannot extend this deadline.
    const picture = trailerPicture(clip);
    let observed = clip.currentTime;
    let interruptedAt = observed;
    const verifyProgress = () => {
      if (retired) return;
      if (!visible()) return retire(false);
      if (!picture.movingSince(observed)) return stop();
      observed = clip.currentTime;
      timer = window.setTimeout(verifyProgress, 10000);
    };
    window.clearTimeout(timer);
    timer = window.setTimeout(verifyProgress, 10000);
    const wake = () => {
      window.clearTimeout(idle);
      host.classList.remove("preview-idle");
      idleOverlay?.classList.remove("detail-preview-idle");
      audible = false;
      if (!clip.muted) clip.muted = true;
      if (!advancing() || contrast.matches || request.signal.aborted) return;
      const before = clip.currentTime;
      idle = window.setTimeout(() => {
        if (!retired && advancing() && canHide() && visible() && picture.movingSince(before)) expand();
      }, 5000);
    };
    wakePreview = wake;
    const sync = () => {
      host.classList.toggle("preview-playing", advancing());
      wake();
    };
    const interrupt = () => { interruptedAt = clip.currentTime; playing = false; sync(); };
    const resume = () => { playing = true; sync(); };
    const volume = () => {
      if (audible) lowerVolume(clip);
      if (audible && (clip.muted || clip.volume <= 0)) silence();
      else if (!audible && !clip.muted) clip.muted = true;
    };
    // A network stall can recover without a second 'playing' event when buffered data never ran out.
    const progress = () => {
      if (!playing && !clip.paused && !clip.seeking && clip.readyState >= 3 && clip.currentTime > interruptedAt) resume();
    };
    for (const type of inputs) document.addEventListener(type, wake, { capture: true, passive: true });
    for (const type of interruptions) clip.addEventListener(type, interrupt);
    clip.addEventListener("playing", resume);
    clip.addEventListener("timeupdate", progress);
    clip.addEventListener("volumechange", volume);
    contrast.addEventListener?.("change", wake);
    window.addEventListener("keydown", wake, true); // TV navigation may claim the event at document capture.
    window.addEventListener("vortx:controller-input", wake);
    window.addEventListener("blur", wake);
    window.addEventListener("focus", wake);
    sync();
    return () => {
      retired = true;
      picture.dispose();
      wakePreview = undefined;
      window.clearTimeout(idle);
      for (const type of inputs) document.removeEventListener(type, wake, true);
      for (const type of interruptions) clip.removeEventListener(type, interrupt);
      clip.removeEventListener("playing", resume);
      clip.removeEventListener("timeupdate", progress);
      clip.removeEventListener("volumechange", volume);
      contrast.removeEventListener?.("change", wake);
      window.removeEventListener("keydown", wake, true);
      window.removeEventListener("vortx:controller-input", wake);
      window.removeEventListener("blur", wake);
      window.removeEventListener("focus", wake);
      host.classList.remove("preview-playing", "preview-idle");
      idleOverlay?.classList.remove("detail-preview-idle");
    };
  }

  function lowerVolume(clip: HTMLVideoElement, level?: number) {
    if (remoteSound(clip)) return silence();
    const limit = Math.min(soundLimit(sound.state()), Number.isFinite(level) ? Math.max(0, level!) : 1);
    if (clip.volume <= limit) return;
    try { clip.volume = limit; } catch { silence(); }
    if (clip.volume > limit) silence(); // Some devices silently ignore media volume changes.
  }

  function storageChanged(event: StorageEvent) {
    if (event.storageArea && event.storageArea !== localStorage) return;
    if (video && (event.key === VOL_KEY || event.key === null)) {
      // Only reduce sound on this clip. A later increase or unmute applies to the next preview.
      const saved = readPlayerVolume(event.key === null ? null : event.newValue);
      if (!saved || saved.muted === true || saved.volume === 0) silence();
      lowerVolume(video, saved?.volume);
    }
    check();
  }

  window.addEventListener("storage", storageChanged);
  observer.observe(anchor);

  function stop() { retire(true); }
  function retire(terminal: boolean) {
    if (request.signal.aborted) return;
    request.abort();
    window.clearTimeout(timer);
    observer.disconnect();
    ownership?.disconnect();
    sound.dispose();
    offSettings();
    offPermissions();
    window.removeEventListener("storage", storageChanged);
    const restore = (expanded && layer?.contains(document.activeElement)) || document.activeElement === expand;
    expanded?.dispose();
    expanded = undefined;
    releaseOverlay?.();
    host.classList.remove("preview-expanded", "preview-pending");
    expand?.remove();
    silence();
    if (video) {
      video.pause();
      video.removeAttribute("src");
      video.load();
      video.remove();
    }
    layer?.remove();
    retired(stop, terminal);
    if (restore && !document.hidden && !host.hidden && current() && player?.getAttribute("aria-hidden") !== "false" &&
        !detail?.classList.contains("active") && !document.getElementById("discover-preview") && !choosing()) {
      host.querySelector<HTMLAnchorElement>(".featured-actions a")?.focus({ preventScroll: true });
    }
  }

  function failed() {
    const announce = expanded && visible();
    stop();
    if (announce) {
      const message = document.createElement("span");
      message.setAttribute("role", "status");
      message.textContent = "Trailer unavailable.";
      host.querySelector(".featured-actions")?.appendChild(message);
    }
  }

  function offerExpansion(container: HTMLElement, clip: HTMLVideoElement, url: string) {
    const source = clip.currentSrc;
    const sameSource = () => visible() && clip.isConnected &&
      (expanded?.embedded || (clip.src === url && clip.currentSrc === source && !clip.ended));
    const canHear = () => {
      if (!soundAllowed || (!expanded?.embedded && !hasAudio(clip)) ||
          getSettings("permissions").trailerAutoplaySound !== true || clip.volume <= 0) return false;
      const saved = previewVolume();
      if (!saved || saved.muted === true || saved.volume === 0) return false;
      return saved.volume === undefined || clip.volume <= saved.volume;
    };
    const mayTransferSound = () => {
      // Read again at failure. A storage notice or the next scheduled sound change can still be queued.
      const saved = previewVolume(), settings = soundSettings(volumeOwner);
      return !!saved && !saved.muted && (saved.volume ?? 1) === 1 && !!settings &&
        soundLimit(soundAt(settings.value, sound.choice())) === 1 && canAdjustVolume() && canHear();
    };
    const button = expand = document.createElement("button");
    button.type = "button";
    button.className = "chip";
    button.textContent = "Expand trailer";
    button.setAttribute("data-expand-trailer", "");
    button.setAttribute("aria-haspopup", "dialog");
    const back = () => {
      if (!expanded) return;
      if (expanded.embedded || networkUse().pauseTrailers || !sameSource() || clip.paused) return stop();
      expanded.dispose();
      expanded = undefined;
      host.classList.remove("preview-expanded");
      clip.muted = true;
      releaseOverlay = followPreview(clip);
      button.focus({ preventScroll: true });
    };
    button.addEventListener("click", () => {
      if (expanded || request.signal.aborted) return;
      if (!sameSource() || clip.paused || clip.seeking || clip.readyState < 2) return stop();
      window.clearTimeout(timer);
      releaseOverlay?.();
      releaseOverlay = undefined;
      host.classList.add("preview-expanded");
      // A language/title selection does not identify the cut. Only a fixed video key
      // with the same loaded source can carry its position to the official iframe.
      const key = url.slice(-11);
      const exact = source === url && validTrailerID(key) && url === backendTrailerVideoUrl(key);
      expanded = expandTrailer(container, clip, item.name, sameSource, canHear, back, failed,
        exact ? { id: key, allowed: mayTransferSound } : undefined);
    });
    host.querySelector(".featured-actions")?.appendChild(button);
  }

  async function start() {
    if (networkUse().pauseTrailers || !visible()) return retire(false);
    timer = window.setTimeout(stop, 10000);
    try {
      const url = await autoplayTrailerUrl(item, prefs, request.signal, visible);
      if (networkUse().pauseTrailers || !visible()) return retire(false);
      if (!url) return stop();
      const clip = video = document.createElement("video");
      clip.className = "featured-trailer";
      framePreview(clip);
      clip.setAttribute("aria-hidden", "true");
      clip.playsInline = true;
      clip.disablePictureInPicture = true;
      clip.addEventListener("error", () => {
        if (!expanded?.recover()) failed();
      }, { once: true });
      clip.addEventListener("ended", () => { if (!expanded?.embedded) stop(); }, { once: true });
      const saved = previewVolume();
      clip.muted = true;
      if (getSettings("permissions").trailerAutoplaySound !== true || !saved || saved.muted === true || saved.volume === 0) silence();
      lowerVolume(clip, saved?.volume);
      const container = layer = document.createElement("div");
      container.className = "featured-media";
      container.appendChild(clip);
      host.insertBefore(container, host.querySelector(".featured-scrim"));
      clip.src = url;
      await clip.play();
      // Some TV implementations settle play() after the surface already paused and detached it.
      if (request.signal.aborted) { clip.pause(); return; }
      if (!visible()) return retire(false);
      host.classList.remove("preview-pending");
      clip.classList.add("playing");
      releaseOverlay = followPreview(clip);
      if (anchor !== host || detail?.contains(host)) return; // Posters and Details already have a manual trailer action.
      if (soundAllowed && hasAudio(clip) && clip.volume > 0) {
        mute = document.createElement("button");
        mute.type = "button";
        mute.className = "chip";
        mute.setAttribute("data-mute-previews", "");
        mute.textContent = "Mute previews";
        mute.addEventListener("click", () => {
          host.querySelector<HTMLAnchorElement>(".featured-actions a")?.focus();
          updateSettings({ trailerAutoplaySound: false });
        });
        host.querySelector(".featured-actions")?.appendChild(mute);
      }
      offerExpansion(container, clip, url);
    } catch { stop(); }
  }
  return stop;
}
