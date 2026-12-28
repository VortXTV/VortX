import { escapeHtml } from "../lib/dom";
import { openProfileCopy, type CopyGroup } from "../lib/profileCopy";
import type { Addon } from "../lib/types";
import { onSessionAuthority, sessionOwner } from "../lib/vault";

const groups: [CopyGroup, string][] = [
  ["appearance", "Appearance"], ["layout", "Home layout"], ["catalogues", "Catalogue order and visibility"],
];

export const copyButton = `<button type="button" class="chip" data-copy-open aria-controls="profile-copy"
  aria-expanded="false" aria-describedby="profile-copy-status">Choose preferences</button>`;
export const copyPanel = `<div id="profile-copy" data-copy-panel class="profile-editor" hidden role="group" aria-labelledby="copy-heading"></div>
  <p id="profile-copy-status" data-copy-status class="settings-row-sub" role="status"></p>`;

export function wireProfileCopy(host: HTMLElement, id: string, addons: Addon[], refresh: () => void) {
  const trigger = host.querySelector<HTMLButtonElement>("[data-copy-open]");
  if (!trigger) return;
  const panel = host.querySelector<HTMLElement>("[data-copy-panel]")!;
  const status = host.querySelector<HTMLElement>("[data-copy-status]")!;
  const revision = sessionOwner().revision;
  const unavailable = "Copy unavailable. Check that you’re signed in with an unlocked adult profile and sync again.";
  const changed = "The profile or its preferences changed. Open a new preview and try again.";
  let draft: ReturnType<typeof openProfileCopy> = null;
  const events = ["storage", "vortx:profile-changed", "vortx:addons-changed", "vortx:account-sync-changed"];
  function close(message = "") {
    const restore = !message || panel.contains(document.activeElement) || panel.hidden;
    draft = null;
    panel.hidden = true;
    panel.innerHTML = "";
    status.textContent = message;
    trigger!.setAttribute("aria-expanded", "false");
    if (restore) trigger!.focus();
  }
  function check() {
    if (draft && !draft.current()) close(changed);
  }
  const unsubscribe = onSessionAuthority(check);
  for (const event of events) window.addEventListener(event, check);
  trigger.addEventListener("click", () => {
    if (!trigger.isConnected) return;
    if (draft) return close();
    draft = revision === sessionOwner().revision ? openProfileCopy(id, addons) : null;
    if (!draft) return close(unavailable);
    const { preview, sourceName } = draft;
    const selected = new Set<CopyGroup>();
    panel.innerHTML = `
      <div class="settings-row">
        <div class="settings-row-label">
          <strong id="copy-heading">Copy from ${escapeHtml(sourceName)}</strong>
          <span class="settings-row-sub">Choose what to use on this device. History, accounts, permissions and parental controls stay separate.</span>
        </div>
        <input class="field" data-copy-name aria-label="New profile name" placeholder="New profile" value="" maxlength="24" autocomplete="off" />
      </div>
      ${groups.map(([key, label]) => `<div class="settings-row">
        <div class="settings-row-label">
          <span>${label}</span>
          <span class="settings-row-sub" id="copy-${key}">${escapeHtml(preview[key] ?? "No compatible saved preferences")}${key === "catalogues" && preview[key] ? " · Installed public rows only. Folders become rows. Custom names and filters stay here." : ""}</span>
        </div>
        <button type="button" class="chip" data-copy-group="${key}" aria-pressed="false" aria-label="Copy ${label}" aria-describedby="copy-${key}"${preview[key] ? "" : " disabled"}>Select</button>
      </div>`).join("")}
      <div class="settings-actions">
        <button type="button" class="chip" data-copy-cancel>Cancel</button>
        <button type="button" class="chip selected" data-copy-create disabled>Create profile</button>
      </div>`;
    status.textContent = "";
    trigger.setAttribute("aria-expanded", "true");
    panel.hidden = false;
    const create = panel.querySelector<HTMLButtonElement>("[data-copy-create]")!;
    const name = panel.querySelector<HTMLInputElement>("[data-copy-name]")!;
    const cancel = panel.querySelector<HTMLButtonElement>("[data-copy-cancel]")!;
    cancel.addEventListener("click", () => { if (cancel.isConnected) close(); });
    const buttons = panel.querySelectorAll<HTMLButtonElement>("[data-copy-group]");
    for (const button of buttons) button.addEventListener("click", () => {
      if (!button.isConnected || button.disabled || !draft) return;
      if (!draft.current()) return close(changed);
      const group = button.dataset.copyGroup as CopyGroup;
      if (selected.has(group)) selected.delete(group); else selected.add(group);
      button.setAttribute("aria-pressed", String(selected.has(group)));
      button.textContent = selected.has(group) ? "✓ Selected" : "Select";
      create.disabled = !selected.size;
    });
    create.addEventListener("click", () => {
      if (!create.isConnected || create.disabled || !draft || !selected.size) return;
      if (!draft.current()) return close(changed);
      create.disabled = true;
      try {
        const added = draft.create(name.value || "", selected);
        if (added) {
          draft = null;
          refresh();
          const message = host.querySelector<HTMLElement>("[data-copy-status]");
          if (message) message.textContent = "Profile created on this device. Select it to switch.";
          Array.from(host.querySelectorAll<HTMLButtonElement>('[data-action="switch-profile"]'))
            .find(chip => chip.dataset.id === added.id)?.focus();
          return;
        }
      } catch { /* Storage and authority failures must not expose internal details. */ }
      close("Could not confirm the new profile. Check browser storage and the profile list before trying again.");
    });
    const first = panel.querySelector<HTMLButtonElement>("[data-copy-group]:not([disabled])");
    if (!first) status.textContent = "No saved preferences are available to copy. Use Add to start a new profile.";
    (first ?? cancel).focus();
  });
  panel.addEventListener("keydown", event => {
    if (event.key === "Escape" && !event.isComposing && draft) {
      event.preventDefault();
      close();
    }
  });
  return () => {
    draft = null;
    unsubscribe();
    for (const event of events) window.removeEventListener(event, check);
  };
}
