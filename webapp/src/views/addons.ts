import { providerName } from "../lib/homeLayout";
import { displayText, displayInitial, plainDisplayText, isolateDisplayText } from "../lib/displayText";
import type { Addon } from "../lib/types";
import { LIVE_LOCKS_KEY } from "../lib/liveLocks";
import { mountAddonOrder } from "./addonOrderControls";
import { CINEMETA_URL, communityListings, type CommunityListing } from "../lib/addon";
import {
  AddonEditUnavailable, addAddon, addonEditNotice, addonEditorKey, addonMembershipNotice, captureAddonRemoval, communityExclusions,
  installedUrls, isReviewedCommunityAddon, removeAddon, sourcePreferenceProfile,
} from "../lib/store";
import { actionOf, escapeHtml, httpUrl } from "../lib/dom";
import { activeProfileId, onProfilesChange } from "../lib/profiles";
import { canDisplaySavedPosters, captureSessionOwnership, onSessionAuthority, sessionOwner } from "../lib/vault";

// The Add-ons surface: list installed add-ons, add new ones by transport URL, and HEALTH-CHECK each one
// (the web twin of the Apple app's add-on status). Adding validates the manifest before persisting.

type AddonsView = { health?: AbortController; transports: WeakMap<Element, string>; ownerRevision: number; profileId: string; editorKey: string | null; currentRemoval: (url: string) => boolean; onChanged: (checked?: Addon) => void };
const views = new WeakMap<HTMLElement, AddonsView>();
const delegatedHosts = new WeakSet<HTMLElement>();

// A Configure link is a real anchor. Withdraw it and the editable form even
// when the tab was left open before the owner protected the playlist.
if (typeof window !== "undefined") window.addEventListener?.("storage", ({ key }) => {
  if (key !== LIVE_LOCKS_KEY && key !== null) return;
  const panel = globalThis.document?.querySelector?.<HTMLElement>("#addon-form")?.closest(".addons");
  const notice = panel && addonEditNotice();
  if (!panel || !notice) return;
  panel.querySelectorAll("[data-configure-addon], [data-action=remove-addon], #addon-order, #community-addons").forEach(node => node.remove());
  panel.querySelectorAll("button, input").forEach(node => node.setAttribute("disabled", ""));
  const message = panel.querySelector<HTMLElement>("#addon-error");
  if (message) { message.textContent = notice; message.hidden = false; }
});

/** The add-on's configuration page (Stremio convention): strip the trailing /manifest.json from the
 *  transport URL and point at /configure. Shown only when the manifest declares behaviorHints.configurable. */
function configureUrl(transportUrl: string): string {
  return transportUrl.replace(/\/manifest\.json(\?.*)?$/i, "") + "/configure";
}

const PROBE_READERS = 4;
const PROBE_BYTES = 2 * 1024 * 1024;
const PROBE_TIMEOUT_MS = 6000;
const SLOW_THRESHOLD_MS = 2500;

type Health = "checking" | "online" | "slow" | "oversized" | "unreachable";
const HEALTH_LABEL: Record<Health, string> = {
  checking: "Checking…",
  online: "Online",
  slow: "Slow",
  oversized: "Too large",
  unreachable: "Unreachable",
};

/** Render the add-ons manager. `onChange` is called after a successful add/remove to reload state. */
export function renderAddons(host: HTMLElement, addons: Addon[], onChange: AddonsView["onChanged"]): void {
  directories.get(host)?.abort();
  const previous = views.get(host);
  previous?.health?.abort();
  const ownerRevision = sessionOwner().revision, profileId = activeProfileId();
  const editorKey = canDisplaySavedPosters(ownerRevision) ? addonEditorKey() : null;
  const draft = editorKey && previous?.editorKey === editorKey && previous.ownerRevision === ownerRevision && previous.profileId === profileId
    ? host.querySelector<HTMLInputElement>("#addon-url")?.value : undefined;
  const transports = new WeakMap<Element, string>();
  views.set(host, { transports, ownerRevision, profileId, editorKey, currentRemoval: captureAddonRemoval(), onChanged: onChange });
  const blocked = addonEditNotice() ?? (editorKey ? null : "Choose an available profile to manage add-ons.");
  const notice = blocked ?? addonMembershipNotice();
  const allowed = new Set(installedUrls());
  const visible = addons.filter(addon => allowed.has(addon.transportUrl));
  const rows = visible.map(addon => addonRow(addon, !notice)).join("");
  host.innerHTML = `
    <div class="addons">
      <div class="addons-head">
        <h1 class="page-title">Add-ons</h1>
        <button class="chip" data-action="recheck-health"${blocked ? " disabled" : ""}>Re-check all</button>
      </div>
      <p class="addon-intro">
        VortX web plays two kinds of source: <strong>direct HTTPS</strong> streams and
        <strong>debrid</strong> (RealDebrid, AllDebrid, Premiumize, TorBox). Both play instantly in the
        browser. Plain torrents are listed but cannot play here yet, the web client has no streaming
        server, so debrid is how you turn torrents into playable links on the web.
      </p>
      <p class="addon-intro muted">
        Paste the personal manifest link from your add-on’s configuration page below. VortX saves installed links.
        They can contain a debrid key or grant Live TV access to profiles and devices sharing your add-ons.
        Removing a Live TV add-on here does not revoke its hosted link. Request revocation in Live TV settings
        on the device where you added the playlist.
      </p>
      <form class="addon-form" id="addon-form">
        <input class="search-input" id="addon-url" type="url" dir="ltr" inputmode="url" autocomplete="off"
               placeholder="https://your-addon.example/manifest.json" aria-label="Add-on manifest URL" aria-describedby="addon-error" />
        <button class="chip" type="submit"${notice ? " disabled" : ""}>Install</button>
      </form>
      <p class="addon-error" id="addon-error" role="alert"${notice ? "" : " hidden"}>${escapeHtml(notice ?? "")}</p>
      ${!notice && directoryViewer() ? directoryInvitation() : ""}
      ${blocked ? "" : '<section id="addon-order" aria-label="Add-on priority"></section>'}
      ${rows ? '<h2 class="rail-title">Installed add-ons</h2>' : ""}
      <div class="addon-list">${rows}</div>
    </div>`;
  // Bind the original links to this render's controls without writing them into the page.
  host.querySelectorAll<HTMLElement>("[data-health-url]").forEach((badge, index) => {
    const url = visible[index]?.transportUrl;
    if (!url) return;
    transports.set(badge, url);
    const button = badge.closest(".addon-card")?.querySelector('[data-action="remove-addon"]');
    if (button) transports.set(button, url);
  });
  const input = host.querySelector<HTMLInputElement>("#addon-url");
  if (input && draft !== undefined) input.value = draft;
  const order = host.querySelector<HTMLElement>("#addon-order");
  if (order) mountAddonOrder(order, addons);
  if (!blocked) void runHealthChecks(host);
}

function addonRow(addon: Addon, editable: boolean): string {
  const { manifest, transportUrl } = addon;
  // The reviewed manifest is already a successful health check. Its artwork may name a different host.
  const checked = isReviewedCommunityAddon(addon);
  const hosted = /^https?:\/\/iptv\.vortx\.tv\.?(?::\d+)?\/c\//i.test(transportUrl);
  const logo = checked || hosted ? "" : httpUrl(manifest.logo);
  const label = isolateDisplayText(providerName(manifest.name)) || "Add-on";
  const name = escapeHtml(label);
  const art = logo
    ? `<img class="addon-logo" src="${escapeHtml(logo)}" alt="" />`
    : `<div class="addon-logo addon-logo-empty" aria-hidden="true">${escapeHtml(displayInitial(label))}</div>`;
  const types = (manifest.types ?? []).join(", ");
  const isCinemeta = transportUrl === CINEMETA_URL;
  const removeBtn = isCinemeta
    ? `<span class="chip chip-static">Default</span>`
    : !editable ? "" : `<button class="chip" data-action="remove-addon" aria-label="Remove ${name}">Remove</button>`;
  // Add-ons that expose a configuration page (debrid keys, catalog options) get a Configure link that
  // opens it in a new tab. Stremio signals this with manifest.behaviorHints.configurable.
  const configurable = (manifest as { behaviorHints?: { configurable?: boolean } }).behaviorHints?.configurable === true;
  const configureBtn = editable && configurable && !hosted
    ? `<a class="chip" data-configure-addon aria-label="Configure ${name}" href="${escapeHtml(configureUrl(transportUrl))}" target="_blank" rel="noopener noreferrer">Configure</a>`
    : "";
  return `
    <div class="addon-card">
      ${art}
      <div class="addon-text">
        <div class="addon-name">
          <h3>${name}</h3>
          <span class="addon-health ${checked ? "online" : "checking"}" data-health-url role="status" aria-label="${name} health">${checked ? "Manifest checked" : HEALTH_LABEL.checking}</span>
        </div>
        <div class="addon-desc">${escapeHtml(displayText(manifest.description))}</div>
        ${types ? `<div class="addon-types">${escapeHtml(types)}</div>` : ""}
      </div>
      <span class="addon-actions">${configureBtn}${removeBtn}</span>
    </div>`;
}

/** Timing needs the final byte but never a copy of the manifest. */
async function probeAddon(url: string, run: AbortSignal): Promise<{ status: Health; ms: number }> {
  const unavailable = { status: "unreachable", ms: 0 } as const;
  if (run.aborted) return unavailable;
  const request = new AbortController();
  let reader: ReadableStreamDefaultReader<Uint8Array> | undefined;
  const abort = () => {
    request.abort();
    void reader?.cancel().catch(() => {});
  };
  run.addEventListener("abort", abort, { once: true });
  const timer = setTimeout(abort, PROBE_TIMEOUT_MS);
  const start = performance.now();
  const expired = () => request.signal.aborted || performance.now() - start >= PROBE_TIMEOUT_MS;
  const oversized = { status: "oversized", ms: 0 } as const;
  try {
    const res = await fetch(url, { signal: request.signal, mode: "cors", cache: "no-store" });
    if (!res.ok || expired() || Number(res.headers.get("content-length")) > PROBE_BYTES) {
      void res.body?.cancel().catch(() => {});
      return !res.ok || expired() ? unavailable : oversized;
    }
    if (res.body) {
      reader = res.body.getReader();
      let remaining = PROBE_BYTES;
      for (;;) {
        const { done, value } = await reader.read();
        if (expired()) { abort(); return unavailable; }
        if (done) break;
        if (!(value instanceof Uint8Array) || !value.byteLength) { abort(); return unavailable; }
        remaining -= value.byteLength;
        if (remaining < 0) { abort(); return oversized; }
      }
    }
    const ms = Math.round(performance.now() - start);
    return { status: ms > SLOW_THRESHOLD_MS ? "slow" : "online", ms };
  } catch {
    abort();
    return unavailable;
  } finally {
    clearTimeout(timer);
    run.removeEventListener("abort", abort);
    reader?.releaseLock();
  }
}

/** A new check retires both pending reads and queued rows. A slot includes the entire body. */
async function runHealthChecks(host: HTMLElement): Promise<void> {
  const view = views.get(host);
  if (!view) return;
  view.health?.abort();
  const badges = [...host.querySelectorAll<HTMLElement>("[data-health-url]")].filter(b => b.classList.contains("checking"));
  if (!badges.length) return;
  const check = view.health = new AbortController();
  const stop = () => check.abort();
  const current = () => !check.signal.aborted && views.get(host) === view && host.isConnected &&
    canDisplaySavedPosters(view.ownerRevision) && activeProfileId() === view.profileId &&
    !addonEditNotice() && view.editorKey !== null && addonEditorKey() === view.editorKey;
  const checkViewer = () => { if (!current()) stop(); };
  const offOwner = onSessionAuthority(stop);
  const offProfiles = onProfilesChange(checkViewer);
  const events = ["hashchange", "pagehide", "vortx:profile-changed", "vortx:addons-changed"];
  const page = typeof window === "undefined" ? undefined : window;
  for (const event of events) page?.addEventListener(event, stop);
  page?.addEventListener("vortx:library-changed", checkViewer);
  page?.addEventListener("storage", checkViewer);
  let next = 0;
  const worker = async () => {
    while (next < badges.length && current()) {
      const badge = badges[next++];
      const url = view.transports.get(badge);
      if (!url || !host.contains(badge) || !view.currentRemoval(url)) continue;
      const { status, ms } = await probeAddon(url, check.signal);
      if (current() && host.contains(badge) && view.transports.get(badge) === url && view.currentRemoval(url)) {
        paintHealth(badge, status, ms);
      }
    }
  };
  try {
    await Promise.all(Array.from({ length: Math.min(PROBE_READERS, badges.length) }, worker));
  } finally {
    offOwner();
    offProfiles();
    for (const event of events) page?.removeEventListener(event, stop);
    page?.removeEventListener("vortx:library-changed", checkViewer);
    page?.removeEventListener("storage", checkViewer);
    if (view.health === check) view.health = undefined;
  }
}

function paintHealth(badge: HTMLElement, status: Health, ms: number): void {
  badge.classList.remove("checking", "online", "slow", "unreachable");
  badge.classList.add(status === "oversized" ? "unreachable" : status);
  badge.textContent = HEALTH_LABEL[status];
  badge.title =
    status === "oversized" ? "The manifest exceeds the 2 MiB health check limit." :
    status === "unreachable"
      ? "No response (the add-on may be down, or block cross-origin requests from the browser)."
      : status === "checking"
        ? "Checking availability…"
        : `Responded in ${ms} ms`;
}

/** Wire the install form, remove buttons, and the Re-check control. Called once per render by main.ts. */
export function wireAddons(host: HTMLElement): void {
  const form = host.querySelector<HTMLFormElement>("#addon-form");
  const view = views.get(host);
  const isCurrent = () => views.get(host) === view && host.querySelector("#addon-form") === form
    && (!view || (sessionOwner().revision === view.ownerRevision && activeProfileId() === view.profileId
      && canDisplaySavedPosters(view.ownerRevision) && view.editorKey !== null && view.editorKey === addonEditorKey()));
  let installing = false;
  const setInstalling = (busy: boolean) => {
    installing = busy;
    const button = form?.querySelector<HTMLButtonElement>('button[type="submit"]');
    if (button) button.disabled = busy || addonMembershipNotice() !== null;
  };
  if (view) wireDirectory(host, isCurrent, () => installing, setInstalling, view.onChanged);
  form?.addEventListener("submit", async (ev) => {
    ev.preventDefault();
    const input = host.querySelector<HTMLInputElement>("#addon-url");
    const errorEl = host.querySelector<HTMLElement>("#addon-error");
    if (!input || !errorEl || installing || !isCurrent()) return;
    const url = input.value.trim();
    if (!url) return;
    errorEl.hidden = true;
    setInstalling(true);
    try {
      await addAddon(url, isCurrent);
      if (isCurrent()) {
        if (input.value.trim() === url) input.value = "";
        view?.onChanged();
      }
    } catch (error) {
      if (isCurrent()) {
        errorEl.textContent = error instanceof AddonEditUnavailable ? error.message
          : "Couldn’t load that add-on. Check the HTTPS manifest link and whether it allows browser requests.";
        errorEl.hidden = false;
      }
    } finally {
      if (isCurrent()) setInstalling(false);
    }
  });

  if (delegatedHosts.has(host)) return;
  delegatedHosts.add(host);
  host.addEventListener("click", (ev) => {
    if ((ev.target as Element | null)?.closest?.("[data-configure-addon]") && addonMembershipNotice()) {
      ev.preventDefault();
      return;
    }
    const hit = actionOf(ev.target);
    if (!hit) return;
    const live = views.get(host);
    if (!live || sessionOwner().revision !== live.ownerRevision || activeProfileId() !== live.profileId || addonEditNotice()
      || !canDisplaySavedPosters(live.ownerRevision) || !live.editorKey || live.editorKey !== addonEditorKey()) return;
    if (hit.action === "remove-addon") {
      const url = live.transports.get(hit.node);
      if (url && removeAddon(url, () => views.get(host) === live && live.currentRemoval(url) && sessionOwner().revision === live.ownerRevision
        && activeProfileId() === live.profileId)) {
        live.onChanged();
      }
    } else if (hit.action === "recheck-health") {
      host.querySelectorAll<HTMLElement>("[data-health-url]").forEach((b) => paintHealth(b, "checking", 0));
      void runHealthChecks(host);
    }
  });
}

// A directory lookup belongs to one mounted view. Neither the selection nor its search is persisted.
const directories = new WeakMap<HTMLElement, AbortController>();

function directoryViewer() {
  const { revision, session } = sessionOwner();
  // Do not show a directory for a missing, blocked or mismatched viewer. Installation also
  // retains the store's independent edit admission before and after its manifest request.
  return canDisplaySavedPosters(revision) ? sourcePreferenceProfile(session?.account.id) : null;
}

function directoryInvitation(): string {
  return `<section id="community-addons" aria-labelledby="community-title">
    <h2 id="community-title" class="rail-title">Community add-ons</h2>
    <p class="addon-intro">Loading the public directory sends your IP address and browser details to api.strem.io.
      Search and review stay on this device. Only installing contacts the add-on.</p>
    <div class="addons-head">
      <button class="chip" type="button" data-directory="load">Load directory</button>
      <button class="chip" type="button" data-directory="close" hidden>Close directory</button>
    </div>
    <p class="addon-intro" role="status"></p>
    <div class="directory-body"></div>
  </section>`;
}

function wireDirectory(host: HTMLElement, isCurrent: () => boolean, busy: () => boolean,
  setInstalling: (busy: boolean) => void, onChanged: AddonsView["onChanged"]): void {
  const section = host.querySelector<HTMLElement>("#community-addons");
  if (!section) return;
  const load = section.querySelector<HTMLButtonElement>('[data-directory="load"]')!;
  const close = section.querySelector<HTMLButtonElement>('[data-directory="close"]')!;
  const status = section.querySelector<HTMLElement>('[role="status"]')!;
  const body = section.querySelector<HTMLElement>(".directory-body")!;
  const viewer = directoryViewer();
  const { session } = sessionOwner();
  const accountCurrent = session && captureSessionOwnership(session);
  const current = () => {
    if (!viewer || !section.isConnected || !isCurrent() || addonMembershipNotice() || (accountCurrent && !accountCurrent())) return false;
    const now = directoryViewer();
    return now?.id === viewer.id && now.binding === viewer.binding;
  };
  type Listing = CommunityListing & { label: string; summary: string; keywords: string };
  let items: Listing[] = [];
  let query = "";
  const reset = () => {
    directories.get(host)?.abort();
    directories.delete(host);
    items = [];
    query = "";
    body.innerHTML = "";
    status.textContent = "";
    close.hidden = true;
    load.hidden = false;
    load.focus();
  };
  close.addEventListener("click", () => { if (current()) reset(); });

  const review = (item: Listing) => {
    if (!current() || communityExclusions().has(item.transportUrl)) return;
    status.textContent = "Review this community listing";
    body.innerHTML = `<div class="addon-card"><div class="addon-text">
      <h3>${escapeHtml(item.label)}</h3>
      <p class="addon-intro">Installing sends your IP address and browser details to <bdi>${escapeHtml(item.address)}</bdi>
        to check its manifest. This independent add-on may receive your searches and titles after installation.
        Your installed list can sync to your account.</p>
      <button class="chip" type="button" data-directory="back">Back to results</button>
      <button class="chip" type="button" data-directory="install" aria-label="Install add-on ${escapeHtml(item.label)}">Install add-on</button>
    </div></div>`;
    const back = body.querySelector<HTMLButtonElement>('[data-directory="back"]')!;
    const install = body.querySelector<HTMLButtonElement>('[data-directory="install"]')!;
    back.focus();
    back.addEventListener("click", () => { if (current() && !back.disabled) list(); });
    install.addEventListener("click", async () => {
      if (!current() || busy() || !body.contains(install) || communityExclusions().has(item.transportUrl)) return;
      const request = new AbortController();
      directories.set(host, request);
      const active = () => current() && directories.get(host) === request && body.contains(install);
      setInstalling(true);
      install.disabled = back.disabled = true;
      status.textContent = "Checking the add-on’s manifest…";
      try {
        const checked = await addAddon(item.transportUrl, active, { id: item.id, signal: request.signal });
        if (active()) {
          reset();
          status.textContent = "Add-on installed.";
          onChanged(checked);
        }
      } catch {
        if (active()) status.textContent = "Couldn’t install this add-on. Check availability or use a manual link.";
      } finally {
        if (isCurrent()) setInstalling(false);
        if (active()) install.disabled = back.disabled = false;
      }
    });
  };

  const list = () => {
    body.innerHTML = `<input class="search-input" type="search" dir="auto" autocomplete="off"
      aria-label="Search community add-ons" placeholder="Search community add-ons">
      <div class="addon-list"></div>`;
    const search = body.querySelector("input")!;
    const results = body.querySelector<HTMLElement>(".addon-list")!;
    const draw = () => {
      const term = query.trim().toLowerCase();
      const matches = items.filter(item => item.keywords.includes(term));
      const shown = matches.slice(0, 30);
      const excluded = communityExclusions();
      status.textContent = !shown.length ? "No matching add-ons." : matches.length > shown.length
        ? `Showing 30 of ${matches.length}. Search to narrow the list.` : `${matches.length} results`;
      results.innerHTML = shown.map(item => `<div class="addon-card">
        <div class="addon-text">
          <h3>${escapeHtml(item.label)}</h3>
          <div class="addon-types">${escapeHtml(item.address)}</div>
          <div class="addon-desc">${escapeHtml(item.summary)}</div>
        </div>
        ${excluded.has(item.transportUrl) ? '<span class="chip chip-static">Installed or disabled</span>'
          : `<button class="chip" type="button" data-directory="review" aria-label="Review ${escapeHtml(item.label)}">Review</button>`}
      </div>`).join("");
      results.querySelectorAll(".addon-card").forEach((card, index) => {
        card.querySelector("button")?.addEventListener("click", () => {
          if (body.contains(card)) review(shown[index]);
        });
      });
    };
    search.value = query;
    search.addEventListener("input", () => {
      if (current() && body.contains(search)) { query = search.value; draw(); }
    });
    draw();
    search.focus();
  };

  load.addEventListener("click", async () => {
    if (!current() || load.hidden) return;
    const request = new AbortController();
    directories.set(host, request);
    load.hidden = true;
    close.hidden = false;
    close.focus();
    status.textContent = "Loading community add-ons…";
    const received = await communityListings(request.signal).catch(() => []);
    if (!current() || directories.get(host) !== request) return;
    // Index both original spellings and visible labels once for this directory view.
    items = received.map(item => {
      const label = providerName(item.name) || "Add-on";
      const summary = plainDisplayText(item.description);
      const keywords = [item.name, item.description, item.address, label, summary].join(" ").toLowerCase();
      return { ...item, label: isolateDisplayText(label), summary: isolateDisplayText(summary), keywords };
    });
    if (items.length) list();
    else {
      reset();
      status.textContent = "Directory unavailable. Try again or use the manual form.";
    }
  });
}
