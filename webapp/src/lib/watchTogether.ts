import { setText } from "./domText";
import { formatMediaTime } from "./playerTimeLabel";
import { onSessionAuthority } from "./vault";
import { viewerStorageChanged } from "./viewerLocal";

type Point = { positionMs: number; durationMs: number; paused: boolean };
type Player = {
  current(): boolean;
  read(): Point | null | Promise<Point | null>;
  seekable(targetMs: number): boolean;
  seek(targetMs: number, from: Point): boolean | Promise<boolean>;
  cancelSeekCheck?(): void;
  pause(paused: boolean): Promise<void>;
  finish(): void;
};

function label(ms: number): string {
  return formatMediaTime(ms / 1000) + (ms % 1000 ? "." + String(ms % 1000).padStart(3, "0") : "");
}

function parse(text: string): number {
  if (!/^\d{1,6}(?::[0-5]\d){0,2}(?:\.\d{1,3})?$/.test(text.trim())) return NaN;
  return Math.round(text.trim().split(":").reduce((time, part) => 60 * time + Number(part), 0) * 1000);
}

// Two people agree on a timestamp in person. Only the mounted player is touched.
// The guide has no access to the title, source, account, storage or room transport.
export function mountWatchTogether(menu: HTMLElement, player: Player) {
  const root = document.createElement("div");
  root.className = "pl-together";
  root.hidden = true;
  const row = (key: string, title: string, attrs = "") =>
    `<button type="button" class="pl-menu-item" data-together="${key}" role="menuitem" ${attrs}>${title}</button>`;
  root.innerHTML = row("tools", "Watch together · In person", 'aria-expanded="false" aria-controls="pl-together"') +
    `<div id="pl-together" role="group" aria-label="Watch together in person" hidden>
      <div class="pl-menu-empty">Open the same film or episode on both screens at 1×. This only controls this screen. No online room or sharing.</div>
      ${row("capture", "Pause and use this time")}
      <label class="pl-menu-item">Agreed time<input type="text" data-together="time" aria-label="Agreed time"
        aria-describedby="pl-together-format" maxlength="16" spellcheck="false" autocomplete="off" autocorrect="off"></label>
      <div class="pl-menu-empty" id="pl-together-format">Enter seconds, minutes:seconds or hours:minutes:seconds. Agree on the same scene if your versions differ.</div>
      <div class="pl-menu-h" data-together="offset" role="status" aria-live="polite"></div>
      ${row("behind", "Back 250 ms")}${row("ahead", "Ahead 250 ms")}${row("reset", "Reset offset")}
      <div class="pl-menu-empty">Offset applies to the next match on this screen only, up to 2 seconds either way. It clears when you leave the video.</div>
      ${row("match", "Match time and pause")}
      <div class="pl-menu-empty">When both screens are paused at the agreed time, start the countdown together.</div>
      ${row("start", "Play in 3 seconds")}
      <div class="pl-menu-empty" data-together="status" role="status" aria-live="polite" aria-atomic="true"></div>
    </div>`;
  menu.insertBefore(root, menu.querySelector("#pl-menu-choices"));
  const get = (name: string) => root.querySelector<HTMLElement>(`[data-together="${name}"]`)!;
  const tools = get("tools"), body = root.querySelector<HTMLElement>("#pl-together")!;
  const field = get("time") as HTMLInputElement;
  const note = (message: string) => setText(get("status"), message);
  let offset = 0, revision = 0, disposed = false, busy = false;
  let timer: number | undefined;
  const current = () => !disposed && root.isConnected && !document.hidden && !menu.hidden && player.current();
  const active = (token: number) => token === revision && !root.hidden && !body.hidden && current();
  const preview = () => {
    const target = parse(field.value) + offset;
    const detail = offset === 0 ? "0 ms" : Math.abs(offset) + (offset < 0 ? " ms behind" : " ms ahead");
    setText(get("offset"), detail + (target >= 0 ? " · Target " + label(target) : ""));
    get("ahead").setAttribute("aria-disabled", String(offset === 2000));
    get("behind").setAttribute("aria-disabled", String(offset === -2000));
  };
  function cancel() {
    revision++;
    player.cancelSeekCheck?.();
    if (busy) note("");
    busy = false;
    if (timer === undefined) return;
    window.clearTimeout(timer);
    timer = undefined;
    setText(get("start"), "Play in 3 seconds");
    note("Countdown cancelled. Match again when ready.");
  }
  function close() {
    cancel();
    field.value = "";
    body.hidden = true;
    tools.setAttribute("aria-expanded", "false");
    note("");
  }
  function refresh() {
    if (disposed) return;
    root.hidden = !current();
    if (root.hidden && !body.hidden) close();
  }
  function matches(point: Point | null, target: number) {
    return point?.paused && Math.abs(point.positionMs - target) <= 100 && player.seekable(target);
  }
  function missed(point: Point, target: number) {
    return "This screen paused at " + label(point.positionMs) + ". Target was " + label(target) + ". " +
      (offset ? "Choose Reset offset, then " : "Choose ") + "Pause and use this time to agree on a new time, or try another scene.";
  }
  function countdown(token: number, target: number, duration: number) {
    const end = performance.now() + 3000;
    const tick = async () => {
      if (token !== revision) return;
      const left = end - performance.now();
      if (!active(token) || left < -500) return cancel();
      if (left > 0) {
        const seconds = Math.ceil(left / 1000);
        setText(get("start"), "Cancel countdown · " + seconds);
        note("Playing in " + seconds + "…");
        timer = window.setTimeout(() => void tick(), Math.min(1000, left));
        return;
      }
      try {
        const point = await player.read();
        if (token !== revision) return;
        if (!active(token) || point?.durationMs !== duration || !matches(point, target) || performance.now() > end + 500) return cancel();
        timer = undefined;
        busy = true;
        setText(get("start"), "Play in 3 seconds");
        note("Go!");
        await player.pause(false);
        if (active(token)) player.finish();
      } catch {
        if (active(token)) note("Playback didn’t start. Press Play on this screen.");
      } finally {
        if (token === revision) busy = false;
      }
    };
    void tick();
  }
  async function choose(action: string) {
    if (busy || !current() || root.hidden) return;
    if (action === "tools") {
      if (!body.hidden) return close();
      body.hidden = false;
      tools.setAttribute("aria-expanded", "true");
      field.value = "";
      preview();
      return;
    }
    if (body.hidden) return;
    if (timer !== undefined) return cancel();
    note("");
    if (action === "ahead" || action === "behind" || action === "reset") {
      offset = action === "reset" ? 0 : Math.max(-2000, Math.min(2000, offset + (action === "ahead" ? 250 : -250)));
      preview();
      return;
    }
    const token = ++revision;
    busy = true;
    try {
      const target = parse(field.value) + offset;
      let point = await player.read();
      if (!active(token)) return;
      if (!point) return note("Wait for playback to settle, then try again.");
      const duration = point.durationMs;
      if (action !== "capture" && (!Number.isSafeInteger(target) || target < 0 || parse(field.value) >= duration ||
          target >= duration - (duration > 30_000 ? 5000 : 1) || !player.seekable(target))) {
        return note("Enter a seekable time before the end of this video.");
      }
      if (action === "start") {
        if (!matches(point, target)) {
          return note("Match the time and pause before starting." + (point.paused ? " " + missed(point, target) : ""));
        }
        return countdown(token, target, duration);
      }
      if (!point.paused) {
        try { await player.pause(true); }
        catch {
          if (active(token)) note("Couldn’t confirm pause. Pause this screen, then try again.");
          return;
        }
        if (!active(token)) return;
        point = await player.read();
        if (!active(token)) return;
        if (!point?.paused || point.durationMs !== duration) return note("Pause this player first, then try again.");
      }
      if (action === "capture") {
        field.value = label(point.positionMs);
        preview();
        return note("Paused at " + field.value + ". Use this time on the other screen.");
      }
      if (action === "match" && player.seekable(target)) {
        note("Checking the new position…");
        const moved = await player.seek(target, point);
        if (!active(token)) return;
        if (!moved) return note("Couldn’t match this time. Try again.");
        const landing = await player.read();
        if (!active(token)) return;
        if (!landing?.paused || landing.durationMs !== duration) return note("Couldn’t confirm the new time. Wait for playback to settle, then check again.");
        if (!matches(landing, target)) return note(missed(landing, target));
        note("Paused at " + label(landing.positionMs) + ". Check the scene on both screens.");
      }
    } catch {
      if (active(token)) note("Playback changed. Check the time and try again.");
    } finally {
      if (token === revision) busy = false;
    }
  }
  root.addEventListener("click", event => {
    const button = (event.target as HTMLElement).closest<HTMLButtonElement>("button[data-together]");
    if (button && root.contains(button) && !button.closest("[hidden]") && button.getAttribute("aria-disabled") !== "true") {
      void choose(button.dataset.together!);
    }
  });
  field.addEventListener("input", () => { cancel(); note(""); preview(); });
  const storage = (event: StorageEvent) => { if (viewerStorageChanged(event)) dispose(); };
  const off = onSessionAuthority(dispose);
  // Another menu can open and return between countdown ticks. Retire the pending
  // action before its launcher hides this menu, including keyboard and remote focus.
  const leaveGuide = (event: Event) => {
    if ((busy || timer !== undefined) && !root.contains(event.target as Node)) cancel();
  };
  document.addEventListener("click", leaveGuide, true);
  document.addEventListener("focusin", leaveGuide, true);
  document.addEventListener("visibilitychange", refresh);
  window.addEventListener("blur", cancel);
  window.addEventListener("pagehide", cancel);
  window.addEventListener("vortx:profile-changed", dispose);
  window.addEventListener("storage", storage);
  function dispose() {
    if (disposed) return;
    disposed = true;
    close();
    off();
    document.removeEventListener("click", leaveGuide, true);
    document.removeEventListener("focusin", leaveGuide, true);
    document.removeEventListener("visibilitychange", refresh);
    window.removeEventListener("blur", cancel);
    window.removeEventListener("pagehide", cancel);
    window.removeEventListener("vortx:profile-changed", dispose);
    window.removeEventListener("storage", storage);
    root.remove();
  }
  return {
    close, refresh, dispose,
    interrupt() { if (busy || timer !== undefined) cancel(); },
    mediaChanged() { if (timer !== undefined) cancel(); },
    back() {
      if (body.hidden || !current()) return false;
      close();
      tools.focus();
      return true;
    },
  };
}
