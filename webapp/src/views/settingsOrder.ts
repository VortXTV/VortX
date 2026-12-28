import { escapeHtml } from "../lib/dom";

export type SectionViewer = { key: string; current(): boolean };
type Layout = { order: string[]; pinned: string[]; hidden: string[] };
const required = new Set(["account", "profiles", "backup"]);

export const sectionEditor = `
  <div class="settings-arrange">
    <div class="settings-search-tools">
      <button type="button" class="chip" data-section-editor-toggle aria-controls="settings-order-editor"
        aria-expanded="false" aria-describedby="settings-order-note">Arrange sections</button>
      <span class="settings-footer" id="settings-order-note"></span>
    </div>
    <div id="settings-order-editor" class="surface-card pa-editor" role="region" aria-label="Arrange sections" hidden>
      <div class="pa-row"><strong>Arrange sections</strong><div>
        <button type="button" class="chip" data-section-op="done">Done</button>
        <button type="button" class="chip" data-section-op="show-all" hidden>Show all</button>
        <button type="button" class="chip" data-section-op="reset" aria-label="Reset section layout">Reset</button>
      </div></div>
      <p>Changes save for this profile on this device. Pin sections to the top or move them within a group.
        Search still finds hidden sections. Profiles, Account and Backup &amp; Restore always stay available.</p>
      <p role="status" data-section-status></p>
      <div data-section-items></div>
    </div>
  </div>`;

// Only the sections actually rendered for this viewer can be arranged. Never use saved labels or markup.
function decode(raw: string | null, defaults: string[]): Layout {
  if (raw && raw.length <= 4096) {
    try {
      const data = JSON.parse(raw);
      if (Array.isArray(data?.order) && Array.isArray(data.pinned) && Array.isArray(data.hidden)) {
        const clean = (ids: unknown[]) => [...new Set(ids.filter((id): id is string =>
          typeof id === "string" && defaults.includes(id)))];
        const pinned = clean(data.pinned);
        return {
          order: clean([...data.order, ...defaults]), pinned,
          hidden: clean(data.hidden).filter(id => !required.has(id) && !pinned.includes(id)),
        };
      }
    } catch { /* A damaged layout must leave all settings reachable. */ }
  }
  return { order: defaults, pinned: [], hidden: [] };
}

const regular = ({ order, pinned, hidden }: Layout) => order.filter(id => !pinned.includes(id) && !hidden.includes(id));

function edit(layout: Layout, op: string, id: string): Layout | null {
  const { order, pinned, hidden } = layout;
  if (op === "show-all") return { ...layout, hidden: [] };
  if (!order.includes(id)) return null;
  const without = (ids: string[]) => ids.filter(item => item !== id);
  if (op === "show") return { ...layout, hidden: without(hidden) };
  if (hidden.includes(id)) return null;
  if (op === "pin" && !pinned.includes(id)) return { ...layout, pinned: [...pinned, id] };
  if (op === "unpin") return { ...layout, pinned: without(pinned) };
  if (op === "hide" && !required.has(id)) return { order, pinned: without(pinned), hidden: [...hidden, id] };
  if (op !== "up" && op !== "down") return null;
  const group = pinned.includes(id) ? pinned : regular(layout);
  const neighbour = group[group.indexOf(id) + (op === "up" ? -1 : 1)];
  if (!neighbour) return null;
  const swap = (item: string) => item === id ? neighbour : item === neighbour ? id : item;
  return group === pinned ? { ...layout, pinned: pinned.map(swap) } : { ...layout, order: order.map(swap) };
}

/** Keep the original controls and their handlers, including pending text edits. Search uses the stock
 *  order for both the displayed results and Go to first. Clearing it restores the viewer's layout. */
export function wireSettingsOrder(page: HTMLElement, sections: { section: HTMLElement; title: string }[],
  viewer: SectionViewer | null, refresh: () => void, stopSample: () => void) {
  const entries = new Map(sections.map(({ section, title }) => [section.dataset.section!, {
    section, title, pin: section.querySelector<HTMLElement>("[data-section-pin]")!,
  }]));
  let defaults = [...entries.keys()];
  const root = page.querySelector<HTMLElement>(".settings-arrange")!;
  const toggle = root.querySelector<HTMLButtonElement>("[data-section-editor-toggle]")!;
  const note = root.querySelector<HTMLElement>("#settings-order-note")!;
  const panel = root.querySelector<HTMLElement>("#settings-order-editor")!;
  const items = panel.querySelector<HTMLElement>("[data-section-items]")!;
  const status = panel.querySelector<HTMLElement>("[data-section-status]")!;
  const done = panel.querySelector<HTMLButtonElement>('[data-section-op="done"]')!;
  const showAll = panel.querySelector<HTMLButtonElement>('[data-section-op="show-all"]')!;
  let raw: string | null = null;
  toggle.disabled = !viewer?.current();
  if (toggle.disabled) note.textContent = "Unavailable for this profile.";
  else {
    try { raw = localStorage.getItem(viewer!.key); }
    catch {
      toggle.disabled = true;
      note.textContent = "Could not load the layout. All sections are shown.";
    }
  }
  let layout = decode(raw, defaults);

  function render() {
    showAll.hidden = !layout.hidden.length;
    const group = (heading: string, ids: string[]) => !ids.length ? "" : `<h3>${heading}</h3>` + ids.map((id, i) => {
      const title = escapeHtml(entries.get(id)!.title);
      const button = (op: string, name: string, disabled = false) =>
        `<button type="button" class="chip" data-section-op="${op}" data-section-id="${escapeHtml(id)}"
          aria-label="${name} · ${title}"${disabled ? " disabled" : ""}>${name}</button>`;
      const actions = layout.hidden.includes(id) ? button("show", "Show") :
        (layout.pinned.includes(id) ? button("unpin", "Unpin") : button("pin", "Pin")) +
        button("up", "Up", i === 0) + button("down", "Down", i === ids.length - 1) +
        (required.has(id) ? "" : button("hide", "Hide"));
      return `<div class="pa-row" role="group" aria-label="${title}"><strong>${title}</strong><div>${actions}</div></div>`;
    }).join("");
    items.innerHTML = group("Pinned", layout.pinned) + group("Sections", regular(layout)) + group("Hidden", layout.hidden);
  }

  function apply(next: Layout) {
    // The viewer can start another video test while the editor is expanded.
    stopSample();
    layout = next;
    refresh();
    render();
  }

  function close(focus: boolean) {
    panel.hidden = true;
    toggle.setAttribute("aria-expanded", "false");
    if (focus) toggle.focus();
  }
  toggle.addEventListener("click", () => {
    if (!panel.hidden) return close(true);
    if (toggle.disabled || !toggle.isConnected || document.hidden || !viewer?.current()) return;
    stopSample();
    render();
    status.textContent = "";
    panel.hidden = false;
    toggle.setAttribute("aria-expanded", "true");
    done.focus();
  });
  page.querySelector("#settings-search")?.addEventListener("input", () => close(false));
  root.addEventListener("keydown", event => {
    if (event.isComposing) return;
    if (event.repeat && (event.key === "Enter" || event.key === " ")) event.preventDefault();
    if (event.key === "Escape" && !panel.hidden) {
      event.preventDefault();
      event.stopPropagation();
      if (!event.repeat) close(true);
    }
  });
  panel.addEventListener("click", event => {
    const button = (event.target as HTMLElement).closest<HTMLButtonElement>("[data-section-op]");
    if (!button || button.disabled || button.closest("[hidden]") || !panel.contains(button) || !panel.isConnected) return;
    const { sectionOp: op, sectionId: id = "" } = button.dataset;
    if (!op) return;
    if (op === "done") return close(true);
    if (document.hidden || !viewer?.current()) {
      status.textContent = "Reopen Settings to arrange sections for the current profile.";
      return;
    }
    const next = op === "reset" ? decode(null, defaults) : edit(layout, op, id);
    if (!next) return;
    try {
      const saved = localStorage.getItem(viewer.key);
      if (raw !== saved) {
        raw = saved;
        apply(decode(raw, defaults));
        done.focus();
        status.textContent = "The layout changed elsewhere. Review the sections and try again.";
        return;
      }
      const value = op === "reset" ? null : JSON.stringify(next);
      if (value === null) localStorage.removeItem(viewer.key);
      else localStorage.setItem(viewer.key, value);
      if (localStorage.getItem(viewer.key) !== value) throw Error();
      raw = value;
    } catch {
      status.textContent = "Could not save the section layout on this device.";
      return;
    }
    apply(next);
    const find = (action: string) => items.querySelector<HTMLButtonElement>(
      `[data-section-id="${id}"][data-section-op="${action}"]:not([disabled])`);
    const pin = layout.pinned.includes(id) ? "unpin" : "pin";
    const target = op === "reset" ? button : find(op) ?? find("show") ?? find(pin) ?? done;
    target.focus();
    const position = (layout.pinned.includes(id) ? layout.pinned : regular(layout)).indexOf(id) + 1;
    status.textContent = op === "reset" ? "Default section layout restored." : op === "show-all" ? "All sections shown." :
      entries.get(id)!.title + (op === "hide" ? " hidden." : layout.pinned.includes(id) ? " pinned" : "") +
      (position ? " · Position " + position : "");
  });

  let displayed = [...defaults];
  return (searching: boolean) => {
    // A profile change can withdraw an entire section while this page remains mounted.
    // Retire it from both orderings before moving any nodes or rendering the editor.
    for (const [id, { section }] of entries) if (section.parentNode !== page) entries.delete(id);
    if (entries.size !== defaults.length) {
      defaults = [...entries.keys()];
      displayed = displayed.filter(id => entries.has(id));
      layout = decode(raw, defaults);
      render();
    }
    const order = searching ? defaults : [...layout.pinned, ...layout.order.filter(id => !layout.pinned.includes(id))];
    for (const [index, id] of order.entries()) {
      const { section, pin } = entries.get(id)!;
      pin.hidden = searching || !layout.pinned.includes(id);
      if (displayed[index] === id) continue;
      page.insertBefore(section, entries.get(displayed[index])!.section);
      displayed.splice(displayed.indexOf(id), 1);
      displayed.splice(index, 0, id);
    }
    if (!toggle.disabled) note.textContent = layout.hidden.length ? `${layout.hidden.length} hidden · Search includes hidden sections.` : "";
    return new Set(layout.hidden);
  };
}
