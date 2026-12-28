import { normalizeSourceSearch } from "./sourceSearch";
import { episodeHasAired } from "./series";
import type { ShufflePreview } from "./episodeShuffle";
import type { Video } from "./types";

export const EPISODES_PER_PAGE = 100;
const QUERY_LIMIT = 128;

export interface EpisodeNavigation {
  query: string;
  shuffle?: ShufflePreview;
  page: number;
  order: "episode" | "descending" | "rating" | "unwatched" | "oldest" | "newest";
}

/** Project the already admitted, naturally ordered list. Never inspect covered text, art or scores.
 *  The drawer normally spans seasons. A search there uses the season the viewer is browsing. */
export function episodePage(videos: readonly Video[], season: number, nav: EpisodeNavigation,
  readable: (v: Video) => boolean, drawer = false, watched?: ReadonlySet<string>, anchor?: Video, hideSynopsis = false) {
  const query = normalizeSourceSearch(nav.query.slice(0, QUERY_LIMIT)).trim();
  const address = /^(?:s(\d+)\s*e(\d+)|(\d+)\s*x\s*(\d+))$/.exec(query);
  const number = /^#?(\d+)$/.exec(query)?.[1];
  const exact = number ? Number(number) : undefined;
  const score = (v: Video) => readable(v) ? v.rating ?? 0 : 0;
  const selected = (v: Video) => (v.season ?? 0) === season;
  const canRate = videos.some(v => (drawer || selected(v)) && score(v) > 0);
  let matches: readonly Video[] = !query && drawer ? videos : videos.filter(v => {
    if (address) return v.season === Number(address[1] ?? address[3]) && v.episode === Number(address[2] ?? address[4]);
    if (!selected(v)) return false;
    if (!query || exact !== undefined && v.episode === exact) return true;
    if (query.startsWith("#") && number) return false;
    if (number && String(v.episode ?? "").includes(number)) return true;
    return readable(v) && (hideSynopsis ? [v.title, v.name] : [v.title, v.name, v.overview, v.description])
      .some(text => text && normalizeSourceSearch(text).includes(query));
  });
  if (nav.order === "descending") matches = [...matches].reverse();
  else if (nav.order === "rating" && canRate) matches = [...matches].sort((a, b) => score(b) - score(a));
  else if (nav.order === "unwatched" && watched) {
    matches = [...matches].sort((a, b) => Number(watched.has(a.id)) - Number(watched.has(b.id)));
  } else if (nav.order === "oldest" || nav.order === "newest") {
    // Validate once per row, including dates in the future. Use instants so offsets sort correctly.
    const direction = nav.order === "oldest" ? 1 : -1;
    const dated = matches.map(v => ({ v, time: v.released?.trim() && episodeHasAired(v, Infinity)
      ? direction * Date.parse(v.released.trim()) : Infinity }));
    matches = dated.sort((a, b) => a.time - b.time).map(entry => entry.v);
  }
  if (exact !== undefined) {
    const at = matches.findIndex(v => v.episode === exact);
    if (at > 0) matches = [matches[at], ...matches.slice(0, at), ...matches.slice(at + 1)];
  }
  const total = matches.length;
  const pages = Math.ceil(total / EPISODES_PER_PAGE);
  const at = anchor ? matches.indexOf(anchor) : -1;
  const page = at >= 0 ? Math.floor(at / EPISODES_PER_PAGE) : Math.max(0, Math.min(nav.page, pages - 1));
  const offset = at >= 0 ? at % EPISODES_PER_PAGE : 0;
  const start = page * EPISODES_PER_PAGE;
  const ranges: { page: number; label: string }[] = [];
  if (pages > 1) {
    // Keep very large catalogues cheap even for TV focus traversal.
    const left = Math.max(0, Math.min(page - 7, pages - 15));
    const choices = new Set([0, pages - 1]);
    for (let i = left; i < Math.min(pages, left + 15); i++) choices.add(i);
    const seasons = drawer && matches[0].season !== matches[total - 1].season;
    for (const i of [...choices].sort((a, b) => a - b)) {
      const lo = i * EPISODES_PER_PAGE, hi = Math.min(total, lo + EPISODES_PER_PAGE) - 1;
      const positions = query || (nav.order !== "episode" && nav.order !== "descending") || !matches[lo].episode || !matches[hi].episode;
      const label = (at: number) => positions ? String(at + 1) :
        seasons ? `S${matches[at].season} E${matches[at].episode}` : String(matches[at].episode);
      ranges.push({ page: i, label: lo === hi ? label(lo) : label(lo) + "–" + label(hi) });
    }
  }
  return { items: matches.slice(start, start + EPISODES_PER_PAGE), page, pages, total, ranges, canRate, offset };
}

type Page = ReturnType<typeof episodePage>;
type Change = "query" | "order" | "page";

/** Keep a single native input alive while the result list changes, including during IME composition. */
export function mountEpisodeTools(root: HTMLElement, nav: EpisodeNavigation, sort: false | "episode" | "rating",
  current: () => boolean, changed: (change: Change) => void, first: () => HTMLElement | undefined) {
  root.innerHTML = `<div class="episode-tools">
    <input class="search-input episode-query" type="text" maxlength="${QUERY_LIMIT}" placeholder="Find episode or S2E14"
      autocomplete="off" autocapitalize="none" spellcheck="false" enterkeyhint="search">
    <button type="button" class="chip episode-clear" aria-label="Clear episode search" hidden>Clear</button>
    ${sort ? `<div class="episode-order" role="group" aria-label="Episode order">
      <button type="button" class="chip" data-episode-order="episode" aria-label="Episode number, ascending">Ascending</button>
      <button type="button" class="chip" data-episode-order="descending" aria-label="Episode number, descending">Descending</button>
      <button type="button" class="chip" data-episode-order="unwatched">Unwatched first</button>
      <button type="button" class="chip" data-episode-order="oldest" aria-label="Air date, oldest first">Oldest first</button>
      <button type="button" class="chip" data-episode-order="newest" aria-label="Air date, newest first">Newest first</button>
      ${sort === "rating" ? '<button type="button" class="chip" data-episode-order="rating">Top rated</button>' : ""}
    </div>` : ""}
    <span class="episode-status" role="status"></span>
  </div><div class="episode-ranges" role="group" aria-label="Episode ranges"></div>`;
  const field = root.querySelector<HTMLInputElement>(".episode-query")!;
  const clear = root.querySelector<HTMLButtonElement>(".episode-clear")!;
  const orders = root.querySelectorAll<HTMLButtonElement>("[data-episode-order]");
  const status = root.querySelector<HTMLElement>(".episode-status")!;
  const ranges = root.querySelector<HTMLElement>(".episode-ranges")!;
  field.value = nav.query;
  const update = () => {
    if (!current()) return;
    nav.query = field.value.slice(0, QUERY_LIMIT);
    nav.page = 0;
    changed("query");
  };
  field.addEventListener("input", update);
  const reset = () => {
    if (!current()) return;
    field.value = "";
    update();
    field.focus({ preventScroll: true });
  };
  clear.addEventListener("click", reset);
  field.addEventListener("keydown", event => {
    if (event.isComposing || event.keyCode === 229) {
      if (event.key === "Escape") event.stopPropagation();
      return;
    }
    if (event.altKey || event.metaKey || event.ctrlKey || !["Escape", "Enter"].includes(event.key) || !current()) return;
    if (event.key === "Escape" && field.value) {
      event.stopPropagation();
      event.preventDefault();
      if (!event.repeat) reset();
    } else if (event.key === "Enter" && field.value.trim()) {
      event.preventDefault();
      if (!event.repeat) first()?.focus();
    }
  });
  for (const button of orders) button.addEventListener("click", () => {
    if (!current() || button.hidden) return;
    nav.order = button.dataset.episodeOrder as EpisodeNavigation["order"];
    nav.page = 0;
    changed("order");
  });
  const label = (season: number) => {
    const scope = season === 0 ? "Specials" : "Season " + season;
    field.setAttribute("aria-label", "Search " + scope + " by episode number or text, or enter S2E14");
    field.placeholder = "Search " + (season === 0 ? "Specials" : "S" + season) + " or S2E14";
  };
  const paint = (page: Page, season: number) => {
    label(season);
    if (field.value !== nav.query) field.value = nav.query;
    clear.hidden = !nav.query;
    for (const button of orders) {
      button.hidden = button.dataset.episodeOrder === "rating" && !page.canRate;
      const pressed = button.dataset.episodeOrder === nav.order;
      button.setAttribute("aria-pressed", String(pressed));
      button.classList.toggle("selected", pressed);
    }
    status.textContent = !page.total ? "No matching episodes" : page.total + (page.total === 1 ? " episode" : " episodes");
    ranges.textContent = "";
    for (const choice of page.ranges) {
      const button = document.createElement("button");
      button.type = "button";
      button.textContent = choice.label;
      button.className = "chip" + (choice.page === page.page ? " selected" : "");
      button.setAttribute("data-episode-page", String(choice.page));
      button.setAttribute("aria-pressed", String(choice.page === page.page));
      button.addEventListener("click", () => {
        if (!ranges.contains(button) || !current()) return;
        nav.page = choice.page;
        changed("page");
        const next = ranges.querySelector<HTMLElement>('[aria-pressed="true"]');
        next?.focus({ preventScroll: true });
        next?.scrollIntoView({ block: "nearest", inline: "nearest" });
      });
      ranges.appendChild(button);
    }
    const active = ranges.querySelector<HTMLElement>('[aria-pressed="true"]');
    if (active && ranges.scrollWidth > ranges.clientWidth) {
      ranges.scrollLeft += active.getBoundingClientRect().left - ranges.getBoundingClientRect().left -
        (ranges.clientWidth - active.offsetWidth) / 2;
    }
  };
  return { field, clear, paint, label, ranges, orders };
}

/** Some TV and touch browsers send a compatibility click at the end of a scroll. */
export function guardEpisodeScroll(list: HTMLElement) {
  let start: PointerEvent | undefined, moved = false;
  list.addEventListener("pointerdown", event => {
    start = event;
    moved = false;
  }, true);
  list.addEventListener("pointermove", event => {
    if (start && start.pointerId === event.pointerId &&
        Math.hypot(start.clientX - event.clientX, start.clientY - event.clientY) > 8) moved = true;
  }, true);
  list.addEventListener("pointerup", () => { start = undefined; }, true);
  list.addEventListener("pointercancel", () => { start = undefined; moved = true; }, true);
  list.addEventListener("click", event => {
    if (moved && event.detail) {
      event.preventDefault();
      event.stopPropagation();
    }
    moved = false;
  }, true);
}
