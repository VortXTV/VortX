import type { captureNativeReplay, NativeProgress } from "./desktop";
import type { nativeTracks } from "./nativeTracks";
import type { trackEditor } from "./trackPreferences";
import { NEAR_CREDITS_REMAINING_SECONDS, nearCredits } from "./nextEpisodeTiming";
import { replayMenu } from "./replayMenu";
import { onSessionAuthority } from "./vault";
import { viewerStorageChanged } from "./viewerLocal";

/** A lost invoke must not keep the ordinary status monitor in its seeking state. */
export async function bounded<T>(request: Promise<T>, ms = 5000): Promise<T | null> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    return await Promise.race([request, new Promise<null>(resolve => { timer = setTimeout(() => resolve(null), ms); })]);
  } finally { clearTimeout(timer); }
}

/** The shell owns the repeat and frame operations. Marks come from an immediate sample
 *  of this exact, seekable file, never from a timer or the last progress event. */
export function nativeReplay(menu: HTMLElement, driver: NonNullable<ReturnType<typeof captureNativeReplay>>,
  current: () => boolean, hasNext: boolean, move: (action: () => Promise<boolean>) => Promise<boolean>,
  tracks?: ReturnType<typeof nativeTracks>["rewind"], editor?: ReturnType<typeof trackEditor>) {
  let a: number | undefined, b: number | undefined;
  let sample: (NativeProgress & { paused: boolean }) | null = null;
  let revision = 0, busy = false, disposed = false, installing = false;
  let lastInstall = 0, cancellation: Promise<boolean> | undefined;
  const allowed = () => !disposed && !document.hidden && current();
  let hold: { until: number; duration: number; last: number; showing: Promise<boolean | null>; valid(): boolean } | undefined;
  let pendingMove: Promise<boolean> | undefined;
  let generation = 0, sequence = 0, preparing = false, checking = false;
  let deadline: ReturnType<typeof setTimeout> | undefined;
  function stopCaptions(cancelQueue = true) {
    if (cancelQueue) sequence++;
    generation++;
    clearTimeout(deadline);
    if (hold || preparing) void tracks?.release();
    hold = undefined;
    preparing = false;
  }
  const enabled = () => allowed() && editor?.rewind() === true;
  const readPosition = () => bounded(driver.position(), 500);
  // Use the existing status tick while a loan is active. A timer can request a closer sample
  // near the end, but elapsed wall time or a coarse progress report cannot turn subtitles off.
  function schedule(position: NativeProgress & { paused: boolean }) {
    clearTimeout(deadline);
    if (!hold) return;
    const remaining = hold.until - position.positionMs;
    if (remaining <= 0 || position.durationMs !== hold.duration || position.positionMs < hold.last - 500) return stopCaptions();
    hold.last = position.positionMs;
    if (!position.paused) deadline = setTimeout(checkCaptions, Math.max(250, remaining));
  }
  async function checkCaptions() {
    if (!hold || checking || preparing) return;
    if (!enabled() || !hold.valid()) return stopCaptions();
    const token = generation;
    checking = true;
    try {
      const position = await readPosition();
      if (token !== generation) return;
      if (!position || !enabled() || !hold?.valid()) return stopCaptions();
      schedule(position);
    } finally { checking = false; }
  }
  // Sample only a deliberate short rewind. A missing or refused measurement must still
  // leave ordinary transport working, without inferring a rewind from a later clock tick.
  function manualSeek(seconds: number, transport: () => Promise<boolean>) {
    const intent = seconds >= -30 && seconds <= -1 && enabled() ? tracks?.prepare() : undefined;
    if (!intent) { stopCaptions(); return transport(); }
    // Keep short steps in issue order. A slow track selection must not block the next seek.
    const batch = sequence;
    const run = () => batch === sequence && allowed() ? step(seconds, transport, intent) : Promise.resolve(false);
    const task = pendingMove ? pendingMove.then(run) : run();
    pendingMove = task;
    return task.finally(() => { if (pendingMove === task) pendingMove = undefined; });
  }
  async function step(seconds: number, transport: () => Promise<boolean>, intent: { valid(): boolean; show(): Promise<boolean> }) {
    const token = ++generation;
    preparing = true;
    clearTimeout(deadline);
    const valid = () => token === generation && enabled() && intent.valid();
    try {
      const before = await readPosition();
      if (!allowed() || token !== generation) return false;
      const moved = await transport();
      if (!before || !moved || !valid() || before.positionMs < 1000 || before.endMs !== undefined) return moved;
      let after = await readPosition();
      // Seeking is transiently unavailable on the shell. Retry only this same live command.
      if (!after && valid()) {
        await new Promise(resolve => setTimeout(resolve, 150));
        if (valid()) after = await readPosition();
      }
      if (!after || !valid() || before.durationMs !== after.durationMs || after.endMs !== undefined) return moved;
      const delta = before.positionMs - after.positionMs;
      if (delta < 1000 || delta > 30000 || Math.abs(after.positionMs - Math.max(0, before.positionMs + seconds * 1000)) > 500) return moved;
      const prior = hold?.duration === before.durationMs && hold.valid() ? hold : undefined;
      const until = Math.max(before.positionMs, prior?.until ?? 0);
      const showing = prior?.showing ?? bounded(intent.show());
      hold = { until, duration: before.durationMs, last: after.positionMs, valid: intent.valid, showing };
      preparing = false;
      schedule(after);
      void showing.then(success => {
        if (token === generation && (!success || !valid())) stopCaptions();
      });
      return moved;
    } finally {
      if (token === generation && preparing) stopCaptions(false);
    }
  }
  const nearEnd = ({ positionMs, durationMs }: NativeProgress) => positionMs >= Math.floor(durationMs * 0.95) ||
    durationMs - positionMs <= 2000 || (hasNext && durationMs / 1000 > NEAR_CREDITS_REMAINING_SECONDS &&
      nearCredits(positionMs / 1000, durationMs / 1000));
  const panel = replayMenu(menu, allowed, action => { void read(action); });
  function render() {
    if (disposed) return;
    const marks = !!driver.range && !!sample && !nearEnd(sample);
    const frame = !!driver.step && !!sample?.paused && sample.durationMs - sample.positionMs > 2000;
    const onRewind = sample && tracks?.available() ? editor?.rewind() : undefined;
    panel.render((marks || frame || a !== undefined || onRewind !== undefined) && allowed() ? {
      onRewind,
      a: a === undefined ? undefined : a / 1000, b: b === undefined ? undefined : b / 1000, marks, frame, busy,
    } : null);
  }
  function reset() {
    stopCaptions();
    revision++;
    busy = false;
    // The shell may have installed B even if its reply is lost.
    if (installing) cancellation ??= driver.range?.(null, null);
    else if (b !== undefined) void driver.range?.(null, null);
    a = b = undefined;
    sample = null;
    render();
  }
  async function read(action?: string) {
    if (!allowed() || menu.hidden) return;
    if (busy || installing) {
      if (action === "clear") reset();
      return;
    }
    const token = ++revision;
    const live = () => token === revision && allowed();
    busy = true;
    render();
    try {
      if (action === "clear" && a !== undefined) {
        if (b !== undefined && !(driver.range && await bounded(driver.range(null, null)))) {
          if (live()) panel.notice("Could not clear repeat. Try again.");
        } else if (live()) a = b = undefined;
        return;
      }
      const position = await bounded(driver.position());
      if (!live() || menu.hidden) return;
      sample = position;
      if (!position) {
        panel.notice("Playback position unavailable. Try again.");
        return;
      }
      const time = position.positionMs;
      // The shell can disarm on seek, or still have a repeat if a Clear did not arrive.
      if (driver.range && (b !== undefined || position.startMs !== undefined)) {
        a = position.startMs;
        b = position.endMs;
      }
      if (nearEnd(position) && a !== undefined) return reset();
      if (action === "rewind" && tracks?.available() && editor) {
        const saved = editor.rewind();
        if (saved === undefined || !editor.save("rewindCaptions", saved ? "off" : "on")) {
          panel.notice("Could not save your rewind preference.");
        } else if (saved) stopCaptions();
      } else if (action === "frame" && driver.step && position.paused && position.durationMs - time > 2000) {
        stopCaptions();
        if (!await move(async () => !!await bounded(driver.step!())) && live()) panel.notice("Frame stepping is unavailable for this video.");
      } else if (action === "a" && driver.range && !nearEnd(position)) {
        if (b !== undefined && !await bounded(driver.range(null, null))) {
          if (live()) panel.notice("Could not clear repeat. Try again.");
          return;
        }
        if (live()) { a = time; b = undefined; }
      } else if (action === "b" && driver.range && a !== undefined && !nearEnd(position)) {
        const start = a;
        if (time - start < 2000) return panel.notice("Set B at least 2 seconds after A.");
        stopCaptions();
        const install = ++lastInstall;
        installing = true;
        const operation = driver.range(start, time);
        let timedOut = false;
        const accepted = await move(async () => {
          const result = await bounded(operation);
          timedOut = result === null;
          return result === true;
        });
        if (timedOut || !live()) {
          reset();
          // A late success may arrive after the first Clear. Never erase a newer
          // repeat or block this menu while waiting for a lost install reply.
          void operation.then(success => {
            if (success && install === lastInstall) void driver.range!(null, null);
          });
          if (cancellation) await bounded(cancellation);
          cancellation = undefined;
          installing = false;
          void read();
          return;
        }
        installing = false;
        if (accepted) b = time;
        else {
          b = undefined;
          panel.notice("Could not repeat this section.");
        }
      }
    } finally {
      if (token === revision) {
        busy = false;
        if (!allowed()) reset();
        else render();
      }
    }
  }
  // A repeat keeps running in the shell even when no more samples arrive. Clear it
  // at the transition, including a switch back to the original viewer between polls.
  const storage = (event: StorageEvent) => {
    if (viewerStorageChanged(event)) dispose();
    else if (tracks && !enabled()) { stopCaptions(); render(); }
  };
  const visibility = () => { if (document.hidden) stopCaptions(); };
  document.addEventListener("visibilitychange", visibility);
  const offSession = onSessionAuthority(dispose);
  window.addEventListener("storage", storage);
  window.addEventListener("vortx:profile-changed", dispose);
  function dispose() {
    if (disposed) return;
    disposed = true;
    offSession();
    document.removeEventListener("visibilitychange", visibility);
    window.removeEventListener("storage", storage);
    window.removeEventListener("vortx:profile-changed", dispose);
    reset();
    panel.dispose();
  }
  return {
    manualSeek, checkCaptions, render,
    refresh() { void checkCaptions(); void read(); },
    seek() {
      if (installing) reset();
      // The shell knows the precise destination. Keep a lone A while seeking to mark B and
      // recheck an armed range once the actual seek completes or the menu next opens.
      const token = ++revision;
      busy = false;
      sample = null;
      render();
      return () => { if (token === revision) void read(); };
    },
    progress(position: NativeProgress) {
      if (disposed) return;
      if (!current() || (a !== undefined && nearEnd(position))) reset();
    },
    dispose,
  };
}
