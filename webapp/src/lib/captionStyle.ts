import { escapeHtml } from "./dom";
import { viewerLocal } from "./viewerLocal";
import { onSessionAuthority } from "./vault";
import { captionPresets, presetLimit } from "./captionPresets";
import { canChooseCaptionFont, captionFont, chooseCaptionFont, clearCaptionFont } from "./captionFont";
import { canGesture, canPinch, previewGestures } from "./captionGestures";
import { getSettings, updateSettings, canonSubScale, canonSubFont, canonSubEdge, canonSubBrightness, canonSubColor,
  subtitlePaint, SUB_COLORS, SUB_STEP, type SubtitleLook } from "./settings";

// These additions and the two snapshots belong to this viewer on this device. Neither the account
// settings nor the portable backup knows this vocabulary.
const choices = {
  position: { auto: "Original", top: "Top", raised: "Raised", bottom: "Bottom" },
  ground: { black: "Black", navy: "Navy", charcoal: "Charcoal", plum: "Plum" },
  bold: { off: "Regular", on: "Bold" },
  outline: { auto: "Auto", none: "None", thin: "Thin", thick: "Thick", shadow: "Shadow" },
  opacity: { "50": "50%", "75": "75%", "100": "100%" },
  backing: { auto: "Auto", "0": "0%", "25": "25%", "50": "50%", "75": "75%", "100": "100%" },
} as const;
const backgrounds = { black: "0, 0, 0", navy: "16, 33, 61", charcoal: "48, 52, 59", plum: "65, 40, 68" };
type Position = keyof typeof choices.position;
type Extra = { -readonly [K in keyof typeof choices]: keyof typeof choices[K] } & { portrait: Position };
const defaults: Extra = { position: "auto", portrait: "auto", ground: "black", bold: "off", outline: "auto", opacity: "100", backing: "auto" };
const titles = { position: "Caption position", ground: "Background colour", bold: "Bold text", outline: "Outline", opacity: "Text opacity", backing: "Background opacity" };
type Local = Extra & Partial<SubtitleLook>;
export type CaptionLook = Extra & SubtitleLook;
type RecordV1 = { drag?: boolean; pinch?: boolean; current: Local; slots: [CaptionLook | null, CaptionLook | null] };
const empty = (): RecordV1 => ({ current: { ...defaults }, slots: [null, null] });

const has = (o: object, key: string) => Object.prototype.hasOwnProperty.call(o, key);
const validBase = { subtitleFont: canonSubFont, subtitleEdge: canonSubEdge, subBrightness: canonSubBrightness,
  subtitleColor: canonSubColor, subtitleScale: (n: unknown) => typeof n === "number" && Number.isFinite(n) ? canonSubScale(n) : undefined };
function valid(value: unknown, full: boolean): boolean {
  if (!value || typeof value !== "object" || Array.isArray(value)) return false;
  const item = value as Record<string, unknown>;
  return Object.keys(item).every(k => has(defaults, k) || has(validBase, k)) &&
    Object.entries(choices).every(([k, options]) => (k === "ground" && !has(item, k)) ||
      (typeof item[k] === "string" && has(options, item[k]))) &&
    (!has(item, "portrait") || (typeof item.portrait === "string" && has(choices.position, item.portrait))) &&
    Object.entries(validBase).every(([k, check]) => (!full && !has(item, k)) || (item[k] !== undefined && check(item[k]) === item[k]));
}

function read(key: string): RecordV1 | null {
  try {
    const raw = localStorage.getItem(key);
    if (raw === null) return empty();
    if (raw.length > 4096) return null;
    const record = JSON.parse(raw);
    if (!valid(record?.current, false) || !Array.isArray(record.slots) || record.slots.length !== 2 ||
        !record.slots.every((s: unknown) => s === null || valid(s, true)) ||
        !["drag", "pinch"].every(key => !has(record, key) || typeof record[key] === "boolean")) return null;
    // Before rotation-specific settings, both orientations shared a single position.
    for (const style of [record.current, ...record.slots]) if (style) {
      style.portrait ??= style.position;
      style.ground ??= "black";
    }
    return record;
  } catch { return null; }
}

export function portraitBox(box?: HTMLElement) {
  return box?.clientHeight && box.clientWidth ? box.clientHeight > box.clientWidth :
    typeof window !== "undefined" && window.innerHeight > window.innerWidth;
}

export function captionEditor() {
  const viewer = viewerLocal("caption-style");
  let record = viewer ? read(viewer.key) : null;
  let message = "", portrait = portraitBox();
  let library: ReturnType<typeof captionPresets> | undefined;
  function presets() {
    if (!current()) return;
    if (!library) {
      const owner = viewerLocal("caption-presets");
      if (!owner || owner.id !== viewer?.id || owner.binding !== viewer.binding || !current()) return;
      library = captionPresets(owner, valid);
    }
    return current() ? library.state() : undefined;
  }
  const current = () => !!viewer?.current();
  const look = (): CaptionLook => {
    const { subtitleScale, subtitleFont, subtitleColor, subtitleEdge, subBrightness } = getSettings();
    return { subtitleScale, subtitleFont, subtitleColor, subtitleEdge, subBrightness, ...defaults,
      ...(current() ? record?.current : {}) };
  };
  function write(next: RecordV1, success = ""): boolean {
    message = "Could not save this style on this device.";
    if (!viewer?.current()) return false;
    try {
      const text = JSON.stringify(next);
      localStorage.setItem(viewer.key, text);
      if (localStorage.getItem(viewer.key) !== text || !viewer.current()) return false;
      record = next;
      message = success;
      return true;
    } catch { return false; }
  }
  function edit(value: string, typed = ""): string | undefined {
    if (!viewer?.current()) return;
    message = "";
    if (value.startsWith("preset:")) {
      if (!presets()) return;
      return library?.edit(value, typed, look, style => {
        const next = read(viewer.key);
        if (!next) { message = "Could not save this style on this device."; return false; }
        next.current = { ...defaults, ...style, portrait: style.portrait ?? style.position };
        return write(next, "Preset applied on this device.");
      });
    }
    library?.clear();
    if (value === "orientation:portrait" || value === "orientation:landscape") {
      portrait = value === "orientation:portrait";
      return;
    }
    if (value === "font:remove") { clearCaptionFont(); return "font:choose"; }
    const next = read(viewer.key);
    if (!next) { message = "Could not save this style on this device."; return; }
    if (value === "reset") {
      next.current = { ...defaults };
      next.drag = next.pinch = false;
      if (write(next, "Using your usual subtitle settings.")) clearCaptionFont();
    } else if (/^(drag|pinch):(locked|unlocked)$/.test(value)) {
      next[value.startsWith("drag") ? "drag" : "pinch"] = value.endsWith(":unlocked");
      write(next);
    } else if (value.startsWith("foreground:")) {
      const colour = canonSubColor(value.slice(11));
      if (colour) { next.current.subtitleColor = colour; write(next); }
    } else if (/^(save|load):[12]$/.test(value)) {
      const index = value.endsWith("1") ? 0 : 1;
      if (value.startsWith("save:")) {
        next.slots[index] = look();
        write(next, `Style ${index + 1} saved.`);
      } else if (next.slots[index]) {
        next.current = { ...next.slots[index] };
        write(next, `Style ${index + 1} applied on this device.`);
      }
    } else {
      const [key, option, ...other] = value.split(":");
      if (other.length || !has(choices, key) || !has(choices[key as keyof typeof choices], option)) return;
      next.current = { ...next.current, [key === "position" && portrait ? "portrait" : key]: option };
      if (key === "ground" && (next.current.backing === "0" ||
          (next.current.backing === "auto" && look().subtitleEdge === "outline"))) next.current.backing = "75";
      write(next);
    }
  }
  // An explicit change to an existing setting still follows its normal sync path. Release only that
  // part of a recalled look. The existing background presets also determine the outline and backing.
  function individual(patch: Partial<SubtitleLook>): void {
    if (!viewer?.current()) return;
    const next = read(viewer.key);
    if (next) {
      const prior = JSON.stringify(next.current);
      for (const key of Object.keys(patch) as (keyof SubtitleLook)[]) delete next.current[key];
      if (patch.subtitleEdge) { next.current.outline = "auto"; next.current.backing = "auto"; }
      if (prior !== JSON.stringify(next.current) && !write(next)) return;
    }
    if (!viewer.current()) return;
    message = "";
    library?.clear();
    if (patch.subtitleFont) clearCaptionFont();
    updateSettings(patch);
  }
  function refresh() {
    record = viewer?.current() ? read(viewer.key) : null;
    library?.refresh();
  }
  const preview = () => {
    const style = look();
    return portrait ? { ...style, position: style.portrait } : style;
  };
  const gestures = () => ({ drag: !!record?.drag, pinch: !!record?.pinch });
  function gesture(position?: Position, scale?: number) {
    if (!viewer?.current()) return;
    const next = read(viewer.key);
    if (!next || JSON.stringify(record) !== JSON.stringify(next)) return;
    if (position && next.drag) next.current[portrait ? "portrait" : "position"] = position;
    else if (scale && next.pinch) next.current.subtitleScale = canonSubScale(scale);
    else return;
    library?.clear();
    write(next);
  }
  async function loadFont(file: File, mounted: () => boolean) {
    const result = await chooseCaptionFont(file, current, mounted, onSessionAuthority);
    if (!result || !current() || !mounted()) return false;
    library?.clear();
    message = result;
    return true;
  }
  return { current, look, preview, presets, loadFont, gestures, gesture, edit, individual, refresh,
    isPortrait: () => portrait, orient(value: boolean) { portrait = value; },
    saved: (slot: number) => current() && !!record?.slots[slot], message: () => message };
}

export function paint(look: CaptionLook) {
  const vars = { ...subtitlePaint(look), "--sub-weight": look.bold === "on" ? "700" : "400" };
  const font = captionFont();
  if (font) vars["--sub-font"] = font + ", " + vars["--sub-font"];
  if (look.opacity !== "100") {
    const rgb = parseInt(vars["--sub-color"].slice(1), 16);
    vars["--sub-color"] = `rgba(${rgb >> 16}, ${(rgb >> 8) & 255}, ${rgb & 255}, ${Number(look.opacity) / 100})`;
  }
  const opacity = look.backing !== "auto" ? Number(look.backing) : look.subtitleEdge === "box" ? 100 :
    look.subtitleEdge === "shaded" ? 50 : 0;
  if (opacity || look.backing !== "auto") vars["--sub-bg"] = `rgba(${backgrounds[look.ground]}, ${opacity / 100})`;
  if (look.outline === "shadow") vars["--sub-shadow"] = "0 2px 4px #000, 0 0 2px #000";
  else if (look.outline !== "auto") {
    const w = look.outline === "thick" ? 2 : 1;
    vars["--sub-shadow"] = look.outline === "none" ? "none" :
      [[-w,-w],[-w,w],[w,-w],[w,w],[0,w],[0,-w],[-w,0],[w,0]].map(([x,y]) => `${x}px ${y}px 0 #000`).join(", ");
  }
  return vars;
}

type Editor = ReturnType<typeof captionEditor>;
export function sample(look: CaptionLook): string {
  const css = Object.entries(paint(look)).map(([key,value]) => `${key}:${value}`).join(";");
  return `<div class="caption-sample" data-position="${look.position}" style="${escapeHtml(css)}" aria-label="Subtitle preview">
    <div><span>Look up.<br>Stars!</span></div></div>`;
}

type Row = (label: string, buttons: string) => string;
export function captionRows(editor: Editor, row: Row, placement = true, player = false): string {
  const look = editor.preview();
  const available = editor.current();
  const button = (value: string, label: string, active?: boolean, disabled = false, spoken = label) =>
    `<button type="button" class="chip${active ? " selected" : ""}" data-action="caption-style" data-value="${value}"` +
    ` aria-label="${escapeHtml(spoken)}"` +
    (player ? (active === undefined ? ' role="menuitem"' : ` role="menuitemradio" aria-checked="${active}"`) :
      (active === undefined ? "" : ` aria-pressed="${active}"`)) +
    `${disabled || !available ? " disabled" : ""}>${escapeHtml(label)}</button>`;
  const group = (label: string, body: string) => row(label, `<div class="caption-choices" role="group" aria-label="${label}">${body}</div>`);
  const fields = (Object.keys(choices) as (keyof typeof choices)[]).map(key => group(titles[key],
    Object.entries(choices[key]).map(([id, label]) => button(`${key}:${id}`, label, look[key] === id,
      key === "position" && id !== "auto" && !placement)).join(""))).join("");
  const direction = group("Preview and position",
    button("orientation:landscape", "Landscape", !editor.isPortrait()) + button("orientation:portrait", "Portrait", editor.isPortrait()));
  const locks = editor.gestures();
  const lock = (key: "drag" | "pinch", label: string) => group(label,
    button(key + ":locked", "Locked", !locks[key]) + button(key + ":unlocked", "Unlocked", locks[key]));
  const gestures = canGesture() && available ?
    (placement ? lock("drag", "Drag preview to move") : "") + (canPinch() ? lock("pinch", "Pinch preview to resize") : "") : "";
  const palette = player ? group("Text colour", Object.keys(SUB_COLORS).map(key =>
    button("foreground:" + key, key[0].toUpperCase() + key.slice(1), key === look.subtitleColor)).join("")) : "";
  const font = !player && available && canChooseCaptionFont() ? group("Local font",
    button("font:choose", captionFont() ? "Replace font" : "Choose font") +
    (captionFont() ? button("font:remove","Remove font") : "") +
    '<input type="file" data-caption-font hidden accept=".ttf,.otf">' +
    '<span class="caption-note">TTF or OTF up to 4 MB. Overrides all styles for this tab until you switch profiles or remove it. Files stay on your device.</span>') : "";
  const quick = [1,2].map(slot => group(`Style ${slot}`,
    button(`load:${slot}`, `Apply ${slot}`, undefined, !editor.saved(slot-1)) +
    button(`save:${slot}`, editor.saved(slot-1) ? `Replace ${slot}` : `Save ${slot}`))).join("");
  const presets = editor.presets();
  let named = "";
  if (presets) {
    const { rows, draft, disabled } = presets;
    const form = draft && (draft.action === "delete" ?
      button("preset:cancel", "Cancel") + button("preset:remove", "Confirm deletion") :
      `<input type="text" class="field" data-caption-name aria-label="Preset name, up to 40 characters" placeholder="Preset name"` +
      ` maxlength="512" autocomplete="off" spellcheck="false" enterkeyhint="done" dir="auto" value="${escapeHtml(draft.name)}">` +
      button("preset:confirm", draft.action === "rename" ? "Save name" : "Save") + button("preset:cancel", "Cancel"));
    if (!player) named = group(`Named presets · ${rows.length} of ${presetLimit}`,
      draft?.action === "new" ? form! : button("preset:new", "Save current style", undefined, disabled || rows.length >= presetLimit));
    named += rows.map(({name}, index) => {
      const command = (action: string, label: string, disabled = false) =>
        button(`preset:${action}:${index}`, label, undefined, disabled, label + " " + name);
      if (player) return group(`Preset ${index + 1}`, button(`preset:apply:${index}`, name, undefined, false, "Apply " + name));
      return group(`Preset ${index + 1}`, `<bdi data-caption-title>${escapeHtml(name)}</bdi>` +
        (draft?.index === index ? form : command("apply", "Apply") + command("rename", "Rename") +
          command("up", "Move up", !index) + command("down", "Move down", index === rows.length - 1) + command("delete", "Delete")));
    }).join("");
  }
  const status = available ? presets?.problem || editor.message() : "Profile unavailable. Reopen to edit styles.";
  return direction + palette + fields + gestures + font + quick + named + group("Reset style", button("reset", "Reset")) +
    `<p class="caption-note" role="status">${escapeHtml(status)}</p>`;
}

export function wireCaptionPreview(host: HTMLElement, editor: Editor, refresh: () => void, placement = true, live = () => true) {
  const preview = host.querySelector<HTMLElement>(".caption-sample");
  if (!preview || !editor.current()) return;
  const { drag, pinch } = editor.gestures();
  previewGestures(preview, drag, pinch, placement, editor.look().subtitleScale,
    scale => canonSubScale(Number((Math.round(scale / SUB_STEP) * SUB_STEP).toFixed(2))), (position, scale) => {
      if (!live() || !host.contains(preview) || preview.closest("[hidden]") || !editor.current()) return;
      editor.gesture(position, scale);
      refresh();
    });
  const picker = host.querySelector<HTMLInputElement>("[data-caption-font]");
  picker?.addEventListener("change", async () => {
    const file = picker.files?.[0];
    picker.value = "";
    if (!file || !editor.current()) return;
    const mounted = () => !document.hidden && picker.isConnected && host.contains(preview) && !preview.closest("[hidden]");
    if (await editor.loadFont(file, mounted)) {
      refresh();
      focusCaptionControl(host, "font:choose");
    }
  });
  host.querySelector<HTMLInputElement>("[data-caption-name]")?.addEventListener("keydown", event => {
    if (event.isComposing || (event.key !== "Escape" && event.key !== "Enter")) return;
    event.preventDefault();
    event.stopPropagation();
    if (!event.repeat) host.querySelector<HTMLButtonElement>(
      `[data-action="caption-style"][data-value="preset:${event.key === "Escape" ? "cancel" : "confirm"}"]`)?.click();
  });
}

export function focusCaptionControl(host: HTMLElement, value: string) {
  const node = host.querySelector<HTMLElement>(value === "name" ? "[data-caption-name]" :
    `[data-action="caption-style"][data-value="${value}"]`);
  if (node && !node.closest("[hidden], [disabled]")) node.focus();
}


// Remove typed names and accessible button labels even when playback covers Settings.
export function watchCaptionNames(host: HTMLElement, editor: Editor, removed: () => void) {
  if (!host.querySelector("[data-caption-name], [data-caption-title]")) return;
  const events = ["vortx:profile-changed", "vortx:addons-changed", "storage"];
  function check() {
    if (editor.presets()) return;
    host.querySelectorAll('[data-action="caption-style"][data-value^="preset:"]').forEach(button => {
      button.closest(".settings-row")?.remove();
    });
    removed();
  }
  const off = onSessionAuthority(check);
  for (const event of events) window.addEventListener(event, check);
  return () => {
    off();
    for (const event of events) window.removeEventListener(event, check);
  };
}
