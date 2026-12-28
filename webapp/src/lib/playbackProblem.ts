import { onProfilesChange } from "./profiles";
import { outputRoute } from "./webPlaybackInfo";
import { elapsedLabel, MARK_LIMIT, problemTimeline, type PlaybackReading } from "./problemTimeline";
import { onSessionAuthority } from "./vault";
import { viewerLocal, viewerStorageChanged } from "./viewerLocal";

interface Controls {
  current(): boolean;
  beforeOpen(terminal: boolean, from?: HTMLElement): boolean | (() => void);
  restore(): void;
}
type Source = { video: HTMLVideoElement; live?: boolean; failed(): boolean } | { desktop: () => PlaybackReading };

const mediaEvents = ["loadstart", "playing", "waiting", "stalled", "pause", "seeking", "seeked", "ended", "error"];
function reading(video: HTMLVideoElement, started: boolean, event?: string): PlaybackReading {
  const state = video.error || event === "error" ? "Failed" : video.ended ? "Ended" : video.seeking ? "Seeking" :
    !started && video.readyState < 3 ? "Starting" : video.paused ? "Paused" :
    video.readyState < 3 || event === "waiting" ? "Waiting" : "Playing";
  return { state, seconds: video.readyState > 0 ? video.currentTime : undefined, route: outputRoute(video) };
}

/** The same recorder is mounted on the browser/TV stage and the desktop overlay. No media
 *  listeners, measurements, clock or desktop detail requests until a viewer confirms Start. */
export function mountPlaybackProblem(host: HTMLElement, source: Source, controls: Controls) {
  const opener = host.querySelector<HTMLButtonElement>("[data-problem-open]");
  if (!opener || typeof window === "undefined") return;
  const viewer = viewerLocal("playback-sample");
  if (!viewer) return;
  const tv = document.documentElement.classList.contains("tv");
  const video = "video" in source ? source.video : undefined;
  let retired = false, started = false, timer = 0, generation = 0;
  let dialog: HTMLElement | undefined, strip: HTMLElement | undefined;
  let capture: ReturnType<typeof problemTimeline> | undefined;
  let report: string | undefined;
  let returnToSources: (() => void) | undefined;
  let returnToMenu: (() => void) | undefined;
  let decoder: PlaybackReading["decoder"];
  let lastPosition: number | undefined;
  let nativeState: PlaybackReading["state"] = "Transport ready";
  const hidden = new Set<HTMLElement>();
  opener.hidden = false;

  function dismiss(restore = true, back = false) {
    if (!dialog) return false;
    const body = dialog.querySelector("[data-problem-report]");
    if (body) body.textContent = "";
    dialog.remove();
    dialog = undefined;
    for (const node of hidden) node.inert = false;
    hidden.clear();
    const leave = returnToSources ?? (back ? returnToMenu : undefined);
    returnToSources = returnToMenu = undefined;
    if (restore && allowed()) {
      if (leave) leave();
      else controls.restore();
    }
    return true;
  }
  const back = () => dismiss(true, true);
  function release() {
    if (timer) window.clearInterval(timer);
    timer = 0;
    for (const type of mediaEvents) video?.removeEventListener(type, media);
    generation++;
    capture = decoder = lastPosition = undefined;
    nativeState = "Transport ready";
    started = false;
    if (strip) strip.textContent = "";
    strip?.remove();
    strip = undefined;
  }
  function discard() {
    dismiss(false);
    release();
    report = undefined;
    returnToSources = undefined;
    opener!.textContent = "Record a problem";
  }
  function hide() {
    const leave = returnToSources;
    discard();
    if (!retired && controls.current() && viewer!.current()) leave?.();
  }
  function dispose() {
    if (retired) return;
    retired = true;
    discard();
    if (controls.current()) opener!.hidden = true;
    opener!.removeEventListener("click", open);
    offSession();
    offProfile();
    window.removeEventListener("storage", storage);
    window.removeEventListener("pagehide", discard);
    window.removeEventListener("vortx:profile-changed", dispose);
    window.removeEventListener("vortx:library-changed", revalidate);
    window.removeEventListener("vortx:addons-changed", revalidate);
    document.removeEventListener("visibilitychange", visibility);
  }
  function allowed() {
    if (retired) return false;
    if (document.hidden) { hide(); return false; }
    if (!opener!.isConnected || !host.contains(opener!) || !viewer!.current() || !controls.current()) {
      dispose();
      return false;
    }
    return true;
  }
  const storage = (event: StorageEvent) => { if (viewerStorageChanged(event)) dispose(); };
  const visibility = () => { if (document.hidden) hide(); };
  const offSession = onSessionAuthority(dispose);
  // A blocked projection can withdraw the viewer without a profile switch.
  // Ordinary library edits and add-on refreshes leave the current viewer intact.
  const revalidate = () => { if (!viewer.current()) dispose(); };
  const offProfile = onProfilesChange(revalidate);
  window.addEventListener("vortx:library-changed", revalidate);
  window.addEventListener("vortx:addons-changed", revalidate);
  window.addEventListener("storage", storage);
  window.addEventListener("pagehide", discard);
  window.addEventListener("vortx:profile-changed", dispose);
  document.addEventListener("visibilitychange", visibility);

  function makeStrip(html: string) {
    const node = document.createElement("div");
    node.className = "pl-problem-bar";
    node.setAttribute("role", "group");
    node.setAttribute("aria-label", "Playback problem");
    node.innerHTML = html;
    node.addEventListener("keydown", localKey);
    host.appendChild(node);
    strip = node;
    return node;
  }
  function finish() {
    if (!capture || !allowed()) return;
    report = capture.report();
    const focus = strip?.contains(document.activeElement);
    release();
    opener!.textContent = "Review playback report";
    const bar = makeStrip('<button type="button" data-problem-review aria-haspopup="dialog">Review report</button>');
    const review = bar.querySelector("button")!;
    review.addEventListener("click", () => { if (strip === bar) open(); });
    if (focus) review.focus();
  }
  function sample(event?: string, mark = false, progress = false) {
    if (!capture || !allowed()) return;
    if (capture.expired()) return finish();
    const value = "video" in source ? reading(source.video, started, source.failed() ? "error" : event)
      : { ...source.desktop(), decoder };
    // The native transport can accept commands while a stream is still loading.
    // Only compare fresh, session-bound positions on the same side of a pause or seek.
    if ("desktop" in source) {
      if (value.state !== "Transport ready") {
        lastPosition = undefined;
        nativeState = "Transport ready";
      } else {
        const seconds = value.seconds;
        if (progress && typeof seconds === "number" && seconds >= 0 && seconds <= 604800) {
          nativeState = lastPosition === undefined || seconds < lastPosition ? "Position received" :
            seconds === lastPosition ? "Waiting" : "Playing";
          lastPosition = seconds;
        }
        value.state = nativeState;
      }
    }
    if (value.state === "Playing") started = true;
    const result = capture.observe(value, mark, progress || event === "stop");
    if (result.full) return finish();
    const elapsed = strip!.querySelector("[data-problem-elapsed]")!;
    const label = elapsedLabel(result.elapsed);
    if (elapsed.textContent !== label) elapsed.textContent = label;
    if (mark) {
      const notice = strip!.querySelector("[data-problem-notice]")!;
      notice.textContent = "Mark " + result.marks + " at " + elapsedLabel(result.elapsed, true);
      if (result.marks === MARK_LIMIT) {
        notice.textContent += " · Limit reached";
        strip!.querySelector<HTMLButtonElement>("[data-problem-mark]")!.disabled = true;
        strip!.querySelector<HTMLButtonElement>("[data-problem-stop]")!.focus();
      }
    }
  }
  function media(event: Event) { sample(event.type); }
  function start() {
    if (!allowed() || capture || report) return;
    dismiss(false);
    capture = problemTimeline("desktop" in source, "live" in source && !!source.live);
    opener!.textContent = "Stop and review";
    const bar = makeStrip('<span>Recording <span role="timer" aria-live="off" data-problem-elapsed></span></span>' +
      '<button type="button" data-problem-mark aria-keyshortcuts="R">Mark problem</button>' +
      '<button type="button" data-problem-stop aria-haspopup="dialog">Stop</button>' +
      '<span role="status" data-problem-notice></span>');
    const mark = bar.querySelector<HTMLButtonElement>("[data-problem-mark]")!;
    mark.addEventListener("click", () => { if (strip === bar && !mark.disabled) sample(undefined, true); });
    bar.querySelector("[data-problem-stop]")!.addEventListener("click", () => { if (strip === bar) open(); });
    for (const type of mediaEvents) video?.addEventListener(type, media);
    timer = window.setInterval(() => sample(), 1000);
    sample();
    if (strip === bar) mark.focus({ preventScroll: true });
  }

  async function copy(panel: HTMLElement) {
    if (panel !== dialog || !report || !allowed()) return;
    let message = "Report copied.";
    try { await navigator.clipboard.writeText(report); }
    catch { message = "Copy unavailable. You can still review the report here."; }
    if (panel === dialog && allowed()) panel.querySelector('[role="status"]')!.textContent = message;
  }
  function open(event?: Event) {
    if (dialog || !allowed()) return;
    const parent = controls.beforeOpen(!!returnToSources, event ? opener! : undefined);
    if (!parent) return;
    if (capture) { sample("stop"); finish(); }
    if (!allowed()) return;
    const panel = document.createElement("section");
    panel.setAttribute("data-problem-dialog", "");
    panel.className = "pl-menu pl-info pl-problem";
    panel.setAttribute("role", "dialog");
    panel.setAttribute("aria-modal", "true");
    panel.setAttribute("aria-labelledby", "pl-problem-title");
    panel.setAttribute("aria-describedby", "pl-problem-note");
    let canCopy = false;
    try { canCopy = !!report && !tv && typeof navigator.clipboard?.writeText === "function"; }
    catch { /* A host can restrict access to the clipboard. Keep local review available. */ }
    panel.innerHTML = '<h2 id="pl-problem-title">' + (report ? "Playback report" : "Record a problem") + '</h2>' +
      (report ? '<p id="pl-problem-note">Only on this device. Closing or hiding the player clears this report.</p>' +
        '<pre data-problem-report tabindex="0" aria-label="Playback timeline"></pre><span role="status"></span>' :
        '<p id="pl-problem-note">Record player state, timing, position changes, audio route and decoder type for up to 30 minutes on this device. No video, audio, titles or links. Nothing is sent.</p>' +
        '<p>Choose Mark problem' + (tv ? " or press OK on the picture" : " or press R") + ' as it happens. Stop to review or discard. Leaving this player or hiding the app clears the recording.</p>') +
      '<div><button type="button" data-problem-close>' + (report ? "Close" : "Cancel") + '</button>' +
      (report ? (canCopy ? '<button type="button" data-problem-copy>Copy report</button>' : "") +
        '<button type="button" data-problem-discard>Discard</button>' :
        '<button type="button" data-problem-start>Start recording</button>') + '</div>';
    if (report) panel.querySelector("[data-problem-report]")!.textContent = report;
    const close = panel.querySelector<HTMLButtonElement>("[data-problem-close]")!;
    if (returnToSources) close.textContent = "Continue to sources";
    close.addEventListener("click", () => { if (dialog === panel) dismiss(); });
    panel.querySelector("[data-problem-start]")?.addEventListener("click", () => { if (dialog === panel) start(); });
    panel.querySelector("[data-problem-copy]")?.addEventListener("click", () => void copy(panel));
    panel.querySelector("[data-problem-discard]")?.addEventListener("click", () => {
      if (dialog !== panel || !allowed()) return;
      const leave = returnToSources;
      discard();
      if (leave) leave();
      else controls.restore();
    });
    for (const child of Array.from(host.children)) {
      if (child instanceof HTMLElement && !child.inert && child.tagName !== "VIDEO") {
        child.inert = true;
        hidden.add(child);
      }
    }
    panel.addEventListener("keydown", localKey);
    returnToMenu = typeof parent === "function" ? parent : undefined;
    dialog = host.appendChild(panel);
    close.focus({ preventScroll: true });
  }
  opener.addEventListener("click", open);

  // A failed native start removes the transport key handler. Keep keyboard access local to the sheet.
  function localKey(event: KeyboardEvent) {
    if (!event.defaultPrevented && key(event)) {
      event.preventDefault();
      event.stopPropagation();
    }
  }
  const navigate = (action: string, repeat: boolean) => {
    const active = dialog ?? strip;
    if (!active || (!dialog && !active.contains(document.activeElement)) || !allowed()) return false;
    if (!dialog && action === "moveDown") { controls.restore(); return true; }
    const reportBody = active.querySelector<HTMLElement>("[data-problem-report]");
    if (reportBody && (action === "moveUp" || action === "moveDown")) {
      reportBody.scrollTop += (action === "moveUp" ? -1 : 1) * Math.max(48, reportBody.clientHeight * 0.7);
      return true;
    }
    const buttons = Array.from(active.querySelectorAll<HTMLButtonElement>("button:not([disabled])"));
    const index = buttons.findIndex(button => button === document.activeElement);
    if (action === "select") { if (!repeat) buttons[index]?.click(); }
    else if (["moveRight", "moveLeft", "moveUp", "moveDown"].includes(action)) {
      const delta = action === "moveRight" || action === "moveDown" ? 1 : -1;
      buttons[(index + delta + buttons.length) % buttons.length]?.focus();
    } else return !!dialog;
    return true;
  };
  const key = (event: KeyboardEvent) => {
    if (event.altKey || event.ctrlKey || event.metaKey) return false;
    const name = event.key;
    if (dialog && ["Escape", "Backspace", "GoBack"].includes(name)) {
      if (!event.repeat) back();
      return true;
    }
    if (dialog && name === "Tab") return navigate(event.shiftKey ? "moveLeft" : "moveRight", false);
    if (event.shiftKey) return false;
    if (!dialog && capture && !document.activeElement?.closest(".pl-menu")) {
      const ok = tv && document.activeElement === host && (name === "Enter" || name === "Select");
      const focusMark = tv && document.activeElement?.matches(".pl-bar button") && name === "ArrowUp";
      if (ok || focusMark || name === "r" || name === "R") {
        if (!event.repeat && allowed() && controls.beforeOpen(false)) {
          const mark = strip?.querySelector<HTMLButtonElement>("[data-problem-mark]");
          if (focusMark) (mark?.disabled ? strip?.querySelector<HTMLButtonElement>("[data-problem-stop]") : mark)?.focus();
          else mark?.click();
        }
        return true;
      }
    }
    if (["Enter", "Select", " "].includes(name)) return navigate("select", event.repeat);
    if (/^Arrow(Left|Right|Down|Up)$/.test(name)) return navigate("move" + name.slice(5), event.repeat);
    if (dialog && (name === "PageUp" || name === "PageDown")) return navigate(name === "PageUp" ? "moveUp" : "moveDown", event.repeat);
    return false;
  };

  return {
    panel: () => dialog, dismiss, back, dispose, key, gamepad: navigate,
    sample: (progress = false) => sample(undefined, false, progress),
    mediaFailed: () => sample("error"),
    reviewFailure(leave: () => void) {
      if (!allowed()) return false;
      if (returnToSources) return true;
      if (!capture) return false;
      // The player's error handler can run before the recorder's media listener.
      sample("error");
      finish();
      if (!report) return false;
      returnToSources = leave;
      open();
      if (!dialog) returnToSources = undefined;
      return !!dialog;
    },
    failed: () => { sample("error"); finish(); },
    desktopDetails() {
      if (!capture || !allowed()) return;
      if (capture.expired()) return finish();
      const active = generation;
      return (category: PlaybackReading["decoder"]) => {
        if (active !== generation || !capture || !allowed()) return;
        decoder = category;
        sample();
      };
    },
  };
}
