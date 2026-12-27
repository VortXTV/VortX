import type { Settings } from "../lib/settings";
import { STYLE, TINTS, readTints } from "../lib/sourceBadgeSettings";
import { badgeByteLimit, badgeOrder, presetBadgePack, reviewBadgePack, type BadgePack } from "../lib/sourceBadgePack";
import { readBadgeLink } from "../lib/sourceBadgeImport";
import { sourceBadgeData, sourceBadgeSummary, type badgePackEditor } from "../lib/sourceBadges";
import { rowFacts, rowViewerLanguage } from "../lib/streamRanking";
import { markFocus, restoreFocus } from "../lib/focusKeep";

const labels = sourceBadgeData.userVisibleText.colours.categories;
const styles = sourceBadgeData.userVisibleText.settings.badgeStyleValues;
const samples = [
  ["4K remux", "Journey.2160p.BluRay.Remux.DV.TrueHD.Atmos.7.1.HEVC.English.French.48GB.mkv"],
  ["Web release", "Journey.S01E03.1080p.WEB-DL.HDR10.DD+.5.1.H264.English.2.4GB.mkv"],
  ["Less detail", "Journey.720p.mkv"],
];
type Editor = NonNullable<ReturnType<typeof badgePackEditor>>;
type Preview = { open: boolean; filename: string; current: () => boolean };

export const badgeEditorButton = '<button class="chip" data-action="badge-layout" aria-expanded="false" aria-controls="badge-layout">Edit badges</button>';
export const badgeEditorPanel = `
  <div id="badge-layout" class="sb-editor" data-badge-editor hidden>
    <div class="sb-editor-preview">
      <h3>Live preview</h3>
      <div class="sb-style">${samples.map(([name], index) =>
        `<button class="chip" data-badge-op="sample" data-key="${index}">${name}</button>`).join("")}</div>
      <label>Try a filename
        <input data-badge-filename class="field" type="text" autocomplete="off" spellcheck="false" maxlength="512" />
      </label>
      <div class="sb-sample" data-badge-preview aria-live="polite"></div>
      <p class="settings-row-sub">This preview stays on this device. Direct and seeders appear only on lists that report them.</p>
    </div>
    <div class="sb-editor-body">
      <h3>Visible badges</h3>
      <div class="sb-style" role="group" aria-label="Badge presets">
        <button class="chip" data-badge-op="preset" data-key="all">All</button>
        <button class="chip" data-badge-op="preset" data-key="essentials">Essentials</button>
        <button class="chip" data-badge-op="preset" data-key="technical">Technical</button>
      </div>
      <p class="settings-row-sub">Move badges up or down to change their order. Warnings, provider and availability labels always stay visible.</p>
      <ol class="sb-editor-rows" data-badge-rows></ol>
      <div class="sb-style">
        <button class="chip" data-badge-op="reset">Reset to profile style</button>
        <button class="chip" data-badge-op="done">Done</button>
      </div>
    </div>
    <div class="sb-editor-transfer">
      <h3>Share or import a layout</h3>
      <p class="settings-row-sub">Layouts include the style, order, visibility and colours. No profile or source details are shared. Choose a JSON file up to 64 KB, paste the text or load a public HTTPS link.</p>
      <div class="sb-style">
        <button class="chip" data-badge-op="export">Show JSON</button>
        <button class="chip" data-badge-op="copy">Copy JSON</button>
        <button class="chip" data-badge-op="download">Download JSON</button>
        <button class="chip" data-badge-op="file">Choose file</button>
        <input type="file" hidden accept=".json,application/json" data-badge-file aria-label="Badge layout file">
      </div>
      <label>Layout JSON
        <textarea class="field" rows="3" tabindex="0" data-badge-json maxlength="65537" spellcheck="false" autocomplete="off"></textarea>
      </label>
      <div class="sb-style"><button class="chip" data-badge-op="review">Preview import</button></div>
      <label>Public JSON link
        <input type="url" class="field" data-badge-link maxlength="2048" spellcheck="false" autocomplete="off" placeholder="https://example.org/badges.json">
      </label>
      <div class="sb-style"><button class="chip" data-badge-op="load">Load preview</button></div>
      <div id="badge-import-review" data-badge-review hidden></div>
      <div class="sb-style">
        <button class="chip selected" hidden data-badge-op="apply" aria-describedby="badge-import-review">Replace my layout</button>
        <button class="chip" hidden data-badge-op="cancel">Cancel</button>
      </div>
    </div>
    <p class="settings-row-sub" data-badge-status role="status"></p>
  </div>`;

function rows(pack: BadgePack): string {
  return pack.order.map((key, index) => {
    const label = labels[key], visible = !pack.hidden.includes(key);
    return `<li>
      <span>${index + 1}. ${label}</span>
      <div class="sb-style">
        <button class="chip${visible ? " selected" : ""}" data-action="badge-layout" data-badge-op="visibility" data-key="${key}"
          aria-label="Show ${label}" aria-pressed="${visible}">${visible ? "Shown" : "Hidden"}</button>
        <button class="chip" data-action="badge-layout" data-badge-op="up" data-key="${key}" aria-label="Move ${label} up"${index === 0 ? " disabled" : ""}>↑</button>
        <button class="chip" data-action="badge-layout" data-badge-op="down" data-key="${key}" aria-label="Move ${label} down"${index === pack.order.length - 1 ? " disabled" : ""}>↓</button>
      </div>
    </li>`;
  }).join("");
}

export function wireBadgeEditor(host: HTMLElement, editor: Editor | null, s: Settings,
  previous: Preview | undefined, rerender: () => void) {
  const panel = host.querySelector<HTMLElement>("[data-badge-editor]")!;
  if (!panel || !editor) return;
  const opener = host.querySelector<HTMLButtonElement>('[data-action="badge-layout"]')!;
  const filename = panel.querySelector<HTMLInputElement>("[data-badge-filename]")!;
  const list = panel.querySelector<HTMLElement>("[data-badge-rows]")!;
  const styleScope = host.querySelector('[data-action="badge-style"]')?.closest(".settings-row")?.querySelector(".settings-scope");
  const localScope = opener.closest(".settings-row")?.querySelector(".settings-scope");
  const preview = panel.querySelector<HTMLElement>("[data-badge-preview]")!;
  const json = panel.querySelector<HTMLTextAreaElement>("[data-badge-json]")!;
  const file = panel.querySelector<HTMLInputElement>("[data-badge-file]")!;
  const link = panel.querySelector<HTMLInputElement>("[data-badge-link]")!;
  const review = panel.querySelector<HTMLElement>("[data-badge-review]")!;
  const status = panel.querySelector<HTMLElement>("[data-badge-status]")!;
  const button = (op: string) => panel.querySelector<HTMLButtonElement>(`[data-badge-op="${op}"]`)!;
  const apply = button("apply"), cancel = button("cancel");
  let saved = editor.pack();
  const inherited: BadgePack = { version: 1, style: s[STYLE], tints: readTints(s[TINTS]), order: [...badgeOrder], hidden: [] };
  let pack = saved ?? inherited;
  let draft: ReturnType<typeof reviewBadgePack> = null;
  let loading: AbortController | undefined;
  let disposed = false;
  const clear = () => {
    loading?.abort();
    loading = undefined;
    draft = null;
    review.innerHTML = "";
    review.hidden = apply.hidden = cancel.hidden = true;
    status.textContent = "";
  };
  const dispose = () => {
    disposed = true;
    clear();
    filename.value = file.value = link.value = json.value = "";
  };
  function current() {
    if (disposed || !panel.isConnected) return false;
    if (editor?.current()) return true;
    dispose();
    const group = panel.closest<HTMLElement>("[data-badge-preferences]");
    if (group) group.textContent = "Reopen Settings to see your badges.";
    return false;
  }
  function expand(open: boolean) {
    panel.hidden = !open;
    opener.setAttribute("aria-expanded", String(open));
    opener.textContent = open ? "Close editor" : "Edit badges";
    if (!open) {
      clear();
      file.value = link.value = json.value = "";
      opener.focus();
    }
  }
  function drawPreview() {
    const facts = rowFacts({ name: filename.value.slice(0, 512) }, rowViewerLanguage(s.audioLang), "live");
    preview.innerHTML = sourceBadgeSummary(s, facts, pack.style, pack);
    if (!draft) return;
    const next = draft.pack;
    const visible = next.order.filter(key => !next.hidden.includes(key)).map(key => labels[key]);
    const custom = next.order.filter(key => next.tints[key]).map(key => labels[key] + " " + next.tints[key]);
    review.innerHTML = `
      <h4>Import preview · ${styles[next.style]}</h4>
      ${draft.projected ? `<p>Mapped ${draft.projected} ${draft.projected === 1 ? "category" : "categories"} by name. The first matching filter sets visibility and colour for its category. Unmatched categories stay visible. Custom patterns and artwork are ignored.</p>` : ""}
      <div class="sb-sample">${sourceBadgeSummary(s, facts, next.style, next)}</div>
      <p>Shown in order · ${visible.join(", ") || "None"}</p>
      <p>Hidden · ${next.hidden.map(key => labels[key]).join(", ") || "None"}</p>
      <p>Custom colours · ${custom.join(", ") || "None"}</p>
      <p>Replacing your layout changes only this profile on this device.</p>`;
  }
  function draw() {
    const focused = markFocus(list);
    list.innerHTML = rows(pack);
    restoreFocus(list, focused);
    button("reset").disabled = !saved;
    if (saved && styleScope && localScope) styleScope.textContent = localScope.textContent;
    for (const preset of ["all", "essentials", "technical"] as const) {
      const choice = presetBadgePack(pack, preset);
      const selected = choice.order.every((key,i) => key === pack.order[i]) &&
        choice.hidden.length === pack.hidden.length && choice.hidden.every(key => pack.hidden.includes(key));
      const node = panel.querySelector<HTMLElement>(`[data-badge-op="preset"][data-key="${preset}"]`)!;
      node.classList.toggle("selected", selected);
      node.setAttribute("aria-pressed", String(selected));
    }
    drawPreview();
  }
  function save(next: BadgePack | null, updateLook = false) {
    if (!current()) return;
    if (!editor!.save(next)) {
      if (current()) {
        expand(true);
        status.textContent = "Could not save badges. Check browser storage and try again.";
        status.tabIndex = -1;
        status.focus();
      }
      return;
    }
    clear();
    saved = editor!.pack();
    pack = saved ?? inherited;
    if (updateLook) {
      rerender();
      return editor!.current();
    }
    draw();
    status.textContent = "Badge layout saved for this profile on this device.";
  }
  function inspect(raw: string) {
    clear();
    draft = reviewBadgePack(raw);
    if (!draft) {
      status.textContent = "Invalid or unsupported layout. Choose a JSON badge pack up to 64 KB.";
      return;
    }
    review.hidden = apply.hidden = cancel.hidden = false;
    drawPreview();
    status.textContent = "Preview ready. Your layout is unchanged.";
    cancel.focus();
  }
  async function read(picked?: File) {
    clear();
    const controller = loading = new AbortController();
    cancel.hidden = false;
    status.textContent = "Reading layout…";
    try {
      if (picked && picked.size > badgeByteLimit) throw new Error();
      const raw = picked ? new TextDecoder("utf-8", { fatal:true }).decode(await picked.arrayBuffer())
        : await readBadgeLink(link.value.trim(), controller.signal);
      if (!controller.signal.aborted && current()) inspect(raw);
    } catch {
      if (controller.signal.aborted || !current()) return;
      clear();
      status.textContent = picked ? "Choose a UTF-8 JSON file up to 64 KB."
        : "Could not read that link. Use a public HTTPS .json file up to 64 KB or paste the text.";
    }
  }
  async function share(op: string) {
    clear();
    const raw = json.value = JSON.stringify(pack, null, 2);
    try {
      if (op === "download") {
        const a = document.createElement("a");
        a.href = URL.createObjectURL(new Blob([raw], { type: "application/json" }));
        a.download = "vortx-source-badges.json";
        try { a.click(); } finally { setTimeout(() => URL.revokeObjectURL(a.href), 1000); }
        return;
      }
      if (op === "copy") {
        await navigator.clipboard.writeText(raw);
        if (current() && json.value === raw) status.textContent = "Layout copied.";
        return;
      }
    } catch {
      if (!current() || json.value !== raw) return;
      status.textContent = "Copy the selected layout text to share it.";
    }
    json.focus();
    json.select?.();
  }
  opener.addEventListener("click", () => { if (current()) expand(!!panel.hidden); });
  panel.addEventListener("keydown", event => {
    if (event.isComposing) return;
    if (event.key === "Escape") {
      event.preventDefault();
      event.stopPropagation();
      if (draft || loading) { clear(); button("review").focus(); }
      else expand(false);
    } else if (event.repeat && (event.key === "Enter" || event.key === " ") &&
        (event.target as HTMLElement).closest("button")) event.preventDefault();
  });
  file.addEventListener("change", () => {
    if (!current()) return;
    const picked = file.files?.[0];
    file.value = "";
    if (picked) void read(picked);
  });
  for (const field of [json, link]) field.addEventListener("input", clear);
  filename.addEventListener("input", () => { if (current()) drawPreview(); });
  panel.addEventListener("click", event => {
    const node = (event.target as HTMLElement).closest<HTMLButtonElement>("[data-badge-op]");
    if (!node || node.disabled || panel.hidden || !current()) return;
    event.stopPropagation();
    const { badgeOp: op, key } = node.dataset;
    switch (op) {
      case "done": return expand(false);
      case "reset":
        if (save(null, true)) host.querySelector<HTMLElement>('[data-action="badge-layout"]')?.focus();
        return;
      case "sample":
        filename.value = samples[Number(key)][1];
        return drawPreview();
      case "preset":
        if (key === "all" || key === "essentials" || key === "technical") save(presetBadgePack(pack,key));
        return;
      case "file": clear(); file.click(); return;
      case "load": void read(); return;
      case "review": return inspect(json.value);
      case "cancel": clear(); button("review").focus(); return;
      case "apply":
        if (draft && save(draft.pack, true)) {
          const notice = host.querySelector<HTMLElement>("[data-badge-status]");
          if (notice) notice.textContent = "Layout imported for this profile on this device.";
          host.querySelector<HTMLElement>('[data-badge-op="review"]')?.focus();
        }
        return;
      case "copy": case "export": case "download": void share(op); return;
    }
    const id = pack.order.find(id => id === key);
    if (!id) return;
    if (op === "visibility") {
      const hidden = pack.hidden.includes(id) ? pack.hidden.filter(key => key !== id) : [...pack.hidden,id];
      save({ ...pack, hidden });
    } else if (op === "up" || op === "down") {
      const order = pack.order.slice(), from = order.indexOf(id), to = from + (op === "up" ? -1 : 1);
      if (!order[to]) return;
      [order[from], order[to]] = [order[to], order[from]];
      save({ ...pack, order });
      (document.activeElement as HTMLElement)?.scrollIntoView?.({ block:"nearest" });
    }
  });
  if (!previous?.current()) previous = undefined;
  filename.value = previous?.filename ?? samples[0][1];
  if (current()) {
    if (previous?.open) expand(true);
    draw();
  }
  return {
    current, dispose,
    snapshot: () => current() ? { open: !panel.hidden, filename: filename.value, current: editor.current } : undefined,
    local: () => saved,
    change: (next: BadgePack) => save(next, true),
  };
}
