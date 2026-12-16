import type { Stream } from "./types";

// The VortX desktop shell bridge. The desktop app (Tauri) loads this same web client and adds the two
// things a browser cannot have: the VortX streaming server running in-process (so TORRENT sources play)
// and the native mpv player. In a plain browser nothing here is active: `isDesktop()` is false, torrents
// stay unplayable and every source keeps using the in-page player.
//
// SECURITY: mpv plays only the exact embedded-server torrent route, `http://127.0.0.1:<port>/<hash>/<idx>`.
// Direct/debrid HTTPS keeps the webview player and its platform TLS verifier. The Rust `mpv_play` command
// re-checks the same route as a backstop.

type Invoke = <T>(command: string, args?: Record<string, unknown>) => Promise<T>;
type Listen = <T>(event: string, handler: (event: { payload: T }) => void) => Promise<() => void>;

interface TauriGlobal {
  core?: { invoke?: Invoke };
  event?: { listen?: Listen };
}

function tauriGlobal(): TauriGlobal | undefined {
  // Match the shell's origin allow-list. A loopback page, local bundle or iframe
  // cannot opt into native playback by advertising a similarly named global.
  try {
    if (globalThis.location?.origin !== "https://web.vortx.tv" ||
        (typeof window !== "undefined" && window.top && window.top !== window)) return;
    return (globalThis as { __TAURI__?: TauriGlobal }).__TAURI__;
  } catch { return; }
}

function tauriInvoke(): Invoke | null {
  try {
    const invoke = tauriGlobal()?.core?.invoke;
    return typeof invoke === "function" ? invoke : null;
  } catch { return null; }
}

/** True inside the VortX desktop shell. */
export function isDesktop(): boolean {
  return tauriInvoke() !== null;
}

// ---- Embedded streaming server --------------------------------------------------------------------

const LOOPBACK_BASE = /^http:\/\/127\.0\.0\.1:([1-9][0-9]{0,4})$/;
const REQUIRED = ["mpv_play", "mpv_stop", "mpv_set_paused", "mpv_seek_relative", "mpv_status"] as const;
type Server = { base: string; invoke: Invoke; versioned: boolean };
let server: Server | undefined;
let discovery = 0;
let preparing: AbortController | undefined;

function currentServer(): Server | undefined {
  if (server && server.invoke !== tauriInvoke()) server = undefined;
  return server;
}

/** Whether torrent playback is available now. Synchronous so stream filtering can use it. */
export function torrentsAvailable(): boolean {
  return !!currentServer();
}

function negotiatedBase(result: unknown): string | undefined {
  let base: unknown = result;
  if (typeof result !== "string") {
    const reply = result as { contract?: unknown; base?: unknown; methods?: unknown } | null;
    const methods = reply?.methods;
    if (reply?.contract !== 1 || !Array.isArray(methods) || !REQUIRED.every(name => methods.includes(name))) return;
    base = reply.base;
  } else if (typeof navigator !== "undefined" && /^win/i.test(navigator.platform)) {
    // Unversioned shells do not implement bounded native transport on Windows.
    return;
  }
  if (typeof base !== "string") return;
  const port = LOOPBACK_BASE.exec(base)?.[1];
  if (port && Number(port) <= 65535) return base;
}

/** Only a reply from this shell, for this discovery, can unlock playback. Previously
 *  shipped shells ignore the optional request field and return the exact base string. */
export async function primeTorrentServer(): Promise<boolean> {
  // Rechecking during a live/pending session must not revoke the same bridge.
  if (currentServer() && nativePlaybackOwned()) return true;
  const mine = ++discovery;
  server = undefined;
  preparing?.abort();
  const invoke = tauriInvoke();
  if (!invoke) return false;
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    const reply = await Promise.race([
      invoke<unknown>("server_base_url", { contract: 1 }),
      new Promise<undefined>(resolve => { timer = setTimeout(() => resolve(undefined), 3000); }),
    ]);
    const base = negotiatedBase(reply);
    if (!base || mine !== discovery || invoke !== tauriInvoke()) return false;
    server = { base, invoke, versioned: typeof reply !== "string" };
    return true;
  } catch { return false; }
  finally { clearTimeout(timer); }
}

// Public TCP/TLS trackers that work without UDP, the same list the Apple app injects, so a swarm can
// form when an add-on hands out only dead udp:// trackers.
const DEFAULT_TRACKERS: readonly string[] = [
  "tracker:https://tracker.alaskantf.com:443/announce",
  "tracker:https://tracker.bt4g.com:443/announce",
  "tracker:https://tracker.moeblog.cn:443/announce",
  "tracker:https://tracker.pmman.tech:443/announce",
  "tracker:https://tracker.zhuqiy.com:443/announce",
  "tracker:http://open.tracker.cl:1337/announce",
  "tracker:http://tracker.opentrackr.org:1337/announce",
  "tracker:http://tracker.files.fm:6969/announce",
];

/** The stream's own sources, DHT, the HTTP twin of every udp tracker, then the defaults, de-duped. */
export function trackerSources(hash: string, streamSources: readonly string[] | undefined): string[] {
  const own = [...(streamSources ?? [])];
  const twins = own
    .filter((entry) => entry.startsWith("tracker:udp://"))
    .map((entry) => entry.slice("tracker:udp://".length).split("/")[0])
    .filter((hostPort): hostPort is string => !!hostPort)
    .map((hostPort) => `tracker:http://${hostPort}/announce`);
  return Array.from(new Set([...own, `dht:${hash}`, ...twins, ...DEFAULT_TRACKERS]));
}

const INFO_HASH = /^[0-9a-f]{40}$/;
const MAX_FILE_INDEX = 0xffff_ffff;

type TorrentItem = { type: string; id: string; resumeId?: string };
type TorrentFile = { infoHash: string; fileIdx: number; sources?: string[] };

/** Capture one exact file before changing a player or waiting in the native queue. An absent index
 *  means file zero only for a positively identified film. A malformed field never means absent. */
export function torrentFile(stream: Stream, item?: TorrentItem): TorrentFile | null {
  const hash = stream.infoHash;
  if (stream.url || !currentServer() || typeof hash !== "string" || !INFO_HASH.test(hash.toLowerCase())) return null;
  let index: number | undefined;
  if (Object.prototype.hasOwnProperty.call(stream, "fileIdx")) {
    index = stream.fileIdx;
  } else if (!("fileIdx" in stream) && item?.type === "movie" && typeof item.id === "string" && item.id.trim() &&
    (item.resumeId === undefined || item.resumeId === item.id)) {
    index = 0;
  }
  if (typeof index !== "number" || !Number.isInteger(index) || index < 0 || index > MAX_FILE_INDEX) return null;
  const sources = stream.sources;
  return { infoHash: hash.toLowerCase(), fileIdx: index, sources: Array.isArray(sources) ? sources.slice() : undefined };
}

function fileUrl(base: string, file: TorrentFile): string {
  return `${base}/${file.infoHash}/${file.fileIdx}`;
}

/** The embedded server's file URL for a torrent stream, or null when it cannot be played here. */
export function torrentUrl(stream: Stream, item?: TorrentItem): string | null {
  const file = torrentFile(stream, item);
  const owner = currentServer();
  return owner && file ? fileUrl(owner.base, file) : null;
}

/** Start peer discovery with the injected trackers before playback. Best-effort: the file endpoint
 *  still finds peers without it, only more slowly. */
async function prepareTorrent(base: string, file: TorrentFile): Promise<void> {
  const hash = file.infoHash;
  const controller = new AbortController();
  preparing = controller;
  const timeout = setTimeout(() => controller.abort(), 6000);
  try {
    await fetch(`${base}/${hash}/create`, {
      method: "POST", signal: controller.signal, credentials: "omit", redirect: "error",
      cache: "no-store", referrerPolicy: "no-referrer",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        torrent: { infoHash: hash },
        peerSearch: { sources: trackerSources(hash, file.sources), min: 40, max: 150 },
      }),
    });
  } catch {
    // Discovery still starts from the file request.
  } finally {
    clearTimeout(timeout);
    if (preparing === controller) preparing = undefined;
  }
}

// ---- Native mpv sessions ----------------------------------------------------------------------------

/** mpv state reported by the shell (`mpv_status`). */
export interface MpvStatus {
  state: "playing" | "idle" | "failed";
  reason?: string;
}

// Play and stop share one ordered lane. The generation increments when a request is MADE, so a newer
// request revokes an older one's right to finish after any of its awaited native commands completes.
let requestedGeneration = 0;
let pendingGeneration: number | null = null;
let activeGeneration: number | null = null;
let activeServer: Server | undefined;
let activeSession: string | undefined;
let lane: Promise<void> = Promise.resolve();

function queue(operation: () => Promise<void>): Promise<void> {
  const pending = lane.then(operation, operation);
  lane = pending.catch(() => undefined);
  return pending;
}

/** Whether a native mpv session is the current player. */
export function nativePlaybackActive(): boolean {
  return activeGeneration !== null && activeGeneration === requestedGeneration && !!activeServer &&
    activeServer === currentServer();
}

/** Whether the overlay/source owns a native request, including preparation or an in-flight start.
 *  Teardown must revoke pending requests too; transport controls still require active playback. */
export function nativePlaybackOwned(): boolean {
  return nativePlaybackActive() || pendingGeneration !== null && pendingGeneration === requestedGeneration;
}

/** Play a torrent stream in native mpv, optionally resuming at `startSeconds`. Resolves true once mpv owns
 *  playback, false when this request was superseded or the source cannot be played natively. */
export function playTorrent(stream: Stream, startSeconds = 0, item?: TorrentItem): Promise<boolean> {
  const owner = currentServer();
  const file = torrentFile(stream, item);
  if (!owner || !file) return Promise.resolve(false);
  const url = fileUrl(owner.base, file);
  preparing?.abort();
  const generation = ++requestedGeneration;
  pendingGeneration = generation;
  let started = false;
  const current = () => generation === requestedGeneration && owner === currentServer();
  return queue(async () => {
    if (!current()) return;
    await stopNative(owner);
    activeGeneration = null;
    activeServer = undefined;
    activeSession = undefined;
    if (!current()) return;
    await prepareTorrent(owner.base, file);
    if (!current()) return;
    const start = Number.isFinite(startSeconds) && startSeconds > 0 ? startSeconds : null;
    const session = await owner.invoke<unknown>("mpv_play", owner.versioned ? { url, start, contract: 1 } : { url, start });
    if (!current() || (owner.versioned && (typeof session !== "string" || !/^[1-9][0-9]{0,19}$/.test(session)))) {
      await stopNative(owner);
      return;
    }
    if (owner.versioned && typeof session === "string") activeSession = session;
    activeServer = owner;
    activeGeneration = generation;
    started = true;
  }).finally(() => {
    if (pendingGeneration === generation) pendingGeneration = null;
  }).then(() => started);
}

/** Stop native playback in the same ordered lane as play requests. */
export function stopTorrent(): Promise<void> {
  ++requestedGeneration;
  pendingGeneration = null;
  preparing?.abort();
  return queue(async () => {
    const owner = activeServer;
    activeGeneration = null;
    activeServer = undefined;
    activeSession = undefined;
    if (owner) await stopNative(owner);
  });
}

async function stopNative(owner: Server): Promise<void> {
  if (tauriInvoke() !== owner.invoke) return;
  try {
    await owner.invoke("mpv_stop");
  } catch {
    // Nothing was playing.
  }
}

/** Pause or resume the native session; a no-op when mpv is not the current player. */
export async function setNativePaused(paused: boolean): Promise<void> {
  if (!nativePlaybackActive()) return;
  try {
    await activeServer?.invoke("mpv_set_paused", { paused });
  } catch {
    // Transport controls stay best-effort.
  }
}

/** Seek the native session by `seconds` (negative rewinds). */
export async function seekNative(seconds: number): Promise<void> {
  if (!nativePlaybackActive() || !Number.isFinite(seconds)) return;
  try {
    await activeServer?.invoke("mpv_seek_relative", { seconds });
  } catch {
    // Transport controls stay best-effort.
  }
}

/** Position reports from the shell's mpv reporter, every few seconds while a native session plays. */
export interface NativeProgress {
  positionMs: number;
  durationMs: number;
}

/** Subscribe to native playback progress; resolves to an unsubscribe function. */
export async function onNativeProgress(handler: (progress: NativeProgress) => void): Promise<() => void> {
  const generation = activeGeneration;
  const listen = tauriGlobal()?.event?.listen;
  if (!nativePlaybackActive() || typeof listen !== "function") return () => undefined;
  try {
    return await listen<NativeProgress & { sessionId?: string }>("vortx://player-progress", ({ payload }) => {
      if (generation !== activeGeneration || !nativePlaybackActive() ||
          (activeServer?.versioned && payload?.sessionId !== activeSession) ||
          !Number.isSafeInteger(payload?.positionMs) || payload.positionMs < 0 ||
          !Number.isSafeInteger(payload.durationMs) || payload.durationMs <= 0 ||
          payload.positionMs > payload.durationMs) return;
      handler(payload);
    });
  } catch { return () => undefined; }
}

/** The shell's view of mpv, for the overlay's state line. */
export async function nativeStatus(): Promise<MpvStatus> {
  const generation = activeGeneration;
  if (nativePlaybackActive() && activeServer) {
    const status = await activeServer.invoke<MpvStatus>("mpv_status");
    if (generation === activeGeneration && nativePlaybackActive() &&
        (status?.state === "playing" || status?.state === "idle" || status?.state === "failed")) return status;
  }
  return { state: "failed" };
}
