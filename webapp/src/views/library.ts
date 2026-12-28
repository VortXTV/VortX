import { bindPosterOwner, capturePosterViewer } from "../lib/posterOwner";
import {
  browserLibraryItems, continueWatching, hasNativeAccountProjection, nativeLibraryItems,
  nativeWatchlistItems, profileLocalKey,
} from "../lib/store";
import { continueWatchingIdentityKeys } from "../lib/continue-watching-dedupe";
import type { MetaItem } from "../lib/types";
import { removableCard, posterCard } from "./board";
import { mdblistSectionHtml, mountMdblistLists } from "./mdblistLists";

const byName = new Intl.Collator(undefined, { sensitivity: "base", numeric: true });

function sortedTitles(items: MetaItem[], order: string): MetaItem[] {
  if (order === "az" || order === "za") {
    const direction = order === "az" ? 1 : -1;
    return items.slice().sort((a, b) => direction * byName.compare(a.name, b.name));
  }
  if (order !== "progress") return items;

  // Missing history doesn't imply completion. Keep undated progress ahead of unknown titles,
  // and retain the source order for ties, including different editions with the same title.
  const times = new Map<string, number>();
  for (const row of continueWatching()) {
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

/** Library sort choices affect only the active profile's view on this device. */
export function renderLibrary(host: HTMLElement): void {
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

  const bind: (() => void)[] = [];
  const sections = lists.map(({ id, label, defaultLabel, read, card }) => {
    const items = read();
    const heading = `<h2 class="rail-title" id="${id}">${label}</h2>`;
    if (!items.length) return native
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
    const cards = (rows: MetaItem[], sort: string) => sortedTitles(rows, sort).map(card).join("");

    bind.push(() => {
      const section = host.querySelector?.<HTMLElement>(`[aria-labelledby="${id}"]`);
      const select = section?.querySelector("select"), rail = section?.querySelector<HTMLElement>(".rail");
      if (!key || !select || !rail) return;
      select.addEventListener("change", () => {
        if (!host.contains(select) || !select.isConnected || key !== profileLocalKey(base) || !choices.has(select.value)) return;
        // Read again so a removed bookmark cannot reappear. Leave other rails and focus alone.
        rail.innerHTML = cards(read(), select.value);
        rail.scrollLeft = 0;
        try { localStorage.setItem(key, select.value); } catch { /* The sort lasts for this visit. */ }
      });
    });
    return `<section class="rail-section" aria-labelledby="${id}">
      <div class="rail-head library-head">${heading}
        <label>Sort <select class="settings-select" aria-label="Sort ${label}">${options}</select></label>
      </div>
      <div class="rail" role="list">${cards(items, order)}</div>
    </section>`;
  }).join("");
  const note = native ? `<p>Account Watchlist changes sync automatically and stay queued offline. Save keeps a separate browser-local bookmark; native Account Library membership is managed in VortX.</p>` : "";
  host.innerHTML = `<div class="board">${sections}${note}${mdblistSectionHtml()}</div>`;
  const board = host.querySelector?.<HTMLElement>(".board");
  if (board) bindPosterOwner(board, capturePosterViewer());
  for (const mount of bind) mount();
  mountMdblistLists(host);
}
