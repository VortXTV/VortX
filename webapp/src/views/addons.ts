import type { Addon } from "../lib/types";
import { mountAddonOrder } from "./addonOrderControls";
import { CINEMETA_URL, communityListings, type CommunityListing } from "../lib/addon";
import {
  AddonEditUnavailable, addAddon, addonEditNotice, addonEditorKey, addonMembershipNotice, captureAddonRemoval, communityExclusions,
  installedUrls, isReviewedCommunityAddon, removeAddon, sourcePreferenceProfile,
} from "../lib/store";
import { actionOf, escapeHtml, httpUrl } from "../lib/dom";
import { activeProfileId } from "../lib/profiles";
import { canDisplaySavedPosters, captureSessionOwnership, sessionOwner } from "../lib/vault";

// The Add-ons surface: list installed add-ons, add new ones by transport URL, and HEALTH-CHECK each one
// (the web twin of the Apple app's add-on status). Adding validates the manifest before persisting.

type AddonsView = { ownerRevision: number; profileId: string; editorKey: string | null; currentRemoval: (url: string) => boolean; onChanged: (checked?: Addon) => void };
const views = new WeakMap<HTMLElement, AddonsView>();
const delegatedHosts = new WeakSet<HTMLElement>();

/** The add-on's configuration page (Stremio convention): strip the trailing /manifest.json from the
 *  transport URL and point at /configure. Shown only when the manifest declares behaviorHints.configurable. */
function configureUrl(transportUrl: string): string {
  return transportUrl.replace(/\/manifest\.json(\?.*)?$/i, "") + "/configure";
}

const PROBE_TIMEOUT_MS = 6000;
const SLOW_THRESHOLD_MS = 2500;

type Health = "checking" | "online" | "slow" | "unreachable";
const HEALTH_LABEL: Record<Health, string> = {
  checking: "Checking…",
  online: "Online",
  slow: "Slow",
  unreachable: "Unreachable",
};

/** Render the add-ons manager. `onChange` is called after a successful add/remove to reload state. */
export function renderAddons(host: HTMLElement, addons: Addon[], onChange: AddonsView["onChanged"]): void {
  directories.get(host)?.abort();
  const previous = views.get(host);
  const ownerRevision = sessionOwner().revision, profileId = activeProfileId();
  const editorKey = canDisplaySavedPosters(ownerRevision) ? addonEditorKey() : null;
  const draft = editorKey && previous?.editorKey === editorKey && previous.ownerRevision === ownerRevision && previous.profileId === profileId
    ? host.querySelector<HTMLInputElement>("#addon-url")?.value : undefined;
  views.set(host, { ownerRevision, profileId, editorKey, currentRemoval: captureAddonRemoval(), onChanged: onChange });
  const blocked = addonEditNotice() ?? (editorKey ? null : "Choose an available profile to manage add-ons.");
  const notice = blocked ?? addonMembershipNotice();
  const allowed = new Set(installedUrls());
  const rows = addons.filter((addon) => allowed.has(addon.transportUrl)).map(addon => addonRow(addon, !notice)).join("");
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
        For debrid: install a debrid-backed stream add-on (Torrentio, Comet, MediaFusion and similar)
        configured with your own debrid key. The key lives inside the add-on's manifest URL, never in
        VortX, so paste the personal manifest URL its configure page gives you into the field below.
      </p>
      <form class="addon-form" id="addon-form">
        <input class="search-input" id="addon-url" type="url" inputmode="url" autocomplete="off"
               placeholder="https://your-addon.example/manifest.json" aria-label="Add-on manifest URL" aria-describedby="addon-error" />
        <button class="chip" type="submit"${notice ? " disabled" : ""}>Install</button>
      </form>
      <p class="addon-error" id="addon-error" role="alert"${notice ? "" : " hidden"}>${escapeHtml(notice ?? "")}</p>
      ${!notice && directoryViewer() ? directoryInvitation() : ""}
      ${blocked ? "" : '<section id="addon-order" aria-label="Add-on priority"></section>'}
      <div class="addon-list">${rows}</div>
    </div>`;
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
  const logo = checked ? "" : httpUrl(manifest.logo);
  const art = logo
    ? `<img class="addon-logo" src="${escapeHtml(logo)}" alt="" />`
    : `<div class="addon-logo addon-logo-empty" aria-hidden="true">${escapeHtml((manifest.name ?? "?").slice(0, 1))}</div>`;
  const types = (manifest.types ?? []).join(", ");
  const isCinemeta = transportUrl === CINEMETA_URL;
  const removeBtn = isCinemeta
    ? `<span class="chip chip-static">Default</span>`
    : !editable ? "" : `<button class="chip" data-action="remove-addon" data-url="${escapeHtml(transportUrl)}">Remove</button>`;
  // Add-ons that expose a configuration page (debrid keys, catalog options) get a Configure link that
  // opens it in a new tab. Stremio signals this with manifest.behaviorHints.configurable.
  const configurable = (manifest as { behaviorHints?: { configurable?: boolean } }).behaviorHints?.configurable === true;
  const configureBtn = editable && configurable
    ? `<a class="chip" href="${escapeHtml(configureUrl(transportUrl))}" target="_blank" rel="noopener noreferrer">Configure</a>`
    : "";
  return `
    <div class="addon-card">
      ${art}
      <div class="addon-text">
        <div class="addon-name">
          ${escapeHtml(manifest.name ?? "Add-on")}
          <span class="addon-health ${checked ? "online" : "checking"}" data-health-url="${escapeHtml(transportUrl)}" role="status">${checked ? "Manifest checked" : HEALTH_LABEL.checking}</span>
        </div>
        <div class="addon-desc">${escapeHtml(manifest.description ?? "")}</div>
        ${types ? `<div class="addon-types">${escapeHtml(types)}</div>` : ""}
      </div>
      <span class="addon-actions">${configureBtn}${removeBtn}</span>
    </div>`;
}

/** Fetch a manifest with a timeout, classifying the add-on as online / slow / unreachable by latency.
 *  CORS-restricted manifests can read as unreachable even when live; that is a browser limitation. */
async function probeAddon(url: string): Promise<{ status: Health; ms: number }> {
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), PROBE_TIMEOUT_MS);
  const start = performance.now();
  try {
    const res = await fetch(url, { signal: ctrl.signal, mode: "cors", cache: "no-store" });
    if (!res.ok) return { status: "unreachable", ms: 0 };
    await res.text(); // drain the body so the timing reflects a full fetch
    const ms = Math.round(performance.now() - start);
    return { status: ms > SLOW_THRESHOLD_MS ? "slow" : "online", ms };
  } catch {
    return { status: "unreachable", ms: 0 };
  } finally {
    clearTimeout(timer);
  }
}

/** Probe every add-on badge in the DOM concurrently and paint its status. DOM-driven (reads
 *  data-health-url) so it works for both the initial render and the Re-check button. */
async function runHealthChecks(host: HTMLElement): Promise<void> {
  const badges = [...host.querySelectorAll<HTMLElement>("[data-health-url]")];
  await Promise.all(
    badges.map(async (badge) => {
      const url = badge.dataset.healthUrl;
      if (!url || !badge.classList.contains("checking")) return;
      const { status, ms } = await probeAddon(url);
      paintHealth(badge, status, ms);
    }),
  );
}

function paintHealth(badge: HTMLElement, status: Health, ms: number): void {
  badge.classList.remove("checking", "online", "slow", "unreachable");
  badge.classList.add(status);
  badge.textContent = HEALTH_LABEL[status];
  badge.title =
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
    const hit = actionOf(ev.target);
    if (!hit) return;
    const live = views.get(host);
    if (!live || sessionOwner().revision !== live.ownerRevision || activeProfileId() !== live.profileId || addonEditNotice()
      || !canDisplaySavedPosters(live.ownerRevision) || !live.editorKey || live.editorKey !== addonEditorKey()) return;
    if (hit.action === "remove-addon") {
      const url = hit.node.dataset.url;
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
  let items: CommunityListing[] = [];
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

  const review = (item: CommunityListing) => {
    if (!current() || communityExclusions().has(item.transportUrl)) return;
    status.textContent = "Review this community listing";
    body.innerHTML = `<div class="addon-card"><div class="addon-text">
      <strong>${escapeHtml(item.name)}</strong>
      <p class="addon-intro">Installing sends your IP address and browser details to <bdi>${escapeHtml(item.address)}</bdi>
        to check its manifest. This independent add-on may receive your searches and titles after installation.
        Your installed list can sync to your account.</p>
      <button class="chip" type="button" data-directory="back">Back to results</button>
      <button class="chip" type="button" data-directory="install">Install add-on</button>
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
    body.innerHTML = `<input class="search-input" type="search" autocomplete="off"
      aria-label="Search community add-ons" placeholder="Search community add-ons">
      <div class="addon-list"></div>`;
    const search = body.querySelector("input")!;
    const results = body.querySelector<HTMLElement>(".addon-list")!;
    const draw = () => {
      const term = query.trim().toLowerCase();
      const matches = items.filter(item => (item.name + " " + item.description + " " + item.address).toLowerCase().includes(term));
      const shown = matches.slice(0, 30);
      const excluded = communityExclusions();
      status.textContent = !shown.length ? "No matching add-ons." : matches.length > shown.length
        ? `Showing 30 of ${matches.length}. Search to narrow the list.` : `${matches.length} results`;
      results.innerHTML = shown.map(item => `<div class="addon-card">
        <div class="addon-text">
          <div class="addon-name">${escapeHtml(item.name)}</div>
          <div class="addon-types">${escapeHtml(item.address)}</div>
          <div class="addon-desc">${escapeHtml(item.description)}</div>
        </div>
        ${excluded.has(item.transportUrl) ? '<span class="chip chip-static">Installed or disabled</span>'
          : '<button class="chip" type="button" data-directory="review">Review</button>'}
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
    items = received;
    if (items.length) list();
    else {
      reset();
      status.textContent = "Directory unavailable. Try again or use the manual form.";
    }
  });
}
