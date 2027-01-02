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
const { viewerLocal } = await import("./viewerLocal.ts");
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

function fixture({ allow = true, reply, decode, options, captureLocal = true, duration = 20,
  row = media, ep = episode, movie = false, identity = ["show", "installed A"] } = {}) {
  const calls = [], draws = [], decoded = [];
  const grant = previewEditor("viewer");
  if (allow && !grant?.enabled) assert.ok(grant?.allow(origin));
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
    src: row.url, currentSrc: row.url, readyState: 4, currentTime: 3, isConnected: true, duration,
    videoWidth: 1280, videoHeight: 720, paused: false,
  });
  const canvas = document.createElement("canvas");
  canvas.hidden = true;
  canvas.getContext = () => ({ drawImage: (...args) => draws.push(args) });
  const create = document.createElement.bind(document);
  document.createElement = name => Object.assign(create(name), { getContext: canvas.getContext });
  const frames = scrubFrames(video, canvas, {
    identity, url: row.url, current: () => admitted, preview: previewTarget(movie ? film : show, movie ? undefined : ep, row),
  }, captureLocal, { viewer: viewerLocal("saved-moments"), ...options });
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

test("no request on a missing grant, withdrawn owner, offline or protected video", async () => {
  for (const block of ["ungranted", "owner", "offline", "none", "encrypted"]) {
    const f = fixture({ allow: block !== "ungranted" });
    if (block === "owner") f.revoke();
    if (block === "offline") navigator.onLine = false;
    if (block === "none") connection.type = "none";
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
  for (const change of ["profile", "permission", "network", "offline", "source", "hide", "dispose"]) {
    let resolve;
    const f = fixture({ reply: (url, _options, response) => new Promise(done => { resolve = () => done(response(url, index())); }) });
    f.frames.show(12);
    await until(() => f.calls.length > 0);
    if (change === "profile") window.dispatchEvent(new Event("vortx:profile-changed"));
    if (change === "permission") previewEditor("viewer").stop();
    if (change === "network") { connection.type = "none"; connection.dispatchEvent(new Event("change")); }
    if (change === "offline") window.dispatchEvent(new Event("offline"));
    if (change === "source") f.video.dispatchEvent(new Event("emptied"));
    if (change === "hide") f.frames.hide();
    if (change === "dispose") f.frames.dispose();
    assert.ok(f.calls[0][1].signal.aborted, change);
    resolve();
    await tick();
    assert.equal(f.calls.length, 1);
    assert.equal(f.decoded.length, 0);
    assert.equal(f.canvas.hidden, true);
    if (change !== "dispose") f.frames.dispose();
    window.dispatchEvent(new Event("pagehide"));
    delete connection.type;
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
    ["duration", index().replace("00:00:20.000", "00:02:50.001")],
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

test("returning to a tab reopens a verified sheet offline on the next scrub only", async () => {
  const f = fixture({ captureLocal: false, decode: bitmap => ({ ...bitmap }) });
  try {
    f.frames.show(12);
    await until(() => !f.canvas.hidden);
    const original = f.draws.at(-1)[0];
    document.dispatchEvent(new FakeEvent("visibilitychange"));
    assert.equal(original.closed, true);
    assert.equal(f.canvas.hidden, true);
    navigator.onLine = false;
    document.dispatchEvent(new FakeEvent("visibilitychange"));
    await tick();
    assert.equal(f.decoded.length, 1);
    f.frames.show(4);
    await until(() => !f.canvas.hidden);
    assert.equal(f.decoded.length, 2);
    assert.notEqual(f.draws.at(-1)[0], original);
    assert.equal(f.calls.length, 2);
    // Dropping the viewer grant must still prevent any re-decode.
    f.frames.clear();
    f.revoke();
    navigator.onLine = true;
    f.frames.show(12);
    await tick();
    assert.equal(f.decoded.length, 2);
    assert.equal(f.calls.length, 2);
    assert.equal(f.canvas.hidden, true);
  } finally { navigator.onLine = true; f.frames.dispose(); }
});

for (const interruption of ["pointer", "visibility"]) {
  test("a second scrub can finish an interrupted cache-only decode after " + interruption, async () => {
    let finish, delayed;
    const f = fixture({ captureLocal: false, decode: bitmap => {
      const image = { ...bitmap };
      if (f.decoded.length !== 2) return image;
      delayed = image;
      return new Promise(resolve => { finish = () => resolve(image); });
    } });
    try {
      f.frames.show(12);
      await until(() => !f.canvas.hidden);
      document.dispatchEvent(new FakeEvent("visibilitychange"));
      navigator.onLine = false;
      f.frames.show(4);
      await until(() => !!finish);
      if (interruption === "pointer") f.frames.hide();
      else document.dispatchEvent(new FakeEvent("visibilitychange"));
      f.frames.show(12);
      finish();
      await until(() => delayed.closed);
      await until(() => !f.canvas.hidden);
      assert.notEqual(f.draws.at(-1)[0], delayed);
      assert.equal(f.decoded.length, 3);
      assert.equal(f.calls.length, 2);
    } finally { finish?.(); navigator.onLine = true; f.frames.dispose(); }
  });
}

for (const outcome of ["hit", "denied", "cancelled"]) {
  test("one hosted attempt per mounted source survives output and visibility resets after " + outcome, async () => {
    const reply = outcome === "denied" ? () => { throw new TypeError("denied"); } :
      outcome === "cancelled" ? (_url, { signal }) => new Promise((_resolve, reject) => {
        signal.addEventListener("abort", () => reject(new Error("cancelled")), { once: true });
      }) : undefined;
    // Every createImageBitmap call produces a new closeable image. Reopening
    // the byte cache must never draw the original closed object.
    const f = fixture({ reply, decode: image => image.closed ? { ...image, closed: false } : image });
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
        const local = f.draws.at(-1)[0];
        assert.notEqual(local, f.bitmap);
        for (let i = 0; i < 10; i++) await tick();
        assert.notEqual(f.draws.at(-1)[0].closed, true);
        assert.equal(f.draws.at(-1)[0], local, "a late sheet cannot replace the local picture");
      }
      assert.equal(f.calls.length, count);
      assert.equal(f.calls[0][1].signal.aborted, true);
    } finally { f.frames.dispose(); }
  });
}

for (const phase of ["index", "jpeg", "decode"]) {
  test("a cold drag keeps one sheet and checks the latest cue through " + phase, async () => {
    for (const forbidden of [false, true]) {
      let release;
      const waitForDrag = value => new Promise(resolve => { release = () => resolve(value); });
      const f = fixture({
        options: { allow: (a, b) => !forbidden || !(a < 18 && b > 17) },
        reply(url, _options, response) {
          const vtt = url.endsWith(".vtt"), result = response(url, vtt ? index() : jpeg);
          return (vtt ? "index" : "jpeg") === phase ? waitForDrag(result) : result;
        },
        decode: phase === "decode" ? waitForDrag : undefined,
      });
      try {
        f.frames.show(2);
        await until(() => !!release);
        for (const time of [3, 7, 11, 13]) { f.frames.show(time); await tick(); }
        if (!forbidden) assert.equal(f.calls[0][1].signal.aborted, false, "one read survives continuous movement");
        release();
        await until(() => f.calls[0][1].signal.aborted || !f.canvas.hidden);
        assert.equal(f.calls.length, phase === "index" && forbidden ? 1 : 2);
        assert.equal(f.decoded.length, forbidden && phase !== "decode" ? 0 : 1);
        assert.equal(f.canvas.hidden, forbidden);
        if (!forbidden) {
          assert.equal(f.draws.length, 1, "no stale paint");
          assert.equal(f.draws[0][1], 160, "the final tile follows the pointer");
        } else {
          assert.equal(f.draws.length, 0, "the final cue crosses a protected scene");
          if (phase === "decode") assert.ok(f.bitmap.closed);
        }
      } finally { f.frames.dispose(); window.dispatchEvent(new Event("pagehide")); }
    }
  });
}

test("a permitted network request ignores cost hints while cached images need no connection", async () => {
  const before = window.matchMedia;
  window.matchMedia = () => ({ matches: true });
  connection.saveData = true;
  connection.type = "cellular";
  const f = fixture();
  try {
    f.sample();
    f.frames.show(12);
    assert.equal(f.canvas.hidden, false, "the local picture appears before the server answers");
    await until(() => f.draws.at(-1)?.[0] === f.bitmap);
    assert.equal(f.calls.length, 2);
    navigator.onLine = false;
    connection.type = "none";
    window.dispatchEvent(new Event("offline"));
    f.frames.show(5);
    assert.notEqual(f.draws.at(-1)[0], f.bitmap, "keep the viewer's own picture in the same cue");
    assert.equal(f.draws.at(-1)[1], 0);
    f.frames.show(12);
    assert.equal(f.draws.at(-1)[0], f.bitmap, "other cues are still available offline");
    f.frames.dispose();
    const offline = fixture();
    try {
      offline.frames.show(4);
      assert.equal(offline.canvas.hidden, false, "the local sample appears immediately");
      offline.frames.show(14);
      await until(() => offline.draws.at(-1)?.[0] === offline.bitmap);
      assert.equal(offline.draws.at(-1)[1], 160);
      assert.deepEqual(offline.calls, []);
      previewEditor("viewer").stop();
      assert.ok(offline.canvas.hidden);
    } finally { offline.frames.dispose(); }
  } finally { f.frames.dispose(); window.matchMedia = before; }
});

for (const movie of [false, true]) {
  test("the original timeline has a wide window for " + (movie ? "films" : "episodes"), async () => {
    const windowSeconds = movie ? 300 : 150;
    const base = movie ? "/movie/tt1111111" : "/series/tt1111111/1/2";
    for (const delta of [0, 8, -8, windowSeconds, -windowSeconds, windowSeconds + 0.01, -windowSeconds - 0.01]) {
      const duration = 3438 + delta, match = Math.abs(delta) <= windowSeconds;
      const sheet = index().replace("00:00:20.000", "00:57:18.000").replaceAll("2.jpg", movie ? "tt1111111.jpg" : "2.jpg");
      const f = fixture({ movie, duration, reply: (url, _, response) => response(url, url.endsWith(".vtt") ? sheet : jpeg) });
      try {
        f.frames.show(duration - 1);
        await until(() => f.calls[0]?.[1].signal.aborted || !f.canvas.hidden);
        assert.equal(f.canvas.hidden, !match, "difference " + delta);
        assert.deepEqual(f.calls.map(([url]) => url), (match ? [".vtt", ".jpg"] : [".vtt"]).map(ext => origin + base + ext));
        if (!match) continue;
        assert.equal(f.draws.at(-1)[1], 160, "use the final tile through the remaining runtime");
        f.frames.show(9.999);
        assert.equal(f.draws.at(-1)[1], 0, "never retime the thumbnail grid");
        f.frames.show(10);
        assert.equal(f.draws.at(-1)[1], 160);
        f.frames.show(duration);
        assert.ok(f.canvas.hidden, "the seek itself cannot pass the mounted end");
      } finally { f.frames.dispose(); window.dispatchEvent(new Event("pagehide")); }
    }
  });
}

test("a local picture wins the matching cue before or after the hosted response", async () => {
  for (const early of [true, false]) {
    const f = fixture();
    try {
      if (early) f.sample();
      f.frames.show(4);
      await until(() => f.decoded.length > 0 && (early || !f.canvas.hidden));
      await tick();
      if (!early) {
        assert.equal(f.draws.at(-1)[0], f.bitmap);
        f.sample();
      }
      assert.equal(f.canvas.hidden, false);
      assert.notEqual(f.draws.at(-1)[0], f.bitmap);
      f.frames.show(14);
      assert.equal(f.draws.at(-1)[0], f.bitmap, "prefer the covering tile over a different local interval");
      f.video.currentTime = 13;
      f.sample();
      assert.notEqual(f.draws.at(-1)[0], f.bitmap, "a local capture updates a stationary tip");
      f.frames.show(9.9);
      assert.equal(f.draws.at(-1)[1], 0, "the closer sample at 13 belongs to the next cue");
      assert.notEqual(f.draws.at(-1)[0], f.bitmap);
      assert.equal(f.calls.length, 2);
    } finally { f.frames.dispose(); window.dispatchEvent(new Event("pagehide")); }
  }
});

test("a hidden scene anywhere between the last tile and the target blocks a tail preview", async () => {
  let hidden = true;
  const f = fixture({ duration: 170, options: { allow: (start, end) => !hidden || end <= 46 || start >= 47 } });
  try {
    f.frames.show(4);
    await until(() => !f.canvas.hidden);
    f.frames.show(160);
    assert.ok(f.canvas.hidden);
    hidden = false;
    f.frames.show(160);
    assert.equal(f.canvas.hidden, false);
    assert.equal(f.draws.at(-1)[1], 160);
    hidden = true;
    f.video.paused = true;
    f.sample();
    assert.ok(f.canvas.hidden, "a silent edit still hides a stationary preview");
    assert.equal(f.calls.length, 2);
  } finally { f.frames.dispose(); }
});

test("a shorter local film sheet can supply its last nearby picture across a clear tail", () => {
  const first = fixture({ allow: false, movie: true, duration: 120 });
  first.video.currentTime = 118;
  first.sample();
  first.frames.dispose();
  let hidden = false;
  const f = fixture({ allow: false, movie: true, duration: 420, options: {
    allow: (start, end) => !hidden || end <= 400 || start >= 401,
  } });
  try {
    f.frames.show(419);
    assert.equal(f.canvas.hidden, false);
    assert.equal(f.draws.length, 1);
    hidden = true;
    f.video.paused = true;
    f.sample();
    assert.equal(f.canvas.hidden, true);
    assert.deepEqual(f.calls, []);
  } finally { f.frames.dispose(); }
});

test("a missing or refused sheet never fans out into extra lookups", async () => {
  for (const status of [403, 404, 429, 503]) {
    const f = fixture({ reply: (url, _, response) => response(url, "", {}, status) });
    try {
      f.frames.show(5);
      await until(() => f.calls[0]?.[1].signal.aborted);
      for (const time of [12, 15, 8, 3]) { f.frames.show(time); await tick(); }
      assert.equal(f.calls.length, 1);
      assert.equal(f.decoded.length, 0);
      assert.equal(f.canvas.hidden, true);
    } finally { f.frames.dispose(); window.dispatchEvent(new Event("pagehide")); }
  }
});

test("a hosted sheet cannot cross a protected scene", async () => {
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

test("changing the app’s data saver leaves an explicit preview request and local frames available", async () => {
  const f = fixture({ reply: () => new Promise(() => {}) });
  try {
    f.frames.show(12);
    await until(() => f.calls.length === 1);
    localStorage.setItem("vortx.network-use.v1", "always");
    window.dispatchEvent(new Event("vortx:network-use"));
    assert.equal(f.calls[0][1].signal.aborted, false);
    f.sample();
    f.frames.show(3);
    assert.equal(f.canvas.hidden, false);
    assert.equal(f.calls.length, 1);
  } finally { localStorage.removeItem("vortx.network-use.v1"); f.frames.dispose(); }
});


test("consented seek previews work on cellular and metered Wi-Fi with all app data settings", async () => {
  for (const type of ["cellular", "wifi"]) for (const mode of [null, "metered", "always"]) {
    connection.type = type;
    connection.metered = type === "wifi";
    if (mode) localStorage.setItem("vortx.network-use.v1", mode);
    const f = fixture();
    try {
      f.frames.show(5);
      await until(() => !f.canvas.hidden);
      assert.equal(f.calls.length, 2);
    } finally {
      f.frames.dispose();
      window.dispatchEvent(new Event("pagehide"));
      localStorage.removeItem("vortx.network-use.v1");
    }
  }
});

test("a re-opened file reuses only its verified sheet, without drifting or fetching again", async () => {
  const first = fixture();
  first.frames.show(12);
  await until(() => !first.canvas.hidden);
  first.frames.dispose();
  assert.ok(first.bitmap.closed, "release decoded pixels between plays");
  const second = fixture({ duration: 170, row: { ...media, url: media.url.replace("secret", "rotated") } });
  second.video.seeking = true;
  second.frames.show(3);
  await until(() => !second.canvas.hidden);
  assert.deepEqual(second.calls, []);
  assert.equal(second.draws.at(-1)[1], 0);
  second.frames.dispose();
  const third = fixture({ duration: 170.01 });
  try {
    third.frames.show(11);
    await until(() => third.calls[0]?.[1].signal.aborted || !third.canvas.hidden);
    assert.equal(third.calls.length, 1, "compare with the server sheet, not the previous mount");
    assert.equal(third.canvas.hidden, true);
  } finally { third.frames.dispose(); }
});

test("a new hover during a seek waits for settlement only when it needs a network read", async () => {
  const f = fixture({ captureLocal: false });
  try {
    f.video.seeking = true;
    f.frames.show(14);
    await tick();
    assert.deepEqual(f.calls, []);
    f.video.seeking = false;
    f.video.dispatchEvent(new Event("seeked"));
    await until(() => !f.canvas.hidden);
    assert.equal(f.calls.length, 2);
    assert.equal(f.draws.at(-1)[1], 160);
  } finally { f.frames.dispose(); }
});

test("same-tab local previews survive normal exit and natural end, without a new picture or timeline drift", () => {
  for (const end of [false, true]) {
    const first = fixture({ allow: false });
    first.sample();
    if (end) { first.video.ended = true; first.video.dispatchEvent(new Event("ended")); }
    first.frames.dispose();
    const again = fixture({ allow: false, duration: 170 });
    again.frames.show(4);
    assert.equal(again.canvas.hidden, false, "a saved sample is immediately visible");
    assert.equal(again.draws.length, 1);
    assert.notEqual(again.draws[0][0], again.video);
    assert.equal(again.video.currentTime, 3);
    again.sample();
    assert.equal(again.draws.length, 1, "no duplicate capture");
    again.frames.dispose();
    const drift = fixture({ allow: false, duration: 170.01 });
    drift.frames.show(4);
    assert.ok(drift.canvas.hidden, "never chain the duration window through remounts");
    drift.frames.dispose();
    window.dispatchEvent(new Event("pagehide"));
  }
});

test("a saved sparse sheet fills both sides of a gap without crossing a hidden scene or reading the network", () => {
  const first = fixture({ allow: false, duration: 120 });
  first.sample();
  first.video.currentTime = 25;
  first.sample();
  first.frames.dispose();
  let hidden = false;
  const again = fixture({ allow: false, duration: 122, options: {
    allow: (start, end) => !hidden || end <= 22 || start >= 23,
  } });
  try {
    again.video.seeking = true;
    again.frames.show(14);
    assert.equal(again.canvas.hidden, false);
    assert.equal(again.draws.at(-1)[1], 0, "a tie favours the earlier frame");
    again.frames.show(18);
    assert.equal(again.draws.at(-1)[1], 320, "the nearest frame is ahead");
    hidden = true;
    again.sample();
    assert.equal(again.canvas.hidden, true, "an edited scene revokes the forward interval");
    again.frames.show(18);
    assert.equal(again.draws.at(-1)[1], 0, "the nearest allowed frame is behind");
    again.frames.show(56);
    assert.ok(again.canvas.hidden);
    assert.deepEqual(again.calls, []);
  } finally { again.frames.dispose(); }
});

test("a duration correction in place keeps previews within the original window", async () => {
  for (const hosted of [false, true]) {
    const f = fixture({ allow: hosted, captureLocal: !hosted });
    f.sample();
    f.frames.show(4);
    await until(() => !f.canvas.hidden);
    for (const duration of [21.1, 28, 170, 170.01]) {
      f.video.duration = duration;
      f.video.dispatchEvent(new Event("durationchange"));
      f.frames.show(4);
      assert.equal(f.canvas.hidden, duration === 170.01, "duration " + duration);
    }
    assert.equal(f.calls.length, hosted ? 2 : 0);
    f.frames.dispose();
    window.dispatchEvent(new Event("pagehide"));
  }
});

test("a different file, source, episode, viewer or revoked preview grant cannot inherit saved server pixels", async () => {
  for (const kind of ["edition", "address", "installation", "episode", "viewer", "grant", "addons"]) {
    const first = fixture();
    first.frames.show(10);
    await until(() => !first.canvas.hidden);
    first.frames.dispose();
    if (kind === "viewer") window.dispatchEvent(new Event("vortx:profile-changed"));
    if (kind === "grant") previewEditor("viewer").stop();
    if (kind === "addons") window.dispatchEvent(new Event("vortx:addons-changed"));
    const other = fixture({ ...(kind === "installation" ? { identity: ["show", "installed B"] } :
      kind === "episode" ? { ep: { ...episode, id: "tt1111111:1:3", episode: 3 } } :
      kind === "edition" ? { row: { ...media, behaviorHints: { ...media.behaviorHints, videoSize: 4100 } } } :
      kind === "address" ? { row: { ...media, url: "https://different.invalid/film.mp4" } } : {}),
      reply: () => { throw Error("fixture miss"); } });
    try {
      other.frames.show(10);
      await until(() => other.calls.length > 0 || !other.canvas.hidden);
      assert.equal(other.calls.length, 1, kind);
      assert.equal(other.canvas.hidden, true, kind);
    } finally { other.frames.dispose(); window.dispatchEvent(new Event("pagehide")); }
  }
});

test("old local frames are never available to another viewer, file, output, density or protected interval", () => {
  for (const kind of ["viewer", "addons", "address", "installation", "edition", "dimensions", "density", "scene", "hidden", "off", "drm", "storage"]) {
    const f = fixture({ allow: false });
    f.sample();
    if (kind === "drm") f.video.dispatchEvent(new Event("waitingforkey"));
    f.frames.dispose();
    if (kind === "viewer") window.dispatchEvent(new Event("vortx:profile-changed"));
    if (kind === "storage") window.dispatchEvent(Object.assign(new Event("storage"), { key: "vortx.web.activeProfile.v1" }));
    if (kind === "addons") window.dispatchEvent(new Event("vortx:addons-changed"));
    if (kind === "hidden") window.dispatchEvent(new Event("pagehide"));
    const other = fixture({ allow: false, captureLocal: kind !== "off",
      ...(kind === "installation" ? { identity: ["show", "installed B"] } :
      kind === "edition" ? { row: { ...media, behaviorHints: { ...media.behaviorHints, videoSize: 4100 } } } :
      kind === "address" ? { row: { ...media, url: "https://different.invalid/film.mp4" } } :
      kind === "density" ? { options: { density: "light" } } : kind === "scene" ? { options: { allow: (a,b) => !(a < 3.5 && 3.5 < b) } } : {}) });
    if (kind === "dimensions") other.video.videoWidth = 800;
    other.frames.show(4);
    assert.ok(other.canvas.hidden, kind);
    other.frames.dispose();
    window.dispatchEvent(new Event("pagehide"));
  }
});

test("a corrected duration cannot keep a revoked local picture on screen", () => {
  const f = fixture({ allow: false });
  try {
    f.sample();
    f.frames.show(4);
    assert.equal(f.canvas.hidden, false);
    f.revoke();
    f.video.duration = 20.01;
    f.video.dispatchEvent(new Event("durationchange"));
    assert.ok(f.canvas.hidden);
    assert.equal(f.canvas.width, 0);
  } finally { f.frames.dispose(); }
});

test("a pending cached decode follows a moving seek target but never a revoked or protected target", async () => {
  for (const change of ["move", "profile", "scene"]) {
    const first = fixture();
    first.frames.show(3);
    await until(() => !first.canvas.hidden);
    first.frames.dispose();
    let resolve;
    const next = fixture({ decode: image => new Promise(done => { resolve = () => done(image); }),
      options: { allow: (a, b) => change !== "scene" || !(a < 18 && b > 17) } });
    try {
      next.frames.show(3);
      await until(() => !!resolve);
      next.frames.show(13);
      if (change === "profile") window.dispatchEvent(new Event("vortx:profile-changed"));
      resolve();
      await tick();
      assert.equal(next.decoded.length, 1);
      assert.deepEqual(next.calls, []);
      if (change === "move") {
        assert.equal(next.canvas.hidden, false);
        assert.equal(next.draws.length, 1);
        assert.equal(next.draws[0][1], 160);
      } else assert.ok(next.canvas.hidden);
    } finally { next.frames.dispose(); window.dispatchEvent(new Event("pagehide")); }
  }
});
