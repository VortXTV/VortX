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
