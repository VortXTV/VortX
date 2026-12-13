import { catalogRefs, searchableRefs, supportsResource } from "../lib/addon";
import { addonOrder, type AddonTask } from "../lib/addonOrder";
import { escapeHtml } from "../lib/dom";
import { discoverTypes } from "./discover";
import type { Addon } from "../lib/types";

const tasks = { catalog: "Catalogues", search: "Search", stream: "Streams" };
const descriptions = {
  catalog: "Choose which rows appear first on Home and in catalogue lists.",
  search: "For each content type, search uses the first add-on that supports it.",
  stream: "Reorder source groups. Quality, safety and playback rules still apply.",
};

function supports(addon: Addon, task: AddonTask, types: string[]): boolean {
  if (task === "stream") return supportsResource(addon, "stream");
  if (task === "catalog") return catalogRefs([addon]).length > 0;
  return searchableRefs([addon], types.length ? types : ["movie", "series"]).length > 0;
}

/** Mounted once per Add-ons render. An edit repaints this section only, preserving the form and probes. */
export function mountAddonOrder(root: HTMLElement, addons: Addon[]): void {
  let task: AddonTask = "catalog";
  let view = addonOrder(addons, task);
  let rows: Addon[] = [];
  const name = (row: Addon) => row.manifest.name || "Add-on";
  const controls = root.appendChild(document.createElement("div"));
  const status = root.appendChild(document.createElement("p"));
  status.className = "addon-intro";
  status.setAttribute("role", "status");
  function paint(message = "") {
    const tabs = (Object.keys(tasks) as AddonTask[]).map(id =>
      `<button class="chip${task === id ? " selected" : ""}" type="button" data-order-task="${id}" aria-pressed="${task === id}"${view.bound ? "" : " disabled"}>${tasks[id]}</button>`).join("");
    const types = task === "search" ? discoverTypes(view.addons) : [];
    rows = view.editable ? view.addons.filter(addon => supports(addon, task, types)) : [];
    const list = rows.map((row, index) => {
      const label = escapeHtml(name(row));
      const suffix = rows.some(other => other !== row && name(other) === name(row))
        ? ` (installation ${addons.indexOf(row) + 1})` : "";
      const move = (direction: "up" | "down", disabled: boolean) =>
        `<button type="button" class="chip" data-order-move="${direction}" data-index="${index}" aria-label="Move ${label}${suffix} ${direction}"${disabled ? " disabled" : ""}>${direction === "up" ? "Up" : "Down"}</button>`;
      return `<div class="addon-card" role="listitem">
        <div class="addon-text">${index + 1}. <span data-order-name>${label}</span>${suffix}</div>
        <div class="addon-actions">${move("up", index === 0)}${move("down", index === rows.length - 1)}</div></div>`;
    }).join("");
    controls.innerHTML = `<h2 class="rail-title">Add-on priority</h2>
      <p class="addon-intro">Saved for this profile on this device. New add-ons follow your choices.</p>
      <div class="catalog-switch" role="group" aria-label="Choose a task">${tabs}</div>
      <p class="addon-intro muted">${descriptions[task]}</p>
      <div class="addon-list" role="list" aria-label="${tasks[task]} priority">${list}</div>
      <button class="chip" type="button" data-order-reset${view.custom ? "" : " disabled"}>Use installed order</button>`;
    status.textContent = !view.editable ? "Order unavailable. Check your profile and device storage." :
      message || (rows.length < 2 ? "Install two compatible add-ons to change this order." : view.custom ? "Using your order." : "Using installed order.");
  }
  paint();
  root.addEventListener("click", event => {
    const button = event.target instanceof HTMLElement ? event.target.closest("button") : null;
    if (!button || button.disabled || !root.isConnected || !root.contains(button)) return;
    if (!view.current()) { status.textContent = "Add-ons changed. Reopen Add-ons to edit the order."; return; }
    const selected = button.dataset.orderTask;
    let focus = "";
    let message = "";
    if (selected && Object.prototype.hasOwnProperty.call(tasks, selected)) {
      task = selected as AddonTask;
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
