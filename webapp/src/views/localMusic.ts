import { captureIdlePlayback, nativePlaybackOwned } from "../lib/desktop";
import { checkMP4 } from "../lib/offlineInventory";
import { onProfilesChange } from "../lib/profiles";
import { parseRoute } from "../lib/router";
import { onSessionAuthority } from "../lib/vault";
import { viewerLocal, viewerStorageChanged } from "../lib/viewerLocal";

const formats = new Map(Object.entries({
  mp3: "audio/mpeg", wav: "audio/wav", m4a: "audio/mp4", aac: "audio/aac", flac: "audio/flac",
  ogg: "audio/ogg", opus: "audio/ogg",
}));

// Restrict object URLs to selected audio containers. Never pass playlists, paths
// or the picker's suggested content type to the media engine.
async function localTrack(file: File, supported: string[], signal: AbortSignal) {
  if (!(file instanceof File) || !file.size || /[\x00-\x1f\x7f/\\:\u202a-\u202e\u2066-\u2069]/.test(file.name)) return;
  const ext = /\.(\w+)$/.exec(file.name)?.[1].toLowerCase() ?? "";
  if (!supported.includes(ext) || (file.type && !/^audio\//i.test(file.type) && file.type !== "application/ogg")) return;
  const bytes = new Uint8Array(await file.slice(0, 40).arrayBuffer());
  const head = String.fromCharCode(...bytes);
  const valid = ext === "wav" ? head.startsWith("RIFF") && head.slice(8, 12) === "WAVE" :
    ext === "flac" ? head.startsWith("fLaC") : ext === "m4a" ? head.slice(4, 8) === "ftyp" :
    ext === "ogg" || ext === "opus" ? head.startsWith("OggS") && /OpusHead|vorbis/.test(head) :
    head.startsWith("ID3") || (bytes[0] === 255 && (bytes[1] & 224) === 224);
  if (!valid || signal.aborted) return;
  if (ext === "m4a") await checkMP4(file, signal, "audio");
  return { name: file.name, source: file.slice(0, file.size, formats.get(ext)) };
}

function clock(seconds: number) {
  return Math.floor(seconds / 60) + ":" + String(Math.floor(seconds % 60)).padStart(2, "0");
}

export function mountLocalMusic(host: HTMLElement, lifetime: AbortSignal, busy?: () => boolean) {
  if (typeof Audio !== "function" || typeof File !== "function" || typeof File.prototype.arrayBuffer !== "function" ||
      typeof URL.createObjectURL !== "function" || typeof URL.revokeObjectURL !== "function") return;
  const picker = document.createElement("input");
  picker.type = "file";
  if (picker.type !== "file" || !picker.files || !("multiple" in picker) ||
      (document.documentElement.classList.contains("tv") && !picker.showPicker)) return;
  const probe = document.createElement("audio");
  const supported = [...formats].filter(([, mime]) => probe.canPlayType?.(mime)).map(([ext]) => ext);
  const viewer = viewerLocal("music");
  const idle = () => !busy?.() && !nativePlaybackOwned() && !document.pictureInPictureElement &&
    document.getElementById("player")?.classList.contains("hidden") !== false &&
    !document.getElementById("detail-host")?.classList.contains("active");
  if (!supported.length || !viewer || !idle()) return;

  const open = host.appendChild(document.createElement("button"));
  open.type = "button";
  open.className = "chip";
  open.textContent = "Music";
  open.setAttribute("data-music", "open");
  open.setAttribute("aria-controls", "library-music");
  open.setAttribute("aria-expanded", "false");
  const panel = host.appendChild(document.createElement("section"));
  panel.id = "library-music";
  panel.setAttribute("aria-label", "Music");
  panel.hidden = true;
  let close: (() => void) | undefined;
  function retire() {
    close?.();
    open.remove();
    panel.remove();
    offSession();
    offProfile();
  }
  const offSession = onSessionAuthority(retire), offProfile = onProfilesChange(() => { if (!viewer.current()) retire(); });
  lifetime.addEventListener("abort", retire, { once: true });

  open.addEventListener("click", () => {
    if (close) return close();
    if (!viewer.current()) return retire();
    if (lifetime.aborted || !host.isConnected || document.hidden || !idle() || parseRoute().name !== "library") return;
    const desktopIdle = captureIdlePlayback();
    const room = new AbortController();
    const options = { signal: room.signal };
    panel.innerHTML = `<div class="music-line">
      <h2 class="rail-title">Music</h2>
      <input type="file" multiple hidden accept="${supported.map(ext => "." + ext).join(",")}">
      <button type="button" class="chip" data-music="add">Add audio files</button>
      <button type="button" class="chip" data-music="close">Close</button>
    </div>
    <p class="muted">Only on this device. Leaving Music or switching apps clears the queue.</p>
    <p data-music="notice" role="status"></p>
    <div data-music="controls" hidden>
      <strong data-music="now" dir="auto" aria-live="polite"></strong>
      <div class="music-line">
        <button type="button" class="chip" data-music="previous">Previous</button>
        <button type="button" class="btn-primary" data-music="play">Play</button>
        <button type="button" class="chip" data-music="next">Next</button>
        <span data-music="time"></span>
      </div>
      <input data-music="seek" type="range" aria-label="Track position" min="0" step="0.1" disabled>
      <div class="music-line"><input type="search" class="field" data-music="search" aria-label="Filter tracks"
        autocomplete="off" spellcheck="false" placeholder="Filter tracks">
        <button type="button" class="chip" data-music="clear">Clear queue</button>
      </div>
      <p data-music="count" class="muted" role="status"></p>
      <ol aria-label="Music queue"></ol>
    </div>`;
    const get = <T extends HTMLElement = HTMLElement>(name: string) => panel.querySelector<T>(`[data-music="${name}"]`)!;
    const file = panel.querySelector<HTMLInputElement>('input[type="file"]')!;
    const add = get<HTMLButtonElement>("add"), play = get<HTMLButtonElement>("play"), notice = get("notice");
    const search = get<HTMLInputElement>("search"), seek = get<HTMLInputElement>("seek"), list = panel.querySelector("ol")!;
    const tracks: { name: string; source: Blob }[] = [];
    let index = 0, attempt = 0, selection: AbortController | undefined;
    let picking = false, wanted = false, audio: HTMLAudioElement | undefined, url = "";
    let loading: ReturnType<typeof setTimeout> | undefined;
    function pause() {
      wanted = false;
      ++attempt;
      clearTimeout(loading);
      try { audio?.pause(); } catch { /* Clear the source on teardown. */ }
    }
    function release() {
      const old = audio;
      pause();
      audio = undefined;
      if (old) {
        old.removeAttribute("src");
        try { old.load(); } catch { /* Still revoke the source. */ }
      }
      if (url) URL.revokeObjectURL(url);
      url = "";
    }
    function leave() {
      if (room.signal.aborted) return;
      close = undefined;
      room.abort();
      clearInterval(timer);
      selection?.abort();
      release();
      tracks.length = 0;
      file.value = search.value = list.textContent = get("now").textContent = "";
      panel.hidden = true;
      panel.textContent = "";
      open.setAttribute("aria-expanded", "false");
    }
    function current() {
      if (room.signal.aborted) return false;
      if (!viewer!.current()) { retire(); return false; }
      if (!panel.isConnected || !desktopIdle() || !idle() || parseRoute().name !== "library") {
        leave(); return false;
      }
      if (!document.hidden) return true;
      // Some system pickers background the page. Retain only the empty picker
      // until a fresh, foreground selection returns to this same viewer.
      if (!picking) leave();
      else if (tracks.length) clear();
      return false;
    }
    function progress() {
      const total = audio?.duration ?? 0, at = audio?.currentTime ?? 0;
      seek.disabled = !Number.isFinite(total) || total <= 0;
      seek.max = String(seek.disabled ? 0 : total);
      seek.value = String(at);
      const time = clock(at) + " / " + (seek.disabled ? "–:––" : clock(total));
      seek.setAttribute("aria-valuetext", time);
      get("time").textContent = time;
    }
    function update() {
      get("now").textContent = tracks[index]?.name ?? "";
      get<HTMLButtonElement>("previous").disabled = index === 0;
      get<HTMLButtonElement>("next").disabled = index >= tracks.length - 1;
      play.textContent = wanted ? "Pause" : "Play";
      list.querySelectorAll<HTMLButtonElement>("button[data-index]").forEach(row => row.setAttribute("aria-current", String(Number(row.dataset.index) === index)));
      progress();
    }
    function draw() {
      list.textContent = "";
      get("controls").hidden = !tracks.length || picking;
      const filter = search.value.trim().toLocaleLowerCase();
      tracks.forEach(({ name }, i) => {
        if (!name.toLocaleLowerCase().includes(filter)) return;
        const row = list.appendChild(document.createElement("li"));
        row.innerHTML = `<button type="button" data-music="track" data-index="${i}" dir="auto"></button>
          <button type="button" class="chip" data-music="remove" data-remove="${i}">Remove</button>`;
        const choose = row.querySelector("button")!;
        choose.textContent = name;
        choose.setAttribute("aria-label", "Play " + name);
        row.querySelector("[data-remove]")!.setAttribute("aria-label", "Remove " + name);
      });
      get("count").textContent = (filter ? list.children.length + " of " : "") + tracks.length + (tracks.length === 1 ? " track" : " tracks");
      update();
    }
    function clear() {
      selection?.abort();
      release();
      tracks.length = index = 0;
      add.disabled = false;
      search.value = notice.textContent = "";
      draw();
    }
    function fail() {
      release();
      notice.textContent = "Couldn’t play this file. Try another track or format.";
      update();
    }
    function start(next: number, resume = false) {
      if (!current() || !tracks[next]) return;
      notice.textContent = "";
      try {
        if (!resume || !audio) {
          release();
          index = next;
          url = URL.createObjectURL(tracks[index].source);
          const element = audio = new Audio();
          let started = false;
          const live = () => audio === element && current();
          element.addEventListener("playing", () => {
            if (!live() || element.paused) return;
            if (!wanted) return leave();
            clearTimeout(loading);
            started = true;
          });
          for (const event of ["loadedmetadata", "durationchange", "timeupdate"]) {
            element.addEventListener(event, () => { if (live()) progress(); });
          }
          for (const event of ["error", "encrypted", "abort"]) element.addEventListener(event, () => { if (live()) fail(); });
          element.addEventListener("pause", () => {
            if (live() && wanted && element.paused && !element.ended) leave();
          });
          element.addEventListener("ended", () => {
            if (!live() || !wanted) return;
            if (!started || !element.ended || element.error || !(element.currentTime > 0) ||
                !Number.isFinite(element.duration) || element.currentTime + 0.5 < element.duration) return fail();
            release();
            if (tracks[index + 1]) start(index + 1);
            else { update(); notice.textContent = "Queue finished."; }
          });
          element.disableRemotePlayback = true;
          element.src = url;
        }
        wanted = true;
        const request = ++attempt;
        const rejected = () => { if (request === attempt && current()) fail(); };
        loading = setTimeout(rejected, 15000);
        void Promise.resolve(audio.play()).catch(rejected);
        update();
      } catch { fail(); }
    }
    function finishPicker() {
      picking = false;
      file.value = "";
      get("controls").hidden = !tracks.length;
    }
    file.addEventListener("cancel", () => { if (current()) finishPicker(); });
    file.addEventListener("change", async () => {
      if (!picking || !current()) { file.value = ""; return; }
      const batch = [...file.files ?? []], request = selection = new AbortController();
      finishPicker();
      add.disabled = true;
      notice.textContent = "Checking files…";
      const accepted = [];
      for (const item of batch) {
        const track = await localTrack(item, supported, request.signal).catch(() => undefined);
        if (request.signal.aborted || !current()) return;
        if (track) accepted.push(track);
      }
      for (const track of accepted) tracks.push(track);
      add.disabled = false;
      search.value = "";
      notice.textContent = accepted.length === batch.length ? "" :
        "Some files weren’t added. Choose unprotected audio in " + supported.join(", ").toUpperCase() + ".";
      draw();
      if (tracks.length) play.focus();
    });
    search.value = "";
    search.addEventListener("input", () => { if (current()) draw(); });
    seek.addEventListener("input", () => {
      if (current() && audio && !seek.disabled) {
        try { audio.currentTime = Math.max(0, Math.min(audio.duration, Number(seek.value))); progress(); }
        catch { notice.textContent = "Can’t seek in this file."; }
      }
    });
    panel.addEventListener("click", event => {
      const button = (event.target as HTMLElement).closest<HTMLButtonElement>("button[data-music]");
      if (!button || button.disabled || !current()) return;
      switch (button.dataset.music) {
        case "close": leave(); open.focus(); break;
        case "add":
          pause();
          picking = true;
          get("controls").hidden = true;
          update();
          try { file.click(); } catch { finishPicker(); notice.textContent = "File picker unavailable."; }
          break;
        case "play":
          if (!wanted) start(index, true);
          else { pause(); update(); }
          break;
        case "track": start(Number(button.dataset.index)); break;
        case "next": start(index + 1); break;
        case "previous": start(index - 1); break;
        case "clear": clear(); add.focus(); break;
        case "remove": {
          const i = Number(button.dataset.remove);
          if (i === index) release();
          tracks.splice(i, 1);
          if (i < index || index === tracks.length) index = Math.max(0, index - 1);
          if (!tracks.length) search.value = "";
          notice.textContent = "";
          draw();
          (list.querySelector("button") ?? (tracks.length ? search : add)).focus();
          break;
        }
      }
    }, options);
    panel.addEventListener("keydown", event => {
      if (event.key === "Escape" && !event.isComposing) { event.preventDefault(); leave(); open.focus(); }
      if (event.key === "Enter" && event.repeat) event.preventDefault();
    }, options);
    close = leave;
    const timer = setInterval(current, 500);
    window.addEventListener("pagehide", leave, options);
    window.addEventListener("hashchange", leave, options);
    window.addEventListener("blur", () => { if (!picking) leave(); }, options);
    window.addEventListener("vortx:profile-changed", retire, options);
    window.addEventListener("storage", event => { if (viewerStorageChanged(event)) retire(); }, options);
    document.addEventListener("visibilitychange", current, options);
    document.addEventListener("play", leave, { ...options, capture: true });
    panel.hidden = false;
    open.setAttribute("aria-expanded", "true");
    add.focus();
  });
}
