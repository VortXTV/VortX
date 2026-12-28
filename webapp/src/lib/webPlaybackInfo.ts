import type Hls from "hls.js";
import type { Fragment, TrackSet } from "hls.js";
import { bitrate, channels, dimensions, frameRate, measured, seconds, type InfoRows } from "./playbackInfo";

type Parsed = { video?: string; audio?: string; channels?: string; container?: string };
type Playing = Parsed & { start: number; end: number; level: number; rate?: string; range?: string };

function parsed(tracks: TrackSet): Parsed {
  const av = tracks.audiovideo;
  const tokens = [tracks.video?.codec, tracks.audio?.codec, av?.codec].flatMap(codec =>
    typeof codec === "string" ? codec.split(",").map(token => token.trim().split(".")[0].toLowerCase()) : []);
  const result: Parsed = {};
  for (const token of tokens) {
    switch (token) {
      case "avc1": case "avc3": result.video = "H.264"; break;
      case "hev1": case "hvc1": case "dvh1": case "dvhe": result.video = "HEVC"; break;
      case "av01": result.video = "AV1"; break;
      case "vp09": result.video = "VP9"; break;
      case "vp08": result.video = "VP8"; break;
      case "mp4a":
        if ([tracks.audio?.codec, av?.codec].some(c => /(?:^|,\s*)mp4a\.40\.(?:2|5|29)(?:,|$)/i.test(c ?? ""))) result.audio = "AAC";
        break;
      case "ec-3": result.audio = "E-AC-3"; break;
      case "ac-3": result.audio = "AC-3"; break;
      case "opus": result.audio = "Opus"; break;
      case "flac": result.audio = "FLAC"; break;
      case "mp3": result.audio = "MP3"; break;
    }
  }
  if ((tracks.video ?? av)?.container === "video/mp4") result.container = "MP4";
  result.channels = channels(tracks.audio?.metadata?.channelCount);
  return result;
}

/** Parsing happens ahead of playback. Bind parsed tracks to a buffered fragment, then use only
 *  the one the player actually entered. The negotiated MSE container can differ from the file. */
export function observeHlsInfo(hls: Hls) {
  const events = (hls.constructor as typeof Hls).Events;
  if (!events?.FRAG_PARSING_INIT_SEGMENT || !hls.off) return;
  const init = new Map<string, Parsed>();
  let fragments = new WeakMap<Fragment, Parsed>();
  let playing: Playing | undefined;
  let audio: Playing[] = [];
  const key = (frag: Fragment) => [frag.type, frag.level, frag.cc].join("/");
  const onInit = (_: unknown, data: unknown) => {
    // The public event type is empty. Read only the parsed fields hls.js supplies with this event.
    const { frag, tracks } = data as { frag?: Fragment; tracks?: TrackSet };
    if (!frag || !tracks) return;
    if (init.size >= 32) init.clear();
    init.set(key(frag), parsed(tracks));
  };
  const interval = (frag: Fragment, tracks: Parsed): Playing => ({
    ...tracks, start: frag.start, end: frag.start + frag.duration, level: frag.level,
  });
  const buffered = (_: unknown, { frag }: { frag: Fragment }) => {
    if (frag.type === "subtitle") return;
    const tracks = init.get(key(frag.initSegment || frag));
    if (!tracks) return;
    if (frag.type === "audio") {
      audio.push(interval(frag, tracks));
      if (audio.length > 32) audio.shift();
    } else fragments.set(frag, tracks);
  };
  const changed = (_: unknown, { frag }: { frag: Fragment }) => {
    playing = interval(frag, fragments.get(frag) ?? {});
    const bytes = frag.stats?.loaded;
    if (bytes && bytes === frag.stats.total && frag.duration > 0) playing.rate = bitrate(bytes * 8 / frag.duration);
    const range = hls.levels[frag.level]?.attrs?.["VIDEO-RANGE"];
    if (range === "PQ" || range === "HLG" || range === "SDR") playing.range = range;
  };
  const switching = () => {
    // A newly selected audio group can reuse a numeric level and discontinuity counter.
    for (const id of init.keys()) if (id.startsWith("audio/")) init.delete(id);
    audio = [];
    if (playing) { playing.audio = undefined; playing.channels = undefined; }
  };
  const clear = () => {
    init.clear();
    fragments = new WeakMap();
    playing = undefined;
    audio = [];
  };
  hls.on(events.FRAG_PARSING_INIT_SEGMENT, onInit);
  hls.on(events.FRAG_BUFFERED, buffered);
  hls.on(events.FRAG_CHANGED, changed);
  hls.on(events.AUDIO_TRACK_SWITCHING, switching);
  hls.on(events.MEDIA_DETACHING, clear);
  return {
    current(video: HTMLVideoElement): Playing | undefined {
      const at = (f: Playing) => video.currentTime >= f.start && video.currentTime < f.end;
      if (hls.media !== video || !playing || !at(playing) || hls.currentLevel !== playing.level) return;
      const track = hls.audioTracks?.[hls.audioTrack];
      if (!track?.url) return playing;
      const active = audio.find(f => f.level === hls.audioTrack && at(f));
      return { ...playing, audio: active?.audio, channels: active?.channels };
    },
    dispose() {
      hls.off(events.FRAG_PARSING_INIT_SEGMENT, onInit);
      hls.off(events.FRAG_BUFFERED, buffered);
      hls.off(events.FRAG_CHANGED, changed);
      hls.off(events.AUDIO_TRACK_SWITCHING, switching);
      hls.off(events.MEDIA_DETACHING, clear);
      clear();
    },
  };
}

function buffered(video: HTMLVideoElement) {
  try {
    const time = video.currentTime;
    const ranges = video.buffered;
    for (let i = 0; i < ranges.length; i++) {
      if (ranges.start(i) <= time && time <= ranges.end(i)) return seconds(ranges.end(i) - time);
    }
  } catch { /* A live window can move during a read. */ }
}

type BrowserVideo = HTMLVideoElement & {
  webkitCurrentPlaybackTargetIsWireless?: boolean;
  webkitDecodedFrameCount?: number;
  webkitDroppedFrameCount?: number;
  webkitVideoDecodedByteCount?: number;
  webkitAudioDecodedByteCount?: number;
};

export function outputRoute(video: BrowserVideo): "Remote playback" | "Selected device" | "System default" | undefined {
  try {
    if (video.remote?.state === "connected" || video.webkitCurrentPlaybackTargetIsWireless) return "Remote playback";
    if (typeof video.sinkId === "string") return video.sinkId ? "Selected device" : "System default";
  } catch { /* No route exposed. */ }
}

export function webFrameCounts(video: BrowserVideo) {
  try {
    const q = video.getVideoPlaybackQuality?.();
    const total = q?.totalVideoFrames ?? video.webkitDecodedFrameCount;
    const dropped = q?.droppedVideoFrames ?? video.webkitDroppedFrameCount;
    if (measured(total, Number.MAX_SAFE_INTEGER, 1) && measured(dropped, total) &&
        Number.isInteger(total) && Number.isInteger(dropped)) return { total, dropped };
  } catch { /* Optional on TV engines. */ }
}

/** A new baseline per opening. Compare media time, not download bandwidth or playback speed. */
export function webInfoReader(video: BrowserVideo, hls: Hls | null, info: ReturnType<typeof observeHlsInfo>) {
  let previous: { time: number; frames?: number; video?: number; audio?: number; wall: number; speed: number } | undefined;
  return (): InfoRows => {
    const ready = video.readyState >= 2 && !video.error && !video.seeking;
    const q = ready ? webFrameCounts(video) : undefined;
    const stream = ready ? info?.current(video) : undefined;
    const now = { time: video.currentTime, frames: q?.total, video: video.webkitVideoDecodedByteCount,
      audio: video.webkitAudioDecodedByteCount, wall: performance.now(), speed: video.playbackRate };
    const last = previous;
    previous = ready && !video.paused && !video.ended ? now : undefined;
    const rate = (key: "frames" | "video" | "audio") => {
      if (!last || !previous || last.speed !== now.speed) return;
      const duration = now.time - last.time, elapsed = (now.wall - last.wall) * now.speed / 1000;
      const from = last[key], to = now[key];
      if (!measured(duration, 5, 0.35) || Math.abs(duration - elapsed) > 0.25 ||
          !measured(from, Number.MAX_SAFE_INTEGER) || !measured(to, Number.MAX_SAFE_INTEGER, from)) return;
      return key === "frames" ? frameRate(Math.round((to - from) / duration * 10) / 10) : bitrate((to - from) * 8 / duration);
    };
    return [
      ["Playback", [
        ["Player", hls?.media === video ? "HTML video · HLS.js" : "HTML video"],
        ["Buffered ahead", ready ? buffered(video) : undefined],
        ["Speed", measured(video.playbackRate, 16, 0.01) ? video.playbackRate + "×" : undefined],
      ]],
      ["Video", [
        ["Intrinsic size", ready ? dimensions(video.videoWidth, video.videoHeight) : undefined],
        ["Estimated frame rate", rate("frames")],
        ["Estimated video bitrate", rate("video")],
        ["Dropped frames", q ? q.dropped + " of " + q.total : undefined],
      ]],
      ["Playing HLS segment", [
        ["Video buffer", stream?.container], ["Video codec", stream?.video], ["Signalled range", stream?.range],
        ["Audio codec", stream?.audio], ["Audio channels", stream?.channels], ["Segment bitrate", stream?.rate],
      ]],
      ["Audio", [["Estimated audio bitrate", rate("audio")]]],
      ["Output", [
        ["Audio route", outputRoute(video)],
        ["Playback path", outputRoute(video) === "Remote playback" ? "Remote output · receiver decoding unknown" :
          "Browser controls audio · output format unknown"],
        ["Player volume", video.muted ? "Muted" : measured(video.volume, 1) ? Math.round(video.volume * 100) + "%" : undefined],
        ["Picture in picture", document.pictureInPictureElement === video ? "Active" : undefined],
      ]],
    ];
  };
}
