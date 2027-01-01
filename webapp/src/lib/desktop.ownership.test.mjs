import "./fixtures/desktopImports.mjs";
import test, { after, afterEach, beforeEach } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { stripTypeScriptTypes } from "node:module";

// Actual desktop lane and actual close/source-switch functions. Only shell, transport and DOM sinks
// are fixtures. No native process, server, media playback, provider or account is contacted.
const previousTauri = globalThis.__TAURI__;
const previousFetch = globalThis.fetch;
const calls = [];
const creates = [];
const gates = [];
const requests = [];
const stops = [];
let prepare = async () => ({ ok: true });
let nativePlay = async () => null;
globalThis.fetch = async (url, options) => {
  creates.push([url, options]);
  return prepare(url, options);
};
globalThis.__TAURI__ = {
  core: {
    invoke: async (command, args) => {
      calls.push([command, args]);
      if (command === "server_base_url") return "http://127.0.0.1:54321";
      if (command === "mpv_play") return nativePlay(args);
      return null;
    },
  },
};
globalThis.location = { origin: "https://web.vortx.tv" };
const desktop = await import("./desktop.ts");
const { hasArchive } = await import("./archiveSource.ts");
const { isUsenetDirect } = await import("./usenetReleaseMemory.ts");
const HASH = "0123456789abcdef0123456789abcdef01234567";

function deferred(value = undefined) {
  let resolve;
  const promise = new Promise((done) => { resolve = done; });
  const gate = { promise, resolve: (result = value) => resolve(result) };
  gates.push(gate);
  return gate;
}
function request(stream = { infoHash: HASH, fileIdx: 0 }, context = { id: "tt5", type: "movie" }) {
  const pending = desktop.playTorrent(stream, 0, context);
  requests.push(pending);
  void pending.catch(() => undefined);
  return pending;
}
function releaseNative() {
  const stopped = desktop.stopTorrent();
  stops.push(stopped);
}
async function waitFor(ready) {
  for (let i = 0; i < 100 && !ready(); i++) await new Promise((done) => setImmediate(done));
  assert.ok(ready(), "fixture must reach the awaited production boundary");
}
function productionFunction(path, start, end, scope, result) {
  const source = readFileSync(new URL(path, import.meta.url), "utf8");
  const offset = source.indexOf(start), limit = source.indexOf(end, offset);
  assert.ok(offset >= 0 && limit > offset, "production extraction boundaries remain exact");
  const js = stripTypeScriptTypes(source.slice(offset, limit).replace(/^export /, ""), { mode: "strip" });
  return Function(...Object.keys(scope), js + "\nreturn " + result + ";")(...Object.values(scope));
}
function closePlayer() {
  const close = productionFunction("./player.ts", "export function close(): void {", "/** Whether the player overlay is currently open.", {
    nativePlaybackOwned: desktop.nativePlaybackOwned,
    nativePlaybackActive: desktop.nativePlaybackActive,
    nativePlayer: { releaseNative },
    el: () => null,
    teardownMedia: () => undefined,
    endSessionMemory: () => undefined,
    document: { fullscreenElement: null },
    PLAYER_HOST_ID: "player",
    controller: null,
    playerLauncher: null,
    manualAudio: null,
    playToken: 0,
    sourceGen: 0,
    sessionFallbacks: [],
    sessionIndex: 0,
    sessionOptions: {},
    sessionProgressAdmission: () => true,
  }, "close");
  close();
}
function httpSourcePlayer(played) {
  let linkPosition = 37;
  const sourcePreferences = () => ({ hideUnknownSize: false, hideUnknownAudio: false, guardAutoQuality: false });
  return productionFunction("../views/detail.ts", "async function playStream(", "/** The episode that follows", {
    state: null,
    titleTracks: () => undefined,
    liveLocks: () => ({ restricted: false }),
    hasArchive,
    isUsenetDirect,
    isPlayerOpen: () => false,
    playNative: (...args) => played.push(args),
    detailActionToken: 0,
    captureProgressAdmission: () => () => true,
    activeProfile: () => ({ id: "fixture" }),
    isSchedule: () => false,
    sourceAnchor: () => null,
    admittedGroups: () => [],
    desktop,
    torrentMovie: productionFunction("../views/detail.ts", "function torrentMovie(", "// Cache only within this Detail", {}, "torrentMovie"),
    isTorrent: productionFunction("./streamRanking.ts", "export function isTorrent(", "/** A playable stream:", { hasArchive }, "isTorrent"),
    sourcePreferences,
    sourceRules: productionFunction("../views/detail.ts", "function sourceRules(", "/** The all-sources list:", { sourcePreferences }, "sourceRules"),
    releaseNative,
    rankedFiltered: () => [],
    continuityGroups: () => [],
    releases: () => undefined,
    rememberSourceOutcome: () => undefined,
    playbackFallbacks: () => [],
    getSettings: () => ({ sourceOrder: ["debrid", "usenet", "torrent", "direct"] }),
    play: (...args) => { played.push(args); return Promise.resolve(); },
    currentPlayToken: () => 0,
    useLinkOffer: () => {
      const position = linkPosition;
      linkPosition = undefined;
      return position;
    },
  }, "playStream");
}

beforeEach(async () => {
  prepare = async () => ({ ok: true });
  nativePlay = async () => null;
  await desktop.stopTorrent();
  assert.equal(await desktop.primeTorrentServer(), true);
  calls.length = 0; creates.length = 0; gates.length = 0; requests.length = 0; stops.length = 0;
});
afterEach(async () => {
  for (const gate of gates) gate.resolve();
  await Promise.allSettled([...requests, ...stops]);
  await desktop.stopTorrent();
});
after(() => {
  if (previousTauri === undefined) delete globalThis.__TAURI__;
  else globalThis.__TAURI__ = previousTauri;
  globalThis.fetch = previousFetch;
});

test("a rejected file cannot revoke a pending start or stop a running native session", async () => {
  const creating = deferred({ ok: true });
  prepare = () => creating.promise;
  const pending = request();
  await waitFor(() => creates.length === 1);
  const rejected = request({ infoHash: HASH }, { id: "tt5", type: "series" });
  creating.resolve();
  assert.equal(await pending, true);
  assert.equal(await rejected, false);
  assert.equal(desktop.nativePlaybackActive(), true);
  const before = calls.slice();
  for (const stream of [{ infoHash: HASH, fileIdx: "0" }, { infoHash: [], fileIdx: 0 }, { infoHash: HASH, fileIdx: null }]) {
    assert.equal(await request(stream), false);
    assert.equal(desktop.nativePlaybackActive(), true);
  }
  assert.deepEqual(calls, before);
  assert.equal(creates.length, 1);
});

test("queued playback uses the exact hash, index and trackers admitted before the first await", async () => {
  const stream = { infoHash: HASH, fileIdx: 0, sources: ["tracker:https://first.invalid/announce"] };
  const pending = request(stream);
  stream.infoHash = "b".repeat(40);
  stream.fileIdx = 17;
  stream.sources[0] = "tracker:https://second.invalid/announce";
  assert.equal(await pending, true);
  assert.equal(calls.find(([command]) => command === "mpv_play")[1].url, `http://127.0.0.1:54321/${HASH}/0`);
  assert.equal(creates[0][0], `http://127.0.0.1:54321/${HASH}/create`);
  assert.equal(JSON.parse(creates[0][1].body).peerSearch.sources[0], "tracker:https://first.invalid/announce");
});

test("closing the actual player revokes deferred native preparation before mpv starts", async () => {
  const creating = deferred({ ok: true });
  prepare = () => creating.promise;
  const playing = request();
  assert.equal(desktop.nativePlaybackOwned(), true, "request admission owns teardown immediately");
  assert.equal(desktop.nativePlaybackActive(), false);
  await waitFor(() => creates.length === 1);
  await desktop.setNativePaused(true); await desktop.seekNative(10);
  assert.equal(calls.some(([name]) => name === "mpv_set_paused" || name === "mpv_seek_relative"), false,
    "pending ownership never grants active transport controls");
  closePlayer();
  assert.equal(desktop.nativePlaybackOwned(), false, "close revokes pending ownership synchronously");
  creating.resolve();
  assert.equal(await playing, false);
  await Promise.all(stops);
  assert.equal(calls.some(([name]) => name === "mpv_play"), false);
});

test("an actual HTTP source switch revokes native preparation without awaiting the lane", async () => {
  const creating = deferred({ ok: true });
  prepare = () => creating.promise;
  const native = request();
  await waitFor(() => creates.length === 1);
  const played = [];
  const switchSource = httpSourcePlayer(played);
  assert.equal(desktop.isDesktop(), true);
  await switchSource({ infoHash: HASH, fileIdx: "0" });
  assert.equal(desktop.nativePlaybackOwned(), true, "an invalid file cannot revoke the pending owner");
  assert.equal(played.length, 0);
  assert.equal(creates.length, 1);
  const switching = switchSource({ url: "https://media.invalid/new.mp4" });
  assert.equal(played.length, 1, "in-page play stays in the synchronous user-activation path");
  assert.equal(played[0][0], "https://media.invalid/new.mp4");
  assert.equal(played[0][2].startSeconds, 37, "the rejected file did not consume the link time");
  assert.equal(desktop.nativePlaybackOwned(), false);
  assert.equal(desktop.nativePlaybackActive(), false);
  creating.resolve();
  assert.equal(await native, false);
  await switching; await Promise.all(stops);
  assert.equal(calls.some(([name]) => name === "mpv_play"), false);
});

test("closing during an in-flight mpv command stops its late result in the same lane", async () => {
  const starting = deferred();
  nativePlay = () => starting.promise;
  const native = request();
  await waitFor(() => calls.some(([name]) => name === "mpv_play"));
  assert.equal(desktop.nativePlaybackOwned(), true);
  assert.equal(desktop.nativePlaybackActive(), false);
  closePlayer();
  assert.equal(desktop.nativePlaybackOwned(), false);
  starting.resolve();
  assert.equal(await native, false);
  await Promise.all(stops);
  const names = calls.map(([name]) => name);
  assert.ok(names.slice(names.indexOf("mpv_play") + 1).includes("mpv_stop"), "late native start is retired");
  assert.equal(desktop.nativePlaybackActive(), false);
  assert.equal(desktop.nativePlaybackOwned(), false);
});

test("an older preparation finally cannot clear a newer pending generation", async () => {
  const first = deferred({ ok: true }), second = deferred({ ok: true });
  prepare = () => creates.length === 1 ? first.promise : second.promise;
  const older = request();
  await waitFor(() => creates.length === 1);
  const newer = request({ infoHash: HASH, fileIdx: 2 });
  first.resolve();
  assert.equal(await older, false);
  await waitFor(() => creates.length === 2);
  assert.equal(desktop.nativePlaybackOwned(), true);
  assert.equal(desktop.nativePlaybackActive(), false);
  second.resolve();
  assert.equal(await newer, true);
  assert.equal(desktop.nativePlaybackActive(), true);
  assert.equal(desktop.nativePlaybackOwned(), true);
  assert.equal(calls.filter(([name]) => name === "mpv_play").length, 1);
  assert.equal(calls.find(([name]) => name === "mpv_play")[1].url.endsWith("/2"), true);
});

test("close followed by a new request preserves the new owner after an old native command settles", async () => {
  const firstStart = deferred(), secondPrepare = deferred({ ok: true });
  prepare = () => creates.length === 1 ? Promise.resolve({ ok: true }) : secondPrepare.promise;
  nativePlay = (args) => args.url.endsWith("/0") ? firstStart.promise : Promise.resolve(null);
  const older = request();
  await waitFor(() => calls.some(([name]) => name === "mpv_play"));
  closePlayer();
  const newer = request({ infoHash: HASH, fileIdx: 3 });
  assert.equal(desktop.nativePlaybackOwned(), true);
  firstStart.resolve();
  assert.equal(await older, false);
  await waitFor(() => creates.length === 2);
  assert.equal(desktop.nativePlaybackOwned(), true, "old finally/queued stop must not clear the new pending owner");
  assert.equal(desktop.nativePlaybackActive(), false);
  secondPrepare.resolve();
  assert.equal(await newer, true);
  assert.equal(desktop.nativePlaybackActive(), true);
  assert.equal(calls.filter(([name]) => name === "mpv_play").at(-1)[1].url.endsWith("/3"), true);
});

test("a failed current native command releases pending ownership without granting controls", async () => {
  nativePlay = async () => { throw new Error("synthetic native command failure"); };
  await assert.rejects(request(), /synthetic native command failure/);
  assert.equal(desktop.nativePlaybackOwned(), false);
  assert.equal(desktop.nativePlaybackActive(), false);
});

test("declared protection is held before the desktop or browser file handoff", async () => {
  const played = [], select = httpSourcePlayer(played);
  await select({ infoHash: HASH, fileIdx: 0, behaviorHints: { drm: {} } });
  await select({ url: "https://media.invalid/one.mp4", licenseUrl: "opaque" });
  assert.deepEqual([calls.length, creates.length, played.length], [0, 0, 0]);
});

test("direct calls cannot start a browser or native handoff from an archive descriptor", async () => {
  const played = [], select = httpSourcePlayer(played);
  for (const key of ["rarUrls", "zipUrls", "7zipUrls", "tgzUrls", "tarUrls"]) {
    await select({ infoHash: HASH, fileIdx: 0, [key]: null });
    await select({ url: "https://media.invalid/one.mp4", [key]: [["opaque-part", 2]] });
  }
  assert.deepEqual([calls.length, creates.length, played.length], [0, 0, 0]);
});
