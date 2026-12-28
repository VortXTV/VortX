import { escapeHtml } from "../lib/dom";
import { soundSession, soundLimit } from "../lib/nightSound";
import { viewerLocal } from "../lib/viewerLocal";
import { liveIdentity, resolveWallStation, wallDevice, type WallStation } from "../lib/liveMultiview";
import { mountWallMedia } from "../lib/liveMultiviewMedia";
import { onSessionAuthority } from "../lib/vault";

const limitMessage = "Stream limit reached. Remove a channel or check the limit for this session.";
const issues = {
  unsupported: "Unsupported or protected channel. Choose a clear live HLS stream.",
  network: "Channel unavailable. Check your connection and retry.",
  decoder: "The device could not decode this channel. Try fewer streams.",
  blocked: "Playback was blocked. Retry or open this channel in Live.",
  device: "Multiview is unavailable on this device. Open one channel in Live.",
  offline: "You’re offline. Reconnect and retry.",
  duplicate: "This stream is already in another pane.",
  limit: limitMessage,
};
type Pane = {
  button: HTMLButtonElement;
  station?: WallStation;
  attempt?: AbortController;
  video?: HTMLVideoElement;
  address?: string;
  status: string;
  ready: boolean;
};
const control = (action: string, label: string, extra = "") =>
  `<button type="button" class="chip" data-wall="${action}" ${extra}>${label}</button>`;

export function openMultiview(trigger: HTMLElement, stations: WallStation[], admitted: () => boolean, dismissed: () => void) {
  const dialog = document.createElement("dialog");
  dialog.id = "live-multiview";
  dialog.setAttribute("role", "dialog");
  dialog.setAttribute("aria-modal", "true");
  dialog.setAttribute("aria-labelledby", "multiview-title");
  dialog.innerHTML = `<div class="multiview-shell">
    <div class="multiview-bar">
      ${control("back", "Close")}
      <h2 id="multiview-title">Multiview</h2>
      <div class="multiview-bar" role="group" aria-label="Layout" id="multiview-layout">
        ${control("two", "2 panes")}${control("four", "4 panes")}${control("larger", "Larger first pane")}
        ${control("limit", "Stream limit")}
      </div>
    </div>
    <p id="multiview-note" role="status" aria-live="polite"></p>
    <div class="multiview-grid">
      ${[0, 1, 2, 3].map(i => `<button type="button" class="multiview-pane" data-wall="pane" data-index="${i}">
        <span class="multiview-picture"></span><span class="multiview-caption"><strong></strong><span role="status"></span></span>
      </button>`).join("")}
    </div>
    <div class="multiview-bar" id="multiview-actions" role="group">
      <strong id="multiview-selection"></strong>
      ${control("choose", "Choose channel")}${control("listen", "Listen")}${control("expand", "Full screen")}
      ${control("retry", "Retry")}${control("swap", "Swap with first")}${control("replace", "Replace")}${control("remove", "Remove")}
    </div>
    <section id="multiview-panel" hidden></section>
  </div>`;
  const get = <T extends HTMLElement = HTMLElement>(selector: string) => dialog.querySelector<T>(selector)!;
  const action = (key: string) => get<HTMLButtonElement>('[data-wall="' + key + '"]');
  const grid = get(".multiview-grid"), panel = get("#multiview-panel"), note = get("#multiview-note");
  const panes: Pane[] = [...grid.querySelectorAll("button")].map(button => ({ button, ready: false, status: "" }));
  const ceilings = new Map<string, number>();
  let selected = panes[0], audible: Pane | undefined;
  let layout = 2, expanded = false, larger = false, allowed = 1, decoderCap = 4;
  let closed = false, returning: HTMLElement | undefined, page = 0;
  const device = wallDevice();
  const cap = () => Math.min(decoderCap, wallDevice().ceiling);
  const active = () => panes.filter(p => p.attempt);
  // A withdrawn station has no slot. It cannot revoke a different station's viewing rights.
  const providerCap = (provider: string) => Math.min(ceilings.get(provider) ?? 4,
    ...active().filter(p => p.station?.provider === provider).map(p => p.station!.limit()).filter(n => n > 0));
  const retireEvents = ["pagehide", "hashchange", "vortx:profile-changed", "vortx:addons-changed"];
  const observer = new MutationObserver(check);
  const unsubscribe = onSessionAuthority(close);
  const timer = window.setInterval(check, 2000);
  const notify = (message: string) => { note.textContent = message; };
  const sound = soundSession(viewerLocal("night-sound"), () => {
    if (audible?.video && !limitAudio(audible.video)) mute();
  });
  function limitAudio(video: HTMLVideoElement) {
    const limit = soundLimit(sound.state());
    if (limit === 1 || video.volume <= limit) return true;
    try { video.volume = limit; } catch { /* Check the actual output. */ }
    if (video.volume <= limit) return true;
    notify("This device cannot apply the player volume limit. Audio stays muted.");
    return false;
  }
  function mute() {
    audible = undefined;
    for (const pane of panes) if (pane.video) pane.video.muted = true;
  }
  function stop(pane: Pane) {
    if (audible === pane) audible = undefined;
    const { video, attempt } = pane;
    pane.attempt = undefined;
    pane.ready = false;
    pane.video = undefined;
    pane.address = undefined;
    if (video) video.muted = true;
    attempt?.abort();
    if (video) {
      video.pause();
      video.removeAttribute("src");
      video.load();
      video.remove();
    }
  }
  function close() {
    if (closed) return;
    closed = true;
    observer.disconnect();
    window.clearInterval(timer);
    sound.dispose();
    unsubscribe();
    mute();
    panes.forEach(stop);
    document.removeEventListener("keydown", keydown, true);
    document.removeEventListener("visibilitychange", check);
    for (const event of retireEvents) window.removeEventListener(event, close);
    for (const event of ["storage", "offline", "online"]) window.removeEventListener(event, check);
    device.link?.removeEventListener?.("change", check);
    dialog.remove();
    dismissed();
  }
  function current() {
    if (closed) return false;
    if (document.hidden || !dialog.isConnected || !trigger.isConnected || !admitted() ||
        document.getElementById("player")?.classList.contains("hidden") === false) {
      close();
      return false;
    }
    return true;
  }
  function check() {
    if (!current()) return;
    const capacity = cap();
    const counts = new Map<string, number>();
    let kept = 0, changed = false;
    for (const pane of active()) {
      const station = pane.station!;
      const count = counts.get(station.provider) ?? 0;
      if (kept < capacity && station.limit() && count < providerCap(station.provider)) {
        kept++;
        counts.set(station.provider, count + 1);
        continue;
      }
      stop(pane);
      pane.status = capacity ? issues.limit : issues.offline;
      notify(pane.status);
      changed = true;
    }
    if (changed) paint();
  }

  function pressed(button: HTMLElement, on: boolean) {
    button.classList.toggle("selected", on);
    button.setAttribute("aria-pressed", String(on));
  }
  function paint() {
    const position = panes.indexOf(selected);
    const choosing = !panel.hidden;
    dialog.setAttribute("data-expanded", String(expanded && !choosing));
    note.hidden = choosing || expanded;
    grid.setAttribute("aria-hidden", String(choosing));
    action("back").textContent = choosing || expanded ? "Back" : "Close";
    get("#multiview-layout").hidden = choosing || expanded;
    pressed(action("two"), layout === 2);
    pressed(action("four"), layout === 4);
    action("larger").hidden = layout !== 2;
    pressed(action("larger"), larger);
    action("limit").textContent = "Stream limit · " + Math.min(allowed, cap());
    grid.setAttribute("data-large", String(layout === 2 && larger && !expanded));
    grid.setAttribute("data-count", String(expanded ? 1 : layout));
    for (const [i, pane] of panes.entries()) {
      const button = pane.button;
      button.setAttribute("data-index", String(i));
      button.style.order = String(i);
      button.disabled = choosing;
      button.hidden = expanded ? pane !== selected : i >= layout;
      button.classList.toggle("is-audible", pane === audible);
      pressed(button, selected === pane);
      const name = `${i + 1} · ${pane.station?.label ?? "Choose channel"}`;
      const state = pane.status + (pane.ready ? pane === audible ? " · Sound on" : " · Muted" : "");
      button.querySelector("strong")!.textContent = name;
      button.querySelector('[role="status"]')!.textContent = state;
      const intent = pane.ready ? pane === audible ? "Mute" : "Listen" : "Select";
      button.setAttribute("aria-label", [intent, "Pane " + name, state].filter(Boolean).join(", "));
    }
    const selection = "Pane " + (position + 1);
    const actions = get("#multiview-actions");
    actions.hidden = choosing;
    actions.setAttribute("aria-label", selection + " controls");
    get("#multiview-selection").textContent = selection;
    action("choose").hidden = !!selected.station;
    action("listen").hidden = !selected.ready;
    action("listen").textContent = audible === selected ? "Mute" : "Listen";
    action("retry").hidden = !selected.station || !!selected.attempt;
    action("replace").hidden = action("remove").hidden = !selected.station || expanded;
    action("swap").hidden = !position || expanded || !selected.station;
    action("expand").hidden = !selected.station;
    action("expand").textContent = expanded ? "Show all" : "Full screen";
  }

  function closePanel() {
    panel.hidden = true;
    panel.innerHTML = "";
    paint();
    (returning?.isConnected && !returning.closest("[hidden]") ? returning : selected.button).focus();
    returning = undefined;
  }
  function back() {
    if (!panel.hidden) return closePanel();
    if (expanded) {
      expanded = false;
      paint();
      selected.button.focus();
      return;
    }
    const restore = current();
    close();
    if (restore) trigger.focus({ preventScroll: true });
  }
  function choose(button: HTMLElement) {
    mute();
    returning = button;
    panel.hidden = false;
    page = 0;
    panel.innerHTML = `<h3>Choose a channel for pane ${panes.indexOf(selected) + 1}</h3>
      <p>Play checks the selected channel for a direct, unencrypted live HLS stream. Playback starts muted.</p>
      <label>Search channels <input id="multiview-search" type="search" maxlength="100" autocomplete="off"></label>
      <div id="multiview-list" class="multiview-list"></div>`;
    get("#multiview-search").addEventListener("input", () => { page = 0; choices(); });
    choices();
    paint();
    (action("play") ?? get("#multiview-search")).focus();
  }
  function choices() {
    const query = get<HTMLInputElement>("#multiview-search").value?.trim().slice(0, 100).toLowerCase() || "";
    const visible = stations.filter(station => !panes.some(p => p.station === station) &&
      station.label.toLowerCase().includes(query) && station.limit() > 0);
    const start = page * 24;
    get("#multiview-list").innerHTML = (visible.length ? "" : "<p>No other matching channels.</p>") +
      (page > 0 ? control("prev", "Previous channels") : "") +
      visible.slice(start, start + 24).map(station => control("play", "Play · " + escapeHtml(station.label),
        'data-choice="' + stations.indexOf(station) + '"')).join("") +
      (visible.length > start + 24 ? control("next", "More channels") : "");
  }
  function limits(button: HTMLElement) {
    returning = button;
    panel.hidden = false;
    const maximum = cap();
    panel.innerHTML = `<h3>Concurrent streams</h3>
      <p>Confirm how many streams your providers allow at once. This applies only while Multiview is open.
        Provider and device limits still apply. Multiview currently caps this device at ${maximum}.</p>
      <div class="multiview-bar">${[1, 2, 3, 4].map(n => control("confirm", n === 1 ? "One stream" : "Allow " + n + " streams",
        'data-limit="' + n + '" aria-pressed="' + (allowed === n) + '" ' + (n > maximum ? "disabled" : ""))).join("")}</div>`;
    paint();
    (maximum ? action("confirm") : action("back")).focus();
  }

  function listen(pane: Pane) {
    const turnOn = audible !== pane;
    mute();
    if (turnOn && pane.ready && pane.video && !pane.video.paused && !pane.video.mediaKeys && current()) {
      sound.refresh();
      if (!limitAudio(pane.video)) return;
      audible = pane;
      pane.video.muted = false;
    }
  }
  async function play(pane: Pane, station: WallStation) {
    if (!current() || panes.some(p => p !== pane && p.station === station)) return;
    if (!panel.hidden) closePanel();
    const others = active().filter(p => p !== pane);
    const provider = station.provider;
    const max = () => Math.min(providerCap(provider), station.limit());
    const count = () => active().filter(p => p !== pane && p.station?.provider === provider).length;
    if (!cap()) return notify(issues.offline);
    if (others.length >= Math.min(allowed, cap()) || count() >= max()) return notify(limitMessage);
    mute();
    stop(pane);
    pane.station = station;
    const attempt = pane.attempt = new AbortController();
    const owns = () => !attempt.signal.aborted && pane.attempt === attempt && current();
    const mayRead = () => {
      if (!owns()) return false;
      if (count() >= station.limit()) check();
      return pane.attempt === attempt;
    };
    const restrict = (limit: number) => {
      if (!owns()) return;
      ceilings.set(provider, Math.min(max(), limit));
      check();
    };
    const fail = (reason: keyof typeof issues) => {
      if (!owns()) return;
      if (reason === "decoder") decoderCap = Math.min(decoderCap, Math.max(1, active().length - 1));
      stop(pane);
      pane.status = issues[reason];
      notify(pane.status);
      paint();
    };
    let timeout = 0;
    const wait = () => {
      window.clearTimeout(timeout);
      timeout = window.setTimeout(() => fail("network"), 25_000);
    };
    attempt.signal.addEventListener("abort", () => window.clearTimeout(timeout), { once: true });
    wait();
    pane.status = "Connecting…";
    notify("Choose a playing pane to hear it.");
    paint();
    pane.button.focus();
    try {
      const decoder = await import("hls.js");
      if (!owns()) return;
      if (!decoder.default.isSupported()) return fail("device");
      if (count() >= max() || active().length > cap()) return fail("limit");
      const source = await resolveWallStation(station, mayRead, attempt.signal, restrict);
      if (!owns()) return;
      if (!source) return fail("unsupported");
      restrict(source.limit);
      if (!owns()) return;
      if (count() >= max() || active().length > cap()) return fail("limit");
      const address = liveIdentity(source.url);
      if (panes.some(other => other.address === address)) return fail("duplicate");
      pane.address = address;
      const video = pane.video = document.createElement("video");
      video.defaultMuted = video.muted = video.playsInline = true;
      video.disablePictureInPicture = video.disableRemotePlayback = true;
      video.setAttribute("aria-hidden", "true");
      pane.button.querySelector(".multiview-picture")!.appendChild(video);
      video.addEventListener("playing", () => {
        if (!owns()) return;
        if (video.mediaKeys || !(video.readyState >= 2 && video.videoWidth > 0 && video.videoHeight > 0))
          return fail("unsupported");
        window.clearTimeout(timeout);
        pane.ready = true;
        pane.status = "Live";
        paint();
      });
      const buffering = () => {
        if (!owns() || !pane.ready) return;
        if (pane === audible) mute();
        pane.ready = false;
        pane.status = "Buffering…";
        wait();
        paint();
      };
      video.addEventListener("waiting", buffering);
      video.addEventListener("pause", buffering);
      video.addEventListener("error", () => fail(video.error?.code === 3 ? "decoder" : "network"));
      video.addEventListener("ended", () => fail("network"));
      video.addEventListener("encrypted", () => fail("unsupported"));
      video.addEventListener("volumechange", () => {
        if (!video.muted && (!owns() || pane !== audible || !limitAudio(video))) video.muted = true;
      });
      mountWallMedia(decoder, video, source.url, attempt.signal, mayRead, fail, restrict);
    } catch { fail("network"); }
  }

  dialog.addEventListener("click", event => {
    event.stopPropagation();
    const button = (event.target as HTMLElement).closest<HTMLButtonElement>("[data-wall]");
    if (!button || !dialog.contains(button) || button.disabled || button.closest("[hidden]") || !current()) return;
    const { wall, index, choice, limit } = button.dataset;
    switch (wall) {
      case "back": return back();
      case "limit": return limits(button);
      case "confirm": {
        const n = Number(limit);
        if (n > cap() || n < active().length) {
          get("h3").textContent = "Remove a channel before lowering the limit.";
          return;
        }
        allowed = n;
        notify("Stream limit set for this session. Choose a channel to start.");
        return closePanel();
      }
      case "two":
        if (panes.slice(2).some(p => p.station)) return notify("Remove or swap the channels in panes 3 and 4 first.");
        mute();
        if (panes.indexOf(selected) >= 2) selected = panes[0];
        layout = 2;
        break;
      case "four": mute(); layout = 4; break;
      case "larger": larger = !larger; break;
      case "pane":
        selected = panes[Number(index)];
        if (!selected.station) return choose(button);
        if (selected.ready) listen(selected);
        else mute();
        break;
      case "listen": listen(selected); break;
      case "swap": {
        mute();
        const target = panes.indexOf(selected);
        [panes[0], panes[target]] = [selected, panes[0]];
        break;
      }
      case "expand": expanded = !expanded; break;
      case "choose":
      case "replace": return choose(button);
      case "next":
      case "prev":
        page += wall === "next" ? 1 : -1;
        choices();
        action("play").focus();
        return;
      case "play": return void play(selected, stations[Number(choice)]);
      case "retry": if (selected.station) void play(selected, selected.station); return;
      case "remove":
        mute();
        stop(selected);
        selected.status = "";
        selected.station = undefined;
        expanded = false;
        notify("Channel removed.");
        break;
    }
    paint();
    if (button.closest("[hidden]")) selected.button.focus();
  });
  function keydown(event: KeyboardEvent) {
    if (event.defaultPrevented || event.isComposing || !current()) return;
    if (event.key === "Escape" || event.key === "BrowserBack" || event.key === "GoBack" ||
        (event.key === "Backspace" && document.activeElement?.tagName !== "INPUT")) {
      event.preventDefault();
      event.stopImmediatePropagation();
      if (!event.repeat) back();
    } else if (event.key === "Tab") {
      const controls = [...dialog.querySelectorAll<HTMLElement>("button:not([disabled]), input")].filter(node => !node.closest("[hidden]"));
      const i = controls.findIndex(node => node === document.activeElement);
      event.preventDefault();
      controls[(i + (event.shiftKey ? -1 : 1) + controls.length) % controls.length].focus();
    } else if (event.repeat && (event.key === "Enter" || event.key === " ") && document.activeElement?.tagName !== "INPUT") {
      event.preventDefault();
      event.stopImmediatePropagation();
    }
  }
  dialog.addEventListener("cancel", event => { event.preventDefault(); back(); });
  dialog.addEventListener("close", close);
  document.getElementById("live-root")!.appendChild(dialog);
  if (typeof dialog.showModal === "function") dialog.showModal();
  else dialog.setAttribute("open", "");
  document.addEventListener("keydown", keydown, true);
  document.addEventListener("visibilitychange", check);
  for (const event of retireEvents) window.addEventListener(event, close);
  for (const event of ["storage", "offline", "online"]) window.addEventListener(event, check);
  device.link?.addEventListener?.("change", check);
  observer.observe(document.body, { childList: true, subtree: true, attributes: true, attributeFilter: ["class"] });
  notify(!stations.length ? "No eligible channels in this view." : !cap() ? issues.offline :
    "Choose a channel. One stream is allowed until you confirm a higher limit.");
  paint();
  selected.button.focus();
  return close;
}
