import { httpUrl } from "./dom";
import { getSettings } from "./settings";

type Power = EventTarget & { charging: boolean };

/** One optional system signal for decoration only. No polling, battery level or stored readings. */
export function observeBrowsePower(root: HTMLElement, read = (navigator as Navigator & {
  getBattery?: () => Promise<Power>;
}).getBattery?.bind(navigator)) {
  let retired = false;
  let battery: Power | undefined;
  const paint = () => {
    if (retired) return;
    if (battery?.charging === false) root.setAttribute("data-discharging", "true");
    else root.removeAttribute("data-discharging");
  };
  if (read) void (async () => {
    try {
      const power = await read();
      if (retired) return;
      battery = power;
      battery.addEventListener?.("chargingchange", paint);
      paint();
    } catch { /* Embedded browsers can omit or deny the battery API. */ }
  })();
  return () => {
    retired = true;
    battery?.removeEventListener?.("chargingchange", paint);
    root.removeAttribute("data-discharging");
  };
}

/** Use stable widths only on known, unsigned artwork paths. Never proxy or upscale an image. */
export function browseArtwork(raw: string | undefined, backdrop = false): string {
  const url = httpUrl(raw);
  if (!url) return "";
  const width = typeof window === "undefined" ? 0 :
    Math.max(window.innerWidth || 0, window.innerHeight || 0) * (window.devicePixelRatio || 1);
  const small = width > 0 && width <= 1280;
  if (!small && !getSettings().lightweightBrowsing) return url;
  const match = /^https:\/\/image\.tmdb\.org\/t\/p\/(original|w\d+)\/([a-zA-Z0-9_-]+\.(?:jpg|png|webp))$/.exec(url);
  if (match) {
    const cap = backdrop ? (width > 0 && width <= 780 ? 780 : 1280) : small ? 185 : 342;
    if (match[1] === "original" || Number(match[1].slice(1)) > cap) {
      return "https://image.tmdb.org/t/p/w" + cap + "/" + match[2];
    }
  }
  if (/^https:\/\/images\.metahub\.space\/poster\/big\/tt\d{7,10}\/img$/.test(url)) return url.replace("/big/", "/medium/");
  return url;
}

/** A single queue per catalogue. Keep the cards, names and D-pad targets available immediately.
 *  Images which pass through the viewport during a scroll never get a source assigned. */
export function catalogueArtwork(current: () => boolean) {
  if (!getSettings().lightweightBrowsing || typeof IntersectionObserver === "undefined") return;
  const visible = new Set<HTMLImageElement>();
  let timer: number | undefined;
  let retired = false;
  function dispose() {
    retired = true;
    window.clearTimeout(timer);
    observer.disconnect();
    visible.clear();
    document.removeEventListener("scroll", settle, true);
    document.removeEventListener("visibilitychange", settle);
  }
  function drain() {
    timer = undefined;
    if (retired || document.hidden) return;
    if (!current()) return dispose();
    let started = 0;
    for (const image of visible) {
      visible.delete(image);
      if (!image.isConnected) { observer.unobserve(image); continue; }
      if (image.closest('[hidden], [inert], [aria-hidden="true"]')) continue;
      observer.unobserve(image);
      const url = httpUrl(image.getAttribute("data-poster-src") ?? "");
      if (!url) continue;
      image.removeAttribute("data-poster-src");
      image.setAttribute("src", url);
      if (++started === 4) break;
    }
    if (visible.size) timer = window.setTimeout(drain, 48);
  }
  function settle() {
    window.clearTimeout(timer);
    timer = undefined;
    if (!retired && !document.hidden && visible.size) timer = window.setTimeout(drain, 120);
  }
  const observer = new IntersectionObserver(entries => {
    if (retired) return;
    for (const entry of entries) {
      const image = entry.target as HTMLImageElement;
      if (!image.isConnected) { visible.delete(image); observer.unobserve(image); continue; }
      if (entry.isIntersecting && image.hasAttribute("data-poster-src")) visible.add(image);
      else visible.delete(image);
    }
    if (timer === undefined) settle();
  });
  document.addEventListener("scroll", settle, { capture: true, passive: true });
  document.addEventListener("visibilitychange", settle);
  return {
    track(card: HTMLElement) {
      const image = card.querySelector("img[data-poster-src]");
      if (image && !retired) observer.observe(image);
    },
    dispose,
  };
}
