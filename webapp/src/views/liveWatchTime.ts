import { escapeHtml } from "../lib/dom";
import type { LiveTimeAction, LiveTimeRange, openLiveTime } from "../lib/liveWatchTime";

const ranges: [LiveTimeRange, string][] = [[1, "Today"], [7, "Last 7 days"], [30, "Last 30 days"], [0, "All retained"]];
const digits = new Intl.NumberFormat();
function duration(ms: number, long = false) {
  const seconds = Math.floor(ms / 1000), hours = Math.floor(seconds / 3600), minutes = Math.floor(seconds / 60) % 60;
  if (ms > 0 && !seconds) return long ? "Under one second" : "Under 1s";
  const unit = (value: number, name: string) => digits.format(value) + (long ? " " + name + (value === 1 ? "" : "s") : name[0]);
  return [hours && unit(hours, "hour"), minutes && unit(minutes, "minute"),
    (!seconds || seconds % 60) && unit(seconds % 60, "second")].filter(Boolean).join(" ");
}

export function showLiveTime(root: HTMLElement, read: () => ReturnType<typeof openLiveTime>, current: () => boolean,
  signal: AbortSignal) {
  const panel = root.querySelector<HTMLElement>("[data-live-time]")!;
  let range: LiveTimeRange = 1;
  let pending: "erase" | "disable" | undefined;
  const back = root.querySelector<HTMLElement>("[data-stats-back]")!;
  function cancel() {
    const restore = pending;
    pending = undefined;
    draw(restore);
  }
  back.addEventListener("click", event => {
    if (!pending || !current()) return;
    event.preventDefault();
    event.stopImmediatePropagation();
    cancel();
  }, true);
  panel.addEventListener("keydown", event => {
    if (event.repeat && (event.key === "Enter" || event.key === " ")) event.preventDefault();
  });

  // A roster refresh can withdraw an installation while keeping this viewer.
  window.addEventListener("vortx:account-sync-changed", () => {
    if (!current() || !panel.querySelector("[data-live-time-top]")) return;
    const active = document.activeElement;
    const focus = !active || !panel.contains(active) ? undefined : active.hasAttribute("data-live-time-erase") ? "erase" :
      active.hasAttribute("data-live-time-disable") ? "disable" : 'range="' + range + '"';
    draw(focus);
  }, { signal });

  function draw(focus?: string, notice = "") {
    const state = read();
    if (!current()) return;
    const title = '<div class="stats-tools"><h2>Live TV</h2></div>';
    if (!state) {
      panel.innerHTML = title + '<p role="status">Live time is unavailable. Check your profile and device storage.</p>';
      return;
    }
    const action = (name: string, label: string, danger = false) =>
      `<button type="button" class="chip${danger ? " chip-danger" : ""}" data-live-time-${name}>${label}</button>`;
    const summary = state.on && !pending ? state.read(range) : undefined;
    if (!current()) return;
    const output = summary ? `
        <div class="stats-tools" role="status" aria-atomic="true">
          <strong data-live-time-total aria-label="${duration(summary.total, true)}">${duration(summary.total)}</strong>
          <span>${summary.total ? "on visible channels" : "No visible channel time in this range"}</span>
        </div>
        ${summary.top.length ? `<h3>Top channels</h3><ol data-live-time-top>${summary.top.map(({ name, ms }, index) =>
          `<li value="${index + 1}"><bdi>${escapeHtml(name)}</bdi><strong aria-label="${duration(ms, true)}">${duration(ms)}</strong></li>`).join("")}</ol>` : ""}
        ${summary.partial ? "<p>Only channels available in the latest Live guide count. Open Live to refresh the list.</p>" : ""}
        ${summary.failed ? "<p>Some viewing time could not be saved. Check device storage.</p>" : ""}`
      : '<p role="status">Live time could not be read. Check storage and the device clock, or erase live time.</p>';
    panel.innerHTML = title + (pending ? `
      <p role="status">${pending === "erase" ? "Erase all live time for this profile on this device and keep measuring future plays?" :
        "Turn off live time and erase this profile’s live totals from this device?"}</p>
      <div class="stats-tools">${action("cancel", "Cancel")}
        ${action("confirm", pending === "erase" ? "Erase live time" : "Turn off and erase", true)}</div>`
      : `
      ${state.on ? `<div class="stats-tools" role="group" aria-label="Live viewing range in UTC">
        ${ranges.map(([days, label]) => `<button type="button" class="chip${range === days ? " selected" : ""}"
          data-live-time-range="${days}" aria-pressed="${range === days}">${label}</button>`).join("")}</div>${output}` : ""}
      <p>${state.on ? "On" : "Off"} for this profile on this device. Counts only active, foreground viewing of one verified Live channel.
        Stores up to ${digits.format(1024)} daily channel totals in UTC using channel codes. No names, links or sync.</p>
      <div class="stats-tools">${state.on ? action("erase", "Erase live time") + action("disable", "Turn off and erase", true)
        : state.retryErase ? action("retry", "Retry erasure", true) : action("enable", "Turn on live time")}</div>
      ${state.retryErase ? '<p role="status">Tracking is off. Some local data still needs to be erased.</p>' : ""}
      ${notice ? `<p role="status">${notice}</p>` : ""}`);
    function change(action: LiveTimeAction) {
      const saved = state?.change(action);
      pending = undefined;
      if (!current()) return;
      draw(action === "disable" ? "enable" : "disable", saved ?
        (action === "enable" ? "Live time is on for future plays." : action === "erase" ? "Live time erased. Tracking stays on." :
          "Live time is off and prior totals were erased.") : "Could not save this change. Check storage and try again.");
    }
    const control = (name: string) => panel.querySelector<HTMLButtonElement>("[data-live-time-" + name + "]");
    const listen = (name: string, fn: () => void) => {
      const button = control(name);
      button?.addEventListener("click", () => { if (button.isConnected && current()) fn(); });
    };
    listen("enable", () => change("enable"));
    listen("retry", () => change("disable"));
    for (const name of ["disable", "erase"] as const) listen(name, () => { pending = name; draw("cancel"); });
    listen("cancel", cancel);
    listen("confirm", () => { if (pending) change(pending); });
    for (const [days] of ranges) {
      const key = 'range="' + days + '"';
      listen(key, () => { range = days; draw(key); });
    }
    if (focus) (control(focus) ?? control(state.on ? "disable" : state.retryErase ? "retry" : "enable") ?? back).focus();
  }
  draw();
}
