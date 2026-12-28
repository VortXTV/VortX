import { readCappedBytes } from "./responseBytes";
import { measureService } from "./serviceHealth";
import type { Video } from "./types";
import { MAX_EPISODE, MAX_SEASON } from "./vortxLink";

export type TraktTarget = { type: string; id: string; video?: Video };
export const commentSorts = ["likes", "newest", "oldest"] as const;
export type CommentSort = typeof commentSorts[number];
export type TraktComment = {
  author: string; date?: string; likes?: number; body: string; review: boolean; spoiler: boolean;
};
type CommentsPage = { rows: TraktComment[]; next: boolean } | { error: string };
const pageSize = 10;
const maxPage = 1000;
const unavailable = "Couldn’t load comments. Try again or check that your Trakt app allows this origin.";
const invalid = "Trakt returned an unreadable page. Try again later.";

// The metadata title must already match the open route. Never turn an add-on
// URL, a title name or an inferred episode address into a request.
export function commentPath({ id, type, video }: TraktTarget): string | undefined {
  if (typeof id !== "string" || !/^tt(?!0+$)[0-9]{7,10}$/.test(id)) return;
  if (type === "movie" && video === undefined) return "movies/" + id;
  if (type !== "series") return;
  if (video === undefined) return "shows/" + id;
  if (!video) return;
  const { season, episode } = video;
  if (season === undefined || episode === undefined || !Number.isInteger(season) || season < 0 || season > MAX_SEASON ||
      !Number.isInteger(episode) || episode < 1 || episode > MAX_EPISODE || video.id !== id + ":" + season + ":" + episode) return;
  return "shows/" + id + "/seasons/" + season + "/episodes/" + episode;
}

export function publicClientID(value: string): boolean {
  return typeof value === "string" && /^[a-fA-F0-9]{64}$/.test(value);
}

function plain(value: unknown, max: number): string {
  if (typeof value !== "string" || value.length > max) return "";
  return value.replace(/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]/g, "").trim();
}

function count(headers: Headers, name: string) {
  const text = headers.get("X-Pagination-" + name);
  return text === null ? undefined : /^\d{1,10}$/.test(text) ? Number(text) : NaN;
}

function decodePage(raw: unknown, headers: Headers, page: number): CommentsPage {
  const current = count(headers, "Page") ?? page;
  const pages = count(headers, "Page-Count");
  const limit = count(headers, "Limit") ?? pageSize;
  if (current !== page || !(limit >= 1 && limit <= pageSize) || !Array.isArray(raw) || raw.length > limit ||
      (pages !== undefined && (!Number.isFinite(pages) || (pages < page && raw.length > 0)))) return { error: invalid };
  const seen = new Set<number>();
  const rows: TraktComment[] = [];
  for (const row of raw) {
    if (!Number.isSafeInteger(row?.id) || row.id < 1 || seen.has(row.id)) continue;
    const body = plain(row.comment, 16_000);
    if (!body) continue;
    seen.add(row.id);
    const created = plain(row.created_at, 40);
    const date = /^\d{4}-\d\d-\d\dT/.test(created) && Number.isFinite(Date.parse(created)) ? created.slice(0, 10) : undefined;
    const likes = Number.isSafeInteger(row.likes) && row.likes >= 0 ? row.likes : undefined;
    const author = plain(row.user?.username, 80).replace(/\s+/g, " ") || "Trakt member";
    // Trakt's inline [spoiler] marker is independent of the top-level flag.
    // Protect the entire body, including incomplete, nested and mixed-case tags.
    const spoiler = row.spoiler !== false || /\[\s*\/?\s*spoiler|>!|\|\|/i.test(body);
    rows.push({ body, author, date, likes, review: row.review === true, spoiler });
  }
  if (raw.length && !rows.length) return { error: invalid };
  const next = page < maxPage && raw.length > 0 && (pages !== undefined ? page < pages : raw.length === limit);
  return { rows, next };
}

// The public GET quota is shared. Retain only a clock deadline across titles,
// never an identifier, client ID, response, or automatic retry.
let retryAt = 0;
function throttled(): CommentsPage {
  const seconds = Math.max(1, Math.ceil((retryAt - Date.now()) / 1000));
  return { error: "Trakt is limiting requests. Try again in " + seconds + (seconds === 1 ? " second." : " seconds.") };
}

export async function readTraktComments(target: TraktTarget, clientID: string, sort: CommentSort, page: number,
  signal: AbortSignal, current?: () => boolean): Promise<CommentsPage> {
  const path = commentPath(target);
  if (!path || !publicClientID(clientID) || !commentSorts.includes(sort) || !Number.isInteger(page) ||
      page < 1 || page > maxPage || signal.aborted) return { error: "Comments unavailable." };
  if (Date.now() < retryAt) return throttled();
  const url = "https://api.trakt.tv/" + path + "/comments/" + sort + "?page=" + page + "&limit=" + pageSize;
  const controller = new AbortController();
  const cancel = () => controller.abort();
  const timer = setTimeout(cancel, 15_000);
  signal.addEventListener("abort", cancel, { once: true });
  // Only dispatched reads reach this point. A local refusal or a cancelled
  // reader must not override the last observed result.
  const health = measureService("comments");
  let outcome: number | "unanswered" | "invalid" = "unanswered";
  try {
    const res = await fetch(url, {
      method: "GET", signal: controller.signal, cache: "no-store", credentials: "omit",
      redirect: "error", referrerPolicy: "no-referrer",
      headers: { "Content-Type": "application/json", "trakt-api-key": clientID, "trakt-api-version": "2" },
    });
    outcome = res.status >= 400 && !res.redirected && (!res.url || res.url === url) ? res.status : "invalid";
    if (controller.signal.aborted || res.redirected || (res.url && res.url !== url) || res.status !== 200 ||
        res.headers.has("content-range") || !/^application\/json(?:\s*;|$)/i.test(res.headers.get("content-type") ?? "")) {
      void res.body?.cancel().catch(() => {});
      if (controller.signal.aborted || res.redirected || (res.url && res.url !== url)) return { error: unavailable };
      if (res.status === 429) {
        const header = res.headers.get("retry-after") ?? "";
        const seconds = /^\d{1,10}$/.test(header) ? Number(header) : Math.ceil((Date.parse(header) - Date.now()) / 1000);
        retryAt = Date.now() + (seconds > 0 ? seconds : 60) * 1000;
        return throttled();
      }
      if (res.status === 401 || res.status === 403) return { error: "Check the public client ID and allowed origins in your Trakt app." };
      if (res.status === 404) return { error: "Trakt has no comments page for this title." };
      return { error: unavailable };
    }
    const bytes = await readCappedBytes(res, 512 * 1024, controller.signal);
    if (controller.signal.aborted) return { error: "The comments request timed out. Try again." };
    if (!bytes) return { error: invalid };
    const result = decodePage(JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes)), res.headers, page);
    if ("rows" in result) outcome = res.status;
    return result;
  } catch {
    return { error: controller.signal.aborted ? "The comments request timed out. Try again." : unavailable };
  } finally {
    clearTimeout(timer);
    signal.removeEventListener("abort", cancel);
    if (!signal.aborted) health?.finish(controller.signal.aborted ? "timeout" : outcome, current);
  }
}
