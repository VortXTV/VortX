import { onSessionAuthority } from "./vault";
import { viewerLocal, viewerStorageChanged } from "./viewerLocal";

// Original, silent four-second fixture. From this directory:
// ffmpeg -f lavfi -i 'color=0x112239:s=160x90:r=12:d=4,drawbox=x=8:y=43:w=144:h=4:c=0x465873:t=fill[bg];color=0x6cf8d8:s=24x24:r=12:d=4[box];[bg][box]overlay=x=8+30*t:y=32:shortest=1' \
//   -an -c:v libx264 -threads 1 -profile:v baseline -pix_fmt yuv420p -crf 18 -g 12 -bsf:v filter_units=remove_types=6 -movflags +faststart -fflags +bitexact playback-sample.mp4
function sampleURL(): string {
  // Vite embeds the bytes. Use a local blob for media-src and never fall back to a request.
  const { href } = new URL("./playback-sample.mp4?inline", import.meta.url);
  const prefix = "data:video/mp4;base64,";
  if (!href.startsWith(prefix)) throw Error();
  const bytes = Uint8Array.from(atob(href.slice(prefix.length)), c => c.charCodeAt(0));
  return URL.createObjectURL(new Blob([bytes], { type: "video/mp4" }));
}

/** This short-lived element never enters the player, account, add-on or progress pipelines. */
export function playbackSample(host: HTMLElement, owner: { id: string; nativeBinding?: string },
  report?: (message: string, completed?: HTMLVideoElement) => void) {
  const button = host.querySelector<HTMLButtonElement>('[data-action="playback-sample"]');
  const restart = host.querySelector<HTMLButtonElement>('[data-action="restart-sample"]');
  const status = host.querySelector<HTMLElement>("#playback-sample-status");
  const screen = host.querySelector<HTMLElement>("#playback-sample-screen");
  if (!button || !restart || !status || !screen) return;
  const viewer = viewerLocal("playback-sample");
  if (!viewer || viewer.id !== owner.id || viewer.binding !== owner.nativeBinding) {
    button.disabled = true;
    status.textContent = "Video test unavailable for this profile.";
    return;
  }

  const ready = () => button.isConnected && !button.closest("[hidden]") && !document.hidden &&
    !document.getElementById("detail-host")?.classList.contains("active") &&
    document.getElementById("player")?.classList.contains("hidden") !== false && viewer.current();
  let running: { stop: () => void; rewind: () => void } | undefined;
  const start = () => {
    report?.("Running the local H.264 sample…");
    const video = document.createElement("video");
    let url: string;
    try { url = sampleURL(); }
    catch { status.textContent = "The local video sample is unavailable."; report?.(status.textContent); return; }

    const stop = (): void => finish("Video test stopped.");
    const fail = () => finish("This browser could not play the local H.264 sample. Try another browser or device.");
    const check = () => { if (!ready()) stop(); };
    const storage = (event: StorageEvent) => { if (viewerStorageChanged(event)) stop(); };
    const key = (event: KeyboardEvent) => {
      if (!ready()) return stop();
      if (event.key === "Escape") { event.preventDefault(); event.stopPropagation(); stop(); }
      else if (event.repeat && event.key === "Enter" && (event.target === button || event.target === restart)) {
        event.preventDefault();
        event.stopPropagation();
      }
    };
    const search = host.querySelector("#settings-search");
    const off = onSessionAuthority(stop);
    const timer = setTimeout(() => finish("The video test timed out. Try again."), 9000);
    const finish = (message: string, completed = false): void => {
      if (running?.stop !== stop) return;
      running = undefined;
      clearTimeout(timer);
      off();
      window.removeEventListener("keydown", key, { capture: true });
      window.removeEventListener("pagehide", stop);
      window.removeEventListener("hashchange", stop);
      window.removeEventListener("vortx:profile-changed", stop);
      window.removeEventListener("vortx:addons-changed", check);
      window.removeEventListener("storage", storage);
      document.removeEventListener("visibilitychange", check);
      search?.removeEventListener("input", check);
      video.removeEventListener("error", fail);
      video.removeEventListener("timeupdate", progress);
      video.removeEventListener("ended", ended);
      try { if (ready()) report?.(message, completed ? video : undefined); }
      catch { /* An optional readout must never prevent media cleanup. */ }
      try { video.pause(); } catch { /* The browser may lack a working media element. */ }
      video.removeAttribute("src");
      try { video.load(); } catch { /* Still release the blob. */ }
      video.remove();
      URL.revokeObjectURL(url);
      button.textContent = "Test video";
      if (document.activeElement === restart && ready()) button.focus();
      restart.hidden = true;
      status.textContent = ready() ? message : "";
    };

    let advanced = false;
    const progress = () => {
      if (!ready()) return stop();
      if (video.currentTime > 0 && video.videoWidth && video.readyState >= 2) {
        advanced = true;
        restart.hidden = false;
      }
    };
    const ended = () => {
      if (!ready()) return stop();
      if (!advanced || !Number.isFinite(video.currentTime) || video.currentTime < 3.9) return fail();
      finish("The local sample finished. If you saw the square move, this browser can play this video. Audio, network and add-ons were not tested.", true);
    };
    const rewind = () => {
      if (restart.hidden || !ready()) return stop();
      try { video.currentTime = 0; advanced = false; }
      catch { fail(); }
    };
    running = { stop, rewind };
    window.addEventListener("keydown", key, { capture: true });
    window.addEventListener("pagehide", stop);
    window.addEventListener("hashchange", stop);
    window.addEventListener("vortx:profile-changed", stop);
    window.addEventListener("vortx:addons-changed", check);
    window.addEventListener("storage", storage);
    document.addEventListener("visibilitychange", check);
    search?.addEventListener("input", check);
    video.addEventListener("error", fail);
    video.addEventListener("timeupdate", progress);
    video.addEventListener("ended", ended);
    button.textContent = "Stop test";
    status.textContent = "Watch for a mint square moving from left to right.";
    try {
      video.playsInline = true;
      video.disablePictureInPicture = true;
      video.disableRemotePlayback = true;
      video.setAttribute("aria-label", "Local H.264 playback test");
      video.width = 320;
      video.style.maxWidth = "100%";
      screen.appendChild(video);
      status.scrollIntoView({ block: "nearest" });
      if (!ready() || running?.stop !== stop) return stop();
      video.src = url;
      void video.play().catch(fail);
    } catch { fail(); }
  };
  return {
    dispose() { running?.stop(); },
    click(node: HTMLElement) {
      if (node === restart) running?.rewind();
      if (node !== button) return;
      if (running) running.stop();
      else if (ready()) start();
      else status.textContent = "Video test unavailable. Reopen Settings to try again.";
    },
  };
}
