import { networkUse, watchNetworkUse } from "./networkUse";
import { preloadDue } from "./nextEpisodeTiming";

/** Episode and source identity are private to one play. Never persist a resolved media address. */
export interface EpisodeVideoOffer {
  episodeId: string;
  row: object;
  url: string;
  /** Cheap per-clock invalidation without ranking the source list again. */
  retained: () => boolean;
  current: () => boolean;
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
  retire: (adopted: boolean) => void;
}

/** One detached, never-played element. The browser controls how much it will buffer. */
export class PreparedEpisodeVideo {
  private pending?: object;
  private staged?: Staged;
  private offNetwork?: () => void;
  private asked = false;
  private retried = false;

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
      if (!this.staged.offer.retained()) this.cancel();
      return;
    }
    if (this.pending || this.retried ||
        (this.asked && source.duration - source.currentTime > 100)) return;
    const request = {};
    try {
      if (!hasHeadroom(source) || !allowed() || networkUse().saving) return;
      this.offNetwork = watchNetworkUse(use => { if (use.saving) this.cancel(); });
      this.retried = this.asked;
      this.asked = true;
      this.pending = request;
      const offer = await read();
      if (!offer || this.pending !== request || !hasHeadroom(source) || networkUse().saving || !allowed() || !offer.current()) return;
      const address = new URL(offer.url);
      if (address.protocol !== "https:" || address.username || address.password ||
          /\.(?:m3u8?|mpd|torrent)(?:$|\/)/i.test(address.pathname)) return;
      const video = document.createElement("video");
      video.playsInline = true;
      video.autoplay = false;
      video.preload = "auto";
      const reject = () => retire(false);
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
        this.offNetwork?.();
        this.offNetwork = undefined;
        window.clearTimeout(timer);
        for (const event of events) video.removeEventListener(event, reject);
        source.removeEventListener("waiting", reject);
        document.removeEventListener("visibilitychange", changed);
        window.removeEventListener("offline", reject);
        for (const event of scopeEvents) window.removeEventListener(event, changed);
        connection?.removeEventListener?.("change", changed);
        if (!adopted) {
          video.pause();
          video.removeAttribute("src");
          video.load();
        }
      };
      const events = ["encrypted", "waitingforkey", "webkitneedkey", "error", "playing"];
      const connection = typeof navigator === "undefined" ? undefined : (navigator as Navigator & { connection?: EventTarget }).connection;
      const timer = window.setTimeout(reject, 15 * 60_000);
      this.staged = { offer, video, retire };
      for (const event of events) video.addEventListener(event, reject);
      source.addEventListener("waiting", reject);
      document.addEventListener("visibilitychange", changed);
      window.addEventListener("offline", reject);
      for (const event of scopeEvents) window.addEventListener(event, changed);
      connection?.addEventListener?.("change", changed);
      video.src = offer.url;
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

  take(row: object, episodeId: string, url: string): HTMLVideoElement | undefined {
    const entry = this.staged;
    if (!entry) return;
    const { offer, video } = entry;
    try {
      if (offer.row !== row || offer.episodeId !== episodeId || offer.url !== url ||
          video.getAttribute("src") !== url || video.error || video.mediaKeys || !video.paused ||
          video.ended || video.seeking || video.currentTime !== 0 || !offer.current()) return;
      entry.retire(true);
      return video;
    } catch {
      return;
    } finally {
      entry.retire(false);
    }
  }
}
