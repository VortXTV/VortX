import type { LiveStationPanel, StationGuide } from "./liveStation";
import type { stationDelay } from "./stationDelay";

type Options = {
  current(): LiveStationPanel | undefined;
  close(): void;
  settings(key: "audio" | "aspect"): void;
  tracks(): boolean;
  delay: ReturnType<typeof stationDelay>;
};

/** Each button retains the exact airing it displayed. Focus never calls a provider. */
export function stationMenu(root: HTMLElement, options: Options) {
  let timer = 0, revision = 0, signature = "";
  let shown: StationGuide | undefined;
  const buttons = () => Array.from(root.querySelectorAll<HTMLButtonElement>("button:not([disabled])"));
  const focus = (node?: HTMLElement | null) => {
    node?.focus({ preventScroll: true });
    node?.scrollIntoView({ block: "nearest", inline: "nearest" });
  };
  const status = (message: string) => { root.querySelector<HTMLElement>('[role="status"]')!.textContent = message; };
  const row = (key: string) => root.querySelector<HTMLButtonElement>('[data-station-action="' + key + '"]');
  const retire = () => {
    revision++;
    window.clearTimeout(timer);
    root.hidden = true;
    root.textContent = "";
    shown = undefined;
    signature = "";
  };
  const render = (guide: StationGuide, restore?: string) => {
    const delay = options.delay.available(), ms = options.delay.value();
    root.innerHTML = `
      <div class="station-head">
        <strong><bdi data-station-label></bdi></strong>
        <button type="button" class="chip" data-station-action="close">Close</button>
      </div>
      <div class="station-listings">
        <span>Now</span><bdi data-station-now></bdi>
        <span>Next</span><bdi data-station-next></bdi>
      </div>
      ${guide.enabled && guide.recent.length ? '<h3>Recent channels</h3><div class="station-strip" role="group" aria-label="Open channel sources"></div>' : ""}
      <div class="station-actions">
        ${guide.enabled ? `
        ${options.tracks() ? '<button type="button" class="chip" data-station-action="audio">Audio</button>' : ""}
        <button type="button" class="chip" data-station-action="aspect">Aspect ratio</button>
        ${delay ? `<div role="group" aria-label="Audio delay">
          <button type="button" class="chip" data-station-action="earlier" aria-label="Reduce audio delay by 50 milliseconds"${ms ? "" : " disabled"}>−50</button>
          <button type="button" class="chip" data-station-action="zero" title="Reset audio delay" aria-label="Audio delay ${ms} milliseconds. Reset to zero">Audio +${ms} ms</button>
          <button type="button" class="chip" data-station-action="later" aria-label="Increase audio delay by 50 milliseconds"${ms < 2000 ? "" : " disabled"}>+50</button>
        </div>` : ""}
        <button type="button" class="chip" data-station-action="forget">Forget this channel’s choices</button>` : ""}
      </div>
      <div class="station-actions">
        <button type="button" class="chip" data-station-action="history" aria-pressed="${guide.enabled}"
          aria-describedby="station-history-note">Remember channels · ${guide.enabled ? "On" : "Off"}</button>
        ${guide.enabled ? '<button type="button" class="chip" data-station-action="clear">Clear channel history and choices</button>' : ""}
      </div>
      <p id="station-history-note">${guide.enabled ? "Turning off clears recent channels and playback choices on this device." :
        "Recent channels and playback choices won’t be saved."}</p><p role="status"></p>`;
    root.querySelector<HTMLElement>("[data-station-label]")!.textContent = guide.label;
    root.querySelector<HTMLElement>("[data-station-now]")!.textContent = guide.now || "Programme unavailable";
    root.querySelector<HTMLElement>("[data-station-next]")!.textContent = guide.next || "Programme unavailable";
    const strip = root.querySelector(".station-strip");
    for (const target of guide.enabled ? guide.recent : []) {
      const button = document.createElement("button");
      button.setAttribute("type", "button");
      button.setAttribute("data-station-pick", target.key);
      button.setAttribute("aria-label", "Open sources for " + target.label + (target.now ? " · Now " + target.now : ""));
      button.appendChild(document.createElement("bdi")).textContent = target.label;
      button.appendChild(document.createElement("small")).textContent = target.now || "Open sources";
      button.addEventListener("click", () => {
        if (root.hidden || !root.contains(button)) return;
        if (!options.current()) return options.close();
        if (target.open()) return options.close();
        if (refresh(target.key)) status("Channel or programme changed. Choose again.");
      });
      strip?.appendChild(button);
    }
    const selected = buttons().find(b => b.dataset.stationAction === restore || b.dataset.stationPick === restore);
    focus(selected ?? root.querySelector("[data-station-pick]") ?? row("aspect") ?? row("history"));
  };
  const refresh = (restore?: string) => {
    const guide = options.current()?.guide();
    if (!guide) { options.close(); return false; }
    const active = document.activeElement as HTMLElement | null;
    const id = restore ?? active?.dataset?.stationPick ?? active?.dataset?.stationAction ?? "";
    root.hidden = false;
    // A routine clock check must not move the remote cursor or restart a screen reader.
    const next = JSON.stringify([guide, options.tracks(), options.delay.available(), options.delay.value()]);
    if (restore || next !== signature || !shown?.current()) {
      signature = next;
      shown = guide;
      render(guide, id);
    }
    window.clearTimeout(timer);
    timer = window.setTimeout(() => { if (!root.hidden) refresh(); }, 15000);
    return true;
  };
  root.addEventListener("click", async event => {
    const button = (event.target as HTMLElement).closest<HTMLButtonElement>("[data-station-action]");
    if (!button || button.disabled || !root.contains(button) || root.hidden) return;
    const action = button.dataset.stationAction;
    const turn = ++revision, visible = shown;
    const panel = options.current();
    if (!panel || action === "close") return options.close();
    if (!shown?.current()) {
      if (refresh()) status("Channel or programme changed. Choose again.");
      return;
    }
    if (action === "audio" || action === "aspect") return options.settings(action);
    if (action === "clear" || action === "history") {
      const enabled = panel.guide()?.enabled;
      if (enabled === undefined || (action === "clear" ? !enabled : String(enabled) !== button.getAttribute("aria-pressed"))) {
        options.close();
        return;
      }
      const changed = panel.history(action === "clear" || !enabled);
      if (refresh("history")) status(!changed ? "Couldn’t change channel history on this device." :
        action === "clear" ? "Recent channels and playback choices cleared." :
        enabled ? "Channel history cleared and turned off." : "Channel history on.");
      return;
    }
    if (action === "forget") {
      status(panel.save(null) ? "Forgot this channel’s choices for next time." : "Couldn’t remove these choices on this device.");
      return;
    }
    const delay = action === "zero" ? 0 : options.delay.value() + (action === "earlier" ? -50 : 50);
    const current = () => turn === revision && !root.hidden && panel === options.current() &&
      visible === shown && !!visible?.current();
    const applied = await options.delay.apply(delay, current);
    if (!current()) return;
    if (!applied) return status("Audio delay unavailable for this source.");
    const saved = panel.save({ delay });
    if (refresh(delay === 0 || delay === 2000 ? "zero" : action))
      status(saved ? "Audio delay " + delay + " ms" : "Audio delay changed for this playback only.");
  });
  const key = (event: KeyboardEvent) => {
    if (root.hidden || event.altKey || event.ctrlKey || event.metaKey || event.isComposing) return false;
    const list = buttons();
    const index = list.findIndex(node => node === document.activeElement);
    if (["Enter", "Select", " "].includes(event.key)) {
      if (!event.repeat) list[index]?.click();
    } else if (event.key === "Tab") {
      focus(list[(index + (event.shiftKey ? -1 : 1) + list.length) % list.length]);
    } else if (/^Arrow(Up|Down|Left|Right)$/.test(event.key)) {
      const previous = event.key === "ArrowUp" || event.key === "ArrowLeft";
      const across = event.key === "ArrowLeft" || event.key === "ArrowRight";
      const picked = list[index]?.hasAttribute("data-station-pick");
      if (picked && !across) focus(previous ? row("close") : row("audio") ?? row("aspect"));
      else if (!picked && event.key === "ArrowUp" && index > 0 && root.querySelector("[data-station-pick]"))
        focus(root.querySelector("[data-station-pick]"));
      else focus(list[index + (previous ? -1 : 1)]);
    } else return false;
    return true;
  };
  return { refresh, retire, key };
}
