import { displayText, displayInitial } from "../lib/displayText";
import { acceptsCatalog, type CatalogRef } from "../lib/addon";
import { addonOrder } from "../lib/addonOrder";
import { escapeHtml, httpUrl } from "../lib/dom";
import { displayEvent } from "../lib/liveAgenda";
import { channelsFrom, isLiveType, onLiveMemoryPurged } from "../lib/liveGuide";
import { LiveGroupChoices, LiveLineup } from "../lib/liveLineup";
import { isRailHidden, sourcePreferenceProfile } from "../lib/store";
import type { Addon, MetaItem } from "../lib/types";
import { sessionOwner } from "../lib/vault";

// A press transfers only opaque keys to the next Live page. The new listing must
// independently admit both the group and the exact station before opening Detail.
type Visit = { group: string; station?: string; current(): boolean };
let pending: Visit | undefined;
export function takeHomeGroup(): Visit | undefined {
  const request = pending;
  pending = undefined;
  return request?.current() ? request : undefined;
}

/** The Home projection can reuse mounted cards only. It has no catalogue reader. */
export function bindHomeStations(addons: Addon[], refs: CatalogRef[], readable: () => boolean) {
  const host = document.getElementById("home-stations");
  if (!host || !refs.some(ref => isLiveType(ref.def.type)) || !readable()) return;
  const order = addonOrder(addons, "catalog");
  const account = sessionOwner().session?.account.id;
  const profile = order.bound && sourcePreferenceProfile(account);
  if (!profile || !order.current()) return;
  const viewer = { ...profile, account };
  const choices = new LiveGroupChoices(localStorage, viewer, order.current);
  if (!choices.home || !choices.current()) return;
  const mounted = new WeakMap<Element, MetaItem>();
  const sources = new Map<Addon, LiveLineup>();
  const indexes = new Map<number, CatalogRef>();
  refs.forEach((ref, i) => {
    const { addon, def } = ref;
    const transport = addon.transportUrl, manifest = addon.manifest, id = manifest.id;
    if (!isLiveType(def.type) || !acceptsCatalog(def, "browse") || !order.addons.includes(addon) ||
        typeof id !== "string" || !id.trim() || /[\ud800-\udfff]/u.test(id + transport) || !manifest.catalogs?.includes(def)) return;
    if (!sources.has(addon)) sources.set(addon, new LiveLineup(localStorage, viewer, transport,
      () => order.current() && addon.transportUrl === transport && addon.manifest === manifest && manifest.id === id, id));
    indexes.set(i, ref);
  });
  let retired = false;
  const clear = () => { host.innerHTML = ""; host.hidden = true; };
  const retire = () => { retired = true; clear(); };
  const current = () => !retired && host.isConnected && readable() && choices.current() &&
    [...sources.values()].every(source => source.current());
  const available = (i: number, ref: CatalogRef) => {
    const body = document.getElementById("rail-body-" + i);
    if (!body || body.closest("[hidden]") || !ref.addon.manifest.catalogs?.includes(ref.def) ||
        isRailHidden([ref.def.type, ref.def.id, ref.addon.manifest.id].join(":"))) return;
    return body;
  };

  function refresh(): void {
    if (!host || !current()) return retire();
    const lists = new Map<Addon, Parameters<typeof channelsFrom>[0]>();
    for (const [i, ref] of indexes) {
      const body = available(i, ref);
      if (!body) continue;
      const items: MetaItem[] = [];
      for (const node of body.querySelectorAll("a.poster:not([hidden])")) {
        const item = mounted.get(node);
        if (item?.type === ref.def.type) items.push(item);
      }
      if (!items.length) continue;
      const groups = lists.get(ref.addon) ?? [];
      groups.push({ addonBase: ref.addon.transportUrl, groupName: ref.def.name, items });
      lists.set(ref.addon, groups);
    }
    for (const [addon, listsForSource] of lists) {
      const lineup = sources.get(addon)!;
      if (!lineup.editable) continue;
      const draft = lineup.draft(channelsFrom(listsForSource));
      draft.applyLabels();
      const group = draft.visibleGroups().find(group => group.key === choices.home);
      if (!group) continue;
      // Only Live sees the complete inventory needed to resolve keypad conflicts.
      const shown = group.channels.slice(0, 24);
      const focused = document.activeElement && host.contains(document.activeElement) ? document.activeElement.getAttribute("data-station") : undefined;
      const html = shown.map((row, i) => {
        const safe = displayEvent(row.name, "Live channel") || "Live channel";
        const name = escapeHtml(safe);
        const art = httpUrl(row.logo);
        return `<div class="card-wrap live-card" role="listitem"><button class="poster" type="button" data-station="${i}">
          ${art ? `<img class="poster-art live-art" loading="lazy" referrerpolicy="no-referrer" src="${escapeHtml(art)}" alt="">`
            : `<span class="poster-art live-art poster-art-empty" aria-hidden="true">${escapeHtml(displayInitial(safe))}</span>`}
          <span class="poster-name"><bdi>${name}</bdi></span></button></div>`;
      }).join("");
      host.innerHTML = `<div class="rail-head"><h2 id="rail-stations" class="rail-title"><bdi>${escapeHtml(displayText(group.name))}</bdi></h2>
        <button type="button" class="board-unhide" data-station="all">Open group in Live</button></div>
        <div class="rail" role="list">${html}</div>`;
      host.hidden = false;
      for (const button of host.querySelectorAll<HTMLElement>("[data-station]")) {
        const station = shown[Number(button.dataset.station)]?.stationKey;
        button.addEventListener("click", () => {
          if (!button.isConnected || !current() || !lineup.current()) return retire();
          const pressed = Date.now();
          pending = { group: group.key, station, current: () => choices.current() && lineup.current() &&
            Date.now() >= pressed && Date.now() - pressed < 30_000 };
          location.hash = "#/live";
        });
        if (focused === button.dataset.station) button.focus();
      }
      return;
    }
    clear();
  }

  const storage = ({ key }: StorageEvent) => {
    if (!key || key === choices.key || [...sources.values()].some(lineup => lineup.key === key) || !current()) retire();
  };
  const stop = onLiveMemoryPurged(retire);
  window.addEventListener("storage", storage);
  window.addEventListener("vortx:profile-changed", retire);
  window.addEventListener("vortx:addons-changed", retire);
  return {
    track(card: HTMLElement, item: MetaItem) { if (isLiveType(item.type)) mounted.set(card, item); },
    rendered(i: number) { if (indexes.has(i)) refresh(); },
    refresh,
    dispose() {
      stop();
      retire();
      window.removeEventListener("storage", storage);
      window.removeEventListener("vortx:profile-changed", retire);
      window.removeEventListener("vortx:addons-changed", retire);
    },
  };
}
