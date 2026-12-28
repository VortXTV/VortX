/** Local to this browser. This only gates optional work, never a playback decision. */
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

function networkCost(): Cost {
  const link = connection();
  if (globalThis.navigator?.onLine === false || link?.type === "none") return "offline";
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
  return { mode, cost, saving: mode === "always" || (mode === "metered" && cost !== "unmetered") };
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
