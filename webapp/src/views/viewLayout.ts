import { viewLayoutEditor, viewOptions, type ViewEditor, type ViewField } from "../lib/viewLayout";
import { setupButton, setupPanel, wireSetup } from "./portableSetup";
import { blockHeldActivation } from "./sourceBadgeControls";

export const simpleControls = `
  <div class="settings-search-tools" data-view-tools>
    <button type="button" class="chip" data-view="preview" aria-controls="simple-view-preview" aria-expanded="false">Simple view</button>
    <button type="button" class="chip" data-view="all" hidden>All settings</button>
    <button type="button" class="chip" data-view="exit" hidden>Turn off Simple view</button>
  </div>`;

export const simplePreview = `
  <div id="simple-view-preview" class="surface-card" role="region" aria-label="Preview Simple view" hidden>
    <div id="simple-view-summary">
      <strong>Simple view for this profile on this device</strong>
      <p>Keep Profiles, Account, Appearance, Audio &amp; Subtitles, Backup &amp; Restore and your pins. Hidden sections stay hidden. Use All settings to see everything.</p>
      <p>Animated previews keep your autoplay and motion settings. Network use stays the same. Background tasks, playback, posters and badges keep your choices.</p>
    </div>
    <div class="settings-search-tools">
      <button type="button" class="chip" data-view="cancel" aria-describedby="simple-view-summary">Cancel</button>
      <button type="button" class="chip" data-view="apply" aria-describedby="simple-view-summary">Apply Simple view</button>
    </div>
  </div>
  <p role="status" data-view-status></p>`;

const labels = {
  gradient: ["Background gradient", "Adds a static tint to Warm. OLED, imported themes, high contrast and reduced transparency keep a plain background."],
  font: ["Interface font", "Uses fonts on this device. Subtitles keep their own style."],
  size: ["Control size", "Comfortable gives controls and labels more room. Your app text size stays the same."],
  nav: ["Navigation position", "Place the tabs at the top or bottom of the screen."],
  margin: ["TV margins", "Extra moves controls further from the edges of the screen."],
};

export function viewRows(row: (name: string, control: string, hint: string) => string) {
  return (Object.keys(viewOptions) as ViewField[]).map(field => {
    if (field === "margin" && !document.documentElement.classList.contains("tv")) return "";
    const [name, hint] = labels[field];
    const buttons = viewOptions[field].map(option =>
      `<button class="seg" type="button" data-action="view-${field}" data-option="${option}">${option[0].toUpperCase() + option.slice(1)}</button>`).join("");
    return row(name, `<div class="segmented" role="group" data-view-field="${field}" aria-label="${name}">${buttons}</div>`, hint);
  }).join("") + row("Portable setup", setupButton, "Export, import or reset selected layout choices for this profile.") + setupPanel;
}

const essentials = new Set(["profiles", "account", "appearance", "audio", "backup"]);
// A normal Settings edit rebuilds this page. Keep All settings only for this visit and this viewer.
const expanded = new WeakMap<HTMLInputElement, ViewEditor>();

export function wireViewLayout(page: HTMLElement, initial: ViewEditor, previous: HTMLInputElement | null, refresh: () => void) {
  let editor = initial;
  const input = page.querySelector<HTMLInputElement>("#settings-search")!;
  const tools = page.querySelector<HTMLElement>("[data-view-tools]")!;
  const panel = page.querySelector<HTMLElement>("#simple-view-preview")!;
  const status = page.querySelector<HTMLElement>("[data-view-status]")!;
  const button = (op: string) => page.querySelector<HTMLButtonElement>('[data-view="' + op + '"]')!;
  const preview = button("preview"), all = button("all"), exit = button("exit");
  const prior = previous && expanded.get(previous);
  if (prior && prior.owner === editor.owner && prior.current()) expanded.set(input, editor);
  const fields = page.querySelectorAll<HTMLElement>("[data-view-field]");

  const setup = wireSetup(page, () => editor, simpleChanged => {
    if (simpleChanged) expanded.delete(input);
    show();
    refresh();
  });

  function show() {
    preview.hidden = editor.value.simple;
    all.hidden = exit.hidden = !editor.value.simple;
    all.textContent = expanded.has(input) ? "Back to Simple view" : "All settings";
    for (const group of fields) {
      const field = group.dataset.viewField as ViewField;
      for (const option of group.querySelectorAll("button")) {
        const selected = option.dataset.option === editor.value[field];
        option.classList.toggle("selected", selected);
        option.setAttribute("aria-pressed", String(selected));
      }
    }
  }
  function close() {
    panel.hidden = true;
    preview.setAttribute("aria-expanded", "false");
  }
  function update() {
    if (!page.isConnected || tools.hidden || editor.current()) return;
    const next = viewLayoutEditor();
    const focused = document.activeElement;
    close();
    setup.close();
    expanded.delete(input);
    if (next?.owner === editor.owner) {
      editor = next;
      show();
      status.textContent = "The view changed elsewhere. Review your current choices.";
    } else {
      tools.hidden = true;
      setup.retire();
      fields.forEach(group => { group.closest<HTMLElement>(".settings-row")!.hidden = true; });
      status.textContent = "Reopen Settings to change the view for the current profile.";
    }
    refresh();
    if (focused?.closest("[hidden]")) input.focus();
  }
  function save(next: typeof editor.value) {
    if (editor.save(next)) {
      setup.close();
      status.textContent = "View saved for this profile on this device.";
      return true;
    }
    status.textContent = "Could not save this view. Check device storage and try again.";
    update();
    return false;
  }
  function onKey(event: KeyboardEvent) {
    const target = event.target as HTMLElement;
    if (target.closest("[data-view], [data-view-field]")) blockHeldActivation(event);
    if (panel.hidden || event.key !== "Escape" || event.isComposing ||
        (!panel.contains(target) && target !== preview)) return;
    event.preventDefault();
    event.stopPropagation();
    if (!event.repeat) { close(); preview.focus(); }
  }
  function onClick(event: MouseEvent) {
    const target = (event.target as HTMLElement).closest<HTMLButtonElement>("button");
    if (!target || target.disabled || !page.isConnected || document.hidden || target.closest("[hidden]")) return;
    const group = target.closest<HTMLElement>("[data-view-field]");
    if (!group && !target.hasAttribute("data-view")) return;
    if (!editor.current()) return update();
    if (group) {
      const field = group.dataset.viewField as ViewField;
      const option = target.dataset.option;
      if (!option || !Object.prototype.hasOwnProperty.call(viewOptions, field) ||
          !(viewOptions[field] as readonly string[]).includes(option)) return;
      if (option !== editor.value[field] && save({ ...editor.value, [field]: option })) show();
      return;
    }
    if (target === preview && panel.hidden) {
      panel.hidden = false;
      preview.setAttribute("aria-expanded", "true");
      button("cancel").focus();
      return;
    }
    if (target === preview || target === button("cancel")) {
      close();
      preview.focus();
      return;
    }
    if (target === all) {
      if (expanded.has(input)) expanded.delete(input);
      else expanded.set(input, editor);
      status.textContent = expanded.has(input) ? "Showing all available sections for this visit, including hidden sections." : "Simple view restored.";
    } else if (target === exit || target === button("apply") && !panel.hidden) {
      if (!save({ ...editor.value, simple: target !== exit })) return;
      close();
      expanded.delete(input);
    } else return;
    input.value = "";
    show();
    refresh();
    (editor.value.simple ? all : preview).focus();
  }
  show();
  page.addEventListener("keydown", onKey);
  page.addEventListener("click", onClick);
  window.addEventListener("vortx:view-refreshed", update);
  return {
    dispose() {
      setup.dispose();
      close();
      page.removeEventListener("click", onClick);
      page.removeEventListener("keydown", onKey);
      window.removeEventListener("vortx:view-refreshed", update);
    },
    hide(section: HTMLElement, hidden: Set<string>) {
      const id = section.dataset.section!;
      if (expanded.has(input)) return false;
      return hidden.has(id) || (!tools.hidden && editor.value.simple && !essentials.has(id) &&
        !!section.querySelector<HTMLElement>("[data-section-pin]")?.hidden);
    },
  };
}
