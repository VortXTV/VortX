// MDBList cross-provider ratings (IMDb / Rotten Tomatoes / TMDB) for the detail page, shown only when the
// user has set an MDBList key in Settings. Ported from the Apple MDBListClient. api.mdblist.com permits
// browser CORS, so the web client calls it directly with the user's key (no proxy). Fails soft (returns
// null) so a missing / invalid key or a network hiccup never breaks the page.

import { readCappedBytes, readProviderText } from "./responseBytes";
import { healthGeneration, measureService } from "./serviceHealth";

export interface Ratings {
  imdb?: number; // native 0-10
  rottenTomatoes?: number; // 0-100
  tmdb?: number; // 0-100
}

const HOST = "https://api.mdblist.com";

/** Ratings for an IMDb id (tt...). `type` is the Stremio type; MDBList keys series under "show". */
export async function fetchRatings(imdbID: string, type: string, key: string): Promise<Ratings | null> {
  if (!key || !imdbID.startsWith("tt")) return null;
  const mediaType = type === "series" ? "show" : "movie";
  const url = `${HOST}/imdb/${mediaType}/${encodeURIComponent(imdbID)}?apikey=${encodeURIComponent(key)}`;
  const health = measureService("mdblist");
  try {
    const resp = await fetch(url);
    health?.finish(statusWithQuota(resp));
    if (!resp.ok) return null;
    const root = JSON.parse(await readProviderText(resp)) as { ratings?: { source?: string; value?: number | null }[] };
    const bySource: Record<string, number> = {};
    for (const e of root.ratings ?? []) {
      if (typeof e?.source === "string" && typeof e.value === "number") bySource[e.source] = e.value;
    }
    const out: Ratings = {};
    if (typeof bySource.imdb === "number") out.imdb = bySource.imdb;
    if (typeof bySource.tomatoes === "number") out.rottenTomatoes = Math.round(bySource.tomatoes);
    if (typeof bySource.tmdb === "number") out.tmdb = Math.round(bySource.tmdb);
    return out.imdb != null || out.rottenTomatoes != null || out.tmdb != null ? out : null;
  } catch {
    health?.finish("unanswered");
    return null;
  }
}

/** "IMDb 8.8  ·  RT 87%  ·  TMDB 83%" from whatever providers are present. */
export function ratingsText(r: Ratings): string {
  const parts: string[] = [];
  if (r.imdb != null) parts.push(`IMDb ${r.imdb.toFixed(1)}`);
  if (r.rottenTomatoes != null) parts.push(`RT ${r.rottenTomatoes}%`);
  if (r.tmdb != null) parts.push(`TMDB ${r.tmdb}%`);
  return parts.join("  ·  ");
}

// Key-only MDBList lists: the viewer's own lists, read with the key they saved for ratings, shown in the Library.
// The web twin of Apple MDBListUserLists.swift and Android MdbListUserLists.kt; all three run the shared vectors in
// test-fixtures/mdblist-user-lists.json. Endpoints and shapes follow MDBList's public API reference
// (api.mdblist.com/docs, OpenAPI schema at /schema/?format=json), read on 2026-12-13: GET /lists/user returns an
// array of lists; GET /lists/{listid}/items returns { movies, shows, pagination } with cursor paging; successful
// responses carry X-RateLimit-Limit, X-RateLimit-Remaining and X-RateLimit-Reset; 401 is a missing or invalid key and
// 429 the daily or five minute limit. A browser only sees those headers when MDBList exposes them over CORS; when
// it does not, the quota line simply stays hidden.

export const MDBLIST_API_HOST = "api.mdblist.com";
/** Device-local on every platform (per profile on the web): the list ids the viewer chose to show, as JSON. */
export const MDBLIST_SHOWN_LISTS_KEY = "vortx.mdblist.shownLists";
export const MDBLIST_MAX_SHOWN_LISTS = 10;
export const MDBLIST_ITEM_CAP = 150;
export const MDBLIST_MAX_PAGES = 10;
/** A request with no answer by then is given up and reads as a network failure, as on the apps. */
export const MDBLIST_REQUEST_TIMEOUT_MS = 20_000;
const MDBLIST_MAX_PAGE_LIMIT = 1000;
const MDBLIST_MAX_RESPONSE_CHARS = 4 * 1024 * 1024;
const MDBLIST_ROW_ID_PREFIX = "imported:mdblist:list:";

export const MDBLIST_KIDS_MESSAGE = "MDBList lists are not shown on Kids profiles.";
export const MDBLIST_NO_LISTS_MESSAGE = "Your MDBList account has no lists yet. Lists you make on MDBList show up here.";

export type MdblistFailure =
  | "missingKey" | "invalidKey" | "dailyLimit" | "rateLimited" | "forbidden" | "unavailable" | "network" | "badResponse";

const FAILURE_COPY: Record<MdblistFailure, string> = {
  missingKey: "Add your MDBList API key in Settings to see your lists here.",
  invalidKey: "MDBList did not accept your API key. Check it in Settings and try again.",
  dailyLimit: "Your MDBList requests for today are used up. Your lists load again after midnight UTC.",
  rateLimited: "MDBList is busy right now. Try again in a few minutes.",
  forbidden: "MDBList would not share these lists with this key.",
  unavailable: "MDBList is not responding right now. Try again later.",
  network: "Could not reach MDBList. Check your connection and try again.",
  badResponse: "MDBList sent something VortX could not read. Try again later.",
};

/** The copy every platform shows for a failure, word for word. */
export function mdblistFailureMessage(failure: string): string | undefined {
  return Object.prototype.hasOwnProperty.call(FAILURE_COPY, failure) ? FAILURE_COPY[failure as MdblistFailure] : undefined;
}

export interface MdblistUserList {
  id: number;
  name: string;
  slug: string;
  itemCount: number;
  /** Missing privacy is treated as private, the safe end. */
  isPrivate: boolean;
  owner: string | null;
}

export interface MdblistQuota {
  limit: number | null;
  remaining: number;
  resetEpochSeconds: number | null;
}

export interface MdblistItemEntry {
  imdb: string | null;
  tmdb: number | null;
  type: "movie" | "series";
  title: string | null;
  year: number | null;
}

export type MdblistResult<T> = { ok: true; value: T } | { ok: false; failure: MdblistFailure };

/** The slice of a fetch Response this file reads, so tests can hand in plain objects. */
export interface MdblistHttpResponse {
  status: number;
  type?: string;
  headers: { get(name: string): string | null };
  text(): Promise<string>;
}
export type MdblistFetch = (url: string, init: RequestInit) => Promise<MdblistHttpResponse>;

const defaultFetch: MdblistFetch = async (url, init) => {
  const response = await fetch(url, init);
  return {
    status: response.status, type: response.type, headers: response.headers,
    async text() {
      if (response.status === 206 || response.headers.has("content-range")) {
        void response.body?.cancel().catch(() => undefined);
        return "";
      }
      // The existing list limit counts UTF-16 code units. Even a three-byte
      // character per unit fits this wire-independent bound, including a BOM.
      const bytes = await readCappedBytes(response, 3 * MDBLIST_MAX_RESPONSE_CHARS + 3, init.signal ?? undefined);
      if (!bytes) return "";
      try { return new TextDecoder("utf-8", { fatal: true }).decode(bytes); } catch { return ""; }
    },
  };
};

export const mdblistRowId = (id: number): string => `${MDBLIST_ROW_ID_PREFIX}${id}`;

/** True only for https://api.mdblist.com with no user info and the default port. */
export function isMdblistApi(raw: string): boolean {
  try {
    const url = new URL(raw);
    return url.protocol === "https:" && url.hostname === MDBLIST_API_HOST && !url.username && !url.password && url.port === "";
  } catch {
    return false;
  }
}

function apiUrl(path: string, query: Record<string, string>): string | null {
  const url = new URL(`https://${MDBLIST_API_HOST}${path}`);
  for (const [name, value] of Object.entries(query)) url.searchParams.set(name, value);
  return isMdblistApi(url.href) ? url.href : null;
}

export const myListsUrl = (key: string): string | null => apiUrl("/lists/user", { apikey: key });

function itemsUrl(listId: number, key: string, limit: number, cursor: string | null): string | null {
  if (!Number.isInteger(listId) || listId <= 0) return null;
  const query: Record<string, string> = { apikey: key, limit: String(limit) };
  if (cursor !== null) query.cursor = cursor;
  return apiUrl(`/lists/${listId}/items`, query);
}

/** A trimmed key, or the failure that keeps a missing or obviously broken key off the network. */
function usableKey(raw: string | null | undefined): MdblistResult<string> {
  const key = (raw ?? "").trim();
  if (!key) return { ok: false, failure: "missingKey" };
  // eslint-disable-next-line no-control-regex
  if (key.length > 512 || /[\s\u0000-\u001f\u007f]/.test(key)) return { ok: false, failure: "invalidKey" };
  return { ok: true, value: key };
}

/** No cookies, no referrer, no cache, and never a redirect: the key in the query cannot travel anywhere else. */
const REQUEST_INIT: RequestInit = {
  method: "GET",
  credentials: "omit",
  redirect: "manual",
  referrerPolicy: "no-referrer",
  cache: "no-store",
  headers: { Accept: "application/json" },
};

/** One GET, given up after MDBLIST_REQUEST_TIMEOUT_MS even if the transport ignores the abort. Null on any failure. */
async function apiGet(url: string, fetchImpl: MdblistFetch, current?: () => boolean, generation?: symbol):
  Promise<{ response: MdblistHttpResponse; body: string; failure: MdblistFailure | null } | null> {
  const health = measureService("mdblist", generation);
  const controller = new AbortController();
  let timer: ReturnType<typeof setTimeout> | undefined;
  const timedOut = new Promise<null>((resolve) => {
    timer = setTimeout(() => { controller.abort(); resolve(null); }, MDBLIST_REQUEST_TIMEOUT_MS);
  });
  const read = (async () => {
    try {
      const response = await fetchImpl(url, { ...REQUEST_INIT, signal: controller.signal });
      const body = await response.text();
      return { response, body: body.length > MDBLIST_MAX_RESPONSE_CHARS ? "" : body };
    } catch {
      return null;
    }
  })();
  try {
    const answer = await Promise.race([read, timedOut]);
    if (!answer) {
      health?.finish(controller.signal.aborted ? "timeout" : "unanswered", current);
      return null;
    }
    const failure = failureFor(answer.response, answer.body);
    health?.finish(failure === "dailyLimit" ? "quota" : failure ? answer.response.status : statusWithQuota(answer.response), current);
    return { ...answer, failure };
  } finally {
    clearTimeout(timer);
  }
}

/** Null for a success. A redirect (an opaque one in a browser) is never followed and reads as unavailable. */
function failureFor(response: MdblistHttpResponse, body: string): MdblistFailure | null {
  const status = response.status;
  if (response.type !== "opaqueredirect" && status >= 200 && status < 300) return null;
  if (status === 401) return "invalidKey";
  if (status === 403) return "forbidden";
  if (status === 429) {
    // The daily and five minute limits share a status. The error text tells them apart, and the daily quota
    // header reads 0 only when the day is used up; the reset header rides on every answer.
    let text = "";
    try {
      const parsed = JSON.parse(body) as { error?: unknown };
      if (typeof parsed?.error === "string") text = parsed.error.toLowerCase();
    } catch { /* not JSON */ }
    const dailyQuotaSpent = headerInt(response.headers.get("X-RateLimit-Remaining")) === 0;
    return text.includes("daily") || dailyQuotaSpent ? "dailyLimit" : "rateLimited";
  }
  return "unavailable";
}

function headerInt(raw: string | null): number | null {
  if (raw === null || !/^\s*\d+\s*$/.test(raw)) return null;
  const value = Number(raw.trim());
  return Number.isSafeInteger(value) ? value : null;
}

// The last allowed read still succeeds. A zero balance cannot explain an unrelated refusal.
function statusWithQuota({ status, headers }: Pick<MdblistHttpResponse, "status" | "headers">): "quota" | number {
  if ((status === 429 || (status >= 200 && status < 300)) && headerInt(headers.get("X-RateLimit-Remaining")) === 0) return "quota";
  return status;
}

function quotaFrom(response: MdblistHttpResponse): MdblistQuota | null {
  const remaining = headerInt(response.headers.get("X-RateLimit-Remaining"));
  if (remaining === null) return null;
  return {
    limit: headerInt(response.headers.get("X-RateLimit-Limit")),
    remaining,
    resetEpochSeconds: headerInt(response.headers.get("X-RateLimit-Reset")),
  };
}

/** An integral JSON number (or numeric string), never a boolean. */
function integer(value: unknown): number | null {
  if (typeof value === "number") return Number.isSafeInteger(value) ? value : null;
  if (typeof value === "string" && /^\s*-?\d+\s*$/.test(value)) {
    const parsed = Number(value.trim());
    return Number.isSafeInteger(parsed) ? parsed : null;
  }
  return null;
}

/** A JSON boolean, or 0 and 1 as MDBList sometimes sends flags. */
function flag(value: unknown): boolean | null {
  if (typeof value === "boolean") return value;
  if (value === 0) return false;
  if (value === 1) return true;
  return null;
}

const text = (value: unknown): string | null => (typeof value === "string" && value.trim() ? value.trim() : null);

function normalizedTt(raw: unknown): string | null {
  return typeof raw === "string" && /^tt\d+$/.test(raw.trim()) ? raw.trim() : null;
}

/** Null when the body is not a JSON array (MDBList answered with something else). */
function parseMyLists(body: string): MdblistUserList[] | null {
  let parsed: unknown;
  try { parsed = JSON.parse(body); } catch { return null; }
  if (!Array.isArray(parsed)) return null;
  const seen = new Set<number>();
  const lists: MdblistUserList[] = [];
  for (const element of parsed) {
    if (!element || typeof element !== "object" || Array.isArray(element)) continue;
    const row = element as Record<string, unknown>;
    const id = integer(row.id);
    if (id === null || id <= 0 || seen.has(id)) continue;
    const name = text(row.name);
    if (!name) continue;
    seen.add(id);
    lists.push({
      id,
      name,
      slug: typeof row.slug === "string" ? row.slug.trim() : "",
      itemCount: Math.max(integer(row.items) ?? 0, 0),
      isPrivate: flag(row.private) ?? true,
      owner: text(row.user_name),
    });
  }
  return lists;
}

function entry(row: Record<string, unknown>, defaultSeries: boolean): MdblistItemEntry | null {
  if (flag(row.adult) === true) return null;
  const mediaType = typeof row.mediatype === "string" ? row.mediatype.toLowerCase() : "";
  let series: boolean;
  if (!mediaType) series = defaultSeries;
  else if (mediaType === "movie") series = false;
  else if (mediaType === "show") series = true;
  else return null; // seasons and episodes are not titles a row can open
  const ids = row.ids && typeof row.ids === "object" ? (row.ids as Record<string, unknown>) : {};
  const imdb = normalizedTt(row.imdb_id) ?? normalizedTt(ids.imdb);
  const rawTmdb = integer(ids.tmdb) ?? integer(row.id);
  const tmdb = rawTmdb !== null && rawTmdb > 0 ? rawTmdb : null;
  const title = text(row.title);
  if (imdb === null && tmdb === null && title === null) return null;
  return { imdb, tmdb, type: series ? "series" : "movie", title, year: integer(row.release_year) };
}

/** One list items page; adult titles, seasons and episodes are left out and titles keep the list's rank order. */
function parseItemsPage(body: string, response: MdblistHttpResponse): { entries: MdblistItemEntry[]; nextCursor: string | null; hasMore: boolean | null } | null {
  let parsed: unknown;
  try { parsed = JSON.parse(body); } catch { return null; }
  const ranked: { rank: number; order: number; entry: MdblistItemEntry }[] = [];
  let order = 0;
  const collect = (value: unknown, defaultSeries: boolean) => {
    if (!Array.isArray(value)) return;
    for (const element of value) {
      const position = order++;
      if (!element || typeof element !== "object" || Array.isArray(element)) continue;
      const row = element as Record<string, unknown>;
      const parsedEntry = entry(row, defaultSeries);
      if (parsedEntry) ranked.push({ rank: integer(row.rank) ?? Number.MAX_SAFE_INTEGER, order: position, entry: parsedEntry });
    }
  };
  let nextCursor: string | null = null;
  let hasMore: boolean | null = null;
  if (Array.isArray(parsed)) {
    collect(parsed, false);
  } else if (parsed && typeof parsed === "object") {
    const object = parsed as Record<string, unknown>;
    if (!("movies" in object) && !("shows" in object) && !("items" in object)) return null;
    collect(object.movies, false);
    collect(object.shows, true);
    collect(object.items, false);
    const pagination = object.pagination && typeof object.pagination === "object" ? (object.pagination as Record<string, unknown>) : {};
    nextCursor = text(pagination.next_cursor) ?? text(object.next_cursor);
    hasMore = flag(pagination.has_more);
  } else {
    return null;
  }
  nextCursor ??= text(response.headers.get("X-Next-Cursor"));
  if (hasMore === null) {
    const header = response.headers.get("X-Has-More")?.toLowerCase();
    if (header !== undefined) hasMore = header === "true" || header === "1";
  }
  ranked.sort((a, b) => a.rank - b.rank || a.order - b.order);
  return { entries: ranked.map((item) => item.entry), nextCursor, hasMore };
}

/** The viewer's own lists and the quota left, from one request. */
export async function fetchMyLists(rawKey: string | null | undefined, fetchImpl: MdblistFetch = defaultFetch,
  isCurrent?: () => boolean, generation?: symbol): Promise<MdblistResult<{ lists: MdblistUserList[]; quota: MdblistQuota | null }>> {
  const key = usableKey(rawKey);
  if (!key.ok) return key;
  const url = myListsUrl(key.value);
  if (!url) return { ok: false, failure: "invalidKey" };
  const answer = await apiGet(url, fetchImpl, isCurrent, generation);
  if (!answer) return { ok: false, failure: "network" };
  const { failure } = answer;
  if (failure) return { ok: false, failure };
  const lists = parseMyLists(answer.body);
  if (!lists) return { ok: false, failure: "badResponse" };
  return { ok: true, value: { lists, quota: quotaFrom(answer.response) } };
}

/**
 * Keep earlier pages on a partial read and report the failure alongside them. A refused key or list
 * invalidates those titles. The caller can retire a load between pages.
 */
export async function fetchListItems(
  listId: number, rawKey: string | null | undefined, cap: number,
  fetchImpl: MdblistFetch = defaultFetch, isCurrent: () => boolean = () => true,
  generation = healthGeneration("mdblist"),
): Promise<MdblistResult<{ entries: MdblistItemEntry[]; quota: MdblistQuota | null; requestCount: number; partialFailure: MdblistFailure | null }>> {
  const key = usableKey(rawKey);
  if (!key.ok) return key;
  const bounded = Math.max(Math.trunc(cap) || 1, 1);
  const limit = Math.min(bounded, MDBLIST_MAX_PAGE_LIMIT);
  const entries: MdblistItemEntry[] = [];
  const seenCursors = new Set<string>();
  let cursor: string | null = null;
  let quota: MdblistQuota | null = null;
  let requests = 0;
  let partialFailure: MdblistFailure | null = null;
  while (requests < MDBLIST_MAX_PAGES && isCurrent()) {
    const url = itemsUrl(listId, key.value, limit, cursor);
    if (!url) return { ok: false, failure: "badResponse" };
    const answer = await apiGet(url, fetchImpl, isCurrent, generation);
    if (!answer) {
      if (!entries.length) return { ok: false, failure: "network" };
      partialFailure = "network";
      break;
    }
    requests += 1;
    quota = quotaFrom(answer.response) ?? quota;
    const { failure } = answer;
    if (failure) {
      if (failure === "invalidKey" || failure === "forbidden") return { ok: false, failure };
      if (!entries.length) return { ok: false, failure: quota?.remaining === 0 ? "dailyLimit" : failure };
      partialFailure = failure;
      break;
    }
    const page = parseItemsPage(answer.body, answer.response);
    if (!page) {
      if (!entries.length) return { ok: false, failure: quota?.remaining === 0 ? "dailyLimit" : "badResponse" };
      partialFailure = "badResponse";
      break;
    }
    entries.push(...page.entries);
    if (entries.length >= bounded || page.hasMore === false) break;
    if (page.nextCursor === null && page.hasMore !== true) break;
    if (quota?.remaining === 0) {
      partialFailure = "dailyLimit";
      break;
    }
    if (page.nextCursor === null || seenCursors.has(page.nextCursor) || requests === MDBLIST_MAX_PAGES) {
      partialFailure = "badResponse";
      break;
    }
    seenCursors.add(page.nextCursor);
    cursor = page.nextCursor;
  }
  return { ok: true, value: { entries: entries.slice(0, bounded), quota, requestCount: requests, partialFailure } };
}

/** The stored choice: a JSON array of positive list ids, first occurrence kept, anything else ignored. */
export function decodeShownLists(raw: string | null | undefined): number[] {
  if (!raw) return [];
  let parsed: unknown;
  try { parsed = JSON.parse(raw); } catch { return []; }
  if (!Array.isArray(parsed)) return [];
  const seen = new Set<number>();
  const out: number[] = [];
  for (const value of parsed) {
    if (typeof value !== "number" || !Number.isSafeInteger(value) || value <= 0 || seen.has(value)) continue;
    seen.add(value);
    out.push(value);
  }
  return out;
}

export function encodeShownLists(ids: number[]): string {
  return JSON.stringify(decodeShownLists(JSON.stringify(ids)));
}

/** Chosen lists this key can still see, in the viewer's MDBList order, capped. Another key's ids never match. */
export function effectiveShownLists(stored: number[], available: number[]): number[] {
  const chosen = new Set(stored);
  const seen = new Set<number>();
  return available.filter((id) => chosen.has(id) && !seen.has(id) && seen.add(id)).slice(0, MDBLIST_MAX_SHOWN_LISTS);
}

export function mdblistQuotaText(quota: MdblistQuota): string {
  if (quota.limit !== null) return `${quota.remaining} of ${quota.limit} MDBList requests left today`;
  return quota.remaining === 1 ? "1 MDBList request left today" : `${quota.remaining} MDBList requests left today`;
}

export function mdblistItemCountText(count: number): string {
  if (count === 1) return "1 title";
  if (count > MDBLIST_ITEM_CAP) return `${count} titles, the first ${MDBLIST_ITEM_CAP} show here`;
  return `${count} titles`;
}

export interface MdblistPosterItem {
  id: string;
  type: "movie" | "series";
  name: string;
  poster: string;
}

/**
 * Poster cards for a list. The web has no TMDB to IMDb resolver, so only titles with an IMDb id show (the apps
 * also resolve the rest); each uses the standard metahub poster the apps use.
 */
export function listPosterItems(entries: MdblistItemEntry[]): MdblistPosterItem[] {
  const seen = new Set<string>();
  const out: MdblistPosterItem[] = [];
  for (const item of entries) {
    if (!item.imdb || seen.has(`${item.type}:${item.imdb}`)) continue;
    seen.add(`${item.type}:${item.imdb}`);
    out.push({ id: item.imdb, type: item.type, name: item.title ?? item.imdb, poster: `https://images.metahub.space/poster/medium/${item.imdb}/img` });
  }
  return out;
}
