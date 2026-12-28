export const stationOffset = (value: number) => Number.isInteger(value) && value >= 0 && value <= 2000 && value % 50 === 0;

/** Only a verified, clear, browser-owned MSE source can enter the audio graph.
 * A native or cross-origin URL could turn silent if routed through Web Audio.
 * No graph for a zero default and no second media element or stream request. */
export function stationDelay(video: HTMLVideoElement, eligible: () => boolean) {
  let context: AudioContext | undefined, node: DelayNode | undefined, input: MediaElementAudioSourceNode | undefined;
  let disposed = false;
  const available = () => !disposed && typeof window.AudioContext === "function" && eligible();
  const close = () => {
    if (context) void context.close().catch(() => {});
    context = undefined;
  };
  const refresh = () => {
    if (available()) return;
    if (node) node.delayTime.value = 0;
    else close();
  };
  async function apply(ms: number, current: () => boolean = () => true) {
    if (!stationOffset(ms) || !available() || !current()) return false;
    if (node) {
      node.delayTime.value = ms / 1000;
      return true;
    }
    close(); // Supersede a pending permission request.
    if (!ms) return true;
    let pending: AudioContext | undefined, timer: ReturnType<typeof setTimeout> | undefined;
    try {
      pending = context = new window.AudioContext();
      // Once captured, an element cannot return to direct audio. Only attach
      // after user activation has been accepted, never on a suspended output.
      if (pending.state === "suspended") await Promise.race([
        pending.resume(), new Promise<void>(done => { timer = setTimeout(done, 1500); }),
      ]);
      if (pending !== context) return false;
      if (pending.state !== "running" || !available() || !current()) { close(); return false; }
      const next = pending.createDelay(2);
      next.delayTime.value = ms / 1000;
      next.connect(pending.destination);
      input = pending.createMediaElementSource(video);
      input.connect(next);
      node = next;
      return true;
    } catch {
      if (input && pending === context && context) {
        try { input.connect(context.destination); } catch { /* Device lost. */ }
      } else if (pending === context) close();
      return false;
    } finally { clearTimeout(timer); }
  }
  return { available, apply, refresh, value: () => Math.round((node?.delayTime.value ?? 0) * 1000), dispose() {
    disposed = true;
    input?.disconnect();
    node?.disconnect();
    close();
  } };
}
