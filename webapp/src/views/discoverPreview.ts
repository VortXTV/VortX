import { escapeHtml } from "../lib/dom";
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
export function dismissDiscoverPreview(): void {
  dismiss?.();
}

function summary(item: MetaItem): string {
  const text = (value: unknown) => typeof value === "string" ? value.trim() : "";
  const genres = Array.isArray(item.genres) ? item.genres.map(text).filter(Boolean).slice(0, 3) : [];
  const facts = [item.type === "movie" ? "Movie" : "Series", text(item.releaseInfo), text(item.runtime), ...genres];
  const rating = text(item.imdbRating);
  const description = text(item.description);
  return `
    <div class="discover-preview-meta">
      ${/^(?:[0-9](?:\.\d)?|10(?:\.0)?)$/.test(rating) ? `<strong>${icon("star")} ${rating}/10</strong>` : ""}
      ${escapeHtml(facts.filter(Boolean).join(" · "))}
    </div>
    <h2 id="discover-preview-title">${escapeHtml(item.name)}</h2>
    ${description ? `<p>${escapeHtml(description)}</p>` : ""}`;
}

/** Only the text already in the grid's catalogue response. Details is a separate, deliberate route. */
export function showDiscoverPreview(trigger: HTMLElement, item: MetaItem, allowed: () => boolean): void {
  const slot = document.getElementById("discover-preview-slot");
  if (dismiss || !slot || !trigger.isConnected || !allowed()) return;
  const dialog = document.createElement("dialog");
  dialog.id = "discover-preview";
  dialog.setAttribute("role", "dialog");
  dialog.setAttribute("aria-modal", "true");
  dialog.setAttribute("aria-labelledby", "discover-preview-title");
  dialog.innerHTML = `
    <div class="discover-preview-panel">
      ${summary(item)}
      <div class="discover-preview-actions">
        <button type="button" class="chip" data-preview="back">${icon("back")} Back to Discover</button>
        <button type="button" class="btn-primary" data-preview="details">View details</button>
      </div>
    </div>`;
  const back = dialog.querySelector<HTMLButtonElement>('[data-preview="back"]')!;
  const details = dialog.querySelector<HTMLButtonElement>('[data-preview="details"]')!;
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
    stopAuthority();
    stopProfiles();
    window.removeEventListener("keydown", onKey, true);
    window.removeEventListener("storage", checkAccess);
    for (const event of retire) window.removeEventListener(event, close);
    dialog.remove();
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
    event.preventDefault();
    event.stopPropagation();
    if (leave || !current()) return returnToGrid();
    const atBack = document.activeElement === back;
    if (activate) {
      if (!event.repeat && (atBack || document.activeElement === details)) (atBack ? back : details).click();
      return;
    }
    const toDetails = key === "Tab" ? atBack : key === "ArrowRight" || key === "ArrowDown";
    (toDetails ? details : back).focus();
  }
  back.addEventListener("click", returnToGrid);
  details.addEventListener("click", () => {
    const open = current();
    close();
    if (open) navigate({ name: "detail", type: item.type, id: item.id });
  });
  dialog.addEventListener("cancel", event => { event.preventDefault(); returnToGrid(); });
  dialog.addEventListener("click", event => { if (event.target === dialog) returnToGrid(); });
  dismiss = close;
  slot.appendChild(dialog);
  if (typeof dialog.showModal === "function") dialog.showModal();
  else dialog.setAttribute("open", ""); // Older TV browsers lack native modal support.
  window.addEventListener("keydown", onKey, true);
  window.addEventListener("storage", checkAccess);
  for (const event of retire) window.addEventListener(event, close);
  back.focus({ preventScroll: true });
}
