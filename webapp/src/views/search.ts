import { bindPosterOwner } from "../lib/posterOwner";
import { addonOrder } from "../lib/addonOrder";
import type { Addon, MetaItem } from "../lib/types";
import { acceptsCatalog, catalogPages, distinctTitles, fetchSearchPage, searchableRefs, supportsResource, type CatalogRef } from "../lib/addon";
import { exportGuard, layoutName, readLayout, visibleBingeSearch } from "../lib/homeLayout";
import { openHomeViewer } from "../lib/homeChoices";
import { discoverTypes } from "./discover";
import { escapeHtml } from "../lib/dom";
import { posterCard, updatePageAction } from "./board";
import { addRecentSearch, recentSearches } from "../lib/store";

// Search: query the searchable catalogs across installed add-ons and show a merged poster grid. The
// query lives in the URL (#/search/<q>) so a search is shareable and survives a refresh.

/** Render the search shell with the query reflected in the input; loadSearch fills the grid. */
export function renderSearchShell(host: HTMLElement, query: string, bingecat = false): void {
  host.innerHTML = `
    <div class="discover">
      <div class="discover-head">
        <h1 class="page-title">${bingecat ? "Search BingeCat" : "Search"}</h1>
      </div>
      ${bingecat ? '<div id="bingecat-selector" class="catalog-switch" role="group" aria-label="BingeCat catalogue"></div>' : ""}
      <div class="search-bar">
        <form class="search-form" id="search-form" role="search"${bingecat ? " data-bingecat" : ""}>
          <input class="search-input" id="search-input" type="search" name="q" autocomplete="off"
                 placeholder="Search movies and series" value="${escapeHtml(query)}" aria-label="Search"
                 role="combobox" aria-autocomplete="list" aria-expanded="false" aria-controls="search-suggest" />
          <button class="chip" type="submit">Search</button>
        </form>
        <div class="search-suggest" id="search-suggest" role="listbox" aria-label="Suggestions" hidden></div>
      </div>
      <div class="grid" id="search-grid" role="list">${bingecat ? bingePrompt() : query ? "" : recentChips()}</div>
      <div class="search-more-wrap" id="search-more-wrap"></div>
    </div>`;
}

interface BingeSearch {
  refs: CatalogRef[];
  current: () => boolean;
  custom: boolean;
  labels: string[];
}

/** Capture the visible set once. A revised layout invalidates this form and all held page actions. */
function bindBingeSearch(addons: Addon[]): (query: string) => BingeSearch {
  const owner = addonOrder(addons, "search"), viewer = openHomeViewer();
  const key = "vortx.web.catalog-layout.v1." + viewer?.binding;
  const discovery = JSON.stringify(viewer?.catalogLayout);
  const legacy = "vortx.web.hiddenRails.v1";
  let raw: string | null, hidden: string | null, candidates: CatalogRef[] = [];
  const unavailable = () => ({ refs: [], current: () => false, custom: false, labels: [] });
  if (!viewer || !owner.bound) return unavailable;
  try {
    raw = localStorage.getItem(key);
    hidden = localStorage.getItem(legacy);
    const saved = readLayout(raw);
    if (!saved) return unavailable;
    candidates = visibleBingeSearch(owner.addons, saved, viewer.catalogLayout?.hidden);
  } catch { return unavailable; }
  const grants = candidates.map(({ addon, def }) => {
    const transport = addon.transportUrl, provider = addon.manifest.id, type = def.type, id = def.id;
    return () => addon.transportUrl === transport && addon.manifest.id === provider &&
      def.type === type && def.id === id && supportsResource(addon, "catalog", type);
  });
  const current = () => {
    try {
      const profile = viewer.current();
      return !!profile && owner.current() && grants.every(valid => valid()) &&
        localStorage.getItem(key) === raw && localStorage.getItem(legacy) === hidden &&
        JSON.stringify(profile.catalogLayout) === discovery;
    } catch { return false; }
  };
  const selector = document.getElementById("bingecat-selector");
  let selected = -1;
  const safe = exportGuard(owner.addons);
  const labels = candidates.map(({ addon, def }, i) => {
    const title = layoutName(def.name) && safe(def.name) ? def.name : "Catalogue";
    const kind = layoutName(def.type) && safe(def.type) ? " · " + def.type : "";
    return (i + 1) + ". " + title + kind + " · Add-on " + (owner.addons.indexOf(addon) + 1);
  });
  if (selector && candidates.length > 1) {
    selector.innerHTML = ["Default · one per type", ...labels].map((name, i) =>
      `<button type="button" class="chip" data-binge-catalog="${i - 1}" aria-pressed="${!i}">${escapeHtml(name)}</button>`).join("");
    selector.addEventListener("click", event => {
      const button = (event.target as HTMLElement).closest("button");
      if (!button || !selector.isConnected || !current()) return;
      selected = Number(button.dataset.bingeCatalog);
      for (const item of selector.querySelectorAll("button")) item.setAttribute("aria-pressed", String(button === item));
      cancelGrid();
      const grid = document.getElementById("search-grid"), more = document.getElementById("search-more-wrap");
      if (grid) grid.innerHTML = bingePrompt();
      if (more) more.innerHTML = "";
    });
  }
  return query => {
    if (!current()) return unavailable();
    const types = new Set<string>();
    const refs = candidates.filter((ref, i) => {
      if ((selected >= 0 && i !== selected) || types.has(ref.def.type) || !acceptsCatalog(ref.def, "search", query)) return false;
      types.add(ref.def.type);
      return true;
    });
    return { refs, current, custom: true, labels: refs.map(ref => labels[candidates.indexOf(ref)]) };
  };
}

// Detail may leave the old form in the DOM underneath its overlay.
let formRevision = 0;

/** Live search and typeahead share the same form, viewer and installed add-ons.
 * A queued timer from a replaced form must never use its replacement's providers. */
export function bindSearchForm(getAddons: () => Addon[], submit: (query: string) => void): void {
  const form = document.getElementById("search-form");
  const input = document.getElementById("search-input") as HTMLInputElement | null;
  if (!form || !input) return;
  const addons = getAddons(), viewer = addonOrder(addons, "search").current;
  const bingecat = form.hasAttribute("data-bingecat") ? bindBingeSearch(addons) : undefined;
  const binding = ++formRevision;
  const mounted = () => binding === formRevision && document.getElementById("search-form") === form &&
    document.getElementById("search-input") === input && getAddons() === addons && viewer();
  let timer = 0, revision = 0;
  const cancel = () => {
    window.clearTimeout(timer);
    revision++;
    cancelSuggestions();
  };
  const defer = (ms: number, perform: () => void) => {
    if (!mounted()) return;
    cancel();
    const token = revision, route = location.hash;
    timer = window.setTimeout(() => {
      if (token === revision && location.hash === route && mounted()) perform();
    }, ms);
  };
  form.addEventListener("submit", ev => {
    ev.preventDefault();
    if (!mounted()) return;
    cancel();
    hideSuggestions();
    if (bingecat) void queryCatalogs(addons, input.value.trim(), { bingecat: bingecat(input.value.trim()) });
    else submit(input.value.trim());
  });
  // On the dedicated surface, no text goes into the address bar, recents or typeahead.
  if (bingecat) return;
  input.addEventListener("input", () => {
    const q = input.value.trim();
    defer(220, () => {
      if (q !== input.value.trim()) return;
      try {
        history.replaceState(null, "", q ? `#/search/${encodeURIComponent(q)}` : "#/search/");
      } catch {
        /* hash routing still works without replaceState */
      }
      void queryCatalogs(addons, q, { suggest: true });
    });
  });
  input.addEventListener("focus", () => {
    if (!mounted()) return;
    cancel();
    void updateSearchSuggestions(addons, input.value.trim());
  });
  input.addEventListener("keydown", ev => {
    if (ev.key !== "Escape" || !mounted()) return;
    cancel();
    hideSuggestions();
  });
  // Allow the suggestion's click to land before hiding the panel.
  input.addEventListener("blur", () => defer(150, hideSuggestions));
}

// A repeated provider page ends only that source. Merge titles across sources separately.
interface SearchPaging {
  controller: AbortController;
  query: string;
  refs: ReturnType<typeof catalogPages>[];
  seen: Set<string>;
  loading: boolean;
  current: () => boolean;
  grid: HTMLElement;
}
let paging: SearchPaging | null = null;

function cancelGrid(): void {
  paging?.controller.abort();
  paging = null;
}

export function disposeSearch(): void {
  formRevision++;
  cancelGrid();
  hideSuggestions();
}

// Keep one searchable catalogue per type. An explicit order decides both which one and which
// results come first, without sending a query to any additional provider.
function searchOrder(addons: Addon[], query?: string) {
  const order = addonOrder(addons, "search");
  const refs = searchableRefs(order.addons, discoverTypes(order.addons, "search"), query);
  if (order.custom) refs.sort((a, b) => order.addons.indexOf(a.addon) - order.addons.indexOf(b.addon));
  return { ...order, refs };
}

/** Keep healthy cursors independent of an unavailable catalog and its pending offset. */
async function fetchPage(p: SearchPaging, retry: boolean, action?: HTMLElement): Promise<MetaItem[]> {
  const active = p.refs.filter((page, index) => !page.done && page.failed === retry &&
    (!retry || !action || action.dataset.provider === String(index)));
  const results = await Promise.all(active.map(page => page.read(p.current, p.controller.signal)));
  if (!p.current()) return [];
  return distinctTitles(results.flatMap(items => items ?? []), p.seen);
}

function moreButton(p: SearchPaging): string {
  const more = p.refs.some(page => !page.done && !page.failed);
  return [
    more ? '<button class="chip search-more" data-action="search-more">Load more</button>' : "",
    ...p.refs.map((page, index) => page.failed ?
      `<button class="chip search-more" data-action="search-retry" data-provider="${index}">${escapeHtml(page.label)} · ${escapeHtml(page.issue)} · Retry</button>` : ""),
  ].filter(Boolean).join(" ");
}

/** Run the search and STREAM merged results in as each catalog responds (fast add-ons like Cinemeta
 *  paint in well under a second instead of waiting on the slowest one), with Load more. `record` adds
 *  the query to recent searches; the debounced as-you-type path passes false so it doesn't spam them. */
export function loadSearch(addons: Addon[], query: string, record = true): Promise<void> {
  return queryCatalogs(addons, query, { record });
}

function bingePrompt(): string {
  return '<p class="muted">Press Search to send your query only to BingeCat. Searches here stay out of your recent searches.</p>';
}

async function queryCatalogs(addons: Addon[], query: string, { record, suggest, bingecat }: {
  record?: boolean; suggest?: boolean; bingecat?: BingeSearch;
}): Promise<void> {
  cancelGrid();
  const grid = document.getElementById("search-grid");
  const wrap = document.getElementById("search-more-wrap");
  if (!grid) return;
  if (!query.trim()) {
    grid.innerHTML = bingecat ? bingePrompt() : recentChips();
    if (wrap) wrap.innerHTML = "";
    if (suggest) void updateSearchSuggestions(addons, "");
    return;
  }
  if (record) addRecentSearch(query);
  grid.innerHTML = `<p class="muted">Searching for “${escapeHtml(query)}”…</p>`;
  if (wrap) wrap.innerHTML = "";
  const { refs, custom, current } = bingecat ?? searchOrder(addons, query);
  const route = globalThis.location?.hash;
  const p: SearchPaging = {
    controller: new AbortController(),
    query,
    refs: refs.map((ref, index) => {
      const page = catalogPages(ref, query, { privateCatalog: !!bingecat });
      if (bingecat) page.label = bingecat.labels[index];
      return page;
    }),
    seen: new Set<string>(),
    loading: true,
    current: () => paging === p && document.getElementById("search-grid") === grid &&
      globalThis.location?.hash === route && current(),
    grid,
  };
  paging = p;
  bindPosterOwner(grid, current);
  // The typed query has already selected and ordered these exact catalogues. Reuse the
  // same first pages for suggestions. Hiding the panel must leave the grid running.
  const pages = p.refs.map(ref => ref.read(p.current, p.controller.signal));
  if (suggest) void updateSearchSuggestions(addons, query, { pages, current: p.current });
  if (!refs.length) {
    grid.innerHTML = bingecat
      ? '<p class="muted">BingeCat has no search catalogue for this query. Check <a href="#/addons">Add-ons</a>.</p>'
      : searchOrder(addons).refs.length
      ? `<p class="muted">Your add-ons don’t accept this query. Try a different search.</p>`
      : `<p class="muted">No search-capable add-on is installed yet. Add one on the Add-ons page.</p>`;
    return;
  }
  // Request in parallel. Wait for the initial skips before offering another page.
  let painted = false;
  let settled = 0;
  // Ordered searches paint each ready prefix once. The default still streams on arrival.
  const ready = new Map<number, MetaItem[]>();
  let next = 0;
  await Promise.all(
    pages.map(async (page, index) => {
      const metas = await page;
      if (!metas || !p.current()) return;
      ready.set(custom ? index : next, metas);
      const fresh: MetaItem[] = [];
      while (ready.has(next)) {
        for (const item of distinctTitles(ready.get(next)!, p.seen)) fresh.push(item);
        ready.delete(next++);
      }
      if (fresh.length) {
        if (!painted) {
          painted = true;
          grid.innerHTML = "";
        }
        grid.insertAdjacentHTML("beforeend", fresh.map(item => posterCard(item)).join(""));
      }
      settled++;
      if (settled === p.refs.length && !painted && !p.refs.some(page => page.failed)) {
        grid.innerHTML = `<p class="muted">No results for “${escapeHtml(query)}”.</p>`;
      }
      if (settled === p.refs.length) {
        p.loading = false;
        if (!painted && p.refs.some(page => page.failed)) grid.textContent = "Could not load search results.";
      }
      if (wrap && !p.loading) wrap.innerHTML = moreButton(p);
    }),
  );
}

/** Append the next page across the active query's catalogs (the Load more click handler). */
export async function loadMoreSearch(retry = false, action?: HTMLElement): Promise<void> {
  const p = paging;
  if (action && !document.getElementById("search-more-wrap")?.contains(action)) return;
  if (!p || p.loading || document.getElementById("search-grid") !== p.grid || !p.current()) return;
  p.loading = true;
  const fresh = await fetchPage(p, retry, action);
  p.loading = false;
  if (p !== paging || !p.current()) return; // a new query superseded this page
  if (document.getElementById("search-grid") !== p.grid) return;
  if (fresh.length) {
    if (!p.grid.querySelector("a.poster")) p.grid.innerHTML = "";
    p.grid.insertAdjacentHTML("beforeend", fresh.map(item => posterCard(item)).join(""));
  } else if (!p.seen.size && p.refs.every(page => page.done)) {
    p.grid.textContent = "No results.";
  }
  const wrap = document.getElementById("search-more-wrap");
  if (wrap) updatePageAction(wrap, moreButton(p), p.grid, fresh.length, action);
}

// --- As-you-type suggestions --------------------------------------------------------------------
// A lightweight typeahead under the search box: matching RECENT searches (instant, local) plus the top
// few TITLE matches from a quick single-catalog lookup. Distinct from the full streaming results in the
// grid below: this lets you jump straight to a title's Detail or repeat a recent query while typing.

interface SearchPreview {
  pages: Promise<MetaItem[] | null>[];
  current: () => boolean;
}

let suggestions: AbortController | undefined;
function cancelSuggestions(): void {
  suggestions?.abort();
  suggestions = undefined;
}

/** Top title suggestions for `query` from the first one or two searchable catalogs (fast; suggestions do
 *  not need every source). De-duped by id, capped at `limit`. [] on any failure. */
async function fetchSuggestions(addons: Addon[], query: string, mounted: () => boolean, signal: AbortSignal,
  preview?: SearchPreview, limit = 6): Promise<MetaItem[] | null> {
  const { refs, current: owner } = searchOrder(addons, query);
  const current = () => mounted() && owner();
  if (!refs.length) return [];
  const seen = new Set<string>();
  const out: MetaItem[] = [];
  for (const [index, ref] of refs.slice(0, 2).entries()) {
    if (!current()) return null;
    let metas: MetaItem[] = [];
    try {
      metas = preview ? (await preview.pages[index] ?? []) : await fetchSearchPage(ref, query, 0, current, signal);
    } catch {
      metas = [];
    }
    if (!current()) return null;
    for (const m of metas) {
      if (seen.has(m.id)) continue;
      seen.add(m.id);
      out.push(m);
      if (out.length >= limit) return out;
    }
  }
  return out;
}

function recentRow(q: string): string {
  return `<a class="suggest-row suggest-recent" role="option" href="#/search/${encodeURIComponent(q)}">
    <span class="suggest-ico" aria-hidden="true">↩</span><span class="suggest-name">${escapeHtml(q)}</span></a>`;
}
function titleRow(m: MetaItem): string {
  const thumb =
    typeof m.poster === "string" && /^https:\/\//i.test(m.poster)
      ? `<img class="suggest-thumb" src="${escapeHtml(m.poster)}" alt="" loading="lazy" />`
      : `<span class="suggest-thumb suggest-thumb-empty" aria-hidden="true"></span>`;
  const year = (m as { year?: string | number }).year;
  const meta = year ? `<span class="suggest-year">${escapeHtml(String(year))}</span>` : "";
  return `<a class="suggest-row" role="option" href="#/detail/${encodeURIComponent(m.type)}/${encodeURIComponent(m.id)}">
    ${thumb}<span class="suggest-name">${escapeHtml(m.name)}</span>${meta}</a>`;
}

function paintSuggest(html: string): void {
  const panel = document.getElementById("search-suggest");
  if (!panel) return;
  panel.innerHTML = html;
  const open = html.trim().length > 0;
  panel.hidden = !open;
  document.getElementById("search-input")?.setAttribute("aria-expanded", String(open));
}

/** Hide + clear the suggestions panel (on submit, escape, blur, or navigation). */
export function hideSuggestions(): void {
  cancelSuggestions();
  paintSuggest("");
}

/** Update the typeahead for the current input value: matching recents paint immediately, title
 *  suggestions append once the quick lookup resolves (guarded against stale responses). Empty
 *  query shows recent searches only. The caller debounces calls so we do not fetch on every keystroke. */
export async function updateSearchSuggestions(addons: Addon[], query: string, preview?: SearchPreview): Promise<void> {
  const q = query.trim();
  cancelSuggestions();
  const recents = recentSearches().filter(
    (r) => r.toLowerCase() !== q.toLowerCase() && (!q || r.toLowerCase().includes(q.toLowerCase())),
  );
  const recentHtml = recents.slice(0, 5).map(recentRow).join("");
  paintSuggest(recentHtml); // instant: recents first
  if (!q) return;
  const panel = document.getElementById("search-suggest");
  if (!panel) return;
  const controller = suggestions = new AbortController();
  const mounted = () => !controller.signal.aborted && document.getElementById("search-suggest") === panel &&
    (!preview || preview.current());
  const titles = await fetchSuggestions(addons, q, mounted, controller.signal, preview);
  if (!titles || !mounted()) return;
  paintSuggest(recentHtml + titles.map(titleRow).join(""));
}

function prompt(): string {
  return `<p class="muted">Type a title to search across your installed catalog add-ons.</p>`;
}

/** Recent-search chips (one-tap repeat), or the prompt when there is no history. */
function recentChips(): string {
  const recents = recentSearches();
  if (!recents.length) return prompt();
  const chips = recents
    .map((q) => `<a class="chip recent-chip" href="#/search/${encodeURIComponent(q)}">${escapeHtml(q)}</a>`)
    .join("");
  return `<div class="recent-searches"><span class="muted">Recent</span>${chips}</div>`;
}
