import { displayText } from "../lib/displayText";
import { escapeHtml } from "../lib/dom";
import { mountGuide } from "./discoverGuide";
import { icon } from "../lib/icons";
import { activeProfile, canPreviewDiscover, onProfilesChange } from "../lib/profiles";
import { navigate, parseRoute } from "../lib/router";
import { captureProgressAdmission, installedUrls } from "../lib/store";
import type { MetaItem } from "../lib/types";
import { onSessionAuthority, sessionOwner } from "../lib/vault";

// Capture the catalogue owner before its first request, not when a later page or click arrives.
export function previewAccess(transport: string): () => boolean {
  const route = parseRoute();
  const admitted = captureProgressAdmission();
  const { mode, revision } = sessionOwner();
  const original = activeProfile();
  if (mode === "blocked" || !canPreviewDiscover(original)) return () => false;
  const { id, nativeBinding, badgeAccount } = original;
  return () => {
    const here = parseRoute();
    const profile = activeProfile();
    return revision === sessionOwner().revision && admitted() && canPreviewDiscover(profile) &&
      profile.id === id && profile.nativeBinding === nativeBinding && profile.badgeAccount === badgeAccount &&
      route.name === "discover" && here.name === "discover" && here.type === route.type &&
      installedUrls().some(url => url.trim().replace(/^stremio:\/\//i, "https://") === transport);
  };
}

let dismiss: (() => void) | null = null;
let opener: HTMLElement | undefined;
export function dismissDiscoverPreview(withdrawnCard?: HTMLElement): void {
  if (dismiss && (!withdrawnCard || (opener && withdrawnCard.contains(opener)))) dismiss();
}

function summary(item: MetaItem): string {
  const text = (value: unknown) => displayText(value).trim();
  const genres = Array.isArray(item.genres) ? item.genres.map(text).filter(Boolean).slice(0, 3) : [];
  const facts = [item.type === "movie" ? "Movie" : "Series", text(item.releaseInfo), text(item.runtime), ...genres];
  const rating = text(item.imdbRating);
  const description = text(item.description);
  return `
    <div class="discover-preview-meta">
      ${/^(?:[0-9](?:\.\d)?|10(?:\.0)?)$/.test(rating) ? `<strong>${icon("star")} ${rating}/10</strong>` : ""}
      ${escapeHtml(facts.filter(Boolean).join(" · "))}
    </div>
    <h2 id="discover-preview-title">${escapeHtml(displayText(item.name) || "Untitled")}</h2>
    ${description ? `<p>${escapeHtml(description)}</p>` : ""}`;
}

/** A title preview uses only existing catalogue text. The separate TV guide button can request one schedule. */
export function showDiscoverPreview(trigger: HTMLElement, item: MetaItem, allowed: () => boolean, guide: string | null): void {
  showDiscoverDialog(trigger, allowed, `
    <div class="discover-preview-panel">
      ${guide ? `<h2 id="discover-preview-title">${escapeHtml(displayText(item.name) || "Untitled")}</h2>` : summary(item)}
      <div class="discover-preview-actions">
        <button type="button" class="chip" data-preview="back">${icon("back")} Back to Discover</button>
        ${guide ? `<button type="button" class="chip selected" data-day="0" aria-pressed="true">Today</button>
          <button type="button" class="chip" data-day="1" aria-pressed="false">Tomorrow</button>`
        : `<button type="button" class="btn-primary" data-preview="details">View details</button>`}
      </div>
      ${guide ? '<div class="discover-guide" role="status"></div>' : ""}
    </div>`, (dialog, current, close, back) => {
    dialog.querySelector<HTMLButtonElement>('[data-preview="details"]')?.addEventListener("click", () => {
      const open = current();
      close();
      if (open) navigate({ name: "detail", type: item.type, id: item.id });
    });
    if (guide && current()) return mountGuide(dialog, guide, item, current, back);
  });
}

/** Share Discover's focus scope, Back handling and ownership checks across its modal surfaces. */
export function showDiscoverDialog(trigger: HTMLElement, allowed: () => boolean, html: string,
  mount: (dialog: HTMLDialogElement, current: () => boolean, close: () => void, back: () => void) => void | (() => void)): void {
  const slot = document.getElementById("discover-preview-slot");
  if (dismiss || !slot || !trigger.isConnected || !allowed()) return;
  const dialog = document.createElement("dialog");
  dialog.id = "discover-preview";
  dialog.setAttribute("role", "dialog");
  dialog.setAttribute("aria-modal", "true");
  dialog.setAttribute("aria-labelledby", "discover-preview-title");
  dialog.innerHTML = html;
  const back = dialog.querySelector<HTMLButtonElement>('[data-preview="back"]')!;
  let disposePanel: void | (() => void);
  const retire = ["hashchange", "pagehide", "vortx:profile-changed", "vortx:addons-changed"];
  const current = () => dismiss === close && dialog.isConnected && trigger.isConnected && allowed();
  function checkAccess(): void {
    if (!current()) close();
  }
  const stopAuthority = onSessionAuthority(close);
  const stopProfiles = onProfilesChange(checkAccess);
  function close(): void {
    if (dismiss !== close) return;
    dismiss = null;
    opener = undefined;
    stopAuthority();
    stopProfiles();
    window.removeEventListener("keydown", onKey, true);
    window.removeEventListener("storage", checkAccess);
    for (const event of retire) window.removeEventListener(event, close);
    dialog.remove();
    disposePanel?.();
  }
  function returnToGrid(): void {
    const restore = current();
    close();
    if (restore) trigger.focus({ preventScroll: true });
  }
  // TV navigation handles arrows and Back at document capture. Take them first, only while modal.
  function onKey(event: KeyboardEvent): void {
    const key = event.key;
    const leave = event.keyCode === 461 || event.keyCode === 10009 ||
      ["Escape", "Backspace", "XF86Back", "GoBack", "BrowserBack"].includes(key);
    const activate = key === "Enter" || key === " ";
    if (!leave && !activate && !["Tab", "ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown"].includes(key)) return;
    // The TV layer already moves geometrically in this dialog. Use it for multi-row forms.
    if (key?.startsWith("Arrow") && document.documentElement.classList.contains("tv") &&
        dialog.querySelector(".family-picker") && current()) return;
    event.preventDefault();
    event.stopPropagation();
    if (leave || !current()) return returnToGrid();
    const controls = [...dialog.querySelectorAll<HTMLElement>('button, [tabindex="0"]')];
    const index = controls.findIndex(control => control === document.activeElement);
    if (activate) {
      if (!event.repeat && controls[index]?.tagName === "BUTTON") controls[index].click();
      return;
    }
    const next = key === "Tab" ? !event.shiftKey : key === "ArrowDown" ||
      key === (getComputedStyle(dialog).direction === "rtl" ? "ArrowLeft" : "ArrowRight");
    const target = index + (next ? 1 : -1);
    const count = controls.length;
    controls[key === "Tab" ? (target + count) % count : Math.max(0, Math.min(target, count - 1))].focus();
  }
  back.addEventListener("click", returnToGrid);
  dialog.addEventListener("cancel", event => { event.preventDefault(); returnToGrid(); });
  dialog.addEventListener("click", event => { if (event.target === dialog) returnToGrid(); });
  dismiss = close;
  opener = trigger;
  slot.appendChild(dialog);
  if (typeof dialog.showModal === "function") dialog.showModal();
  else dialog.setAttribute("open", ""); // Older TV browsers lack native modal support.
  window.addEventListener("keydown", onKey, true);
  window.addEventListener("storage", checkAccess);
  for (const event of retire) window.addEventListener(event, close);
  back.focus({ preventScroll: true });
  if (current()) disposePanel = mount(dialog, current, close, returnToGrid);
  else close();
}
