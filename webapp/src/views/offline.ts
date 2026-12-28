import { localVideoSound } from "../lib/localVideoSound";
import { copyMedia, folderHint, mediaBytes as bytes, mediaPicker, type MediaReview } from "../lib/managedMedia";
import { mountLocalTrip, tripChoices } from "./tripPlanner";
import { escapeHtml } from "../lib/dom";
import { freeSpace, offlineInventory, type OfflineItem } from "../lib/offlineInventory";
import { currentOfflineHost, offlineStatus, offlineSupported } from "../lib/offlineStorage";
import { offlineViewer } from "../lib/offlineViewer";
import { onSessionAuthority } from "../lib/vault";
import { viewerStorageChanged } from "../lib/viewerLocal";

function clock(seconds: number) {
  const whole = Math.floor(seconds);
  const minutes = Math.floor(whole / 60);
  return (minutes >= 60 ? Math.floor(minutes / 60) + ":" + String(minutes % 60).padStart(2, "0") : minutes) +
    ":" + String(whole % 60).padStart(2, "0");
}

function card(row: OfflineItem, manage: boolean, result?: MediaReview) {
  const title = escapeHtml(row.title);
  const size = bytes(row.expected ?? row.bytes) + " estimated";
  const info = result ? result.state + " · " + bytes(result.verified) + " verified · " : "";
  const playable = !row.unavailable && (!result || result.state === "Complete");
  const copy = result?.state === "Complete" && mediaPicker();
  if (row.removed) return `<li class="offline-row"><div><h2>${title}</h2><p class="muted">${size}</p></div>
    ${manage ? `<div class="offline-actions"><button class="chip" data-offline-restore aria-label="Restore ${title}">Restore</button>
    <button class="chip" data-offline-purge aria-label="Delete ${title} permanently">Delete permanently…</button></div>` : ""}</li>`;
  return `<li class="offline-row">
    <div><h2>${title}</h2><p class="muted">${info}${size} · ${playable ?
      clock(row.duration) + " · Saved " + new Date(row.savedAt).toLocaleDateString() :
      row.unavailable ? "Incomplete copy. Keep your original." : "Check this copy again."}</p>
    ${row.position ? `<progress value="${row.position}" max="${row.duration}" aria-label="Progress for ${title}"></progress>` : ""}</div>
    <div class="offline-actions">
      ${playable ? `<button class="chip" data-offline-play aria-label="${row.position ? "Resume" : "Play"} ${title}">${row.position ? "Resume at " + clock(row.position) : "Play"}</button>` : ""}
      ${playable && row.position ? `<button class="chip" data-offline-restart aria-label="Restart ${title}">Start over</button>` : ""}
      ${copy ? `<button class="chip" data-offline-copy aria-label="Copy ${title} to folder">Copy to folder</button>` : ""}
      ${copy && manage ? `<button class="chip" data-offline-move aria-label="Move ${title} to folder">Move to folder…</button>` : ""}
      ${manage ? `<button class="chip" data-offline-delete aria-label="Remove ${title}">Remove…</button>` : ""}
    </div></li>`;
}

const unavailable = "Choose an unlocked adult profile to open Offline. Account profiles need a verified selection in Library first.";
const storageError = "Couldn’t open device storage. Check site permissions and available space, then reopen Offline.";

/** No catalogue, artwork, progress sync, native shell or fallback source. */
export function renderOffline(host: HTMLElement): () => void {
  const viewer = offlineViewer();
  const supported = offlineSupported();
  host.innerHTML = `<section class="offline-home" aria-labelledby="offline-heading">
    <a href="#/library" class="chip">Back to Library</a>
    <h1 class="page-title" id="offline-heading">Offline</h1>
    <p data-offline-status role="status" aria-live="polite"></p>
    <div data-offline-body></div></section>`;
  const root = host.querySelector<HTMLElement>(".offline-home")!;
  const status = root.querySelector<HTMLElement>("[data-offline-status]")!;
  const body = root.querySelector<HTMLElement>("[data-offline-body]")!;
  if (!viewer || !supported) {
    status.textContent = !viewer ? unavailable : offlineStatus(currentOfflineHost());
    return () => root.remove();
  }
  let library: ReturnType<typeof offlineInventory>;
  try { library = offlineInventory(viewer); }
  catch { status.textContent = storageError; return () => root.remove(); }
  body.innerHTML = `<section data-offline-player hidden></section>
    <div data-offline-prompt hidden></div>
    <div data-offline-shelf>
      <p class="muted">Import a clear MP4 or M4V, or choose Save for offline in the player for eligible videos. Open this page before disconnecting.</p>
      <div class="offline-row">
        <div><strong data-offline-total></strong><p class="muted" data-offline-space></p><p class="muted" data-offline-keep></p></div>
        <div class="offline-actions">
          <button class="chip" data-offline-import disabled>Import video</button>
          <input type="file" data-offline-file hidden accept="video/mp4,video/x-m4v,.mp4,.m4v" />
          <button class="chip" data-offline-persist hidden>Request persistent storage</button>
          <button class="chip" data-offline-review disabled>Review storage</button>
          <button class="chip" data-offline-clear hidden>Remove all…</button>
        </div>
      </div>
      <p data-offline-report class="muted"></p>
      <ul data-offline-list aria-label="Saved videos"></ul>
      <section data-offline-trip aria-label="Saved video trip plan"></section>
      <section data-offline-removed hidden>
        <h2>Recently removed</h2>
        <p>Restore to undo. Only permanent deletion frees space.</p>
        <ul data-offline-trash aria-label="Recently removed"></ul>
      </section>
      <p class="muted">Copies and playback positions stay on this device. Signing out, switching accounts, removing this profile or clearing site data can erase them. Keep your originals.</p>
    </div>`;
  const get = <T extends HTMLElement = HTMLElement>(name: string) => body.querySelector<T>(`[data-offline-${name}]`)!;
  const shelf = get("shelf"), list = get("list"), prompt = get("prompt"), player = get("player");
  const picker = get<HTMLInputElement>("file"), add = get<HTMLButtonElement>("import"), clear = get("clear");
  const persist = get<HTMLButtonElement>("persist");
  const review = get<HTMLButtonElement>("review"), trash = get("trash");
  let selected: OfflineItem[] = [];
  const life = new AbortController();
  const current = () => !life.signal.aborted && root.isConnected && viewer.current();
  let active: AbortController | undefined;
  let stopVideo: ((remember: boolean) => Promise<void>) | undefined;
  let generation = 0;
  const tripBudget = tripChoices();
  let trip: ReturnType<typeof mountLocalTrip> | undefined;
  let remountTrip: (() => NonNullable<typeof trip>) | undefined;
  const announce = (text: string) => { if (current()) status.textContent = text; };
  const restore = (target?: HTMLElement) => (target?.isConnected ? target : add).focus({preventScroll:true});
  function reset(target?: HTMLElement) {
    prompt.replaceChildren();
    prompt.hidden = true;
    shelf.hidden = false;
    if (!trip && !document.hidden && current()) trip = remountTrip?.();
    if (target) restore(target);
  }

  async function measure() {
    const space = await freeSpace();
    if (!current()) return;
    get("space").textContent = space === null ? "Free space unavailable" : "Estimated site space left · " + bytes(space);
    let kept = false;
    try {
      kept = await navigator.storage.persisted();
      if (current()) persist.hidden = kept || typeof navigator.storage.persist !== "function";
    } catch { /* Storage management is optional. */ }
    if (current()) get("keep").textContent = kept ? "Persistent storage enabled" : "The browser may clear files when space runs low.";
  }

  async function refresh(text = "", focus?: string, reports?: Map<string, MediaReview>) {
    const mine = ++generation;
    trip?.dispose();
    trip = remountTrip = undefined;
    add.disabled = review.disabled = true;
    try {
      const all = await library.list(true);
      const rows = all.filter(item => !item.removed), removed = all.filter(item => item.removed);
      if (!current() || mine !== generation) return;
      selected = rows;
      const result = (row: OfflineItem) => reports?.get(JSON.stringify(row));
      const verified = rows.reduce((sum, row) => sum + (result(row)?.verified ?? 0), 0);
      get("total").textContent = rows.length + (rows.length === 1 ? " video" : " videos") + " · " +
        bytes(all.reduce((sum, row) => sum + (row.expected ?? row.bytes), 0)) + " estimated including Recently removed";
      get("report").textContent = (reports ? bytes(verified) + " verified in saved videos. " +
        (mediaPicker() ? folderHint : "Verified folder copies are unavailable here.") : "") +
        (library.canManage ? "" : " Removal and moves need a browser that can protect active playback across tabs.");
      list.innerHTML = rows.map(row => card(row, library.canManage, result(row))).join("");
      get("removed").hidden = !removed.length;
      trash.innerHTML = removed.map(row => card(row, library.canManage)).join("");
      [...trash.children].forEach((node, index) => {
        const restore = node.querySelector<HTMLButtonElement>("[data-offline-restore]");
        const purge = node.querySelector<HTMLButtonElement>("[data-offline-purge]");
        if (restore) restore.onclick = () => void change(restore, [removed[index]], "restore");
        if (purge) purge.onclick = () => confirm(purge, [removed[index]], "purge");
      });
      [...list.children].forEach((node, index) => {
        const row = rows[index];
        const play = node.querySelector<HTMLButtonElement>("[data-offline-play]");
        if (play) play.onclick = () => void open(row, play);
        const restart = node.querySelector<HTMLButtonElement>("[data-offline-restart]");
        if (restart) restart.onclick = () => void open(row, restart, true);
        const remove = node.querySelector<HTMLButtonElement>("[data-offline-delete]");
        if (remove) remove.onclick = () => confirm(remove, [row], "remove");
        const copy = node.querySelector<HTMLButtonElement>("[data-offline-copy]");
        if (copy) copy.onclick = () => void transfer(row, copy, false);
        const move = node.querySelector<HTMLButtonElement>("[data-offline-move]");
        if (move) move.onclick = () => confirm(move, [row], "move");
      });
      clear.hidden = !rows.length || !library.canManage;
      review.disabled = false;
      add.disabled = false;
      const saved = rows.flatMap((row, index) => {
        const play = list.children[index]?.querySelector<HTMLButtonElement>("[data-offline-play]");
        return play && !row.removed && !row.unavailable ? [{ row, play }] : [];
      });
      if (saved.length) remountTrip = () => mountLocalTrip(get("trip"), {
        current: () => current() && mine === generation,
        entries: saved.map(({ row }) => ({
          key: row.id, label: row.title, durationMs: Math.round(row.duration * 1000),
          positionMs: Math.round(row.position * 1000), bytes: row.bytes, openLabel: row.position ? "Resume" : "Play",
        })),
        async verify(index, signal) {
          if (active || shelf.hidden || signal.aborted) return false;
          const { row, play } = saved[index];
          const reader = new AbortController();
          const cancel = () => reader.abort();
          signal.addEventListener("abort", cancel, { once: true });
          try {
            await library.protect(reader.signal);
            const { item, file } = await library.open(row.id, reader.signal);
            return !signal.aborted && !shelf.hidden && !active && play.isConnected &&
              JSON.stringify(item) === JSON.stringify(row) && file.size === row.bytes;
          } finally {
            signal.removeEventListener("abort", cancel);
            reader.abort();
          }
        },
        open(index) {
          const { play } = saved[index];
          if (!active && !shelf.hidden && play.isConnected && !play.disabled) play.click();
        },
      }, tripBudget);
      if (!document.hidden) trip = remountTrip?.();
      announce(text || (rows.length ? "" : "No saved videos yet."));
      if (focus === "trash") restore(trash.querySelector<HTMLElement>("[data-offline-restore]") ?? add);
      else if (focus === "review") restore(review);
      else if (focus) restore(list.children[rows.findIndex(row => row.id === focus)]?.querySelector("[data-offline-play]") ?? add);
    } catch {
      if (!current() || mine !== generation) return;
      list.replaceChildren();
      trash.replaceChildren();
      get("removed").hidden = clear.hidden = true;
      get("report").textContent = get("total").textContent = "";
      review.disabled = false;
      announce(storageError);
    }
    void measure();
  }
  type Change = "remove" | "restore" | "purge";
  async function change(target: HTMLElement, items: OfflineItem[], action: Change) {
    if (!current() || !target.isConnected || active || document.hidden) return;
    const job = begin("Updating saved videos…");
    try {
      await library.manage(items, action, job.signal);
      if (!current()) return;
      reset();
      await refresh(action === "purge" ? "Permanently deleted." : action === "restore" ? "Video restored." :
        "In Recently removed. Choose Restore to undo.", action === "remove" ? "trash" : items[0].id);
    } catch {
      if (current()) { reset(target); announce(job.signal.aborted ? "Cancelled." :
        "Couldn’t change those videos. Check storage and stop active playback in other tabs."); }
    } finally { active = undefined; }
  }
  function confirm(target: HTMLElement, items: OfflineItem[], action: "remove" | "move" | "purge") {
    if (!current() || !target.isConnected || shelf.hidden || active || document.hidden || !items.length) return;
    shelf.hidden = true;
    prompt.hidden = false;
    const label = items.length === 1 ? "“" + escapeHtml(items[0].title) + "”" : items.length + " saved videos";
    const question = action === "purge" ? "Permanently delete " + label + " and its playback position? This can’t be undone." :
      action === "move" ? "Copy " + label + " outside this profile? After verification, the original goes to Recently removed." :
      "Move " + label + " to Recently removed? You can restore it before permanent deletion.";
    prompt.innerHTML = `<p>${question}</p><div class="offline-actions"><button class="chip" data-offline-cancel>Cancel</button>
      <button class="chip" data-offline-confirm>${action === "purge" ? "Delete permanently" : action === "move" ? "Choose folder and move" : "Remove"}</button></div>`;
    const cancel = get("cancel"), confirm = get("confirm");
    cancel.onclick = () => reset(target);
    cancel.focus();
    confirm.onclick = () => {
      if (!confirm.isConnected || !current() || document.hidden) return;
      reset(target);
      if (action === "move") void transfer(items[0], target, true);
      else void change(target, items, action);
    };
  }
  function begin(message: string) {
    const job = active = new AbortController();
    shelf.hidden = true;
    prompt.hidden = false;
    prompt.innerHTML = '<button class="chip" data-offline-cancel>Cancel</button>';
    const cancel = get("cancel");
    cancel.onclick = () => job.abort();
    cancel.focus();
    announce(message);
    return job;
  }

  review.onclick = async () => {
    if (!current() || active || shelf.hidden || document.hidden || review.disabled) return;
    const job = begin("Checking saved videos…");
    const reports = new Map<string, MediaReview>();
    try {
      const rows = await library.list();
      for (const [index, row] of rows.entries()) {
        if (!current() || job.signal.aborted) throw Error();
        announce("Checking video " + (index + 1) + " of " + rows.length + "…");
        reports.set(JSON.stringify(row), await library.inspect(row, job.signal));
      }
      if (!current() || job.signal.aborted) throw Error();
      reset();
      await refresh("Storage review complete.", "review", reports);
    } catch {
      if (current()) { reset(review); announce(job.signal.aborted ? "Cancelled." : storageError); }
    } finally { active = undefined; }
  };

  async function transfer(row: OfflineItem, target: HTMLElement, move: boolean) {
    if (!current() || !target.isConnected || active || shelf.hidden || document.hidden) return;
    const job = begin("Choose a local folder.");
    const live = () => current() && !document.hidden && !job.signal.aborted;
    const reader = new AbortController();
    job.signal.addEventListener("abort", () => reader.abort(), { once: true });
    try {
      let released: (() => Promise<void>) | undefined;
      const name = await copyMedia("mp4", live, async () => {
        released = await library.protect(reader.signal);
        announce("Checking saved video…");
        const { item, file } = await library.open(row.id, reader.signal);
        if (JSON.stringify(item) !== JSON.stringify(row)) throw Error();
        const block = 4 * 1024 * 1024;
        return { bytes: file.size, count: Math.ceil(file.size / block),
          read: async index => new Uint8Array(await file.slice(index * block, (index + 1) * block).arrayBuffer()) };
      }, (size, checking) => announce((checking ? "Verifying " : "Copying ") + bytes(size) + " of " + bytes(row.bytes)));
      reader.abort();
      await released?.();
      if (!live()) throw Error();
      if (move) await library.manage([row], "remove", job.signal);
      if (!current()) return;
      reset(target);
      if (move) await refresh("Verified " + name + " · Restore the original in Recently removed.", "trash");
      else announce("Verified " + name + " · Original kept.");
    } catch (error) {
      if (current()) {
        reset(target);
        announce(job.signal.aborted || (error as Error)?.name === "AbortError" ? "Cancelled. Original kept." :
          "Couldn’t complete the transfer. Original kept. Check the chosen folder for an incomplete copy.");
      }
    } finally { reader.abort(); active = undefined; }
  }

  async function open(row: OfflineItem, target: HTMLElement, restart = false) {
    if (!current() || !list.contains(target) || active || shelf.hidden || document.hidden) return;
    const job = begin("Checking saved video…");
    try {
      await library.protect(job.signal);
      const {item, file} = await library.open(row.id, job.signal);
      if (!current() || job.signal.aborted || document.hidden) throw Error();
      reset();
      shelf.hidden = true;
      player.hidden = false;
      player.innerHTML = `<h2>${escapeHtml(item.title)}</h2>
        <video controls playsinline disablepictureinpicture disableremoteplayback controlslist="nodownload noremoteplayback" aria-label="${escapeHtml(item.title)}"></video>
        <div class="offline-actions"><button class="chip" data-offline-stop>Stop</button>
          <button class="chip" data-offline-back>Back 10s</button>
          <button class="chip" data-offline-toggle>Play</button>
          <button class="chip" data-offline-ahead>Forward 10s</button>
          <button class="chip" data-offline-night hidden></button></div>`;
      const video = player.querySelector("video")!;
      const releaseSound = localVideoSound(video, get("night"), () => current() && !job.signal.aborted && video.isConnected);
      job.signal.addEventListener("abort", releaseSound, { once: true });
      const url = URL.createObjectURL(file);
      let last = 0, ready = false;
      const owns = () => current() && !job.signal.aborted && video.isConnected && video.src === url;
      const save = () => {
        if (!ready || !owns() || video.seeking) return;
        last = performance.now();
        void library.resume(item, video.currentTime).catch(() => {
          if (owns()) announce("Couldn’t update the saved position. Playback can continue.");
        });
      };
      const stop = stopVideo = async (remember: boolean, text = "") => {
        if (job.signal.aborted) return;
        const seconds = video.ended ? 0 : video.currentTime;
        const keep = remember && ready && owns() && !video.seeking;
        job.abort();
        stopVideo = undefined;
        video.pause();
        video.removeAttribute("src");
        video.load();
        URL.revokeObjectURL(url);
        player.replaceChildren();
        player.hidden = true;
        if (keep) {
          try { await library.resume(item, seconds); }
          catch { text = "Couldn’t update the saved position."; }
        }
        if (!current()) return;
        shelf.hidden = false;
        await refresh(text, item.id);
      };
      const toggle = get("toggle");
      const play = () => video.play().catch(() => { if (owns()) announce("Press Play to start this video."); });
      toggle.onclick = () => { if (owns()) { if (video.paused) void play(); else video.pause(); } };
      get("back").onclick = () => { if (owns()) video.currentTime = Math.max(0, video.currentTime - 10); };
      get("ahead").onclick = () => { if (owns()) video.currentTime = Math.min(item.duration, video.currentTime + 10); };
      get("stop").onclick = () => void stop(true);
      video.onloadedmetadata = () => {
        if (!owns()) return;
        if (!restart && item.position) video.currentTime = item.position;
        ready = true;
        void play();
      };
      video.onplay = () => { if (owns()) { toggle.textContent = "Pause"; announce(""); } };
      video.onpause = () => { if (owns()) { toggle.textContent = "Play"; save(); } };
      video.ontimeupdate = () => { if (performance.now() - last >= 5000) save(); };
      video.onended = () => void stop(true);
      for (const event of ["encrypted", "waitingforkey", "webkitneedkey", "error"])
        video.addEventListener(event, () => void stop(false, "This copy can’t play here. Delete it or import a supported MP4."));
      video.src = url;
      toggle.focus();
    } catch {
      if (stopVideo) await stopVideo(false);
      if (current()) {
        player.replaceChildren();
        player.hidden = true;
        reset(target);
        announce(job.signal.aborted ? "Cancelled." : "Couldn’t open this copy. Check storage or import the video again.");
      }
    } finally { if (!stopVideo) job.abort(); active = undefined; }
  }

  add.onclick = () => {
    if (!current() || document.hidden || active || shelf.hidden) return;
    try { picker.click(); } catch { announce("The file picker is unavailable here."); }
  };
  picker.onchange = async () => {
    const file = picker.files?.[0];
    picker.value = "";
    if (!file || !current() || active || shelf.hidden || document.hidden) return;
    if (!/\.(?:mp4|m4v)$/i.test(file.name)) return announce("Choose an MP4 or M4V video.");
    const job = begin("Checking and saving " + bytes(file.size) + "…");
    try {
      const row = await library.save(file, file.name.replace(/\.[^.]+$/, ""), 0, job.signal);
      if (current()) { reset(); await refresh("Saved on this device.", row.id); }
    } catch (error) {
      if (!current()) return;
      reset(add);
      announce(job.signal.aborted ? "Import cancelled." : (error as Error)?.name === "QuotaExceededError" ?
        "Not enough space. Delete a saved video or select a smaller file." :
        "Couldn’t import this video. Check storage access and choose a complete, unprotected MP4 or M4V.");
    } finally { active = undefined; }
  };
  clear.onclick = () => confirm(clear, selected, "remove");
  persist.onclick = async () => {
    if (!current() || persist.hidden || shelf.hidden || document.hidden) return;
    persist.disabled = true;
    try {
      const kept = await navigator.storage.persist();
      announce(kept ? "Persistent storage enabled." : "The browser declined persistent storage.");
      await measure();
    } catch { announce("Storage retention is unavailable here."); }
    finally { persist.disabled = false; }
  };

  const unsubscribe = onSessionAuthority(retire);
  function dispose() {
    if (life.signal.aborted) return;
    unsubscribe();
    active?.abort();
    trip?.dispose();
    void stopVideo?.(current());
    life.abort();
    root.remove();
  }
  function retire() {
    if (!root.isConnected) return dispose();
    dispose();
    host.innerHTML = `<p role="status">${unavailable}</p><a href="#/library" class="chip">Back to Library</a>`;
  }
  const options = { signal:life.signal };
  window.addEventListener("vortx:profile-changed", retire, options);
  window.addEventListener("vortx:addons-changed", () => { if (!current()) retire(); }, options);
  window.addEventListener("storage", event => {
    if (viewerStorageChanged(event) || event.key === viewer.key || !current()) retire();
  }, options);
  window.addEventListener("pagehide", dispose, options);
  document.addEventListener("visibilitychange", () => {
    if (!current()) return retire();
    if (document.hidden) {
      trip?.dispose();
      trip = undefined;
      tripBudget.expanded = false;
      active?.abort();
      void stopVideo?.(true);
    } else if (!active && !shelf.hidden && !add.disabled) void refresh();
  }, options);
  document.addEventListener("keydown", event => {
    if (event.repeat && (event.key === "Enter" || event.key === " ") && event.target instanceof HTMLElement &&
        root.contains(event.target) && event.target.matches("button")) { event.preventDefault(); return; }
    if (event.key !== "Escape" || event.repeat || event.defaultPrevented) return;
    const back = get("cancel") || get("stop");
    if (back && !back.hidden) { event.preventDefault(); back.click(); }
  }, options);
  void refresh();
  return dispose;
}
