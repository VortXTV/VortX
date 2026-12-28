import { displayText } from "../lib/displayText";
import type { Addon, MetaItem } from "../lib/types";
import { fetchTopPicks, recommendationKey, type CatalogRef, type TopPick } from "../lib/addon";
import { captureMetadataScope } from "../lib/addonOrder";
import { escapeHtml, httpUrl } from "../lib/dom";
import { catalogKey, featuredPool, type openHomeChoices, pickKey, type HomeChoices } from "../lib/homeChoices";
import { hiddenRecommendations, displayPick, pickFailure, pickLabel, type PickList } from "../lib/hiddenRecommendations";
import { hashFor } from "../lib/router";
import { libraryText } from "../lib/store";
import { onSessionAuthority } from "../lib/vault";
import { blockHeldActivation } from "./sourceBadgeControls";

type Viewer = NonNullable<ReturnType<typeof openHomeChoices>>;
type Profile = NonNullable<ReturnType<Viewer["current"]>>;

function sources(profile: Profile): Map<string, { item: MetaItem; origin: string }> {
  const result = new Map<string, { item: MetaItem; origin: string }>();
  for (const [origin, rows] of [["Continue Watching", profile.history()], ["Library", profile.saves()]] as const) {
    for (const item of rows) {
      if ((item.type === "movie" || item.type === "series") && libraryText(item.id) && libraryText(item.name)
          && !result.has(recommendationKey(item))) result.set(recommendationKey(item), { item, origin });
    }
  }
  return result;
}

/** All handlers and pending responses belong to this board and its original viewer. */
export function personaliseBoard(
  addons: Addon[], refs: CatalogRef[], currentBoard: () => boolean,
  poster: (item: MetaItem) => string, feature: (pool: MetaItem[]) => void, retire: () => void,
  viewer: Viewer | null, watch: { hidden(item: MetaItem): boolean; decorate(card: HTMLElement): boolean },
) {
  let metadata = new AbortController();
  const taste = document.getElementById("home-taste");
  const current = () => currentBoard() && viewer?.current();
  const section = document.getElementById("top-picks");
  const picks = document.getElementById("top-picks-body");
  const restore = document.getElementById("home-restore-picks");
  const feedback = document.getElementById("pick-status");
  const recommendations = viewer && hiddenRecommendations();
  let painted: PickList | null = null;
  let undo: string | undefined;
  const auto = document.getElementById("featured-auto");
  const status = document.getElementById("home-status");
  const catalogs = refs.map(catalogKey);
  const pins = refs.map((_, i) => document.getElementById(`feature-${i}`) as HTMLButtonElement | null);
  const listed = new Set(catalogs.filter((_, i) => pins[i] && !pins[i]?.closest<HTMLElement>(".rail-section")?.hidden));
  const selection = () => viewer?.choices.featured.filter(key => listed.has(key)) ?? [];
  const available = new Map<string, MetaItem[]>();
  const hero = document.getElementById("featured");
  let shown: MetaItem[] = [];
  let results: TopPick[] = [];

  function paintFeatured(): void {
    if (!currentBoard() || hero?.contains?.(document.activeElement)) return;
    const selected = selection();
    const visible = (items: MetaItem[]) => items.filter(item => !watch.hidden(item));
    const ordered = selected.map(key => visible(available.get(key) ?? [])).filter(items => items.length);
    let pool = featuredPool(ordered);
    if (!pool.length) {
      for (const items of available.values()) {
        pool = visible(items);
        if (pool.length) break;
      }
    }
    if (pool.length === shown.length && pool.every((item, i) => item === shown[i])) return;
    shown = pool;
    feature(pool);
  }

  function controls(): void {
    if (!viewer || !auto || !restore || !status) return;
    const featured = selection();
    status.textContent = featured.length ? `${featured.length} of 3 selected` : "Choose up to 3 rows for this profile on this device";
    auto.hidden = false;
    auto.setAttribute("aria-pressed", String(!featured.length));
    if (taste) {
      taste.hidden = !addons.length;
      taste.setAttribute("aria-pressed", String(viewer.choices.tasteEnabled === true));
    }
    pins.forEach((pin, i) => {
      if (!pin) return;
      const index = featured.indexOf(catalogs[i]);
      pin.hidden = !listed.has(catalogs[i]);
      pin.disabled = index < 0 && featured.length >= 3;
      pin.setAttribute("aria-pressed", String(index >= 0));
      pin.textContent = index < 0 ? "Feature" : `Featured ${index + 1}`;
    });
  }

  function save(next: HomeChoices): boolean {
    if (!current()) return false;
    if (!viewer?.save(next)) {
      controls();
      if (status) status.textContent = "Could not save these choices. Reload Home to try again.";
      return false;
    }
    controls();
    return true;
  }

  // Index only selected, mounted rows. Later pages append to that row without walking earlier pages.
  const mountedPins = new Map<string, Set<string>>();
  function pinnedLinks(): Set<string>[] {
    const keys = selection();
    for (const key of mountedPins.keys()) if (!keys.includes(key)) mountedPins.delete(key);
    for (const key of keys) {
      if (mountedPins.has(key)) continue;
      const index = catalogs.indexOf(key);
      // A repeated definition in one installation shares a stored choice, with no unique mounted row.
      if (index < 0 || index !== catalogs.lastIndexOf(key)) continue;
      const body = document.getElementById("rail-body-" + index);
      const links = new Set<string>();
      for (const card of body?.querySelectorAll("a.poster:not([hidden])") ?? []) links.add(card.getAttribute("href") ?? "");
      mountedPins.set(key, links);
    }
    return [...mountedPins.values()];
  }

  function paintPicks(clicked?: HTMLButtonElement): void {
    const profile = current();
    if (!profile || !section || !picks || !viewer) return;
    painted = recommendations?.read() ?? null;
    if (!viewer.allowsTaste() || !painted) {
      if (restore) restore.hidden = true;
      if (feedback) feedback.textContent = "";
      undo = undefined;
      mountedPins.clear();
      picks.innerHTML = "";
      section.hidden = true;
      return;
    }
    const live = sources(profile);
    const focused = clicked ?? document.activeElement;
    const links = Array.from(picks.querySelectorAll<HTMLElement>("a, button"));
    const index = focused ? links.findIndex(link => link === focused) : -1;
    const same = index >= 0 && !clicked ? focused?.getAttribute("href") ?? focused?.getAttribute("data-dismiss-pick") : null;
    const pins = results.length ? pinnedLinks() : [];
    const cards: string[] = [];
    const latest = painted.entries[0];
    undo = latest && results.some(({ item }) => pickKey(item) === latest.key) ? latest.key : undefined;
    if (restore) {
      restore.hidden = !undo && !viewer.choices.dismissed.length;
      restore.textContent = undo ? "Undo" : "Restore dismissed picks";
      if (undo) restore.setAttribute("aria-label", "Undo hiding " + displayPick(latest.label));
      else restore.removeAttribute("aria-label");
    }
    if (feedback) feedback.textContent = undo ? "Hidden from recommendations." : "";
    for (const { item, seed } of results) {
      const source = live.get(recommendationKey(seed));
      if (!source || source.item.type !== seed.type || !libraryText(item.id)) continue;
      if (live.has(recommendationKey(item)) || watch.hidden(item)) continue;
      if (pins.length && (item.type === "movie" || item.type === "series") &&
          /^tt[0-9]{7,10}$/.test(item.id) && /[1-9]/.test(item.id)) {
        const href = hashFor({ name: "detail", type: item.type, id: item.id });
        if (pins.some(links => links.has(href))) continue;
      }
      const key = pickKey(item);
      if (viewer.choices.dismissed.includes(key) || painted.has(item)) continue;
      cards.push(`<div class="card-wrap home-pick">${poster(item)}
        <span class="pick-reason">Similar to ${escapeHtml(displayText(source.item.name))} in ${source.origin}</span>
        <button type="button" class="board-unhide" data-dismiss-pick="${key}" aria-label="Not interested in ${escapeHtml(displayPick(pickLabel(item)))}">Not interested</button></div>`);
      if (cards.length === 18) break;
    }
    picks.innerHTML = cards.join("");
    for (const card of picks.querySelectorAll<HTMLElement>("a.poster")) watch.decorate(card);
    section.hidden = !cards.length && !!restore?.hidden;
    if (index >= 0) {
      const next = Array.from(picks.querySelectorAll<HTMLElement>("a, button"));
      const exact = same && next.find(link => (link.getAttribute("href") ?? link.getAttribute("data-dismiss-pick")) === same);
      const fallback = [restore, taste, auto].find(button => button && !button.hidden);
      (exact || next[Math.min(index, next.length - 1)] || fallback)?.focus();
    }
  }

  function refreshPicks(): void {
    metadata.abort();
    metadata = new AbortController();
    results = [];
    mountedPins.clear();
    paintPicks();
    const profile = current();
    if (!profile || !picks || !viewer?.allowsTaste()) return;
    const owner = captureMetadataScope();
    if (!owner || !owner()) return;
    const { signal } = metadata;
    const seeds = sources(profile);
    void fetchTopPicks(addons, [...seeds.values()].map(row => row.item), new Set(seeds.keys()),
      seed => {
        const active = current();
        return !!active && !signal.aborted && owner() && viewer.allowsTaste() &&
          sources(active).has(recommendationKey(seed));
      }, batch => { results = batch; paintPicks(); }, { owner, signal, visible: ref => listed.has(catalogKey(ref)) });
  }

  if (viewer) {
    taste?.addEventListener("click", () => {
      const disabling = viewer.choices.tasteEnabled === true;
      if (disabling) metadata.abort();
      if (save({ ...viewer.choices, tasteEnabled: !disabling }) || disabling) refreshPicks();
    });
    auto?.addEventListener("click", () => {
      if (save({ ...viewer.choices, featured: [] })) {
        paintFeatured();
        if (results.length) paintPicks();
      }
    });
    section?.addEventListener("keydown", blockHeldActivation);
    restore?.addEventListener("click", () => {
      if (!current() || !viewer.allowsTaste()) return;
      if (undo) {
        const key = undo;
        if (!painted?.undo(key)) {
          paintPicks();
          if (feedback) feedback.textContent = pickFailure;
          return;
        }
        paintPicks();
        (picks?.querySelector<HTMLElement>(`[data-dismiss-pick="${key}"]`) ?? taste)?.focus();
      } else if (save({ ...viewer.choices, dismissed: [] })) { paintPicks(); auto?.focus(); }
    });
    picks?.addEventListener("click", event => {
      const button = (event.target as HTMLElement).closest<HTMLButtonElement>("[data-dismiss-pick]");
      const key = button?.dataset.dismissPick;
      if (!button || !key || !picks.contains(button) || !current() || !viewer.allowsTaste()) return;
      const pick = results.find(({ item }) => pickKey(item) === key);
      if (!pick) return;
      const saved = painted?.hide(pick.item);
      paintPicks(button);
      if (!saved && feedback) feedback.textContent = pickFailure;
    });
    pins.forEach((pin, i) => pin?.addEventListener("click", () => {
      const key = catalogs[i];
      const selected = selection();
      const featured = selected.includes(key) ? selected.filter(k => k !== key) : [...selected, key];
      if (featured.length <= 3 && save({ ...viewer.choices, featured })) {
        paintFeatured();
        if (results.length) paintPicks();
      }
    }));
    controls();
    refreshPicks();
  }

  function omit(i: number, sourceChanged = false): void {
    if (!currentBoard()) return;
    const featured = selection().includes(catalogs[i]);
    // A quick hide/show or genre change must not revive a response from the old selection.
    if (listed.delete(catalogs[i]) && sourceChanged) metadata.abort();
    available.delete(catalogs[i]);
    mountedPins.delete(catalogs[i]);
    controls();
    paintFeatured();
    if (featured && results.length) paintPicks();
  }
  pins.forEach((pin, i) => pin?.closest(".rail-section")?.querySelector(".rail-hide[data-action]")?.addEventListener("click", () => omit(i)));
  const resume = () => queueMicrotask(paintFeatured);
  hero?.addEventListener("focusout", resume);
  const check = () => { if (!currentBoard() || (viewer && !viewer.current())) retire(); else if (results.length) paintPicks(); };
  const storage = ({ key }: StorageEvent) => {
    if (!key || (!viewer && (key.startsWith("vortx.web.activeProfile.v1") || key === "vortx.web.profiles.v1"))) {
      retire();
    } else if (viewer && key === viewer.key) {
      const grant = viewer.choices.tasteGrant;
      const watch = JSON.stringify(viewer.choices.watch);
      if (!current() || !viewer.reload() || JSON.stringify(viewer.choices.watch) !== watch) { retire(); return; }
      controls();
      paintFeatured();
      if (grant !== viewer.choices.tasteGrant) refreshPicks();
      else paintPicks();
    } else if (key.startsWith("vortx.web.")) check();
  };
  const off = onSessionAuthority(retire);
  window.addEventListener("storage", storage);
  window.addEventListener("vortx:profile-changed", retire);
  window.addEventListener("vortx:addons-changed", retire);
  window.addEventListener("vortx:library-changed", check);
  window.addEventListener("vortx:progress-removed", check);
  return {
    omit,
    refreshWatch() {
      paintFeatured();
      mountedPins.clear();
      if (results.length) paintPicks();
    },
    rendered(i: number, batch: MetaItem[]) {
      const key = catalogs[i];
      if (!results.length || !selection().includes(key) || !current()) return;
      const links = mountedPins.get(key);
      if (links) for (const { type, id } of batch) links.add(hashFor({ name: "detail", type, id }));
      paintPicks();
    },
    offer(i: number, rows: MetaItem[]) {
      if (viewer && !current()) return;
      if (pins[i] && !listed.has(catalogs[i])) {
        listed.add(catalogs[i]);
        controls();
      }
      const art = rows.filter(m => httpUrl(m.background) || httpUrl(m.poster)).slice(0, 5);
      if (!art.length) return;
      available.set(catalogs[i], art);
      paintFeatured();
    },
    dispose() {
      // The router opens Detail in this same turn. Let it subscribe before detaching Home.
      queueMicrotask(() => metadata.abort());
      off();
      window.removeEventListener("storage", storage);
      window.removeEventListener("vortx:profile-changed", retire);
      window.removeEventListener("vortx:addons-changed", retire);
      window.removeEventListener("vortx:library-changed", check);
      window.removeEventListener("vortx:progress-removed", check);
      hero?.removeEventListener?.("focusout", resume);
    },
  };
}
