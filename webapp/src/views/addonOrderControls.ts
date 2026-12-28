import { isolateDisplayText } from "../lib/displayText";
import { catalogRefs, searchType, supportsResource } from "../lib/addon";
import { addonOrder, type AddonTask } from "../lib/addonOrder";
import { onSearchStorageChanged, ordinarySearch, searchTypes, supportsSearch } from "../lib/addonSearch";
import { catalogueLabel, exportGuard, isBingeCat, providerName } from "../lib/homeLayout";
import { escapeHtml } from "../lib/dom";
import { discoverTypes } from "./discover";
import type { Addon } from "../lib/types";

const tasks = { catalog: "Catalogues", search: "Search", stream: "Streams" };
const descriptions = {
  catalog: "Choose which rows appear first on Home and in catalogue lists.",
  search: "These switches affect Search only, including title suggestions. For each type, Search asks the first eligible add-on that’s on. Home and playback stay the same.",
  stream: "Reorder source groups. Quality, safety and playback rules still apply.",
};

function supports(addon: Addon, task: AddonTask, types: string[]): boolean {
  if (task === "stream") return supportsResource(addon, "stream");
  if (task === "catalog") return catalogRefs([addon]).length > 0;
  if (!ordinarySearch(addon) && !isBingeCat(addon.transportUrl)) return false;
  return catalogRefs([addon], "search").some(({ def }) => types.includes(searchType(def.type)));
}

const refreshSearchControls = new WeakMap<HTMLElement, (key: string | null) => void>();
onSearchStorageChanged(key => {
  const root = globalThis.document?.getElementById?.("addon-order");
  if (root) refreshSearchControls.get(root)?.(key);
});

/** Mounted once per Add-ons render. An edit repaints this section only, preserving the form and probes. */
export function mountAddonOrder(root: HTMLElement, addons: Addon[]): void {
  let task: AddonTask = "catalog";
  let view = addonOrder(addons, task);
  let rows: Addon[] = [];
  const safe = exportGuard(view.addons);
  const name = (row: Addon) => {
    const raw = row.manifest.name;
    return task === "search" ? catalogueLabel(raw, "Add-on", safe) : isolateDisplayText(providerName(raw)) || "Add-on";
  };
  const controls = root.appendChild(document.createElement("div"));
  const status = root.appendChild(document.createElement("p"));
  status.className = "addon-intro";
  status.setAttribute("role", "status");
  function paint(message = "") {
    const tabs = (Object.keys(tasks) as AddonTask[]).map(id =>
      `<button class="chip${task === id ? " selected" : ""}" type="button" data-order-task="${id}" aria-pressed="${task === id}"${view.bound ? "" : " disabled"}>${tasks[id]}</button>`).join("");
    const types = task === "search" ? discoverTypes(view.addons, "search") : [];
    const search = view.search;
    rows = view.editable || search ? view.addons.filter(addon => supports(addon, task, types)) : [];
    const searchNotice = search && !search.valid ? `<p class="addon-error">Could not read Search settings. Movie and series searches are paused.</p>
      <button type="button" class="chip" data-search-reset>Allow all eligible searches</button>` : "";
    const roles = view.backups;
    const primaryCount = rows.filter(row => !roles?.selected.has(row)).length;
    const policy = roles ? `<p class="addon-intro">Primary add-ons run first. Search backups too if fewer than this many distinct HD web links pass your filters, or if the match is uncertain. Show all can search them later.</p>
      <div class="catalog-switch" role="group" aria-label="Minimum HD web links before skipping backups">
        ${[1, 2, 3].map(n => `<button type="button" class="chip${n === roles.needed ? " selected" : ""}" data-needed="${n}" aria-pressed="${n === roles.needed}">${n} ${n === 1 ? "link" : "links"}</button>`).join("")}
        <button type="button" class="chip" data-backup-reset${roles.selected.size || roles.needed !== 2 ? "" : " disabled"}>Reset backups</button></div>` : "";
    const labels = rows.map(name);
    const counts = new Map<string, number>();
    for (const label of labels) counts.set(label, (counts.get(label) ?? 0) + 1);
    const list = rows.map((row, index) => {
      const label = escapeHtml(labels[index]);
      const suffix = counts.get(labels[index])! > 1
        ? ` (installation ${addons.indexOf(row) + 1})` : "";
      const move = (direction: "up" | "down", disabled: boolean) =>
        `<button type="button" class="chip" data-order-move="${direction}" data-index="${index}" aria-label="Move ${label}${suffix} ${direction}"${disabled ? " disabled" : ""}>${direction === "up" ? "Up" : "Down"}</button>`;
      const toggles = search?.valid ? (["movie", "series"] as const).filter(type => supportsSearch(row, type)).map(type => {
        const on = search.allows(row, type);
        return `<button type="button" class="chip${on ? " selected" : ""}" data-search-type="${type}" data-index="${index}"
          aria-label="Search ${searchTypes[type]} with ${label}${suffix}" aria-pressed="${on}">${searchTypes[type]} ${on ? "on" : "off"}</button>`;
      }).join("") : "";
      const dedicated = search && isBingeCat(row.transportUrl) ? ' <span class="muted">· BingeCat Search only</span>' : "";
      const backup = roles?.selected.has(row);
      const role = roles ? `<button type="button" class="chip${backup ? " selected" : ""}" data-backup="${index}" aria-pressed="${backup}"
        aria-label="Use ${label}${suffix} as a backup"${!backup && primaryCount <= 1 ? " disabled" : ""}>${backup ? "Backup" : "Primary"}</button>` : "";
      const moves = view.editable ? move("up", index === 0) + move("down", index === rows.length - 1) : "";
      return `<div class="addon-card${search ? " addon-search" : ""}" role="listitem">
        <div class="addon-text">${index + 1}. <span data-order-name>${label}</span>${suffix}${dedicated}</div>
        <div class="addon-actions">${toggles}${role}${moves}</div></div>`;
    }).join("");
    controls.innerHTML = `<h2 class="rail-title">Add-on priority and Search</h2>
      <p class="addon-intro">Saved for this profile on this device. New add-ons follow your choices.</p>
      <div class="catalog-switch" role="group" aria-label="Choose a task">${tabs}</div>
      <p class="addon-intro muted">${descriptions[task]}</p>${policy}${searchNotice}
      <div class="addon-list" role="list" aria-label="${tasks[task]} priority">${list}</div>
      <button class="chip" type="button" data-order-reset${view.custom ? "" : " disabled"}>Use installed order</button>`;
    status.textContent = !view.editable ? "Order unavailable. Check your profile and device storage." :
      message || (rows.length < 2 ? "Install two compatible add-ons to change this order." : view.custom ? "Using your order." : "Using installed order.");
  }
  paint();
  refreshSearchControls.set(root, key => {
    if (!view.search || (key !== null && key !== view.search.key)) return;
    const focused = root.contains(document.activeElement);
    const updated = addonOrder(addons, task);
    if (updated.search?.key !== view.search.key) {
      controls.innerHTML = "";
      status.textContent = "Profile changed. Reopen Add-ons to edit your choices.";
      return;
    }
    view = updated;
    paint("Search settings changed in another tab.");
    if (focused) root.querySelector<HTMLElement>('[data-order-task="search"]')?.focus();
  });
  root.addEventListener("click", event => {
    const button = event.target instanceof HTMLElement ? event.target.closest("button") : null;
    if (!button || button.disabled || !root.isConnected || !root.contains(button)) return;
    if (!view.current()) {
      if (view.search) controls.innerHTML = "";
      status.textContent = "Add-ons changed. Reopen Add-ons to edit your choices.";
      return;
    }
    const selected = button.dataset.orderTask;
    let focus = "";
    let message = "";
    if (selected && Object.prototype.hasOwnProperty.call(tasks, selected)) {
      task = selected as AddonTask;
    } else if (view.search && button.hasAttribute("data-search-reset")) {
      if (!view.search.reset()) { status.textContent = "Could not reset Search settings."; return; }
      message = "All eligible searches are allowed.";
    } else if (view.search && button.hasAttribute("data-search-type")) {
      const index = Number(button.dataset.index), row = rows[index], type = button.dataset.searchType;
      if (!row || (type !== "movie" && type !== "series")) return;
      const on = !view.search.allows(row, type);
      if (!view.search.toggle(row, type)) { status.textContent = "Could not save Search settings. Reopen Add-ons and try again."; return; }
      message = `${searchTypes[type]} ${on ? "on" : "off"} for ${name(row)}.`;
      focus = `[data-search-type="${type}"][data-index="${index}"]`;
    } else if (view.backups && button.matches("[data-backup],[data-needed],[data-backup-reset]")) {
      const roles = view.backups;
      const next = new Set(roles.selected);
      let needed = roles.needed;
      if (button.hasAttribute("data-backup-reset")) {
        next.clear();
        needed = 2;
      } else if (button.hasAttribute("data-needed")) {
        needed = Number(button.dataset.needed);
        focus = `[data-needed="${needed}"]`;
      } else {
        const index = Number(button.dataset.backup), row = rows[index];
        if (!row) return;
        if (!next.delete(row)) next.add(row);
        if (rows.every(addon => next.has(addon))) return;
        focus = `[data-backup="${index}"]`;
      }
      if (!roles.save([...next], needed)) { status.textContent = "Could not save backups. Reopen Add-ons and try again."; return; }
      message = next.size ? "Backup choices saved." : "All add-ons run together.";
    } else if (button.hasAttribute("data-order-reset")) {
      if (!view.save(null)) { status.textContent = "Could not reset this order."; return; }
      message = "Using installed order.";
    } else {
      const from = Number(button.dataset.index);
      const up = button.dataset.orderMove === "up";
      const to = from + (up ? -1 : 1);
      if (!rows[from] || !rows[to]) return;
      const next = rows.slice();
      [next[to], next[from]] = [next[from], next[to]];
      if (!view.save(next)) { status.textContent = "Could not save this order on this device."; return; }
      message = `${name(next[to])} moved to position ${to + 1} of ${rows.length}.`;
      const upward = to === rows.length - 1 || (up && to > 0);
      focus = `[data-order-move="${upward ? "up" : "down"}"][data-index="${to}"]`;
    }
    view = addonOrder(addons, task);
    paint(message);
    root.querySelector<HTMLElement>(focus || `[data-order-task="${task}"]`)?.focus();
  });
}
