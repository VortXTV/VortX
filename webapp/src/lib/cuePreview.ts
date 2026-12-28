import { cuesToVtt, retimeCues, type Cue } from "./subtitleCues";
import { pickedSubtitle, readSubtitleFile, type OwnSubtitleFile } from "./subtitleFile";
import { formatTenths, lineWindow } from "./subtitleTiming";
import { CUE_TIMELINE_MAX_MS, HAND_MAX_ABS_S, LINE_REACTION_MS, VIEWER_FILE_MAX_BYTES, type FrameRatio } from "./subtitleTimingContract";

const WINDOW_MS = 8000, BINS = 160;

export function subtitleSidecar(file: OwnSubtitleFile, ratio: FrameRatio | null, hand: number): Blob | null {
  if (pickedSubtitle(file)?.issue !== "") return null;
  const cues = retimeCues(file.cues, ratio, hand);
  if (!cues?.length || cues.some(c => c.startMs < 0 || c.endMs > CUE_TIMELINE_MAX_MS)) return null;
  const result = new Blob([cuesToVtt(cues)], { type: "text/vtt;charset=utf-8" });
  return result.size <= VIEWER_FILE_MAX_BYTES ? result : null;
}

/** A stationary, left-to-right time axis. Recenter only when a nudge would move the cue off screen. */
export function cueWindow(cues: readonly Cue[], index: number, anchor: number, hand: number) {
  const shift = Math.round(hand * 10) * 100;
  const at = cues[index].startMs;
  if (Math.abs(shift - anchor) >= WINDOW_MS / 2) anchor = shift;
  const origin = at + anchor - WINDOW_MS / 2;
  // Keep a negative cue visible while the viewer corrects an unexportable offset.
  const startMs = at + shift < 0 ? origin : Math.max(0, origin);
  const markers = [];
  // A dense or overlapping file must not make a single key press create thousands of elements.
  for (let i = Math.max(0, index - 8); i < Math.min(cues.length, index + 9); i++) {
    const left = Math.max(0, cues[i].startMs + shift - startMs);
    const end = Math.min(WINDOW_MS, cues[i].endMs + shift - startMs);
    if (left < end) markers.push({ index: i, left: left * 100 / WINDOW_MS, width: (end - left) * 100 / WINDOW_MS });
  }
  return { startMs, markers, anchor };
}

/** A viewer-selected WAV starting at video time zero. Read only a bounded header and the visible
 *  window of uncompressed PCM. Never connect to the player, route sound or open a decoder. */
export async function localWaveform(file: Pick<Blob, "size" | "slice">, startMs: number, signal: AbortSignal) {
  if (signal.aborted || !Number.isSafeInteger(startMs) || startMs < 0 || startMs > CUE_TIMELINE_MAX_MS ||
      !Number.isSafeInteger(file.size) || file.size < 44 || file.size > 0xffffffff + 8) return null;
  try {
    const limit = Math.min(file.size, 65536);
    const view = new DataView(await file.slice(0, limit).arrayBuffer());
    if (signal.aborted || view.byteLength !== limit || view.getUint32(0) !== 0x52494646 ||
        view.getUint32(4, true) + 8 !== file.size || view.getUint32(8) !== 0x57415645) return null;
    let rate = 0, stride = 0;
    for (let at = 12; at + 8 <= limit;) {
      const kind = view.getUint32(at), bytes = view.getUint32(at + 4, true);
      at += 8;
      if (at + bytes > file.size) return null;
      if (kind === 0x666d7420) { // fmt
        if (rate || bytes < 16 || at + 16 > limit || view.getUint16(at, true) !== 1 ||
            view.getUint16(at + 14, true) !== 16) return null;
        stride = 2 * view.getUint16(at + 2, true);
        rate = view.getUint32(at + 4, true);
        if ((stride !== 2 && stride !== 4) || rate < 8000 || rate > 96000 ||
            view.getUint16(at + 12, true) !== stride || view.getUint32(at + 8, true) !== rate * stride) return null;
      } else if (kind === 0x64617461) { // data
        if (!rate || !bytes || bytes % stride) return null;
        const start = at + Math.floor(startMs * rate / 1000) * stride;
        const frames = WINDOW_MS * rate / 1000;
        const end = Math.min(at + bytes, start + frames * stride);
        if (start >= end || signal.aborted) return null;
        const samples = new DataView(await file.slice(start, end).arrayBuffer());
        if (signal.aborted || samples.byteLength !== end - start) return null;
        const peaks = new Float32Array(BINS);
        for (let i = 0; i < samples.byteLength; i += 2) {
          const bin = Math.floor(Math.floor(i / stride) * BINS / frames);
          peaks[bin] = Math.max(peaks[bin], Math.abs(samples.getInt16(i, true)) / 32768);
        }
        return peaks.some(p => p > 0) ? peaks : null;
      }
      at += bytes + bytes % 2;
    }
  } catch { /* Unreadable, detached or unsupported files leave the cue ruler intact. */ }
  return null;
}

function time(ms: number, precise = true) {
  const total = Math.abs(ms);
  const pad = (value: number, places = 2) => String(Math.floor(value)).padStart(places, "0");
  return (ms < 0 ? "−" : "") + (total >= 3600000 ? pad(total / 3600000) + ":" : "") +
    pad(total / 60000 % 60) + ":" + pad(total / 1000 % 60) + (precise ? "." + pad(total % 1000, 3) : "");
}

interface PreviewOptions {
  position: number;
  hand: number;
  ratio: FrameRatio | null;
  current(): boolean;
  canExport(): boolean;
  close(): void;
  step?(delta: number): boolean;
  mask?(text: string): string;
}

const pickerAvailable = () => typeof File === "function" && typeof Blob.prototype.arrayBuffer === "function";
const exportAvailable = () => !document.documentElement.classList.contains("tv") &&
  typeof URL.createObjectURL === "function" && typeof URL.revokeObjectURL === "function" &&
  "download" in document.createElement("a");

/** Only the picked file supplies text here. Neither browser nor native embedded tracks can enter this panel. */
export function mountCuePreview(host: HTMLElement, file: OwnSubtitleFile, options: PreviewOptions) {
  const info = pickedSubtitle(file);
  if (!info || !options.current()) return;
  const cues = retimeCues(file.cues, options.ratio, 0);
  if (!cues?.length) return;
  const lastEnd = cues.reduce((end, cue) => Math.max(cue.endMs, end), 0);
  const initial = Math.round(options.hand * 10);
  let hand = initial, anchor = initial * 100;
  let index = lineWindow(cues, options.position * 1000 + LINE_REACTION_MS, options.hand).nearest ?? 0;
  let disposed = false, wave: AbortController | undefined, wav: File | undefined, waveStart = -1;
  let download: string | undefined, choosingAudio = false;
  const root = host.appendChild(document.createElement("div"));
  root.className = "pl-cue-preview";
  root.setAttribute("role", "group");
  root.setAttribute("aria-label", "Local subtitle preview");
  const action = (key: string, label: string) =>
    '<button type="button" class="pl-menu-item" data-cue="' + key + '">' + label + '</button>';
  const canSave = () => exportAvailable() && options.canExport();
  root.innerHTML = '<div class="pl-menu-h">Local subtitle preview</div><p data-cue-info></p>' +
    '<div role="status" aria-atomic="true"><strong data-cue-number></strong><p dir="ltr" data-cue-time></p>' +
    '<div class="pl-cue-text" data-cue-text dir="auto"></div><strong data-cue-total></strong></div>' +
    '<div data-cue-ruler dir="ltr"><div data-cue-scale></div><div data-cue-signal></div><div data-cue-marks></div></div>' +
    '<p data-cue-signal-note role="status"></p><p>Use left or right to shift all cues. ' +
    (options.step ? "Changes apply to this video only." : "Preview only. Playback stays unchanged.") + '</p>' +
    '<div class="pl-cue-pair">' + action("earlier", "← Earlier 0.1 s") + action("later", "Later 0.1 s →") + '</div>' +
    '<div class="pl-cue-pair">' + action("previous", "Previous cue") + action("next", "Next cue") + '</div>' +
    action("undo", "Undo timing changes") +
    (pickerAvailable() ? action("audio", "Choose matching WAV") +
      '<input type="file" accept=".wav,audio/wav" data-cue-wav hidden><p>Optional 16-bit PCM, mono or stereo, starting at video time zero.</p>' :
      '<p>Audio file selection unavailable here.</p>') +
    '<p data-cue-note role="status"></p>' + (canSave() && !info.issue ? action("save", "Export plain WebVTT · UTF-8") : "") +
    action("back", "Back");
  const find = (key: string) => root.querySelector<HTMLElement>("[data-cue-" + key + "]")!;
  const button = (key: string) => root.querySelector<HTMLButtonElement>('[data-cue="' + key + '"]');
  const input = root.querySelector<HTMLInputElement>("[data-cue-wav]");
  const current = () => !disposed && root.isConnected && !document.hidden && options.current();
  const revoke = () => { if (download) URL.revokeObjectURL(download); download = undefined; };
  const release = () => {
    disposed = true;
    wave?.abort();
    wav = undefined;
    revoke();
    root.remove();
  };
  find("info").textContent = ["Text", info.format, info.encoding, options.ratio?.label].filter(Boolean).join(" · ");

  function drawWave(start: number) {
    if (!wav || waveStart === start) return;
    waveStart = start;
    wave?.abort();
    find("signal").textContent = "";
    if (start < 0) {
      find("signal-note").textContent = "Audio starts at 00:00. Move the cue forward to show this window.";
      return;
    }
    const job = wave = new AbortController();
    find("signal-note").textContent = "Reading this audio window…";
    void localWaveform(wav, start, job.signal).then(peaks => {
      if (job.signal.aborted || !current()) return;
      if (!peaks) {
        find("signal-note").textContent = "No readable audio signal here. Try another cue or a 16-bit PCM WAV.";
        return;
      }
      let path = "";
      peaks.forEach((peak, i) => {
        if (peak) path += "M" + (i + 0.5) + " " + (32 - peak * 32) + "v" + peak * 64;
      });
      find("signal").innerHTML = '<svg data-cue-wave viewBox="0 0 160 64" preserveAspectRatio="none" aria-hidden="true">' +
        '<path stroke="currentColor" d="' + path + '"></path></svg>';
      const loudest = peaks.indexOf(Math.max(...peaks));
      find("signal-note").textContent = "Local WAV · Loudest peak near " + time(start + loudest * WINDOW_MS / BINS);
    });
  }

  function draw() {
    const cue = cues![index], offset = hand * 100;
    const frame = cueWindow(cues!, index, anchor, hand / 10);
    anchor = frame.anchor;
    find("number").textContent = "Cue " + (index + 1) + " of " + cues!.length;
    find("time").textContent = time(cue.startMs + offset) + " – " + time(cue.endMs + offset);
    const text = options.mask?.(cue.text) ?? cue.text;
    find("text").textContent = text.length > 2000 ? text.slice(0, 2000) + "…" : text;
    find("total").textContent = "Total offset " + formatTenths(hand) + " s";
    find("scale").innerHTML = [0, 4000, 8000].map(delta => "<span>" + time(frame.startMs + delta, frame.startMs % 1000 !== 0) + "</span>").join("");
    find("marks").innerHTML = frame.markers.map(mark => '<span role="img" aria-label="Cue ' + (mark.index + 1) +
      ' at ' + time(cues![mark.index].startMs + offset) + '" style="left:' + mark.left + '%;width:' + mark.width +
      '%"' + (mark.index === index ? ' aria-current="true"' : "") + '>' + (mark.index + 1) + '</span>').join("");
    drawWave(frame.startMs);
    button("previous")!.setAttribute("aria-disabled", String(!index));
    button("next")!.setAttribute("aria-disabled", String(index === cues!.length - 1));
    button("undo")!.setAttribute("aria-disabled", String(hand === initial));
    const outside = cues![0].startMs + offset < 0 || lastEnd + offset > CUE_TIMELINE_MAX_MS;
    const allowed = canSave();
    find("note").textContent = info!.issue || (!allowed ? "Export unavailable for this playback or device." :
      outside ? "Adjust the offset to keep every cue inside the timeline before export." : "");
    const save = button("save");
    if (save) save.disabled = outside || !allowed;
  }

  function adjust(delta: number) {
    if (!current()) { if (!disposed) options.close(); return false; }
    if (Math.abs(hand + delta) > HAND_MAX_ABS_S * 10) {
      find("note").textContent = "Timing limit reached.";
      return true;
    }
    if (delta && options.step && !options.step(delta / 10)) {
      find("note").textContent = "Timing could not be adjusted here.";
      return true;
    }
    if (current()) { hand += delta; draw(); }
    return true;
  }

  function save() {
    if (!canSave()) { draw(); return; }
    try {
      const blob = subtitleSidecar(file, options.ratio, hand / 10);
      if (!blob || !current() || !canSave()) throw Error();
      revoke();
      const link = document.createElement("a");
      link.download = "subtitles.vtt";
      const url = download = link.href = URL.createObjectURL(blob);
      link.click();
      window.setTimeout(() => { if (url === download) revoke(); }, 1000);
      find("note").textContent = "Download requested. Your original file is unchanged.";
    } catch { revoke(); find("note").textContent = "Couldn’t export this file. Check its size, timing and browser settings."; }
  }
  input?.addEventListener("cancel", () => { choosingAudio = false; });
  input?.addEventListener("change", () => {
    if (!choosingAudio) return;
    choosingAudio = false;
    const file = input.files?.[0];
    input.value = "";
    if (!current() || !file) return;
    wav = file;
    waveStart = -1;
    draw();
  });
  root.addEventListener("click", event => {
    const control = (event.target as HTMLElement).closest<HTMLButtonElement>("button[data-cue]");
    if (!control || !root.contains(control) || disposed || control.disabled) return;
    if (!current()) { options.close(); return; }
    if (control.getAttribute("aria-disabled") === "true") return;
    switch (control.dataset.cue) {
      case "back": options.close(); break;
      case "save": save(); break;
      case "audio":
        choosingAudio = true;
        try { input?.click(); } catch { choosingAudio = false; find("signal-note").textContent = "This device can’t choose a WAV file."; }
        break;
      case "undo": adjust(initial - hand); break;
      case "earlier": adjust(-1); break;
      case "later": adjust(1); break;
      case "previous":
      case "next":
        index += control.dataset.cue === "next" ? 1 : -1;
        anchor = hand * 100;
        draw();
        break;
    }
  });
  root.addEventListener("keydown", event => {
    if (event.defaultPrevented || event.altKey || event.ctrlKey || event.metaKey || event.shiftKey || event.isComposing) return;
    if (event.key === "ArrowLeft" || event.key === "ArrowRight") {
      event.preventDefault();
      adjust(event.key === "ArrowLeft" ? -1 : 1);
    } else if (event.key === "Escape") {
      event.preventDefault();
      if (!event.repeat) options.close();
    } else if (event.repeat && (event.key === "Enter" || event.key === " ")) event.preventDefault();
  });
  draw();
  button("earlier")!.focus();
  return { adjust, current, dispose: release };
}

/** Offline videos and native playback have no editable browser track. Keep the viewer's chosen
 *  sidecar separate from the video and discard it as soon as this view closes. */
export function mountFilePreview(host: HTMLElement, admitted: () => boolean, position: () => number) {
  const root = host.appendChild(document.createElement("div"));
  root.className = "pl-cue-file";
  root.innerHTML = '<button type="button" class="pl-menu-item" data-cue-pick>Preview local subtitles</button>' +
    '<p role="status"></p><div data-cue-body></div>';
  const picker = root.querySelector<HTMLButtonElement>("[data-cue-pick]")!;
  const status = root.querySelector("p")!;
  const body = root.querySelector<HTMLElement>("[data-cue-body]")!;
  let panel: ReturnType<typeof mountCuePreview>, input: HTMLInputElement | undefined, read: AbortController | undefined;
  const current = () => root.isConnected && !document.hidden && !root.closest("[hidden]") && admitted();
  function back(focus = true) {
    if (!panel && !input) return false;
    read?.abort();
    panel?.dispose();
    panel = input = read = undefined;
    body.textContent = status.textContent = "";
    picker.hidden = false;
    if (focus && current()) picker.focus();
    return true;
  }
  picker.addEventListener("click", () => {
    if (!current() || input || panel) return;
    if (!pickerAvailable()) { status.textContent = "Local file selection unavailable on this device."; return; }
    status.textContent = "Choose an SRT, WebVTT, ASS or SSA file.";
    picker.hidden = true;
    body.innerHTML = '<input type="file" accept=".srt,.vtt,.ass,.ssa" data-cue-file hidden>' +
      '<button type="button" class="pl-menu-item">Cancel</button>';
    const cancel = body.querySelector("button")!;
    cancel.addEventListener("click", () => back());
    cancel.focus();
    const chosen = input = body.querySelector<HTMLInputElement>("[data-cue-file]")!;
    chosen.addEventListener("cancel", () => { if (chosen === input) back(); });
    chosen.addEventListener("change", async () => {
      if (chosen !== input) return;
      const file = chosen.files?.[0];
      chosen.value = "";
      if (!file || !current()) { back(); return; }
      status.textContent = "Reading local subtitles…";
      read = new AbortController();
      const result = await readSubtitleFile(file, read.signal).catch(() => null);
      if (chosen !== input) return;
      if (!current() || !result?.ok) {
        back();
        if (current()) status.textContent = "Choose a readable text subtitle file up to 8 MiB.";
        return;
      }
      body.textContent = status.textContent = "";
      panel = mountCuePreview(body, result.sub, { current, position: position(), ratio: null, hand: 0,
        canExport: current, close: () => back() });
      if (!panel) back();
    }, { once: true });
    try { chosen.click(); } catch { back(); status.textContent = "Local file selection unavailable on this device."; }
  });
  return { back, adjust: (delta: number) => panel?.adjust(delta) ?? false, dispose() { back(false); root.remove(); } };
}
