import type { CatalogRef } from "../lib/addon";
import { discoveryLists, discoverySource, drawCatalog, publicDiscoveryPage } from "../lib/discoverDraws";
import { compileFilters, discoverFacts, matchReason } from "../lib/discoverFilters";
import { escapeHtml } from "../lib/dom";
import { hiddenRecommendations } from "../lib/hiddenRecommendations";
import { pickKey, type openHomeChoices } from "../lib/homeChoices";
import { recommendationViewerAllowed } from "../lib/homeLayout";
import { bindPosterOwner } from "../lib/posterOwner";
import { activeProfile, canPreviewDiscover, onProfilesChange } from "../lib/profiles";
import type { MetaItem } from "../lib/types";

type Source = { i: number; row: HTMLElement };
type Card = { item: MetaItem; facts: ReturnType<typeof discoverFacts> };

/** A shelf borrows mounted cards from the board. Only a real catalogue may advance its cursor.
 * Observe raw repeats before deduplication, including pages with no new posters. */
export function bindDiscoverShelves(home: NonNullable<ReturnType<typeof openHomeChoices>>, refs: CatalogRef[],
  sources: () => Source[] | null, poster: (item: MetaItem) => string, watch: { decorate(card: HTMLElement): boolean }) {
  const host = document.getElementById("home-shelves")!;
  const editor = document.getElementById("home-shelf-options")!;
  const list = document.getElementById("shelf-list")!;
  const status = document.getElementById("shelf-status")!;
  const edit = document.getElementById("edit-catalogs")!;
  const owner = hiddenRecommendations();
  if (!owner || !host || !editor || !list || !status || !edit) return;
  let disposed = false;
  const current = () => !disposed && host.isConnected && owner.current() && home.ownsChoices() &&
    canPreviewDiscover(activeProfile()) && recommendationViewerAllowed();
  const sets = discoveryLists(owner, current);
  if (!sets.readable || !sets.shelves.length || !current()) return;
  const attached = new WeakMap<Element, Card>();
  const hidden = new Set<string>();
  const catalogs = new Map<number, ReturnType<typeof drawCatalog>>();
  const membership = new Map<string, Set<number>>();
  let projected = new Set<number>();
  const matches = new Map(sets.shelves.map(row => [row, compileFilters(row.filters, row.type).matches!]));
  const explaining = new Set<typeof sets.shelves[number]>();
  let until = Infinity, timer: ReturnType<typeof setTimeout> | undefined;
  let rawPicks: string | null = null;
  let rendered: Card[][] = [];
  const editing = () => edit.getAttribute("aria-expanded") === "true";
  function permitted() {
    if (!current() || !sets.unchanged()) return null;
    try {
      const legacy = JSON.parse(localStorage.getItem("vortx.web.hiddenRails.v1") ?? "[]");
      if (!Array.isArray(legacy) || !legacy.every(key => typeof key === "string")) return null;
      return sources()?.filter(({ i }) => catalogs.has(i) && discoverySource(refs[i])) ?? null;
    } catch { return null; }
  }
  function clear() {
    host.hidden = editor.hidden = true;
    host.textContent = list.textContent = status.textContent = "";
    rendered = [];
    clearTimeout(timer);
  }
  bindPosterOwner(host, () => {
    try {
      const live = permitted();
      if (live && live.length === projected.size && live.every(({ i }) => projected.has(i)) &&
          localStorage.getItem(owner.key) === rawPicks && Date.now() < until) return true;
    } catch { /* A stale selection cannot open another route. */ }
    refresh();
    return false;
  });
  function controls() {
    if (!editing() || !sets.shelves.length) {
      editor.hidden = true;
      list.textContent = "";
      return;
    }
    editor.hidden = false;
    list.innerHTML = sets.shelves.map(({ name, type }, i) => {
      const title = escapeHtml(name);
      const button = (action: string, label: string, disabled = false) =>
        `<button type="button" id="shelf-${action}-${i}" class="board-unhide" aria-label="${label} · ${title}"${disabled ? " disabled" : ""}>${label}</button>`;
      return `<div class="layout-line layout-entry">
        <div class="layout-caption"><strong>${title}</strong> · ${type === "movie" ? "Movies" : "Series"}</div>
        ${button("up", "Move up", !i)}${button("down", "Move down", i === sets.shelves.length - 1)}${button("remove", "Remove")}
      </div>`;
    }).join("");
  }

  function collect(rows: Source[], now: number) {
    const admitted: Card[] = [];
    const visited = new Set<string>();
    const source = new Map(rows.map(row => [row.row, row.i]));
    projected = new Set(source.values());
    // Check every public copy, even a raw veto with no mounted poster. An alias on a
    // different installation can bridge two groups. It cannot supply a missing fact.
    function accepts(item: MetaItem) {
      const prefix = item.type + "|";
      if (visited.has(prefix + item.id)) return false;
      const aliases = new Set([item.id]);
      let signature: string | undefined;
      for (const id of aliases) {
        const key = prefix + id;
        if (visited.has(key) || aliases.size > 64) return false;
        visited.add(key);
        if (hidden.size && hidden.has(pickKey({ ...item, id }))) return false;
        for (const i of membership.get(key) ?? []) {
          if (!projected.has(i)) continue;
          const catalog = catalogs.get(i)!;
          const group = catalog.group(id);
          if (!group) continue;
          if (group.blocked) return false;
          const other = catalog.signature(id);
          if (other && signature && other !== signature) return false;
          signature ??= other;
          for (const next of group.ids) aliases.add(next);
        }
      }
      return !!signature;
    }
    // Layout edits move the actual elements. Request completion order never changes the shelf.
    for (const section of document.querySelectorAll<HTMLElement>("#home-catalogs .rail-section")) {
      if (!source.has(section)) continue;
      for (const node of section.querySelectorAll("a.poster:not([hidden])")) {
        const card = attached.get(node);
        if (!card || !accepts(card.item)) continue;
        if (card.facts.next <= now) card.facts = discoverFacts(card.item, now);
        until = Math.min(until, card.facts.next);
        admitted.push(card);
      }
    }
    return admitted;
  }

  function paint(next: Card[][], force: boolean) {
    const changed = force || next.length !== rendered.length || next.some((row, i) =>
      row.length !== rendered[i].length || row.some((card, n) => card !== rendered[i][n]));
    if (changed) {
      const active = document.activeElement;
      const hadFocus = !!active && host.contains(active);
      const focus = hadFocus ? active.closest(".rail-section")?.id : "";
      const href = active?.getAttribute("href");
      host.innerHTML = next.map((row, i) => {
        if (!row.length) return "";
        const shelf = sets.shelves[i], title = escapeHtml(shelf.name);
        const why = explaining.has(shelf);
        return `<section class="rail-section" id="discover-shelf-${i}" aria-labelledby="shelf-title-${i}">
          <div class="rail-head pick-head"><h2 class="rail-title" id="shelf-title-${i}">${title}</h2>
            <button type="button" class="board-unhide" id="shelf-why-${i}" data-shelf-why="${i}" aria-pressed="${why}"
              aria-label="Why these titles? · ${title}">Why these titles?</button></div>
          <div class="rail" role="list">${row.map(({ item, facts }) =>
            `<div class="home-pick" role="listitem">${poster(item)}${why ?
              `<span class="pick-reason">${escapeHtml(matchReason(shelf.filters, facts))}</span>` : ""}</div>`).join("")}</div>
        </section>`;
      }).join("");
      host.hidden = !next.some(row => row.length);
      for (const link of host.querySelectorAll("a.poster")) {
        link.removeAttribute("role");
        link.removeAttribute("data-focus-movie");
      }
      if (hadFocus) {
        const row = focus && document.getElementById(focus);
        const same = row && [...row.querySelectorAll<HTMLElement>("a.poster, button")].find(node =>
          href ? node.getAttribute("href") === href : node.id === active.id);
        (same || row && row.querySelector<HTMLElement>("a.poster") || host.querySelector<HTMLElement>("a.poster") || edit).focus();
      }
      rendered = next;
    }
    for (const link of host.querySelectorAll<HTMLElement>("a.poster")) watch.decorate(link);
  }

  function refresh(force = false) {
    clearTimeout(timer);
    const rows = permitted();
    const picks = rows && owner!.read();
    if (!rows || !picks) { clear(); return; }
    try { rawPicks = localStorage.getItem(owner!.key); } catch { clear(); return; }
    hidden.clear();
    for (const key of home.choices.dismissed) hidden.add(key);
    for (const row of picks.entries) hidden.add(row.key);
    const now = Date.now();
    until = Infinity;
    const cards = collect(rows, now);
    paint(sets.shelves.map(shelf => cards.filter(card =>
      (card.facts.stage !== "Announced" || shelf.filters.stage === "Announced") && matches.get(shelf)!(card.facts)).slice(0, 24)), force);
    if (Number.isFinite(until)) timer = setTimeout(wake, Math.max(0, Math.min(until - now, 2147483647)));
  }
  function wake() { refresh(); }
  function openEditor() {
    if (!permitted()) { clear(); return; }
    status.textContent = "";
    controls();
  }
  list.addEventListener("click", event => {
    const button = (event.target as HTMLElement).closest("button");
    if (!button?.isConnected || button.disabled || !editing() || !permitted()) return;
    const [, action, suffix] = button.id.split("-");
    if (action !== "up" && action !== "down" && action !== "remove") return;
    const i = Number(suffix);
    if (!sets.editShelf(i, action)) { status.textContent = "Couldn’t update shelves. Reload Home to try again."; return; }
    const to = action === "remove" ? Math.min(i, sets.shelves.length - 1) : i + (action === "up" ? -1 : 1);
    controls();
    refresh(true);
    const target = document.getElementById("shelf-" + action + "-" + to) as HTMLButtonElement | null;
    (target?.disabled ? document.getElementById("shelf-" + (action === "up" ? "down" : "up") + "-" + to) :
      target ?? document.getElementById("catalog-done"))?.focus();
    status.textContent = action === "remove" ? "Shelf removed." : `Moved to ${to + 1} of ${sets.shelves.length}.`;
  });
  host.addEventListener("click", event => {
    const button = (event.target as HTMLElement).closest<HTMLButtonElement>("[data-shelf-why]");
    if (!button?.isConnected || !permitted()) return;
    const row = sets.shelves[Number(button.dataset.shelfWhy)];
    if (explaining.has(row)) explaining.delete(row); else explaining.add(row);
    refresh(true);
  });
  const stop = owner.observe(wake);
  const off = onProfilesChange(wake);
  edit.addEventListener("click", openEditor);
  window.addEventListener("storage", wake);
  window.addEventListener("pageshow", wake);
  document.addEventListener("visibilitychange", wake);
  return {
    refresh,
    observeSource(i: number, genre?: string) {
      const ref = refs[i];
      catalogs.delete(i);
      if (!sets.shelves.some(row => row.type === ref.def.type) || !discoverySource(ref, genre)) return;
      const catalog = drawCatalog(ref.def.type, hidden);
      catalogs.set(i, catalog);
      return (rows: readonly unknown[], envelope: unknown, headers: Headers, _strict: boolean, redirected: boolean) => {
        if (!current() || catalogs.get(i) !== catalog) return;
        if (!publicDiscoveryPage(envelope, headers, redirected)) {
          catalogs.delete(i);
          refresh();
          return;
        }
        for (const id of catalog.observe(rows)) {
          const key = ref.def.type + "|" + id;
          if (!membership.has(key)) membership.set(key, new Set());
          membership.get(key)!.add(i);
        }
      };
    },
    track(i: number, node: HTMLElement, item: MetaItem) {
      if (catalogs.has(i) && item.type === refs[i].def.type) attached.set(node, { item, facts: discoverFacts(item) });
    },
    rendered(i: number) { if (catalogs.has(i)) refresh(); },
    dispose() {
      disposed = true;
      clear();
      stop();
      off();
      edit.removeEventListener("click", openEditor);
      window.removeEventListener("storage", wake);
      window.removeEventListener("pageshow", wake);
      document.removeEventListener("visibilitychange", wake);
    },
  };
}
