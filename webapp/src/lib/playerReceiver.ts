/** Only the browser can select a receiver for its own media element. Never resolve a
 *  provider link, relay headers, create a second stream or send the URL to a shell. */
export interface ReceiverSource {
  url: string;
  current(): boolean;
}

export function directAddress(raw: string): string | undefined {
  try {
    const u = new URL(raw);
    if (u.protocol !== "https:" || u.port || u.username || u.password || u.search || u.hash ||
        !/^[a-z0-9.-]+\.[a-z]{2,}$/i.test(u.hostname) ||
        /\.(?:localhost|local|internal|lan|home|onion|arpa)$/i.test(u.hostname) ||
        !/\.(?:mp4|m4v|webm|mov|m3u8)$/i.test(u.pathname)) return;
    return u.href;
  } catch { return; }
}

export function mountReceiver(video: HTMLVideoElement, button: HTMLButtonElement, source: ReceiverSource | undefined,
  interactive: () => boolean, failed: (message: string) => void) {
  const address = source && directAddress(source.url);
  let disposed = false, blocked = false;
  type Watch = { remote: RemotePlayback; id?: number; available: boolean; pending: boolean };
  let watch: Watch | undefined;
  function supported() {
    try {
      if (disposed || blocked || !address || !video.isConnected || video.disableRemotePlayback ||
          video.src !== address || video.currentSrc !== address || video.srcObject || video.mediaKeys ||
          video.error || video.ended || !(video.readyState >= 2 && video.videoWidth > 0) || !source?.current()) return;
      const remote = video.remote;
      if (typeof remote?.prompt === "function" && typeof remote.watchAvailability === "function" &&
          typeof remote.cancelWatchAvailability === "function" &&
          typeof remote.addEventListener === "function" && typeof remote.removeEventListener === "function" &&
          ["connected", "connecting", "disconnected"].includes(remote.state)) return remote;
    } catch { /* A denied capability never authorises a handoff. */ }
  }
  const events = ["connect", "connecting", "disconnect"];
  function cancel(remote: RemotePlayback, id: number) {
    try { void remote.cancelWatchAvailability(id).catch(() => {}); } catch { /* Browser removed. */ }
  }
  function stop() {
    const old = watch;
    watch = undefined;
    button.hidden = button.disabled = true;
    if (!old) return;
    for (const event of events) {
      try { old.remote.removeEventListener(event, render); } catch { /* Detached output. */ }
    }
    if (old.id !== undefined) cancel(old.remote, old.id);
  }
  function render() {
    if (!watch || supported() !== watch.remote) return stop();
    const connected = watch.remote.state === "connected";
    button.hidden = !connected && !watch.available;
    button.disabled = button.hidden || watch.pending || watch.remote.state === "connecting";
    button.setAttribute("aria-label", connected ? "Manage connected receiver" : "Cast");
  }
  function refresh() {
    const remote = supported();
    if (!remote) return stop();
    if (watch?.remote === remote) return render();
    stop();
    const next: Watch = { remote, available: false, pending: false };
    watch = next;
    try {
      for (const event of events) remote.addEventListener(event, render);
      render();
      void remote.watchAvailability(available => {
        if (watch !== next) return;
        next.available = available === true;
        render();
      }).then(id => {
        if (watch === next) next.id = id;
        else cancel(remote, id);
      }, () => { if (watch === next) protect(); });
    } catch { protect(); }
  }
  async function choose() {
    render();
    const active = watch;
    if (!active || button.hidden || button.disabled || !interactive()) return;
    active.pending = button.disabled = true;
    try {
      // Keep transient user activation and the element's current position, pause and live state.
      await active.remote.prompt();
    } catch (error) {
      if (watch === active && supported() === active.remote) {
        const reason = (error as Error)?.name;
        if (reason === "SecurityError" || reason === "NotSupportedError") protect();
        // Never display a browser error message. It can contain the media address.
        switch (reason) {
          case "AbortError": break;
          case "NotAllowedError": failed("Casting permission was denied."); break;
          case "SecurityError": failed("The browser blocked casting for this page."); break;
          case "NotFoundError": failed("No receiver is available. Check your Wi-Fi."); break;
          case "NotSupportedError": failed("The browser cannot cast this video. Try an MP4 source."); break;
          case "NetworkError": failed("The receiver connection failed. Check your Wi-Fi."); break;
          default: failed("The receiver is unavailable. Try again.");
        }
      }
    } finally {
      if (watch === active) { active.pending = false; render(); }
    }
  }
  const admit = () => queueMicrotask(refresh);
  const protect = () => { blocked = true; stop(); };
  const startEvents = ["playing", "seeked", "loadeddata", "resize"];
  const stopEvents = ["loadstart", "emptied", "ended", "error"];
  button.addEventListener("click", choose);
  for (const event of startEvents) video.addEventListener(event, admit);
  for (const event of stopEvents) video.addEventListener(event, stop);
  video.addEventListener("encrypted", protect);
  refresh();
  return { refresh, dispose() {
    disposed = true;
    stop();
    button.removeEventListener("click", choose);
    for (const event of startEvents) video.removeEventListener(event, admit);
    for (const event of stopEvents) video.removeEventListener(event, stop);
    video.removeEventListener("encrypted", protect);
  } };
}

/** A browser may expose a denied getter or only part of Remote Playback. Keep the
 *  exact listener target for disposal, and leave uncertain output to the browser. */
export function observeOutput(video: HTMLVideoElement, changed: () => void) {
  const events = ["connecting", "connect", "disconnect"];
  let remote: RemotePlayback | undefined;
  let blocked = false;
  function dispose() {
    blocked = true;
    for (const event of events) {
      try { remote?.removeEventListener(event, changed); } catch { /* Detached output. */ }
    }
  }
  try {
    remote = video.remote;
    if (remote && typeof remote.removeEventListener !== "function") blocked = true;
    else for (const event of events) remote?.addEventListener(event, changed);
  } catch { dispose(); }
  return {
    local() {
      try { return !blocked && remote === video.remote && (!remote || remote.state === "disconnected"); }
      catch { return false; }
    },
    dispose,
  };
}
