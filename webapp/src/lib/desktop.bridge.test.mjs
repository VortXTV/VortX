import "./fixtures/desktopImports.mjs";
import { test, beforeEach, afterEach } from "node:test";
import assert from "node:assert/strict";
const desktop = await import("./desktop.ts");

const base = "http://127.0.0.1:8342";
const stream = { infoHash: "f".repeat(40), fileIdx: 3 };
const methods = ["mpv_play", "mpv_stop", "mpv_set_paused", "mpv_seek_relative", "mpv_status"];
const reply = { contract: 1, base, methods };
const calls = [];
const shell = (response = reply) => ({ core: { async invoke(name, args) {
  calls.push([name, args]);
  if (name === "server_base_url") return response;
  if (name === "mpv_play") return "53";
  if (name === "mpv_status") return { state: "playing" };
} } });
const originalFetch = globalThis.fetch;
beforeEach(() => {
  globalThis.location = { origin: "https://web.vortx.tv" };
  globalThis.__TAURI__ = shell();
  globalThis.fetch = async () => { throw Error("unexpected request"); };
  calls.length = 0;
});
afterEach(async () => {
  await desktop.stopTorrent();
  delete globalThis.location;
  delete globalThis.__TAURI__;
  globalThis.fetch = originalFetch;
});

test("ordinary browsers, unknown origins and unsupported methods cannot discover a loopback service", async () => {
  const known = globalThis.location.origin;
  for (const origin of ["https://web.vortx.tv.example", "http://web.vortx.tv", "null", "https://another.invalid", undefined]) {
    globalThis.location.origin = origin;
    globalThis.__TAURI__ = shell(base);
    assert.equal(desktop.isDesktop(), false);
    assert.equal(await desktop.primeTorrentServer(), false);
    assert.equal(desktop.torrentUrl(stream), null);
  }
  globalThis.location.origin = known;
  for (const bridge of [undefined, {}, { core: { invoke: "not a function" } }]) {
    globalThis.__TAURI__ = bridge;
    assert.equal(await desktop.primeTorrentServer(), false);
  }
  assert.equal(calls.length, 0);
});

test("the declared transport is narrow, accepts exact legacy replies and never uses web storage", async () => {
  const original = Object.getOwnPropertyDescriptor(globalThis, "localStorage");
  Object.defineProperty(globalThis, "localStorage", { get() { throw Error("storage blocked"); }, configurable: true });
  try {
    for (const valid of [reply, base]) {
      globalThis.__TAURI__ = shell(valid);
      assert.equal(await desktop.primeTorrentServer(), true);
      assert.deepEqual(calls.at(-1), ["server_base_url", { contract: 1 }]);
      assert.equal(desktop.torrentUrl(stream), base + "/" + stream.infoHash + "/3");
    }
    for (const invalid of [[base], null, { ...reply, contract: 2 }, { ...reply, contract: "1" },
      { ...reply, methods: methods.slice(1) }, { ...reply, methods: [] }, { ...reply, base: [base] },
      { ...reply, base: base + "/media" }, { ...reply, base: "http://127.0.0.1:00123" }]) {
      globalThis.__TAURI__ = shell(invalid);
      assert.equal(await desktop.primeTorrentServer(), false);
      assert.equal(desktop.torrentUrl(stream), null);
    }
  } finally {
    if (original) Object.defineProperty(globalThis, "localStorage", original);
    else delete globalThis.localStorage;
  }
});

test("later discovery wins even if a previous result arrives late or the shell disappears", async () => {
  const deferred = Promise.withResolvers();
  globalThis.__TAURI__ = shell(deferred.promise);
  const older = desktop.primeTorrentServer();
  globalThis.__TAURI__ = shell(base);
  assert.equal(await desktop.primeTorrentServer(), true);
  deferred.resolve("http://127.0.0.1:9001");
  assert.equal(await older, false);
  assert.equal(desktop.torrentUrl(stream), base + "/" + stream.infoHash + "/3");
  delete globalThis.__TAURI__;
  assert.equal(desktop.torrentsAvailable(), false);
  assert.equal(await desktop.playTorrent(stream), false);
  assert.equal(calls.length, 2);
});

test("unresponsive shell discovery times out and never reactivates a late result", async t => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const response = Promise.withResolvers();
  globalThis.__TAURI__ = shell(response.promise);
  const getting = desktop.primeTorrentServer();
  t.mock.timers.tick(3100);
  response.resolve(base);
  assert.equal(await getting, false);
  assert.equal(desktop.torrentsAvailable(), false);
});

test("replacing the shell while preparing never forwards the old file or controls to its successor", async () => {
  const pending = Promise.withResolvers(), capture = Promise.withResolvers();
  globalThis.__TAURI__ = shell(base);
  assert.equal(await desktop.primeTorrentServer(), true);
  globalThis.fetch = (_, options) => { capture.resolve(options); return pending.promise; };
  const playing = desktop.playTorrent(stream);
  const request = await capture.promise;
  const next = [];
  globalThis.__TAURI__ = { core: { invoke: async command => next.push(command) } };
  pending.resolve({ ok: true });
  assert.equal(await playing, false);
  await desktop.setNativePaused(true);
  await desktop.stopTorrent();
  assert.deepEqual(next, []);
  assert.equal(request.redirect, "error");
  assert.equal(request.credentials, "omit");
  assert.equal(request.referrerPolicy, "no-referrer");
});

test("stopping aborts an outstanding discovery post and suppresses the late play command", async () => {
  const pending = Promise.withResolvers(), capture = Promise.withResolvers();
  globalThis.__TAURI__ = shell(base);
  assert.equal(await desktop.primeTorrentServer(), true);
  globalThis.fetch = (_, options) => { capture.resolve(options); return pending.promise; };
  const playing = desktop.playTorrent(stream);
  const request = await capture.promise;
  const stopped = desktop.stopTorrent();
  pending.resolve({ ok: true });
  assert.equal(await playing, false);
  await stopped;
  assert.equal(request.signal?.aborted, true);
  assert.equal(calls.some(([command]) => command === "mpv_play"), false);
});

test("a versioned native session ignores malformed and retired progress and stops once", async () => {
  let progress;
  const seen = [];
  globalThis.__TAURI__.event = { async listen(name, handler) {
    assert.equal(name, "vortx://player-progress");
    progress = handler;
    return () => {};
  } };
  globalThis.fetch = async () => ({ ok: true });
  assert.equal(await desktop.primeTorrentServer(), true);
  assert.equal(await desktop.playTorrent(stream), true);
  const off = await desktop.onNativeProgress(value => seen.push(value));
  for (const positionMs of [undefined, -1, 5000.5, 21000, Infinity, "9900"]) {
    progress({ payload: { sessionId:"53", positionMs, durationMs: 10000 } });
  }
  for (const sessionId of ["52", 53, "", undefined]) {
    progress({ payload: { sessionId, positionMs: 9900, durationMs: 10000 } });
  }
  assert.equal(seen.length, 0, "a queued event from the previous play must not credit this file");
  progress({ payload: { sessionId:"53", positionMs: 9900, durationMs: 10000 } });
  assert.equal(seen.length, 1);
  assert.equal((await desktop.nativeStatus()).state, "playing");
  calls.length = 0;
  await Promise.all([desktop.stopTorrent(), desktop.stopTorrent()]);
  progress({ payload: { sessionId:"53", positionMs: 10000, durationMs: 10000 } });
  assert.equal(seen.length, 1);
  assert.deepEqual(calls.map(([name]) => name), ["mpv_stop"]);
  off();
});

test("the native command boundary follows the published desktop manifest", async () => {
  const { readFile } = await import("node:fs/promises");
  const config = JSON.parse(await readFile(new URL("../../../desktop/src-tauri/capabilities/default.json", import.meta.url)));
  assert.deepEqual(config.remote.urls, [globalThis.location.origin + "/*"]);
  assert.deepEqual(config.windows, ["main"]);
  for (const name of ["server_base_url", ...methods]) {
    assert.ok(config.permissions.includes("allow-" + name.replaceAll("_", "-")));
  }
});

test("a repeated startup check cannot strand a playing session or invalidate its controls", async () => {
  globalThis.fetch = async () => ({ ok:true });
  assert.equal(await desktop.primeTorrentServer(), true);
  assert.equal(await desktop.playTorrent(stream), true);
  assert.equal(await desktop.primeTorrentServer(), true);
  assert.equal(desktop.nativePlaybackOwned(), true);
  await desktop.setNativePaused(true);
  assert.equal(calls.at(-1)[0], "mpv_set_paused");
});

test("only negotiated replay capabilities can address the exact active session", async () => {
  globalThis.fetch = async () => ({ ok: true });
  const extras = ["mpv_replay_position", "mpv_set_replay_range", "mpv_step_frame"];
  for (const advertised of [base, reply, { ...reply, methods: methods.concat(extras.slice(1)) }]) {
    globalThis.__TAURI__ = shell(advertised);
    assert.ok(await desktop.primeTorrentServer());
    assert.ok(await desktop.playTorrent(stream));
    assert.equal(desktop.captureNativeReplay(), undefined);
    await desktop.stopTorrent();
  }
  globalThis.__TAURI__ = shell({ ...reply, methods: methods.concat(extras) });
  const invoke = globalThis.__TAURI__.core.invoke;
  let position;
  globalThis.__TAURI__.core.invoke = async (name, args) => {
    await Promise.resolve();
    const value = await invoke(name, args);
    if (name === "mpv_replay_position") return position;
    return value;
  };
  assert.ok(await desktop.primeTorrentServer());
  assert.equal(desktop.captureNativeReplay(), undefined);
  assert.ok(await desktop.playTorrent(stream));
  const replay = desktop.captureNativeReplay();
  const good = { positionMs: 30123, durationMs: 600000, paused: true };
  for (position of [null, {}, { ...good, positionMs: -1 }, { ...good, durationMs: NaN },
    { ...good, positionMs: 700000 }, { ...good, paused: 1 }, { ...good, positionMs: 1.5 }]) {
    assert.equal(await replay.position(), null);
  }
  position = { ...good, private: "ignored" };
  assert.deepEqual(await replay.position(), good);
  for (const extra of [{ startMs: 2000 }, { startMs: 1000, endMs: 2000 }, { startMs: 1000, endMs: 590000 }]) {
    position = { ...good, ...extra };
    assert.equal(await replay.position(), null);
  }
  position = { ...good, startMs: 1000, endMs: 49000 };
  assert.deepEqual(await replay.position(), position);
  assert.deepEqual(calls.at(-1), ["mpv_replay_position", { sessionId: "53" }]);
  for (const args of [[-1, 5000], [null, 5000], [1, null], [0, 1999], [0, Infinity], [0, 3000.5]]) {
    const count = calls.length;
    assert.equal(await replay.range(...args), false);
    assert.equal(calls.length, count);
  }
  assert.ok(await replay.range(0, 2500));
  assert.deepEqual(calls.at(-1), ["mpv_set_replay_range", { sessionId: "53", startMs: 0, endMs: 2500 }]);
  assert.ok(await replay.range(null, null));
  assert.deepEqual(calls.at(-1), ["mpv_set_replay_range", { sessionId: "53", startMs: null, endMs: null }]);
  assert.ok(await replay.step());
  assert.deepEqual(calls.at(-1), ["mpv_step_frame", { sessionId: "53" }]);
  const late = Promise.withResolvers();
  position = late.promise;
  const read = replay.position();
  await desktop.stopTorrent();
  assert.ok(await desktop.playTorrent(stream));
  late.resolve(good);
  assert.equal(await read, null, "even a reused session number cannot restore a retired reader");
  const count = calls.length;
  assert.equal(await replay.range(0, 5000), false);
  assert.equal(await replay.step(), false);
  assert.equal(calls.length, count);
  const captured = desktop.captureNativeReplay();
  globalThis.__TAURI__ = shell({ ...reply, methods: methods.concat(extras) });
  assert.equal(await captured.step(), false);
  assert.equal(await captured.position(), null);
  assert.equal(calls.length, count);
});

test("sound preferences require a negotiated native contract and cannot follow a replacement file", async () => {
  const preferences = { ceiling: 60, night: true, codecs: 5 };
  const requested = () => preferences;
  assert.equal(await desktop.primeTorrentServer(), true);
  assert.equal(desktop.nativeSoundAvailable(), false);
  globalThis.__TAURI__ = shell({ ...reply, sound: 1 });
  assert.equal(await desktop.primeTorrentServer(), true);
  assert.equal(desktop.nativeSoundAvailable(), true);
  globalThis.fetch = async () => ({ ok: true });
  assert.ok(await desktop.playTorrent(stream, 0, undefined, undefined, undefined, requested));
  assert.deepEqual(calls.at(-1)[1].sound, preferences);
  const current = desktop.captureNativeSound();
  const initial = calls.length;
  assert.equal(await current({ ...preferences, codecs: 16 }), false);
  assert.equal(calls.length, initial, "unknown receiver flags never reach the shell");
  assert.equal(await current({ ...preferences, night: false }), true);
  assert.deepEqual(calls.at(-1), ["mpv_play", { contract: 1, sessionId: "53", sound: { ...preferences, night: false } }]);
  await desktop.stopTorrent();
  assert.equal(await current(preferences), false);
  assert.equal(calls.at(-1)[0], "mpv_stop");
  assert.equal(desktop.captureNativeSound(), undefined);
});

test("native subtitle format is optional, whitelisted, and tied to the selected inventory", async () => {
  const row = { kind: "sub", id: 3, language: "", selected: true, default: false,
    original: false, forced: false, commentary: false, descriptive: false, sdh: false };
  let result = [row];
  globalThis.fetch = async () => ({ ok: true });
  globalThis.__TAURI__ = shell({ ...reply, methods: [...methods, "mpv_tracks", "mpv_choose_track"] });
  const invoke = globalThis.__TAURI__.core.invoke;
  globalThis.__TAURI__.core.invoke = async (name, args) => {
    if (name === "mpv_tracks") return structuredClone(result);
    if (name === "mpv_choose_track") {
      assert.deepEqual(args.expected, result);
      return result.map(r => ({...r, selected: false}));
    }
    return invoke(name, args);
  };
  assert.ok(await desktop.primeTorrentServer());
  assert.ok(await desktop.playTorrent(stream));
  const bridge = desktop.captureNativeTracks();
  assert.deepEqual(await bridge.read(), [row]);
  for (const format of ["PGS", "DVB", "VobSub", "SRT", "ASS", "TX3G", "WebVTT"]) {
    result = [{ ...row, format }];
    const seen = await bridge.read();
    assert.deepEqual(seen, result);
    assert.throws(() => { seen[0].format = "https://private.invalid/file"; }, TypeError);
    assert.throws(() => { seen[0].locator = "private"; }, TypeError);
    assert.throws(() => { seen.push({ ...row, label: "private" }); }, TypeError);
    assert.equal((await bridge.select(seen, "sub", 0))[0].selected, false);
  }
  for (const extra of [{ format: "https://private.invalid/sub" }, { format: "PGS", label: "private" },
    { format: "SRT", kind: "audio" }, { format: [] }, { format: null }, { locator: "private" }]) {
    result = [{ ...row, ...extra }];
    assert.equal(await bridge.read(), null);
  }
});
