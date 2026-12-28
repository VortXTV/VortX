import { calendarMount, mountLibraryCalendar } from "./releaseCalendar";
import { mountVideoShelf, videoShelfMount } from "./videoShelf";
import { mountHistoryStats, statsMount } from "./historyStats";
import { mountLocalMusic } from "./localMusic";
import { offlineSupported } from "../lib/offlineStorage";
import { mountWatchTrip } from "./tripReview";
import { bindMovieWatchBadges } from "./movieWatchBadges";
import { bindPosterOwner, capturePosterViewer } from "../lib/posterOwner";
import {
  browserLibraryItems, continueWatching, hasNativeAccountProjection, nativeLibraryItems,
  nativeWatchlistItems, openWatchHistory, profileLocalKey, type CWEntry,
} from "../lib/store";
import { continueWatchingIdentityKeys } from "../lib/continue-watching-dedupe";
import type { LibraryTiming } from "../lib/libraryTime";
import { openHomeViewer } from "../lib/homeChoices";
import { onSessionAuthority } from "../lib/vault";
import type { Addon, MetaItem } from "../lib/types";
import { mountPlaybackQueue, type QueueControls } from "./playbackQueue";
import { mountSeriesMixes, type MixControls } from "./seriesMixes";
import { removableCard, posterCard } from "./board";
import { mdblistSectionHtml, mountMdblistLists } from "./mdblistLists";

const byName = new Intl.Collator(undefined, { sensitivity: "base", numeric: true });

function sortedTitles(items: MetaItem[], order: string, progress?: CWEntry[]): MetaItem[] {
  if (order === "az" || order === "za") {
    const direction = order === "az" ? 1 : -1;
    return items.slice().sort((a, b) => direction * byName.compare(a.name, b.name));
  }
  if (order !== "progress") return items;

  // Missing history doesn't imply completion. Keep undated progress ahead of unknown titles,
  // and retain the source order for ties, including different editions with the same title.
  const times = new Map<string, number>();
  for (const row of progress ?? continueWatching()) {
    if (!Number.isFinite(row.position) || !Number.isFinite(row.duration) || row.position <= 0 || row.position >= row.duration) continue;
    const time = Number.isFinite(row.updatedAt) && row.updatedAt > 0 ? row.updatedAt : 0;
    for (const key of continueWatchingIdentityKeys({ id: row.id, type: row.type, aliases: [row.resumeId] })) {
      times.set(key, time);
    }
  }
  return items.map(item => {
    const [key] = continueWatchingIdentityKeys(item);
    return { item, time: times.get(key) ?? -1 };
  }).sort((a, b) => b.time - a.time).map(row => row.item);
}

interface LibraryList {
  id: string;
  label: string;
  defaultLabel: string;
  read: () => MetaItem[];
  card: (item: MetaItem) => string;
}

type Timing = { time: LibraryTiming; progress: CWEntry[] };
const limits = [0, 30, 60, 120];
let visit: { resume: (host: HTMLElement) => number; dispose: () => void } | undefined;

export function disposeLibrary(): void {
  visit?.dispose();
  visit = undefined;
}

// Live edits can move a surviving title. If it vanished, focus a nearby poster
// instead of handing a held remote OK to the next Remove button.
function preserveFocus(host: HTMLElement) {
  const active = document.activeElement;
  if (!active || !host.contains(active)) return;
  const choice = active.getAttribute("data-finish");
  if (choice) return () => host.querySelector<HTMLElement>(`[data-finish="${choice}"]`)?.focus();
  const section = active.closest(".rail-section");
  if (!section?.querySelector(".library-count")) return;
  const id = section.getAttribute("aria-labelledby");
  const remove = active.matches(".card-remove");
  const poster = remove ? active.closest(".card-wrap")?.querySelector(".poster") : active;
  const index = poster ? [...section.querySelectorAll(".poster")].indexOf(poster) : -1;
  const href = poster?.getAttribute("href");
  return () => {
    const row = host.querySelector(`[aria-labelledby="${id}"]`);
    const cards = [...row?.querySelectorAll<HTMLElement>(".poster") ?? []];
    const match = cards.find(card => card.getAttribute("href") === href);
    const button = remove && match?.closest(".card-wrap")?.querySelector<HTMLElement>(".card-remove");
    const fallback = cards[Math.min(index, cards.length - 1)] ?? row?.querySelector<HTMLSelectElement>("label:not([hidden]) select");
    (button || match || fallback || host.querySelector<HTMLElement>('[data-finish="0"]'))?.focus();
  };
}

function finishControls(): string {
  return `<div class="library-finish" role="group" aria-label="Finish within">
    <span>Finish within</span>
    ${limits.map(value => `<button class="chip" type="button" data-finish="${value}" aria-pressed="${!value}">${value ? value + " min" : "Off"}</button>`).join("")}
    <p hidden>Saved lists only. Replays use the full movie length. Series use the current unfinished episode. Unknown times stay visible.</p>
  </div>`;
}

/** Library sort choices affect only the active profile's view on this device. */
export function renderLibrary(host: HTMLElement, addons: Addon[] = [], mixes?: MixControls, queue?: QueueControls): void {
  // A watchlist edit can repaint the same visit. Navigation and viewer changes start at Off.
  const previous = visit?.resume(host) ?? 0;
  const restore = previous ? preserveFocus(host) : undefined;
  disposeLibrary();
  const lifetime = new AbortController();
  const viewer = openHomeViewer();
  let limit = 0;
  const native = hasNativeAccountProjection();
  const lists: LibraryList[] = [];
  if (native) {
    lists.push(
      { id: "rail-watchlist", label: "Account Watchlist", defaultLabel: "Recently added", read: nativeWatchlistItems,
        card: item => removableCard(item, "watchlist", "Remove from Account Watchlist") },
      { id: "rail-library", label: "Account Library", defaultLabel: "Library order", read: nativeLibraryItems,
        card: item => posterCard(item) },
    );
  }
  lists.push({
    id: native ? "rail-browser-saved" : "rail-library", label: native ? "Saved in this browser" : "Library",
    defaultLabel: "Recently saved", read: browserLibraryItems,
    card: item => removableCard(item, "lib", native ? "Remove browser save" : "Remove from Library"),
  });

  const redraw: ((timing?: Timing, keepPlace?: boolean) => void)[] = [];
  const bind: (() => void)[] = [];
  let hasTitles = false;
  const sections = lists.map(({ id, label, defaultLabel, read, card }) => {
    const items = read();
    const heading = `<h2 class="rail-title" id="${id}">${label}</h2>`;
    if (items.length) hasTitles = true;
    // An empty account list can receive titles while another list is being timed.
    if (!items.length && (!native || !viewer)) return native
      ? `<section class="rail-section" aria-labelledby="${id}">${heading}<p>No titles in this profile.</p></section>`
      : `<div class="empty-state">
          <h2>Your Library is empty</h2>
          <p>Open any title and tap Save to keep it here. The web Library lives in this browser; your
            account library on the apps is separate.</p>
        </div>`;

    const base = `vortx.web.librarySort.v1.${id}`;
    const key = profileLocalKey(base);
    const choices = new Map([["default", defaultLabel], ["az", "A to Z"], ["za", "Z to A"], ["progress", "In progress first"]]);
    let order = "default";
    try { if (key) order = localStorage.getItem(key) ?? order; } catch { /* Keep the list's own order. */ }
    if (!choices.has(order)) order = "default";
    const options = [...choices].map(([value, text]) =>
      `<option value="${value}"${value === order ? " selected" : ""}>${text}</option>`).join("");
    bind.push(() => {
      const section = host.querySelector?.<HTMLElement>(`[aria-labelledby="${id}"]`);
      const select = section?.querySelector("select"), rail = section?.querySelector<HTMLElement>(".rail");
      const status = section?.querySelector<HTMLElement>(".library-count");
      const sort = select?.closest("label");
      if (!key || !select || !rail || !status || !sort) return;
      const available = () => {
        if (lifetime.signal.aborted || !host.contains(select) || !select.isConnected) return false;
        if (viewer && !viewer.current()) { retire(); return false; }
        return key === profileLocalKey(base);
      };
      const draw = (timing?: Timing, keepPlace = false) => {
        if (!available()) return;
        const rows = sortedTitles(read(), order, timing?.progress);
        if (!available()) return;
        const lengths: string[] = [];
        let unknown = 0;
        const shown = timing ? rows.filter(item => {
          const length = timing.time(item);
          if (length && length.minutes > limit) return false;
          if (!length) unknown++;
          lengths.push(length?.label ?? "Time unknown");
          return true;
        }) : rows;
        const scroll = keepPlace ? rail.scrollLeft : 0;
        sort.hidden = !rows.length;
        rail.hidden = !shown.length;
        rail.innerHTML = shown.map(card).join("");
        badges?.paint(rail);
        rail.scrollLeft = scroll;
        if (timing) rail.querySelectorAll(".poster").forEach((poster, i) => {
          const label = document.createElement("span");
          label.className = "library-length";
          label.textContent = lengths[i];
          poster.appendChild(label);
        });
        const count = shown.length - unknown;
        status.hidden = !timing && !!rows.length;
        if (!rows.length) status.textContent = "No titles in this profile.";
        else if (!timing) status.textContent = "";
        else if (!shown.length) status.textContent = "No titles fit. Change the time or choose Off.";
        else status.textContent = `${count} ${count === 1 ? "fits" : "fit"} · ${unknown} unknown`;
      };
      redraw.push(draw);
      select.addEventListener("change", () => {
        if (!available() || !choices.has(select.value)) return;
        order = select.value;
        draw(limit ? viewer?.current()?.libraryTimes() : undefined);
        if (!available()) return;
        try { localStorage.setItem(key, order); } catch { /* The sort lasts for this visit. */ }
      });
    });
    return `<section class="rail-section" aria-labelledby="${id}">
      <div class="rail-head library-head">${heading}
        <label${items.length ? "" : " hidden"}>Sort <select class="settings-select" aria-label="Sort ${label}">${options}</select></label>
      </div>
      <p class="library-count" role="status"${items.length ? " hidden" : ""}>${items.length ? "" : "No titles in this profile."}</p>
      <div class="rail" role="list"${items.length ? "" : " hidden"}>${sortedTitles(items, order).map(card).join("")}</div>
    </section>`;
  }).join("");
  const note = native ? `<p>Account Watchlist changes sync automatically and stay queued offline. Save keeps a separate browser-local bookmark; native Account Library membership is managed in VortX.</p>` : "";
  const trip = viewer && hasTitles ? '<section data-library-trip aria-label="Trip planning"></section>' : "";
  const queueSection = queue ? '<section class="rail-section" id="playback-queue" tabindex="-1" aria-labelledby="queue-title" hidden></section>' : "";
  const mixSection = '<section class="rail-section" id="series-mixes" aria-labelledby="mix-title" hidden></section>';
  const offline = offlineSupported() ? '<a class="chip" href="#/offline">Offline</a>' : "";
  host.innerHTML = `<div class="board"><div class="library-media">${offline}</div>${queueSection}${viewer ? videoShelfMount + statsMount : ""}${viewer && hasTitles ? finishControls() : ""}${viewer ? calendarMount : ""}${trip}${sections}${note}${mixSection}${mdblistSectionHtml()}</div>`;
  const board = host.querySelector?.<HTMLElement>(".board");
  if (board) bindPosterOwner(board, capturePosterViewer());
  const media = board?.querySelector<HTMLElement>(".library-media");
  if (media && viewer) mountLocalMusic(media, lifetime.signal, queue?.busy);
  if (board && viewer) mountVideoShelf(board, lifetime.signal);
  if (board && viewer) mountLibraryCalendar(board, addons, lifetime.signal);
  const planner = board?.querySelector<HTMLElement>("[data-library-trip]");
  if (planner && viewer) mountWatchTrip(planner, lifetime.signal, () => !!viewer.current());
  const identity = viewer?.current()?.identity;
  if (board && identity?.[1]) {
    const archive = openWatchHistory(identity[1], identity[2] ?? undefined, () => board.isConnected && !lifetime.signal.aborted);
    mountHistoryStats(board, archive, lifetime.signal);
  }
  const badges = board && viewer ? bindMovieWatchBadges(board) : undefined;
  if (badges) lifetime.signal.addEventListener("abort", badges.dispose, { once: true });
  for (const mount of bind) mount();
  const queueRoot = board?.querySelector<HTMLElement>("#playback-queue");
  if (queueRoot && queue) mountPlaybackQueue(queueRoot, addons, queue, lifetime.signal);
  mountSeriesMixes(host, addons, mixes);
  mountMdblistLists(host);

  const controls = host.querySelector?.<HTMLElement>(".library-finish");
  const buttons = controls?.querySelectorAll<HTMLButtonElement>("[data-finish]");
  const hint = controls?.querySelector("p");
  const mounted = () => !lifetime.signal.aborted && !!controls?.isConnected && host.contains(controls);
  const unsubscribe = viewer && controls ? onSessionAuthority(retire) : undefined;
  function retire() {
    if (mounted()) {
      host.innerHTML = '<p role="status">Reopen Library after selecting your profile.</p>';
      visit = undefined;
    }
    lifetime.abort();
    unsubscribe?.();
  }
  visit = {
    resume: next => next === host && mounted() && viewer?.current() ? limit : 0,
    dispose: () => {
      // Detail covers the main host without unmounting it. Remove private timing
      // before dropping the viewer guard, even if the next route loads slowly.
      if (limit && mounted()) controls?.closest(".board")?.remove();
      lifetime.abort();
      unsubscribe?.();
    },
  };
  if (!viewer || !controls || !buttons || !hint) return;
  const refresh = (value: number, keepPlace = false) => {
    if (!mounted()) return;
    const profile = viewer.current();
    if (!profile) return retire();
    if (!value && !limit) return;
    const timing = value ? profile.libraryTimes() : undefined;
    if (!viewer.current()) return retire();
    limit = value;
    buttons.forEach((button, i) => button.setAttribute("aria-pressed", String(limits[i] === limit)));
    hint.hidden = !limit;
    const refocus = keepPlace ? preserveFocus(host) : undefined;
    for (const draw of redraw) draw(timing, keepPlace);
    refocus?.();
  };
  buttons.forEach((button, i) => button.addEventListener("click", () => refresh(limits[i])));
  const changed = () => refresh(limit, true);
  const options = { signal: lifetime.signal };
  for (const name of ["vortx:library-changed", "vortx:progress-removed", "vortx:profile-changed", "pageshow"]) {
    window.addEventListener(name, changed, options);
  }
  window.addEventListener("storage", ({ key }) => {
    if (!key || key.startsWith("vortx.web.cw.") || key.startsWith("vortx.web.library.v1") ||
        key.startsWith("vortx.web.activeProfile.v1") || key === "vortx.web.profiles.v1") changed();
  }, options);
  if (previous) { refresh(previous); restore?.(); }
}
