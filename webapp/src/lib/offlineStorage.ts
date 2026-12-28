import { isDesktop } from "./desktop";

/** Storage capacity is independent of permission to save and play a particular file. */
export interface OfflineHost {
  version: 1;
  platform: "browser" | "tv" | "desktop";
  storage: "unknown" | "denied" | "temporary" | "persistent" | "evicted";
  availableBytes: number | null;
  lifetime: "none" | "foreground";
  reader: "none" | "local";
  owner: "none" | "isolated";
  media: "none" | "clear-file";
}

export function currentOfflineHost(): OfflineHost {
  // initTvPlatform sets this on the actual Tizen/webOS navigation surface. A
  // desktop playback bridge provides no authority over the desktop filesystem.
  const tv = globalThis.document?.documentElement?.classList?.contains?.("tv");
  return { version: 1, platform: tv ? "tv" : isDesktop() ? "desktop" : "browser",
    storage: "unknown", availableBytes: null, lifetime: "none", reader: "none", owner: "none", media: "none" };
}

/** Direct media uses the webview on desktop too. No filesystem or shell bridge. */
export function offlineSupported(): boolean {
  try {
    return currentOfflineHost().platform !== "tv" && globalThis.isSecureContext === true &&
      typeof indexedDB?.open === "function" && typeof crypto.randomUUID === "function" && !!crypto.subtle &&
      typeof URL.createObjectURL === "function" && typeof URL.revokeObjectURL === "function";
  } catch { return false; }
}

export function offlineDecision(host: OfflineHost, request: {operation: "save" | "read" | "clear"; bytes: number}) {
  if (host?.version !== 1 || host.platform !== "browser") return { action: "refuse", reason: "host" };
  if (host.storage === "evicted") return { action: "reconcile", reason: "evicted" };
  if (host.storage !== "persistent") return { action: "refuse", reason: "storage" };
  if (host.owner !== "isolated") return { action: "refuse", reason: "owner" };
  if (host.lifetime !== "foreground" || host.reader !== "local") return { action: "refuse", reason: "reader" };
  if (host.media !== "clear-file" || !Number.isSafeInteger(request.bytes) || request.bytes <= 0 ||
      !["save", "read", "clear"].includes(request.operation)) return { action: "refuse", reason: "media" };
  // A full volume can still play or remove a previously saved file.
  if (request.operation === "save" && (host.availableBytes === null || !Number.isSafeInteger(host.availableBytes) ||
      host.availableBytes < request.bytes)) return { action: "refuse", reason: "space" };
  return { action: "admit", reason: "local" };
}

/** Read-only. Never prompt for persistence, open a directory, or call the desktop bridge. */
async function storageReport(host: OfflineHost): Promise<OfflineHost> {
  try {
    const store = globalThis.navigator?.storage;
    if (typeof store?.persisted !== "function" || typeof store.estimate !== "function") return host;
    const [persistent, {quota, usage}] = await Promise.all([store.persisted(), store.estimate()]);
    const valid = typeof quota === "number" && typeof usage === "number" &&
      Number.isSafeInteger(quota) && Number.isSafeInteger(usage) && quota >= usage && usage >= 0;
    return { ...host, storage: persistent === true ? "persistent" : persistent === false ? "temporary" : "unknown",
      availableBytes: valid ? quota - usage : null };
  } catch { return { ...host, storage: "denied" }; }
}

export function offlineStatus(host: OfflineHost): string {
  const supported = offlineSupported();
  if (host.platform === "desktop" && !supported) return "VortX desktop can’t keep a playable copy on this computer.";
  if (host.platform === "tv") return "This TV uses the web player, which can’t store videos for offline playback.";
  const reason = supported ? "Keep clear MP4 videos for this profile on this device." : "The web player can’t reopen saved videos offline.";
  if (host.storage === "denied") return reason + " This browser blocked the storage check.";
  if (host.storage === "unknown") return reason + " Browser storage details are unavailable.";
  if (host.storage === "evicted") return reason + " This browser cleared its local data.";
  const bytes = host.availableBytes;
  const space = bytes === null ? "" : bytes === 0 ? " No site storage space available." :
    " This site has an estimated " + (bytes < 1e6 ? "under 1 MB" : bytes < 1e9 ?
      Math.floor(bytes / 1e6) + " MB" : (bytes / 1e9).toFixed(1) + " GB") + " available across profiles.";
  return reason + space + (host.storage === "temporary" ? " The browser may reclaim this space." : "");
}

export async function refreshOfflineStatus(node: HTMLElement): Promise<OfflineHost> {
  const host = currentOfflineHost();
  const report = host.platform === "browser" || offlineSupported() ? await storageReport(host) : host;
  const current = currentOfflineHost();
  const live = current.platform === host.platform ? report : current;
  if (node.isConnected) node.textContent = offlineStatus(live);
  return live;
}
