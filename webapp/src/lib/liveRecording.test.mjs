import assert from "node:assert/strict";
import { test } from "node:test";
import { deferred } from "./auth-adoption.fixtures.mjs";

const url = "https://watch.example/live/news.m3u8";
const list = (start = 3, names = ["a", "b"]) => "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXT-X-MEDIA-SEQUENCE:" + start +
  "\n" + names.map(name => "#EXTINF:4,\n" + name + ".ts\n").join("");
const core = () => import("./liveRecording.ts");

// A single-program transport stream, with a PMT and an AVC PES start.
export function packets() {
  const data = new Uint8Array(188 * 3).fill(255);
  data.set([0x47, 0x40, 0, 16, 0, 0, 0xb0, 13, 0, 1, 0xc1, 0, 0, 0, 1, 0xe1, 0, 0xe8, 0xf9, 0x5e, 0x7d]);
  data.set([0x47, 0x41, 0, 16, 0, 2, 0xb0, 18, 0, 1, 0xc1, 0, 0, 0xe1, 1, 0xf0, 0,
    0x1b, 0xe1, 1, 0xf0, 0, 0x4f, 0xc4, 0x3d, 0x1b], 188);
  data.set([0x47, 0x41, 1, 16, 0, 0, 1, 0xe0, 0, 0, 0x80, 0x80, 5, 0x21, 0, 1, 0, 1, 0, 0, 1, 0x65], 376);
  return data;
}

test("only the approved direct, plain live rendition and same-origin segment paths qualify", async () => {
  const { parseLive, recordingAddress } = await core();
  assert.equal(recordingAddress(url), true);
  for (const raw of ["http://a.example/a.m3u8", url + "?auth=1", url + "#x", "https://x@y.example/a.m3u8",
    "https://localhost/a.m3u8", "https://1.2.3.4/a.m3u8", "https://a.example:123/a.m3u8",
    "https://a.example/live/alice/pass/1.m3u8", "https://a.example/alice/hunter2/1.m3u8",
    "https://a.example/opaqueAccountId/1.m3u8", "https://a.example/" + "x".repeat(50) + ".m3u8"])
    assert.equal(recordingAddress(raw), false, raw);
  const result = parseLive(list(), url);
  assert.deepEqual(result.segments, [{ seq: 3, duration: 4, url: "https://watch.example/live/a.ts" },
    { seq: 4, duration: 4, url: "https://watch.example/live/b.ts" }]);
  for (const bad of ["#EXT-X-KEY:METHOD=NONE", "#EXT-X-SESSION-KEY:METHOD=AES-128", "#EXT-X-ENDLIST",
    "#EXT-X-STREAM-INF:BANDWIDTH=1000", "#EXT-X-MAP:URI=init", "#EXT-X-DISCONTINUITY", "#EXT-X-GAP",
    "#EXT-X-BYTERANGE:40", "#EXT-X-TARGETDURATION:4", "#EXT-X-MEDIA-SEQUENCE:5", "#EXT-X-PART:DURATION=2"])
    assert.throws(() => parseLive(list() + bad, url), bad);
  for (const bad of ["https://other.example/a.ts", "//other.example/a.ts", "/alice/hunter2/a.ts", "/account/a.ts", "../a.ts", "%2E%2e/a.ts", "part.m4s", "a.ts?",
    "a.ts?sig=X", "a.ts#t", "b.ts", "a\\b.ts", "a.ts\nextra.ts", ""]) assert.throws(() => parseLive(list().replace("a.ts", bad), url), bad);
  for (const bad of [list().replace("4,", "40,"), list().replace("4,", "0,"), list().replace(/#EXT-X-MEDIA-SEQUENCE:3\n/, ""),
    list().replace(/#EXT-X-TARGETDURATION:4\n/, ""), list(Number.MAX_SAFE_INTEGER), "#EXTM3U\n"]) assert.throws(() => parseLive(bad, url));
});

test("a sync byte alone cannot admit encrypted, malformed or non-video TS payloads", async () => {
  const { clearTransport } = await core();
  assert.equal(clearTransport(packets()), true);
  assert.equal(clearTransport(packets().subarray(1)), false);
  assert.equal(clearTransport(new Uint8Array(188 * 4).fill(0x47)), false);
  for (const [i, value] of [[376, 0], [3, 0x90], [379, 0x50], [377, 0x81], [191, 0], [205, 0xf],
    [380, 9], [386, 0x90], [208, 0xf1]]) {
    const data = packets(); data[i] = value;
    assert.equal(clearTransport(data), false, String(i));
  }
});

function response(data, address, properties = {}) {
  const r = new Response(data, { headers: { "content-type": typeof data === "string" ? "application/vnd.apple.mpegurl" : "video/mp2t" } });
  for (const [key, value] of Object.entries({ url: address, ...properties })) Object.defineProperty(r, key, { value });
  return r;
}

test("one foreground reader gets a segment once, rejects gaps, reuse and missing or redirected media", async t => {
  const { LiveReader } = await core();
  const received = [], requests = [];
  const gate = new AbortController();
  let source = list(), active = true, override;
  t.mock.method(globalThis, "fetch", async (address, options) => {
    assert.equal(options.credentials, "omit");
    assert.equal(options.redirect, "error");
    assert.equal(options.cache, "no-store");
    assert.equal(options.referrerPolicy, "no-referrer");
    requests.push(address);
    return override ? override(address) : response(address === url ? source : packets(), address);
  });
  const read = new LiveReader(url, gate.signal, () => active);
  const poll = () => read.poll(async part => received.push(part.seq));
  assert.equal(await poll(), 4);
  await poll();
  source = list(4, ["b", "c", "d"]);
  await poll();
  assert.deepEqual(received, [4, 5, 6]);
  assert.equal(requests.filter(r => r.endsWith(".ts")).length, 3);
  for (const bad of [list(6, ["e", "f"]), list(8, ["h"]), list(3), list(7, ["c"])]) {
    source = bad;
    await assert.rejects(poll);
  }
  for (const props of [{ redirected: true }, { url: "https://other.example/s.m3u8" }, { status: 206 }, { type: "opaque" }]) {
    override = a => response(list(7, ["e"]), a, props);
    await assert.rejects(poll);
  }
  override = a => response(a === url ? list(7, ["e"]) : new Uint8Array(188), a);
  await assert.rejects(poll);
  const pending = deferred();
  override = a => a === url ? response(list(7, ["e"]), a) : pending.promise;
  const late = poll();
  await new Promise(resolve => setImmediate(resolve));
  active = false;
  pending.resolve(response(packets(), "https://watch.example/live/e.ts"));
  await assert.rejects(late);
  const count = requests.length;
  await assert.rejects(poll);
  assert.equal(requests.length, count);
  assert.deepEqual(received, [4, 5, 6]);
});

test("rolling eviction and local replay serve copies only within the current authorised window", async () => {
  const { LiveRing, recordingLoader, replayPlaylist } = await core();
  const ring = new LiveRing(8, packets().byteLength * 3);
  for (let i = 0; i < 30; i++) ring.push({ seq: i, duration: 4, data: packets() });
  assert.equal(ring.seconds, 8);
  assert.equal(ring.bytes, packets().byteLength * 2);
  assert.deepEqual(ring.parts.map(p => p.seq), [28, 29]);
  const capped = new LiveRing(1800, packets().byteLength);
  for (let i = 0; i < 4; i++) capped.push({ seq: i, duration: 4, data: packets() });
  assert.equal(capped.seconds, 4);
  assert.throws(() => capped.push({ seq: 7, duration: 4, data: packets() }));
  let active = true;
  const Loader = recordingLoader(url, () => replayPlaylist(ring.parts, 4, true), async i => ring.read(i), () => active);
  const load = (type, address) => new Promise((resolve, reject) => {
    const loader = new Loader();
    loader.load({ type, url: address }, {}, {
      onSuccess(data) { resolve(data.data); }, onError() { reject(new Error("unavailable")); },
    });
  });
  const text = await load("level", url);
  assert.match(text, /MEDIA-SEQUENCE:28/);
  assert.doesNotMatch(text, /ENDLIST|https:|example/);
  assert.match(replayPlaylist(ring.parts, 4, false), /ENDLIST/);
  const path = new URL(text.split("\n").find(l => l.endsWith(".ts")), url).href;
  const bytes = new Uint8Array(await load("media-fragment", path));
  bytes.fill(0);
  assert.deepEqual(ring.read(28), packets());
  await assert.rejects(load("media-fragment", "https://other.example/28.ts"));
  ring.push({ seq: 30, duration: 4, data: packets() });
  await assert.rejects(load("media-fragment", path));
  active = false;
  await assert.rejects(load("level", url));
  ring.clear();
  assert.equal(ring.bytes, 0);
  assert.equal(ring.seconds, 0);
});

test("credential-shaped paths and exposed provider prohibitions never reach storage", async t => {
  const { LiveReader } = await core();
  let denyAt, header, accepted = 0;
  t.mock.method(globalThis, "fetch", async address => {
    const result = response(address === url ? list() : packets(), address);
    if (denyAt === (address === url ? "playlist" : "segment")) result.headers.set(header, "false");
    return result;
  });
  for (denyAt of ["playlist", "segment"]) for (header of ["X-Recordable", "X-Allow-Recording"]) {
    const reader = new LiveReader(url, new AbortController().signal, () => true);
    await assert.rejects(reader.poll(async () => { accepted++; }));
  }
  assert.equal(accepted, 0);
});

test("HLS response playback refusals and zero connection limits stop even a single reader", async () => {
  const { recordingHeaders } = await import("./liveGuide.ts");
  for (const [key, value] of [["X-Allow-Playback", "false"], ["X-Max-Connections", "0"],
    ["X-Stream-Limit", "-1"], ["X-Max-Concurrent-Streams", "unavailable"]]) {
    assert.equal(recordingHeaders(name => name === key ? value : null), false, key);
  }
  assert.equal(recordingHeaders(name => name === "X-Max-Connections" ? "1" : null), true);
});

test("an earlier denial covers the whole dated segment and prevents ambiguous undated grabs", async t => {
  const { LiveReader, parseLive } = await core();
  const { recordingVeto } = await import("./liveGuide.ts");
  const time = Date.parse("2026-12-01T12:00:00Z");
  const veto = recordingVeto([{ recordable: false, released: new Date(time).toISOString() },
    { released: new Date(time + 8000).toISOString() }]);
  const dated = start => list().replace("#EXTINF:", "#EXT-X-PROGRAM-DATE-TIME:" + new Date(start).toISOString() + "\n#EXTINF:");
  let source, hits = 0, accepted = [];
  t.mock.method(globalThis, "fetch", async address => {
    if (address !== url) hits++;
    return response(address === url ? source : packets(), address);
  });
  const read = () => new LiveReader(url, new AbortController().signal, () => true, (start, end) => !veto(start, end))
    .poll(async part => accepted.push(part.start));
  for (source of [list(), dated(time - 5000), dated(time + 1000)]) await assert.rejects(read());
  assert.equal(hits, 0);
  source = dated(time + 4000);
  await read();
  assert.deepEqual(accepted, [time + 8000]);
  assert.throws(() => parseLive(source.replace("2026-12-01", "2026-02-31"), url));
  assert.throws(() => parseLive(source.replace("b.ts", "#EXT-X-PROGRAM-DATE-TIME:2026-12-01T12:32:52Z\nb.ts"), url));
});

test("negative capture and protection headers, wrong MIME and redirect metadata fail before accepting a part", async t => {
  const { LiveReader } = await core();
  let at, key, value, stored = 0;
  t.mock.method(globalThis, "fetch", async address => {
    const result = response(address === url ? list() : packets(), address);
    if (at === (address === url ? "playlist" : "part")) result.headers.set(key, value);
    return result;
  });
  for (at of ["playlist", "part"]) for ([key, value] of [["X-No-Record", "true"], ["X-No-Recording", "true"],
    ["X-DRM", "true"], ["X-Encrypted", "true"], ["X-Allow-Capture", "false"], ["X-Can-Record", "false"],
    ["X-No-Time-Shift", "true"], ["X-Recording-Allowed", "false"], ["X-Allow-DVR", "false"],
    ["X-Restricted", "true"], ["X-Private", "true"], ["Content-Type", "text/html"], ["Location", "https://other.invalid/"]]) {
    const reader = new LiveReader(url, new AbortController().signal, () => true);
    await assert.rejects(reader.poll(async () => { stored++; }), key);
  }
  assert.equal(stored, 0);
});

test("recording download timing uses only the accepted segment read", async t => {
  const { LiveReader } = await core();
  let wall = 1000;
  t.mock.method(performance, "now", () => wall);
  t.mock.method(globalThis, "fetch", async address => {
    wall += address === url ? 700 : 250;
    return response(address === url ? list() : packets(), address);
  });
  const seen = [];
  await new LiveReader(url, new AbortController().signal, () => true)
    .poll(async (part, _, elapsed) => seen.push([part.data.length, elapsed]));
  assert.deepEqual(seen, [[564, 250]]);
});
