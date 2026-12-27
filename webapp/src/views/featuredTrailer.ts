import { autoplayTrailerUrl } from "../lib/autoplayTrailer";
import { nativePlaybackOwned } from "../lib/desktop";
import { readPlayerVolume, VOL_KEY } from "../lib/playerVolume";
import { getSettings, onBrowserPermissionsChange, onSettingsChange, updateSettings } from "../lib/settings";
import type { MetaItem } from "../lib/types";
import { onSessionAuthority } from "../lib/vault";

/** Each painted hero owns one short, inline preview. It never opens the full player or writes watch progress. */
export function previewFeatured(host: HTMLElement, item: MetaItem, current: () => boolean): () => void {
  const prefs = getSettings("permissions");
  if (prefs.autoplayTrailers !== true || prefs.trailerAutoplayAllowed !== true ||
      prefs.performance === "reduced" || typeof IntersectionObserver === "undefined" || !current()) return () => {};
  const motion = window.matchMedia("(prefers-reduced-motion: reduce)");
  if (motion.matches) return () => {};

  const request = new AbortController();
  const player = document.getElementById("player");
  const slot = document.getElementById("discover-preview-slot");
  const visible = () => getSettings("permissions").trailerAutoplayAllowed === true && !request.signal.aborted &&
    host.isConnected && !host.hidden && !document.hidden &&
    !motion.matches && !document.pictureInPictureElement && !nativePlaybackOwned() &&
    player?.getAttribute("aria-hidden") !== "false" && !document.getElementById("discover-preview") && current();
  let timer: number | undefined;
  let video: HTMLVideoElement | undefined;
  let mute: HTMLButtonElement | undefined;
  let releaseOverlay: (() => void) | undefined;
  const observer = new IntersectionObserver(entries => {
    for (const entry of entries) {
      if (!entry.isIntersecting || entry.intersectionRatio < 0.25) {
        if (timer !== undefined) stop();
      } else if (timer === undefined && visible()) {
        timer = window.setTimeout(() => void start(), 500);
      }
    }
  }, { threshold: 0.25 });
  const check = () => { if (!visible()) stop(); };
  const overlay = typeof MutationObserver !== "undefined" ? new MutationObserver(check) : undefined;
  if (player) overlay?.observe(player, { attributes: true, attributeFilter: ["aria-hidden"] });
  if (slot) overlay?.observe(slot, { childList: true });
  const offOwner = onSessionAuthority(stop);
  const offSettings = onSettingsChange(next => {
    if (next.performance === "reduced" ||
        next.trailerAutoplayOrder !== prefs.trailerAutoplayOrder || next.trailerAutoplayTeasersOnly !== prefs.trailerAutoplayTeasersOnly ||
        next.trailerLanguage !== prefs.trailerLanguage || next.audioLang !== prefs.audioLang || next.tmdbKey !== prefs.tmdbKey) stop();
  });
  const offPermissions = onBrowserPermissionsChange(next => {
    if (next.autoplayTrailers !== true || next.trailerAutoplayAllowed !== true) return stop();
    if (next.trailerAutoplaySound !== true) silence();
  });

  function silence() {
    if (video) video.muted = true;
    mute?.remove();
    releaseOverlay?.();
    releaseOverlay = undefined;
  }

  // A successful audible start owns this slot until playback stops or the viewer moves on.
  // Only the text and scrim recede. No input is consumed, including the gesture that wakes them.
  function followAudiblePreview(clip: HTMLVideoElement) {
    const contrast = window.matchMedia("(prefers-contrast: more), (forced-colors: active), (prefers-reduced-transparency: reduce)");
    const inputs = ["pointerdown", "pointermove", "touchstart", "touchmove", "wheel", "scroll", "keydown", "focusin", "focusout", "input", "click"];
    const interruptions = ["pause", "waiting", "seeking", "stalled"];
    let playing = true;
    let idle: number | undefined;
    // Track inspection is optional in browsers. Respect a known video-only result.
    const media = clip as HTMLVideoElement & { mozHasAudio?: boolean; audioTracks?: { length: number } };
    const hasSound = () => !clip.muted && clip.volume > 0 &&
      media.mozHasAudio !== false && media.audioTracks?.length !== 0;
    const audible = () => playing && !clip.paused && !clip.ended && !clip.seeking && hasSound();
    // play() can succeed while the first frame or a later frame is stuck. Neither a DOM event
    // nor a gesture renews this deadline. Only a moving media clock can keep the slot occupied.
    let observed = clip.currentTime;
    let interruptedAt = observed;
    const verifyProgress = () => {
      if (!hasSound() || !visible() || !(clip.currentTime > observed)) return stop();
      observed = clip.currentTime;
      timer = window.setTimeout(verifyProgress, 10000);
    };
    window.clearTimeout(timer);
    timer = window.setTimeout(verifyProgress, 10000);
    const wake = () => {
      window.clearTimeout(idle);
      host.classList.remove("preview-idle");
      if (!audible() || contrast.matches) return;
      const before = clip.currentTime;
      idle = window.setTimeout(() => {
        if (audible() && visible() && !contrast.matches && !host.contains(document.activeElement) &&
            document.hasFocus?.() !== false && clip.readyState >= 3 && clip.currentTime > before) {
          host.classList.add("preview-idle");
        }
      }, 5000);
    };
    const sync = () => {
      host.classList.toggle("preview-audible", audible());
      wake();
    };
    const interrupt = () => { interruptedAt = clip.currentTime; playing = false; sync(); };
    const resume = () => { playing = true; sync(); };
    // A network stall can recover without a second 'playing' event when buffered data never ran out.
    const progress = () => {
      if (!playing && !clip.paused && !clip.seeking && clip.readyState >= 3 && clip.currentTime > interruptedAt) resume();
    };
    for (const type of inputs) document.addEventListener(type, wake, { capture: true, passive: true });
    for (const type of interruptions) clip.addEventListener(type, interrupt);
    clip.addEventListener("playing", resume);
    clip.addEventListener("timeupdate", progress);
    clip.addEventListener("volumechange", sync);
    contrast.addEventListener?.("change", wake);
    window.addEventListener("blur", wake);
    window.addEventListener("focus", wake);
    sync();
    return () => {
      window.clearTimeout(idle);
      for (const type of inputs) document.removeEventListener(type, wake, true);
      for (const type of interruptions) clip.removeEventListener(type, interrupt);
      clip.removeEventListener("playing", resume);
      clip.removeEventListener("timeupdate", progress);
      clip.removeEventListener("volumechange", sync);
      contrast.removeEventListener?.("change", wake);
      window.removeEventListener("blur", wake);
      window.removeEventListener("focus", wake);
      host.classList.remove("preview-audible", "preview-idle");
      if (!request.signal.aborted) {
        window.clearTimeout(timer);
        timer = window.setTimeout(stop, 10000);
      }
    };
  }

  function lowerVolume(clip: HTMLVideoElement, level?: number) {
    if (typeof level !== "number" || !Number.isFinite(level)) return;
    const limit = Math.max(0, Math.min(1, level));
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

  document.addEventListener("visibilitychange", check);
  window.addEventListener("pagehide", stop);
  window.addEventListener("vortx:profile-changed", stop);
  window.addEventListener("vortx:addons-changed", stop);
  window.addEventListener("storage", storageChanged);
  motion.addEventListener?.("change", check);
  observer.observe(host);

  function stop() {
    if (request.signal.aborted) return;
    request.abort();
    window.clearTimeout(timer);
    observer.disconnect();
    overlay?.disconnect();
    offOwner();
    offSettings();
    offPermissions();
    document.removeEventListener("visibilitychange", check);
    window.removeEventListener("pagehide", stop);
    window.removeEventListener("vortx:profile-changed", stop);
    window.removeEventListener("vortx:addons-changed", stop);
    window.removeEventListener("storage", storageChanged);
    motion.removeEventListener?.("change", check);
    silence();
    if (video) {
      video.pause();
      video.removeAttribute("src");
      video.load();
      video.remove();
    }
  }

  async function start() {
    if (!visible()) return stop();
    timer = window.setTimeout(stop, 10000);
    try {
      const url = await autoplayTrailerUrl(item, prefs, request.signal, visible);
      if (!url || !visible()) return stop();
      const clip = video = document.createElement("video");
      clip.className = "featured-trailer";
      clip.setAttribute("aria-hidden", "true");
      clip.playsInline = true;
      clip.disablePictureInPicture = true;
      clip.addEventListener("error", stop, { once: true });
      clip.addEventListener("ended", stop, { once: true });
      const saved = readPlayerVolume();
      clip.muted = getSettings("permissions").trailerAutoplaySound !== true || saved?.muted === true || saved?.volume === 0;
      lowerVolume(clip, saved?.volume);
      host.insertBefore(clip, host.querySelector(".featured-scrim"));
      clip.src = url;
      try {
        await clip.play();
      } catch (error) {
        if (clip.muted || (error as Error)?.name !== "NotAllowedError" || !visible()) return stop();
        clip.muted = true;
        await clip.play();
      }
      if (!visible()) return stop();
      clip.classList.add("playing");
      if (!clip.muted && clip.volume > 0) {
        releaseOverlay = followAudiblePreview(clip);
        mute = document.createElement("button");
        mute.type = "button";
        mute.className = "chip";
        mute.textContent = "Mute previews";
        mute.addEventListener("click", () => {
          host.querySelector<HTMLAnchorElement>(".featured-actions a")?.focus();
          updateSettings({ trailerAutoplaySound: false });
        });
        host.querySelector(".featured-actions")?.appendChild(mute);
      }
    } catch { stop(); }
  }
  return stop;
}
