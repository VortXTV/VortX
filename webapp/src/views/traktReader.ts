import { escapeHtml } from "../lib/dom";
import { isSchedule } from "../lib/series";
import { forgetCommentHealth } from "../lib/serviceHealth";
import { commentPath, commentSorts, publicClientID, readTraktComments, type CommentSort, type TraktComment, type TraktTarget } from "../lib/traktComments";
import type { MetaItem, Video } from "../lib/types";
import { onSessionAuthority } from "../lib/vault";
import { viewerLocal, viewerStorageChanged } from "../lib/viewerLocal";

interface Detail {
  type: string; id: string; meta: MetaItem | null; openEpisode: Video | null;
  ambiguousEpisodes?: Set<string>; liveEpisodes: WeakSet<Video>; privatePlayback?: object;
}

const sortLabels = { likes: "Most liked", newest: "Newest", oldest: "Oldest" };

// Only the public application ID survives closing the reader. Reuse the same
// positive adult-profile check as picture previews, without writing a storage key.
let client: { id: string; generation: symbol; current(): boolean } | undefined;
let retire: (() => void) | undefined;
function clearClient() {
  client = undefined;
  forgetCommentHealth();
}
function forget() {
  clearClient();
  retire?.();
}

// Settings gets only an opaque marker for the current public reader. An old
// confirmation must never clear a replacement ID, even for the same profile.
export function commentSession() {
  return client?.current() ? client.generation : undefined;
}
export function forgetCommentSession(generation: symbol) {
  if (generation !== commentSession()) return false;
  forget();
  return true;
}
if (typeof window !== "undefined") {
  onSessionAuthority(forget);
  window.addEventListener?.("vortx:profile-changed", forget);
  window.addEventListener?.("pagehide", forget);
  window.addEventListener?.("storage", event => { if (viewerStorageChanged(event)) forget(); });
}

export function traktReader(owner: Detail, host: HTMLElement, admitted: () => boolean) {
  const { id, type } = owner;
  if (!commentPath({ id, type }) || owner.meta?.id !== id || owner.meta.type !== type || isSchedule(owner.meta)) return;
  const viewer = viewerLocal("playback-choices");
  if (!viewer) return;
  const denied = new Set<string>();
  function target() {
    const video = owner.openEpisode ?? undefined;
    const item = { id, type, video };
    if (owner.id !== id || owner.type !== type || owner.meta?.id !== id || owner.meta.type !== type || isSchedule(owner.meta) ||
        (video && (!owner.meta.videos?.includes(video) || denied.has(video.id) ||
          owner.liveEpisodes.has(video) || owner.ambiguousEpisodes?.has(video.id))) ||
        !commentPath(item) || !viewer?.current()) return;
    return item;
  }
  const trigger = () => host.querySelector<HTMLButtonElement>('[data-action="trakt-comments"]');
  let dismiss: (() => void) | undefined;
  return {
    // The playback list projects away provider extensions. Check contradictory
    // hints before projection, keeping the refusal local to this reader.
    inventory(videos: readonly Video[]) {
      denied.clear();
      for (const video of videos) {
        const hints = (video as Video & { behaviorHints?: Record<string, unknown> })?.behaviorHints;
        if (!hints) continue;
        if ([hints.parentId, hints.metaId, hints.seriesId].some(value => value != null && value !== id) ||
            (hints.videoId != null && hints.videoId !== video.id) ||
            (hints.season != null && hints.season !== video.season) ||
            (hints.episode != null && hints.episode !== video.episode) || hints.isTrailer) denied.add(video.id);
      }
    },
    button() {
      if (!target()) return "";
      return '<button type="button" class="chip" data-action="trakt-comments" aria-haspopup="dialog"' +
        (owner.privatePlayback ? " hidden" : "") + '>Trakt comments · Read only</button>';
    },
    open(node: HTMLElement) {
      const item = target();
      if (retire || node !== trigger() || !item || !admitted() || owner.privatePlayback || document.hidden) return;
      const path = commentPath(item);
      if (client && !client.current()) clearClient();
      const current = () => {
        const live = target();
        return !!live && !owner.privatePlayback && admitted() && item.video === live.video && path === commentPath(live);
      };
      openReader(item, owner.meta!.name, current, id => {
        client = { id, generation: Symbol(), current: viewer.current };
        forgetCommentHealth();
      }, close => {
        dismiss = retire = close;
      }, restore => {
        dismiss = retire = undefined;
        if (restore && current()) trigger()?.focus();
      });
    },
    isOpen: () => !!dismiss,
    close() { dismiss?.(); },
  };
}

function entry(row: TraktComment, index: number) {
  const kind = row.review ? "Review" : "Comment";
  const likes = row.likes === undefined ? "" : " · " + row.likes + (row.likes === 1 ? " like" : " likes");
  const details = kind + (row.date ? " · " + row.date : "") + likes;
  return `<article>
    <div class="trakt-row"><div><h3 id="trakt-author-${index}"><bdi>${escapeHtml(row.author)}</bdi></h3>
      <p>${details}</p></div>
    <button type="button" class="chip" data-trakt-toggle="${index}" aria-expanded="false"
      aria-controls="trakt-body-${index}" aria-describedby="trakt-author-${index}">${revealLabel(row, false)}</button></div>
    <p hidden dir="auto" tabindex="0" data-trakt-body id="trakt-body-${index}"></p>
  </article>`;
}

function revealLabel(row: TraktComment, shown: boolean) {
  return (shown ? "Hide " : "Show ") + (row.spoiler ? "spoiler" : row.review ? "review" : "comment");
}

// Mounted outside Detail so late artwork, ratings and source repaints leave the
// viewer's place and any partially entered public ID alone.
function openReader(item: TraktTarget, title: string, current: () => boolean, remember: (id: string) => void,
  mounted: (close: () => void) => void, dismissed: (restore: boolean) => void) {
  const dialog = document.createElement("dialog");
  dialog.id = "trakt-reader";
  dialog.setAttribute("aria-modal", "true");
  dialog.setAttribute("role", "dialog");
  dialog.setAttribute("aria-labelledby", "trakt-title");
  dialog.setAttribute("aria-describedby", "trakt-subject");
  const subject = item.video ? "S" + item.video.season + " E" + item.video.episode : item.type === "movie" ? "Movie" : "Series";
  dialog.innerHTML = `<section class="trakt-panel">
    <div class="trakt-row"><div><h2 id="trakt-title">Trakt comments</h2>
      <p id="trakt-subject"><bdi>${escapeHtml(title)}</bdi> · ${subject}</p></div>
      <button type="button" class="chip" data-trakt-close>Close</button></div>
    <p data-trakt-status role="status" aria-live="polite" aria-atomic="true"></p>
    <div data-trakt-main></div>
  </section>`;
  const close = dialog.querySelector<HTMLButtonElement>("[data-trakt-close]")!;
  const status = dialog.querySelector<HTMLElement>("[data-trakt-status]")!;
  const main = dialog.querySelector<HTMLElement>("[data-trakt-main]")!;
  const href = location.href;
  let pushed = false;
  let finished = false;
  let pending: AbortController | undefined;
  let sort: CommentSort = "likes";
  let page = 1;
  let rows: TraktComment[] = [];

  function finish(restore = false) {
    if (finished) return;
    finished = true;
    pending?.abort();
    pending = undefined;
    rows = [];
    window.removeEventListener("popstate", back);
    window.removeEventListener("hashchange", check);
    window.removeEventListener("vortx:library-changed", check);
    document.removeEventListener("focusin", guardFocus, true);
    main.textContent = "";
    dialog.close?.();
    dialog.remove();
    try {
      if (pushed && history.state?.traktReader && href === location.href) history.back();
    } catch { /* The embedded browser can retire history access with its page. */ }
    dismissed(restore);
  }

  function back() {
    pushed = false;
    finish(location.href === href);
  }

  function check() {
    if (dialog.isConnected && href === location.href && current()) return true;
    finish();
    return false;
  }

  function guardFocus(event: FocusEvent) {
    if (!dialog.contains(event.target as Node)) close.focus();
  }

  function setup() {
    status.textContent = "";
    main.innerHTML = `<p>Read public comments and reviews. Trakt receives your IP address, the public client ID and the IMDb ID${item.video ? " with season and episode numbers" : ""}.</p>
      <label for="trakt-client">Public Trakt client ID</label>
      <input id="trakt-client" type="text" maxlength="128" autocomplete="off" autocapitalize="none" spellcheck="false"
        aria-describedby="trakt-help" enterkeyhint="go">
      <p id="trakt-help">Reading comments doesn’t link a Trakt account or scrobble playback.
        Use your Trakt app’s client ID only. Never enter a secret or access token.
        The ID stays in memory for this profile until you clear it, switch profiles or leave the app.</p>
      <button type="button" class="btn-primary" data-trakt-load>Load comments</button>`;
    main.querySelector("input")!.focus();
  }

  function submit() {
    const input = main.querySelector("input");
    if (!input || !check()) return;
    const value = input.value.trim();
    input.value = "";
    if (!publicClientID(value)) {
      status.textContent = "Enter the 64 hexadecimal characters of your Trakt client ID.";
      input.focus();
      return;
    }
    remember(value);
    void load("likes", 1);
  }

  async function load(order: CommentSort, number: number) {
    if (pending || !check() || !client?.current()) return;
    const request = pending = new AbortController();
    sort = order;
    page = number;
    rows = [];
    close.focus();
    status.textContent = "Loading comments…";
    main.setAttribute("aria-busy", "true");
    main.innerHTML = '<button type="button" class="chip" data-trakt-clear>Clear client ID</button>';
    const result = await readTraktComments(item, client.id, sort, page, request.signal, current);
    if (request !== pending || !check()) return;
    pending = undefined;
    main.setAttribute("aria-busy", "false");
    const failed = "error" in result;
    rows = failed ? [] : result.rows;
    const message = failed ? result.error : rows.length ? "Choose a comment to read it. Any comment may contain spoilers."
      : page === 1 ? "No public comments yet." : "No more comments.";
    status.textContent = "Page " + page + " · " + sortLabels[sort] + " · " + message;
    const options = commentSorts.map(value =>
      `<button type="button" class="chip" data-trakt-sort="${value}" aria-pressed="${order === value}">${sortLabels[value]}</button>`).join("");
    main.innerHTML = `<div class="trakt-row" role="group" aria-label="Sort comments">${options}</div>
      ${failed ? '<button type="button" class="chip" data-trakt-retry>Retry</button>' : rows.map(entry).join("")}
      <div class="trakt-row">
        ${page > 1 ? '<button type="button" class="chip" data-trakt-prev>Previous page</button>' : ""}
        ${!failed && result.next ? '<button type="button" class="chip" data-trakt-next>Next page</button>' : ""}
        <button type="button" class="chip" data-trakt-clear>Clear client ID</button>
      </div>`;
    main.querySelector<HTMLElement>('[data-trakt-sort][aria-pressed="true"]')?.focus();
  }

  dialog.addEventListener("click", event => {
    event.stopPropagation();
    const button = event.target instanceof HTMLElement && event.target.closest("button");
    if (!button || !dialog.contains(button) || !check()) return;
    if (button === close) return finish(true);
    if (button.hasAttribute("data-trakt-clear")) {
      pending?.abort();
      pending = undefined;
      rows = [];
      clearClient();
      main.setAttribute("aria-busy", "false");
      return setup();
    }
    if (pending) return;
    if (button.hasAttribute("data-trakt-load")) return submit();
    if (button.hasAttribute("data-trakt-retry")) return void load(sort, page);
    if (button.hasAttribute("data-trakt-next")) return void load(sort, page + 1);
    if (button.hasAttribute("data-trakt-prev")) return void load(sort, page - 1);
    const order = commentSorts.find(value => value === button.dataset.traktSort);
    if (order && sort !== order) return void load(order, 1);
    const index = Number(button.dataset.traktToggle), row = rows[index];
    if (!row) return;
    const body = main.querySelector<HTMLElement>("#trakt-body-" + index)!;
    const show = !!body.hidden;
    // No HTML, Markdown renderer, automatic links, images or hidden DOM copies.
    body.textContent = show ? row.body : "";
    body.hidden = !show;
    body.scrollTop = 0;
    button.textContent = revealLabel(row, show);
    button.setAttribute("aria-expanded", String(show));
    if (show) {
      body.focus({ preventScroll: true });
      body.scrollIntoView({ block: "nearest" });
    } else button.focus();
  });
  dialog.addEventListener("cancel", event => { event.preventDefault(); finish(true); });
  dialog.addEventListener("keydown", event => {
    if (event.isComposing || event.keyCode === 229) return;
    const editing = event.target instanceof HTMLElement && event.target.tagName === "INPUT";
    if (["Escape", "BrowserBack", "GoBack", "XF86Back"].includes(event.key) ||
        (event.key === "Backspace" && !editing) || event.keyCode === 461 || event.keyCode === 10009) {
      event.preventDefault();
      event.stopPropagation();
      if (!event.repeat) finish(true);
    } else if (event.key === "Enter" && editing) {
      event.preventDefault();
      if (!event.repeat) submit();
    } else if (event.repeat && (event.key === "Enter" || event.key === " ")) {
      event.preventDefault();
    } else if (event.key === "Tab") {
      const controls = dialog.querySelectorAll<HTMLElement>("button, input, [data-trakt-body]:not([hidden])");
      const last = controls[controls.length - 1];
      if (document.activeElement === (event.shiftKey ? close : last)) {
        event.preventDefault();
        (event.shiftKey ? last : close).focus();
      }
    }
  });

  document.body.appendChild(dialog);
  mounted(() => finish());
  // Older TV web views may have no native dialog. The page-sized scrim, focus
  // guard and explicit TV focus scope also work without showModal().
  try { dialog.showModal?.(); } catch { /* Embedded shells may disable native modals. */ }
  if (!dialog.hasAttribute("open")) dialog.setAttribute("open", "");
  document.addEventListener("focusin", guardFocus, true);
  window.addEventListener("hashchange", check);
  window.addEventListener("vortx:library-changed", check);
  try {
    history.pushState({ traktReader: true }, "", href);
    pushed = true;
    window.addEventListener("popstate", back);
  } catch { /* Embedded shells can disable history. Their remote still closes the reader. */ }
  if (client) void load("likes", 1);
  else setup();
}
