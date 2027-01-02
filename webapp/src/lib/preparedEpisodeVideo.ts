import { networkOffline, watchOffline } from "./networkUse";
import { preloadDue } from "./nextEpisodeTiming";

/** Episode and source identity are private to one play. Never persist a resolved media address. */
export interface EpisodeVideoOffer {
  episodeId: string;
  row: object;
  url: string;
  /** Cheap per-clock invalidation without ranking the source list again. */
  retained: () => boolean;
  current: () => boolean;
  /** Recheck a completed next listing against the outgoing file's last good picture. */
  afterFailure?: () => boolean;
}

function hasHeadroom(video: HTMLVideoElement): boolean {
  if (video.paused || video.ended || video.seeking || video.error || video.readyState < 3 ||
      document.visibilityState === "hidden" || !preloadDue(video.currentTime, video.duration)) return false;
  const through = Math.min(video.duration - 0.25, video.currentTime + 12);
  for (let i = 0; i < video.buffered.length; i++) {
    if (video.buffered.start(i) <= video.currentTime && video.buffered.end(i) >= through) return true;
  }
  return false;
}

interface Staged {
  offer: EpisodeVideoOffer;
  video: HTMLVideoElement;
  ready: boolean;
  retire: (adopted: boolean) => void;
}

const openingBytes = 8 * 1024 * 1024;

// A media element follows redirects and can fetch the whole file. Only fetch
// the opening with redirects disabled, letting the browser cache the range if
// supported. Keep the full, seekable URL off the element until actual playback.
async function readOpening(url: string, signal: AbortSignal): Promise<boolean> {
  const reply = await fetch(url, {
    headers: { Range: "bytes=0-" + (openingBytes - 1) },
    signal, redirect: "error", credentials: "omit", referrerPolicy: "no-referrer",
  });
  const reader = reply.body?.getReader();
  if (!reader) return false;
  try {
    if (signal.aborted || reply.status !== 206 || reply.redirected ||
        (reply.url && reply.url !== new URL(url).href)) return false;
    const size = Number(reply.headers.get("Content-Length"));
    const range = reply.headers.get("Content-Range");
    const end = range && /^bytes 0-(\d+)\/(?:\*|\d+)$/i.exec(range);
    if ((range && !end) || size > openingBytes || (end && +end[1] >= openingBytes)) return false;
    let bytes = 0;
    while (!signal.aborted) {
      const { done, value } = await reader.read();
      if (done) return bytes > 0 && (!size || bytes === size) && (!end || bytes === +end[1] + 1);
      bytes += value.byteLength;
      if (bytes > openingBytes) return false;
    }
    return false;
  } finally { void reader.cancel().catch(() => {}); }
}

/** One detached, never-played element, owned by one exact listing. */
export class PreparedEpisodeVideo {
  private pending?: object;
  private staged?: Staged;
  private offNetwork?: () => void;
  private asked = false;
  private retried = false;
  // A pause can interrupt the lookup or outlive a loaded opening. Permit one
  // renewal independently of the original request and its final credits retry.
  private renewal?: "due" | "used";

  private rearm(): void {
    this.renewal ??= "due";
    this.cancel();
  }

  cancel(): void {
    this.pending = undefined;
    this.offNetwork?.();
    this.offNetwork = undefined;
    this.staged?.retire(false);
  }

  async tick(source: HTMLVideoElement, allowed: () => boolean, read: () => Promise<EpisodeVideoOffer | null>): Promise<void> {
    if (!preloadDue(source.currentTime, source.duration)) {
      if (!source.ended) this.cancel();
      return;
    }
    if (this.staged) {
      if (!this.staged.offer.retained()) this.rearm();
      return;
    }
    if (this.pending || (this.renewal !== "due" && (this.retried ||
        this.asked && source.duration - source.currentTime > 100))) return;
    const request = {};
    try {
      if (!hasHeadroom(source) || !allowed() || networkOffline()) return;
      this.offNetwork = watchOffline(() => this.rearm());
      if (this.renewal === "due") this.renewal = "used";
      else {
        this.retried = this.asked;
        this.asked = true;
      }
      this.pending = request;
      const offer = await read();
      if (!offer || this.pending !== request || networkOffline() || !allowed() || !offer.current()) return;
      if (!hasHeadroom(source)) {
        this.rearm();
        return;
      }
      const address = new URL(offer.url);
      if (address.protocol !== "https:" || address.username || address.password ||
          /\.(?:m3u8?|mpd|torrent)(?:$|\/)/i.test(address.pathname)) return;
      const video = document.createElement("video");
      const controller = new AbortController();
      video.playsInline = true;
      video.autoplay = false;
      video.preload = "auto";
      const reject = () => retire(false);
      const interrupted = () => {
        if (this.staged?.video === video) this.rearm();
      };
      const scopeEvents = ["vortx:addons-changed", "vortx:profile-changed", "vortx:account-sync-changed", "storage"];
      const changed = () => {
        if (this.staged?.video !== video) return;
        try {
          if (document.visibilityState === "hidden" || !allowed() || !offer.current()) reject();
        } catch { reject(); }
      };
      const retire = (adopted: boolean) => {
        if (this.staged?.video !== video) return;
        this.staged = undefined;
        if (this.pending === request) this.pending = undefined;
        this.offNetwork?.();
        this.offNetwork = undefined;
        window.clearTimeout(timer);
        window.clearTimeout(deadline);
        controller.abort();
        for (const event of events) video.removeEventListener(event, reject);
        source.removeEventListener("waiting", interrupted);
        document.removeEventListener("visibilitychange", changed);
        for (const event of scopeEvents) window.removeEventListener(event, changed);
        if (!adopted) {
          video.pause();
          video.removeAttribute("src");
          video.load();
        }
      };
      const events = ["encrypted", "waitingforkey", "webkitneedkey", "error", "playing"];
      const timer = window.setTimeout(interrupted, 15 * 60_000);
      const deadline = window.setTimeout(reject, 30_000);
      const staged: Staged = this.staged = { offer, video, retire, ready: false };
      for (const event of events) video.addEventListener(event, reject);
      source.addEventListener("waiting", interrupted);
      document.addEventListener("visibilitychange", changed);
      for (const event of scopeEvents) window.addEventListener(event, changed);
      this.retried = true;
      const ready = await readOpening(offer.url, controller.signal);
      if (this.staged !== staged) return;
      window.clearTimeout(deadline);
      if (!ready || networkOffline() || !allowed() || !offer.current()) return reject();
      staged.ready = true;
    } catch {
      // Declined or failed speculation cannot fail the current session or the next ordinary play.
      if (this.pending === request) this.cancel();
    } finally {
      if (this.pending === request) {
        this.pending = undefined;
        if (!this.staged) this.cancel();
      }
    }
  }

  /** Observe only a successful bounded range read. This never starts or adopts media. */
  readyAfterFailure(): boolean {
    const entry = this.staged;
    if (!entry?.ready || networkOffline()) return false;
    const { video, offer } = entry;
    try {
      return !video.getAttribute("src") && !video.srcObject && !video.error && !video.mediaKeys && video.paused &&
        !video.ended && !video.seeking && video.currentTime === 0 && offer.afterFailure?.() === true;
    } catch { return false; }
  }

  take(row: object, episodeId: string, url: string): HTMLVideoElement | undefined {
    const entry = this.staged;
    if (!entry) return;
    const { offer, video } = entry;
    try {
      if (!entry.ready || networkOffline() || offer.row !== row || offer.episodeId !== episodeId || offer.url !== url ||
          video.getAttribute("src") || video.error || video.mediaKeys || !video.paused ||
          video.ended || video.seeking || video.currentTime !== 0 || !offer.current()) return;
      entry.retire(true);
      video.src = url;
      return video;
    } catch {
      return;
    } finally {
      entry.retire(false);
    }
  }
}
