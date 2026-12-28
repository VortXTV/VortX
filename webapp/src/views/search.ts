import { bindSearchIntent } from "./searchIntent";
import { searchPageKey, type SearchVisit } from "../lib/searchIntent";
import { bindPosterOwner } from "../lib/posterOwner";
import { addonOrder } from "../lib/addonOrder";
import type { Addon, MetaItem } from "../lib/types";
import { acceptsSearch, catalogPages, distinctTitles, fetchSearchPage, searchableRefs, searchType, type CatalogRef } from "../lib/addon";
import { onSearchStorageChanged, ordinarySearch } from "../lib/addonSearch";
import { exportGuard, layoutName, readLayout, visibleBingeSearch } from "../lib/homeLayout";
import { openHomeViewer } from "../lib/homeChoices";
import { catalogueName, liveCatalogue, watchLiveCatalogue } from "./liveCatalogue";
import { discoverTypes } from "./discover";
import { replaceRoute } from "../lib/router";
import { acceptNewLocalViewer } from "../lib/profiles";
import { onSessionAuthority } from "../lib/vault";
import { escapeHtml } from "../lib/dom";
import { posterCard, updatePageAction } from "./board";
import { addRecentSearch, recentSearches } from "../lib/store";

// Search: query the searchable catalogs across installed add-ons and show a merged poster grid. The
// query lives in the URL (#/search/<q>) so a search is shareable and survives a refresh.

let live: ReturnType<typeof watchLiveCatalogue> | undefined;

/** Render the search shell with the query reflected in the input; loadSearch fills the grid. */
export function renderSearchShell(host: HTMLElement, query: string, bingecat = false): void {
  live?.dispose();
  live = watchLiveCatalogue(() => {
    cancelGrid();
    hideSuggestions();
    for (const id of ["search-grid", "search-more-wrap"]) {
      const node = document.getElementById(id);
      if (node) node.innerHTML = "";
    }
  });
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
      <button type="button" class="chip" id="search-refine" aria-controls="search-refinements" aria-expanded="false" hidden>Refine titles</button>
      <section id="search-refinements" aria-label="Refine titles" hidden></section>
      <div class="grid" id="search-grid" role="list">${bingecat ? bingePrompt() : query ? "" : recentChips()}</div>
      <div class="search-more-wrap" id="search-more-wrap"></div>
    </div>`;
}

interface BingeSearch {
  refs: CatalogRef[];
  current: () => boolean;
  custom: boolean;
  labels: string[];
  allows?: (addon: Addon, type: string) => boolean;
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
    candidates = visibleBingeSearch(owner.addons, saved, viewer.catalogLayout?.hidden)
      .filter(({ addon, def }) => owner.search?.allows(addon, def.type));
  } catch { return unavailable; }
  const grants = candidates.map(ref => searchGrant(ref));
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
      const type = searchType(ref.def.type);
      if ((selected >= 0 && i !== selected) || types.has(type) || !acceptsSearch(ref, query)) return false;
      types.add(type);
      return true;
    });
    return { refs, current: () => current() && refs.every(ref => acceptsSearch(ref, query)),
      custom: true, allows: owner.search?.allows, labels: refs.map(ref => labels[candidates.indexOf(ref)]) };
  };
}

// Re-check the captured manifest as well as the installation before dispatch, after a reader
// wait, and before showing a result. An old grant cannot follow a replaced definition.
function searchGrant({ addon, def }: CatalogRef, query?: string) {
  const transport = addon.transportUrl, manifest = addon.manifest, provider = manifest.id, type = def.type, id = def.id;
  const resources = () => JSON.stringify([manifest.resources, manifest.types, manifest.idPrefixes]);
  const declaration = resources();
  return () => addon.transportUrl === transport && addon.manifest === manifest && manifest.id === provider &&
    resources() === declaration &&
    def.type === type && def.id === id && addon.manifest.catalogs?.includes(def) &&
    acceptsSearch({ addon, def }, query);
}

let unwatchSearch: (() => void) | undefined;

// Detail may leave the old form in the DOM underneath its overlay.
let formRevision = 0;
type OpenHit = (visit: SearchVisit) => boolean;
const searchForms = new WeakMap<HTMLElement, { mounted(): boolean; open: OpenHit }>();

/** Live search and typeahead share the same form, viewer and installed add-ons.
 * A queued timer from a replaced form must never use its replacement's providers. */
export function bindSearchForm(getAddons: () => Addon[], submit: (query: string) => void, open?: OpenHit): void {
  const form = document.getElementById("search-form");
  const input = document.getElementById("search-input") as HTMLInputElement | null;
  if (!form || !input) return;
  const addons = getAddons(), order = addonOrder(addons, "search"), viewer = order.current;
  const bingecat = form.hasAttribute("data-bingecat") ? bindBingeSearch(addons) : undefined;
  const binding = ++formRevision;
  const mounted = () => binding === formRevision && document.getElementById("search-form") === form &&
    document.getElementById("search-input") === input && getAddons() === addons && viewer();
  const grid = document.getElementById("search-grid");
  if (grid && open) searchForms.set(grid, { mounted, open });
  let timer = 0, revision = 0;
  const cancel = () => {
    window.clearTimeout(timer);
    revision++;
    cancelSuggestions();
  };
  // A different tab can change exclusions while this page is visible. Retire the entire
  // form, including already painted titles, and wait for fresh input before sending anything.
  unwatchSearch?.();
  const refresh = (key: string | null) => {
    if ((key !== null && key !== order.search?.key) || binding !== formRevision || document.getElementById("search-form") !== form) return;
    const host = form.closest(".discover")?.parentNode;
    const focused = document.activeElement === input;
    disposeSearch(true);
    if (!(host instanceof HTMLElement)) return;
    if (key === null) acceptNewLocalViewer();
    renderSearchShell(host, "", !!bingecat);
    bindSearchForm(getAddons, submit, open);
    if (focused) document.getElementById("search-input")?.focus();
  };
  const unsubscribe = onSearchStorageChanged(refresh);
  const offSession = onSessionAuthority(() => refresh(null));
  unwatchSearch = () => {
    unsubscribe();
    offSession();
    cancel();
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
    const query = input.value.trim();
    if (bingecat) void queryCatalogs(addons, query, { bingecat: bingecat(query) });
    // A cancelled edit can return to the same hash, where navigation alone emits no change.
    else if (!paging && query && location.hash === "#/search/" + encodeURIComponent(query))
      void queryCatalogs(addons, query, { record: true });
    else submit(query);
  });
  input.addEventListener("input", () => {
    if (!mounted() || !paging || paging.grid !== grid || input.value.trim() === paging.query) return;
    cancelGrid();
    grid.innerHTML = bingecat ? bingePrompt() : "";
    const more = document.getElementById("search-more-wrap");
    if (more) more.innerHTML = "";
  });
  // On the dedicated surface, no text goes into the address bar, recents or typeahead.
  if (bingecat) return;
  // A storage change may retire the viewer before the event that repaints this form.
  // Catch both ordinary navigation and middle-click while the links still exist.
  const stopStaleLink = (event: Event) => {
    if ((event.target as Element | null)?.closest("a") && !mounted()) {
      event.preventDefault();
      event.stopImmediatePropagation();
    }
  };
  const shell = form.closest(".discover");
  shell?.addEventListener("click", stopStaleLink, true);
  shell?.addEventListener("auxclick", stopStaleLink, true);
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
  catalogues: CatalogRef[];
  installed: Addon[];
  seen: Set<string>;
  loading: boolean;
  current: () => boolean;
  grid: HTMLElement;
  intent?: ReturnType<typeof bindSearchIntent>;
}
let paging: SearchPaging | null = null;

function cancelGrid(): void {
  paging?.intent?.dispose();
  paging?.controller.abort();
  paging = null;
}

export function disposeSearch(clearVisible = false): void {
  formRevision++;
  live?.dispose();
  live = undefined;
  unwatchSearch?.();
  unwatchSearch = undefined;
  cancelGrid();
  hideSuggestions();
  if (!clearVisible) return;
  const surface = document.getElementById("search-form")?.closest(".discover");
  if (surface) surface.innerHTML = '<p class="muted" role="status">Refreshing Search…</p>';
  if (/^#\/search(?:\/|$)/.test(globalThis.location?.hash ?? "")) {
    replaceRoute({ name: "search", query: "" });
    document.title = "Search · VortX";
  }
}

// Keep one searchable catalogue per type. An explicit order decides both which one and which
// results come first, without sending a query to any additional provider.
function searchOrder(addons: Addon[], query?: string) {
  const order = addonOrder(addons, "search");
  // A disabled first choice can expose the next provider. BingeCat always needs its
  // dedicated submission and must never inherit a generic query or a focus suggestion.
  const ordinary = order.addons.filter(ordinarySearch);
  const refs = searchableRefs(ordinary, discoverTypes(ordinary, "search"), query, ({ addon, def }) =>
    order.search?.allows(addon, def.type) ?? true);
  const grants = refs.map(ref => searchGrant(ref, query));
  if (order.custom) refs.sort((a, b) => order.addons.indexOf(a.addon) - order.addons.indexOf(b.addon));
  const safe = exportGuard(order.addons);
  const labels = refs.map(({ addon, def }, i) => {
    const name = addon.manifest.name;
    const provider = layoutName(name) && safe(name) ? name : "Add-on " + (i + 1);
    return layoutName(def.type) && safe(def.type) ? provider + " · " + def.type : provider;
  });
  return { ...order, refs, labels, allows: order.search?.allows, current: () => order.current() && grants.every(valid => valid()) };
}

async function readResults(p: SearchPaging, index: number) {
  const items = await p.refs[index].read(p.current, p.controller.signal);
  return items && liveCatalogue(p.catalogues[index], items, p.current, p.installed, live);
}

/** Keep healthy cursors independent of an unavailable catalog and its pending offset. */
async function fetchPage(p: SearchPaging, retry: boolean, action?: HTMLElement): Promise<MetaItem[]> {
  const active = p.refs.filter((page, index) => !page.done && page.failed === retry &&
    (!retry || !action || action.dataset.provider === String(index)));
  const results = await Promise.all(active.map(page => readResults(p, p.refs.indexOf(page))));
  if (!p.current()) return [];
  results.forEach((items, index) => { if (items) p.intent?.append(p.refs.indexOf(active[index]), items); });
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
  const selection = bingecat ?? searchOrder(addons, query);
  const { refs, custom, current } = selection;
  if (record && refs.length && "bound" in selection && selection.bound && current()) addRecentSearch(query);
  grid.innerHTML = `<p class="muted">Searching for “${escapeHtml(query)}”…</p>`;
  if (wrap) wrap.innerHTML = "";
  const route = globalThis.location?.hash;
  const p: SearchPaging = {
    controller: new AbortController(),
    query,
    catalogues: refs,
    installed: addons,
    refs: refs.map((ref, index) => {
      const page = catalogPages(ref, query, {
        cardKey: searchPageKey, include: item => selection.allows?.(ref.addon, item.type) ?? true,
        retainDuplicate: item => item.type === "movie" || item.type === "series",
      });
      page.label = selection.labels[index];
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
  const pages = p.refs.map((_, index) => readResults(p, index));
  if (suggest) void updateSearchSuggestions(addons, query, { pages, current: p.current });
  const form = searchForms.get(grid);
  if (form && (bingecat ? refs.length : "bound" in selection && selection.bound) && current()) {
    p.intent = bindSearchIntent(grid, { refs, query, labels: selection.labels, installed: addons,
      dedicated: !!bingecat, current: () => p.current() && form.mounted(), owner: current, open: form.open, hideSuggestions });
  }
  if (!refs.length) {
    const eligible = bingecat ? undefined : searchOrder(addons);
    grid.innerHTML = bingecat
      ? '<p class="muted">BingeCat has no search catalogue for this query. Check <a href="#/addons">Add-ons</a>.</p>'
      : eligible?.refs.length
      ? `<p class="muted">Your add-ons don’t accept this query. Try a different search.</p>`
      : eligible?.addons.length
      ? '<p class="muted">No eligible search is on. Check Search in <a href="#/addons">Add-ons</a>.</p>'
      : `<p class="muted">No search-capable add-on is installed yet. Add one on the Add-ons page.</p>`;
    return;
  }
  // Request in parallel. Wait for the initial skips before offering another page.
  let painted = false;
  let settled = 0;
  // Ordered searches paint each ready prefix once. The default still streams on arrival.
  const ready = new Map<number, { index: number; metas: MetaItem[] }>();
  let next = 0;
  await Promise.all(
    pages.map(async (page, index) => {
      const metas = await page;
      if (!metas || !p.current()) return;
      ready.set(custom ? index : next, { index, metas });
      const fresh: MetaItem[] = [];
      while (ready.has(next)) {
        const page = ready.get(next)!;
        p.intent?.append(page.index, page.metas);
        for (const item of distinctTitles(page.metas, p.seen)) fresh.push(item);
        ready.delete(next++);
      }
      if (fresh.length) {
        if (!painted) {
          painted = true;
          grid.innerHTML = "";
        }
        grid.insertAdjacentHTML("beforeend", fresh.map(item => posterCard(item)).join(""));
      }
      p.intent?.refresh();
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
  const before = p.intent?.buttons.length ?? 0;
  p.intent?.refresh();
  if (wrap && p.intent?.open) {
    const focused = wrap.contains(document.activeElement) ? document.activeElement as HTMLElement : null;
    wrap.innerHTML = moreButton(p);
    const same = [...wrap.querySelectorAll("button")].find(button =>
      button.dataset.action === focused?.dataset.action && button.dataset.provider === focused?.dataset.provider);
    if (focused) ((focused === action && p.intent.buttons[before]) || same || wrap.querySelector("button") ||
      document.getElementById("search-refine"))?.focus();
  } else if (wrap) updatePageAction(wrap, moreButton(p), p.grid, fresh.length, action);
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
  const { refs, current: owner, allows } = searchOrder(addons, query);
  const current = () => mounted() && owner();
  if (!refs.length) return [];
  const seen = new Set<string>();
  const out: MetaItem[] = [];
  for (const [index, ref] of refs.slice(0, 2).entries()) {
    if (!current()) return null;
    let metas: MetaItem[] = [];
    try {
      metas = preview ? (await preview.pages[index] ?? []) : liveCatalogue(ref, await fetchSearchPage(ref, query, 0, current, signal), current, addons, live);
    } catch {
      metas = [];
    }
    if (!current()) return null;
    for (const m of metas) {
      if (seen.has(m.id) || (allows && !allows(ref.addon, m.type))) continue;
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
    ${thumb}<span class="suggest-name">${escapeHtml(catalogueName(m))}</span>${meta}</a>`;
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
  const recents = viewerRecents().filter(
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

/** Navigation can fall back to the owner. A missing or temporary viewer cannot borrow
 * that history, even when a cross-tab change rebuilds the form before navigation. */
function viewerRecents(): string[] {
  const viewer = addonOrder([], "search");
  if (!viewer.bound) return [];
  const recents = recentSearches();
  return viewer.current() ? recents : [];
}

/** Recent-search chips (one-tap repeat), or the prompt when there is no history. */
function recentChips(): string {
  const recents = viewerRecents();
  if (!recents.length) return prompt();
  const chips = recents
    .map((q) => `<a class="chip recent-chip" href="#/search/${encodeURIComponent(q)}">${escapeHtml(q)}</a>`)
    .join("");
  return `<div class="recent-searches"><span class="muted">Recent</span>${chips}</div>`;
}
