import { inputSpeed, megabytes, meterHistory, timeRange } from "./playbackMeters";
import { bitrate, channels, dimensions, frameRate, measured, seconds, type InfoRows } from "./playbackInfo";

function fields(value: unknown): Record<string, unknown> {
  return value && typeof value === "object" && !Array.isArray(value) ? value as Record<string, unknown> : {};
}

function allowed(value: unknown, tokens: string): string | undefined {
  if (typeof value === "string" && tokens.split(" ").includes(value)) return value;
}

function range(gamma: unknown): string | undefined {
  switch (gamma) {
    case "pq": case "st2084": case "smpte2084": return "HDR (PQ)";
    case "hlg": return "HDR (HLG)";
    case "bt.1886": case "bt.709": case "srgb": case "gamma2.2": case "gamma2.4": return "SDR · " + gamma;
  }
}

const layoutChannels = new Map([
  ["mono", 1], ["stereo", 2], ["2.1", 3], ["3.0", 3], ["4.0", 4], ["4.1", 5],
  ["5.0", 5], ["5.0(side)", 5], ["5.1", 6], ["5.1(side)", 6], ["6.1", 7], ["7.1", 8], ["7.1(wide)", 8],
]);

// Encoded frames also have a channel map and sample rate. Those describe the
// transport carrier, so only a known PCM sample format may supply speaker facts.
const pcmFormat = (value: unknown) => allowed(value, "u8 u8p s16 s16p s32 s32p s64 s64p float floatp double doublep");
const carrier = (value: unknown) => allowed(value, "spdif-ac3 spdif-eac3 spdif-dts spdif-dts-hd spdif-truehd")?.toUpperCase();

function pcmDetails(audio: Record<string, unknown>) {
  if (!pcmFormat(audio.format)) return;
  const count = channels(audio["channel-count"]);
  const name = typeof audio.channels === "string" ? audio.channels : "";
  const speakers = layoutChannels.get(name);
  const layout = speakers && (!count || speakers === audio["channel-count"]) ? name : undefined;
  const rate = measured(audio.samplerate, 1536000, 1000) ? audio.samplerate / 1000 + " kHz" : undefined;
  return [count, layout, rate].filter(Boolean).join(" · ");
}

function count(n: unknown) {
  if (measured(n, Number.MAX_SAFE_INTEGER) && Number.isInteger(n)) return String(n);
}

function decoderName(sample: Record<string, unknown>) {
  return allowed(sample["hwdec-current"],
    "no videotoolbox videotoolbox-copy vaapi vaapi-copy vdpau vdpau-copy nvdec nvdec-copy cuda cuda-copy d3d11va d3d11va-copy dxva2 dxva2-copy vulkan vulkan-copy drm drm-copy");
}

export function decoderCategory(details: unknown) {
  const sample = fields(details);
  const video = fields(sample["video-params"]);
  const decoder = dimensions(video.w, video.h) && decoderName(sample);
  return decoder === "no" ? "Software" : decoder ? "Hardware" : undefined;
}

export function nativeInfoReader() {
  let history = meterHistory(), route: string | undefined;
  return (details?: unknown, paused = false): InfoRows => {
    const sample = fields(details);
    const audio = allowed(sample["current-ao"], "coreaudio coreaudio_exclusive avfoundation audiounit alsa pipewire pulse jack wasapi sdl openal oss null");
    const video = allowed(sample["current-vo"], "gpu gpu-next libmpv opengl vulkan drm x11 wayland dmabuf-wayland xv direct3d null");
    const key = [audio, video, decoderName(sample), paused].join("/");
    if (!details || key !== route) history = meterHistory();
    route = details ? key : undefined;
    return nativeInfo(sample, audio, video, history);
  };
}

function nativeInfo(sample: Record<string, unknown>, ao: string | undefined, vo: string | undefined,
  history: ReturnType<typeof meterHistory>): InfoRows {
  const video = fields(sample["video-params"]);
  const output = fields(sample["video-out-params"]);
  const size = dimensions(video.w, video.h);
  const container = allowed(sample["file-format"], "matroska matroska,webm mkv webm mov,mp4,m4a,3gp,3g2,mj2 mov mp4 mpegts mpeg avi ogg flac mp3");
  const codec = allowed(sample["video-format"], "av1 h264 hevc h265 vp8 vp9 mpeg1video mpeg2video mpeg4 vc1 prores theora");
  const decoder = size && decoderName(sample);
  const audio = allowed(sample["audio-codec-name"], "aac aac_latm ac3 eac3 truehd dts flac opus mp3 mp2 vorbis alac pcm_s16le pcm_s24le pcm_s32le pcm_f32le");
  const input = fields(sample["audio-params"]);
  const opened = fields(sample["audio-out-params"]);
  const format = pcmFormat(opened.format);
  const active = ao && ao !== "null" && channels(opened["channel-count"]) && measured(opened.samplerate, 1536000, 1000);
  const refresh = sample["display-fps"];
  const cache = fields(sample["demuxer-cache-state"]);
  const ahead = sample["demuxer-cache-duration"];
  const speed = cache["raw-input-rate"] ?? sample["cache-speed"];
  const offset = sample.avsync;
  const drops = sample["frame-drop-count"];
  const recent = history(performance.now(), {
    ahead: measured(ahead, 604800) ? ahead : undefined,
    dropped: measured(drops, Number.MAX_SAFE_INTEGER) && Number.isInteger(drops) ? drops : undefined,
    input: measured(speed, 1e11) ? speed : undefined,
  });
  return [
    ["Playback", [
      ["Player", "mpv"],
      ["Container", container === "matroska,webm" ? "Matroska / WebM" : container?.startsWith("mov,") ? "MOV / MP4 family" : container?.toUpperCase()],
      ["Buffered ahead", seconds(ahead)],
      ["Cached range", timeRange(cache.start, cache.end)],
      ["Forward cache", megabytes(cache["fw-bytes"])],
      ["Player input", inputSpeed(speed)],
    ]],
    ["Recent history · up to 30 s", recent],
    ["Video input", [
      ["Codec", codec === "h264" ? "H.264" : codec?.toUpperCase()],
      ["Resolution", size],
      ["Frame rate", frameRate(sample["container-fps"])],
      ["Dynamic range", range(video.gamma)],
      ["Primaries", allowed(video.primaries, "bt.709 bt.2020 bt.601-525 bt.601-625 display-p3 dci-p3")],
      ["Decoder", decoder === "no" ? "Software" : decoder ? "Hardware · " + decoder : undefined],
      ["Video bitrate", bitrate(sample["video-bitrate"])],
      ["Decoder drops", count(sample["decoder-frame-drop-count"])],
    ]],
    ["Video output", [
      ["Renderer", vo],
      ["Filter output", dimensions(output.w, output.h)],
      ["Filter range", range(output.gamma)],
      ["Display refresh", measured(refresh, 1000, 1) ? Number(refresh.toFixed(2)) + " Hz" : undefined],
      ["Estimated filter rate", frameRate(sample["estimated-vf-fps"])],
      ["Dropped frames", count(drops)],
      ["Delayed frames", count(sample["vo-delayed-frame-count"])],
      ["Mistimed frames", count(sample["mistimed-frame-count"])],
      ["A/V offset", measured(offset, 60, -60) ? Math.round(offset * 1000) + " ms" : undefined],
    ]],
    ["Audio input", [
      ["Codec", audio === "truehd" ? "TrueHD" : audio === "eac3" ? "E-AC-3" : audio?.toUpperCase()],
      ["Decoded audio", pcmDetails(input)],
      ["Input carrier", carrier(input.format)],
      ["Audio bitrate", bitrate(sample["audio-bitrate"])],
    ]],
    ["Audio output", [
      ["Driver", ao === "null" ? "Null (silent)" : ao],
      ["Opened audio", active ? pcmDetails(opened) : undefined],
      ["Sample format", active && format ? "PCM · " + format : undefined],
      ["Output carrier", active ? carrier(opened.format) : undefined],
      ["Playback path", active && carrier(opened.format) ? "Encoded stream for a receiver" +
        (ao === "coreaudio_exclusive" ? " · exclusive output" : "") + " · hardware decoding unconfirmed" :
        active && format ? (ao === "coreaudio_exclusive" ? "Decoded PCM · exclusive output" : "Decoded PCM at player output") : undefined],
    ]],
  ];
}
