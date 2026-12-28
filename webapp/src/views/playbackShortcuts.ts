import { escapeHtml } from "../lib/dom";
import { controllerSettingDescription, type GlyphFamily } from "../lib/gamepad";
import {
  actionLabel, conflicts, shortcutKeys, shortcutRecord, type Assignment, type Assignments, type PlayerMode, type ShortcutAction,
} from "../lib/playbackShortcuts";
import type { viewerLocal } from "../lib/viewerLocal";
import { blockHeldActivation } from "./sourceBadgeControls";

const button = (attributes: string, text: string) =>
  `<button type="button" class="chip" ${attributes}>${escapeHtml(text)}</button>`;
const op = (name: string, text: string, disabled = false) =>
  button(`data-shortcut-op="${name}"${disabled ? " disabled" : ""}`, text);
const lengths = { short: "Short press", long: "Long press" };

export function wireShortcutEditor(host: HTMLElement, viewer: ReturnType<typeof viewerLocal>, desktop: boolean,
  family: () => GlyphFamily | null, controllerEnabled: boolean) {
  const main = host.querySelector<HTMLButtonElement>('[data-action="playback-shortcuts"]');
  const native = host.querySelector<HTMLButtonElement>('[data-action="native-shortcuts"]');
  const panel = host.querySelector<HTMLElement>("#playback-shortcuts");
  if (!main || !native || !panel) return;
  const tv = document.documentElement.classList.contains("tv");
  const gamepad = typeof navigator !== "undefined" && typeof navigator.getGamepads === "function";
  native.hidden = !desktop;
  main.disabled = native.disabled = !viewer?.current();
  if (!viewer || main.disabled) return;

  const primaryMode = tv ? "tv" : "web";
  const describeController = () => {
    const sub = host.querySelector('[data-action="toggle-controller"]')?.closest(".settings-row")?.querySelector(".settings-row-sub");
    if (!sub) return;
    const custom = Object.keys(shortcutRecord(viewer, primaryMode)?.saved ?? {}).some(id => id.startsWith("pad-"));
    sub.textContent = custom ? "The D-pad or left stick moves focus. Choose and Back keep their usual functions. See Playback shortcuts for your custom buttons."
      : controllerSettingDescription(family());
  };
  describeController();
  let invoker = main;
  let mode: PlayerMode = primaryMode;
  let record: ReturnType<typeof shortcutRecord>;
  let draft: Assignments = {};
  let pad = false;
  let picking: { id: string; length: keyof Assignment } | undefined;
  const status = (text: string) => { panel.querySelector('[role="status"]')!.textContent = text; };
  const focus = (selector: string) => panel.querySelector<HTMLButtonElement>(selector)?.focus();
  const inputs = () => shortcutKeys(mode, family());
  const edited = () => !!record && JSON.stringify(record.saved) !== JSON.stringify(draft);
  const pair = ({ id, stock }: { id: string; stock: ShortcutAction }): Assignment =>
    draft[id] ?? { short: stock, long: "none" };
  const close = () => {
    panel.hidden = true;
    panel.textContent = "";
    record = null;
    draft = {};
    picking = undefined;
    invoker.setAttribute("aria-expanded", "false");
    invoker.focus();
  };

  function render(note = "", restore?: string) {
    const keys = inputs();
    const selected = picking;
    const input = keys.find(item => item.id === selected?.id);
    const title = mode === "native" ? "Native player shortcuts" : "Playback shortcuts";
    const label = pad ? "Game controller" : tv ? "Remote" : "Keyboard";
    if (input && selected) {
      const current = pair(input)[selected.length];
      const choices = [...input.actions, "none" as const].map(action => {
        const stock = selected.length === "short" ? input.stock : "none";
        return button(`data-shortcut-choice="${action}" aria-pressed="${action === current}"`,
          actionLabel(mode, action) + (stock === action ? " · Default" : ""));
      });
      panel!.innerHTML = `<div class="pa-row"><strong>${escapeHtml(input.label)} · ${lengths[selected.length]}</strong>${op("back", "Back")}</div>
        <p>Choose one action. Some actions depend on the title or source.</p>
        <div class="pa-row"><div>${choices.join("")}</div></div><p role="status"></p>`;
      focus('[data-shortcut-choice][aria-pressed="true"]');
      return;
    }
    const conflict = keys.find(input => conflicts(pair(input)));
    const dirty = edited();
    const device = (name: string, text: string) => button(`data-shortcut-device="${name}" aria-pressed="${pad === (name === "pad")}"`, text);
    const rows = keys.filter(input => input.pad === pad).map(input => {
      const value = pair(input);
      const warning = conflicts(value) ? "shortcut-warning-" + input.id : "";
      const control = (length: keyof Assignment) => {
        const caption = lengths[length] + " · " + actionLabel(mode, value[length]);
        const describe = warning ? ` aria-describedby="${warning}"` : "";
        return button(`data-shortcut="${input.id}" data-press="${length}" aria-label="${escapeHtml(input.label + " · " + caption)}"${describe}`, caption);
      };
      return `<div class="pa-row" role="group" aria-label="${escapeHtml(input.label)}">
        <strong>${escapeHtml(input.label)}${draft[input.id] ? " · Custom" : ""}</strong><div>${control("short")}${control("long")}</div>
        ${warning ? `<p id="${warning}">Choose different actions for the two presses.</p>` : ""}</div>`;
    });
    panel!.innerHTML = `<div class="pa-row"><strong>${title}</strong><div>${op("back", "Close")}${op("save", "Save", !dirty || !!conflict)}
      ${op("revert", "Revert", !dirty)}${op("reset", "Reset all", !Object.keys(draft).length)}</div></div>
      <p>Edits apply to this profile on this device after you save. Reset all restores this player’s defaults. Close discards unsaved edits.</p>
      <div class="pa-row">${gamepad ? `<div>${device("keys", tv ? "Remote" : "Keyboard")}${device("pad", "Game controller")}</div>` : `<strong>${label}</strong>`}</div>
      <p>${pad ? controllerEnabled ? "Choose, Back and navigation stay available." : "Turn on Game controller to use these shortcuts."
        : tv ? "Directions work on the picture. OK, Back and menu navigation keep their usual functions." : "Use shortcuts on the picture, outside menus and text fields."}
        Hold for half a second for the long press. Edited keys act once. Some actions depend on the title or source.</p>
      <p role="status" aria-atomic="true"></p>${rows.join("")}`;
    status(conflict ? `${conflict.label} needs different short and long actions. Change one or choose No action.` : note);
    focus(restore ?? '[data-shortcut-op="back"]');
  }

  function leaveChoice(message?: string) {
    const chosen = picking!;
    picking = undefined;
    render(message, `[data-shortcut="${chosen.id}"][data-press="${chosen.length}"]`);
  }
  for (const opener of [main, native]) {
    opener.addEventListener("keydown", blockHeldActivation);
    opener.addEventListener("click", () => {
      if (!opener.isConnected || opener.disabled || opener.closest("[hidden]") || document.hidden || !viewer.current()) return;
      if (!panel.hidden && invoker === opener) return close();
      if (!panel.hidden && edited()) {
        status("Save, revert or close your draft before switching players.");
        return focus('[data-shortcut-op="back"]');
      }
      invoker.setAttribute("aria-expanded", "false");
      invoker = opener;
      mode = opener === native ? "native" : primaryMode;
      record = shortcutRecord(viewer, mode);
      draft = { ...record?.saved };
      pad = false;
      picking = undefined;
      invoker.setAttribute("aria-expanded", "true");
      panel.hidden = false;
      if (record) render();
      else {
        panel.innerHTML = `<div class="pa-row">${op("back", "Close")}</div><p role="status">Could not load shortcuts. Check this profile and browser storage.</p>`;
        focus("button");
      }
    });
  }
  panel.addEventListener("keydown", event => {
    blockHeldActivation(event);
    if (event.key !== "Escape" || event.isComposing || event.keyCode === 229) return;
    event.preventDefault();
    event.stopPropagation();
    if (!event.repeat) picking ? leaveChoice() : close();
  });
  panel.addEventListener("click", event => {
    const hit = (event.target as HTMLElement).closest<HTMLButtonElement>("button");
    if (!hit || !panel.isConnected || !panel.contains(hit) || hit.disabled || panel.closest("[hidden]") || document.hidden) return;
    const { shortcutOp: command, shortcutDevice: device, shortcut, press, shortcutChoice } = hit.dataset;
    if (command === "back") return picking ? leaveChoice() : close();
    if (!record || !viewer.current()) return status("Reopen Settings for the current profile.");
    if (device) {
      pad = device === "pad";
      return render("", `[data-shortcut-device="${device}"]`);
    }
    if (shortcut && (press === "short" || press === "long")) {
      picking = { id: shortcut, length: press };
      return render();
    }
    if (picking && shortcutChoice) {
      const input = inputs().find(item => item.id === picking!.id)!;
      const action = shortcutChoice as ShortcutAction;
      if (action !== "none" && !input.actions.includes(action)) return;
      const value = { ...pair(input), [picking.length]: action };
      if (value.short === input.stock && value.long === "none") delete draft[input.id];
      else draft[input.id] = value;
      return leaveChoice(`${input.label} · ${lengths[picking.length]} · ${actionLabel(mode, action)}`);
    }
    if (command === "reset") {
      draft = {};
      return render("Defaults selected. Save to apply or Revert to keep your shortcuts.", '[data-shortcut-op="back"]');
    }
    if (command === "revert") {
      draft = { ...record.saved };
      return render("Unsaved edits discarded.");
    }
    if (command !== "save" || Object.values(draft).some(conflicts)) return;
    const result = record.save(draft);
    if (result !== "saved") return status(result === "changed" ? "Shortcuts changed. Close and reopen to load them."
      : "Could not save shortcuts. Check this profile and browser storage.");
    record.saved = { ...draft };
    describeController();
    render("Shortcuts saved for this profile.");
  });
}
