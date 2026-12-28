import { escapeHtml } from "./dom";
import { dimensions } from "./playbackInfo";
import { playbackChoices, playbackOptions, type PlaybackOption } from "./playbackChoices";
import { onSessionAuthority } from "./vault";
import { viewerLocal, viewerStorageChanged } from "./viewerLocal";
import { webFrameCounts } from "./webPlaybackInfo";

function matches(query: string) {
  try { return window.matchMedia(query).matches === true; } catch { return false; }
}

// No source, decoding request or permission prompt. These hints describe one browser
// and one example of each format. They say nothing about an active audio/video path.
function inspect(desktop: boolean) {
  const tv = document.documentElement.classList.contains("tv");
  const coarse = matches("(pointer: coarse)");
  const viewport = dimensions(window.innerWidth, window.innerHeight);
  const contrast = matches("(prefers-contrast: more)");
  const hdr = matches("(dynamic-range: high)");
  const video = document.createElement("video");
  const support = (mime: string) => {
    try {
      const value = video.canPlayType(mime);
      if (value === "probably" || value === "maybe") return value;
      if (value === "") return "not advertised";
    } catch { /* Optional on older TV browsers. */ }
    return "unknown";
  };
  const formats = [
    ["H.264", 'video/mp4; codecs="avc1.42E01E"'], ["HEVC", 'video/mp4; codecs="hvc1.1.6.L93.B0"'],
    ["AV1", 'video/mp4; codecs="av01.0.04M.08"'], ["AAC", 'audio/mp4; codecs="mp4a.40.2"'],
  ].map(([label, mime]) => label + " · " + support(mime)).join("  /  ");
  const surface = desktop ? "Desktop · HTML video. The separate native player is untested." :
    tv ? "TV controls · HTML video." : "Browser · HTML video.";
  const display = [viewport ? viewport + " CSS pixels in this window" : "Window size unknown",
    coarse && "coarse pointer", contrast && "higher contrast requested"].filter(Boolean).join(" · ");
  return {
    surface, display, formats,
    range: hdr ? "The browser advertises high dynamic range." : "HDR output is unknown.",
    linger: tv ? "Allow more time to reach controls with the remote." : coarse ?
      "Allow more time to tap a control before it hides." : "Allow more time to navigate with a keyboard or pointer.",
    contrast: contrast ? "Match the request for higher contrast." : hdr ?
      "A solid backing helps keep labels legible over bright scenes." : "Keep controls readable as the picture changes.",
  };
}

const labels = {
  linger: ["Hide controls after", "3 seconds", "6 seconds"],
  contrast: ["Control background", "Standard", "Solid dark"],
  frames: ["Local seek thumbnails", "When available", "Off"],
} as const;

export function wirePlaybackCheck(host: HTMLElement, owner: { id: string; nativeBinding?: string }, desktop: boolean,
  stopSample: () => void) {
  const button = host.querySelector<HTMLButtonElement>('[data-action="playback-check"]');
  const panel = host.querySelector<HTMLElement>("#playback-check");
  if (!button || !panel) return;
  const viewer = viewerLocal("playback-choices");
  if (!viewer || viewer.id !== owner.id || viewer.binding !== owner.nativeBinding) {
    button.disabled = true;
    button.textContent = "Check unavailable";
    return;
  }
  const search = host.querySelector("#settings-search");
  const selected = new Set<PlaybackOption>();
  let choices: ReturnType<typeof playbackChoices>;
  let reasons: Record<PlaybackOption, string>;
  let disposed = false;
  const visible = () => !disposed && button.isConnected && !button.closest("[hidden]") && !document.hidden &&
    !document.getElementById("detail-host")?.classList.contains("active") &&
    document.getElementById("player")?.classList.contains("hidden") !== false && viewer.current();
  const close = (restore = false) => {
    if (panel.hidden) return;
    panel.hidden = true;
    panel.textContent = "";
    choices = undefined;
    selected.clear();
    button.setAttribute("aria-expanded", "false");
    button.textContent = "Run check";
    stopSample();
    if (restore && visible()) button.focus();
  };
  const retire = () => {
    close();
    button.disabled = true;
    button.textContent = "Reopen Settings";
  };
  const guard = () => {
    if (!viewer.current()) retire();
    else if (!visible()) close();
  };
  const storage = (event: StorageEvent) => {
    if (viewerStorageChanged(event)) retire();
    else if (event.key === viewer.key) close(panel.contains(document.activeElement));
  };

  const status = (message: string) => { panel.querySelector<HTMLElement>("[data-check-status]")!.textContent = message; };
  const preview = () => {
    panel.querySelectorAll<HTMLButtonElement>("[data-check-pick]").forEach(button => {
      const on = selected.has(button.dataset.checkPick as PlaybackOption);
      button.setAttribute("aria-pressed", String(on));
      button.textContent = on ? "Selected" : "Select";
    });
    const apply = panel.querySelector<HTMLButtonElement>("[data-check-apply]")!;
    apply.disabled = selected.size === 0;
    apply.textContent = selected.size ? `Apply selected (${selected.size})` : "Apply selected";
    return selected.size ? "Preview · " + [...selected].map(key => labels[key][0] + " → " + labels[key][2]).join(" · ") :
      "No changes selected.";
  };
  const renderOptions = () => {
    const options = panel.querySelector<HTMLElement>("[data-check-options]")!;
    if (!choices) {
      options.textContent = "Saved choices are unavailable. Check browser storage before making changes.";
      return;
    }
    options.innerHTML = playbackOptions.map(key => {
      const [label, before, after] = labels[key];
      const applied = choices!.active.has(key);
      const control = applied ? `data-check-undo="${key}" aria-label="Undo ${label}">Undo` :
        `data-check-pick="${key}" aria-pressed="false" aria-label="Select ${label}">Select`;
      return `<div class="pa-row">
        <div id="check-${key}"><strong>${label}</strong><span>${applied ? after + " · Undo restores " + before : before + " → " + after}</span>
        <p>${reasons[key]}</p></div>
        <button type="button" class="chip" aria-describedby="check-${key}" ${control}</button></div>`;
    }).join("") + '<div class="pa-row"><button type="button" class="chip" data-check-apply disabled>Apply selected</button></div>';
  };

  const open = () => {
    if (button.disabled || disposed) return;
    if (!visible()) return guard();
    if (!panel.hidden) return close(true);
    const advice = inspect(desktop);
    reasons = {
      linger: advice.linger, contrast: advice.contrast,
      frames: "Skip copying frames during web playback to reduce drawing work. Seek times and separate server previews stay available.",
    };
    choices = playbackChoices(viewer);
    if (!visible()) return retire();
    panel.innerHTML = `<div class="pa-row"><strong>Device playback check</strong>
      <button type="button" class="chip" data-check-close>Done</button></div>
      <h3>Observed here</h3><p>${escapeHtml(advice.surface)} ${escapeHtml(advice.display)}.</p>
      <p data-check-sample role="status">Local playback not tested. Use Test video below for a silent four-second H.264 sample.</p>
      <h3>Browser hints</h3><p>Example MP4 formats · ${advice.formats}</p>
      <p>${advice.range} Audio output, actual HDR and hardware decoding are untested. Open Playback info while playing to check the active route.</p>
      <h3>Suggested changes</h3><p>Choose what to apply from your next play. Return here to undo each choice. Test results stay on this screen.</p>
      <div data-check-options></div><p data-check-status role="status"></p>`;
    renderOptions();
    panel.hidden = false;
    button.setAttribute("aria-expanded", "true");
    button.textContent = "Close check";
    panel.querySelector<HTMLButtonElement>("[data-check-close]")?.focus();
  };

  panel.addEventListener("click", event => {
    const action = (event.target as HTMLElement).closest<HTMLButtonElement>("button");
    if (!action || action.disabled || panel.hidden || !panel.contains(action)) return;
    if (!visible()) return guard();
    if (action.hasAttribute("data-check-close")) return close(true);
    if (!choices) return;
    const pick = playbackOptions.find(key => key === action.dataset.checkPick);
    if (pick && !choices.active.has(pick)) {
      if (!selected.delete(pick)) selected.add(pick);
      status(preview());
      return;
    }
    const undo = playbackOptions.find(key => key === action.dataset.checkUndo);
    const next = new Set(choices.active);
    if (undo && next.has(undo)) next.delete(undo);
    else if (action.hasAttribute("data-check-apply") && selected.size) selected.forEach(key => next.add(key));
    else return;
    const focus = undo ?? [...selected][0];
    const saved = choices.save(next);
    if (!visible() || panel.hidden) return guard();
    choices = playbackChoices(viewer);
    if (!visible() || panel.hidden) return guard();
    const confirmed = saved && choices && playbackOptions.every(key => choices?.active.has(key) === next.has(key));
    if (!undo || !confirmed) selected.clear();
    renderOptions();
    const pending = selected.size ? " " + preview() : "";
    status(!confirmed ? "Could not save. Check the current choices and browser storage." :
      undo ? labels[undo][0] + " restored." + pending : "Selected changes saved for your next play.");
    (panel.querySelector<HTMLButtonElement>(`[data-check-${undo ? "pick" : "undo"}="${focus}"]`) ??
      panel.querySelector<HTMLButtonElement>("[data-check-close]"))?.focus();
  });
  panel.addEventListener("keydown", event => {
    if (panel.hidden || event.isComposing) return;
    if (event.key === "Escape") {
      event.preventDefault();
      event.stopPropagation();
      if (!event.repeat) close(true);
    } else if (event.repeat && [" ", "Select", "Enter"].includes(event.key)) event.preventDefault();
  });
  const hide = () => close();
  const off = onSessionAuthority(retire);
  button.addEventListener("click", open);
  window.addEventListener("storage", storage);
  window.addEventListener("vortx:profile-changed", retire);
  window.addEventListener("vortx:addons-changed", guard);
  window.addEventListener("vortx:library-changed", guard);
  window.addEventListener("pagehide", hide);
  document.addEventListener("visibilitychange", guard);
  search?.addEventListener("input", guard);
  return {
    report(message: string, video?: HTMLVideoElement) {
      if (panel.hidden || !visible()) return;
      const output = panel.querySelector<HTMLElement>("[data-check-sample]");
      const counts = video && webFrameCounts(video);
      if (!output || !panel.contains(output) || !visible()) return;
      const summary = video ? "HTML video · The local 160 × 90 H.264 sample finished. Audio and streaming remain untested." +
        (counts ? ` Dropped frames · ${counts.dropped} of ${counts.total}.` : "") +
        (counts?.dropped ? " Try turning off local seek thumbnails if scrubbing is slow." : "") : message;
      output.textContent = summary;
    },
    dispose() {
      disposed = true;
      close();
      off();
      button.removeEventListener("click", open);
      window.removeEventListener("storage", storage);
      window.removeEventListener("vortx:profile-changed", retire);
      window.removeEventListener("vortx:addons-changed", guard);
      window.removeEventListener("vortx:library-changed", guard);
      window.removeEventListener("pagehide", hide);
      document.removeEventListener("visibilitychange", guard);
      search?.removeEventListener("input", guard);
    },
  };
}
