import type Hls from "hls.js";
import type { LevelAttributes, ManifestLoadedData } from "hls.js";

// hls.js can collapse repeated attributes and redundant renditions. Inspect the response already
// received by the default XHR loader as well as the parsed view. Never request or decode it again.
function clearDeclarations(text: string) {
  if (!text || text.length > 2_000_000 || !text.startsWith("#EXTM3U")) return false;
  const rest = text.replace(/[,:](?:HDCP-LEVEL=NONE|VIDEO-RANGE=SDR)(?=,|\r?$)/gm, "");
  return !/HDCP-LEVEL|VIDEO-RANGE|SUPPLEMENTAL-CODECS|ALLOWED-CPC|#EXT-X-(?:SESSION-)?KEY:/i.test(rest);
}

function clearAttributes(attrs: LevelAttributes) {
  if (!attrs || ("HDCP-LEVEL" in attrs && attrs["HDCP-LEVEL"] !== "NONE") ||
      ("VIDEO-RANGE" in attrs && attrs["VIDEO-RANGE"] !== "SDR") ||
      "SUPPLEMENTAL-CODECS" in attrs || "ALLOWED-CPC" in attrs) return false;
  return !Object.keys(attrs).some(key =>
    /^(?:HDCP-LEVEL|VIDEO-RANGE|SUPPLEMENTAL-CODECS|ALLOWED-CPC)$/i.test(key) && key !== key.toUpperCase());
}

export function clearAnimationManifest(data: ManifestLoadedData): boolean {
  try {
    const request = data.networkDetails;
    return data.sessionKeys === null && data.url.startsWith("https://") &&
      !!request && "responseText" in request && clearDeclarations(request.responseText) &&
      data.levels.length > 0 && data.levels.length <= 256 && data.iframeVariants.length <= 256 &&
      data.levels.every(l => clearAttributes(l.attrs)) && data.iframeVariants.every(l => clearAttributes(l.attrs));
  } catch { return false; }
}

/** A user-initiated still may use a live window. Require the actual attached rendition
 *  and its already loaded declarations. Native playlists have no equivalent proof. */
export function clearFrameRendition(stream: Hls, video: HTMLVideoElement): boolean {
  const level = stream.levels[stream.currentLevel];
  const details = level?.details;
  return stream.media === video && stream.config.emeEnabled === false &&
    video.src.startsWith("blob:" + location.origin + "/") && !!details && details === stream.latestLevelDetails &&
    clearAttributes(level.attrs) && !details.playlistParsingError && clearDeclarations(details.m3u8) &&
    details.encryptedFragments.length === 0 && details.fragments.length > 0 && details.fragments.length <= 8192 &&
    details.fragments.every(f => f.encrypted === false && !f.levelkeys && !f.initSegment?.encrypted && !f.initSegment?.levelkeys);
}

// Interpolate in the source texel grid. On strong horizontal or vertical contrast, narrow the
// blend across that axis. Flat colours keep ordinary bilinear weights, with no overshoot or halo.
const vertex = `#version 300 es
out vec2 uv;
void main() {
  vec2 p = vec2(gl_VertexID == 1 ? 2.0 : 0.0, gl_VertexID == 2 ? 2.0 : 0.0);
  uv = vec2(p.x, 1.0 - p.y);
  gl_Position = vec4(2.0 * p - 1.0, 0.0, 1.0);
}`;
const fragment = `#version 300 es
precision highp float;
precision highp int;
uniform highp sampler2D picture;
in vec2 uv;
out vec4 colour;
float contrast(vec3 a, vec3 b) { return dot(abs(a - b), vec3(0.2126, 0.7152, 0.0722)); }
void main() {
  ivec2 size = textureSize(picture, 0);
  vec2 p = clamp(uv * vec2(size) - 0.5, vec2(0.0), vec2(size - 1));
  ivec2 lo = ivec2(p), hi = min(lo + 1, size - 1);
  vec3 a = texelFetch(picture, lo, 0).rgb;
  vec3 b = texelFetch(picture, ivec2(hi.x, lo.y), 0).rgb;
  vec3 c = texelFetch(picture, ivec2(lo.x, hi.y), 0).rgb;
  vec3 d = texelFetch(picture, hi, 0).rgb;
  vec2 edge = vec2(max(contrast(a,b), contrast(c,d)), max(contrast(a,c), contrast(b,d)));
  vec2 t = fract(p);
  vec2 w = mix(t, smoothstep(0.12, 0.88, t), 0.7 * smoothstep(0.12, 0.5, edge));
  colour = vec4(mix(mix(a,b,w.x), mix(c,d,w.x), w.y), 1.0);
}`;

function drawPicture(gl: WebGL2RenderingContext, video: HTMLVideoElement) {
  const program = gl.createProgram();
  const texture = gl.createTexture();
  if (!program || !texture) throw Error();
  for (const [kind, code] of [[gl.VERTEX_SHADER, vertex], [gl.FRAGMENT_SHADER, fragment]] as const) {
    const shader = gl.createShader(kind);
    if (!shader) throw Error();
    gl.shaderSource(shader, code);
    gl.compileShader(shader);
    if (!gl.getShaderParameter(shader, gl.COMPILE_STATUS)) throw Error();
    gl.attachShader(program, shader);
    gl.deleteShader(shader);
  }
  gl.linkProgram(program);
  if (!gl.getProgramParameter(program, gl.LINK_STATUS)) throw Error();
  gl.useProgram(program);
  gl.bindTexture(gl.TEXTURE_2D, texture);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST);
  gl.texStorage2D(gl.TEXTURE_2D, 1, gl.RGBA8, video.videoWidth, video.videoHeight);
  return () => {
    gl.texSubImage2D(gl.TEXTURE_2D, 0, 0, 0, gl.RGBA, gl.UNSIGNED_BYTE, video);
    gl.drawArrays(gl.TRIANGLES, 0, 3);
    if (gl.isContextLost() || gl.getError() !== gl.NO_ERROR) throw Error();
  };
}

/** The video remains the player. An optional, non-interactive surface covers only its picture,
 *  for this exact clear HLS rendition. No frame loop or graphics context until a viewer opts in. */
export function animationScale(host: HTMLElement, video: HTMLVideoElement, source: () => Hls | null,
  changed: (notice: string) => void) {
  let release: (() => void) | undefined;
  let retired = false;

  function picture() {
    if (retired || !window.WebGL2RenderingContext || !video.requestVideoFrameCallback ||
        !video.cancelVideoFrameCallback || !video.getVideoPlaybackQuality || !video.isConnected ||
        !host.contains(video) || document.hidden || video.paused || video.ended || video.error || video.seeking ||
        video.readyState < 2 || video.playbackRate !== 1 || !Number.isFinite(video.duration) || video.duration <= 0 ||
        video.mediaKeys !== null || video.srcObject !== null || document.pictureInPictureElement !== null ||
        document.fullscreenElement === video ||
        (video.remote && video.remote.state !== "disconnected") || Array.from(video.textTracks).some(t => t.mode === "showing") ||
        !location.origin.startsWith("https://") || !video.currentSrc.startsWith("blob:" + location.origin + "/") ||
        video.src !== video.currentSrc || video.clientWidth !== host.clientWidth || video.clientHeight !== host.clientHeight) return;
    const style = window.getComputedStyle(video);
    if (style.objectFit !== "contain" || style.objectPosition !== "50% 50%") return;
    const stream = source();
    if (!stream || stream.media !== video || stream.config.emeEnabled !== false ||
        (stream.levels.length !== 1 && (stream.autoLevelEnabled || stream.nextLoadLevel !== stream.currentLevel))) return;
    const level = stream.levels[stream.currentLevel];
    const details = level?.details;
    if (!details || !clearAttributes(level.attrs) || details !== stream.latestLevelDetails || details.live !== false || details.encryptedFragments.length ||
        level.videoRange !== "SDR" || !/^avc1\.(42|4d|64)/i.test(level.videoCodec ?? "") || level.frameRate > 32 ||
        level.width !== video.videoWidth || level.height !== video.videoHeight ||
        level.width > 1280 || level.height > 720 || level.width < 160 || level.height < 90) return;
    const ratio = Math.min(window.devicePixelRatio, 2) *
      Math.min(video.clientWidth / level.width, video.clientHeight / level.height);
    const scale = [2, 1.5, 1.25].find(n => n <= ratio && level.width * n <= 1920 && level.height * n <= 1080 &&
      Number.isInteger(level.width * n) && Number.isInteger(level.height * n));
    if (scale) return { stream, level, details, scale, src: video.currentSrc };
  }
  function eligible() {
    try {
      const input = picture();
      if (!input) return;
      const d = input.details;
      // Check the whole finite playlist at selection. Any key, including one on a later segment, rules it out.
      if (input.stream.levels.length > 256 || !input.stream.levels.every(l => !l.supplemental &&
          clearAttributes(l.attrs) && l._attrs.length > 0 && l._attrs.length <= 256 && l._attrs.every(clearAttributes)) ||
          d.playlistParsingError || !d.fragments.length || d.fragments.length > 8192 ||
          !clearDeclarations(d.m3u8) || !d.m3u8.includes("#EXT-X-ENDLIST") ||
          d.fragments.some(f => f.encrypted !== false || f.levelkeys || f.initSegment?.encrypted)) return;
      return input;
    } catch { return; }
  }
  function stop() { release?.(); }
  function reset() {
    if (!release) return;
    stop();
    changed("Animation upscaling off. Original picture restored.");
  }
  function retire() {
    if (retired) return;
    retired = true;
    if (release) reset();
    else changed("");
  }
  const interruption = ["pause", "seeking", "waiting", "ended", "error", "emptied", "resize", "ratechange", "enterpictureinpicture"];
  const protectedMedia = ["encrypted", "waitingforkey", "webkitneedkey"];
  for (const event of protectedMedia) video.addEventListener(event, retire);
  function toggle() {
    if (release) return stop();
    const input = eligible();
    if (!input) return;
    const canvas = document.createElement("canvas");
    canvas.width = input.level.width * input.scale;
    canvas.height = input.level.height * input.scale;
    canvas.className = "pl-animation-scale";
    canvas.setAttribute("aria-hidden", "true");
    let loss: WEBGL_lose_context | null = null;
    let callback = 0, watchdog = 0;
    const cleanup = () => {
      release = undefined;
      canvas.remove();
      if (callback) video.cancelVideoFrameCallback(callback);
      window.clearTimeout(watchdog);
      for (const event of interruption) video.removeEventListener(event, reset);
      video.textTracks.removeEventListener?.("change", reset);
      video.remote?.removeEventListener?.("connecting", reset);
      window.removeEventListener("resize", reset);
      document.removeEventListener("visibilitychange", reset);
      document.removeEventListener("fullscreenchange", reset);
      canvas.removeEventListener("webglcontextlost", retire);
      loss?.loseContext();
    };
    release = cleanup;
    try {
      const gl = canvas.getContext("webgl2", { alpha:false, antialias:false, depth:false, preserveDrawingBuffer:false,
        failIfMajorPerformanceCaveat:true, powerPreference:"low-power" });
      if (!gl) return retire();
      loss = gl.getExtension("WEBGL_lose_context");
      if (!loss) return retire();
      const draw = drawPicture(gl, video);
      const start = video.getVideoPlaybackQuality();
      let previous = 0, missed = 0, slow = 0, count = 0;
      const begin = performance.now();
      const queue = () => {
        window.clearTimeout(watchdog);
        watchdog = window.setTimeout(reset, 300);
        callback = video.requestVideoFrameCallback(frame);
      };
      const frame: VideoFrameRequestCallback = (now, meta) => {
        if (release !== cleanup) return;
        try {
          const before = performance.now();
          const current = picture();
          if (!current || current.stream !== input.stream || current.details !== input.details ||
              current.level !== input.level || current.scale !== input.scale || current.src !== input.src ||
              meta.width !== input.level.width || meta.height !== input.level.height ||
              Math.abs(video.currentTime - meta.mediaTime) > 0.2) return reset();
          const quality = video.getVideoPlaybackQuality();
          const dropped = quality.droppedVideoFrames - start.droppedVideoFrames;
          if (previous) missed += Math.max(0, meta.presentedFrames - previous - 1);
          previous = meta.presentedFrames;
          count++;
          if ((dropped >= 3 && dropped * 20 > quality.totalVideoFrames - start.totalVideoFrames) ||
              (missed >= 3 && missed * 20 > count) || (count > 32 && count * 1000 > 34 * (now - begin))) return retire();
          draw();
          if (performance.now() - before > 10 && ++slow >= 3) return retire();
          if (!canvas.isConnected) host.appendChild(canvas);
          queue();
        } catch { retire(); }
      };
      for (const event of interruption) video.addEventListener(event, reset);
      video.textTracks.addEventListener?.("change", reset);
      video.remote?.addEventListener?.("connecting", reset);
      window.addEventListener("resize", reset);
      document.addEventListener("visibilitychange", reset);
      document.addEventListener("fullscreenchange", reset);
      canvas.addEventListener("webglcontextlost", retire);
      queue();
    } catch { retire(); }
  }

  return {
    available: () => !!eligible(), active: () => !!release, toggle, stop, retire,
    dispose() {
      retired = true;
      stop();
      for (const event of protectedMedia) video.removeEventListener(event, retire);
    },
  };
}
