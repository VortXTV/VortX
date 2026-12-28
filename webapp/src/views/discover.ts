import { catalogueArtwork } from "../lib/browsePresentation";
import { bindPosterOwner } from "../lib/posterOwner";
import { addonOrder } from "../lib/addonOrder";
import type { Addon, MetaItem } from "../lib/types";
import { catalogRefs, catalogPages, type CatalogRef } from "../lib/addon";
import { escapeHtml, httpUrl } from "../lib/dom";
import { catalogKey } from "../lib/homeChoices";
import { catalogueLabel } from "../lib/homeLayout";
import { hashFor } from "../lib/router";
import { catalogueName, liveCatalogue, watchLiveCatalogue } from "./liveCatalogue";
import { isLiveType } from "../lib/liveGuide";
import { bindFamilyPicker } from "./familyPicker";
import { bindDiscoverFilters } from "./discoverFilters";
import { guideAddress } from "./discoverGuide";
import { mountFeatured, posterCard, updatePageAction } from "./board";
import { LIVE_LOCKS_KEY, liveLocks } from "../lib/liveLocks";
import { dismissDiscoverPreview, previewAccess, showDiscoverPreview } from "./discoverPreview";

// Discover: browse ONE catalog at a time, matching the app. A featured hero, a content-type switch, the
// catalogs of that type as selectable chips, then the selected catalog's poster grid with Load more.
// (The old version merged every catalog of a type into one grid; the apps pick a single catalog.)

/** The distinct content types present across installed add-on catalogs, for the type switch. */
export function discoverTypes(addons: Addon[], purpose: "browse" | "search" = "browse"): string[] {
  // Movie and series have built-in Search routes. Other types need a browsable catalogue.
  const types = new Set<string>(purpose === "search" ? ["movie", "series"] : []);
  for (const ref of catalogRefs(addons)) types.add(ref.def.type);
  const order = ["movie", "series", "channel", "tv"];
  return Array.from(types).sort((a, b) => {
    const ia = order.indexOf(a);
    const ib = order.indexOf(b);
    if (ia !== -1 || ib !== -1) return (ia === -1 ? 99 : ia) - (ib === -1 ? 99 : ib);
    return a < b ? -1 : 1;
  });
}

function catalogsForType(addons: Addon[], type: string): CatalogRef[] {
  return catalogRefs(addons).filter((r) => r.def.type === type);
}

function catalogLabel(ref: CatalogRef): string {
  const label = ref.def.name?.trim() || `${ref.def.id} ${ref.def.type}`.trim();
  return catalogueLabel(label, "Catalogue");
}

// Module state: the active type + selected catalog + that catalog's pagination. The selected catalog
// persists across renders when it is still valid (so switching type, then back, keeps your place).
let curAddons: Addon[] = [];
let curType = "";
let curKey = "";
let ownsSelection: (() => boolean) | undefined;
let reqToken = 0;

function selectType(addons: Addon[], type: string) {
  const order = addonOrder(addons, "catalog", "discover");
  curAddons = order.addons;
  curType = type;
  const refs = catalogsForType(curAddons, type);
  if (!ownsSelection?.() || !refs.some(r => catalogKey(r) === curKey)) curKey = refs[0] ? catalogKey(refs[0]) : "";
  ownsSelection = order.current;
  return refs;
}

interface CatState {
  ref: CatalogRef;
  pages: ReturnType<typeof catalogPages>;
  controller: AbortController;
  grid: HTMLElement;
  live: ReturnType<typeof watchLiveCatalogue>;
  filters?: ReturnType<typeof bindDiscoverFilters>;
  artwork?: ReturnType<typeof catalogueArtwork>;
  started?: boolean;
  token: number;
  canPreview: () => boolean;
  canGuide: () => boolean;
  current: () => boolean;
}
let cat: CatState | null = null;

export function disposeDiscover(): void {
  const previous = cat;
  cat = null;
  previous?.filters?.dispose();
  previous?.live.dispose();
  previous?.artwork?.dispose();
  previous?.controller.abort();
  const picker = document.getElementById("family-picker-slot");
  if (picker) { picker.hidden = true; picker.textContent = ""; }
  dismissDiscoverPreview();
}

if (typeof window !== "undefined") window.addEventListener?.("storage", ({ key }) => {
  if (key === LIVE_LOCKS_KEY && cat) disposeDiscover();
});

/** Render the Discover shell: featured hero + type chips + catalog chips + an empty grid. */
export function renderDiscoverShell(host: HTMLElement, addons: Addon[], type: string): void {
  disposeDiscover();
  const refs = selectType(addons, type);

  const typeTabs = discoverTypes(curAddons)
    .map(
      (t) =>
        `<a class="chip${t === type ? " selected" : ""}" href="${escapeHtml(hashFor({ name: "discover", type: t }))}">${escapeHtml(
          titleCase(t),
        )}</a>`,
    )
    .join("");
  const labels = refs.map(catalogLabel);
  const names = refs.map((r, i) => labels.indexOf(labels[i]) === labels.lastIndexOf(labels[i]) ? labels[i]
    : labels[i] + " · " + catalogueLabel(r.addon.manifest.name, "Source " + (i + 1)));
  const catChips = refs.map((ref, i) => {
    const key = catalogKey(ref), selected = key === curKey;
    const suffix = names.indexOf(names[i]) !== names.lastIndexOf(names[i]) ? " · " + (i + 1) : "";
    return `<button class="chip${selected ? " selected" : ""}" data-action="discover-catalog"
      data-key="${key}" aria-pressed="${selected}">${escapeHtml(names[i])}${suffix}</button>`;
  }).join("");

  host.innerHTML = `
    <div class="discover">
      <section class="featured" id="featured" aria-label="Featured" hidden></section>
      <div class="discover-head">
        <h1 class="page-title">Discover</h1>
        <span id="family-picker-slot" hidden></span>
        <div class="type-switch" role="tablist" aria-label="Content type">${typeTabs}</div>
      </div>
      ${catChips ? `<div class="catalog-switch" aria-label="Catalogs">${catChips}</div>` : ""}
      <section id="discover-filters" aria-label="Filter and pick" hidden></section>
      <div class="grid" id="discover-grid" role="list">${gridSkeleton()}</div>
      <div class="discover-more-wrap" id="discover-more-wrap"></div>
      <div id="discover-preview-slot"></div>
    </div>`;
}

/** Load the selected catalog (defaulting to the first of the type) for `type`. */
export async function loadDiscover(addons: Addon[], type: string): Promise<void> {
  selectType(addons, type);
  await loadSelectedCatalog();
}

/** Fetch the selected catalog's first page into the grid (+ featured hero + Load more). */
async function loadSelectedCatalog(): Promise<void> {
  disposeDiscover();
  const token = ++reqToken;
  const order = addonOrder(curAddons, "catalog", "discover");
  const refs = catalogsForType(order.addons, curType);
  const ref = refs.find((r) => catalogKey(r) === curKey) ?? refs[0];
  const grid = document.getElementById("discover-grid");
  const wrap = document.getElementById("discover-more-wrap");
  if (grid) mountFeatured([]);
  if (!grid || !ref) {
    if (grid) grid.innerHTML = `<p class="muted">No catalogs for this type. Add a catalog add-on.</p>`;
    if (wrap) wrap.innerHTML = "";
    return;
  }
  // Discover can admit posters alone. A guide also needs the ordinary Live grant on this
  // exact installation and a single selected catalogue, including on later pages.
  const live = isLiveType(ref.def.type) && refs.filter(r => catalogKey(r) === curKey).length === 1
    ? addonOrder([ref.addon], "catalog") : null;
  const route = globalThis.location?.hash;
  const locks = liveLocks();
  const ownsPreview = previewAccess(ref.addon.transportUrl);
  const canPreview = () => locks.current() && ownsPreview();
  let observeFamily: ReturnType<typeof bindFamilyPicker>;
  const state: CatState = {
    ref, grid, pages: catalogPages(ref, undefined, {
      observePage(rows, envelope, headers, _strict, redirected) {
        if (state.filters?.observePage(rows, envelope, headers, redirected)) observeFamily?.(rows);
      },
    }), token, controller: new AbortController(),
    canPreview,
    live: watchLiveCatalogue(() => {
      if (state !== cat) return;
      disposeDiscover();
      mountFeatured([]);
      grid.textContent = "The selection changed. Reopen Discover to refresh.";
      if (wrap) wrap.innerHTML = "";
    }),
    // The default Discover URL may render a different first available type. previewAccess
    // checks the original route independently, including changes before the next render.
    canGuide: () => !!live?.addons.includes(ref.addon) && live.current() && order.current() &&
      curType === ref.def.type && catalogKey(ref) === curKey,
    current: () => token === reqToken && locks.current() && !state.controller.signal.aborted && globalThis.location?.hash === route &&
      document.getElementById("discover-grid") === grid && order.current(),
  };
  cat = state;
  state.artwork = catalogueArtwork(() => gridCurrent(state));
  bindPosterOwner(grid, () => gridCurrent(state));
  const filters = document.getElementById("discover-filters");
  if (filters && order.bound && refs.filter(row => catalogKey(row) === curKey).length === 1) {
    state.filters = bindDiscoverFilters(filters, ref, grid, () => cat === state && state.current() && state.canPreview(),
      active => {
        const hero = document.getElementById("featured");
        if (hero) hero.hidden = active || !hero.querySelector(".featured-content");
      }, () => {
        state.controller.abort();
        dismissDiscoverPreview();
        grid.textContent = "The selection changed. Reopen Discover to refresh.";
        if (wrap) wrap.innerHTML = "";
      }, card => state.artwork?.track(card));
    if (state.filters?.draws) observeFamily = bindFamilyPicker(ref,
      () => cat === state && state.current() && canPreview(), state.filters.groupMatches);
  }
  grid.innerHTML = gridSkeleton();
  if (wrap) wrap.innerHTML = "";
  await loadMoreDiscover();
}

/** Select a catalog chip (no route change): update the selection + reload its grid. */
export async function selectDiscoverCatalog(key: string): Promise<void> {
  if (!cat?.current() || !key || key === curKey) return;
  const selected = catalogsForType(curAddons, curType).filter(r => catalogKey(r) === key ||
    [r.addon.transportUrl, r.def.type, r.def.id].join("|") === key);
  if (selected.length !== 1) return;
  curKey = catalogKey(selected[0]);
  document
    .querySelectorAll<HTMLElement>(".catalog-switch .chip")
    .forEach(c => {
      c.classList.toggle("selected", c.dataset.key === curKey);
      c.setAttribute("aria-pressed", String(c.dataset.key === curKey));
    });
  await loadSelectedCatalog();
}

function gridCurrent(state: CatState): boolean {
  return state.current() && state.filters?.admitted() !== false;
}

/** Append the selected catalog's next page (the Load more click handler). */
export async function loadMoreDiscover(action?: HTMLElement): Promise<void> {
  const state = cat;
  if (action && !document.getElementById("discover-more-wrap")?.contains(action)) return;
  if (!state) return;
  const rows = await state.pages.read(() => gridCurrent(state), state.controller.signal);
  if (state !== cat || state.token !== reqToken || state.grid !== document.getElementById("discover-grid")) return;
  const { grid, pages } = state;
  const wrap = document.getElementById("discover-more-wrap");
  if (!state.current()) {
    if (wrap) wrap.innerHTML = "";
    return;
  }
  if (!rows) return;
  const fresh = liveCatalogue(state.ref, rows, state.current, curAddons, state.live);
  if (state.filters && !state.filters.check()) {
    if (!state.current()) return;
    state.filters = undefined;
  }
  const initial = !state.started;
  let appended = 0;
  if (initial) grid.innerHTML = "";
  if (fresh.length) {
    state.started = true;
    appended = appendCards(grid, fresh, state);
    if (initial) mountFeatured(fresh.filter(m => httpUrl(m.background) || httpUrl(m.poster)).slice(0, 5), state.current, state.canPreview);
  } else if (initial) {
    grid.textContent = pages.failed ? "Could not load this catalog." : "No titles in this catalog yet.";
  }
  if (state.started && (fresh.length || pages.done)) state.filters?.pageAdded(pages.done);
  if (wrap) {
    const lost = pages.done && wrap.contains(document.activeElement) && !grid.querySelector("a.poster");
    updatePageAction(wrap, pages.done ? "" : moreButton(pages.issue), grid, appended, action);
    if (lost) (document.querySelector<HTMLElement>('[data-discover="edit"]') ?? document.querySelector<HTMLElement>('[data-browse="open"]'))?.focus();
  }
}

/** Keep the ordinary poster link and the optional preview as sibling controls. */
function appendCards(grid: HTMLElement, items: MetaItem[], state: CatState): number {
  let count = 0;
  const allowed = () => state === cat && state.token === reqToken && state.filters?.admitted() !== false && state.canPreview();
  const offer = allowed();
  const offerGuide = offer && state.canGuide();
  for (const item of items) {
    const card = document.createElement("div");
    card.className = "discover-card";
    card.setAttribute("role", "listitem");
    card.innerHTML = posterCard(item, undefined, false, false, false, !!state.artwork);
    card.querySelector("a.poster")?.removeAttribute("role");
    const guide = offerGuide ? guideAddress(state.ref, item) : null;
    if (guide || (offer && (item.type === "movie" || item.type === "series") && item.name?.trim() && item.id.trim())) {
      const button = document.createElement("button");
      button.className = guide ? "chip discover-guide-trigger" : "chip discover-preview-trigger";
      button.type = "button";
      button.setAttribute("aria-haspopup", "dialog");
      const label = guide ? "TV guide" : "Preview";
      button.setAttribute("aria-label", `${label} ${catalogueName(item)}`);
      button.textContent = label;
      const current = guide ? () => allowed() && state.canGuide() : allowed;
      button.addEventListener("click", () => showDiscoverPreview(button, item, current, guide));
      card.appendChild(button);
    }
    if (!state.filters || state.filters.add(item, card)) {
      grid.appendChild(card);
      state.artwork?.track(card);
      count++;
    }
  }
  return count;
}

function moreButton(issue: string): string {
  return `<button class="chip discover-more" data-action="discover-more">${issue ? escapeHtml(issue) + " · Retry" : "Load more"}</button>`;
}

function titleCase(value: string): string {
  return value.length ? value[0].toUpperCase() + value.slice(1) : value;
}

function gridSkeleton(): string {
  return Array.from({ length: 18 })
    .map(() => `<div class="poster poster-skeleton" aria-hidden="true"><div class="poster-art"></div></div>`)
    .join("");
}
