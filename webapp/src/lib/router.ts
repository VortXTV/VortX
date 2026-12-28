// A minimal hash router. Routes are shareable (the URL fully describes the surface) per the web rules'
// "URL as state" guidance: filters/search/active title all live in the hash, so a refresh or a shared
// link restores the same view. Hash routing keeps Cloudflare Pages config trivial (no SPA rewrite
// needed for navigation, only the index fallback for deep links - see public/_redirects).
//
// A VortX link's web form, https://vortx.tv/watch/<type>/<id>?s=&e=&t=&play=1, opens the same title page: the
// path is moved into the hash on start (adoptWatchPath) and read by the shared link parser (vortxLink.ts). It
// opens the page with its episode and time, and never starts playback by itself.

import { onDemandVisit } from "./onDemandVisit";
import { isLiveType } from "./liveGuide";
import { parseWatchPath, watchPathFor } from "./vortxLink";

export type Route =
  | { name: "home" }
  | { name: "discover"; type: string }
  | { name: "search"; query: string; bingecat?: true }
  | {
      name: "detail";
      type: string;
      id: string;
      /** A guide locator, never a source URL or a playback grant. */
      station?: string;
      /** Opaque and valid only for a mounted, explicitly selected installation. */
      onDemand?: string;
      /** From a VortX link only; present together, on a series. */
      season?: number;
      episode?: number;
      /** From a VortX link only: seconds into the title or the episode. */
      startSeconds?: number;
      /** From a VortX link only: the page opens with Play ready; playback still waits for a press. */
      play?: boolean;
    }
  | { name: "addons" }
  | { name: "library" }
  | { name: "offline" }
  | { name: "live" }
  | { name: "settings" }
  | { name: "login" }
  | { name: "approve" }; // QR device approval; ?c=&k= ride in the hash query, read by the approve view

/** Parse the current `location.hash` into a typed Route, defaulting to Home. */
export function parseRoute(): Route {
  try {
    return parseHash(location.hash);
  } catch {
    // A malformed percent escape in a shared/hand-edited hash must not disable navigation.
    return { name: "home" };
  }
}

function parseHash(rawHash: string): Route {
  const hash = rawHash.replace(/^#\/?/, "");
  const [rawPath, ...rest] = hash.split("/");
  const path = rawPath.split("?")[0]; // strip a query string (e.g. #/approve?c=..&k=..)
  const tail = rest.join("/");

  switch (path) {
    case "discover":
      return { name: "discover", type: decodeURIComponent(rest[0] ?? "movie") };
    case "bingecat":
      // The dedicated provider accepts a local, explicit submit only. Shared URLs cannot send a query.
      return { name: "search", query: "", bingecat: true };
    case "search":
      return { name: "search", query: decodeURIComponent(tail) };
    case "on-demand": {
      const visit = onDemandVisit(rawHash);
      return visit ? { name: "detail", type: visit.type, id: visit.id, onDemand: rawHash } : { name: "live" };
    }
    case "detail": {
      const type = decodeURIComponent(rest[0] ?? "");
      const raw = rest.slice(1).join("/");
      const station = isLiveType(type) && /\?station=(station\.[a-f0-9]{64})$/.exec(raw);
      const id = decodeURIComponent(station ? raw.slice(0, station.index) : raw);
      if (type && id) return { name: "detail", type, id, ...(station ? { station: station[1] } : {}) };
      return { name: "home" };
    }
    case "watch":
      return watchRoute(`/${hash}`);
    case "addons":
      return { name: "addons" };
    case "library":
      return { name: "library" };
    case "offline":
      return { name: "offline" };
    case "live":
      return { name: "live" };
    case "settings":
      return { name: "settings" };
    case "login":
      return { name: "login" };
    case "approve":
      return { name: "approve" };
    default:
      return { name: "home" };
  }
}

/** The title page a VortX watch link names, with only the fields the link carries, or Home when it is refused. */
function watchRoute(pathAndQuery: string): Route {
  const link = parseWatchPath(pathAndQuery);
  if (!link) return { name: "home" };
  const route: Route = { name: "detail", type: link.type, id: link.id };
  if (link.season !== null && link.episode !== null) {
    route.season = link.season;
    route.episode = link.episode;
  }
  if (link.startSeconds !== null) route.startSeconds = link.startSeconds;
  if (link.play) route.play = true;
  return route;
}

/** The watch path for a title route that carries a link's episode, time or play request; null for a plain title. */
function watchHash(route: Extract<Route, { name: "detail" }>): string | null {
  if (route.season === undefined && route.episode === undefined && route.startSeconds === undefined && !route.play) {
    return null;
  }
  if (route.type !== "movie" && route.type !== "series") return null;
  const path = watchPathFor({
    type: route.type,
    id: route.id,
    season: route.season ?? null,
    episode: route.episode ?? null,
    startSeconds: route.startSeconds ?? null,
    play: route.play === true,
  });
  return path === null ? null : `#${path}`;
}

/**
 * Move a vortx.tv watch path (served by the Pages fallback) into the hash route before the first render, so a
 * shared web link opens the title page. A hash route already given wins. Returns whether the address changed.
 */
export function adoptWatchPath(
  where: Pick<Location, "pathname" | "search" | "hash">,
  history: Pick<History, "replaceState">,
): boolean {
  if (!where.pathname.startsWith("/watch/")) return false;
  if (where.hash && where.hash !== "#" && where.hash !== "#/") return false;
  history.replaceState(null, "", `/#${where.pathname}${where.search}`);
  return true;
}

/** Build a hash for a route (used by anchors + programmatic navigation). */
export function hashFor(route: Route): string {
  switch (route.name) {
    case "home":
      return "#/";
    case "discover":
      return `#/discover/${encodeURIComponent(route.type)}`;
    case "search":
      return route.bingecat ? "#/bingecat/" : `#/search/${encodeURIComponent(route.query)}`;
    case "detail":
      if (route.onDemand) return onDemandVisit(route.onDemand)?.hash ?? "#/live";
      return watchHash(route) ?? `#/detail/${encodeURIComponent(route.type)}/${encodeURIComponent(route.id)}` +
        (isLiveType(route.type) && route.station && /^station\.[a-f0-9]{64}$/.test(route.station) ? "?station=" + route.station : "");
    case "addons":
      return "#/addons";
    case "library":
      return "#/library";
    case "offline":
      return "#/offline";
    case "live":
      return "#/live";
    case "settings":
      return "#/settings";
    case "login":
      return "#/login";
    case "approve":
      return "#/approve";
  }
}

/**
 * Put `route` in the address in place of the current one: no new history entry and no route change, so the page
 * keeps what it shows while a refresh or a later redraw reads the new address. The title page uses it to drop a
 * link's time once Play has used it. A browser that refuses the change leaves the address as it was.
 */
export function replaceRoute(route: Route): void {
  try {
    history.replaceState(null, "", hashFor(route));
  } catch {
    // The page works the same; only a refresh would offer the link's time again.
  }
}

/** Navigate to a route (updates the hash, which triggers the onRouteChange listener). */
export function navigate(route: Route): void {
  location.hash = hashFor(route);
}

/** Subscribe to route changes; fires once immediately with the current route. */
export function onRouteChange(handler: (route: Route) => void): void {
  window.addEventListener("hashchange", () => handler(parseRoute()));
  handler(parseRoute());
}
