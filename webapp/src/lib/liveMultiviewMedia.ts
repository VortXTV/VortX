import type { Loader, LoaderCallbacks, LoaderConfiguration, LoaderContext, LoadStats } from "hls.js";
import { liveAddress } from "./liveMultiview";
import { wallHeaders } from "./liveMultiviewPolicy";
import { readCappedBytes } from "./responseBytes";

type Decoder = typeof import("hls.js");
type Failure = "unsupported" | "network" | "decoder" | "blocked";
const playlistBytes = 512 * 1024;
const segmentBytes = 12 * 1024 * 1024;

/** Each decoder has its own short-lived inventory. A live rendition replaces its last window.
 *  Only explicit variant, audio and fragment references on the selected origin can cause reads. */
function mediaWindow(root: URL) {
  const playlists = new Set([root.href]);
  const windows = new Map<string, Set<string>>();
  function accept(url: string, text: string) {
    if (!/^#EXTM3U\r?\n/.test(text) ||
        /#EXT-X-(?:(?:SESSION-)?KEY|ENDLIST|BYTERANGE|I-FRAMES-ONLY|CONTENT-STEERING|DEFINE|PART:|PRELOAD-HINT)|#EXT-X-PLAYLIST-TYPE:\s*VOD|HDCP-LEVEL=(?!NONE)|ALLOWED-CPC=|X-ASSET-(?:LIST|URI)=/i.test(text)) return false;
    const master = text.includes("#EXT-X-STREAM-INF:");
    if (master ? url !== root.href || text.includes("#EXTINF:") :
        !/^#EXT-X-TARGETDURATION:[1-9]\d{0,2}\s*$/m.test(text)) return false;
    const references = new Set<string>();
    let expected = false, count = 0;
    for (const line of text.split(/\r?\n/)) {
      if (!line.trim()) continue;
      let raw: string | undefined;
      if (line.startsWith("#")) {
        if (master ? line.startsWith("#EXT-X-STREAM-INF:") : /^#EXTINF:(?:\d+(?:\.\d+)?),/.test(line)) {
          if (!master && !(parseFloat(line.slice(8)) > 0)) return false;
          if (expected) return false;
          expected = true;
        } else if (master ? /^#EXT-X-MEDIA:.*TYPE=AUDIO[,\s]/.test(line) : line.startsWith("#EXT-X-MAP:")) {
          raw = /[,:]URI="([^"]+)"/.exec(line)?.[1];
        }
        if (!raw) continue;
      } else {
        if (!expected) return false;
        expected = false;
        raw = line;
        count++;
      }
      if (raw.length > 4096 || /[\s\\#]/.test(raw)) return false;
      const target = liveAddress(new URL(raw, url).href);
      const format = master ? /\.m3u8$/i : line.startsWith("#EXT-X-MAP:") ? /\.(?:m4s|mp4)$/i : /\.(?:ts|m4s|aac)$/i;
      if (!target || target.origin !== root.origin || target.href === url || !format.test(target.pathname)) return false;
      references.add(target.href);
      if (references.size > (master ? 32 : 1024)) return false;
    }
    if (expected || !count) return false;
    if (master) {
      playlists.clear();
      for (const address of references) playlists.add(address);
    } else {
      windows.delete(url);
      windows.set(url, references);
      if (windows.size > 4) windows.delete(windows.keys().next().value!);
    }
    return true;
  }
  return {
    accept,
    allows({ type, url, responseType, rangeEnd, rangeStart }: LoaderContext) {
      if (rangeEnd || rangeStart) return false;
      if (type === "media-fragment") return responseType === "arraybuffer" && [...windows.values()].some(list => list.has(url));
      return responseType === "text" && (type === "manifest" ? url === root.href :
        (type === "level" || type === "audioTrack") && playlists.has(url));
    },
  };
}

// A native video.src cannot reject a playlist redirect, key request or VOD attachment.
// Pass validated bytes through the existing HLS decoder once, with no separate probe.
function liveLoader(Stats: typeof LoadStats, url: URL, signal: AbortSignal, current: () => boolean, fail: (reason: Failure) => void,
  ceiling: (cap: number) => void) {
  const window = mediaWindow(url);
  return class implements Loader<LoaderContext> {
    stats = new Stats();
    context: LoaderContext | null = null;
    private request?: AbortController;
    private cancelled?: () => void;

    abort() {
      if (!this.request) return;
      this.stats.aborted = true;
      this.request.abort();
      this.request = undefined;
      this.cancelled?.();
    }
    destroy() { this.cancelled = undefined; this.abort(); this.context = null; }

    async load(context: LoaderContext, config: LoaderConfiguration, callbacks: LoaderCallbacks<LoaderContext>) {
      if (!current()) return;
      if (!window.allows(context)) return fail("unsupported");
      const request = new AbortController();
      const cancel = () => request.abort();
      signal.addEventListener("abort", cancel, { once: true });
      this.request = request;
      this.context = context;
      const stats = this.stats, fragment = context.type === "media-fragment";
      stats.loading.start = performance.now();
      this.cancelled = () => callbacks.onAbort?.(stats, context, null);
      const timeout = setTimeout(() => request.abort(), Math.min(config.loadPolicy.maxLoadTimeMs, 15_000));
      const active = () => this.request === request && !request.signal.aborted && current();
      try {
        const response = await fetch(context.url, {
          signal: request.signal, mode: "cors", cache: "no-store", redirect: "error", credentials: "omit", referrerPolicy: "no-referrer",
        });
        stats.loading.first = performance.now();
        if (!active() || response.redirected || response.url !== context.url) throw Error();
        const policy = wallHeaders(response.headers);
        if (policy.capacity < 4) ceiling(policy.capacity);
        if (!active()) return;
        if (!policy.allowed) return fail("unsupported");
        if (response.status !== 200 || response.headers.has("content-range")) throw Error();
        const bytes = await readCappedBytes(response, fragment ? segmentBytes : playlistBytes, request.signal);
        if (!bytes?.length || !active()) throw Error();
        stats.loading.end = performance.now();
        stats.total = stats.loaded = bytes.length;
        const data = fragment ? bytes.buffer as ArrayBuffer : new TextDecoder("utf-8", { fatal: true }).decode(bytes);
        if (typeof data === "string" && !window.accept(context.url, data)) return fail("unsupported");
        callbacks.onProgress?.(stats, context, data, response);
        if (active()) {
          this.request = undefined;
          callbacks.onSuccess({ url: context.url, data, code: 200 }, stats, context, response);
        }
      } catch {
        if (this.request === request && current()) fail("network");
      } finally {
        clearTimeout(timeout);
        signal.removeEventListener("abort", cancel);
        if (this.request === request) request.abort();
        this.request = undefined;
        this.cancelled = undefined;
      }
    }
  };
}

export function mountWallMedia(decoder: Decoder, video: HTMLVideoElement, url: URL, signal: AbortSignal,
  current: () => boolean, fail: (reason: Failure) => void, ceiling: (cap: number) => void) {
  const Hls = decoder.default;
  const player = new Hls({
    loader: liveLoader(decoder.LoadStats, url, signal, current, fail, ceiling), emeEnabled: false, enableSoftwareAES: false,
    enableInterstitialPlayback: false, lowLatencyMode: false, capLevelToPlayerSize: true, enableWebVTT: false,
    maxBufferLength: 12, maxMaxBufferLength: 24, maxBufferSize: 12_000_000, backBufferLength: 5,
  });
  signal.addEventListener("abort", () => player.destroy(), { once: true });
  player.on(Hls.Events.MEDIA_ATTACHED, () => {
    if (current()) void video.play().catch(() => fail("blocked"));
  });
  player.on(Hls.Events.KEY_LOADING, () => fail("unsupported"));
  player.on(Hls.Events.LEVEL_LOADED, (_, { details }) => {
    if (!details.live || details.encryptedFragments.length) fail("unsupported");
  });
  player.on(Hls.Events.ERROR, (_, data) => {
    if (data.fatal) fail(data.type === "mediaError" ? "decoder" : "network");
  });
  player.loadSource(url.href);
  if (current()) player.attachMedia(video);
}
