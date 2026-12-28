import type Hls from "hls.js";
import { mountRecordingBreaks } from "./liveRecordingBreaks";
import { mountLocalTrip, tripChoices } from "./tripPlanner";
import { escapeHtml } from "../lib/dom";
import { onLiveMemoryPurged, type LiveGuideProgramme } from "../lib/liveGuide";
import { replayPlaylist, recordingLoader } from "../lib/liveRecording";
import { KINDS, PADDING, overlaps, ruleFor, type RecordingRule } from "../lib/liveRecordingRules";
import { copyMedia, folderHint, inspectMedia, mediaBytes, mediaPicker, siteCapacity, type MediaReview } from "../lib/managedMedia";
import { MAX_SAVED, recordingOwner, RecordingStore, retained, storedBytes, type Recording, type Shelf } from "../lib/liveRecordingStore";
import { onSessionAuthority } from "../lib/vault";
import { onProfilesChange } from "../lib/profiles";
import { localVideoSound } from "../lib/localVideoSound";

type Selection = { show: LiveGuideProgramme; current(): boolean };
const dayLabel = (day: number) => new Date(2023, 0, day + 1).toLocaleDateString([], { weekday: "short" });
const stamp = (at: number) => new Date(at).toLocaleString([], { weekday: "short", day: "numeric", month: "short",
  hour: "numeric", minute: "2-digit" });
const button = (id: string, label: string, value = 0, selected?: boolean) =>
  `<button type="button" class="chip${selected ? " selected" : ""}" data-record="${id}" data-value="${value}"
    ${selected === undefined ? "" : 'aria-pressed="' + selected + '"'}>${escapeHtml(label)}</button>`;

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
  const tripBudget = tripChoices();
  const tv = document.documentElement.classList.contains("tv");
  const canExport = !tv && "download" in document.createElement("a") && typeof URL.createObjectURL === "function";
  let viewing: Recording | undefined, watch = 0, renewal = 0;
  let review: Map<Recording, MediaReview> | undefined, available: number | null = null;
  let breaks: ReturnType<typeof mountRecordingBreaks> | undefined;
  let releaseSound: (() => void) | undefined;
  let moving = false;
  const listed = (file: Recording) => retained(file) ?
    visible(file.station, file.start, file.start + file.durations.reduce((sum, seconds) => sum + seconds * 1000, 0)) : undefined;
  const label = (file: Recording) => !file.removed && listed(file) || undefined;
  const current = () => dialog.isConnected && !document.hidden && allowed() && owner.current() && (!viewing || !!label(viewing));
  const offSession = onSessionAuthority(close), offProfile = onProfilesChange(check), offLive = onLiveMemoryPurged(close);
  const retire = ["hashchange", "pagehide", "vortx:addons-changed", "vortx:profile-changed"];
  // A station may lose permission or expire after another entry starts checking its file.
  const displayed = new Map<Recording, string>();
  const stillListed = () => {
    for (const [file, station] of displayed) if (listed(file) !== station) return false;
    return true;
  };
  let plan: ReturnType<typeof mountLocalTrip> | undefined;
  function check() { if (!current() || !stillListed()) close(); }
  function release() {
    window.clearInterval(renewal);
    if (viewing) store?.release(viewing);
    viewing = undefined;
  }
  async function protect(file: Recording, live: () => boolean) {
    if (!live() || !await store!.claim(file) || !live()) throw Error();
    const lost = () => { if (live()) { reset(); render("Recording changed or in use."); } };
    renewal = window.setInterval(() => {
      if (live()) void store!.claim(file).then(ok => { if (!ok) lost(); }, lost);
    }, 5000);
  }
  function reset() {
    generation++;
    breaks?.dispose();
    breaks = undefined;
    releaseSound?.();
    releaseSound = undefined;
    media?.destroy();
    media = undefined;
    release();
    if (exported) URL.revokeObjectURL(exported);
    exported = undefined;
    busy = false;
  }
  function retireList() {
    plan?.dispose();
    plan = undefined;
    displayed.clear();
  }
  function close() {
    retireList();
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
    if (breaks?.collapse()) return;
    if (current() && (media || busy || exported || pending || review) && shelf) {
      if (!pending && !viewing) review = undefined;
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
    if (exit) {
      if (event.repeat) return;
      const trip = dialog.querySelector<HTMLElement>('[data-trip="toggle"][aria-expanded="true"]');
      if (trip) trip.click(); else leave();
      return;
    }
    const controls = [...dialog.querySelectorAll<HTMLElement>("button, input, a")].filter(node => !node.hasAttribute("disabled") && !node.closest("[hidden]"));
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
    retireList();
    const focus = document.activeElement instanceof HTMLElement ? document.activeElement.dataset : undefined;
    function rows(removed: boolean) {
      return shelf!.files.map((file, index) => {
        if (!!file.removed !== removed) return "";
        const station = listed(file);
        if (!station) return "";
        displayed.set(file, station);
        const seconds = Math.round(file.durations.reduce((a, b) => a + b, 0));
        const result = review?.get(file);
        const info = result ? result.state + " · " + mediaBytes(result.verified) + " verified · " : "";
        let actions: string;
        if (pending === file) actions = button("keep", "Cancel", index) + (moving ?
          button("confirm-move", "Verify copy and move original to Recently removed", index) :
          removed ? button("confirm-purge", "Delete permanently", index) : button("confirm-delete", "Move to Recently removed", index));
        else if (removed) actions = button("restore", "Restore", index) + button("purge", "Delete forever…", index);
        else {
          const transfer = result?.state === "Complete" && mediaPicker() ?
            button("copy", "Copy to folder", index) + button("move", "Move to folder…", index) : "";
          const play = button("play", "Play", index) + (canExport ? button("export", "Export", index) : "");
          actions = (review ? transfer : play) + button("delete", "Remove…", index);
        }
        return `<div class="live-edit-row" role="group" aria-label="${escapeHtml(station + " · " + stamp(file.start))}">
          <span class="live-edit-name"><bdi>${escapeHtml(station)}</bdi>
          <span class="muted small">${escapeHtml(stamp(file.start))} · ${Math.floor(seconds / 60)}m ${seconds % 60}s</span>
          <span class="muted small">${info}${mediaBytes(file.bytes)} estimated</span>
          </span>${actions}</div>`;
      }).join("");
    }
    const files = rows(false), removed = rows(true);
    const trash = removed ? `<section><h3>Recently removed</h3>
      <p>Restore before the original 7 days expire. Only permanent deletion frees space now.</p>${removed}</section>` : "";
    if (review) {
      const total = [...review].reduce((sum, [file, result]) => sum + (label(file) ? result.verified : 0), 0);
      body.innerHTML = `<section><h3>Review storage</h3><p>${mediaBytes(total)} verified in saved recordings ·
        ${available === null ? "Available space unknown" : mediaBytes(available) + " estimated space for recordings"}</p>
        <p class="muted">Complete means all saved segments passed the check. It doesn’t guarantee a full programme.
        ${mediaPicker() ? folderHint : "Verified folder copies are unavailable here."}</p>
        <div class="live-guide-bar">${button("storage", "Check again")}</div>
        ${files || "<p>No saved recordings for these channels.</p>"}</section>${trash}`;
    } else {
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
      body.innerHTML = `<div class="live-guide-bar"><p>Estimated · ${mediaBytes(storedBytes(shelf))} of ${mediaBytes(MAX_SAVED)} · Kept for 7 days.</p>
        ${button("storage", "Review storage")}</div>
        <p class="muted">Open the TV guide, play the channel and enable Time shift &amp; recording in player settings.
        Only verified guide entries for the channel you watch can record. Keep this app open and visible.
        Clear MPEG-TS live streams and supported browsers only. Sign-out clears recordings.</p>
        ${editor && selection ? scheduleEditor(selection, editor) : ""}
        ${files && !pending ? '<section data-recording-trip aria-label="Recording trip plan"></section>' : ""}
        <section><h3>Saved</h3>${files || "<p>No recordings for these channels.</p>"}</section>
        ${trash}
        <section><h3>Schedules</h3>${rules || "<p>Choose a programme in the TV guide to schedule a recording.</p>"}</section>`;
    }
    note.textContent = message;
    const trip = body.querySelector<HTMLElement>("[data-recording-trip]");
    if (trip && store) {
      const storage = store, snapshot = shelf;
      const visible = snapshot.files.flatMap((file, index) => {
        const station = label(file);
        return station ? [{ file, index, station }] : [];
      });
      plan = mountLocalTrip(trip, {
        current: () => current() && !busy && snapshot === shelf && !viewing && !pending && stillListed(),
        entries: visible.map(({ file, station }) => ({
          key: file.id, label: station + " · " + stamp(file.start), bytes: file.bytes,
          durationMs: Math.round(file.durations.reduce((sum, seconds) => sum + seconds, 0) * 1000),
        })),
        async verify(i, signal) {
          const { file, station } = visible[i];
          const live = () => !signal.aborted && trip.isConnected && current() && !busy && label(file) === station;
          let bytes = 0;
          for (let seq = 0; seq < file.durations.length; seq++) {
            if (!live()) return false;
            bytes += (await storage.read(file, seq)).byteLength;
          }
          if (bytes !== file.bytes || !live()) return false;
          const copy = (await storage.list()).files.find(row => row.id === file.id);
          return !!copy && live() && label(copy) === station && copy.station === file.station && copy.start === file.start &&
            copy.bytes === bytes && copy.durations.length === file.durations.length &&
            copy.durations.every((duration, n) => duration === file.durations[n]);
        },
        open(i) {
          const { file, index, station } = visible[i];
          if (label(file) !== station || snapshot.files[index] !== file) { trip.remove(); return; }
          body.querySelector<HTMLElement>(`[data-record="play"][data-value="${index}"]`)?.click();
        },
      }, tripBudget);
    }
    const previous = [...dialog.querySelectorAll<HTMLElement>("[data-record]")].find(node =>
      node.dataset.record === focus?.record && node.dataset.value === focus?.value);
    (previous ?? dialog.querySelector<HTMLElement>('[data-record="keep"]') ??
      dialog.querySelector<HTMLElement>('[data-record="restore"]') ?? back).focus();
  }

  async function inspect(token: number) {
    const live = () => current() && token === generation;
    const results = new Map<Recording, MediaReview>();
    const storage = store!;
    back.focus();
    retireList();
    body.innerHTML = "";
    note.textContent = "Checking saved recordings. Back cancels.";
    const snapshot = await storage.list();
    if (!live()) return;
    for (const file of snapshot.files) {
      if (!label(file)) continue;
      const authorised = () => live() && !!label(file);
      try {
        results.set(file, await inspectMedia({ bytes: file.bytes, count: file.durations.length,
          read: index => storage.inspectPart(file, index) }, authorised));
      } catch {
        if (!live()) return;
        results.set(file, { state: "Unchecked", verified: 0 });
      }
    }
    const space = await siteCapacity(MAX_SAVED - storedBytes(snapshot));
    if (live()) { shelf = snapshot; available = space; review = results; }
  }

  async function transfer(file: Recording, move: boolean, token: number) {
    viewing = file;
    const live = () => current() && token === generation && viewing === file;
    const storage = store!;
    back.focus();
    retireList();
    body.innerHTML = "";
    note.textContent = "Choose a local folder. Back cancels.";
    const name = await copyMedia("ts", live, async () => {
      await protect(file, live);
      return { bytes: file.bytes, count: file.durations.length, read: index => storage.read(file, index) };
    }, (bytes, checking) => {
      note.textContent = (checking ? "Verifying " : "Copying ") + mediaBytes(bytes) + " of " + mediaBytes(file.bytes) + ". Back cancels.";
    });
    if (!live()) return "";
    if (move) {
      window.clearInterval(renewal);
      storage.release(file);
      shelf = await storage.manage(file, "remove", live);
      review = undefined;
    }
    return "Verified " + name + (move ? " · Restore the original in Recently removed." : " · Original kept.");
  }

  async function openFile(file: Recording, save: boolean, token: number) {
    viewing = file;
    const live = () => current() && token === generation && viewing === file;
    const storage = store!;
    back.focus();
    retireList();
    body.innerHTML = "";
    await protect(file, live);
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
      note.textContent = "Export only if permitted. Browser downloads stay outside this profile and can’t be verified here.";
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
      ${button("advance", "Forward 15 seconds")}${button("night", "Night sound")}</div><div data-break-controls></div>`;
    const video = body.querySelector("video")!;
    releaseSound = localVideoSound(video, body.querySelector<HTMLElement>('[data-record="night"]')!, live);
    const address = "https://recording.invalid/index.m3u8";
    const parts = file.durations.map((duration, seq) => ({ duration, seq }));
    const loader = recordingLoader(address, () => replayPlaylist(parts, file.target, false), seq => storage.read(file, seq), live);
    media = new Player({ loader, lowLatencyMode: false, enableWorker: true });
    media.on(Player.Events.ERROR, (_, problem) => {
      if (live() && problem.fatal) { reset(); render("Recording unavailable or incomplete."); }
    });
    media.loadSource(address);
    media.attachMedia(video);
    if (!live()) return;
    breaks = mountRecordingBreaks(body.querySelector<HTMLElement>("[data-break-controls]")!, video, storage, file, live, button);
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
      if (action?.startsWith("break")) return await breaks?.act(action, index);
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
      if (action === "storage") {
        pending = undefined;
        if (editor) editor.keyword = body.querySelector<HTMLInputElement>("[data-keyword]")?.value ?? editor.keyword;
        await inspect(token);
      } else if (action === "cancel-rule" && rule && visible(rule.station)) {
        shelf = await store.cancel(rule);
        message = "Schedule cancelled.";
      } else if (action === "keep") pending = undefined;
      else if (file && listed(file) && ["play", "export", "copy", "move", "confirm-move", "delete",
          "confirm-delete", "restore", "purge", "confirm-purge"].includes(action ?? "")) {
        const permitted = () => current() && token === generation && !!listed(file);
        if (action === "delete" || action === "purge" || action === "move") {
          pending = file;
          moving = action === "move";
        } else if (action === "restore" || (pending === file && (action === "confirm-delete" || action === "confirm-purge"))) {
          const operation = action === "restore" ? "restore" : action === "confirm-purge" ? "purge" : "remove";
          pending = undefined;
          shelf = await store.manage(file, operation, permitted);
          review = undefined;
          message = operation === "purge" ? "Recording permanently deleted." :
            operation === "restore" ? "Recording restored." : "In Recently removed. Choose Restore to undo.";
        } else if (label(file) && review?.get(file)?.state === "Complete" &&
            (action === "copy" || (action === "confirm-move" && pending === file && moving))) {
          pending = undefined;
          message = await transfer(file, action === "confirm-move", token);
        } else if (label(file) && (action === "play" || action === "export")) return await openFile(file, action === "export", token);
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
    } catch (error) {
      message = action === "copy" || action === "confirm-move" ?
        ((error as Error)?.name === "AbortError" ? "Cancelled. Original kept." :
          "Couldn’t verify the transfer. Original kept. Check the chosen folder for an incomplete copy.") :
        "Could not complete that action. Check storage, active recordings or playback, and duplicate schedules.";
    } finally {
      if (token === generation) {
        busy = false;
        if (!media && !exported) {
          releaseSound?.();
          releaseSound = undefined;
          release();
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
