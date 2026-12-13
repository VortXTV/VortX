import test from "node:test";
import assert from "node:assert/strict";
import { createFakeDom, FakeEvent } from "./fixtures/fakeDom.mjs";
import { animationScale } from "./animationScale.ts";

function fixture() {
  const dom = createFakeDom();
  dom.document.pictureInPictureElement = null;
  const host = dom.document.body;
  const video = host.appendChild(dom.document.createElement("video"));
  const frames = new Map(), timers = new Map();
  let serial = 0, draws = 0, released = 0, current = true;
  const quality = { totalVideoFrames: 10, droppedVideoFrames: 0 };
  const gl = {
    createProgram: () => ({}), createShader: () => ({}), createTexture: () => ({}),
    getShaderParameter: () => true, getProgramParameter: () => true, isContextLost: () => false,
    getError: () => 0, NO_ERROR: 0, drawArrays() { draws++; },
    getExtension: () => ({ loseContext() { released++; } }),
    texSubImage2D(...args) { assert.equal(args.at(-1),video); },
    readPixels() { assert.fail("no readback"); },
  };
  for (const key of ["shaderSource","compileShader","attachShader","deleteShader","linkProgram","useProgram",
    "bindTexture","texParameteri","texStorage2D","viewport","deleteTexture","deleteProgram"]) gl[key] = () => {};
  const create = dom.document.createElement.bind(dom.document);
  dom.document.createElement = tag => {
    assert.equal(tag,"canvas");
    const canvas = create(tag);
    canvas.getContext = name => name === "webgl2" ? gl : null;
    return canvas;
  };
  const source = "blob:https://app.invalid/fixture";
  Object.assign(globalThis, {
    document: dom.document, location: { origin:"https://app.invalid" },
    window: Object.assign(new EventTarget(), {
      WebGL2RenderingContext: class {}, devicePixelRatio: 1,
      setTimeout(fn) { timers.set(++serial,fn); return serial; }, clearTimeout(key) { timers.delete(key); },
      getComputedStyle: () => ({ objectFit:"contain",objectPosition:"50% 50%" }),
    }),
  });
  Object.assign(video, {
    videoWidth: 960, videoHeight: 540, clientWidth: 1920, clientHeight: 1200, currentTime: 12,
    playbackRate: 1, currentSrc: source, src: source, srcObject: null, mediaKeys:null, duration:1200, readyState:4,
    textTracks: Object.assign([], new EventTarget()), paused:false, playing:true, error:null, seeking:false, ended:false,
    requestVideoFrameCallback(fn) { frames.set(++serial,fn); return serial; },
    cancelVideoFrameCallback(key) { frames.delete(key); }, getVideoPlaybackQuality: () => ({ ...quality }),
  });
  host.clientWidth = video.clientWidth;
  host.clientHeight = video.clientHeight;
  const details = { live:false, fragments:[{ encrypted:false }], encryptedFragments:[], m3u8:"#EXTM3U\n#EXT-X-ENDLIST" };
  const level = { attrs: {}, _attrs: [{}], videoRange:"SDR", videoCodec:"avc1.4d401f", width:960, height:540, frameRate:24, details };
  const hls = { media:video, currentLevel:0, levels:[level], config:{ emeEnabled:false }, latestLevelDetails:details };
  const filter = animationScale(host, video, () => current ? hls : null, () => {});
  function frame(presentedFrames = 1) {
    const [id, work] = frames.entries().next().value;
    frames.delete(id);
    work(performance.now(),{ width:960,height:540,mediaTime:12,presentedFrames });
  }
  return { filter, video, details, level, hls, frames, timers, quality, gl, frame, host, lose: () => {current=false;},
    canvas: () => host.querySelector("canvas"), draws: () => draws, released: () => released };
}

test("a deliberate selection draws at most one bounded frame per presentation and restores native playback", () => {
  const u = fixture();
  assert.ok(u.filter.available());
  assert.equal(u.canvas(), null);
  assert.equal(u.frames.size,0);
  u.filter.toggle();
  assert.ok(u.filter.active());
  assert.equal(u.frames.size,1);
  u.frame();
  const canvas = u.canvas();
  assert.equal(canvas.getAttribute("aria-hidden"),"true");
  assert.equal(canvas.width,1920);
  assert.equal(canvas.height,1080);
  assert.equal(u.draws(),1);
  assert.equal(u.frames.size,1);
  const late = [...u.frames.values()][0];
  u.filter.toggle();
  late(0,{});
  assert.equal(u.draws(),1);
  assert.equal(u.canvas(),null);
  assert.equal(u.frames.size+u.timers.size,0);
  assert.equal(u.released(),1);
  assert.equal(u.video.currentTime,12);
  assert.equal(u.video.paused,false);
  u.filter.dispose();
});

test("no fallback to private, protected, live, HDR, native-size or inaccessible pictures", () => {
  for (const change of [
    ...["TYPE-0", "TYPE-1", "UNKNOWN", "", "none", null, undefined].map(value =>
      u => { u.level.attrs["HDCP-LEVEL"] = value; }),
    u => { u.level.attrs["SUPPLEMENTAL-CODECS"] = "dvh1.08.06/db4h"; },
    u => { u.level.attrs["VIDEO-RANGE"] = "PQ"; },
    u => { u.level.attrs["hdcp-level"] = "TYPE-0"; },
    u => { u.level._attrs.push({ "HDCP-LEVEL": "TYPE-1" }); },
    u => { u.hls.nextLoadLevel = 0; u.hls.autoLevelEnabled = false;
      u.hls.levels.push({ attrs: { "HDCP-LEVEL": "TYPE-0" } }); },
    u => { u.hls.config.emeEnabled = true; }, u => { u.details.encryptedFragments.push({}); },
    u => { u.details.m3u8 += "\n#EXT-X-KEY:METHOD=AES-128"; }, u => { u.details.fragments[0].encrypted = true; },
    u => { u.details.live = true; }, u => { u.level.videoRange="PQ"; }, u => { u.level.videoCodec="dvh1"; },
    u => { u.video.mediaKeys = {}; }, u => { u.video.currentSrc="https://other.invalid/film.mp4"; },
    u => { u.video.currentSrc=u.video.src="blob:https://other.invalid/movie"; }, u => { u.video.clientWidth = 980; },
    u => { u.video.textTracks.push({mode:"showing"}); }, u => { u.video.remote = {state:"connected"}; },
    u => { u.video.requestVideoFrameCallback = undefined; }, u => { document.pictureInPictureElement = u.video; },
    u => { u.video.duration = Infinity; }, u => u.lose(), u => { document.fullscreenElement = u.video; },
    u => { delete document.pictureInPictureElement; }, u => { u.video.seeking = true; },
    u => { u.video.clientWidth = u.host.clientWidth = 960; }, u => { u.level.frameRate = 60; },
    u => { u.hls.levels.push(u.level); u.hls.autoLevelEnabled = true; },
    u => { u.details.fragments[0].levelkeys = {}; }, u => { u.details.m3u8 = "#EXTM3U"; },
  ]) {
    const u = fixture();
    change(u);
    assert.equal(u.filter.available(), false, String(change));
    u.filter.toggle();
    assert.equal(u.frames.size,0);
    assert.equal(u.canvas(),null);
    u.filter.dispose();
  }
});

test("viewer, frame, stream, browser or decoder changes release the overlay and cancel pending work", () => {
  for (const change of [
    u => u.lose(), u => { u.video.currentSrc += "new"; }, u => { u.video.textTracks.push({mode:"showing"}); },
    u => { u.level.attrs["HDCP-LEVEL"] = "TYPE-1"; },
    u => { document.hidden = true; }, u => { u.hls.latestLevelDetails = {}; },
    u => { u.video.playbackRate = 2; }, u => { u.video.mediaKeys={}; }, u => { u.level.videoRange="HLG"; },
    u => { u.quality.totalVideoFrames+=30; u.quality.droppedVideoFrames+=5; },
    u => { u.gl.texSubImage2D=()=>{throw Error("browser refused the frame");}; },
    u => u.video.dispatchEvent(new FakeEvent("encrypted")), u => u.video.dispatchEvent(new FakeEvent("seeking")),
    u => u.video.dispatchEvent(new FakeEvent("enterpictureinpicture")), u => u.canvas().dispatchEvent(new FakeEvent("webglcontextlost")),
    u => [...u.timers.values()][0](), u => u.filter.dispose(),
  ]) {
    const u=fixture();
    u.filter.toggle();
    u.frame();
    change(u);
    if (u.frames.size) u.frame(2);
    assert.equal(u.filter.active(),false,String(change));
    assert.equal(u.canvas(),null);
    assert.equal(u.frames.size+u.timers.size,0);
    assert.equal(u.released(),1);
    u.filter.dispose();
  }
});


test("animation activation fails closed on GPU or shader refusal before showing any surface", () => {
  for (const fail of [
    gl => { gl.getExtension = () => null; },
    gl => { gl.getShaderParameter = () => false; },
    gl => { gl.getProgramParameter = () => false; },
  ]) {
    const u = fixture();
    fail(u.gl);
    u.filter.toggle();
    assert.equal(u.filter.available(), false);
    assert.equal(u.filter.active(), false);
    assert.equal(u.frames.size + u.timers.size, 0);
    assert.equal(u.canvas(), null);
    u.filter.dispose();
  }
});
