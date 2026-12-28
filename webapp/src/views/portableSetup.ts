import { mergeSetup, parseSetup, setupCode, setupGroups, setupLimit, type SetupGroup, type SetupPreview } from "../lib/portableSetup";
import { defaultViewLayout, type ViewEditor, type ViewLayout } from "../lib/viewLayout";
import { blockHeldActivation } from "./sourceBadgeControls";

const labels = {
  gradient: "Background gradient", font: "Typeface", size: "Control size",
  simple: "Simple view", nav: "Navigation", margin: "TV margins",
};
const label = (value: string | boolean) => typeof value === "boolean" ? (value ? "On" : "Off") :
  value[0].toUpperCase() + value.slice(1);

export const setupButton = '<button class="chip" type="button" data-action="portable-setup" data-setup="open" aria-controls="portable-setup" aria-expanded="false">Transfer setup</button>';
export const setupPanel = `
  <section class="surface-card" id="portable-setup" aria-label="Portable setup" hidden>
    <h3>Portable setup</h3>
    <p>Choose which layout settings to take with you. Codes contain only the choices you select. Other settings stay as they are.</p>
    <div data-setup-start>
      <div class="settings-search-tools">
        <button class="chip" type="button" data-setup="export">Export choices</button>
        <button class="chip" type="button" data-setup="reset">Review defaults</button>
      </div>
      <label>Setup code <input type="text" class="field" data-setup-input autocomplete="off" spellcheck="false" placeholder="VX1-…"></label>
      <div class="settings-search-tools">
        <button class="chip" type="button" data-setup="preview">Preview code</button>
        <button class="chip" type="button" data-setup="file">Open text file</button>
        <input type="file" accept=".txt,text/plain" hidden data-setup-file aria-label="Portable setup file">
      </div>
    </div>
    <div data-setup-review hidden>
      <h4 data-setup-title></h4>
      <div class="settings-search-tools" role="group" aria-label="Select choices">
        ${setupGroups.map(group => '<button type="button" class="chip" data-setup-group="' + group + '" aria-pressed="false"></button>').join("")}
      </div>
      <p data-setup-skipped></p>
      <button class="chip" type="button" data-setup="create">Create code</button>
      <button class="chip" type="button" data-setup="apply">Apply selected changes</button>
    </div>
    <div data-setup-result hidden>
      <p>Enter this setup code on your other device or open the saved text file.</p>
      <code data-setup-output></code>
      <button class="chip" type="button" data-setup="download">Save text file</button>
    </div>
    <p role="status" data-setup-status></p>
    <div class="settings-search-tools">
      <button class="chip" type="button" data-setup="undo" hidden>Undo changes</button>
      <button class="chip" type="button" data-setup="cancel">Close</button>
    </div>
  </section>`;

export function wireSetup(page: HTMLElement, current: () => ViewEditor, refresh: (simpleChanged: boolean) => void) {
  const panel = page.querySelector<HTMLElement>("#portable-setup")!;
  const get = (attr: string) => panel.querySelector<HTMLElement>("[data-setup-" + attr + "]")!;
  const button = (op: string) => page.querySelector<HTMLButtonElement>('[data-setup="' + op + '"]')!;
  const groupButton = (group: SetupGroup) => panel.querySelector<HTMLButtonElement>('[data-setup-group="' + group + '"]')!;
  const field = get("input") as HTMLInputElement, file = get("file") as HTMLInputElement;
  const open = button("open"), status = get("status"), output = get("output");
  const selected = new Set<SetupGroup>();
  let before: ViewLayout | undefined, undo: ViewLayout | undefined, preview: SetupPreview | undefined;
  let generation = 0, tv = false;

  function close() {
    generation++;
    panel.hidden = true;
    open.setAttribute("aria-expanded", "false");
    field.value = file.value = status.textContent = output.textContent = "";
    get("start").hidden = false;
    get("review").hidden = get("result").hidden = button("undo").hidden = true;
    get("title").textContent = get("skipped").textContent = "";
    for (const group of setupGroups) {
      const control = groupButton(group);
      control.textContent = "";
      control.classList.remove("selected");
      control.setAttribute("aria-pressed", "false");
    }
    selected.clear();
    before = undo = preview = undefined;
  }
  function live() {
    const editor = current();
    return page.isConnected && !document.hidden && !panel.closest("[hidden]") && editor.current() &&
      before === editor.value && tv === document.documentElement.classList.contains("tv");
  }
  function review(incoming?: SetupPreview, reset = false) {
    if (!before || !live()) return;
    generation++;
    preview = incoming;
    const choices = incoming?.choices ?? before;
    get("start").hidden = true;
    get("review").hidden = false;
    get("title").textContent = reset ? "Reset selected choices to defaults" : incoming ? "Current and incoming choices" : "Include in the code";
    const skipped = incoming?.skipped.map(group => labels[group]);
    get("skipped").textContent = skipped?.length ? "Unavailable on this device · " + skipped.join(", ") : "";
    button("apply").hidden = !incoming;
    button("create").hidden = !!incoming;
    button("create").disabled = button("apply").disabled = true;
    let first: HTMLButtonElement | undefined;
    for (const group of setupGroups) {
      const control = groupButton(group), value = choices[group];
      control.hidden = value === undefined || (group === "margin" && !tv);
      if (control.hidden || value === undefined) continue;
      control.disabled = !!incoming && before[group] === value;
      const change = control.disabled ? " (unchanged)" : incoming ? " to " + label(value) : "";
      control.textContent = labels[group] + " · " + label(before[group]) + change;
      if (!control.disabled) first ??= control;
    }
    status.textContent = first ? "Select each choice to include." : "No supported changes to apply.";
    (first ?? button("cancel")).focus();
  }
  function inspect(text: string) {
    const data = parseSetup(text, tv);
    if (data) review(data);
    else status.textContent = "Invalid or unsupported setup code. Nothing changed.";
  }
  async function readFile() {
    const selectedFile = file.files?.[0], issued = ++generation;
    file.value = "";
    if (!selectedFile || !live() || get("start").hidden) return;
    field.value = "";
    try {
      if (selectedFile.size > setupLimit) throw Error();
      const data = await selectedFile.arrayBuffer();
      if (issued === generation && live()) inspect(new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(data));
    } catch {
      if (issued === generation && live()) status.textContent = "Could not open the setup file. Choose a text file up to 32 bytes.";
    }
  }
  function save(next: ViewLayout, reverting: boolean) {
    if (!before || !live()) return;
    const previous = before;
    if (!current().save(next)) {
      status.textContent = "Could not save these choices. Check storage or reopen Settings.";
      return;
    }
    before = next;
    undo = reverting ? undefined : previous;
    get("review").hidden = true;
    button("undo").hidden = reverting;
    status.textContent = reverting ? "Previous choices restored." : "Selected choices saved for this profile on this device.";
    refresh(previous.simple !== next.simple);
    button(reverting ? "cancel" : "undo").focus();
  }
  function click(event: MouseEvent) {
    const target = (event.target as HTMLElement).closest<HTMLButtonElement>("button");
    if (!target || target.disabled || target.closest("[hidden]") || !page.isConnected || document.hidden) return;
    if (target !== open && !panel.contains(target)) return;
    if (target === button("cancel") || (target === open && !panel.hidden)) {
      close();
      open.focus();
      return;
    }
    if (target === open) {
      if (!current().current()) return;
      before = current().value;
      tv = document.documentElement.classList.contains("tv");
      panel.hidden = false;
      open.setAttribute("aria-expanded", "true");
      button("export").focus();
      return;
    }
    if (!before || !live()) { close(); return; }
    const group = setupGroups.find(item => item === target.dataset.setupGroup);
    if (group) {
      if (selected.has(group)) selected.delete(group);
      else selected.add(group);
      target.setAttribute("aria-pressed", String(selected.has(group)));
      target.classList.toggle("selected", selected.has(group));
      button("apply").disabled = button("create").disabled = !selected.size;
      status.textContent = selected.size + " selected";
      return;
    }
    switch (target.dataset.setup) {
      case "export": return review();
      case "preview": return inspect(field.value);
      case "reset": return review({ choices: defaultViewLayout, skipped: [] }, true);
      case "file": return file.click();
      case "create": {
        const code = setupCode(before, selected, tv);
        if (!code) return;
        get("review").hidden = true;
        get("result").hidden = false;
        output.textContent = code;
        status.textContent = "Code ready.";
        button("download").focus();
        return;
      }
      case "download": {
        const code = setupCode(before, selected, tv);
        if (!code || code !== output.textContent) return;
        try {
          const link = document.createElement("a");
          link.href = URL.createObjectURL(new Blob([code], { type: "text/plain" }));
          link.download = "VortX-setup.txt";
          try { link.click(); } finally { setTimeout(() => URL.revokeObjectURL(link.href), 1000); }
        } catch { status.textContent = "File saving is unavailable. Copy the code instead."; }
        return;
      }
      case "apply": if (preview && selected.size) save(mergeSetup(before, preview, selected), false); return;
      case "undo": if (undo) save(undo, true); return;
    }
  }
  function key(event: KeyboardEvent) {
    if (open !== event.target && !panel.contains(event.target as Node)) return;
    blockHeldActivation(event);
    if (!panel.hidden && event.key === "Escape" && !event.isComposing) {
      event.preventDefault();
      event.stopPropagation();
      if (!event.repeat) { close(); open.focus(); }
    }
  }
  function edit() { generation++; status.textContent = ""; }
  page.addEventListener("click", click);
  page.addEventListener("keydown", key);
  field.addEventListener("input", edit);
  file.addEventListener("change", readFile);
  return {
    close,
    retire() { close(); open.closest<HTMLElement>(".settings-row")!.hidden = true; },
    dispose() {
      close();
      page.removeEventListener("click", click);
      page.removeEventListener("keydown", key);
      field.removeEventListener("input", edit);
      file.removeEventListener("change", readFile);
    },
  };
}
