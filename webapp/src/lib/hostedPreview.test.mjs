import test, { afterEach } from "node:test";
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { registerHooks } from "node:module";
import { createFakeDom, FakeEvent } from "./fixtures/fakeDom.mjs";
import { Storage } from "./auth-adoption.fixtures.mjs";

registerHooks({ resolve(specifier, context, next) {
  if (/^\.\/[\w-]+$/.test(specifier) && context.parentURL) {
    return { url: new URL(specifier + ".ts", context.parentURL).href, shortCircuit: true };
  }
  return next(specifier, context);
} });
globalThis.HTMLElement = class {};
globalThis.document = createFakeDom({ Base: HTMLElement }).document;
globalThis.window = new EventTarget();
globalThis.sessionStorage = new Storage();
globalThis.localStorage = new Storage();
localStorage.setItem("vortx.web.profiles.v1", JSON.stringify([{ id: "viewer", name: "One", look: {} }]));
localStorage.setItem("vortx.web.activeProfile.v1", "viewer");
const connection = new EventTarget();
Object.defineProperty(globalThis, "navigator", { configurable: true, value: { onLine: true, connection } });
const { startSessionAuthority } = await import("./vault.ts");
startSessionAuthority();
const { scrubFrames } = await import("./scrubFrames.ts");
const { previewTarget, previewEditor, previewOrigin } = await import("./hostedPreview.ts");

const origin = "https://pictures.invalid";
const hash = bytes => createHash("sha256").update(bytes).digest("hex");
const film = { id: "tt1111111", type: "movie" };
const episode = { id: "tt1111111:1:2", season: 1, episode: 2 };
const show = { ...film, type: "series" };
const media = { url: "https://media.invalid/private.mp4?token=secret",
  behaviorHints: { videoHash: "1234567890ABCDEF", videoSize: 4200 } };
// Only the JPEG envelope and frame header are real. Stub pixel decoding, never load external media.
const jpeg = Uint8Array.from([255,216,255,192,0,17,8,0,90,1,64,3,1,17,0,2,17,0,3,17,0,255,218,0,2,255,217]);
const index = (image = jpeg) => [
  "WEBVTT", "", "NOTE VORTX-EDITION-V1 " + hash("video:1234567890abcdef:4200") + " " + hash(image), "",
  "00:00:00.000 --> 00:00:10.000", "2.jpg#xywh=0,0,160,90", "",
  "00:00:10.000 --> 00:00:20.000", "2.jpg#xywh=160,0,160,90", "",
].join("\n");
const tick = () => new Promise(resolve => setImmediate(resolve));
async function until(predicate) {
  // A burst of immediate callbacks can finish before the image or worker has replied.
  const deadline = performance.now() + 2000;
  while (!predicate() && performance.now() < deadline) await new Promise(resolve => setTimeout(resolve, 2));
  assert.ok(predicate());
}
const original = { fetch: globalThis.fetch, bitmap: globalThis.createImageBitmap };
afterEach(() => {
  window.dispatchEvent(new Event("pagehide"));
  globalThis.fetch = original.fetch;
  globalThis.createImageBitmap = original.bitmap;
  navigator.onLine = true;
  for (const key of ["metered", "saveData", "type", "effectiveType"]) delete connection[key];
});

test("the viewer supplies a bare HTTPS domain, never a URL from a title or a private address", () => {
  assert.equal(previewOrigin("https://Pictures.invalid:8443/"), origin + ":8443");
  for (const raw of ["http://example.org", "https://127.0.0.1", "https://[::1]", "https://localhost",
    "https://x.local", "https://x.internal", origin + "/..", origin + "/private", origin + "?key=abc",
    origin + "#key", origin + ":00", origin + ":65536", "https://x:p@pictures.invalid", "https://a..b"]) {
    assert.equal(previewOrigin(raw), undefined, raw);
  }
});

test("movie and episode routes require an exact IMDb identity and physical file metadata", () => {
  assert.equal(previewTarget(film, undefined, media)?.path, "/movie/tt1111111");
  assert.equal(previewTarget(show, episode, media)?.path, "/series/tt1111111/1/2");
  for (const [owner, ep] of [[show, null], [show, { ...episode, id: "tt1111111:1:3" }],
    [show, { ...episode, season: undefined }], [show, { ...episode, id: "opaque" }],
    [film, episode], [{ ...film, id: "tt1111111:0:0" }], [{ ...film, id: "tmdb:1" }]]) {
    assert.equal(previewTarget(owner, ep, media), undefined);
  }
  for (const patch of [{ infoHash: "a".repeat(40) }, { fileIdx: 1 }, { url: "https://x:y@media.invalid/file.mp4" },
    { url: "https://media.invalid/file.m3u8?video=1" }, { behaviorHints: {} },
    { behaviorHints: { ...media.behaviorHints, videoHash: "0".repeat(16) } },
    { behaviorHints: { ...media.behaviorHints, videoSize: -1 } }]) {
    assert.equal(previewTarget(film, undefined, { ...media, ...patch }), undefined);
  }
});

function fixture({ allow = true, reply, decode, options, captureLocal = true } = {}) {
  const calls = [], draws = [], decoded = [];
  const grant = previewEditor("viewer");
  if (allow) assert.ok(grant?.allow(origin));
  const bitmap = { width: 320, height: 90, closed: false, close() { this.closed = true; } };
  globalThis.createImageBitmap = async blob => { decoded.push(blob); return decode?.(bitmap) ?? bitmap; };
  const response = (url, bytes, headers = {}, status = 200) => {
    const type = url.endsWith(".vtt") ? "text/vtt" : "image/jpeg";
    const res = new Response(bytes, { headers: { "Content-Type": type, ...headers }, status });
    Object.defineProperty(res, "url", { value: url });
    return res;
  };
  globalThis.fetch = async (url, options) => {
    calls.push([url, options]);
    if (reply) return reply(url, options, response);
    return response(url, url.endsWith(".vtt") ? index() : jpeg);
  };
  let admitted = true;
  const video = Object.assign(new EventTarget(), {
    src: media.url, currentSrc: media.url, readyState: 4, currentTime: 3, isConnected: true, duration: 20,
    videoWidth: 1280, videoHeight: 720, paused: false,
  });
  const canvas = document.createElement("canvas");
  canvas.hidden = true;
  canvas.getContext = () => ({ drawImage: (...args) => draws.push(args) });
  const create = document.createElement.bind(document);
  document.createElement = name => Object.assign(create(name), { getContext: canvas.getContext });
  const frames = scrubFrames(video, canvas, {
    identity: ["movie"], url: media.url, current: () => admitted, preview: previewTarget(show, episode, media),
  }, captureLocal, options);
  document.createElement = create;
  return { frames, video, canvas, calls, draws, decoded, bitmap, revoke: () => { admitted = false; },
    sample() {
      document.createElement = name => Object.assign(create(name), { getContext: canvas.getContext });
      try { video.dispatchEvent(new Event("timeupdate")); } finally { document.createElement = create; }
    } };
}

test("only a scrub downloads the verified sheet, then draws the latest tile and drops it on opt-out", async () => {
  const f = fixture();
  try {
    f.sample();
    assert.equal(f.calls.length, 0);
    f.frames.show(4);
    f.frames.show(10);
    await until(() => f.draws.at(-1)?.[0] === f.bitmap);
    assert.deepEqual(f.calls.map(([url]) => url), [origin + "/series/tt1111111/1/2.vtt", origin + "/series/tt1111111/1/2.jpg"]);
    for (const [, options] of f.calls) {
      assert.equal(options.method, "GET");
      assert.equal(options.credentials, "omit");
      assert.equal(options.referrerPolicy, "no-referrer");
      assert.equal(options.redirect, "error");
      assert.equal(options.cache, "no-store");
      assert.equal(options.mode, "cors");
      assert.equal(options.body, undefined);
      assert.deepEqual(Object.keys(options.headers), ["Accept"]);
    }
    assert.deepEqual(f.draws.at(-1).slice(1), [160, 0, 160, 90, 0, 0, 160, 90]);
    const count = f.draws.length;
    f.frames.show(12.75);
    assert.equal(f.draws.length, count, "one paint per tile while dragging");
    f.frames.show(9.999);
    assert.equal(f.draws.at(-1)[1], 0);
    f.frames.show(20);
    assert.equal(f.canvas.hidden, true);
    f.frames.show(15);
    assert.equal(f.canvas.hidden, false);
    assert.ok(previewEditor("viewer").stop());
    assert.equal(f.bitmap.closed, true);
    assert.equal(f.canvas.hidden, true);
    assert.equal(f.canvas.width, 0, "retire pixels on opt-out");
    f.frames.show(3);
    assert.equal(f.canvas.hidden, false, "existing local samples survive an opt-out");
    assert.notEqual(f.draws.at(-1)[0], f.bitmap);
    assert.equal(f.calls.length, 2);
  } finally { f.frames.dispose(); }
});

test("no request on a missing grant, withdrawn owner, offline, metered, cellular or protected video", async () => {
  for (const block of ["ungranted", "owner", "offline", "metered", "cellular", "saveData", "encrypted"]) {
    const f = fixture({ allow: block !== "ungranted" });
    if (block === "owner") f.revoke();
    if (block === "offline") navigator.onLine = false;
    if (block === "cellular") connection.type = "cellular";
    if (["saveData", "metered"].includes(block)) connection[block] = true;
    if (block === "encrypted") f.video.dispatchEvent(new Event("encrypted"));
    f.frames.show(15);
    await tick();
    assert.equal(f.calls.length, 0, block);
    f.frames.dispose();
    window.dispatchEvent(new Event("pagehide"));
    navigator.onLine = true;
    delete connection.type;
    delete connection.saveData;
    delete connection.metered;
  }
});

test("profile, permission, connection and playback changes cancel the in-flight request", async () => {
  for (const change of ["profile", "permission", "network", "offline", "source", "dispose"]) {
    let resolve;
    const f = fixture({ reply: (url, _options, response) => new Promise(done => { resolve = () => done(response(url, index())); }) });
    f.frames.show(12);
    await until(() => f.calls.length > 0);
    if (change === "profile") window.dispatchEvent(new Event("vortx:profile-changed"));
    if (change === "permission") previewEditor("viewer").stop();
    if (change === "network") { connection.metered = true; connection.dispatchEvent(new Event("change")); }
    if (change === "offline") window.dispatchEvent(new Event("offline"));
    if (change === "source") f.video.dispatchEvent(new Event("emptied"));
    if (change === "dispose") f.frames.dispose();
    assert.ok(f.calls[0][1].signal.aborted, change);
    resolve();
    await tick();
    assert.equal(f.calls.length, 1);
    assert.equal(f.decoded.length, 0);
    assert.equal(f.canvas.hidden, true);
    if (change !== "dispose") f.frames.dispose();
    window.dispatchEvent(new Event("pagehide"));
    delete connection.metered;
  }
});

test("a late decode cannot show an old owner’s image or resurrect a hidden seek tip", async () => {
  for (const change of ["owner", "hide", "dispose"]) {
    let release;
    const f = fixture({ decode: bitmap => new Promise(resolve => { release = () => resolve(bitmap); }) });
    f.frames.show(12);
    await until(() => !!release);
    if (change === "owner") f.revoke();
    if (change === "hide") f.frames.hide();
    if (change === "dispose") f.frames.dispose();
    release();
    await tick();
    assert.equal(f.canvas.hidden, true);
    assert.equal(f.draws.length, 0);
    if (change !== "hide") assert.equal(f.bitmap.closed, true);
    if (change !== "dispose") f.frames.dispose();
    window.dispatchEvent(new Event("pagehide"));
  }
});

test("reject untrusted indexes, URLs, oversized bodies and mismatched or oversized JPEGs before decoding", async () => {
  const tooWide = jpeg.slice();
  tooWide[9] = 255;
  const cases = [
    ["edition", index().replace(hash("video:1234567890abcdef:4200"), "0".repeat(64))],
    ["foreign", index().replace("2.jpg", "https://elsewhere.invalid/2.jpg")],
    ["overlap", index().replace("10.000 -->", "08.000 -->")],
    ["gap", index().replace("10.000 -->", "11.000 -->")],
    ["duration", index().replace("20.000", "28.000")],
    ["repeated tile", index().replace("160,0,160", "0,0,160")],
    ["response type", index(), { "Content-Type": "text/html" }],
    ["partial", index(), { "Content-Range": "bytes 0-10/100" }],
    ["declared length", index(), { "Content-Length": "262145" }],
    ["streamed length", index() + " ".repeat(262145)],
    ["jpeg digest", index().replace(hash(jpeg), "b".repeat(64)), {}, jpeg],
    ["jpeg dimensions", index(tooWide), {}, tooWide],
    ["jpeg bytes", index(), {}, new Uint8Array(3145729)],
  ];
  for (const [why, vtt, headers, image] of cases) {
    const f = fixture({ reply: (url, opts, response) => url.endsWith(".vtt") ? response(url, vtt, headers) : response(url, image) });
    f.sample();
    f.frames.show(15);
    await until(() => f.calls.length >= (image ? 2 : 1));
    for (let i = 0; i < 10; i++) await tick();
    f.frames.show(3);
    assert.equal(f.canvas.hidden, false, why + " preserves local scrub frames");
    assert.equal(f.calls.length, image ? 2 : 1, why);
    assert.equal(f.decoded.length, 0, why);
    f.frames.dispose();
    window.dispatchEvent(new Event("pagehide"));
  }
});

test("a TV without ImageBitmap decodes only the checked in-memory JPEG and releases its blob", async t => {
  const f = fixture();
  const calls = [];
  const previous = globalThis.Image;
  delete globalThis.createImageBitmap;
  globalThis.Image = class {
    naturalWidth = 320;
    naturalHeight = 90;
    set src(value) { calls.push(value); queueMicrotask(() => this.onload?.()); }
    removeAttribute(name) { assert.equal(name, "src"); }
  };
  const revoke = t.mock.method(URL, "revokeObjectURL");
  try {
    f.frames.show(15);
    await until(() => f.canvas.hidden === false);
    assert.equal(calls.length, 1);
    assert.match(calls[0], /^blob:/);
    assert.deepEqual(revoke.mock.calls[0].arguments, calls);
    assert.equal(f.calls.length, 2);
  } finally { f.frames.dispose(); globalThis.Image = previous; }
});

test("a revoked installation aborts its preview and discards all received pixels", async () => {
  const f = fixture();
  try {
    f.frames.show(12);
    await until(() => !f.canvas.hidden);
    f.revoke();
    window.dispatchEvent(new Event("vortx:addons-changed"));
    assert.equal(f.canvas.hidden, true);
    assert.equal(f.bitmap.closed, true);
  } finally { f.frames.dispose(); }
});

test("a CORS denial settles once and preserves the local picture on subsequent scrubs", async () => {
  const f = fixture({ reply: () => { throw new TypeError("denied"); } });
  try {
    f.sample();
    f.frames.show(15);
    await until(() => f.calls.length === 1);
    await tick();
    f.frames.show(3);
    assert.equal(f.canvas.hidden, false);
    assert.notEqual(f.draws.at(-1)[0], f.bitmap);
    assert.equal(f.calls.length, 1);
  } finally { f.frames.dispose(); }
});

for (const outcome of ["hit", "denied", "cancelled"]) {
  test("one hosted attempt per mounted source survives output and visibility resets after " + outcome, async () => {
    const reply = outcome === "denied" ? () => { throw new TypeError("denied"); } :
      outcome === "cancelled" ? (_url, { signal }) => new Promise((_resolve, reject) => {
        signal.addEventListener("abort", () => reject(new Error("cancelled")), { once: true });
      }) : undefined;
    const f = fixture({ reply });
    try {
      f.frames.show(13);
      const count = outcome === "hit" ? 2 : 1;
      await until(() => outcome === "hit" ? !f.canvas.hidden : f.calls.length > 0);
      for (const reset of ["visibilitychange", "durationchange", "visibilitychange", "durationchange", "output"]) {
        if (reset === "output") f.frames.clear();
        else if (reset === "visibilitychange") document.dispatchEvent(new FakeEvent(reset));
        else f.video.dispatchEvent(new Event(reset));
        f.sample();
        f.frames.show(3);
        assert.equal(f.canvas.hidden, false, "the mounted file still supplies new local frames");
        assert.notEqual(f.draws.at(-1)[0], f.bitmap);
        for (let i = 0; i < 10; i++) await tick();
      }
      assert.equal(f.calls.length, count);
      assert.equal(f.calls[0][1].signal.aborted, true);
    } finally { f.frames.dispose(); }
  });
}

test("a seek target change cancels a pending hosted read without retrying, even if the response arrives", async () => {
  let finish;
  const f = fixture({ reply: (url, _options, response) =>
    new Promise(resolve => { finish = () => resolve(response(url, index())); }) });
  try {
    f.frames.show(12);
    await until(() => f.calls.length === 1);
    f.frames.show(6);
    assert.equal(f.calls[0][1].signal.aborted, true);
    finish();
    await tick();
    assert.equal(f.calls.length, 1);
    assert.deepEqual(f.decoded, []);
    assert.ok(f.canvas.hidden);
  } finally { f.frames.dispose(); }
});

test("a hosted sheet must end at the mounted millisecond and cannot cross a protected scene", async () => {
  const offByOne = fixture({ reply: (url, _options, response) =>
    response(url, url.endsWith(".vtt") ? index().replace("20.000", "19.999") : jpeg) });
  try {
    offByOne.frames.show(15);
    await until(() => offByOne.calls.length > 0);
    for (let i = 0; i < 5; i++) await tick();
    assert.equal(offByOne.calls.length, 1);
    assert.equal(offByOne.canvas.hidden, true);
  } finally { offByOne.frames.dispose(); window.dispatchEvent(new Event("pagehide")); }

  const f = fixture({ options: { allow: (start, end) => !(start < 14 && end >= 13) } });
  try {
    f.frames.show(13.5);
    await tick();
    assert.equal(f.calls.length, 0);
    f.frames.show(5);
    await until(() => !f.canvas.hidden);
    f.frames.show(12);
    assert.equal(f.canvas.hidden, true, "the covering tile spans protected time");
    assert.equal(f.calls.length, 2);
  } finally { f.frames.dispose(); }
});

test("expensive local capture stops for the mounted source, with no new budget after a visibility reset", t => {
  const f = fixture({ allow: false });
  let clock = 0;
  t.mock.method(performance, "now", () => (clock += 50));
  try {
    f.sample();
    document.dispatchEvent(new FakeEvent("visibilitychange"));
    f.video.currentTime = 14;
    f.sample();
    assert.equal(f.draws.length, 1);
    f.frames.show(14);
    assert.ok(f.canvas.hidden);
  } finally { f.frames.dispose(); }
});

for (const hosted of [false, true]) {
  test(`a silent chapter edit erases a stationary ${hosted ? "hosted tile" : "local preview"} without a new read`, async () => {
    let protectedScene = false;
    // Neither the seek target (4 s) nor the playback position (5 s) is protected.
    // The edited scene crosses the local sample-to-target interval or the rest of the server tile.
    const overlaps = hosted ? (start, end) => start < 8 && end > 7 : (start, end) => start < 3.6 && end > 3.2;
    const f = fixture({ allow: hosted, captureLocal: !hosted,
      options: { allow: (start, end) => !protectedScene || !overlaps(start, end) } });
    try {
      f.sample();
      f.frames.show(4);
      await until(() => !f.canvas.hidden);
      await tick();
      if (!hosted) assert.ok(previewEditor("viewer").allow(origin));
      f.video.currentTime = 5;
      f.video.paused = true;
      const draws = f.draws.length;
      f.sample();
      assert.equal(f.canvas.hidden, false, "the original interval remains valid");
      protectedScene = true;
      f.sample();
      assert.equal(f.canvas.hidden, true);
      assert.equal(f.canvas.width, 0);
      protectedScene = false;
      f.sample();
      await tick();
      assert.equal(f.canvas.hidden, true, "a timeupdate never restores a hidden preview");
      assert.equal(f.draws.length, draws);
      assert.equal(f.calls.length, hosted ? 2 : 0);
    } finally { f.frames.dispose(); }
  });
}

test("data saving cancels hosted reads while local scrub frames stay available", async () => {
  const f = fixture({ reply: () => new Promise(() => {}) });
  try {
    f.frames.show(12);
    await until(() => f.calls.length === 1);
    localStorage.setItem("vortx.network-use.v1", "always");
    window.dispatchEvent(new Event("vortx:network-use"));
    assert.equal(f.calls[0][1].signal.aborted, true);
    f.sample();
    f.frames.show(3);
    assert.equal(f.canvas.hidden, false);
    assert.equal(f.calls.length, 1);
  } finally { localStorage.removeItem("vortx.network-use.v1"); f.frames.dispose(); }
});
