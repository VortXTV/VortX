import { displayText, displayInitial } from "../lib/displayText";
import { LIVE_LOCKS_KEY } from "../lib/liveLocks";
import { addonOrder, affectsAddonOrder } from "../lib/addonOrder";
import type { Addon, MetaItem } from "../lib/types";
import { catalogRefs, catalogPages, supportsResource, type CatalogRef } from "../lib/addon";
import { escapeHtml, httpUrl, cssImageURL } from "../lib/dom";
import { hashFor } from "../lib/router";
import { isSchedule } from "../lib/series";
import { trailerTitle } from "../lib/trailer";
import { trailerYouTubeID } from "../lib/trailerPlayback";
import { icon } from "../lib/icons";
import { type CWEntry, hiddenRailCount, isRailHidden, libraryText, retirePosterSaves, savedPosterItems } from "../lib/store";
import { catalogLayout } from "./catalogLayout";
import type { MountedTitle } from "./catalogRows";
import { bindPosterOwner } from "../lib/posterOwner";
import { openHomeChoices } from "../lib/homeChoices";
import { retireContinueEpisodes, type ContinueView } from "../lib/continueView";
import { continueCard, continueTools, type ContinueCard } from "./continueCards";
import { bindHomeWatch, type ResumeVisit } from "./homeWatch";
import { catalogueCaption, catalogueName, liveCatalogue, watchLiveCatalogue } from "./liveCatalogue";
import { bindHomeStations } from "./liveHome";
import { rememberReleases, retireReleases } from "../lib/releaseCalendar";
import { bindHomeReleases } from "./homeReleases";
import { bindDiscoverShelves } from "./discoverShelves";
import { catalogueLabel, isBingeCat } from "../lib/homeLayout";
import { dashboardShell } from "./catalogDashboard";
import { personaliseBoard } from "./homePersonalisation";
import { browseArtwork, catalogueArtwork } from "../lib/browsePresentation";
import { getSettings } from "../lib/settings";
import { previewFeatured } from "./featuredTrailer";
import { canDisplaySavedPosters, onSessionAuthority, sessionOwner } from "../lib/vault";

// The Home board: one poster rail per loadable catalog across the installed add-ons (the same shape as
// desktop/src/main.ts renderBoard, but fetched directly from the add-on protocol instead of read from
// the engine's `board` model). Rails stream in as their fetches resolve so the page fills progressively.
// A route disposal or newer board load invalidates all callbacks owned by the previous surface.
let boardGeneration = 0;
let releaseBoard: (() => void) | undefined;

/** Stable identity for a catalog rail (type:id:addon), used to remember which rails the user hid. */
function railKey(ref: CatalogRef): string {
  return `${ref.def.type}:${ref.def.id}:${ref.addon.manifest.id ?? ""}`;
}

/** A missing route cannot identify a catalogue choice or form a usable request. */
function homeCatalogs(addons: Addon[], withLayout: boolean): CatalogRef[] {
  return catalogRefs(addons, withLayout ? "home" : "browse").filter(({ addon, def }) => libraryText(addon.transportUrl) &&
    (!isBingeCat(addon.transportUrl) || supportsResource(addon, "catalog", def.type)) &&
    (addon.manifest.id == null || libraryText(addon.manifest.id)) && libraryText(def.type) && libraryText(def.id));
}

/** Render the static Home shell; rails are filled in by loadBoard as catalogs resolve. */
export function renderBoardShell(host: HTMLElement, addons: Addon[]) {
  const order = addonOrder(addons, "catalog", "home");
  const refs = homeCatalogs(order.addons, order.bound);
  if (!refs.length && !order.bound) {
    host.innerHTML = emptyBoard();
    return order;
  }
  // Synced exclusions have no mounted rail. Local hides keep their original request index for live edits.
  const layout = order.bound ? catalogLayout(refs, order.addons) : undefined;
  const rails = (layout?.indices ?? refs.map((_, i) => i))
    .map(i => {
      const ref = refs[i];
      if (layout?.blocked.has(i) || isRailHidden(railKey(ref))) return "";
      const title = escapeHtml(layout?.names[i] ?? railTitle(ref));
      return `
      <section class="rail-section" aria-labelledby="rail-${i}"${layout?.hidden.has(i) ? " hidden" : ""}>
        <div class="rail-head">
          <h2 class="rail-title" id="rail-${i}">${title}</h2>
          <button type="button" id="feature-${i}" data-feature class="board-unhide" hidden aria-label="Feature ${title} from ${escapeHtml(catalogueLabel(ref.addon.manifest.name, "catalog"))}">Feature</button>
          <button class="rail-hide"${layout?.editable ? "" : ` data-action="hide-rail" data-rail-key="${escapeHtml(railKey(ref))}"`} title="Hide this row" aria-label="Hide ${title}">×</button>
        </div>
        <div class="rail" id="rail-body-${i}" role="list">${railSkeleton()}</div>
      </section>`;
    })
    .join("");
  const hidden = hiddenRailCount();
  const tools = `<div class="board-tools">
    <span id="home-status" role="status"></span>
    <button class="board-unhide" id="edit-catalogs" type="button" aria-expanded="false" aria-controls="catalog-dashboard" hidden>Home layout</button>
    <button class="board-unhide" id="featured-auto" type="button" hidden>Automatic spotlight</button>
    <button class="board-unhide" id="home-taste" type="button" hidden>Use my history and Library for Top Picks</button>
    <button id="rail-unhide" class="board-unhide" data-action="show-hidden"${hidden ? "" : " hidden"}>Show ${hidden} hidden row${hidden === 1 ? "" : "s"}</button></div>`;
  host.innerHTML = `<div class="board">${tools}${layout?.editable ? dashboardShell() : ""}<section class="featured" id="featured" aria-label="Featured" hidden></section>${order.bound ? '<div id="home-viewing" hidden></div><section class="rail-section" id="home-stations" aria-labelledby="rail-stations" hidden></section><section class="rail-section" id="home-releases" aria-labelledby="rail-releases" hidden></section><div id="home-shelves" hidden></div>' : ""}${topPicksPlaceholder()}<div id="home-catalogs">${refs.length ? rails : emptyBoard()}</div></div>`;
  const board = host.querySelector?.<HTMLElement>(".board");
  if (board) bindPosterOwner(board, order.current);
  return { ...order, layout };
}

function topPicksPlaceholder(): string {
  return `
    <section class="rail-section" id="top-picks" aria-labelledby="rail-top-picks" hidden>
      <div class="rail-head pick-head">
        <h2 class="rail-title" id="rail-top-picks">Top Picks for You</h2>
        <span role="status" id="pick-status"></span>
        <button class="board-unhide" id="home-restore-picks" type="button" hidden>Restore dismissed picks</button>
      </div>
      <div class="rail" id="top-picks-body" role="list">${railSkeleton()}</div>
    </section>`;
}

/** Partition the existing, already deduplicated rail without changing its actions or order. */
export function viewingRails(progress: CWEntry[], split: boolean, recent: MetaItem[], view?: ContinueView, expanded = false): string {
  const rows = view?.rows ?? progress;
  let controls = view ? continueTools(view, expanded) : "";
  function rail(items: CWEntry[], id: string, suffix = "") {
    if (!items.length) return "";
    const tools = controls;
    controls = "";
    return `
      <section class="rail-section" aria-labelledby="${id}">
        <h2 class="rail-title" id="${id}">Continue Watching${suffix}</h2>
        ${tools}
        <div class="rail" role="list">${items.map(item => removableCard(item, "cw", "Remove from Continue Watching",
          item.duration > 0 ? item.position / item.duration : undefined, view && continueCard(item, view))).join("")}</div>
      </section>`;
  }
  const sections = (split
    ? rail(rows.filter(row => row.type === "movie"), "rail-cw-movies", " · Movies") +
      rail(rows.filter(row => row.type === "series"), "rail-cw-series", " · Series") +
      rail(rows.filter(row => row.type !== "movie" && row.type !== "series"), "rail-cw-other", " · Other")
    : rail(rows, "rail-cw")) + (view ? rail(view.unknown, "rail-cw-unknown",
      view.options.mode === "idle" ? " · Unknown activity date" : " · Unknown time left") : "");
  const watching = controls ? `<section class="rail-section" aria-labelledby="rail-cw">
    <h2 class="rail-title" id="rail-cw">Continue Watching</h2>${controls}</section>` : sections;
  if (!recent.length) return watching;
  return watching + `
    <section class="rail-section" data-local-history aria-labelledby="rail-recent">
      <div class="rail-head">
        <h2 class="rail-title" id="rail-recent">Recently Watched</h2>
        <button type="button" class="rail-hide" id="home-hide-recent" aria-label="Hide Recently Watched" title="Hide this row">×</button>
      </div>
      <div class="rail" role="list">${recent.map(item => posterCard(item)).join("")}</div>
    </section>`;
}

/** Keep directional focus only if the old paging action still owns it at settlement. */
export function updatePageAction(wrap: HTMLElement, html: string, grid: HTMLElement, appended: number, action?: HTMLElement): void {
  const focused = Array.from(wrap.querySelectorAll("button")).find(button => button === document.activeElement);
  wrap.innerHTML = html;
  if (!focused) return;
  const cards = grid.querySelectorAll<HTMLElement>("a.poster");
  const same = Array.from(wrap.querySelectorAll("button")).find(button =>
    button.dataset.action === focused.dataset.action && button.dataset.provider === focused.dataset.provider);
  const target = appended && (!action || action === focused)
    ? cards[cards.length - appended]
    : same ?? wrap.querySelector("button") ?? cards[cards.length - 1];
  target?.focus();
}

/** Each rail owns a cursor and an independent retry. Only a viewer action requests a later page. */
export async function loadBoard(addons: Addon[], order: ReturnType<typeof addonOrder> & {
  layout?: ReturnType<typeof catalogLayout>;
} = addonOrder(addons, "catalog", "home"), resume?: (visit: ResumeVisit) => void): Promise<void> {
  const generation = ++boardGeneration;
  releaseBoard?.();
  const refs = homeCatalogs(order.addons, !!order.layout);
  // Only the rails change order. Keep metadata fallbacks in enabled installation order.
  const enabled = new Set(order.addons);
  const metadata = order.bound ? addons.filter(addon => enabled.has(addon)) : [];
  const route = globalThis.location?.hash;
  const current = () => generation === boardGeneration && globalThis.location?.hash === route && order.current();
  const retire = () => {
    if (generation !== boardGeneration) return;
    disposeFeatured();
    for (const id of ["featured", "top-picks"]) {
      const slot = document.getElementById(id);
      if (slot) { slot.innerHTML = ""; slot.hidden = true; }
    }
    const tools = document.getElementById("home-status")?.closest(".board-tools");
    document.getElementById("catalog-dashboard")?.remove();
    document.getElementById("home-catalogs")?.remove();
    tools?.closest(".board")?.querySelectorAll(".rail-section").forEach(row => row.remove());
    if (tools) {
      tools.innerHTML = `<span role="status">Home has changed.</span>
        <button class="board-unhide" id="home-reload" type="button">Reload Home</button>`;
      tools.querySelector("#home-reload")?.addEventListener("click", () => location.reload());
    }
  };
  const readable = () => current() && (!order.layout || order.layout.readable());
  if (!readable()) { retire(); return; }
  const live = watchLiveCatalogue(retire);
  const artwork = catalogueArtwork(readable);
  const viewer = order.bound ? openHomeChoices() : null;
  const stations = order.bound ? bindHomeStations(addons, refs, readable) : undefined;
  const repaint = new Map<number, () => void>();
  let releases: ReturnType<typeof bindHomeReleases>;
  let shelves: ReturnType<typeof bindDiscoverShelves>;
  const watch = bindHomeWatch(viewer, readable, viewingRails, () => {
    repaint.forEach(refresh => refresh());
    layout?.refreshWatch();
    board.refreshWatch();
    releases?.refresh();
    shelves?.refresh();
    stations?.refresh();
  }, resume);
  const board = personaliseBoard(metadata, refs, readable, posterCard, pool => mountFeatured(pool, readable, () => order.bound),
    retire, viewer, watch);
  // Retire this board's queued and active rails immediately. Detail may still share its metadata.
  const readers = new Map<number, AbortController>();
  const offered = new Map<number, MetaItem[]>();
  const layout = order.layout?.bind(current, railTitle, (i, hide, changed) => {
    if (changed || hide) {
      readers.get(i)?.abort();
      board.omit(i, true);
    }
    if (changed) {
      repaint.delete(i);
      offered.delete(i);
      const body = document.getElementById("rail-body-" + i);
      if (body) body.innerHTML = railSkeleton();
    }
    if (!hide) {
      const prior = offered.get(i);
      if (prior) {
        // Resume the same cursor after a hide without reusing the cancelled page's signal.
        readers.set(i, new AbortController());
        board.offer(i, prior);
      } else {
        document.getElementById("rail-body-" + i)?.closest(".rail-section")?.classList.remove("rail-empty");
        void fill(refs[i], i);
      }
    }
  }, retire, watch.reset, repeatsChanged => {
    if (repeatsChanged) board.refreshWatch();
    releases?.refresh();
    stations?.refresh();
    shelves?.refresh();
  }, artwork?.track);
  if (layout && viewer) releases = bindHomeReleases(viewer, layout.releaseRows, posterCard, watch);
  if (layout && viewer) shelves = bindDiscoverShelves(viewer, refs, layout.releaseRows, posterCard, watch);
  releaseBoard = () => {
    artwork?.dispose();
    readers.forEach(reader => reader.abort());
    releases?.dispose();
    shelves?.dispose();
    stations?.dispose();
    live.dispose();
    watch.dispose();
    layout?.dispose();
    board.dispose();
  };
  await Promise.all(refs.map(fill));

  async function fill(ref: CatalogRef, i: number) {
    const body = document.getElementById(`rail-body-${i}`);
    if (!body || !current() || order.layout?.hidden.has(i)) return;
    readers.set(i, new AbortController());
    const genre = order.layout?.genres.get(i);
    const privateCatalog = genre !== undefined || isBingeCat(ref.addon.transportUrl);
    const releaseSource = order.bound && !privateCatalog && (ref.def.type === "movie" || ref.def.type === "series");
    const shelfPage = shelves?.observeSource(i, genre);
    const withdrawn = new Set<string>();
    const pages = catalogPages(ref, undefined, { genre, privateCatalog,
      observePage: !releaseSource ? shelfPage : (rows, envelope, headers, strict, redirected) => {
        if (!mounted()) return;
        for (const id of retireReleases(ref.addon, ref.def.type, rows, envelope).keys()) withdrawn.add(id);
        shelfPage?.(rows, envelope, headers, strict, redirected);
      } });
    const mounted = () => readable() && document.getElementById("rail-body-" + i) === body &&
      !order.layout?.hidden.has(i) && order.layout?.genres.get(i) === genre && !isRailHidden(railKey(ref));
    const pending: MetaItem[] = [];
    let painted = false;
    let lastVisible: HTMLElement | undefined;
    const section = body.closest(".rail-section");
    function visibility() {
      const empty = !lastVisible && !pending.length && pages.done;
      section?.classList.toggle("rail-empty", empty);
      section?.classList.toggle("home-filtered", empty && painted);
    }
    repaint.set(i, () => {
      if (!painted) return;
      lastVisible = undefined;
      for (const card of body.querySelectorAll<HTMLElement>("a.poster")) if (watch.decorate(card)) lastVisible = card;
      visibility();
    });
    let failure: HTMLElement | undefined;
    async function advance(pressed?: HTMLButtonElement) {
      if (!mounted() || !body || (pressed && pressed.parentNode !== body)) return;
      if (genre !== undefined && !order.layout?.allowedGenre(i, genre)) { layout?.withdrawn(i); return; }
      if (!pending.length) {
        const { signal } = readers.get(i)!;
        const rows = await pages.read(mounted, signal);
        if (signal.aborted || !mounted()) return;
        if (!rows) { if (genre !== undefined) layout?.withdrawn(i); return; }
        const metas = liveCatalogue(ref, rows.filter(item => libraryText(item.id) && libraryText(item.type)), mounted, addons, live);
        if (!painted && metas.length) {
          const art = metas.filter(m => httpUrl(m.background) || httpUrl(m.poster)).slice(0, 5);
          offered.set(i, art);
          board.offer(i, art);
        }
        for (const meta of metas) pending.push(meta);
      }
      const focused = pressed && document.activeElement === pressed;
      pressed?.remove();
      failure?.remove();
      failure = undefined;
      const items = pending.splice(0, 30);
      const managed = layout?.managed(i);
      const html = items.map(item => posterCard(item, undefined, false, false, false, !!artwork || managed)).join("");
      let firstVisible: HTMLElement | undefined;
      const added: MountedTitle[] = [];
      if (!painted) body.innerHTML = "";
      if (html) {
        const batch = document.createElement("div");
        batch.innerHTML = html;
        Array.from(batch.children).forEach((node, index) => {
          const card = node as HTMLElement;
          if (watch.decorate(card)) {
            firstVisible ??= card;
            lastVisible = card;
          }
          body.appendChild(card);
          added.push({ card, item: items[index] });
          if (!managed) artwork?.track(card);
          releases?.track(card, items[index]);
          shelves?.track(i, card, items[index]);
          stations?.track(card, items[index]);
        });
        painted = true;
      }
      if (!painted) board.omit(i);
      const more = pending.length > 0 || !pages.done;
      let next: HTMLButtonElement | undefined;
      if (more) {
        const button = next = document.createElement("button");
        button.type = "button";
        button.className = "chip catalog-more";
        if (pages.failed) {
          failure = document.createElement("span");
          failure.setAttribute("role", "status");
          failure.className = "muted small";
          failure.textContent = pages.issue;
          body.appendChild(failure);
        }
        button.textContent = pages.failed ? "Retry" : "Load more";
        button.addEventListener("click", () => void advance(button));
        body.appendChild(button);
      }
      if (!managed) visibility();
      const projected = layout?.rendered(i, added, more);
      if (projected) {
        firstVisible = projected.first;
        lastVisible = projected.last;
      }
      if (focused) (firstVisible ?? next ?? lastVisible ?? document.getElementById("edit-catalogs"))?.focus();
      if (added.length) {
        const shown = added.filter(({ card }) => !card.hidden).map(({ item }) => item);
        if (releaseSource && mounted())
          rememberReleases(ref.addon, shown.filter(item => item.type === ref.def.type && !withdrawn.has(item.id)));
        board.rendered(i, shown);
      }
      releases?.rendered(i);
      shelves?.rendered(i);
      stations?.rendered(i);
    }
    await advance();
  }
}

// ---- Featured hero (the Home billboard) ----
// A faithful port of the Apple `FeaturedHeroView`: a full-bleed `background` still with the dual scrim,
// a logo-or-serif-title, the ★rating · year · runtime · genres meta row, a Play action, and a 3-line
// synopsis (max-width 760, like the app). It rotates through a small pool of top items with an ambient
// cross-fade. Reduced motion pauses rotation while manual gestures remain available.

const HERO_ROTATE_MS = 6000; // matches FeaturedHeroModel's ~6s ambient rotation
const HERO_FADE_MS = 280; // cross-fade out before swapping art + overlay, then fade back in

let releaseFeatured: (() => void) | undefined;

// A context-menu save needs the original provider title, even when the card has
// a private station alias. Keep only differing originals, as with responsive artwork.
function posterTitle(item: MetaItem) {
  const original = item.name ?? "";
  const title = displayText(original);
  const raw = original === title ? "" : ` data-poster-name="${escapeHtml(JSON.stringify(original))}"`;
  const allowed = trailerTitle(item);
  const id = allowed && (item.trailerStreams?.length || item.links?.length) ? trailerYouTubeID(item) : undefined;
  const trailer = id ? ' data-trailer-title="' + id + '"' : allowed ? " data-trailer-title" : "";
  return { label: catalogueCaption(item, title), trailer, attributes: `title="${escapeHtml(title)}"${raw}` };
}

/** One featured item's billboard markup (art layer + scrim + bottom-left content block). */
function featuredHero(item: MetaItem, bg = httpUrl(item.background) || httpUrl(item.poster)): string {
  const { label, attributes, trailer } = posterTitle(item);
  const name = escapeHtml(label);
  const logo = httpUrl(item.logo);
  const href = hashFor({ name: "detail", type: item.type, id: item.id });
  const title = logo
    ? `<h2 class="featured-logo-heading"><img class="featured-logo" src="${escapeHtml(logo)}" alt="${name}" /></h2>`
    : `<h2 class="featured-title t-hero">${name}</h2>`;
  const synopsis = item.description
    ? `<p class="featured-synopsis">${escapeHtml(displayText(item.description))}</p>`
    : "";
  return `
    <div class="featured-bg" style="background-image:${escapeHtml(cssImageURL(bg))}"></div>
    <div class="featured-scrim" aria-hidden="true"></div>
    <div class="featured-content">
      ${title}
      ${featuredMeta(item)}
      <div class="featured-actions">
        <a class="btn-primary" href="${escapeHtml(href)}" ${attributes}${trailer}>${icon("play")}<span>Play</span></a>
      </div>
      ${synopsis}
    </div>`;
}

/** ★ imdb · year · runtime · genres(3) — same order + tokens as the app's hero meta row. */
function featuredMeta(item: MetaItem): string {
  const star = item.imdbRating
    ? `<span class="featured-rating">${icon("star")}${escapeHtml(item.imdbRating)}</span>`
    : "";
  const facts: string[] = [];
  if (item.releaseInfo) facts.push(escapeHtml(displayText(item.releaseInfo)));
  if (item.runtime) facts.push(escapeHtml(displayText(item.runtime)));
  const genres = (item.genres ?? []).slice(0, 3).map(displayText).join(" · ");
  if (genres) facts.push(escapeHtml(genres));
  if (!star && !facts.length) return "";
  const factSpan = facts.length ? `<span>${facts.join("  ·  ")}</span>` : "";
  return `<div class="featured-meta">${star}${factSpan}</div>`;
}

/** Paint the existing Home or Discover pool. A change of viewer, source or route retires this mount. */
export function mountFeatured(pool: MetaItem[], current: () => boolean = () => true, canPreview: () => boolean = () => true): void {
  releaseFeatured?.();
  releaseFeatured = undefined;
  const host = document.getElementById("featured");
  if (!host) return;
  if (!pool.length) { host.innerHTML = ""; host.hidden = true; return; }
  let index = 0;
  host.hidden = false;
  bindPosterOwner(host, current);
  const manualOnly = getSettings().lightweightBrowsing;
  const show = () => {
    const item = pool[index];
    host.innerHTML = featuredHero(item, browseArtwork(item.background, true) || browseArtwork(item.poster, true));
    if (manualOnly && pool.length > 1) {
      const actions = host.querySelector(".featured-actions");
      for (const step of [-1, 1]) {
        const button = document.createElement("button");
        button.type = "button";
        button.className = "chip";
        button.setAttribute("data-feature-step", String(step));
        button.setAttribute("aria-label", step === 1 ? "Next featured title" : "Previous featured title");
        button.innerHTML = icon("chevron-left");
        button.addEventListener("click", () => {
          if (button.isConnected && manual(step, true)) {
            host.querySelector<HTMLButtonElement>(`[data-feature-step="${step}"]`)?.focus({ preventScroll: true });
          }
        });
        actions?.appendChild(button);
      }
    }
    return previewFeatured(host, item, () => current() && canPreview());
  };
  let stopPreview = show();
  if (pool.length < 2) { releaseFeatured = stopPreview; return; }

  const motion = window.matchMedia("(prefers-reduced-motion: reduce)");
  let timer: number | undefined;
  let fade: number | undefined;
  let revision = 0;
  let hovering = false;
  let finger: Touch | undefined;
  let retired = false;
  const holdingPreview = () => host.classList.contains("preview-playing") || host.classList.contains("preview-pending") ||
    host.classList.contains("preview-on-poster") || host.classList.contains("preview-settled-on-poster") ||
    host.classList.contains("preview-expanded");
  const available = (explicit = false) => !retired && !document.hidden && !host.hidden && !host.classList.contains("preview-expanded") &&
    document.getElementById("featured") === host && (explicit || !host.contains?.(document.activeElement)) &&
    !document.getElementById("card-menu") && !document.getElementById("card-trailer-status") &&
    !document.getElementById("discover-preview") && document.getElementById("player")?.getAttribute("aria-hidden") !== "false";
  const paint = (step: number) => {
    stopPreview();
    index = (index + step + pool.length) % pool.length;
    stopPreview = show();
  };
  const pause = () => {
    revision++;
    if (timer !== undefined) window.clearInterval(timer);
    if (fade !== undefined) window.clearTimeout(fade);
    timer = fade = undefined;
    host.classList.remove("is-swapping");
  };
  const resume = () => {
    pause();
    if (retired || hovering || finger || motion.matches || manualOnly) return;
    const mine = revision;
    timer = window.setInterval(() => {
      if (mine !== revision) return;
      if (document.getElementById("featured") !== host) {
        releaseFeatured?.();
        releaseFeatured = undefined;
        return;
      }
      if (motion.matches || !available() || !current() || holdingPreview()) return;
      const { ambientEffects, performance } = getSettings();
      if (performance === "reduced" || ambientEffects === "off" ||
          (ambientEffects === "system" && document.documentElement.hasAttribute?.("data-discharging"))) {
        paint(1);
        return;
      }
      host.classList.add("is-swapping");
      fade = window.setTimeout(() => {
        if (mine !== revision) return;
        fade = undefined;
        host.classList.remove("is-swapping");
        // Focus may have entered Play while the old title was fading out.
        if (!motion.matches && available() && current() && !holdingPreview()) paint(1);
      }, HERO_FADE_MS);
    }, HERO_ROTATE_MS);
  };
  const enter = () => { hovering = true; pause(); };
  const leave = () => { hovering = false; resume(); };
  const manual = (step: number, explicit = false) => {
    if (!available(explicit) || !current()) return false;
    paint(step);
    resume();
    return true;
  };
  const interactive = (e: Event) => (e.target as HTMLElement | null)?.closest?.("a, button, input, [role=button]");

  // A trackpad emits a burst, often with a long momentum tail. Let vertical scroll and zoom pass.
  const distance = 48;
  const sideways = (x: number, y: number) => Math.abs(x) > 1.5 * Math.abs(y);
  let lastWheel = -Infinity, pixels = 0;
  let burst: "start" | "scroll" | "tracking" | "moved" = "start";
  const wheel = (e: WheelEvent) => {
    if (e.timeStamp - lastWheel > 250) { pixels = 0; burst = "start"; }
    lastWheel = e.timeStamp;
    if (burst === "scroll") return;
    if (e.defaultPrevented || e.ctrlKey || e.altKey || e.metaKey || e.shiftKey || interactive(e) ||
        !available() || !sideways(e.deltaX, e.deltaY) || (burst === "start" && (!e.cancelable || !current()))) {
      burst = "scroll";
      return;
    }
    // Some browsers allow only the first event to cancel horizontal history navigation.
    if (e.cancelable) e.preventDefault();
    if (burst === "moved") return;
    burst = "tracking";
    pixels += e.deltaX * (e.deltaMode === 1 ? 16 : e.deltaMode === 2 ? distance : 1);
    if (Math.abs(pixels) < distance) return;
    burst = "moved";
    manual(Math.sign(pixels));
  };

  const cancel = () => {
    if (!finger) return;
    finger = undefined;
    resume();
  };
  const start = (e: TouchEvent) => {
    if (e.touches.length !== 1 || e.defaultPrevented || interactive(e) || !available()) return cancel();
    finger = e.touches[0];
    pause();
  };
  const move = (e: TouchEvent) => {
    const point = e.touches[0];
    if (!finger || e.touches.length !== 1 || point.identifier !== finger.identifier ||
        (Math.abs(point.clientY - finger.clientY) > 10 &&
         !sideways(point.clientX - finger.clientX, point.clientY - finger.clientY))) cancel();
  };
  const end = (e: TouchEvent) => {
    const to = e.changedTouches[0];
    if (!finger || e.defaultPrevented || e.touches.length || !to || to.identifier !== finger.identifier) return cancel();
    const x = finger.clientX - to.clientX;
    const sidewaysSwipe = Math.abs(x) >= distance && sideways(x, finger.clientY - to.clientY);
    finger = undefined;
    if (!sidewaysSwipe || !manual(Math.sign(x))) resume();
  };
  host.classList.add("featured-swipe");
  host.addEventListener("focusin", pause);
  host.addEventListener("focusout", resume);
  host.addEventListener("mouseenter", enter);
  host.addEventListener("mouseleave", leave);
  host.addEventListener("wheel", wheel, { passive: false });
  host.addEventListener("touchstart", start, { passive: true });
  host.addEventListener("touchmove", move, { passive: true });
  host.addEventListener("touchend", end, { passive: true });
  host.addEventListener("touchcancel", cancel);
  releaseFeatured = () => {
    retired = true;
    stopPreview();
    finger = undefined;
    pause();
    host.classList.remove("featured-swipe");
    host.removeEventListener?.("focusin", pause);
    host.removeEventListener?.("focusout", resume);
    host.removeEventListener?.("mouseenter", enter);
    host.removeEventListener?.("mouseleave", leave);
    host.removeEventListener?.("wheel", wheel);
    host.removeEventListener?.("touchstart", start);
    host.removeEventListener?.("touchmove", move);
    host.removeEventListener?.("touchend", end);
    host.removeEventListener?.("touchcancel", cancel);
  };
  resume();
}

/** Stop the rotation and drop references. The router calls this before leaving Home so the interval
 *  never fires against a detached DOM. */
export function disposeFeatured(): void {
  boardGeneration++;
  releaseBoard?.();
  releaseBoard = undefined;
  releaseFeatured?.();
  releaseFeatured = undefined;
}

// Detail can cover an intact Home, Library, Search or Discover screen. Withdraw
// the old posters even if the former route has already stopped handling events.
if (typeof window !== "undefined") window.addEventListener?.("storage", ({ key }) => {
  if (key !== LIVE_LOCKS_KEY) return;
  const host = globalThis.document?.getElementById?.("main");
  const panel = host?.querySelector?.<HTMLElement>(".board") ??
    (host?.querySelector?.("#discover-grid") ?? host?.querySelector?.("#search-grid"))?.closest(".discover");
  if (!panel) return;
  disposeFeatured();
  panel.innerHTML = '<p role="status">Channel locks changed. Reopen this page to refresh.</p><a class="chip" href="#/live">Go to Live</a>';
});

// A detail hash encodes type and id separately. Duplicate cards share a key, movie/series
// collisions do not. Read the current library once per change, never once per poster.
let savedHrefs = new Set<string>();

export function initSavedPosters(): void {
  let { revision } = sessionOwner();
  function refresh(): void {
    const owner = sessionOwner();
    if (revision !== owner.revision) {
      retireContinueEpisodes();
      retirePosterSaves();
      revision = owner.revision;
    }
    const items = canDisplaySavedPosters(revision) ? savedPosterItems(owner.session?.account.id) : [];
    savedHrefs = new Set(items.map(({ type, id }) =>
      hashFor({ name: "detail", type, id })));
    for (const card of document.body.querySelectorAll(".poster")) {
      const badge = card.querySelector(".poster-saved");
      if (!badge) continue;
      if (savedHrefs.has(card.getAttribute("href") ?? "")) badge.removeAttribute("hidden");
      else badge.setAttribute("hidden", "");
    }
  }
  onSessionAuthority(refresh);
  for (const event of ["vortx:library-changed", "vortx:profile-changed", "vortx:addons-changed"]) {
    if (event !== "vortx:library-changed") window.addEventListener(event, retireContinueEpisodes);
    window.addEventListener(event, refresh);
  }
  window.addEventListener("storage", ({ key }) => {
    if (affectsAddonOrder(key)) retireContinueEpisodes();
    if (!key || key.startsWith("vortx.web.library.v1") || key.startsWith("vortx.web.activeProfile.v1") ||
        key === "vortx.web.profiles.v1") refresh();
  });
  refresh();
}

/** A single poster card linking to the detail route (an anchor, so it is keyboard-focusable). When a
 *  `progress` fraction (0..1) is given, a thin watched-progress track is drawn under the art (used by
 *  the Continue Watching rail); omitted everywhere else, so other grids are unchanged. */
export function posterCard(item: MetaItem, progress?: number, current = false, watched = false, resume = false, deferArt = false, card?: ContinueCard): string {
  const { label, attributes, trailer } = posterTitle(item);
  const name = escapeHtml(label);
  const art = card?.art === false ? "" : browseArtwork(item.poster);
  // Keep sizing local to this render. The Library may next open on a much larger screen.
  const original = art && item.poster && art !== item.poster ? ` data-poster-original="${escapeHtml(item.poster)}"` : "";
  const movie = item.type === "movie" && !isSchedule(item) ? " data-focus-movie" : "";
  const href = hashFor({ name: "detail", type: item.type, id: item.id });
  const inner = art
    ? `<img class="poster-art" loading="lazy" decoding="async" referrerpolicy="no-referrer"${original} ${deferArt ? "data-poster-src" : "src"}="${escapeHtml(art)}" alt="${name}" />`
    : `<div class="poster-art poster-art-empty" aria-hidden="true">${escapeHtml(displayInitial(label))}</div>`;
  const caption = card?.labels === false ? "" :
    `<span class="poster-name">${watched ? '<span role="img" aria-label="Watched">✓</span> ' : ""}${name}</span>`;
  const bar =
    progress !== undefined && progress > 0
      ? `<span class="cw-progress" aria-hidden="true"><span style="width:${Math.min(100, Math.round(progress * 100))}%"></span></span>`
      : "";
  return `
    <a class="poster" ${card ? `aria-label="${card.spoken}"` : resume ? `aria-label="Resume ${name}"` : 'role="listitem"'}${movie}${trailer}${current ? ' aria-current="true"' : ""} href="${escapeHtml(href)}" ${attributes}>
      ${inner}${bar}
      <span class="poster-saved" role="img" aria-label="Saved in Library"${savedHrefs.has(href) ? "" : " hidden"}>${icon("bookmarkFill")}</span>
      ${caption}${card?.badge ?? ""}
    </a>`;
}

/** A poster card wrapped with a remove (×) control, for the Continue Watching + Library rails. The button
 *  is a SIBLING of the card anchor (not nested) so clicking it removes rather than navigating. */
export function removableCard(item: MetaItem, kind: "cw" | "lib" | "watchlist", label: string, progress?: number, card?: ContinueCard): string {
  const resume = kind === "cw" && (item.type === "movie" || item.type === "series");
  const details = resume && card?.action !== "details" ? `<a class="card-details" href="${escapeHtml(hashFor({ name: "detail", type: item.type, id: item.id }))}" aria-label="Details for ${escapeHtml(catalogueName(item))}">Details</a>` : "";
  return `<div class="card-wrap"${card ? ' data-cw-card' : ""}${resume || card ? ' role="listitem"' : ""}>${posterCard(item, progress, false, false, resume, false, card)}${details}<button class="card-remove" type="button" data-action="remove-saved" data-id="${escapeHtml(item.id)}" data-type="${escapeHtml(item.type ?? "")}" data-kind="${kind}" aria-label="${escapeHtml(displayText(label))}">×</button></div>`;
}

const RAIL_TYPE_LABEL: Record<string, string> = { movie: "Movies", series: "Series", channel: "Channels", tv: "TV" };

function railTitle(ref: CatalogRef): string {
  const base = ref.def.name ? catalogueLabel(ref.def.name, "Catalog") : ref.def.id?.trim() || "Catalog";
  // Qualify with the content type so Cinemeta's duplicate "Popular"/"Featured" movie + series catalogs
  // are distinguishable ("Popular Movies" vs "Popular Series") instead of two identical rail titles.
  const typeLabel = RAIL_TYPE_LABEL[ref.def.type] ?? "";
  if (!typeLabel) return base;
  const lc = base.toLowerCase();
  // Skip if the name already names the type (avoids "Top Movies Movies").
  if (lc.includes(ref.def.type.toLowerCase()) || lc.includes(typeLabel.toLowerCase())) return base;
  return `${base} ${typeLabel}`;
}

function railSkeleton(): string {
  return Array.from({ length: 8 })
    .map(() => `<div class="poster poster-skeleton" aria-hidden="true"><div class="poster-art"></div></div>`)
    .join("");
}

function emptyBoard(): string {
  return `
    <div class="empty-state">
      <h2>No Home catalogues yet</h2>
      <p>Enable a browseable catalogue in Add-ons to show rows here. Search-only catalogues stay in Search.</p>
      <a class="board-unhide" href="#/addons">Open Add-ons</a>
    </div>`;
}
