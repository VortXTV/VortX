import { networkUse, watchNetworkUse } from "./networkUse";
import { posterCurrent } from "./posterOwner";
import { CINEMETA_URL, fetchMeta, supportsResource } from "./addon";
import { addonOrder, captureMetadataScope } from "./addonOrder";
import { getSettings, onSettingsChange } from "./settings";
import { isMobileBrowser } from "./streamRanking";
import { captureSourceChecks, sourcePreferences } from "./sourcePreferences";
import { allowsFocusMetadata, captureProgressAdmission } from "./store";
import { onSessionAuthority } from "./vault";
import { parseRoute, type Route } from "./router";
import type { Addon, MetaItem } from "./types";

const DWELL = 800;
const LIFETIME = 15_000;
type Connection = EventTarget & { type?: string; effectiveType?: string; saveData?: boolean; metered?: boolean };
type Battery = EventTarget & { charging: boolean; level: number };
type Device = Navigator & { connection?: Connection; getBattery?: () => Promise<Battery>; userAgentData?: { mobile?: boolean } };

export interface FocusedMovie {
  id: string;
  installed: Addon[];
  provider: Addon;
  title: Promise<MetaItem | null>;
  signal: AbortSignal;
  order: ReturnType<typeof addonOrder>;
  current: () => boolean;
  cancel: () => void;
}

function available() {
  const device = navigator as Device;
  const link = device.connection;
  if (networkUse().saving || device.onLine === false || link?.saveData || link?.metered || link?.type === "cellular" || link?.type === "none" ||
      ["slow-2g", "2g", "3g"].includes(link?.effectiveType ?? "") ||
      window.matchMedia?.("(prefers-reduced-data: reduce)").matches || getSettings().performance === "reduced") return false;
  // Tablet browsers can report a desktop identity and mobile=false, even in TV layout.
  const mobile = isMobileBrowser() || device.userAgentData?.mobile || /Mobile/i.test(device.userAgent);
  if (mobile && link?.type !== "wifi" && link?.type !== "ethernet") return false;
  return !document.hidden && document.hasFocus() &&
    document.getElementById("player")?.getAttribute("aria-hidden") !== "false";
}

function visible(card: HTMLElement) {
  if (!card.isConnected || card.closest('[hidden],[inert],[aria-hidden="true"]')) return false;
  const { left, top, width, height } = card.getBoundingClientRect();
  return width > 0 && height > 0 && card.contains(document.elementFromPoint(left + width / 2, top + height / 2));
}

function measure(name: string, start: number) {
  try {
    performance.clearMeasures(name);
    performance.measure(name, { start });
  } catch { /* Older TV browsers may not support start times. */ }
}

/** One visible movie, one public metadata read. A stream manifest alone does not prove that
 *  asking for links is side-effect free. Those requests always wait for the viewer to open Detail. */
export function bindFocusLookup(installed: () => Addon[]) {
  type Interest = { card: HTMLElement; keyboard: boolean; activated: boolean; stop: () => void; scroll: () => void;
    take: (route: Route) => FocusedMovie | undefined };
  let interest: Interest | undefined;
  let taking: FocusedMovie | undefined;
  let mounted = true;
  let arrow = false;
  let enter = false;
  let pointed: HTMLElement | null = null;
  const starts: number[] = [];
  const retire = () => { interest?.stop(); interest = undefined; };
  const invalidate = () => { retire(); taking?.cancel(); taking = undefined; };
  const retireSurface = () => { mounted = false; invalidate(); };
  const poster = (target: EventTarget | null) => target instanceof HTMLElement ? target.closest<HTMLElement>("a.poster") : null;

  function pause(card: HTMLElement, keyboard: boolean) {
    retire();
    const route = parseRoute();
    if (!["home", "discover", "search", "library"].includes(route.name) || (route.name === "search" && route.bingecat)) return;
    const href = card.getAttribute("href");
    const id = /^#\/detail\/movie\/(tt(?!0+$)[0-9]{1,10})$/.exec(href ?? "")?.[1];
    if (!mounted || !id || document.getElementById("card-menu") || card.closest("[data-local-history]") || !card.hasAttribute("data-focus-movie") || !card.closest("main") ||
        !sourcePreferences().lookUpOnFocus || !available() || !allowsFocusMetadata() || !posterCurrent(card)) return;
    const list = installed();
    const first = list.find(addon => supportsResource(addon, "meta", "movie", id));
    // Never skip a higher-priority provider, send a configuration or fall back to a public site.
    if (first?.transportUrl !== CINEMETA_URL) return;
    const hints = () => (first.manifest as { behaviorHints?: { configurationRequired?: boolean; prefetch?: boolean } }).behaviorHints;
    const allowed = () => !hints()?.configurationRequired && hints()?.prefetch !== false;
    if (!allowed()) return;
    const owner = captureMetadataScope();
    const checks = captureSourceChecks(), admitted = captureProgressAdmission();
    const order = addonOrder(list, "stream");
    if (!owner || !order.bound || !order.editable || !order.addons.some(addon => supportsResource(addon, "stream", "movie", id))) return;
    const source = location.hash;
    const locales = JSON.stringify(navigator.languages);
    const controller = new AbortController();
    const cancel = () => controller.abort();
    const same = list.map((addon, i) => {
      const { transportUrl, manifest } = addon;
      const { id: provider, version } = manifest;
      return () => list[i] === addon && addon.transportUrl === transportUrl && addon.manifest === manifest &&
        manifest.id === provider && manifest.version === version;
    });
    let title: Promise<MetaItem | null> | undefined;
    let issued = 0, wall = 0;
    let adopted = false, started = false;
    let battery: Battery | undefined;
    let observer: IntersectionObserver | undefined;
    const valid = () => !controller.signal.aborted && list === installed() && owner(CINEMETA_URL) &&
      allowsFocusMetadata() && allowed() &&
      list.length === same.length && same.every(matches => matches()) &&
      list.find(addon => supportsResource(addon, "meta", "movie", id)) === first &&
      locales === JSON.stringify(navigator.languages) && admitted() && checks() && order.current() && !!order.backups?.current();
    const fresh = () => [performance.now() - issued, Date.now() - wall].every(age => age >= 0 && age < LIFETIME);
    const here = () => interest === item && available() && card.isConnected && posterCurrent(card) && card.getAttribute("href") === href &&
      !document.getElementById("card-menu") && visible(card) &&
      (!keyboard || document.activeElement === card) && (!battery || battery.charging || battery.level > 0.2);
    const current = () => valid() && (adopted || (fresh() && here() && (location.hash === source || item.activated)));
    const remove = () => {
      clearTimeout(timer);
      observer?.disconnect();
      battery?.removeEventListener?.("levelchange", power);
      battery?.removeEventListener?.("chargingchange", power);
    };
    const stop = () => { remove(); cancel(); };
    const power = () => { if (interest === item && !here()) retire(); };
    // D-pad focus precedes the TV rail's smooth scroll. Dwell starts when the new seat settles.
    const scroll = () => {
      if (keyboard && !started) {
        clearTimeout(timer);
        timer = schedule();
      } else if (!keyboard || !visible(card)) retire();
    };
    const item: Interest = { card, keyboard, activated: false, stop, scroll, take(route) {
      if (!title || !item.activated || route.name !== "detail" || route.type !== "movie" || route.id !== id ||
          href !== location.hash || !current()) return;
      adopted = true;
      remove();
      measure("vortx.focus.open", issued);
      return { id, installed: list, provider: first, title, order, signal: controller.signal, current: valid, cancel };
    } };
    interest = item;
    const begin = async () => {
      started = true;
      if (!here() || location.hash !== source || !valid()) return;
      const device = navigator as Device;
      if (device.getBattery) {
        battery = await device.getBattery();
        if (!here() || location.hash !== source || !valid()) return;
        battery.addEventListener?.("levelchange", power);
        battery.addEventListener?.("chargingchange", power);
      }
      issued = performance.now();
      wall = Date.now();
      while (starts.length && issued - starts[0] >= 30_000) starts.shift();
      if (starts.length >= 4 || (starts.length && issued - starts[starts.length - 1] < 2000)) return;
      starts.push(issued);
      timer = setTimeout(() => { if (interest === item) retire(); }, LIFETIME);
      if (typeof IntersectionObserver !== "undefined") {
        observer = new IntersectionObserver(entries => {
          if (interest === item && entries.some(e => !e.isIntersecting || e.intersectionRatio < 0.5)) retire();
        }, { threshold: 0.5 });
        observer.observe(card);
      }
      title = fetchMeta([first], "movie", id, { current, owner, signal: controller.signal, focused: true }).then(meta => {
        if (!current()) meta = null;
        if (meta) measure("vortx.focus.metadata", issued);
        else if (interest === item) retire();
        return meta;
      });
    };
    const schedule = () => setTimeout(() => { void begin().catch(() => { if (interest === item) retire(); }); }, DWELL);
    let timer = schedule();
  }

  const release = [onSessionAuthority(retireSurface), onSettingsChange(invalidate),
    watchNetworkUse(use => { if (use.saving) retire(); })];
  function listen(node: EventTarget | undefined, name: string, run: (event: Event) => void) {
    node?.addEventListener?.(name, run, { capture: true, passive: true });
    release.push(() => node?.removeEventListener?.(name, run, { capture: true }));
  }
  listen(document, "keydown", event => {
    const key = event as KeyboardEvent;
    arrow = key.isTrusted && (key.key === "Tab" || /^Arrow(Left|Right|Up|Down)$/.test(key.key));
    enter = key.isTrusted && key.key === "Enter";
    if (arrow || key.key === "Escape") retire();
    // Include synchronous TV focus and browser Tab navigation, never automatic seating on a later paint.
    if (arrow || enter) setTimeout(() => { arrow = enter = false; }, 0);
  });
  // A TV card waits for OK release to distinguish a tap from a held context menu.
  listen(document, "keyup", event => {
    if (event.isTrusted && (event as KeyboardEvent).key === "Enter") {
      enter = true;
      setTimeout(() => { enter = false; }, 0);
    }
  });
  listen(document, "focusin", event => {
    const card = poster(event.target);
    if (card !== interest?.card && !interest?.activated) retire();
    if (arrow && card) pause(card, true);
    arrow = false;
  });
  listen(document, "focusout", event => {
    if (interest?.keyboard && !interest.activated && event.target === interest.card) retire();
  });
  listen(document, "pointermove", event => {
    const move = event as PointerEvent;
    if (!move.isTrusted || move.pointerType !== "mouse" || move.buttons) return;
    const card = poster(event.target);
    if (card === pointed) return;
    pointed = card;
    if (card) pause(card, false);
    else retire();
  });
  listen(document, "pointerout", event => {
    if (pointed && poster((event as PointerEvent).relatedTarget) !== pointed) {
      pointed = null;
      if (!interest?.activated && !interest?.keyboard) retire();
    }
  });
  listen(document, "click", event => {
    const click = event as MouseEvent;
    if (!interest) return;
    if (poster(click.target) !== interest.card || (!click.isTrusted && !enter) ||
        click.ctrlKey || click.altKey || click.metaKey || click.shiftKey || click.button > 0) retire();
    else interest.activated = true;
  });
  listen(document, "scroll", () => interest?.scroll());
  for (const name of ["touchstart", "visibilitychange", "pointercancel", "touchcancel", "touchmove", "contextmenu", "wheel"]) listen(document, name, retire);
  for (const name of ["offline", "blur", "pagehide"]) listen(window, name, retire);
  for (const name of ["vortx:profile-changed", "vortx:addons-changed"]) listen(window, name, retireSurface);
  listen(window, "vortx:source-checks-changed", invalidate);
  listen(window, "storage", event => {
    const { key } = event as StorageEvent;
    if (!key || key.startsWith("vortx.web.") || key.startsWith("vortx.source-checks.") || key === "vortx.session.v1") invalidate();
  });
  listen((navigator as Device).connection, "change", retire);
  return {
    take(route: Route) {
      mounted = true;
      const offer = interest?.take(route);
      if (!offer) retire();
      interest = undefined;
      pointed = null;
      if (offer) {
        taking = offer;
        void offer.title.then(() => { if (taking === offer) taking = undefined; });
      }
      return offer;
    },
    dispose() { invalidate(); release.forEach(off => off()); },
  };
}
