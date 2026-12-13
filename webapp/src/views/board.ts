import { addonOrder } from "../lib/addonOrder";
import type { Addon, MetaItem } from "../lib/types";
import { catalogRefs, fetchCatalog, fetchTopPicks, type CatalogRef } from "../lib/addon";
import { escapeHtml, httpUrl, cssImageURL } from "../lib/dom";
import { hashFor } from "../lib/router";
import { icon } from "../lib/icons";
import { continueWatching, hiddenRailCount, isRailHidden, libraryItems, retirePosterSaves, savedPosterItems } from "../lib/store";
import { canDisplaySavedPosters, onSessionAuthority, sessionOwner } from "../lib/vault";

// The Home board: one poster rail per loadable catalog across the installed add-ons (the same shape as
// desktop/src/main.ts renderBoard, but fetched directly from the add-on protocol instead of read from
// the engine's `board` model). Rails stream in as their fetches resolve so the page fills progressively.
// A route disposal or newer board load invalidates all callbacks owned by the previous surface.
let boardGeneration = 0;

/** Stable identity for a catalog rail (type:id:addon), used to remember which rails the user hid. */
function railKey(ref: CatalogRef): string {
  return `${ref.def.type}:${ref.def.id}:${ref.addon.manifest.id ?? ""}`;
}

/** Render the static Home shell; rails are filled in by loadBoard as catalogs resolve. */
export function renderBoardShell(host: HTMLElement, addons: Addon[]): void {
  const refs = catalogRefs(addonOrder(addons, "catalog").addons);
  if (!refs.length) {
    host.innerHTML = emptyBoard();
    return;
  }
  // Skip hidden rails, but keep the ORIGINAL index so loadBoard's rail-body-${i} lookups stay aligned
  // (a hidden rail simply has no body element, so loadBoard skips it).
  const rails = refs
    .map((ref, i) => {
      if (isRailHidden(railKey(ref))) return "";
      const title = escapeHtml(railTitle(ref));
      return `
      <section class="rail-section" aria-labelledby="rail-${i}">
        <div class="rail-head">
          <h2 class="rail-title" id="rail-${i}">${title}</h2>
          <button class="rail-hide" data-action="hide-rail" data-rail-key="${escapeHtml(railKey(ref))}" title="Hide this row" aria-label="Hide ${title}">×</button>
        </div>
        <div class="rail" id="rail-body-${i}" role="list">${railSkeleton()}</div>
      </section>`;
    })
    .join("");
  const hidden = hiddenRailCount();
  const tools = `<div class="board-tools"><button id="rail-unhide" class="board-unhide" data-action="show-hidden"${hidden ? "" : " hidden"}>Show ${hidden} hidden row${hidden === 1 ? "" : "s"}</button></div>`;
  host.innerHTML = `<div class="board">${tools}<section class="featured" id="featured" aria-label="Featured" hidden></section>${continueWatchingRail()}${topPicksPlaceholder()}${rails}</div>`;
}

/** The seed titles for Top Picks: recent watch history then library, de-duped by id (recency-first). */
function topPicksSeeds(): MetaItem[] {
  const seen = new Set<string>();
  const seeds: MetaItem[] = [];
  for (const e of [...continueWatching(), ...libraryItems()]) {
    if (seen.has(e.id)) continue;
    seen.add(e.id);
    seeds.push(e);
  }
  return seeds;
}

/** A hidden "Top Picks for You" placeholder, rendered only when the user has seeds (watch history /
 *  library). loadTopPicks fills + reveals it, or removes it if there are no recommendations. */
function topPicksPlaceholder(): string {
  if (!topPicksSeeds().length) return "";
  return `
    <section class="rail-section" id="top-picks" aria-labelledby="rail-top-picks" hidden>
      <h2 class="rail-title" id="rail-top-picks">Top Picks for You</h2>
      <div class="rail" id="top-picks-body" role="list">${railSkeleton()}</div>
    </section>`;
}

/** Fill the Top Picks rail from genre-similar recommendations off the user's seeds; removes the section
 *  on cold start / no results. Fail-soft, async (does not block the catalog rails). */
async function loadTopPicks(addons: Addon[], generation: number, permitted: () => boolean): Promise<void> {
  const section = document.getElementById("top-picks");
  const body = document.getElementById("top-picks-body");
  if (!section || !body) return;
  const seeds = topPicksSeeds();
  const exclude = new Set(seeds.map((s) => s.id));
  const current = () => generation === boardGeneration && document.getElementById("top-picks") === section &&
    document.getElementById("top-picks-body") === body && permitted();
  const picks = await fetchTopPicks(addons, seeds, exclude, current);
  if (!current()) return;
  if (!picks.length) {
    section.remove();
    return;
  }
  body.innerHTML = picks.map((m) => posterCard(m)).join("");
  section.hidden = false;
}

/** A "Continue Watching" rail of in-progress titles, shown at the top of Home. Empty when nothing is
 *  in progress. Cards reuse posterCard and link to Detail (where re-playing resumes from the saved spot). */
function continueWatchingRail(): string {
  const cw = continueWatching();
  if (!cw.length) return "";
  return `
    <section class="rail-section" aria-labelledby="rail-cw">
      <h2 class="rail-title" id="rail-cw">Continue Watching</h2>
      <div class="rail" role="list">${cw
        .map((item) =>
          removableCard(
            item,
            "cw",
            "Remove from Continue Watching",
            item.duration > 0 ? item.position / item.duration : undefined,
          ),
        )
        .join("")}</div>
    </section>`;
}

/** Fetch each catalog and paint its rail; bad add-ons leave an empty rail rather than failing Home. */
export async function loadBoard(addons: Addon[]): Promise<void> {
  const generation = ++boardGeneration;
  const order = addonOrder(addons, "catalog");
  // Keep metadata in installation order. Only the eligible catalogue rails are rearranged.
  const enabled = new Set(order.addons);
  if (order.bound) void loadTopPicks(addons.filter(addon => enabled.has(addon)), generation, order.current);
  const refs = catalogRefs(order.addons);
  let heroSeeded = false;
  await Promise.all(
    refs.map(async (ref, i) => {
      const body = document.getElementById(`rail-body-${i}`);
      const metas = await fetchCatalog(ref);
      if (generation !== boardGeneration || !body || document.getElementById(`rail-body-${i}`) !== body || !order.current()) return;
      const section = body.closest(".rail-section");
      if (!metas.length) {
        section?.classList.add("rail-empty");
        body.innerHTML = "";
        return;
      }
      // Wrap posterCard so map's index isn't passed as the `progress` arg (which would draw a full
      // progress track under every poster but the first).
      body.innerHTML = metas.slice(0, 30).map((m) => posterCard(m)).join("");
      // Seed the featured hero from the first catalog that returns art-bearing items (usually the first
      // rail, Cinemeta's popular). Top items become the rotation pool, mirroring the Apple home hero.
      if (!heroSeeded) {
        const pool = metas.filter((m) => Boolean(httpUrl(m.background) || httpUrl(m.poster))).slice(0, 5);
        if (pool.length) {
          heroSeeded = true;
          mountFeatured(pool);
        }
      }
    }),
  );
}

// ---- Featured hero (the Home billboard) ----
// A faithful port of the Apple `FeaturedHeroView`: a full-bleed `background` still with the dual scrim,
// a logo-or-serif-title, the ★rating · year · runtime · genres meta row, a Play action, and a 3-line
// synopsis (max-width 760, like the app). It rotates through a small pool of top items with an ambient
// cross-fade, pausing on hover and when the tab is hidden; reduced-motion shows a single static item.

const HERO_ROTATE_MS = 6000; // matches FeaturedHeroModel's ~6s ambient rotation
const HERO_FADE_MS = 280; // cross-fade out before swapping art + overlay, then fade back in

let heroPool: MetaItem[] = [];
let heroIndex = 0;
let heroTimer: number | undefined;
let heroFadeTimer: number | undefined;
let heroGeneration = 0;

/** One featured item's billboard markup (art layer + scrim + bottom-left content block). */
function featuredHero(item: MetaItem): string {
  const name = escapeHtml(item.name ?? "");
  const bg = httpUrl(item.background) || httpUrl(item.poster);
  const logo = httpUrl(item.logo);
  const href = hashFor({ name: "detail", type: item.type, id: item.id });
  const title = logo
    ? `<img class="featured-logo" src="${escapeHtml(logo)}" alt="${name}" />`
    : `<h2 class="featured-title t-hero">${name}</h2>`;
  const synopsis = item.description
    ? `<p class="featured-synopsis">${escapeHtml(item.description)}</p>`
    : "";
  return `
    <div class="featured-bg" style="background-image:${escapeHtml(cssImageURL(bg))}"></div>
    <div class="featured-scrim" aria-hidden="true"></div>
    <div class="featured-content">
      ${title}
      ${featuredMeta(item)}
      <div class="featured-actions">
        <a class="btn-primary" href="${escapeHtml(href)}">${icon("play")}<span>Play</span></a>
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
  if (item.releaseInfo) facts.push(escapeHtml(item.releaseInfo));
  if (item.runtime) facts.push(escapeHtml(item.runtime));
  const genres = (item.genres ?? []).slice(0, 3).join(" · ");
  if (genres) facts.push(escapeHtml(genres));
  if (!star && !facts.length) return "";
  const factSpan = facts.length ? `<span>${facts.join("  ·  ")}</span>` : "";
  return `<div class="featured-meta">${star}${factSpan}</div>`;
}

/** Paint the featured hero from a pool of top items and start the ambient rotation. Shared by Home +
 *  Discover (both render a `#featured` slot; only one is in the DOM at a time). */
export function mountFeatured(pool: MetaItem[]): void {
  stopHeroTimer();
  heroGeneration++;
  const host = document.getElementById("featured");
  if (!host || !pool.length) return;
  heroPool = pool;
  heroIndex = 0;
  host.hidden = false;
  host.innerHTML = featuredHero(pool[0]);
  const reduced = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
  if (reduced || pool.length < 2) return;
  host.addEventListener("mouseenter", stopHeroTimer);
  host.addEventListener("mouseleave", startHeroTimer);
  startHeroTimer();
}

function startHeroTimer(): void {
  stopHeroTimer();
  const generation = heroGeneration;
  const host = document.getElementById("featured");
  heroTimer = window.setInterval(() => {
    if (generation !== heroGeneration) return;
    if (document.hidden) return; // pause while the tab is backgrounded
    if (!host || document.getElementById("featured") !== host || heroPool.length < 2) {
      disposeFeatured();
      return;
    }
    heroIndex = (heroIndex + 1) % heroPool.length;
    const item = heroPool[heroIndex];
    host.classList.add("is-swapping");
    heroFadeTimer = window.setTimeout(() => {
      if (generation !== heroGeneration || document.getElementById("featured") !== host) return;
      heroFadeTimer = undefined;
      host.innerHTML = featuredHero(item);
      host.classList.remove("is-swapping");
    }, HERO_FADE_MS);
  }, HERO_ROTATE_MS);
}

function stopHeroTimer(): void {
  if (heroTimer !== undefined) {
    window.clearInterval(heroTimer);
    heroTimer = undefined;
  }
  if (heroFadeTimer !== undefined) {
    window.clearTimeout(heroFadeTimer);
    heroFadeTimer = undefined;
  }
  document.getElementById("featured")?.classList.remove("is-swapping");
}

/** Stop the rotation and drop references. The router calls this before leaving Home so the interval
 *  never fires against a detached DOM. */
export function disposeFeatured(): void {
  boardGeneration++;
  heroGeneration++;
  stopHeroTimer();
  heroPool = [];
  heroIndex = 0;
}

// A detail hash encodes type and id separately. Duplicate cards share a key, movie/series
// collisions do not. Read the current library once per change, never once per poster.
let savedHrefs = new Set<string>();

export function initSavedPosters(): void {
  let { revision } = sessionOwner();
  function refresh(): void {
    const owner = sessionOwner();
    if (revision !== owner.revision) {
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
    window.addEventListener(event, refresh);
  }
  window.addEventListener("storage", ({ key }) => {
    if (!key || key.startsWith("vortx.web.library.v1") || key.startsWith("vortx.web.activeProfile.v1") ||
        key === "vortx.web.profiles.v1") refresh();
  });
  refresh();
}

/** A single poster card linking to the detail route (an anchor, so it is keyboard-focusable). When a
 *  `progress` fraction (0..1) is given, a thin watched-progress track is drawn under the art (used by
 *  the Continue Watching rail); omitted everywhere else, so other grids are unchanged. */
export function posterCard(item: MetaItem, progress?: number): string {
  const name = escapeHtml(item.name ?? "");
  const art = httpUrl(item.poster);
  const href = hashFor({ name: "detail", type: item.type, id: item.id });
  const inner = art
    ? `<img class="poster-art" loading="lazy" referrerpolicy="no-referrer" src="${escapeHtml(art)}" alt="${name}" />`
    : `<div class="poster-art poster-art-empty" aria-hidden="true">${name.slice(0, 1)}</div>`;
  const bar =
    progress !== undefined && progress > 0
      ? `<span class="cw-progress" aria-hidden="true"><span style="width:${Math.min(100, Math.round(progress * 100))}%"></span></span>`
      : "";
  return `
    <a class="poster" role="listitem" href="${escapeHtml(href)}" title="${name}">
      ${inner}${bar}
      <span class="poster-saved" role="img" aria-label="Saved in Library"${savedHrefs.has(href) ? "" : " hidden"}>${icon("bookmarkFill")}</span>
      <span class="poster-name">${name}</span>
    </a>`;
}

/** A poster card wrapped with a remove (×) control, for the Continue Watching + Library rails. The button
 *  is a SIBLING of the card anchor (not nested) so clicking it removes rather than navigating. */
export function removableCard(item: MetaItem, kind: "cw" | "lib" | "watchlist", label: string, progress?: number): string {
  return `<div class="card-wrap">${posterCard(item, progress)}<button class="card-remove" type="button" data-action="remove-saved" data-id="${escapeHtml(item.id)}" data-type="${escapeHtml(item.type ?? "")}" data-kind="${kind}" aria-label="${escapeHtml(label)}">×</button></div>`;
}

const RAIL_TYPE_LABEL: Record<string, string> = { movie: "Movies", series: "Series", channel: "Channels", tv: "TV" };

function railTitle(ref: CatalogRef): string {
  const base = ref.def.name?.trim() || ref.def.id?.trim() || "Catalog";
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
      <h2>No catalogs yet</h2>
      <p>Add a catalog or stream add-on to start browsing. Cinemeta should load by default - if you see
        this, the network blocked it. Check your connection and reload.</p>
    </div>`;
}
