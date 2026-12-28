import type { captureNativeReplay, NativeProgress } from "./desktop";
import { NEAR_CREDITS_REMAINING_SECONDS, nearCredits } from "./nextEpisodeTiming";
import { replayMenu } from "./replayMenu";
import { onSessionAuthority } from "./vault";
import { viewerStorageChanged } from "./viewerLocal";

/** A lost invoke must not keep the ordinary status monitor in its seeking state. */
export async function bounded<T>(request: Promise<T>): Promise<T | null> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    return await Promise.race([request, new Promise<null>(resolve => { timer = setTimeout(() => resolve(null), 5000); })]);
  } finally { clearTimeout(timer); }
}

/** The shell owns the repeat and frame operations. Marks come from an immediate sample
 *  of this exact, seekable file, never from a timer or the last progress event. */
export function nativeReplay(menu: HTMLElement, driver: NonNullable<ReturnType<typeof captureNativeReplay>>,
  current: () => boolean, hasNext: boolean, move: (action: () => Promise<boolean>) => Promise<boolean>) {
  let a: number | undefined, b: number | undefined;
  let sample: (NativeProgress & { paused: boolean }) | null = null;
  let revision = 0, busy = false, disposed = false, installing = false;
  let lastInstall = 0, cancellation: Promise<boolean> | undefined;
  const allowed = () => !disposed && !document.hidden && current();
  const nearEnd = ({ positionMs, durationMs }: NativeProgress) => positionMs >= Math.floor(durationMs * 0.95) ||
    durationMs - positionMs <= 2000 || (hasNext && durationMs / 1000 > NEAR_CREDITS_REMAINING_SECONDS &&
      nearCredits(positionMs / 1000, durationMs / 1000));
  const panel = replayMenu(menu, allowed, action => { void read(action); });
  function render() {
    if (disposed) return;
    const marks = !!driver.range && !!sample && !nearEnd(sample);
    const frame = !!driver.step && !!sample?.paused && sample.durationMs - sample.positionMs > 2000;
    panel.render((marks || frame || a !== undefined) && allowed() ? {
      a: a === undefined ? undefined : a / 1000, b: b === undefined ? undefined : b / 1000, marks, frame, busy,
    } : null);
  }
  function reset() {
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
      if (action === "frame" && driver.step && position.paused && position.durationMs - time > 2000) {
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
  const storage = (event: StorageEvent) => { if (viewerStorageChanged(event)) dispose(); };
  const offSession = onSessionAuthority(dispose);
  window.addEventListener("storage", storage);
  window.addEventListener("vortx:profile-changed", dispose);
  function dispose() {
    if (disposed) return;
    disposed = true;
    offSession();
    window.removeEventListener("storage", storage);
    window.removeEventListener("vortx:profile-changed", dispose);
    reset();
    panel.dispose();
  }
  return {
    refresh() { void read(); },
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
