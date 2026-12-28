import { DIMENSION, HEIGHT, isHeight } from "./releaseHeights";
import type { SceneRange } from "./sceneMenu";
import type { PlaybackSound } from "./nightSound";
import type { Stream, Video } from "./types";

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
  event?: { listen?: Listen; emit?: (event: string, data: number[]) => Promise<void> };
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
type Server = {
  base: string; invoke: Invoke; versioned: boolean; sound: boolean;
  replay?: { range: boolean; frame: boolean; scenes: boolean };
  tracks: boolean;
};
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

/** Explicit probes keep their three-second deadline. At startup only, allow two more
 *  attempts for a busy bridge or a server still binding its port. A malformed reply
 *  or unavailable native player is final. Never accept an expired attempt's result. */
export async function primeTorrentServer(startup?: AbortSignal): Promise<boolean> {
  if (startup?.aborted) return false;
  // Rechecking during a live/pending session must not revoke the same bridge.
  if (currentServer() && nativePlaybackOwned()) return true;
  const mine = ++discovery;
  server = undefined;
  preparing?.abort();
  const invoke = tauriInvoke();
  if (!invoke) return false;
  const current = () => !startup?.aborted && mine === discovery && invoke === tauriInvoke();
  const retry = Symbol();
  let timer: ReturnType<typeof setTimeout> | undefined;
  const delay = (ms: number) => new Promise<typeof retry>(resolve => {
    timer = setTimeout(() => resolve(retry), ms);
  });
  let cancel!: () => void;
  const cancelled = new Promise<undefined>(resolve => { cancel = () => resolve(undefined); });
  startup?.addEventListener("abort", cancel, { once: true });
  try {
    for (const backoff of startup ? [0, 1000, 3000] : [0]) {
      if (backoff) await Promise.race([delay(backoff), cancelled]);
      if (!current()) return false;
      const reply = await Promise.race([
        invoke<unknown>("server_base_url", { contract: 1 }).catch(error =>
          error === "the streaming server is not running" ? retry : undefined),
        delay(backoff ? 6000 : 3000),
        cancelled,
      ]);
      clearTimeout(timer);
      if (!current()) return false;
      if (reply === retry) continue;
      const base = negotiatedBase(reply);
      if (!base) return false;
      // Replay is optional on contract 1. A legacy or partially upgraded shell keeps its ordinary controls.
      const methods = (reply as { methods?: unknown }).methods;
      const replay = Array.isArray(methods) && methods.includes("mpv_replay_position") ?
        { range: methods.includes("mpv_set_replay_range"), frame: methods.includes("mpv_step_frame"),
          scenes: methods.includes("mpv_set_scene_ranges") } : undefined;
      const tracks = Array.isArray(methods) && methods.includes("mpv_tracks") && methods.includes("mpv_choose_track");
      const sound = typeof reply !== "string" && (reply as { sound?: unknown }).sound === 1;
      server = { base, invoke, versioned: typeof reply !== "string", replay, tracks, sound };
      return true;
    }
    return false;
  } catch { return false; }
  finally {
    clearTimeout(timer);
    startup?.removeEventListener("abort", cancel);
  }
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
const MAX_PACK_FILES = 4096;

type TorrentItem = { type: string; id: string; resumeId?: string };
type TorrentIntent = { infoHash: string; sources?: string[] };
type TorrentFile = TorrentIntent & { fileIdx: number };

function torrentIntent(stream: Stream): TorrentIntent | null {
  const hash = stream.infoHash;
  // Keep this shell boundary standalone. An empty volume list still declares an archive.
  if (["rarUrls", "zipUrls", "7zipUrls", "tgzUrls", "tarUrls"].some(key => Object.prototype.hasOwnProperty.call(stream, key))) return null;
  if (stream.url || stream.ytId || stream.externalUrl ||
      typeof hash !== "string" || !INFO_HASH.test(hash.toLowerCase())) return null;
  const sources = stream.sources;
  return { infoHash: hash.toLowerCase(), sources: Array.isArray(sources) ? sources.slice() : undefined };
}

/** An unindexed movie can be checked from Detail. It is never itself a playable file. */
export function torrentFile(stream: Stream): TorrentFile | null {
  return currentServer() ? indexedTorrent(stream) : null;
}

function indexedTorrent(stream: Stream): TorrentFile | null {
  const intent = torrentIntent(stream);
  const index = Object.prototype.hasOwnProperty.call(stream, "fileIdx") ? stream.fileIdx : undefined;
  return intent && typeof index === "number" && Number.isInteger(index) && index >= 0 && index <= MAX_FILE_INDEX
    ? { ...intent, fileIdx: index } : null;
}

function fileUrl(base: string, file: TorrentFile): string {
  return `${base}/${file.infoHash}/${file.fileIdx}`;
}

/** The embedded server's file URL for a torrent stream, or null when it cannot be played here. */
export function torrentUrl(stream: Stream): string | null {
  const file = torrentFile(stream);
  const owner = currentServer();
  return owner && file ? fileUrl(owner.base, file) : null;
}

/** The same tracker-bearing request returns the file list when the source needs verification. */
async function prepareTorrent(base: string, file: TorrentIntent, check?: AbortSignal): Promise<unknown> {
  const hash = file.infoHash;
  const controller = new AbortController();
  if (check?.aborted) return;
  const abort = () => controller.abort();
  if (check) check.addEventListener("abort", abort, { once: true });
  else preparing = controller;
  const timeout = setTimeout(() => controller.abort(), 6000);
  try {
    const response = await fetch(`${base}/${hash}/create`, {
      method: "POST", signal: controller.signal, credentials: "omit", redirect: "error",
      cache: "no-store", referrerPolicy: "no-referrer",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        torrent: { infoHash: hash },
        peerSearch: { sources: trackerSources(hash, file.sources), min: 40, max: 150 },
      }),
    });
    if (!check) return;
    if (response.status !== 200 || response.redirected || response.headers.has("Content-Range") ||
        response.url !== base + "/" + hash + "/create") {
      void response.body?.cancel().catch(() => {});
      return;
    }
    const limit = 1024 * 1024;
    const reader = response.body?.getReader();
    if (!reader) return;
    try {
      if (Number(response.headers.get("Content-Length")) > limit) return;
      const decoder = new TextDecoder("utf-8", { fatal: true });
      let bytes = 0, text = "";
      while (!controller.signal.aborted) {
        const { done, value } = await reader.read();
        if (controller.signal.aborted) return;
        if (done) return JSON.parse(text + decoder.decode());
        bytes += value.byteLength;
        if (bytes > limit) return;
        text += decoder.decode(value, { stream: true });
      }
    } finally { void reader.cancel().catch(() => {}); }
  } catch {
    // No verified list. Leave the source available for a deliberate retry.
  } finally {
    check?.removeEventListener("abort", abort);
    clearTimeout(timeout);
    if (preparing === controller) preparing = undefined;
  }
}

const TORRENT_MEDIA = /\.(?:mp4|m4v|mkv|avi|mov|webm|mpg|mpeg|m2ts|ts|wmv|ogv)$/i;

type PackMember = { name: string; path?: string; length: number };

// The array index is the server's file number, including artwork and empty files.
async function checkedFiles(owner: Server, intent: TorrentIntent, signal: AbortSignal): Promise<PackMember[] | null> {
  const result = await prepareTorrent(owner.base, intent, signal) as { infoHash?: unknown; files?: unknown } | undefined;
  if (signal.aborted || owner !== currentServer() || typeof result?.infoHash !== "string" ||
      result.infoHash.toLowerCase() !== intent.infoHash || !Array.isArray(result.files) ||
      result.files.length > MAX_PACK_FILES) return null;
  for (const [index, row] of result.files.entries()) {
    if (!row || typeof row !== "object" || Array.isArray(row) ||
        ("fileIdx" in row && row.fileIdx !== index) || ("index" in row && row.index !== index) ||
        !Number.isSafeInteger(row.length) || row.length < 0 ||
        ("offset" in row && (!Number.isSafeInteger(row.offset) || row.offset < 0 ||
          !Number.isSafeInteger(row.offset + row.length)))) return null;
    const name = row.name, path = row.path === undefined ? name : row.path;
    if (typeof name !== "string" || typeof path !== "string" || path.length > 4096 ||
        /[\\\u0000-\u001f\u007f\u202a-\u202e\u2066-\u2069\ud800-\udfff]/u.test(path) ||
        path.split("/").some(part => !part.trim() || /^[a-z]:/i.test(part) || part === "." || part === "..") ||
        path.slice(path.lastIndexOf("/") + 1) !== name) return null;
  }
  return result.files;
}

function sampleMedia(path: string): boolean {
  const leaf = path.slice(path.lastIndexOf("/") + 1).normalize("NFKC");
  return /(?:^|[^\p{L}\p{N}]|\p{Nd}[pik]?)samples?(?:clip)?(?:\p{Nd}+[pik]?|nn)?(?![\p{L}\p{N}])/iu.test(leaf);
}

function mediaLabel(title?: string): string | undefined {
  const label = typeof title === "string" ? title.split(/\r?\n/, 1)[0].trim() : "";
  return TORRENT_MEDIA.test(label) ? label.replace(/\\/g, "/") : undefined;
}

// A renamed source is inconclusive. A name pointing at a different slot contradicts the index.
function namesAnotherFile(files: readonly PackMember[], index: number, hint?: string): boolean {
  if (!hint) return false;
  const path = hint.replace(/\\/g, "/"), leaf = path.slice(path.lastIndexOf("/") + 1);
  const selected = files[index];
  return path !== selected.name && path !== selected.path && files.some((row, i) =>
    i !== index && (row.path === path || (leaf !== selected.name && row.name === leaf)));
}

export interface CheckedTorrentFile {
  index: number;
  length: number;
  quality?: string;
  path: string;
  needsChoice: boolean;
  permits(file: TorrentFile, videoId?: string): boolean;
}

/** The exact index is supplied by the source. Never search siblings for a better-looking name.
 *  A directory or source label cannot prove a match, but contrary coordinates veto it. */
function episodeName(path: string, season: number, episode: number): "match" | "choose" | null {
  path = path.normalize("NFKC").replace(/[\p{Pd}−]/gu, "-");
  if (/\p{Nd}/u.test(path.replace(/\d/g, ""))) return null;
  const leaf = path.slice(path.lastIndexOf("/") + 1);
  if (!TORRENT_MEDIA.test(leaf) || sampleMedia(leaf) ||
      /(?:^|[ ._/-])(?:trailer|preview)(?:[ ._/-]|$)/i.test(path)) return null;
  let confirmed = false;
  for (const part of path.toLowerCase().split("/")) {
    for (const m of part.matchAll(/(?:^|[^a-z0-9])(?:s(?:eason)?[ ._-]*(\d{1,3})[ ._-]*e(?:p(?:isode)?)?[ ._-]*(\d{1,4})|(\d{1,3})x(\d{1,4}))(?!\d)/g)) {
      if (+(m[1] ?? m[3]) !== season || +(m[2] ?? m[4]) !== episode) return null;
      const tail = part.slice(m.index + m[0].length).replace(/^v[1-9]\d*(?=$|[^a-z0-9])/, "");
      if (/^[a-z0-9]/.test(tail)) return null;
      if (!/^[ ._-]+(?:\d{3,4}[pi]|\d{3,4}x\d{3,4}|[48]k|(?:8|10|12)-?bit)\b/.test(tail) &&
          /^(?:[ ._]+\d|[ ._]*(?:e(?:p(?:isode)?)?|[+&,~-]|and|to)[ ._-]*(?:e(?:p(?:isode)?)?[ ._-]*)?\d)/.test(tail)) return null;
      if (part === leaf.toLowerCase()) confirmed = true;
    }
    for (const m of part.matchAll(/(?:^|[^a-z0-9])(?:s(?:eason)?[ ._-]*(\d{1,3})|e(?:p(?:isode)?)?[ ._-]*(\d{1,4}))(?!\d)/g)) {
      if ((m[1] && +m[1] !== season) || (m[2] && +m[2] !== episode)) return null;
    }
  }
  return confirmed ? "match" : "choose";
}

function episodeDeclaration(stream: Stream, video: Video, declaredName?: string, title?: string) {
  const exact = indexedTorrent(stream);
  const { id, season, episode } = video;
  if (!exact || exact.fileIdx >= MAX_PACK_FILES || !id ||
      typeof season !== "number" || !Number.isSafeInteger(season) || season < 0 ||
      typeof episode !== "number" || !Number.isSafeInteger(episode) || episode < 1) return null;
  if (declaredName !== undefined && (typeof declaredName !== "string" || declaredName.length > 4096 ||
      !episodeName(declaredName.replace(/\\/g, "/"), season, episode))) return null;
  const label = mediaLabel(title);
  if (label && !episodeName(label, season, episode)) return null;
  return { exact, id, season, episode, label };
}

export async function checkEpisodeFile(file: TorrentFile, video: Video, signal: AbortSignal,
  declaredName?: string, title?: string): Promise<CheckedTorrentFile | null> {
  const owner = currentServer();
  const declaration = owner && episodeDeclaration(file, video, declaredName, title);
  if (!owner || !declaration) return null;
  const { exact, id, season, episode, label } = declaration;
  const { infoHash, fileIdx } = exact;
  const files = await checkedFiles(owner, exact, signal);
  if (!files || signal.aborted || owner !== currentServer()) return null;
  const selected = files[fileIdx];
  if (!selected?.length) return null;
  if (namesAnotherFile(files, fileIdx, declaredName) || namesAnotherFile(files, fileIdx, label)) return null;
  const path = selected.path ?? selected.name;
  const decision = episodeName(path, season, episode);
  if (!decision) return null;
  return { index: fileIdx, length: selected.length, path, needsChoice: decision === "choose", permits: (next, videoId) =>
    !signal.aborted && owner === currentServer() && next.infoHash === infoHash && next.fileIdx === fileIdx && videoId === id &&
    video.id === id && video.season === season && video.episode === episode };
}

const MOVIE_EXTRA = /(?:^|[^\p{L}\p{N}])(?:trailers?|previews?|featurettes?|extras?|bonus)\d*(?![\p{L}\p{N}])/iu;
const MOVIE_EPISODE = /(?:^|[^a-z0-9])(?:s(?:eason)?[ ._\/-]*\d{1,3}[ ._\/-]*e(?:p(?:isode)?)?[ ._\/-]*\d{1,4}|\d{1,2}x\d{1,3})(?!\d)/iu;

// Expose presentation counts such as 2x4K to the quality check, not the episode matcher.
function movieTags(value: string): string {
  return value.normalize("NFKC").toLowerCase().replace(/(?:^|[^a-z0-9])\d{1,2}[x×](?=(?:[23]d|4k|(?:2160|1440|1080|720|576|540|480|360|240)[pi])(?![a-z0-9]))/g, " ");
}

// The picker needs every conflicting height, including an explicit tier beside a peer count.
// Only the add-on's display fields can use a leading count label to qualify a bare number.
function movieHeights(text: string, display = false): string[] {
  const heights = Array.from(text.matchAll(DIMENSION), match => match[1]);
  if (/(?<![a-z0-9])(?:4k|uhd)(?![a-z0-9])/.test(text)) heights.push("2160");
  for (const match of text.matchAll(HEIGHT)) {
    if (isHeight(text, match, display)) heights.push(match[1]);
  }
  return heights;
}

function movieDeclaration(stream: Stream, movie: TorrentItem) {
  const indexed = "fileIdx" in stream, id = movie.id;
  const exact = indexed ? indexedTorrent(stream) : null;
  const intent = indexed ? exact : torrentIntent(stream);
  if (!intent || (exact && exact.fileIdx >= MAX_PACK_FILES) ||
      movie.type !== "movie" || typeof id !== "string" || !id.trim() ||
      (movie.resumeId !== undefined && movie.resumeId !== id)) return null;
  const declared = stream.behaviorHints?.filename;
  const label = mediaLabel(stream.title);
  if (label && sampleMedia(label)) return null;
  if (declared !== undefined && (typeof declared !== "string" || declared.length > 4096 ||
      sampleMedia(declared.replace(/\\/g, "/")))) return null;
  return { exact, intent, id, declared, label };
}

/** A preview can check the declaration before the bridge starts. File verification still requires a click. */
export function canCheckTorrent(stream: Stream, target: { movie: TorrentItem } | { episode: Video }): boolean {
  return "movie" in target ? !!movieDeclaration(stream, target.movie) :
    !!episodeDeclaration(stream, target.episode, stream.behaviorHints?.filename, stream.title);
}

/** Indexed movie rows can select an explicit extra, but never a sample or a sibling. */
export async function checkMovieFiles(stream: Stream, movie: TorrentItem, signal: AbortSignal): Promise<CheckedTorrentFile[]> {
  const owner = currentServer();
  const declaration = owner && movieDeclaration(stream, movie);
  if (!owner || !declaration) return [];
  const { exact, intent, id, declared, label } = declaration;
  const { infoHash } = intent;
  const files = await checkedFiles(owner, intent, signal);
  if (!files || signal.aborted || owner !== currentServer()) return [];
  const options: CheckedTorrentFile[] = [];
  const labels = movieTags([stream.name, stream.title, stream.description].join("\0")).replace(/\uFE0F/g, "");
  const heights = [...movieHeights(movieTags(declared ?? "")), ...movieHeights(labels, true)];
  for (const [index, row] of files.entries()) {
    if (exact && index !== exact.fileIdx) continue;
    const name = row.name, path = row.path ?? name;
    if (!row.length || !TORRENT_MEDIA.test(name) || sampleMedia(name)) continue;
    const tags = movieTags(path);
    if (MOVIE_EPISODE.test(tags) || (!exact && MOVIE_EXTRA.test(tags))) continue;
    if (exact && (namesAnotherFile(files, index, declared) || namesAnotherFile(files, index, label))) return [];
    if (options.length === 64) return [];
    const actual = [...new Set(movieHeights(tags))];
    options.push({ index, length: row.length, path: name, quality: actual.map(value => value + "p").join(" / "),
      needsChoice: (!exact && /(?:^|\/)samples?\d*\//.test(tags)) ||
        (!!declared && declared.replace(/\\/g, "/") !== path && declared !== name) ||
        new Set([...heights, ...actual]).size > 1,
      permits: (next, videoId) => !signal.aborted && owner === currentServer() &&
        (exact ? Object.prototype.hasOwnProperty.call(stream, "fileIdx") && stream.fileIdx === index : !("fileIdx" in stream)) &&
        next.infoHash === infoHash && next.fileIdx === index && videoId === id && movie.id === id && movie.type === "movie" });
  }
  return options;
}

// ---- Native mpv sessions ----------------------------------------------------------------------------

/** mpv state reported by the shell (`mpv_status`). */
export interface MpvStatus {
  state: "playing" | "idle" | "failed";
  reason?: string;
  details?: unknown;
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

// This signal makes a native Player menu item available. Only the user's menu
// press can raise the window. No media, route or viewer details cross the bridge.
let windowSequence = 0;
let releaseWindow: (() => void) | undefined;
export function playerWindow(native: boolean, current: () => boolean) {
  const invoke = tauriInvoke(), emit = tauriGlobal()?.event?.emit;
  const session = native ? Number(activeSession) : 0;
  if (!invoke || typeof emit !== "function" || (native && (!nativePlaybackActive() ||
      !Number.isSafeInteger(session) || session <= 0))) return;
  releaseWindow?.();
  const generation = ++windowSequence;
  const playback = native ? captureNativePlayback() : () => !nativePlaybackOwned();
  let active = false, timer: number | undefined;
  function signal(available: boolean) {
    try {
      void emit!("vortx://player-window", [++windowSequence, available ? generation : 0, available ? session : 0])
        .catch(() => {}); // The shell also expires a missing or interrupted heartbeat.
    } catch { /* Older bridges do not have the Player menu. */ }
  }
  function refresh(heartbeat = false) {
    if (releaseWindow !== dispose) return;
    if (tauriInvoke() !== invoke || tauriGlobal()?.event?.emit !== emit) return dispose();
    const allowed = !document.hidden && playback() && current();
    if (allowed === active) {
      if (heartbeat && active) signal(true);
      return;
    }
    active = allowed;
    if (allowed) timer = window.setInterval(() => refresh(true), 2000);
    else window.clearInterval(timer);
    signal(allowed);
  }
  const check = () => refresh();
  const events: [EventTarget, string, () => void][] = [
    [window, "storage", check], [window, "vortx:addons-changed", check],
    [window, "vortx:profile-changed", dispose], [window, "pagehide", dispose],
    [document, "visibilitychange", check], [window, "hashchange", check],
  ];
  function dispose() {
    if (releaseWindow !== dispose) return;
    releaseWindow = undefined;
    for (const [target, name, fn] of events) target.removeEventListener(name, fn);
    window.clearInterval(timer);
    if (active) signal(false);
  }
  releaseWindow = dispose;
  for (const [target, name, fn] of events) target.addEventListener(name, fn);
  refresh();
  return { refresh: check, dispose };
}

/** A deferred Watch must not replace a newer native request, even one already stopped. */
export function captureIdlePlayback(): () => boolean {
  const generation = requestedGeneration, bridge = tauriInvoke(), owner = currentServer();
  return () => generation === requestedGeneration && bridge === tauriInvoke() && owner === currentServer() && !nativePlaybackOwned();
}

/** Play a torrent stream in native mpv, optionally resuming at `startSeconds`. Resolves true once mpv owns
 *  playback, false when this request was superseded or the source cannot be played natively. */
export function playTorrent(stream: Stream, startSeconds = 0, item?: TorrentItem, checked?: CheckedTorrentFile,
  admitted: () => boolean = () => true, initialSound?: () => PlaybackSound | undefined): Promise<boolean> {
  const owner = currentServer();
  const file = torrentFile(stream);
  if (!owner || !file) return Promise.resolve(false);
  const permitted = () => admitted() && (checked ? checked.permits(file, item?.resumeId ?? item?.id) : item?.type !== "series");
  if (!permitted()) return Promise.resolve(false);
  const url = fileUrl(owner.base, file);
  preparing?.abort();
  const generation = ++requestedGeneration;
  pendingGeneration = generation;
  let started = false;
  const current = () => generation === requestedGeneration && owner === currentServer() && permitted();
  return queue(async () => {
    if (!current()) return;
    await stopNative(owner);
    activeGeneration = null;
    activeServer = undefined;
    activeSession = undefined;
    if (!current()) return;
    if (!checked) await prepareTorrent(owner.base, file);
    if (!current()) return;
    const start = Number.isFinite(startSeconds) && startSeconds > 0 ? startSeconds : null;
    const sound = owner.sound && initialSound ? nativeSoundRequest(initialSound()) : undefined;
    if (!current()) return;
    const session = await owner.invoke<unknown>("mpv_play", owner.versioned ?
      { url, start, contract: 1, ...(sound && { sound }) } : { url, start });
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

export function nativeSoundAvailable() { return currentServer()?.sound === true; }

function nativeSoundRequest(sound?: PlaybackSound) {
  if (!sound) return;
  const { ceiling, night, codecs } = sound;
  if (typeof night === "boolean" && Number.isInteger(ceiling) && ceiling >= 5 && ceiling <= 100 && ceiling % 5 === 0 &&
      Number.isInteger(codecs) && codecs >= 0 && codecs <= 0b1111) return { ceiling, night, codecs };
}

/** A live edit never carries a file. A legacy shell only receives the original play request. */
export function captureNativeSound() {
  const owner = activeServer, sessionId = activeSession, current = captureNativePlayback();
  if (!owner?.sound || !sessionId || !current()) return;
  return async (requested: PlaybackSound) => {
    const sound = nativeSoundRequest(requested);
    if (!sound || !current()) return false;
    try {
      const response = await owner.invoke("mpv_play", { contract: 1, sessionId, sound });
      return response === sessionId && current();
    } catch { return false; }
  };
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

// Allow the shell's two-second command deadline to expire. A lost response must not
// block the next gesture or become the current inventory after reconciliation.
async function playerReply<T>(call: Promise<T>): Promise<T | null> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    return await Promise.race([call, new Promise<null>(resolve => { timer = setTimeout(() => resolve(null), 2500); })]);
  } finally { clearTimeout(timer); }
}

/** Seek the native session by `seconds` (negative rewinds). */
export async function seekNative(seconds: number): Promise<boolean> {
  if (!nativePlaybackActive() || !Number.isFinite(seconds)) return false;
  const current = captureNativePlayback();
  try {
    return !!activeServer && !!await playerReply(activeServer.invoke("mpv_seek_relative", { seconds }).then(() => true)) && current();
  } catch {
    return false;
  }
}

/** Position reports from the shell's mpv reporter, every few seconds while a native session plays. */
export interface NativeProgress {
  positionMs: number;
  durationMs: number;
}

/** A bridge can be replaced without replacing the visible overlay. */
export function captureNativePlayback(): (phase?: "afterStop") => boolean {
  const generation = activeGeneration;
  const owner = activeServer;
  const id = activeSession;
  return phase => {
    // Only the immediately following stop can carry the original file's Next request.
    if (phase === "afterStop") return generation !== null && requestedGeneration === generation + 1 &&
      pendingGeneration === null && !!owner && owner === currentServer();
    return generation === activeGeneration && owner === activeServer && id === activeSession && nativePlaybackActive();
  };
}

const subtitleFormats = ["PGS", "VobSub", "DVB", "XSUB", "SRT", "ASS", "SSA", "WebVTT", "TX3G", "TTML", "Plain text"] as const;
export type NativeTrack = {
  format?: typeof subtitleFormats[number];
  kind: "audio" | "sub"; id: number; language: string; selected: boolean;
  default: boolean; original: boolean; forced: boolean; commentary: boolean; descriptive: boolean; sdh: boolean;
};

function checkedTracks(rows: unknown): NativeTrack[] | null {
  if (!Array.isArray(rows) || rows.length > 128) return null;
  const seen = new Set<string>(), active = new Set<string>();
  const flags = ["selected", "default", "original", "forced", "commentary", "descriptive", "sdh"] as const;
  // Selection echoes this exact inventory back to the shell. Keep only validated,
  // immutable values so a later edit cannot attach a label or a locator.
  const checked: NativeTrack[] = [];
  for (const raw of rows) {
    if (!raw || typeof raw !== "object") return null;
    const row = Object.freeze({ ...raw });
    const format = Object.prototype.hasOwnProperty.call(row, "format");
    if (Object.keys(row).length !== flags.length + (format ? 4 : 3) ||
        (format && (row.kind !== "sub" || !subtitleFormats.includes(row.format))) ||
        (row.kind !== "audio" && row.kind !== "sub") || !Number.isInteger(row.id) || row.id < 1 || row.id > 2147483647 ||
        typeof row.language !== "string" || (row.language && !/^[a-z]{2,3}(?:[-_][a-z]{4})?(?:[-_](?:[a-z]{2}|\d{3}))?$/i.test(row.language)) ||
        flags.some(key => typeof row[key] !== "boolean")) return null;
    const key = row.kind + ":" + row.id;
    if (seen.has(key) || (row.selected && active.has(row.kind))) return null;
    if (row.selected) active.add(row.kind);
    seen.add(key);
    checked.push(row);
  }
  Object.freeze(checked);
  return checked;
}

/** Both commands belong to one negotiated file. Only the most recent complete inventory can make a choice. */
export function captureNativeTracks() {
  const owner = activeServer, sessionId = activeSession;
  if (!owner?.tracks || !owner.versioned || !sessionId || !nativePlaybackActive()) return;
  const current = captureNativePlayback();
  let latest: NativeTrack[] | null = null;
  let busy = false;
  const request = async (change?: { expected: NativeTrack[]; kind: NativeTrack["kind"]; id: number }) => {
    if (busy || !current() || (change && (latest !== change.expected ||
        !(change.kind === "sub" && change.id === 0) && !latest.some(row => row.kind === change.kind && row.id === change.id)))) return null;
    busy = true;
    latest = null;
    try {
      const call = change ? owner.invoke<unknown>("mpv_choose_track", { sessionId, ...change }) :
        owner.invoke<unknown>("mpv_tracks", { sessionId });
      const reply = await playerReply(call);
      const rows = current() && checkedTracks(reply);
      if (!rows || (change && rows.some(row => row.kind === change.kind && row.selected !== (row.id === change.id))) ||
          (change?.id && !rows.some(row => row.kind === change.kind && row.id === change.id))) return null;
      return latest = rows;
    } catch { return null; }
    finally { busy = false; }
  };
  return {
    read: () => request(),
    select: (expected: NativeTrack[], kind: NativeTrack["kind"], id: number) => request({ expected, kind, id }),
  };
}

/** Resolve each action against one negotiated file. Never accept a session ID from the controls
 *  or adapt the coarse Continue Watching clock into a frame or repeat operation. */
export function captureNativeReplay() {
  const owner = activeServer, sessionId = activeSession;
  if (!owner?.versioned || !sessionId || !owner.replay || !(owner.replay.range || owner.replay.frame || owner.replay.scenes || owner.tracks) ||
      !nativePlaybackActive()) return;
  const current = captureNativePlayback();
  const position = async () => {
    if (!current()) return null;
    try {
      const sample = await owner.invoke<NativeProgress & { paused: boolean; startMs?: number; endMs?: number }>(
        "mpv_replay_position", { sessionId });
      if (!current() || !Number.isSafeInteger(sample?.positionMs) || sample.positionMs < 0 ||
          !Number.isSafeInteger(sample.durationMs) || sample.positionMs >= sample.durationMs ||
          typeof sample.paused !== "boolean") return null;
      const { positionMs, durationMs, paused, startMs, endMs } = sample;
      if (startMs === undefined && endMs === undefined) return { positionMs, durationMs, paused };
      if (startMs === undefined || endMs === undefined || !Number.isSafeInteger(startMs) || !Number.isSafeInteger(endMs) ||
          startMs < 0 || endMs - startMs < 2000 || endMs >= Math.floor(durationMs * 0.95)) return null;
      return { positionMs, durationMs, paused, startMs, endMs };
    } catch { return null; }
  };
  const range = owner.replay.range ? async (startMs: number | null, endMs: number | null) => {
    if (!current() || ((startMs !== null || endMs !== null) &&
        (startMs === null || endMs === null || !Number.isSafeInteger(startMs) || !Number.isSafeInteger(endMs) ||
          startMs < 0 || endMs - startMs < 2000))) return false;
    try {
      await owner.invoke("mpv_set_replay_range", { sessionId, startMs, endMs });
      return current();
    } catch { return false; }
  } : undefined;
  const step = owner.replay.frame ? async () => {
    if (!current()) return false;
    try {
      await owner.invoke("mpv_step_frame", { sessionId });
      return current();
    } catch { return false; }
  } : undefined;
  let revision = 0;
  const scenes = owner.replay.scenes ? async (ranges: SceneRange[], durationMs: number) => {
    if (!current() || !Number.isSafeInteger(durationMs) || durationMs < 0 || durationMs > 604800000 ||
        ranges.length > 100 || ranges.some((r, i) => !["warn", "mute", "skip"].includes(r.kind) ||
          !Number.isSafeInteger(r.startMs) || !Number.isSafeInteger(r.endMs) || r.startMs < (i ? ranges[i - 1].endMs : 0) ||
          r.endMs - r.startMs < 1000 || r.endMs > durationMs)) return false;
    const request = ++revision;
    try {
      await owner.invoke("mpv_set_scene_ranges", { sessionId, revision: request, durationMs,
        ranges: ranges.map(({ startMs, endMs, kind }) => ({ startMs, endMs, kind })) });
      return current() && request === revision;
    } catch { return false; }
  } : undefined;
  return { position, range, step, scenes };
}

/** Legacy shells can drive the time label but cannot prove which file reported the position. */
export async function onNativeProgress(handler: (progress: NativeProgress, sessionBound: boolean) => void): Promise<() => void> {
  const current = captureNativePlayback();
  const id = activeSession;
  let listening = true;
  try {
    const listen = tauriGlobal()?.event?.listen;
    if (!current() || typeof listen !== "function") return () => undefined;
    const off = await listen<NativeProgress & { sessionId?: string }>("vortx://player-progress", (event) => {
      const payload = event?.payload;
      if (!listening || !current() || (id !== undefined && payload?.sessionId !== id) ||
          !Number.isSafeInteger(payload?.positionMs) || payload.positionMs < 0 ||
          !Number.isSafeInteger(payload.durationMs) || payload.durationMs <= 0 ||
          payload.positionMs > payload.durationMs) return;
      handler(payload, id !== undefined);
    });
    return () => {
      if (!listening) return;
      listening = false;
      try { void Promise.resolve(off()).catch(() => undefined); } catch { /* bridge already gone */ }
    };
  } catch {
    listening = false;
    return () => undefined;
  }
}

/** Missing proof is a missed poll. Only the shell can report a playback failure. */
export async function nativeStatus(includeDetails = false, meters = false): Promise<MpvStatus | null> {
  const current = captureNativePlayback();
  if (!current() || !activeServer) return null;
  const detailsFor = includeDetails ? activeSession : undefined;
  const status = await activeServer.invoke<MpvStatus & { sessionId?: string }>("mpv_status",
    detailsFor ? { detailsFor, ...(meters ? { meters: true } : {}) } : undefined);
  if (!current() || !(status?.state === "playing" || status?.state === "idle" || status?.state === "failed")) return null;
  if ((status.reason === "eof" || "sessionId" in status) &&
      (activeSession === undefined || status.sessionId !== activeSession)) return null;
  // A legacy shell can report playback but cannot bind measurements to this file.
  if (status.details !== undefined && (!detailsFor || status.sessionId !== detailsFor)) {
    return { state: status.state, reason: status.reason };
  }
  return status;
}
