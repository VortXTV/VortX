import type Hls from "hls.js";
import { escapeHtml } from "../lib/dom";
import { onLiveMemoryPurged, type LiveGuideProgramme } from "../lib/liveGuide";
import { replayPlaylist, recordingLoader } from "../lib/liveRecording";
import { KINDS, PADDING, overlaps, ruleFor, type RecordingRule } from "../lib/liveRecordingRules";
import { recordingOwner, RecordingStore, retained, storedBytes, type Recording, type Shelf } from "../lib/liveRecordingStore";
import { onSessionAuthority } from "../lib/vault";
import { onProfilesChange } from "../lib/profiles";
import { soundLimit, soundSession } from "../lib/nightSound";
import { limitPlayerVolume, readPlayerVolume } from "../lib/playerVolume";
import { viewerLocal } from "../lib/viewerLocal";

type Selection = { show: LiveGuideProgramme; current(): boolean };
const dayLabel = (day: number) => new Date(2023, 0, day + 1).toLocaleDateString([], { weekday: "short" });
const stamp = (at: number) => new Date(at).toLocaleString([], { weekday: "short", day: "numeric", month: "short",
  hour: "numeric", minute: "2-digit" });
const button = (id: string, label: string, value = 0, selected?: boolean) =>
  `<button type="button" class="chip${selected ? " selected" : ""}" data-record="${id}" data-value="${value}"
    ${selected === undefined ? "" : 'aria-pressed="' + selected + '"'}>${escapeHtml(label)}</button>`;

// Saved HLS files have their own video element outside the main player.
function recordingSound(video: HTMLVideoElement, control: HTMLElement, live: () => boolean) {
  const sound = soundSession(viewerLocal("night-sound"), update);
  const saved = readPlayerVolume();
  const volume = limitPlayerVolume(video, soundLimit(sound.state()), saved?.volume);
  if (saved?.muted === true) video.muted = true;
  function update() {
    if (!live()) return;
    volume.refresh(soundLimit(sound.state()));
    control.hidden = !sound.current() || !volume.available();
    const mode = sound.choice() === "auto" ? "Schedule" : sound.choice() === "on" ? "On" : "Off";
    control.textContent = "Night sound · " + mode + " · " + Math.round(volume.limit() * 100) + "% limit";
  }
  const choose = () => {
    if (live() && !control.hidden && volume.available())
      sound.choose(sound.choice() === "auto" ? "on" : sound.choice() === "on" ? "off" : "auto");
  };
  update();
  control.addEventListener("click", choose);
  video.addEventListener("volumechange", volume.observed);
  video.addEventListener("play", sound.refresh);
  return () => {
    control.removeEventListener("click", choose);
    video.removeEventListener("volumechange", volume.observed);
    video.removeEventListener("play", sound.refresh);
    sound.dispose();
    volume.dispose();
  };
}

function draft(show: LiveGuideProgramme) {
  return { kind: "once" as keyof typeof KINDS, days: [new Date(show.start).getDay()], keyword: "",
    before: 0, after: 0, skipReruns: true };
}

const kinds = Object.keys(KINDS) as (keyof typeof KINDS)[];

function scheduleEditor(selection: Selection, options: ReturnType<typeof draft>) {
  const { show } = selection;
  const group = (label: string, html: string) => `<div class="live-guide-bar" role="group" aria-label="${label}">
    <strong>${label}</strong>${html}</div>`;
  const padding = (key: "before" | "after") => group(key === "before" ? "Start early" : "Finish late",
    PADDING.map(minutes => button(key, minutes + " min", minutes, options[key] === minutes)).join(""));
  return `<section><h3>Schedule · ${escapeHtml(stamp(show.start))}</h3>
    ${group("Record", kinds.map((kind, i) => kind === "series" && !show.seriesKey ? "" :
      button("kind", KINDS[kind], i, options.kind === kind)).join(""))}
    ${options.kind === "days" ? group("Days at this local time", Array.from({ length: 7 }, (_, day) =>
      button("day", dayLabel(day), day, options.days.includes(day))).join("")) : ""}
    ${options.kind === "keyword" ? `<label>One whole word in the title
      <input class="field" type="text" autocapitalize="off" autocomplete="off" spellcheck="false" maxlength="48"
        data-keyword value="${escapeHtml(options.keyword)}"></label>` : ""}
    ${padding("before")}${padding("after")}
    <div class="live-guide-bar">${button("repeat", "Skip marked reruns", 0, options.skipReruns)}
      ${button("schedule", "Save schedule")}</div></section>`;
}

type StationLabel = (key: string, start?: number, end?: number) => string | undefined;

export function showRecordings(trigger: HTMLElement, allowed: () => boolean, visible: StationLabel, selection?: Selection) {
  const owner = recordingOwner();
  if (!owner || !allowed() || document.hidden || document.getElementById("live-recordings")) return;
  const dialog = document.createElement("dialog");
  dialog.id = "live-recordings";
  dialog.setAttribute("role", "dialog");
  dialog.setAttribute("aria-modal", "true");
  dialog.setAttribute("aria-labelledby", "recordings-title");
  dialog.innerHTML = `<div class="recordings-surface">
    <div class="live-guide-bar">${button("close", "Back")}<h2 id="recordings-title">Recordings</h2></div>
    <div role="status" aria-live="polite">Opening device storage…</div><div data-body></div></div>`;
  const body = dialog.querySelector<HTMLElement>("[data-body]")!, note = dialog.querySelector<HTMLElement>('[role="status"]')!;
  const back = dialog.querySelector<HTMLElement>('[data-record="close"]')!;
  let store: RecordingStore | undefined, shelf: Shelf | undefined, pending: Recording | undefined;
  let generation = 0, busy = false, media: Hls | undefined, exported: string | undefined;
  let editor = selection && draft(selection.show);
  const tv = document.documentElement.classList.contains("tv");
  const canExport = !tv && "download" in document.createElement("a") && typeof URL.createObjectURL === "function";
  let viewing: Recording | undefined, watch = 0;
  let releaseSound: (() => void) | undefined;
  const label = (file: Recording) => retained(file) ?
    visible(file.station, file.start, file.start + file.durations.reduce((sum, seconds) => sum + seconds * 1000, 0)) : undefined;
  const current = () => dialog.isConnected && !document.hidden && allowed() && owner.current() && (!viewing || !!label(viewing));
  const offSession = onSessionAuthority(close), offProfile = onProfilesChange(check), offLive = onLiveMemoryPurged(close);
  const retire = ["hashchange", "pagehide", "vortx:addons-changed", "vortx:profile-changed"];
  function check() { if (!current()) close(); }
  function reset() {
    generation++;
    releaseSound?.();
    releaseSound = undefined;
    media?.destroy();
    media = undefined;
    viewing = undefined;
    if (exported) URL.revokeObjectURL(exported);
    exported = undefined;
    busy = false;
  }
  function close() {
    reset();
    window.clearInterval(watch);
    store?.close();
    offSession(); offProfile(); offLive();
    window.removeEventListener("keydown", onKey, true);
    window.removeEventListener("storage", check);
    document.removeEventListener("visibilitychange", check);
    for (const event of retire) window.removeEventListener(event, close);
    dialog.remove();
  }
  function leave() {
    if (current() && (media || busy || exported || pending) && shelf) {
      reset();
      pending = undefined;
      return render();
    }
    const focus = current() && trigger.isConnected;
    close();
    if (focus) trigger.focus();
  }
  function onKey(event: KeyboardEvent) {
    const key = event.key;
    const editing = document.activeElement?.tagName === "INPUT";
    const exit = event.keyCode === 461 || event.keyCode === 10009 ||
      ["Escape", "XF86Back", "GoBack", "BrowserBack"].includes(key) || (!editing && key === "Backspace");
    const activate = key === "Enter" || key === "Select" || key === " ";
    const move = key === "Tab" || (tv && key.startsWith("Arrow") && !(editing && ["ArrowLeft", "ArrowRight"].includes(key)));
    if (!exit && !move && (!activate || editing)) return;
    event.preventDefault();
    event.stopPropagation();
    if (!current()) return close();
    if (exit) { if (!event.repeat) leave(); return; }
    const controls = [...dialog.querySelectorAll<HTMLElement>("button, input, a")]
      .filter(node => !node.hasAttribute("disabled") && !node.closest("[hidden]"));
    const at = controls.findIndex(node => document.activeElement === node);
    if (activate) {
      if (!event.repeat) controls[at]?.click();
    } else {
      const step = (key === "Tab" ? event.shiftKey : key === "ArrowUp" || key === "ArrowLeft") ? -1 : 1;
      controls[(at + step + controls.length) % controls.length]?.focus();
    }
  }

  function render(message = "") {
    if (!shelf || !current()) return close();
    const focus = document.activeElement instanceof HTMLElement ? document.activeElement.dataset : undefined;
    const files = shelf.files.map((file, index) => {
      const station = label(file);
      if (!station) return "";
      const seconds = Math.round(file.durations.reduce((a, b) => a + b, 0));
      const actions = pending === file ? button("keep", "Keep recording") + button("confirm-delete", "Delete permanently", index)
        : button("play", "Play", index) + (canExport ? button("export", "Export", index) : "") + button("delete", "Delete", index);
      return `<div class="live-edit-row"><span class="live-edit-name"><bdi>${escapeHtml(station)}</bdi>
        <span class="muted small">${escapeHtml(stamp(file.start))} · ${Math.floor(seconds / 60)}m ${seconds % 60}s</span>
        </span>${actions}</div>`;
    }).join("");
    const rules = shelf.rules.map((rule, index) => {
      const station = visible(rule.station);
      if (!station) return "";
      const days = rule.kind === "days" ? rule.days.map(dayLabel).join(", ") + " · " : "";
      const description = days + stamp(rule.start) + " · " + rule.before + " min early · " + rule.after + " min late" +
        (rule.skipReruns ? " · Skip marked reruns" : "");
      const conflict = shelf!.rules.some((other, i) => i !== index && visible(other.station) &&
        other.event !== rule.event && overlaps(rule, other));
      return `<div class="live-edit-row"><span class="live-edit-name"><bdi>${escapeHtml(station)}</bdi>
        <strong>${KINDS[rule.kind]}</strong><span class="muted small">${escapeHtml(description)}</span>
        ${conflict ? "<span>Overlapping programmes · Only the channel you watch can record.</span>" : ""}</span>
        ${button("cancel-rule", "Cancel schedule", index)}</div>`;
    }).join("");
    body.innerHTML = `<p>On this device · ${(storedBytes(shelf) / 1048576).toFixed(1)} MiB of 2 GiB · Kept for 7 days.</p>
      <p class="muted">Open the TV guide, play the channel and enable Time shift &amp; recording in player settings.
      Only verified guide entries for the channel you watch can record. Keep this app open and visible.
      Clear MPEG-TS live streams and supported browsers only. Sign-out clears recordings.</p>
      ${editor && selection ? scheduleEditor(selection, editor) : ""}
      <section><h3>Saved</h3>${files || "<p>No recordings for these channels.</p>"}</section>
      <section><h3>Schedules</h3>${rules || "<p>Choose a programme in the TV guide to schedule a recording.</p>"}</section>`;
    note.textContent = message;
    const previous = [...dialog.querySelectorAll<HTMLElement>("[data-record]")].find(node =>
      node.dataset.record === focus?.record && node.dataset.value === focus?.value);
    (previous ?? dialog.querySelector<HTMLElement>('[data-record="keep"]') ?? back).focus();
  }

  async function openFile(file: Recording, save: boolean, token: number) {
    viewing = file;
    const live = () => current() && token === generation && viewing === file;
    const storage = store!;
    back.focus();
    body.innerHTML = "";
    if (save && canExport) {
      note.textContent = "Preparing a local copy. Back cancels.";
      const parts: Blob[] = [];
      for (let seq = 0; seq < file.durations.length && live(); seq++) {
        const data = await storage.read(file, seq);
        parts.push(new Blob([data.slice().buffer]));
      }
      if (!live()) return;
      const blob = new Blob(parts, { type: "video/mp2t" });
      if (blob.size !== file.bytes) throw new Error("Incomplete file");
      const link = document.createElement("a");
      link.className = "chip";
      link.download = "Recording-" + file.start + ".ts";
      link.href = exported = URL.createObjectURL(blob);
      link.textContent = "Download recording";
      link.addEventListener("click", event => {
        if (live()) return;
        event.preventDefault();
        if (token === generation) close();
      });
      body.appendChild(link);
      note.textContent = "Export only if permitted. Downloaded copies remain outside this profile.";
      link.focus();
      return;
    }
    note.textContent = "Opening recording…";
    const { default: Player } = await import("hls.js");
    if (!live()) return;
    if (!Player.isSupported()) throw new Error("Playback unavailable");
    body.innerHTML = `<video controls playsinline controlslist="nodownload noremoteplayback" disablepictureinpicture
      disableremoteplayback aria-label="Saved recording"></video>
      <div class="live-guide-bar">${button("toggle", "Play or pause")}${button("rewind", "Back 15 seconds")}
      ${button("advance", "Forward 15 seconds")}${button("night", "Night sound")}</div>`;
    const video = body.querySelector("video")!;
    releaseSound = recordingSound(video, body.querySelector<HTMLElement>('[data-record="night"]')!, live);
    const address = "https://recording.invalid/index.m3u8";
    const parts = file.durations.map((duration, seq) => ({ duration, seq }));
    const loader = recordingLoader(address, () => replayPlaylist(parts, file.target, false), seq => storage.read(file, seq), live);
    media = new Player({ loader, lowLatencyMode: false, enableWorker: true });
    media.on(Player.Events.ERROR, (_, problem) => {
      if (live() && problem.fatal) { reset(); render("Recording unavailable or incomplete."); }
    });
    media.loadSource(address);
    media.attachMedia(video);
    note.textContent = "Playing on this device";
    body.querySelector<HTMLElement>('[data-record="toggle"]')?.focus();
    void video.play().catch(() => { if (live()) note.textContent = "Choose Play to start the recording."; });
  }

  async function handle(node: HTMLElement) {
    const action = node.dataset.record, index = Number(node.dataset.value);
    if (action === "close") return leave();
    if (!current()) return close();
    if (busy || !store || !shelf || !dialog.contains(node)) return;
    const video = body.querySelector("video");
    if (video) {
      if (action === "toggle") {
        if (!video.paused) video.pause();
        else void video.play().catch(() => { if (current()) note.textContent = "Playback unavailable."; });
      } else if (action === "rewind" || action === "advance") {
        if (Number.isFinite(video.duration)) video.currentTime = Math.min(video.duration, Math.max(0, video.currentTime + (action === "advance" ? 15 : -15)));
      }
      return;
    }
    const token = ++generation;
    busy = true;
    let message = "";
    try {
      const file = shelf.files[index], rule = shelf.rules[index];
      if (action === "cancel-rule" && rule && visible(rule.station)) {
        shelf = await store.cancel(rule);
        message = "Schedule cancelled.";
      } else if (action === "keep") pending = undefined;
      else if (file && label(file) && ["play", "export", "delete", "confirm-delete"].includes(action ?? "")) {
        if (action === "delete") pending = file;
        else if (action === "confirm-delete" && pending === file) {
          shelf = await store.remove(file.id);
          pending = undefined;
          message = "Recording deleted.";
        } else if (action === "play" || action === "export") return await openFile(file, action === "export", token);
      } else if (editor && selection) {
        editor.keyword = body.querySelector<HTMLInputElement>("[data-keyword]")?.value ?? editor.keyword;
        if (action === "kind" && kinds[index]) editor.kind = kinds[index];
        if (action === "before" || action === "after") editor[action] = index;
        if (action === "day") editor.days = editor.days.includes(index) ? editor.days.filter(day => day !== index) : [...editor.days, index];
        if (action === "repeat") editor.skipReruns = !editor.skipReruns;
        if (action === "schedule") {
          const next: RecordingRule | undefined = ruleFor(selection.show, editor);
          if (!selection.current()) { editor = undefined; message = "Listing changed. Reopen the guide."; }
          else if (!next) message = "Choose at least one day or enter one title word.";
          else {
            shelf = await store.add(next);
            editor = undefined;
            message = "Schedule saved. Enable time shift on this channel to record.";
          }
        }
      }
    } catch {
      message = "Could not complete that action. Check storage, playback support or duplicate schedules.";
    } finally {
      if (token === generation) {
        busy = false;
        if (!media && !exported) {
          releaseSound?.();
          releaseSound = undefined;
          viewing = undefined;
          render(message);
        }
      }
    }
  }

  dialog.addEventListener("click", event => {
    const target = (event.target as HTMLElement)?.closest<HTMLElement>("[data-record]");
    if (target) void handle(target);
    else if (event.target === dialog) leave();
  });
  dialog.addEventListener("cancel", event => { event.preventDefault(); leave(); });
  document.body.appendChild(dialog);
  if (typeof dialog.showModal === "function") dialog.showModal();
  else dialog.setAttribute("open", "");
  back.focus();
  watch = window.setInterval(check, 1000);
  window.addEventListener("keydown", onKey, true);
  window.addEventListener("storage", check);
  document.addEventListener("visibilitychange", check);
  for (const event of retire) window.addEventListener(event, close);
  void RecordingStore.open(owner, current).then(async db => {
    if (!current()) return db.close();
    store = db;
    shelf = await store.list();
    if (current()) render();
  }).catch(() => {
    if (current()) note.textContent = "Device storage unavailable. Check storage permissions and free space.";
  });
}
