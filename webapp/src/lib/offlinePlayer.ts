import { offlineInventory, publicVideo, readPublicVideo } from "./offlineInventory";
import { offlineSupported } from "./offlineStorage";
import { offlineViewer } from "./offlineViewer";
import { onSessionAuthority } from "./vault";

export interface OfflineSource {
  url: string;
  title: string;
  current(): boolean;
}

/** A foreground save belongs to one loaded source. The player never waits for
 *  storage permission, a second request or a decoder used to check the copy. */
export function mountOfflineSave(button: HTMLButtonElement, video: HTMLVideoElement, source: OfflineSource,
  announce: (text: string) => void) {
  button.hidden = true;
  const { url, title } = source;
  if (!offlineSupported() || !publicVideo(url)) return;
  const viewer = offlineViewer();
  if (!viewer) return;
  let played = false, retired = false, saved = false;
  let pending: AbortController | undefined;
  function current() {
    try {
      return !retired && played && !document.hidden && video.isConnected && button.isConnected &&
        video.src === url && video.currentSrc === url && !video.srcObject && !video.mediaKeys && !video.ended && !video.error &&
        Number.isFinite(video.duration) && video.duration > 0 && viewer!.current() && source.current();
    } catch { return false; }
  }
  function refresh() {
    if (!current()) {
      pending?.abort();
      button.hidden = true;
      return;
    }
    button.hidden = false;
    button.textContent = saved ? "Saved for offline" : pending ? "Cancel offline save" : "Save for offline";
    button.setAttribute("aria-disabled", String(saved));
  }
  // Native events can run microtasks between listeners. The player credits
  // its first picture later in this dispatch, or at the end of a pending seek.
  let started = false;
  let frameTask: ReturnType<typeof setTimeout> | undefined;
  const afterFrame = () => {
    if (retired || !started) return;
    clearTimeout(frameTask);
    frameTask = setTimeout(() => {
      played = video.readyState >= 2 && video.videoWidth > 0 && video.videoHeight > 0;
      refresh();
    }, 0);
  };
  const playing = () => { started = true; afterFrame(); };
  const retire = () => { retired = true; clearTimeout(frameTask); refresh(); };
  const save = async () => {
    if (saved || button.hidden || button.closest("[hidden]") || !current()) return;
    if (pending) { pending.abort(); return; }
    const request = pending = new AbortController();
    const { signal } = request;
    refresh();
    announce("Saving on this device. Keep the player open.");
    try {
      const { duration, videoWidth, videoHeight } = video;
      const inventory = offlineInventory({ ...viewer!, current });
      const file = await readPublicVideo(url, current, signal, (percent, rate) => {
        if (request === pending && !signal.aborted && current())
          button.textContent = "Cancel offline save · " + percent + "% · " + rate;
      });
      if (request === pending && !signal.aborted && current()) button.textContent = "Cancel offline save · Checking file";
      if (!current()) return;
      await inventory.save(file, title, video.currentTime, signal, {duration, videoWidth, videoHeight});
      if (current() && !signal.aborted) {
        saved = true;
        announce("Saved in Library · Offline.");
      }
    } catch (error) {
      if (current()) announce(signal.aborted ? "Offline save cancelled." : (error as Error)?.name === "QuotaExceededError"
        ? "Not enough space. Manage files in Library · Offline."
        : "Couldn’t save this video. Check storage or import a clear MP4 in Library · Offline.");
    } finally {
      if (request === pending) pending = undefined;
      refresh();
    }
  };
  const stop = ["emptied", "ended", "error", "encrypted", "waitingforkey", "webkitneedkey"];
  const changes = ["storage", "vortx:profile-changed", "vortx:addons-changed"];
  const unsubscribe = onSessionAuthority(retire);
  video.addEventListener("playing", playing);
  video.addEventListener("seeked", afterFrame);
  for (const event of stop) video.addEventListener(event, retire);
  for (const event of changes) window.addEventListener(event, refresh);
  window.addEventListener("pagehide", retire);
  document.addEventListener("visibilitychange", refresh);
  button.addEventListener("click", save);
  return () => {
    retire();
    unsubscribe();
    video.removeEventListener("playing", playing);
    video.removeEventListener("seeked", afterFrame);
    for (const event of stop) video.removeEventListener(event, retire);
    for (const event of changes) window.removeEventListener(event, refresh);
    window.removeEventListener("pagehide", retire);
    document.removeEventListener("visibilitychange", refresh);
    button.removeEventListener("click", save);
  };
}
