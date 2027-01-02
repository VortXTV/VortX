/** The local Save data preference applies only to automatic trailers. */
// Keep this outside the profile namespace. A change in a different tab must not retire an explicit title lookup.
const key = "vortx.network-use.v1";
const changed = "vortx:network-use";
type Mode = "usual" | "metered" | "always";
type Cost = "unknown" | "offline" | "limited" | "metered" | "unmetered";
type Connection = EventTarget & { type?: string; effectiveType?: string; metered?: boolean; saveData?: boolean };

function connection() {
  return (globalThis.navigator as (Navigator & { connection?: Connection }) | undefined)?.connection;
}

function reducedData() {
  return globalThis.window?.matchMedia?.("(prefers-reduced-data: reduce)");
}

// A cost estimate or a change in connection type does not mean playback lost its connection.
export function networkOffline(): boolean {
  return globalThis.navigator?.onLine === false || connection()?.type === "none";
}

// An explicitly requested episode may span both browser and radio events.
// Only the mounted player may own that wait, and each request wakes once.
export function whenOnline(signal: AbortSignal, resume: () => void) {
  const link = connection();
  const stop = () => {
    window.removeEventListener("online", check);
    link?.removeEventListener("change", check);
    signal.removeEventListener("abort", stop);
  };
  const check = () => {
    if (signal.aborted || networkOffline()) return;
    stop();
    resume();
  };
  if (signal.aborted) return;
  window.addEventListener("online", check);
  link?.addEventListener("change", check);
  signal.addEventListener("abort", stop, { once:true });
}

export function watchOffline(stop: () => void) {
  const link = connection();
  const check = () => { if (networkOffline()) stop(); };
  globalThis.window?.addEventListener?.("offline", stop);
  link?.addEventListener?.("change", check);
  return () => {
    globalThis.window?.removeEventListener?.("offline", stop);
    link?.removeEventListener?.("change", check);
  };
}

function networkCost(): Cost {
  const link = connection();
  if (networkOffline()) return "offline";
  if (link?.saveData || reducedData()?.matches || ["slow-2g", "2g", "3g"].includes(link?.effectiveType ?? "")) return "limited";
  if (link?.metered || link?.type === "cellular") return "metered";
  // An effective speed such as "4g" alone tells us nothing about billing.
  if (link?.metered === false || link?.type === "ethernet" || link?.type === "wifi") return "unmetered";
  return "unknown";
}

function readMode(): Mode {
  try {
    const value = localStorage.getItem(key);
    if (value === "metered" || value === "always") return value;
  } catch { /* Some TV browsers disable storage. */ }
  return "usual";
}

export function networkUse() {
  const mode = readMode(), cost = networkCost();
  const saving = mode === "always" || (mode === "metered" && cost !== "unmetered");
  return { mode, cost, saving, pauseTrailers: saving || cost === "offline" };
}

export function setNetworkMode(mode?: string): boolean {
  if (mode !== "usual" && mode !== "metered" && mode !== "always") return false;
  try {
    localStorage.setItem(key, mode);
    if (localStorage.getItem(key) !== mode) return false;
  } catch { return false; }
  window.dispatchEvent(new Event(changed));
  return true;
}

export function watchNetworkUse(listener: (use: ReturnType<typeof networkUse>) => void) {
  if (typeof window === "undefined") return () => {};
  const link = connection(), reduced = reducedData();
  const update = () => listener(networkUse());
  const storage = (event: StorageEvent) => { if (!event.key || event.key === key) update(); };
  const events = ["online", "offline", "pageshow", changed];
  for (const name of events) window.addEventListener?.(name, update);
  window.addEventListener?.("storage", storage);
  link?.addEventListener?.("change", update);
  reduced?.addEventListener?.("change", update);
  return () => {
    for (const name of events) window.removeEventListener?.(name, update);
    window.removeEventListener?.("storage", storage);
    link?.removeEventListener?.("change", update);
    reduced?.removeEventListener?.("change", update);
  };
}
