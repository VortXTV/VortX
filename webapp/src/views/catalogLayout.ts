import type { CatalogRef } from "../lib/addon";
import { catalogKey, openHomeViewer } from "../lib/homeChoices";
import { catalogLayoutDigest } from "../lib/nativeSyncProjection";
import { libraryText } from "../lib/store";

interface Layout { order: string[]; names: Record<string, string> }
const blank = (): Layout => ({ order: [], names: {} });
const digest = (key: unknown) => typeof key === "string" && /^[a-f0-9]{64}$/.test(key);
function nameOK(value: unknown): value is string {
  return libraryText(value) && value.length <= 60 && value === value.trim() &&
    !/[\u0000-\u001f\u007f-\u009f\u202a-\u202e\u2066-\u2069]|:\/\/|www\.|(?:token|password|api[_-]?key)\s*=/i.test(value);
}

function read(raw: string | null): Layout | null {
  if (raw === null) return blank();
  if (raw.length > 131072) return null;
  const value = JSON.parse(raw);
  if (!value || Object.keys(value).length !== 2 || !Array.isArray(value.order) || value.order.length > 512 ||
      !value.order.every(digest) || new Set(value.order).size !== value.order.length ||
      !value.names || typeof value.names !== "object" || Array.isArray(value.names) ||
      Object.keys(value.names).length > 512 || !Object.entries(value.names).every(([key, name]) => digest(key) && nameOK(name))) return null;
  return value;
}

/** Keep the original request index even after sorting. A local override never changes the
 *  add-on order used for metadata, or sends the installation URL back to the account. */
export function catalogLayout(refs: CatalogRef[]) {
  const viewer = openHomeViewer();
  const received = viewer?.catalogLayout;
  const keys = refs.map(catalogKey);
  const wire = received ? refs.map(({ addon, def }) => catalogLayoutDigest([addon.transportUrl, def.type, def.id].join("|"))) : [];
  const rank = new Map<string, number>();
  received?.order.forEach((key, index) => { if (!rank.has(key)) rank.set(key, index); });
  const excluded = new Set(received?.hidden);
  const hidden = new Set<number>();
  wire.forEach((key, i) => { if (excluded.has(key)) hidden.add(i); });
  const initial = refs.map((_, i) => i).sort((a, b) => (rank.get(wire[a]) ?? Infinity) - (rank.get(wire[b]) ?? Infinity));
  const fallback = { indices: initial, hidden, names: {} as Record<number, string>, bind: () => {} };
  if (!viewer || refs.length > 512 || new Set(keys).size !== keys.length) return fallback;
  const key = "vortx.web.catalog-layout.v1." + viewer.binding;
  let raw: string | null;
  let saved: Layout;
  try {
    raw = localStorage.getItem(key);
    const parsed = read(raw);
    if (!parsed) return fallback;
    saved = parsed;
  } catch { return fallback; }
  const arrange = () => {
    const positions = new Map(saved.order.map((id, index) => [id, index]));
    return [...initial].sort((a, b) => (positions.get(keys[a]) ?? Infinity) - (positions.get(keys[b]) ?? Infinity));
  };
  const indices = arrange();
  const names: Record<number, string | undefined> = Object.fromEntries(indices.map(i => [i, saved.names[keys[i]]]));
  function bind(current: () => boolean, title: (ref: CatalogRef) => string): void {
    const edit = document.getElementById("edit-catalogs"), reset = document.getElementById("catalog-reset");
    const status = document.getElementById("catalog-status");
    if (!edit || !reset || !status) return;
    const rows = refs.map((_, i) => document.getElementById("rail-" + i)?.closest(".rail-section"));
    const active = () => current() && document.getElementById("edit-catalogs") === edit && !!viewer?.current();
    const visible = () => arrange().filter(i => rows[i]?.isConnected && !rows[i]?.classList.contains("rail-empty"));
    function save(next: Layout): boolean {
      if (!active()) return false;
      try {
        const text = JSON.stringify(next);
        if (read(text) && localStorage.getItem(key) === raw) {
          localStorage.setItem(key, text);
          if (localStorage.getItem(key) === text && active()) {
            saved = next;
            raw = text;
            return true;
          }
        }
      } catch { /* Keep the displayed layout until the write is confirmed. */ }
      status!.textContent = "Could not save. Reload Home and try again.";
      return false;
    }
    function paint(): void {
      const order = arrange();
      for (const i of order) {
        const row = rows[i];
        if (!row?.isConnected) continue;
        const name = saved.names[keys[i]] ?? title(refs[i]);
        row.querySelector(".rail-title")!.textContent = name;
        row.querySelector(".rail-hide")!.setAttribute("aria-label", "Hide " + name);
        const addon = refs[i].addon.manifest.name;
        row.querySelector("[data-feature]")!.setAttribute("aria-label", "Feature " + name + " from " + (libraryText(addon) ? addon : "catalog"));
        row.parentNode!.appendChild(row);
      }
    }
    let editing = false;
    edit.hidden = false;
    edit.addEventListener("click", () => {
      if (!active()) return;
      editing = !editing;
      edit.setAttribute("aria-expanded", String(editing));
      edit.textContent = editing ? "Done editing" : "Edit rows";
      reset.hidden = !editing;
      status.textContent = !editing ? "" : received ? "Edits stay here. Reset restores your synced order." : "Edits stay on this device for this profile.";
      rows.forEach(row => { const panel = row?.querySelector<HTMLElement>("[data-catalog-controls]"); if (panel) panel.hidden = !editing; });
    });
    reset.addEventListener("click", () => {
      if (!editing || !save(blank())) return;
      paint();
      for (const i of indices) {
        const input = document.getElementById("catalog-name-" + i) as HTMLInputElement | null;
        if (input) input.value = "";
      }
      status.textContent = "Row order and names reset.";
    });
    for (const i of indices) {
      const input = document.getElementById("catalog-name-" + i) as HTMLInputElement | null;
      if (!input) continue;
      input.value = saved.names[keys[i]] ?? "";
      const rename = document.getElementById("catalog-save-" + i)!;
      rename.addEventListener("click", () => {
        if (!editing || !active() || !input.isConnected) return;
        const value = input.value.trim();
        if (value && !nameOK(value)) { status.textContent = "Use a short name without a link or access key."; input.focus(); return; }
        const names = { ...saved.names };
        if (value) names[keys[i]] = value;
        else delete names[keys[i]];
        if (!save({ ...saved, names })) return;
        paint();
        status.textContent = value ? "Row renamed." : "Original name restored.";
        rename.focus();
      });
      for (const [direction, offset] of [["up", -1], ["down", 1]] as const) {
        const button = document.getElementById("catalog-" + direction + "-" + i)!;
        button.addEventListener("click", () => {
          if (!editing || !active()) return;
          const next = visible(), from = next.indexOf(i), to = from + offset;
          if (from < 0 || to < 0 || to >= next.length) { status.textContent = "Already at the end of the list."; return; }
          [next[from], next[to]] = [next[to], next[from]];
          const order = next.map(index => keys[index]);
          const present = new Set(order);
          order.push(...saved.order.filter(id => !present.has(id)));
          if (!save({ ...saved, order })) return;
          paint();
          button.focus();
          status.textContent = "Row moved to " + (to + 1) + " of " + next.length + ".";
        });
      }
    }
  }
  return { indices, names, hidden, bind };
}
