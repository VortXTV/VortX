import { hasArchive, displayStream } from "./archiveSource";
import { AddonHttpError, healthGeneration, measureService } from "./serviceHealth";
import { isLiveType, recordingDenied, recordingHeaders, recordingMetadataDenied, refuseRecording } from "./liveGuide";
import { hideStation, onDemandAllowed, onDemandHeaders, releaseWithheld, stationAllowed, stationHeaders, wallHeaders, withholdRelease } from "./liveMultiviewPolicy";
import { readStrictJson } from "./themeJson";
import { creditFields, detailCredits } from "./detailCredits";
import { familySource, recommendationFacts, recommendationIndex } from "./familyPicker";
import type {
  Addon,
  AddonCatalogDef,
  AddonManifest,
  AddonResource,
  CatalogResponse,
  MetaItem,
  MetaResponse,
  Stream,
  StreamResponse,
} from "./types";
import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { liveLocks } from "./liveLocks";
import { baseLanguage, captionLanguage, sdhCaption } from "./subtitleLanguageFilter";
import { noteSubtitleOwners } from "./streamSubtitles";
import { isNativeAddonManifest } from "./nativeSyncProjection";
import { readCappedBytes, readProviderText, RESOURCE_BYTES } from "./responseBytes";
import { WEB_MAX_PER_LANGUAGE, WEB_MAX_TRACKS } from "./subtitleTimingContract";

// The Stremio add-on protocol client. This is the web equivalent of the embedded stremio-core engine:
// instead of dispatching JSON actions to a Rust runtime (the desktop/iOS path), we resolve add-on
// resource URLs and fetch them directly over HTTPS from the browser. The protocol is documented at
// https://github.com/Stremio/stremio-addon-sdk - a resource URL is
// `{addon-dir}/{resource}/{type}/{id}.json` with optional `/{extra}` query-ish path segments.
//
// Cinemeta (the official catalog/meta add-on) and any installed stream add-on with a public HTTPS
// transport work without a server. Torrent infoHash streams are returned but flagged not-playable by
// the ranking layer, because the web client has no streaming server to turn them into HTTP.

/** Cinemeta - Stremio's official catalogs + metadata add-on. The default catalog/meta source. */
export const CINEMETA_URL = "https://v3-cinemeta.strem.io/manifest.json";

/** Reasonable starter stream add-ons that expose direct/HTTPS sources without a streaming server. */
export const DEFAULT_STREAM_ADDONS: string[] = [
  // Public OpenSubtitles-backed sample stream add-on is intentionally omitted; the user installs
  // their own debrid/direct stream add-ons. Cinemeta also exposes YouTube trailer streams.
];

const REQUEST_TIMEOUT_MS = 12_000;
const FOCUS_BYTES = 256 * 1024;

// Reserve up to 32 MiB of in-flight catalogue and stream bodies across the page. A waiting
// request keeps its original deadline and must still belong to the view when a slot opens.
const readers = new Map<() => void, ResourceRead | undefined>();
const READER_LIMIT = 4;
let availableReaders = READER_LIMIT;

class ProviderError extends Error {}

function providerIssue(error: unknown): string {
  if (error instanceof ProviderError) return error.message;
  if (error instanceof Error && error.name === "AbortError") return "Request timed out";
  return "Could not reach this add-on";
}

interface ResourceRead {
  privateCatalog?: boolean;
  /** A provider-bound movie or series cannot change into a channel downstream. */
  onDemand?: boolean | ((value: unknown) => boolean);
  /** Validate response-wide rights and limits before the display projection loses them. */
  observeHeaders?: (headers: Headers) => void;
  acceptResponse?: (data: unknown, headers: Headers, strict: boolean) => boolean;
  focusedTitle?: boolean;
  refind?: boolean;
  foreground?: boolean;
  signal?: AbortSignal;
}

async function resourceJson<T>(url: string, current: () => boolean, read?: ResourceRead, until?: number, generation?: symbol,
  observe?: (headers: Headers, redirected: boolean) => void, inspect?: (strict: boolean, data: T) => void): Promise<T> {
  if (read?.signal?.aborted) throw new ProviderError("Request cancelled");
  const controller = new AbortController();
  // A resumed promise can run ahead of its overdue timer on a busy browser event loop.
  const now = performance.now();
  const deadline = until ?? now + REQUEST_TIMEOUT_MS;
  const expired = () => controller.signal.aborted || performance.now() >= deadline;
  // A slot can be granted before an overdue timer runs. Only fetch dispatch spends provider time.
  let dispatched = false;
  const health = measureService("addons", generation);
  let responseStatus: number | undefined;
  let cancelled = false;
  const timeoutIssue = () => new ProviderError(dispatched
    ? "Request timed out" : "VortX was busy. Try again to send this request.");
  const check = () => {
    if (!current()) {
      cancelled = true;
      throw new ProviderError("Request cancelled");
    }
    if (expired()) throw timeoutIssue();
  };
  const abort = () => controller.abort();
  read?.signal?.addEventListener("abort", abort, { once: true });
  const remaining = until === undefined ? REQUEST_TIMEOUT_MS : Math.max(0, Math.floor(until - now));
  const timer = setTimeout(abort, remaining);
  let admitted = false;
  try {
    if (availableReaders) availableReaders--;
    else await new Promise<void>((resolve, reject) => {
      const start = () => {
        controller.signal.removeEventListener("abort", expire);
        resolve();
      };
      const expire = () => {
        readers.delete(start);
        reject(timeoutIssue());
      };
      readers.set(start, read);
      controller.signal.addEventListener("abort", expire, { once: true });
    });
    admitted = true;
    check();
    dispatched = true;
    health?.dispatched();
    const privateRead = read?.privateCatalog || read?.onDemand;
    const response = await fetch(url, {
      signal: controller.signal, headers: { Accept: "application/json" },
      cache: privateRead ? "no-store" : read?.refind ? "reload" : "default",
      ...(privateRead ? { redirect: "error", credentials: "omit", referrerPolicy: "no-referrer" } as const : {}),
    });
    check();
    responseStatus = response.status;
    observe?.(response.headers, response.redirected);
    if (privateRead && response.redirected) throw new ProviderError("Unexpected catalogue redirect");
    if (read?.onDemand && !onDemandHeaders(response.headers)) throw new ProviderError("Unsupported response");
    if (read?.acceptResponse && response.url !== new URL(url).href) throw new ProviderError("Unsupported response");
    read?.observeHeaders?.(response.headers);
    // Even a failed live response can withdraw a provider limit. Never display its contents.
    if (!response.ok && !read?.acceptResponse && !inspect) throw new ProviderError(`HTTP ${response.status}`);
    if (response.status === 206 || response.headers.has("content-range")) throw new ProviderError("Incomplete response");
    if (!response.body?.getReader) throw new ProviderError("Invalid response");
    const bytes = await readCappedBytes(response, read?.focusedTitle ? FOCUS_BYTES : RESOURCE_BYTES, controller.signal);
    if (!bytes) throw new ProviderError("Response too large");
    check();
    let result: T, text: string;
    try {
      text = new TextDecoder("utf-8", { fatal: true }).decode(bytes);
      result = JSON.parse(text);
    } catch {
      throw new ProviderError("Invalid response");
    }
    if (expired()) throw timeoutIssue();
    if (read?.acceptResponse || inspect || read?.onDemand) {
      check();
      const strict = readStrictJson(text, 12) !== undefined;
      if (read?.onDemand && (!strict || !onDemandEntry(result))) throw new ProviderError("Unsupported response");
      inspect?.(strict, result);
      if (read?.acceptResponse && !read.acceptResponse(result, response.headers, strict)) throw new ProviderError("Unsupported response");
    }
    if (!response.ok) throw new ProviderError(`HTTP ${response.status}`);
    health?.finish(response.status);
    return result;
  } catch (error) {
    const timeout = expired();
    if (dispatched && !cancelled && !read?.signal?.aborted) {
      health?.finish(timeout ? "timeout" : responseStatus === undefined ? "unanswered" :
        responseStatus >= 200 && responseStatus < 300 ? "invalid" : responseStatus, current);
    }
    controller.abort();
    if (timeout) throw timeoutIssue();
    throw error;
  } finally {
    clearTimeout(timer);
    read?.signal?.removeEventListener("abort", abort);
    if (admitted) {
      // Next can promote an existing preparation while it waits. Recheck priority at handoff,
      // retaining FIFO within each class, the original deadline and the four-reader cap.
      let next: (() => void) | undefined;
      for (const [start, waiting] of readers) {
        next ??= start;
        if (waiting?.foreground) { next = start; break; }
      }
      if (next) { readers.delete(next); next(); }
      else availableReaders++;
    }
  }
}

/** Strip a trailing `/manifest.json` (and any trailing slash) to get the add-on resource directory. */
function addonBaseDir(transportUrl: string): string {
  return transportUrl.replace(/\/manifest\.json$/i, "").replace(/\/$/, "");
}

/** A bounded fetch + JSON parse. Throws on non-2xx or timeout so callers can fall back per add-on. */
async function fetchJson<T>(url: string, generation?: symbol, controller = new AbortController(),
  read: (text: string, headers: Headers, redirected: boolean) => T = text => JSON.parse(text),
  options?: Pick<RequestInit, "redirect" | "credentials" | "referrerPolicy">,
  reportable?: () => boolean): Promise<T> {
  const health = measureService("addons", generation);
  let timedOut = false;
  let responseStatus: number | undefined;
  const timer = setTimeout(() => {
    if (controller.signal.aborted) return;
    timedOut = true;
    // Aborting releases the shared request's waiters synchronously.
    health?.finish("timeout", reportable);
    controller.abort();
  }, REQUEST_TIMEOUT_MS);
  try {
    const res = await fetch(url, { ...options, signal: controller.signal, headers: { Accept: "application/json" } });
    responseStatus = res.status;
    if (!res.ok) throw new AddonHttpError(res.status);
    const text = await readProviderText(res, controller.signal);
    try {
      const result = read(text, res.headers, res.redirected);
      if (!controller.signal.aborted) health?.finish(res.status, reportable);
      return result;
    } catch { throw new Error("Invalid add-on response"); }
  } catch (error) {
    if (!timedOut && !controller.signal.aborted) health?.finish(responseStatus === undefined ? "unanswered" :
      responseStatus >= 200 && responseStatus < 300 ? "invalid" : responseStatus, reportable);
    throw error;
  } finally {
    clearTimeout(timer);
  }
}

/** Encode an id for a path segment without turning the protocol's `:`-joined ids into `%3A` soup. */
function encodeId(id: string): string {
  return encodeURIComponent(id).replace(/%3A/gi, ":");
}

// ---- Manifest / installation -------------------------------------------------------------------

/** Normalize + validate an add-on transport URL: accept the `stremio://` scheme (rewritten to https) and
 *  require https. Plain http is rejected - it cannot be fetched from the https web app (mixed content) and
 *  would expose the manifest (which can embed debrid API keys) to network tampering. */
function normalizeAddonUrl(raw: string): string {
  const t = raw.trim().replace(/^stremio:\/\//i, "https://");
  let u: URL;
  try {
    u = new URL(t);
  } catch {
    throw new Error("That is not a valid URL.");
  }
  if (u.protocol !== "https:") {
    throw new Error("Add-on URLs must use https:// (http is not secure and cannot load in the web app).");
  }
  return t;
}

// The same public collection as the native store. Browsing trusts only these display fields.
const COMMUNITY_COLLECTION = "https://api.strem.io/addonscollection.json";
export type CommunityListing = { id: string; name: string; description: string; address: string; transportUrl: string };
export type CommunityReview = { id: string; signal: AbortSignal };

/** Only plain public HTTPS manifest paths. Configured links still belong in the manual form. */
function communityTransport(raw: unknown): URL | null {
  if (typeof raw !== "string" || raw.length > 512 ||
    !/^https:\/\/[a-z0-9.-]+\/(?:[a-z][a-z-]{0,15}\/){0,3}manifest\.json$/i.test(raw)) return null;
  try {
    const url = new URL(raw);
    const host = url.hostname;
    if (/\/(?:config|token|secret|private|personal|key|auth|user)/i.test(url.pathname)) return null;
    if (host.length > 253 || !/\.[a-z]{2,63}$/.test(host) ||
      /(?:^|\.)(?:localhost|local|internal|lan|home|arpa|onion|invalid)$/.test(host) ||
      host.split(".").some(part => !/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(part) || part.startsWith("xn--")) ||
      host === globalThis.location?.hostname) return null;
    return url;
  } catch { return null; }
}

async function boundedJson(url: string, maxBytes: number, signal: AbortSignal,
  read: (text: string, headers: Headers, redirected: boolean) => unknown = text => JSON.parse(text)): Promise<unknown> {
  const request = new AbortController();
  const abort = () => request.abort();
  if (signal.aborted) throw new Error("Cancelled");
  signal.addEventListener("abort", abort, { once: true });
  const timer = setTimeout(abort, REQUEST_TIMEOUT_MS);
  try {
    const response = await fetch(url, {
      signal: request.signal, credentials: "omit", referrerPolicy: "no-referrer", redirect: "error",
      cache: "no-store", mode: "cors", headers: { Accept: "application/json" },
    });
    if (!response.ok || response.redirected || !response.body?.getReader) throw new Error("Unavailable");
    const bytes = await readCappedBytes(response, maxBytes, request.signal);
    if (!bytes || request.signal.aborted) throw new Error("Unavailable");
    return read(new TextDecoder("utf-8", { fatal: true }).decode(bytes), response.headers, response.redirected);
  } finally {
    clearTimeout(timer);
    signal.removeEventListener("abort", abort);
  }
}

export async function communityListings(signal: AbortSignal): Promise<CommunityListing[]> {
  const data = await boundedJson(COMMUNITY_COLLECTION, 2 * 1024 * 1024, signal);
  if (!Array.isArray(data)) return [];
  const seen = new Set<string>();
  const rows: CommunityListing[] = [];
  const text = (value: unknown, limit: number) => typeof value === "string"
    ? value.replace(/[\u0000-\u001f\u007f\u202a-\u202e\u2066-\u2069]/g, " ").trim().slice(0, limit) : "";
  for (const item of data) {
    const url = communityTransport(item?.transportUrl);
    const { id, name, description } = item?.manifest ?? {};
    if (!url || seen.has(url.href) || typeof id !== "string" || !id.trim() || id.length > 256 || !text(name, 80)) continue;
    seen.add(url.href);
    rows.push({ id, name: text(name, 80), description: text(description, 240), address: url.hostname + url.pathname, transportUrl: url.href });
    if (rows.length === 500) break;
  }
  return rows;
}

// Keep only the derived limits for this exact load. Never persist response headers in an add-on or account.
const manifestPolicies = new WeakMap<AddonManifest, { wall: number; noRecording: boolean }>();
export const manifestRecordingDenied = (manifest: AddonManifest) => manifestPolicies.get(manifest)?.noRecording ?? false;
export const manifestWallLimit = (manifest: AddonManifest) => manifestPolicies.get(manifest)?.wall ?? 4;

function readManifest(text: string, headers: Headers, redirected: boolean): AddonManifest {
  const manifest = JSON.parse(text) as AddonManifest;
  if (Array.isArray(manifest?.catalogs) && manifest.catalogs.some(def => typeof def?.type === "string" && isLiveType(def.type))) {
    const strict = !redirected && readStrictJson(text, 12) !== undefined;
    const policy = wallHeaders(headers);
    if (!strict || !stationHeaders(headers)) hideStation(manifest);
    manifestPolicies.set(manifest, {
      wall: strict && policy.allowed ? policy.capacity : 0,
      noRecording: !strict || !recordingHeaders(key => headers.get(key)),
    });
  }
  return manifest;
}

/** Load an add-on's manifest from its transport URL, returning the installable Addon record. The returned
 *  transportUrl is the normalized (https) form, so callers persist exactly what was loaded. */
export async function loadAddon(transportUrl: string, review?: CommunityReview): Promise<Addon> {
  const url = normalizeAddonUrl(transportUrl);
  if (review && communityTransport(transportUrl)?.href !== url) throw new Error("Unavailable");
  const manifest = review
    ? await boundedJson(url, 512 * 1024, review.signal, readManifest) as AddonManifest
    : await fetchJson<AddonManifest>(url, undefined, undefined, readManifest);
  // Validate every known shape consumed by catalog/resource UI before installation. Public
  // manifests may omit version; supply that default only to the native shape validator, while
  // retaining the original document and all unknown extensions unchanged for callers.
  if (!manifest || typeof manifest !== "object" || Array.isArray(manifest) || (review && manifest.id !== review.id)
    || !isNativeAddonManifest({ ...manifest, version: manifest.version === undefined ? "" : manifest.version })) {
    throw new Error("Not a valid add-on manifest.");
  }
  return { transportUrl: url, manifest };
}

/** The resource names an add-on declares it supports (handles both string and object forms). */
function resourceNames(manifest: AddonManifest): string[] {
  return (manifest.resources ?? []).map((r) => (typeof r === "string" ? r : (r as AddonResource).name));
}

/** Whether the add-on can serve `resource` for `type` (and, optionally, an id with a known prefix). */
export function supportsResource(addon: Addon, resource: string, type?: string, id?: string): boolean {
  const { manifest } = addon;
  const declared = (manifest.resources ?? []).find((r) =>
    typeof r === "string" ? r === resource : (r as AddonResource).name === resource,
  );
  if (!declared) return false;

  // Object-form resources can narrow the types and id prefixes they answer for.
  if (typeof declared !== "string") {
    const obj = declared as AddonResource;
    if (type && obj.types && obj.types.length && !obj.types.includes(type)) return false;
    if (id && obj.idPrefixes && obj.idPrefixes.length && !obj.idPrefixes.some((p) => id.startsWith(p))) {
      return false;
    }
    return true;
  }

  // String-form resources fall back to the manifest-level types / idPrefixes.
  if (type && manifest.types && manifest.types.length && !manifest.types.includes(type)) return false;
  if (id && manifest.idPrefixes && manifest.idPrefixes.length && !manifest.idPrefixes.some((p) => id.startsWith(p))) {
    return false;
  }
  return true;
}

// ---- Catalogs ----------------------------------------------------------------------------------

/** The catalog definitions an add-on exposes, paired with the add-on (for fetching + labels). */
export interface CatalogRef {
  addon: Addon;
  def: AddonCatalogDef;
}

function acceptsValue(def: AddonCatalogDef, name: "search" | "skip" | "genre", value?: string, allowRequired = false): boolean {
  const declared = def.extra?.find(extra => extra.name === name);
  if (declared) return !declared.options ||
    (value === undefined ? declared.options.length > 0 : declared.options.includes(value));
  return !!(def.extraSupported?.includes(name) || (allowRequired && def.extraRequired?.includes(name)));
}

function allowsCatalogRoute(def: AddonCatalogDef, supplied?: "search" | "genre"): boolean {
  // encodeURIComponent preserves dot segments, which a URL parser then removes from the path.
  if (def.id === "." || def.id === ".." || def.type === "." || def.type === "..") return false;
  return !def.extra?.some(extra => extra.isRequired && extra.name !== supplied) &&
    !def.extraRequired?.some(name => name !== supplied);
}

export function acceptsCatalog(def: AddonCatalogDef, purpose: "browse" | "search" | "genre", query?: string): boolean {
  const supplied = purpose === "browse" ? undefined : purpose;
  // Duplicate declarations can put an unrestricted field ahead of the actual constraints.
  const extras = def.extra;
  if (supplied && extras && [supplied, "skip"].some(name => extras.filter(extra => extra.name === name).length > 1)) return false;
  return allowsCatalogRoute(def, supplied) &&
    (!supplied || ((query === undefined || catalogText(query)) && acceptsValue(def, supplied, query, true)));
}

/** Match policy and provider priority without rewriting the provider's catalogue URL. */
export function searchType(type: string): string {
  const folded = type.trim().toLowerCase();
  return folded === "movie" || folded === "series" ? folded : type;
}

/** Personal feeds have their own explicit search and stay out of portable folder files. */
export function admitsPublicCatalog(addon: Addon): boolean {
  try {
    const url = new URL(addon.transportUrl);
    return url.protocol === "https:" && !url.username && !url.password && !url.hash &&
      !/(?:^|\.)bingecat\.com\.*$/i.test(url.hostname);
  } catch { return false; }
}

/** Add-ons may list their catalogue types separately. Broad declarations must not
 * override specific lists, including an explicitly empty list. */
export function admitsCatalogType({ manifest }: Addon, type: string): boolean {
  if (manifest.types && !manifest.types.includes(type)) return false;
  const catalogs = manifest.resources?.filter(row => (typeof row === "string" ? row : row.name) === "catalog");
  const typed = catalogs?.filter((resource): resource is AddonResource =>
    typeof resource !== "string" && resource.types !== undefined);
  return typed?.length ? typed.some(resource => resource.types?.includes(type)) : !!catalogs?.length;
}

export function acceptsSearch({ addon, def }: CatalogRef, query?: string): boolean {
  if (!catalogText(def.type) || !catalogText(def.id) || !acceptsCatalog(def, "search", query)) return false;
  const { resources, types, catalogs } = addon.manifest;
  if (resources?.length) return admitsCatalogType(addon, def.type);
  // Some clients normalize missing global lists to []. The installed catalogue's own
  // search extra is enough for that exact public title route, never another resource.
  return (def.type === "movie" || def.type === "series") && !!catalogs?.includes(def) &&
    (!types?.length || types.includes(def.type)) && admitsPublicCatalog(addon);
}

/** With no value, check whether the installed catalogue admits a genre selection. */
export function supportsCatalogGenre({ addon, def }: CatalogRef, genre?: string): boolean {
  if (!acceptsCatalog(def, "genre", genre) || !admitsCatalogType(addon, def.type) ||
      !addon.manifest.catalogs?.includes(def) ||
      !/^https:\/\/[^/?#\\\s]+(?:[/?][^#\\\s]*)?$/i.test(addon.transportUrl)) return false;
  try {
    const url = new URL(addon.transportUrl);
    return !url.username && !url.password;
  } catch { return false; }
}

function acceptsOffset(def: AddonCatalogDef, skip: number): boolean {
  return skip === 0 || (Number.isSafeInteger(skip) && skip > 0 && acceptsValue(def, "skip", String(skip)));
}

/** Preserve ordinary rail indices. Only the Home editor sees dormant genre-required slots,
 *  including those whose last option was withdrawn, so a saved selection can still be cleared. */
export function catalogRefs(addons: Addon[], purpose: "browse" | "search" | "home" | "live" = "browse"): CatalogRef[] {
  const refs: CatalogRef[] = [], dormant: CatalogRef[] = [];
  const locks = liveLocks();
  const withhold = purpose !== "live" && locks.restricted;
  for (const addon of addons) {
    if (purpose !== "search" && !resourceNames(addon.manifest).includes("catalog")) continue;
    if (withhold && !locks.forSource(addon)({})) continue;
    for (const def of addon.manifest.catalogs ?? []) {
      if (withhold && isLiveType(def.type)) continue;
      const ref = { addon, def };
      if (purpose === "search" ? acceptsSearch(ref) : acceptsCatalog(def, "browse")) refs.push(ref);
      else if (purpose === "home" && allowsCatalogRoute(def, "genre") && admitsCatalogType(addon, def.type)) {
        dormant.push({ addon, def });
      }
    }
  }
  return dormant.length ? refs.concat(dormant) : refs;
}

/** Build the resource URL for a catalog page, with an optional `skip` for pagination. */
function catalogUrl(ref: CatalogRef, extra?: Record<string, string | number>): string {
  // A configured query belongs after the resource path, including all genre and skip extras.
  const { transportUrl } = ref.addon;
  const split = transportUrl.indexOf("?");
  const base = addonBaseDir(split < 0 ? transportUrl : transportUrl.slice(0, split));
  const query = split < 0 ? "" : transportUrl.slice(split);
  const { type, id } = ref.def;
  const extras = extra
    ? "/" +
      Object.entries(extra)
        .map(([k, v]) => `${encodeURIComponent(k)}=${encodeURIComponent(String(v))}`)
        .join("&")
    : "";
  return `${base}/catalog/${encodeURIComponent(type)}/${encodeURIComponent(id)}${extras}.json${query}`;
}

// Like libraryText, reject isolated surrogates before URL encoding or cursor advancement.
function catalogText(value: unknown): value is string {
  return typeof value === "string" && !!value.trim() && !/[\uD800-\uDFFF]/u.test(value);
}

function validMetas(list: unknown): MetaItem[] {
  if (!Array.isArray(list)) return [];
  return list.filter((m): m is MetaItem => catalogText(m?.id) && catalogText(m.type) && catalogText(m.name));
}

// Validate before removing duplicates. A broken card cannot reserve a valid sibling's ID.
function catalogCards(list: unknown, allows?: (row: unknown) => boolean): MetaItem[] {
  const rows = validMetas(list);
  return (allows ? rows.filter(allows) : rows)
    .map(item => detailMeta(item, item.type, item.id))
    .filter(item => item !== null);
}

/** A provider cursor belongs to one catalogue selection, including its query. The protocol counts
 * raw entries, while end detection counts distinct typed titles, before any local visibility filter. */
export function catalogPages(ref: CatalogRef, query?: string, options?: { genre?: string; privateCatalog?: boolean; strictPage?: boolean; liveGuide?: boolean; cardKey?: (card: MetaItem) => string; include?: (card: MetaItem) => boolean; retainDuplicate?: (card: MetaItem) => boolean;
  reported?: (envelope: unknown, headers: Headers) => void;
  observePage?: (rows: readonly unknown[], envelope: unknown, headers: Headers, strict: boolean, redirected: boolean) => void }) {
  const { genre, retainDuplicate } = options ?? {};
  const { transportUrl, manifest: { id: manifestID } } = ref.addon;
  const { type, id } = ref.def;
  const seen = new Set<string>();
  let skip = 0, loading = false, issue = "";
  const allowed = () => (genre === undefined ? (query === undefined ? acceptsCatalog(ref.def, "browse") : acceptsSearch(ref, query))
    : query === undefined && ref.addon.manifest.id === manifestID && supportsCatalogGenre(ref, genre)) && acceptsOffset(ref.def, skip);
  let done = !allowed();
  return {
    get done() { return done; },
    get failed() { return !!issue; },
    get issue() { return issue; },
    label: `${ref.addon.manifest.name} · ${ref.def.type}`,
    async read(mounted: () => boolean, signal?: AbortSignal): Promise<MetaItem[] | null> {
      const locks = liveLocks();
      const permits = options?.liveGuide ? undefined : locks.forSource(ref.addon);
      const current = () => !signal?.aborted && mounted() && ref.addon.transportUrl === transportUrl &&
        ref.def.type === type && ref.def.id === id && allowed() && (!permits || !locks.available || locks.current());
      if (loading || done || !current()) return null;
      if (permits && !permits({ type })) { done = true; return []; }
      loading = true;
      const extra: Record<string, string | number> = {};
      if (query !== undefined) extra.search = query;
      if (genre !== undefined) extra.genre = genre;
      if (skip) extra.skip = skip;
      const live = options?.observePage && isLiveType(type);
      let strictPage = true;
      let headers: Headers | undefined, redirected = false, observed = false;
      const observe = (strict: boolean, data: CatalogResponse) => {
        if (!headers || observed || !current()) return;
        observed = true;
        strictPage = strict;
        const rows = Array.isArray(data?.metas) ? data.metas : [];
        if (!options?.observePage) return;
        const visible = permits && locks.restricted ? rows.filter(permits) : rows;
        options.observePage(visible, data, headers, strict, redirected);
      };
      try {
        const url = catalogUrl(ref, Object.keys(extra).length ? extra : undefined);
        const data = await resourceJson<CatalogResponse>(url, current, { signal, privateCatalog: query !== undefined || options?.privateCatalog },
          undefined, undefined, options?.observePage ? (fields, moved) => { headers = fields; redirected = moved; } : undefined,
          live ? observe : options?.strictPage ? strict => { strictPage = strict; } : undefined);
        if (!current()) return null;
        if (!Array.isArray(data?.metas)) throw new ProviderError("Invalid catalogue");
        // The Live cursor must see all memberships before the station veto is applied.
        const cards = catalogCards(data.metas);
        if ((type === "movie" || type === "series") && releaseWithheld(data)) cards.forEach(withholdRelease);
        // Even a malformed repeat with no display name can withdraw a previously accepted card.
        if (!live) observe(strictPage, data);
        if (data.metas.length && !cards.length) throw new ProviderError("Invalid catalogue");
        if (headers && strictPage && !redirected) options?.reported?.(data, headers);
        const distinct = distinctTitles(cards, seen, options?.cardKey);
        const fresh = permits ? distinct.filter(permits) : distinct;
        issue = "";
        skip += data.metas.length;
        done = !distinct.length || !acceptsOffset(ref.def, skip);
        if (done) seen.clear();
        // Live and Search can receive a withdrawal on a repeated title, even on the final page.
        // Count raw rows towards skip and only distinct rows towards continuation.
        let result = fresh;
        if (retainDuplicate && fresh.length !== cards.length) {
          const added = new Set(fresh);
          result = cards.filter(card => added.has(card) || (!permits || permits(card)) && retainDuplicate(card));
        }
        return options?.include ? result.filter(options.include) : result;
      } catch (error) {
        if (!current()) return null;
        // A later page with no readable body may still carry a header veto.
        observe(strictPage, {});
        issue = providerIssue(error);
        return [];
      } finally { loading = false; }
    },
  };
}

export function distinctTitles(items: MetaItem[], seen: Set<string>, cardKey?: (card: MetaItem) => string): MetaItem[] {
  return items.filter(item => {
    if (!item.id.trim() || typeof item.type !== "string" || !item.type.trim()) return false;
    const key = cardKey ? cardKey(item) : JSON.stringify([item.type, item.id]);
    if (seen.has(key)) return false;
    seen.add(key);
    return true;
  });
}

/** Fetch one catalog page's meta items (empty array on failure so one bad add-on never breaks Home). */
export async function fetchCatalog(ref: CatalogRef, skip = 0, current = () => true): Promise<MetaItem[]> {
  if (!acceptsCatalog(ref.def, "browse") || !acceptsOffset(ref.def, skip)) return [];
  const url = catalogUrl(ref, skip > 0 ? { skip } : undefined);
  try {
    const locks = liveLocks();
    const permits = locks.forSource(ref.addon);
    if (!permits({ type: ref.def.type })) return [];
    const active = () => current() && locks.current();
    const data = await resourceJson<CatalogResponse>(url, active);
    return active() ? catalogCards(data.metas, permits) : [];
  } catch {
    return [];
  }
}

type RecommendationSources = Required<MetadataRead> & { visible?: (ref: CatalogRef) => boolean };

/** Only an enabled catalogue explicitly declaring genre may receive a recommendation request. */
function genreSource(addons: Addon[], type: string, { owner, visible }: Pick<RecommendationSources, "owner" | "visible">, genre?: string) {
  if (type !== "movie" && type !== "series") return;
  for (const addon of addons) {
    if (!admitsPublicCatalog(addon) || !owner(addon.transportUrl) || !familySource(addon.manifest)) continue;
    for (const def of addon.manifest.catalogs ?? []) {
      const ref = { addon, def };
      // Background reads require an advertised option, not just a legacy required field.
      if (def.type !== type || !catalogText(def.id) || !acceptsValue(def, "genre", genre) ||
          !supportsCatalogGenre(ref, genre) || !familySource(def) || (visible && !visible(ref))) continue;
      return ref;
    }
  }
}

export type RecommendationPage = { current(): boolean; aliases(id: string): string[]; remaining?: MetaItem[] };
export type RecommendationRead = RecommendationSources & {
  current(): boolean;
  admitted?: (page: RecommendationPage) => void;
};

export async function fetchSimilar(meta: MetaItem, addons: Addon[], request: RecommendationRead): Promise<MetaItem[]> {
  const genre = meta.genres?.[0]?.trim();
  if (!genre || genre.length > 128 || request.signal.aborted || !request.current()) return [];
  try {
    const seed = recommendationFacts(meta);
    if (!seed) return [];
    const ref = genreSource(addons, meta.type, request, genre);
    if (!ref) return [];
    const { owner, visible } = request;
    const { transportUrl: transport, manifest: { id: manifest } } = ref.addon;
    const type = meta.type;
    const url = catalogUrl(ref, { genre });
    // A cast hop may outlive the initiating Detail page, never the exact genre source or grant.
    const locks = liveLocks();
    const permits = locks.forSource(ref.addon);
    if (!permits(meta)) return [];
    const source = () => locks.current() && ref.addon.transportUrl === transport && ref.addon.manifest.id === manifest &&
      owner(transport) && catalogUrl(ref, { genre }) === url &&
      genreSource([ref.addon], type, { owner, visible }, genre)?.def === ref.def;
    const current = () => !request.signal.aborted && request.current() && source();
    if (!current()) return [];
    const data = await boundedJson(url, 2 * 1024 * 1024, request.signal) as CatalogResponse;
    if (!current()) return [];
    const rows = Array.isArray(data.metas) ? data.metas : [];
    if (rows.length > 1024) return [];
    const index = recommendationIndex();
    index.observe(meta, seed);
    let withheld = 0;
    // Read every identity before the 18-card limit. Even an unflagged duplicate or a row
    // without credits may bridge an earlier title to a later veto or a hidden video ID.
    for (const row of rows) {
      if (row?.type !== type || !catalogText(row.id) || row.id.length > 256) continue;
      const facts = recommendationFacts(row);
      if (!facts && ++withheld > 64) return [];
      index.observe(row, facts);
    }
    const initial = index.group(meta.id)!;
    if (initial.blocked) return [];
    const seen = new Set([meta.id]);
    const results: MetaItem[] = [];
    const remaining: MetaItem[] = [];
    const ids = new Map([[meta.id, [...initial.ids]]]);
    for (const row of validMetas(rows)) {
      if (row.type !== type || seen.has(row.id) || !permits(row)) continue;
      const group = index.group(row.id);
      if (!group || [...group.ids].some(id => !permits({ id }))) continue;
      seen.add(row.id);
      if (!group.blocked && group !== initial) {
        const item = detailMeta(row, type, row.id, ref.addon);
        if (item) {
          // The player and shared-cast rail keep their existing initial selection.
          (seen.size <= 19 ? results : remaining).push(item);
          ids.set(item.id, [...group.ids]);
        }
      }
    }
    request.admitted?.({ current: source, aliases: id => ids.get(id) ?? [], remaining });
    return results;
  } catch {
    return [];
  }
}

export function recommendationKey(item: MetaItem): string {
  return JSON.stringify([item.type, item.id]);
}

/** Keep the seed attached to the exact genre result that supplied a card.
 *  Rebuild in seed order as each list arrives, without waiting for a slow neighbour. */
export interface TopPick { item: MetaItem; seed: MetaItem }

export async function fetchTopPicks(
  addons: Addon[],
  seeds: MetaItem[],
  excludeIds: Set<string>,
  current: (seed: MetaItem) => boolean,
  publish: (picks: TopPick[]) => void,
  request: RecommendationSources,
): Promise<MetaItem[]> {
  if (!request?.owner || !request.signal || request.signal.aborted) return [];
  const available = new Set(["movie", "series"].filter(type => genreSource(addons, type, request)));
  const top = seeds.filter(seed => available.has(seed.type)).slice(0, 4);
  const lists: MetaItem[][] = top.map(() => []);
  let picks: TopPick[] = [];
  await Promise.all(top.map(async (seed, index) => {
    const owns = () => !request.signal.aborted && current(seed);
    const meta = await fetchMeta(addons, seed.type, seed.id, { ...request, current: owns });
    if (!meta || !owns()) return;
    const matches = await fetchSimilar(meta, addons, { ...request, current: owns });
    if (!owns()) return;
    lists[index] = matches;
    const live = top.map(current);
    const seen = new Set(excludeIds);
    picks = [];
    for (let rank = 0; rank < 18; rank++) {
      for (const [slot, list] of lists.entries()) {
        const item = list[rank];
        if (!item || !live[slot]) continue;
        const key = recommendationKey(item);
        if (seen.has(key)) continue;
        seen.add(key);
        picks.push({ item, seed: top[slot] });
      }
    }
    publish(picks);
  }));
  return picks.slice(0, 18).map(pick => pick.item);
}

// ---- Search ------------------------------------------------------------------------------------

/** Keep the first eligible provider for each requested type. */
export function searchableRefs(addons: Addon[], types: string[], query?: string,
  allowed: (ref: CatalogRef) => boolean = () => true): CatalogRef[] {
  const refs = catalogRefs(addons, "search");
  return [...new Set(types.map(searchType))]
    .map(type => refs.find(ref => searchType(ref.def.type) === type && acceptsSearch(ref, query) && allowed(ref)))
    .filter((r): r is CatalogRef => r !== undefined);
}

/** Fetch one searchable catalog's page of results for `query`, with an optional `skip` for paging.
 *  Validated + empty on failure, so one bad add-on never breaks the merged results grid. */
export async function fetchSearchPage(ref: CatalogRef, query: string, skip = 0, current = () => true, signal?: AbortSignal): Promise<MetaItem[]> {
  const locks = liveLocks();
  const permits = locks.forSource(ref.addon);
  const allowed = () => current() && (!locks.available || locks.current()) && acceptsSearch(ref, query) && acceptsOffset(ref.def, skip);
  if (!allowed() || !permits({ type: ref.def.type })) return [];
  const extra: Record<string, string | number> = { search: query };
  if (skip > 0) extra.skip = skip;
  try {
    const data = await resourceJson<CatalogResponse>(catalogUrl(ref, extra), allowed, { signal, privateCatalog: true });
    return allowed() ? catalogCards(data.metas, permits) : [];
  } catch {
    return [];
  }
}

// ---- Meta --------------------------------------------------------------------------------------

interface MetadataRead {
  owner?: (transport: string) => boolean;
  signal?: AbortSignal;
}
/** Only an open detail page may retain the remaining candidates for a later viewer action. */
interface DetailRequest extends MetadataRead {
  onDemand?: boolean | ((value: unknown) => boolean);
  acceptsStation?: (transport: string) => boolean;
  focused?: boolean;
  current(): boolean;
  remaining?(addons: Addon[]): void;
  received?(addon: Addon, incomplete: boolean): void;
  stationMeta?(transport: string, meta: MetaItem): void;
}

// Duplicate resource declarations cannot hide a refusal behind an earlier permissive entry.
export function recordingInstallationDenied(addon: Addon, type: string, id: string, catalog?: AddonCatalogDef): boolean {
  const { manifest } = addon;
  return recordingDenied(addon) || manifestRecordingDenied(manifest) || recordingDenied(manifest) ||
    resourceDenied(manifest, type, id, recordingDenied, catalog);
}

function onDemandEntry(row: unknown, visible?: ResourceRead["onDemand"]) {
  return (typeof visible !== "function" || visible(row)) && onDemandAllowed(row) && !(row && typeof row === "object" && "type" in row &&
    typeof row.type === "string" && isLiveType(row.type.trim()));
}

export function onDemandPermitted(addon: Addon, type: string, id: string, catalog?: AddonCatalogDef) {
  return onDemandAllowed(addon) && onDemandAllowed(addon.manifest) && (!catalog || onDemandAllowed(catalog)) &&
    !resourceDenied(addon.manifest, type, id, row => !onDemandAllowed(row), catalog);
}

export function stationPermitted(addon: Addon, type: string, id: string, catalog: AddonCatalogDef) {
  return stationAllowed(addon) && stationAllowed(addon.manifest) && stationAllowed(catalog) &&
    !resourceDenied(addon.manifest, type, id, row => !stationAllowed(row), catalog);
}

function resourceDenied(manifest: AddonManifest, type: string, id: string, denied: (row: unknown) => boolean,
    catalog?: AddonCatalogDef) {
  return !!manifest.resources?.some(resource => {
    if (typeof resource === "string") return false;
    const listing = resource.name === "catalog" && catalog;
    if (!listing && resource.name !== "meta" && resource.name !== "stream") return false;
    if (resource.types?.length && !resource.types.includes(listing ? listing.type : type)) return false;
    if (resource.idPrefixes?.length && !resource.idPrefixes.some(prefix => (listing ? listing.id : id).startsWith(prefix))) return false;
    return denied(resource);
  });
}

interface MetadataFlight {
  recordingBlocked?: boolean;
  stationHidden?: boolean;
  owner?: (transport: string) => boolean;
  controller: AbortController;
  waiting: Map<(text: string | null) => void, () => boolean>;
}
const metadataFlights = new Map<string, MetadataFlight>();

function startMetadata(key: string, url: string, owner: MetadataRead["owner"], generation: symbol, live: boolean): MetadataFlight {
  const controller = new AbortController();
  const flight: MetadataFlight = { controller, owner, waiting: new Map() };
  if (owner) metadataFlights.set(key, flight);
  const finish = (body: string | null) => {
    if (metadataFlights.get(key) === flight) metadataFlights.delete(key);
    for (const resolve of flight.waiting.keys()) resolve(body);
    flight.waiting.clear();
  };
  // Retire waiters even when a transport ignores abort. Their grant decides whether to fall back.
  controller.signal.addEventListener("abort", () => finish(null), { once: true });
  void fetchJson<string>(url, generation, controller, (text, headers, redirected) => {
    flight.recordingBlocked = live && recordingMetadataDenied(text, headers, redirected);
    flight.stationHidden = live && (redirected || !stationHeaders(headers) ||
      (flight.recordingBlocked && readStrictJson(text, 12) === undefined));
    return text;
  }, {
    redirect: "error", credentials: "omit", referrerPolicy: "no-referrer",
  }, () => [...flight.waiting.values()].some(active => active())).then(finish, () => finish(null));
  return flight;
}

/** Only the pending response text is shared. Each consumer parses its own tree, validates the
 *  title and walks its own remaining providers. No response, failure or address is persisted. */
async function readMetadata(addon: Addon, url: string, type: string, id: string, generation: symbol, request?: DetailRequest) {
  const live = isLiveType(type);
  function parse(text: string, blocked: boolean, hidden = false) {
    const data = JSON.parse(text) as MetaResponse;
    if (blocked && data && typeof data === "object") refuseRecording(data);
    if (hidden && data && typeof data === "object") hideStation(data);
    return data;
  }
  if (!request) return fetchJson<MetaResponse>(url, generation, undefined, (text, headers, redirected) =>
    parse(text, live && recordingMetadataDenied(text, headers, redirected)));
  // The generic shared text flight cannot attest the headers of a bound visit.
  if (request.onDemand) return resourceJson<MetaResponse>(url, request.current,
    { signal: request.signal, onDemand: true }, undefined, generation);
  const { transportUrl, manifest } = addon;
  const key = JSON.stringify([transportUrl, manifest.id, manifest.version, type, id, globalThis.navigator?.languages]);
  const pending = request.owner && metadataFlights.get(key);
  if (pending && !pending.owner?.(transportUrl)) pending.controller.abort();
  // Focus gets one small, no-store metadata document. A read already in progress for this viewer
  // can supply it instead. Never queue speculative work behind foreground readers.
  if (request.focused && (!pending || pending.controller.signal.aborted)) {
    if (!availableReaders || transportUrl !== CINEMETA_URL || !request.owner?.(transportUrl)) return null;
    return resourceJson<MetaResponse>(url, request.current, { signal: request.signal, privateCatalog: true, focusedTitle: true }, undefined, generation);
  }
  const flight = pending && !pending.controller.signal.aborted ? pending : startMetadata(key, url, request.owner, generation, live);
  const { signal } = request;
  const text = await new Promise<string | null>(resolve => {
    function done(value: string | null) {
      signal?.removeEventListener("abort", cancel);
      resolve(value);
    }
    function cancel() {
      flight.waiting.delete(done);
      done(null);
      if (!flight.waiting.size) {
        if (metadataFlights.get(key) === flight) metadataFlights.delete(key);
        flight.controller.abort();
      }
    }
    flight.waiting.set(done, () => request.current() && (!request.owner || request.owner(transportUrl)));
    if (signal?.aborted) cancel();
    else signal?.addEventListener("abort", cancel, { once: true });
  });
  if (request.focused && text && (text.length > FOCUS_BYTES || new TextEncoder().encode(text).length > FOCUS_BYTES)) return null;
  return text === null ? null : parse(text, !!flight.recordingBlocked, flight.stationHidden);
}

const creditCategories = new Set(creditFields.map(key => key.toLowerCase()));

export function detailMeta(meta: MetaItem, type: string, id: string, provider?: Addon): MetaItem | null {
  if (meta.type !== type || meta.id !== id || typeof meta.name !== "string" || !meta.name.trim()) return null;
  const item = { ...meta };
  if (typeof item.imdbRating === "number" && item.imdbRating > 0 && item.imdbRating <= 10) {
    item.imdbRating = String(item.imdbRating);
  }
  for (const key of ["poster", "background", "logo", "description", "releaseInfo", "imdbRating", "runtime"] as const) {
    if (typeof item[key] !== "string") delete item[key];
  }
  item.genres = Array.isArray(meta.genres) ? meta.genres.filter(g => typeof g === "string") : [];
  item.detailCredits = detailCredits(meta, provider);
  for (const key of creditFields) Reflect.deleteProperty(item, key);
  item.links = Array.isArray(meta.links) ? meta.links.filter(l => typeof l?.name === "string" &&
    typeof l.category === "string" && !creditCategories.has(l.category.trim().toLowerCase())) : [];
  // Filtering out a malformed restriction link must never turn it into permission for
  // search hints, original artwork, Home covers or episode credits. Keep no raw link.
  if (Array.isArray(meta.links) && meta.links.length !== item.links.length &&
      !recommendationFacts({ links: meta.links.filter(link => typeof link?.name !== "string") }, true)) {
    Object.assign(item, { hidden: true });
  }
  item.trailerStreams = Array.isArray(meta.trailerStreams) ? meta.trailerStreams.filter(s => !hasArchive(s) && typeof s?.ytId === "string") : [];
  return item;
}

/** Fetch a single title's full meta (description, videos/episodes, links) from the first add-on that
 *  serves `meta` for this id. Returns null when no add-on can resolve it. */
export async function fetchMeta(addons: Addon[], type: string, id: string, detail?: DetailRequest): Promise<MetaItem | null> {
  const locks = liveLocks();
  const seen = new Set<string>();
  const candidates = addons.filter(addon => {
    if (!supportsResource(addon, "meta", type, id) || (detail?.onDemand && !onDemandPermitted(addon, type, id)) ||
        (!locks.forSource(addon)({ type, id }) && !detail?.acceptsStation?.(addon.transportUrl))) return false;
    if (!detail) return true;
    const base = addonBaseDir(addon.transportUrl);
    if (seen.has(base)) return false;
    seen.add(base);
    return true;
  });
  const generation = healthGeneration("addons");
  for (const [index, addon] of candidates.entries()) {
    const transport = addon.transportUrl;
    const current = () => (!locks.available || locks.current()) && (!detail || (!detail.signal?.aborted && detail.current() &&
      addon.transportUrl === transport && (!detail.owner || detail.owner(transport))));
    if (!current()) return null;
    const base = addonBaseDir(transport);
    try {
      const url = `${base}/meta/${encodeURIComponent(type)}/${encodeId(id)}.json`;
      const data = await readMetadata(addon, url, type, id, generation, detail);
      if (!current()) return null;
      if (!data?.meta || (detail?.onDemand && !onDemandEntry(data.meta))) continue;
      let incomplete = false;
      if (detail?.onDemand && Array.isArray(data.meta.videos)) {
        const videos = data.meta.videos;
        if (videos.length > 4096) continue;
        const refused = new Set(videos.filter(video => !onDemandEntry(video, detail.onDemand) ||
          !recommendationFacts(video)).map(video => video?.id));
        if (refused.size) {
          if (type !== "series") continue;
          data.meta = { ...data.meta, videos: videos.filter(video => !refused.has(video?.id)) };
          incomplete = true;
        }
      }
      if (typeof detail?.onDemand === "function" && !detail.onDemand(data.meta)) continue;
      if (locks.restricted && detail?.acceptsStation?.(transport)) {
        if (!locks.stationResponse(addon)(data.meta)) continue;
      } else if (locks.restricted) {
        const permits = locks.forSource(addon);
        if (type === "series" && Array.isArray(data.meta.videos)) {
          const episodes = data.meta.videos.filter(permits);
          incomplete ||= episodes.length !== data.meta.videos.length;
          if (incomplete) data.meta = { ...data.meta, videos: episodes };
        }
        if (!permits(data.meta)) continue;
      }
      const meta = detail ? detailMeta(data.meta, type, id, addon) : data.meta;
      if (!meta) continue;
      if (isLiveType(type) && typeof meta === "object" &&
          (recordingDenied(data) || recordingDenied(data.meta) || recordingInstallationDenied(addon, type, id))) refuseRecording(meta);
      if ((type === "movie" || type === "series") && releaseWithheld(data)) withholdRelease(meta);
      detail?.received?.(addon, incomplete);
      if (detail?.stationMeta && isLiveType(type)) {
        if (!stationAllowed(data) || !stationAllowed(data.meta)) hideStation(meta);
        else detail.stationMeta(transport, meta);
      }
      if (type === "series") detail?.remaining?.(candidates.slice(index + 1));
      return meta;
    } catch {
      // Try the next add-on that claims to serve this meta.
    }
  }
  return null;
}

// ---- Streams -----------------------------------------------------------------------------------

/** One add-on's stream response for a title/episode, kept grouped so the UI can label + filter. */
export interface StreamGroup {
  addonName: string;
  transportUrl: string;
  streams: Stream[];
  recordingBlocked?: true;
  /** A discarded or redacted row cannot be compared with a direct episode file. */
  incompleteIdentity?: true;
  /** A short, safe explanation for an empty group. Raw provider data never goes in this field. */
  issue?: string;
}

// Only validate fields consumed by the client. Keep non-URL routes and unknown extension data intact.
function isStreamRow(row: Stream): boolean {
  if (!row || typeof row !== "object" || Array.isArray(row)) return false;
  const hints = row.behaviorHints;
  if (hints != null && (typeof hints !== "object" || Array.isArray(hints) ||
      (hints.notWebReady != null && typeof hints.notWebReady !== "boolean"))) return false;
  return [row.url, row.name, row.title, row.description, row.externalUrl, row.ytId, row.infoHash,
    hints?.filename, hints?.bingeGroup].every(value => value == null || typeof value === "string");
}

/** Prefer the movie's explicit video ID only where the installation accepts it. */
export function streamRequestID(addon: Addon, type: string, id: string, movieVideoID?: string): string | undefined {
  if (type === "movie" && movieVideoID && supportsResource(addon, "stream", type, movieVideoID)) return movieVideoID;
  return supportsResource(addon, "stream", type, id) ? id : undefined;
}

interface PlaybackIdentity {
  acceptsStation?: (transport: string) => boolean;
  titleId?: string;
  movieVideoID?: string;
}

interface StreamListing extends ResourceRead, PlaybackIdentity {
  current: () => boolean;
  onGroup?: (group: StreamGroup, pending: number) => void;
  watchedInstallation?: (transport: string) => boolean;
  continuingUntil?: number;
}

// A lost request and its second attempt share one deadline and one result.
// Keep the original alive while its replacement is in flight.
async function continuingStreams(listing: StreamListing, until: number,
  read: (input: ResourceRead) => Promise<StreamResponse>): Promise<StreamResponse> {
  if (until - performance.now() <= 25_000) return read(listing);
  const controller = new AbortController();
  const cancel = () => controller.abort();
  listing.signal?.addEventListener("abort", cancel, { once: true });
  const ask = (again: boolean) => read({ ...listing, signal: controller.signal, refind: again || listing.refind,
    get foreground() { return listing.foreground; } });
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    const first = ask(false);
    const result = await Promise.race([first.then(data => ({ data })),
      new Promise<null>(resolve => { timer = setTimeout(() => resolve(null), 25_000); })]);
    if (result) return result.data;
    if (controller.signal.aborted || !listing.current() || performance.now() >= until) return await first;
    const usable = async (answer: Promise<StreamResponse>) => {
      const data = await answer;
      if (!Array.isArray(data?.streams) || !data.streams.some(isStreamRow)) throw new ProviderError("No sources");
      return data;
    };
    try { return await Promise.any([usable(first), usable(ask(true))]); }
    catch { return await first; }
  } finally {
    clearTimeout(timer);
    listing.signal?.removeEventListener("abort", cancel);
    cancel();
  }
}

/** Keep the success-only projection for standalone callers. A mounted listing also receives
 *  empty and failed installations, in the original order, for explicit single-provider retry. */
export async function fetchStreams(addons: Addon[], type: string, id: string,
  listing?: StreamListing): Promise<StreamGroup[]> {
  const locks = liveLocks();
  const current = () => (!locks.available || locks.current()) && (!listing || (!listing.signal?.aborted && listing.current()));
  const seen = new Set<string>();
  const target = (addon: Addon) => {
    const request = streamRequestID(addon, type, id, listing?.movieVideoID);
    if (typeof listing?.onDemand === "function" &&
        !listing.onDemand({ id, metaId: listing.titleId, videoId: request, defaultVideoId: listing.movieVideoID })) return;
    if (listing?.onDemand && (!onDemandPermitted(addon, type, id) ||
        (request && request !== id && !onDemandPermitted(addon, type, request)))) return;
    if (locks.restricted && !listing?.acceptsStation?.(addon.transportUrl) &&
        !locks.forSource(addon)({ type, id, metaId: listing?.titleId, videoId: request, defaultVideoId: listing?.movieVideoID })) return;
    return request;
  };
  const candidates: { addon: Addon; requestID: string }[] = [];
  for (const addon of addons) {
    if (seen.has(addon.transportUrl)) continue;
    const requestID = target(addon);
    if (requestID === undefined) continue;
    seen.add(addon.transportUrl);
    candidates.push({ addon, requestID });
  }
  const generation = healthGeneration("addons");
  // A malformed or protected duplicate may disappear from the display projection. Keep
  // its refusal for the same media path across this listing, including URL aliases.
  // Mark matching rows before any onGroup callback, even if a later provider returns
  // a veto without a usable display row or the viewer stops waiting for the others.
  const recordingRows = new Map<string, Stream[] | false>();
  const mediaPath = (raw: string) => {
    try { const url = new URL(raw); return url.origin + decodeURIComponent(url.pathname); }
    catch { return raw; }
  };
  let pending = candidates.length;
  const read = async ({ addon, requestID }: typeof candidates[number]): Promise<StreamGroup | null> => {
    const { transportUrl, manifest: { name: addonName } } = addon;
    let recovering = false;
    const active = () => current() && addon.transportUrl === transportUrl && target(addon) === requestID &&
      (!recovering || supportsResource(addon, "stream", type, id));
    let group: StreamGroup;
    try {
      const url = (video: string) => `${addonBaseDir(transportUrl)}/stream/${encodeURIComponent(type)}/${encodeId(video)}.json`;
      // Only the watched installation or a sole provider, even after reconfiguration,
      // gets the longer deadline. Alternate IDs and retries share that same budget.
      const until = listing?.continuingUntil;
      const continuing = until !== undefined && (listing?.watchedInstallation?.(transportUrl) || candidates.length === 1);
      const deadline = continuing ? until : requestID !== id ? performance.now() + REQUEST_TIMEOUT_MS : undefined;
      let blocked = false, hidden = false;
      const observe = isLiveType(type) ? (headers: Headers, redirected: boolean) => {
        blocked ||= redirected || !recordingHeaders(key => headers.get(key));
        hidden ||= redirected || !stationHeaders(headers);
      } : undefined;
      const inspect = observe ? (strict: boolean) => { blocked ||= !strict; hidden ||= !strict; } : undefined;
      const ask = (read?: ResourceRead) =>
        resourceJson<StreamResponse>(url(requestID), active, read, deadline, generation, observe, inspect);
      let data = continuing && listing && !observe && (type === "movie" || type === "series")
        ? await continuingStreams(listing, until, ask) : await ask(listing);
      // Some installations advertise both IDs but only populate the catalog one.
      if (requestID !== id && Array.isArray(data?.streams) && !data.streams.length && active() &&
          supportsResource(addon, "stream", type, id)) {
        recovering = true;
        data = await resourceJson<StreamResponse>(url(id), active, listing, deadline, generation, observe, inspect);
      }
      if (!Array.isArray(data?.streams)) throw new ProviderError("Invalid response");
      if (observe) {
        blocked ||= recordingDenied(data) || recordingInstallationDenied(addon, type, id);
        for (const row of data.streams) if (typeof row?.url === "string" &&
            (blocked || !isStreamRow(row) || hasArchive(row) || recordingDenied(row))) {
          const key = mediaPath(row.url);
          const earlier = recordingRows.get(key);
          if (earlier) earlier.forEach(refuseRecording);
          recordingRows.set(key, false);
        }
      }
      let rows = !locks.restricted ? data.streams : data.streams.filter(
        listing?.acceptsStation?.(transportUrl) ? locks.stationResponse(addon) : locks.forSource(addon));
      if (listing?.onDemand) {
        // A second signed locator for a refused path cannot reinstate it.
        const refused = new Set(data.streams.flatMap(row => typeof row?.url === "string" &&
          !onDemandEntry(row, listing.onDemand) ? [mediaPath(row.url)] : []));
        rows = rows.filter(row => onDemandEntry(row, listing.onDemand) && (!row.url || !refused.has(mediaPath(row.url))));
      }
      const streams = rows.map(displayStream).filter(isStreamRow);
      if (!streams.length) throw new ProviderError(data.streams.length ? "Invalid sources" : "No sources");
      if (observe) for (const row of streams) if (row.url) {
        const key = mediaPath(row.url);
        const previous = recordingRows.get(key);
        if (previous === false) refuseRecording(row);
        else if (previous) previous.push(row);
        else recordingRows.set(key, [row]);
      }
      group = { addonName, transportUrl, streams };
      if (type === "series" && (streams.length !== data.streams.length ||
          streams.some((row, index) => row !== rows[index]))) group.incompleteIdentity = true;
      if (observe && (hidden || !stationAllowed(data))) streams.forEach(hideStation);
      if (blocked) group.recordingBlocked = true;
    } catch (error) {
      return listing && active() ? { addonName, transportUrl, streams: [], issue: providerIssue(error) } : null;
    } finally {
      pending--;
    }
    // Preview only whole, validated responses. The final result stays in configured order.
    if (listing?.onGroup && active()) listing.onGroup(group, pending);
    return group;
  };
  // Start the only installation eligible for Next in the first batch without moving its row.
  const watched = listing?.watchedInstallation;
  const index = watched ? candidates.findIndex(({ addon }) => watched(addon.transportUrl)) : -1;
  const priority = index >= availableReaders ? read(candidates[index]) : null;
  const groups = await Promise.all(candidates.map((entry, i) => i === index && priority ? priority : read(entry)));
  if (!current()) return [];
  return groups.filter((g): g is StreamGroup => g !== null);
}

// ---- Subtitles ---------------------------------------------------------------------------------

/** One subtitle option from a subtitles add-on (OpenSubtitles-style): a downloadable SRT/VTT + its lang. */
export interface SubtitleTrack {
  id: string;
  url: string;
  lang: string;
  /** Display the role only after the viewer's language filter admits this file. */
  forcedLines?: true;
  /** One-based position in this title's eligible add-ons, assigned locally for multi-source listings. */
  sourceNumber?: number;
  /** Menu label: the language, numbered when the listing keeps several files of it ("FR 1", "FR 2"). */
  label?: string;
}

// Only an installation with one result for this language can be a stable series choice.
// Track IDs, result positions and URLs can change on every episode. A listing cannot
// assert its own origin, including when another result was dropped by the display cap.
const subtitleOrigins = new WeakMap<SubtitleTrack, { episode: string; installation: string }>();
export function subtitleInstallation(track: SubtitleTrack, episode: string): string | undefined {
  const origin = subtitleOrigins.get(track);
  return origin?.episode === episode ? origin.installation : undefined;
}

/** Keep up to WEB_MAX_PER_LANGUAGE files per language and WEB_MAX_TRACKS in total, in the order given, as
 *  fresh objects carrying only the known fields. Each is labelled by its language and, when several files
 *  of that language are kept, its number in the list ("EN", or "FR 1", "FR 2"). */
export function keepSubtitleTracks(tracks: SubtitleTrack[], sourceNumber?: (track: SubtitleTrack) => number): SubtitleTrack[] {
  const perLanguage = new Map<string, number>();
  const kept: Array<{ track: SubtitleTrack; key: string; lang: string; number: number }> = [];
  for (const track of tracks) {
    if (kept.length >= WEB_MAX_TRACKS) break;
    const lang = captionLanguage(track.lang, track.label);
    const key = lang.toLowerCase();
    const number = (perLanguage.get(key) ?? 0) + 1;
    if (number > WEB_MAX_PER_LANGUAGE) continue;
    perLanguage.set(key, number);
    kept.push({ track, key, lang, number });
  }
  return kept.map(({ track, key, lang, number }) => {
    const language = lang.toUpperCase();
    // A release name can signal forced lines. Only the role belongs in the menu.
    const info = track as SubtitleTrack & { subtitleFileName?: unknown; forced?: unknown };
    const forced = info.forced === true || (typeof info.subtitleFileName === "string" &&
      info.subtitleFileName.length <= 512 && /(?:^|[^\p{L}\p{N}])forced(?:$|[^\p{L}\p{N}])/iu.test(info.subtitleFileName));
    const accessible = (track as { sdh?: unknown }).sdh === true ||
      (track as { hearingImpaired?: unknown }).hearingImpaired === true || sdhCaption({ label: track.label }) ||
      (typeof info.subtitleFileName === "string" && info.subtitleFileName.length <= 512 && sdhCaption({ label: info.subtitleFileName }));
    const result: SubtitleTrack = {
      id: typeof track.id === "string" ? track.id : track.url,
      ...(forced ? { forcedLines: true } : {}),
      ...(sourceNumber ? { sourceNumber: sourceNumber(track) } : {}),
      url: track.url,
      lang,
      label: ((perLanguage.get(key) ?? 0) > 1 ? `${language} ${number}` : language) + (accessible ? " · SDH" : ""),
    };
    const origin = subtitleOrigins.get(track);
    if (origin) subtitleOrigins.set(result, origin);
    return result;
  });
}

/** Fetch subtitle options for a title/episode from every add-on that serves `subtitles` for `type`,
 *  keeping a few files per language (keepSubtitleTracks) so the player adds a sane number of <track>s
 *  and the viewer has another file to pick by hand. Empty on failure. `id` is the title id for movies,
 *  or the episode video id (ttSeries:S:E) for series. */
export async function fetchSubtitles(addons: Addon[], type: string, id: string,
  selection?: PlaybackIdentity & { current?: () => boolean }): Promise<SubtitleTrack[]> {
  const locks = liveLocks();
  const current = () => locks.current() && (!selection?.current || selection.current());
  const target = { type, id, metaId: selection?.titleId, defaultVideoId: selection?.movieVideoID };
  const eligible = (addon: Addon) => supportsResource(addon, "subtitles", type, id) &&
    (selection?.acceptsStation?.(addon.transportUrl) || locks.forSource(addon)(target));
  if (!current()) return [];
  const candidates = addons.filter(eligible);
  const groups = await Promise.all(
    candidates.map(async (addon): Promise<SubtitleTrack[]> => {
      const { transportUrl } = addon;
      const base = addonBaseDir(transportUrl);
      const url = `${base}/subtitles/${encodeURIComponent(type)}/${encodeId(id)}.json`;
      try {
        const data = await fetchJson<{ subtitles?: SubtitleTrack[] }>(url);
        if (!current() || addon.transportUrl !== transportUrl || !eligible(addon)) return [];
        const permits = selection?.acceptsStation?.(transportUrl) ? locks.stationResponse(addon) : locks.forSource(addon);
        const tracks = (data.subtitles ?? []).filter(
          (s) => s && typeof s.url === "string" && typeof s.lang === "string" && /^https?:\/\//i.test(s.url) && permits(s),
        );
        if (type === "series" && tracks.length && tracks.length <= 512 && addon.transportUrl.length <= 4096 &&
            typeof addon.manifest.id === "string" && addon.manifest.id.trim() && addon.manifest.id.length <= 256 &&
            !/[\uD800-\uDFFF]/u.test(addon.manifest.id + addon.transportUrl)) {
          const installation = canonicalJSONHashSync([addon.transportUrl, addon.manifest.id], "series-installation-v1");
          const seen = new Map<string, SubtitleTrack | null>();
          for (const track of tracks) {
            const lang = baseLanguage(track.lang);
            seen.set(lang, seen.has(lang) ? null : track);
          }
          for (const track of seen.values()) if (track) subtitleOrigins.set(track, { episode: id, installation });
        }
        return tracks;
      } catch {
        return [];
      }
    }),
  );
  if (!current()) return [];
  // Identify only retained matches, without carrying provider URLs, names or self-reported origins.
  const kept = keepSubtitleTracks(groups.flat(), groups.length > 1
    ? track => groups.findIndex(group => group.includes(track)) + 1 : undefined);
  return noteSubtitleOwners(kept, candidates);
}
