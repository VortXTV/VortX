import { escapeHtml } from "../lib/dom";
import { freeSpace, offlineInventory, type OfflineItem } from "../lib/offlineInventory";
import { currentOfflineHost, offlineStatus, offlineSupported } from "../lib/offlineStorage";
import { offlineViewer } from "../lib/offlineViewer";
import { onSessionAuthority } from "../lib/vault";
import { viewerStorageChanged } from "../lib/viewerLocal";

function bytes(size: number) {
  const unit = size >= 1e9 ? 3 : size >= 1e6 ? 2 : size >= 1e3 ? 1 : 0;
  return (size / 1000 ** unit).toLocaleString(undefined, { maximumFractionDigits: 2 }) + [" B", " KB", " MB", " GB"][unit];
}
function clock(seconds: number) {
  const whole = Math.floor(seconds);
  const minutes = Math.floor(whole / 60);
  return (minutes >= 60 ? Math.floor(minutes / 60) + ":" + String(minutes % 60).padStart(2, "0") : minutes) +
    ":" + String(whole % 60).padStart(2, "0");
}

function card(row: OfflineItem) {
  const title = escapeHtml(row.title);
  if (row.unavailable) return `<li class="offline-row">
    <div><h2>${title}</h2><p class="muted">${bytes(row.bytes)} · Incomplete copy. Delete it or import the original again.</p></div>
    <button class="chip" data-offline-delete aria-label="Delete incomplete copy">Delete</button></li>`;
  return `<li class="offline-row">
    <div><h2>${title}</h2><p class="muted">${bytes(row.bytes)} · ${clock(row.duration)} · Saved ${new Date(row.savedAt).toLocaleDateString()}</p>
    ${row.position ? `<progress value="${row.position}" max="${row.duration}" aria-label="Progress for ${title}"></progress>` : ""}</div>
    <div class="offline-actions">
      <button class="chip" data-offline-play aria-label="${row.position ? "Resume" : "Play"} ${title}">${row.position ? "Resume at " + clock(row.position) : "Play"}</button>
      ${row.position ? `<button class="chip" data-offline-restart aria-label="Restart ${title}">Start over</button>` : ""}
      <button class="chip" data-offline-delete aria-label="Delete ${title}">Delete</button>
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
          <button class="chip" data-offline-clear hidden>Delete all</button>
        </div>
      </div>
      <ul data-offline-list aria-label="Saved videos"></ul>
      <p class="muted">Copies and playback positions stay on this device. Signing out, switching accounts, removing this profile or clearing site data can erase them. Keep your originals.</p>
    </div>`;
  const get = <T extends HTMLElement = HTMLElement>(name: string) => body.querySelector<T>(`[data-offline-${name}]`)!;
  const shelf = get("shelf"), list = get("list"), prompt = get("prompt"), player = get("player");
  const picker = get<HTMLInputElement>("file"), add = get<HTMLButtonElement>("import"), clear = get("clear");
  const persist = get<HTMLButtonElement>("persist");
  const life = new AbortController();
  const current = () => !life.signal.aborted && root.isConnected && viewer.current();
  let active: AbortController | undefined;
  let stopVideo: ((remember: boolean) => Promise<void>) | undefined;
  let generation = 0;
  const announce = (text: string) => { if (current()) status.textContent = text; };
  const restore = (target?: HTMLElement) => (target?.isConnected ? target : add).focus({preventScroll:true});
  function reset(target?: HTMLElement) {
    prompt.replaceChildren();
    prompt.hidden = true;
    shelf.hidden = false;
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

  async function refresh(text = "", focus?: string) {
    const mine = ++generation;
    add.disabled = true;
    try {
      const rows = await library.list();
      if (!current() || mine !== generation) return;
      get("total").textContent = rows.length + (rows.length === 1 ? " video" : " videos") + " · " +
        bytes(rows.reduce((sum, row) => sum + row.bytes, 0));
      list.innerHTML = rows.map(card).join("");
      [...list.children].forEach((node, index) => {
        const row = rows[index];
        const play = node.querySelector<HTMLButtonElement>("[data-offline-play]");
        if (play) play.onclick = () => void open(row, play);
        const restart = node.querySelector<HTMLButtonElement>("[data-offline-restart]");
        if (restart) restart.onclick = () => void open(row, restart, true);
        const remove = node.querySelector<HTMLButtonElement>("[data-offline-delete]")!;
        remove.onclick = () => confirm(remove, row);
      });
      clear.hidden = !rows.length;
      add.disabled = false;
      announce(text || (rows.length ? "" : "No saved videos yet."));
      if (focus) restore(list.children[rows.findIndex(row => row.id === focus)]?.querySelector("[data-offline-play]") ?? add);
    } catch {
      if (!current() || mine !== generation) return;
      list.replaceChildren();
      clear.hidden = false;
      announce(storageError);
    }
    void measure();
  }
  function confirm(target: HTMLElement, row?: OfflineItem) {
    if (!current() || shelf.hidden || active) return;
    shelf.hidden = true;
    prompt.hidden = false;
    prompt.innerHTML = `<p>${row ? "Delete “" + escapeHtml(row.title) + "” from this device?" : "Delete all offline videos for this profile on this device?"}</p>
      <div class="offline-actions"><button class="chip" data-offline-cancel>Cancel</button>
      <button class="chip" data-offline-confirm>${row ? "Delete video" : "Delete all videos"}</button></div>`;
    const cancel = get("cancel"), remove = get<HTMLButtonElement>("confirm");
    cancel.onclick = () => reset(target);
    cancel.focus();
    remove.onclick = async () => {
      if (!current() || !remove.isConnected || remove.disabled) return;
      remove.disabled = true;
      cancel.hidden = true;
      try {
        if (row) await library.remove(row.id); else await library.clear();
        if (current()) { reset(); await refresh(row ? "Video deleted." : "Offline videos deleted.", "import"); }
      } catch { if (current()) { reset(target); announce("Couldn’t delete the selected videos. Check storage access."); } }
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

  async function open(row: OfflineItem, target: HTMLElement, restart = false) {
    if (!current() || active || shelf.hidden || document.hidden) return;
    const job = begin("Checking saved video…");
    try {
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
          <button class="chip" data-offline-ahead>Forward 10s</button></div>`;
      const video = player.querySelector("video")!;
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
      if (current()) {
        player.replaceChildren();
        player.hidden = true;
        reset(target);
        announce(job.signal.aborted ? "Cancelled." : "Couldn’t open this copy. Check storage or import the video again.");
      }
    } finally { active = undefined; }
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
  clear.onclick = () => confirm(clear);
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
    if (document.hidden) { active?.abort(); void stopVideo?.(true); }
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
