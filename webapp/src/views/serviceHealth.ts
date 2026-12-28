import { clearServiceHealth, forgetMDBListHealth, onServiceHealthChange, resetServiceHealth, serviceHealthReading } from "../lib/serviceHealth";
import { getSettings } from "../lib/settings";
import { onSessionAuthority, sessionOwner } from "../lib/vault";
import { viewerLocal, viewerStorageChanged } from "../lib/viewerLocal";
import { commentSession, forgetCommentSession } from "./traktReader";

// Resolve ownership only at viewer boundaries. Network readers never inspect storage
// or retain a session, a profile, a key or the contents of a provider response.
let owner: string | undefined;
let retirePanel: (() => void) | undefined;
function bindOwner(next: string | undefined, force = false) {
  if (!force && owner === next) return;
  retirePanel?.();
  owner = next;
  resetServiceHealth(!!next);
}

export function startServiceHealth() {
  const select = () => viewerLocal("service-health")?.key;
  const refresh = () => bindOwner(select());
  const replace = () => bindOwner(select(), true);
  onSessionAuthority(replace);
  window.addEventListener("vortx:profile-changed", replace);
  window.addEventListener("vortx:addons-changed", refresh);
  window.addEventListener("vortx:library-changed", refresh);
  window.addEventListener("vortx:account-sync-changed", refresh);
  window.addEventListener("storage", event => {
    if (viewerStorageChanged(event)) replace();
    else if (event.key === "vortx.web.settings.v1") forgetMDBListHealth();
  });
  window.addEventListener("pagehide", () => bindOwner(undefined, true));
  window.addEventListener("pageshow", refresh);
  refresh();
}

export const serviceHealthControls = `
  <div class="settings-row">
    <div class="settings-row-label" data-setting-label="Recent activity">
      <span>Recent activity</span>
      <span class="settings-row-sub" id="health-scope">This profile on this device. No extra requests.</span>
    </div>
    <div class="settings-row-control">
      <button type="button" class="chip" data-health-open aria-controls="service-health"
        aria-expanded="false" aria-describedby="health-scope">Show service health</button>
    </div>
  </div>
  <div id="service-health" class="pa-editor" role="region" aria-label="Service health" hidden></div>`;

const rows = {
  readiness: "Installed add-ons", addons: "Latest add-on request", mdblist: "MDBList", account: "VortX account",
  trackers: "Trakt and SIMKL tracking", debrid: "Debrid services", comments: "Trakt comments",
};
const details = `
  <div class="pa-row"><strong>Last 15 minutes</strong>
    <button type="button" class="chip" data-health-close>Done</button>
  </div>
  <p data-health-network role="status"></p>
  ${Object.entries(rows).map(([key, name]) => `<div class="pa-row" role="group" tabindex="0"
    aria-labelledby="health-${key}" aria-describedby="health-${key}-value">
    <strong id="health-${key}">${name}</strong>
    <span id="health-${key}-value" data-health-value="${key}"><span aria-live="polite" aria-labelledby="health-${key}"></span><span data-health-time></span></span></div>`).join("")}
  <div data-health-client></div>
  <span data-health-client-status role="status"></span>
  <p>Ready counts add-ons whose details loaded. Times include any cached replies. A response does not guarantee playback.</p>
  <p>Results stay in memory until you switch profile, close this session or clear them.</p>
  <div class="pa-row">
    <button type="button" class="chip" data-health-clear>Clear service history</button>
    <span data-health-status role="status"></span>
  </div>`;

export function wireServiceHealth(host: HTMLElement, profile: { id: string; nativeBinding?: string },
  sync: () => { reconnectRequired?: true }) {
  const toggle = host.querySelector<HTMLButtonElement>("[data-health-open]");
  const panel = host.querySelector<HTMLElement>("#service-health");
  if (!toggle || !panel) return;
  const viewer = viewerLocal("service-health");
  bindOwner(viewer?.key);
  if (!viewer || viewer.id !== profile.id || viewer.binding !== profile.nativeBinding) {
    toggle.disabled = true;
    toggle.textContent = "Unavailable for this profile";
    return;
  }
  let timer: ReturnType<typeof setTimeout> | undefined;
  let clientGeneration: symbol | undefined;
  const current = () => {
    if (retirePanel !== retire || !toggle.isConnected || owner !== viewer.key) return false;
    if (viewer.current()) return true;
    bindOwner(undefined);
    return false;
  };
  const visible = () => !document.hidden && !toggle.closest("[hidden]");
  function close(restore = false) {
    clearTimeout(timer);
    clientGeneration = undefined;
    panel!.hidden = true;
    panel!.textContent = "";
    toggle!.setAttribute("aria-expanded", "false");
    toggle!.textContent = "Show service health";
    if (restore && visible() && current()) toggle!.focus();
  }
  function retire() {
    close();
    toggle!.disabled = true;
    toggle!.textContent = "Reopen Settings";
  }
  retirePanel = retire;

  function clientActions(confirm = false) {
    const actions = panel!.querySelector<HTMLElement>("[data-health-client]")!;
    if (!clientGeneration) {
      actions.textContent = "";
      return;
    }
    actions.innerHTML = confirm ? `<div class="pa-row" id="forget-comment-id">
      <p id="health-forget-note">Clear the public Trakt client ID from this session? Linked accounts and watch history stay unchanged.</p>
      <div><button type="button" class="chip" data-health-keep aria-describedby="health-forget-note">Cancel</button>
        <button type="button" class="chip" data-health-confirm aria-describedby="health-forget-note">Clear ID</button></div></div>` :
      `<div class="pa-row"><button type="button" class="chip" data-health-forget>Clear public Trakt client ID</button></div>`;
  }

  const paint = () => {
    clearTimeout(timer);
    if (panel.hidden) return;
    if (!current()) return;
    if (!visible()) return close();
    const write = (selector: string, text: string) => {
      const field = panel.querySelector<HTMLElement>(selector)!;
      if (field.textContent !== text) field.textContent = text;
    };
    const value = (key: keyof typeof rows, text: string, timing = "") => {
      const row = `[data-health-value="${key}"]`;
      write(row + " [aria-live]", text);
      write(row + " [data-health-time]", timing);
    };
    write("[data-health-network]", navigator.onLine === false
      ? "No network connection reported. Previous results are shown below."
      : "Based on normal activity in this session. Unknown means there is no recent result.");
    let next = Infinity;
    for (const key of ["readiness", "addons", "mdblist"] as const) {
      const reading = serviceHealthReading(key);
      if (key === "mdblist" && !getSettings().mdblistKey) value(key, "No key configured");
      else value(key, reading.text, reading.timing);
      if (reading.timing) write("[data-health-status]", "");
      next = Math.min(next, reading.refreshIn ?? Infinity);
    }
    value("account", sessionOwner().mode === "guest" ? "Signed out" : sync().reconnectRequired ? "Sign in again" : "Signed in");
    // No tracker write transport or outbox exists in this client. These are
    // device-local counts only, independent of account sync on other devices.
    value("trackers", "Unsupported here · No local queue (0 pending, 0 uncertain)");
    const session = commentSession();
    if (clientGeneration !== session) {
      clientGeneration = session;
      clientActions();
      write("[data-health-client-status]", "");
    }
    if (session) {
      const reading = serviceHealthReading("comments");
      value("comments", "Read-only · Public client ID in memory · " + reading.text, reading.timing);
      next = Math.min(next, reading.refreshIn ?? Infinity);
    } else value("comments", "Read-only · No public client ID in memory");
    value("debrid", "Unsupported here · Links come from add-ons");
    if (Number.isFinite(next)) timer = setTimeout(paint, next);
  };
  const open = () => {
    if (toggle.disabled || !current() || !visible()) return;
    if (!panel.hidden) return close(true);
    panel.innerHTML = details;
    panel.hidden = false;
    toggle.setAttribute("aria-expanded", "true");
    toggle.textContent = "Hide service health";
    paint();
    panel.querySelector<HTMLButtonElement>("[data-health-close]")?.focus();
  };
  const click = (event: MouseEvent) => {
    if (panel.hidden || !visible() || !current()) return;
    const button = (event.target as Element).closest("button");
    if (!button || !panel.contains(button)) return;
    if (button.hasAttribute("data-health-close")) return close(true);
    if (button.closest("[data-health-client]")) {
      if (!clientGeneration || clientGeneration !== commentSession()) return paint();
      if (button.hasAttribute("data-health-confirm")) {
        if (!forgetCommentSession(clientGeneration)) return paint();
        paint();
        panel.querySelector<HTMLElement>("[data-health-client-status]")!.textContent = "Public Trakt client ID cleared.";
        panel.querySelector<HTMLButtonElement>("[data-health-close]")!.focus();
      } else {
        const confirm = button.hasAttribute("data-health-forget");
        clientActions(confirm);
        panel.querySelector<HTMLButtonElement>(confirm ? "[data-health-keep]" : "[data-health-forget]")!.focus();
      }
      return;
    }
    if (!button.hasAttribute("data-health-clear")) return;
    clearServiceHealth();
    paint();
    panel.querySelector<HTMLElement>("[data-health-status]")!.textContent = "Service history cleared.";
  };
  const keys = (event: KeyboardEvent) => {
    if (event.isComposing) return;
    if (event.repeat && (event.key === "Enter" || event.key === " ")) event.preventDefault();
    if (event.key !== "Escape" || panel.hidden) return;
    event.preventDefault();
    event.stopPropagation();
    if (event.repeat) return;
    const cancel = panel.querySelector<HTMLButtonElement>("[data-health-keep]");
    if (cancel) cancel.click();
    else close(true);
  };
  const restore = () => {
    if (!toggle.disabled || !current()) return;
    toggle.disabled = false;
    toggle.textContent = "Show service health";
  };
  const search = host.querySelector("#settings-search");
  const hide = () => close();
  const off = onServiceHealthChange(paint);
  const events = ["online", "offline", "vortx:account-sync-changed"];
  events.forEach(event => window.addEventListener(event, paint));
  window.addEventListener("pageshow", restore);
  document.addEventListener("visibilitychange", paint);
  toggle.addEventListener("click", open);
  toggle.addEventListener("keydown", keys);
  panel.addEventListener("click", click);
  panel.addEventListener("keydown", keys);
  search?.addEventListener("input", hide);
  return () => {
    if (retirePanel === retire) retirePanel = undefined;
    close();
    off();
    events.forEach(event => window.removeEventListener(event, paint));
    window.removeEventListener("pageshow", restore);
    document.removeEventListener("visibilitychange", paint);
    toggle.removeEventListener("click", open);
    toggle.removeEventListener("keydown", keys);
    panel.removeEventListener("click", click);
    panel.removeEventListener("keydown", keys);
    search?.removeEventListener("input", hide);
  };
}
