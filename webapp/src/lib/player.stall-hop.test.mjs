import { test, mock } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";

// The web player's watch over a source that stops loading, and its call to prepare the next episode. A source that
// sits buffering with no progress hands over, once per play and never in a load's first seconds, to a later source
// at or above the picture playing that is not a P2P torrent, at the same place. Separately, the next episode is
// asked for at forty percent and once more near the credits.
const state = globalThis.__playerStallHop = { controls: [], toasts: [], outcomes: [], hls: [] };
const mocks = {
  "hls.js": `
    export const ErrorTypes = { NETWORK_ERROR: "network", MEDIA_ERROR: "media" };
    export default class Hls {
      static Events = { MEDIA_ATTACHED: "attached", ERROR: "error" };
      static isSupported() { return true; }
      constructor() { this.handlers = new Map(); globalThis.__playerStallHop.hls.push(this); }
      loadSource(url) { this.url = url; } attachMedia(video) { this.media = this.video = video; video.src = "blob:https://media.test/local"; }
      levels = [];
      on(event, handler) { this.handlers.set(event, handler); } startLoad() {} recoverMediaError() {} destroy() {}
    }`,
  "./dom": "export const el = () => globalThis.__playerStallHop.host;",
  "./store": "export const cwPosition = () => globalThis.__playerStallHop.saved ?? 0; export const recordProgress = (_, at, ...args) => { globalThis.__playerStallHop.progress?.push(at); globalThis.__playerStallHop.frames?.push([at, args[6]]); }; export const captureProgressAdmission = () => Object.assign(() => true, { confirmedPosition: globalThis.__playerStallHop.confirmedPosition, confirmed: globalThis.__playerStallHop.confirmed });",
  "./settings": "export const onBrowserPermissionsChange = () => () => {}; export const getSettings = () => ({ skipStep: 10, subtitlesMode: 'off', subtitleLang: '' });",
  "./desktop": "export const nativePlaybackOwned = () => false;",
  "./nativePlayer": "export const releaseNative = () => {};",
  "./subtitleTimingStore": "export const timingKey = () => null; export const loadTiming = () => null; export const saveTiming = () => {};",
  "./playerControls": `export function mountControls(host, video, ctx) {
    const s = globalThis.__playerStallHop;
    const control = { ctx, video, episodeEnds: 0, atEpisodeEnd(next) { this.episodeEnds++; next(); },
      setHls() {}, dispose() {}, refreshSubtitles() {}, setTimingStatus() {}, setAutoMuted() {},
      consumeAutoMuted() { return false; }, toast(msg) { s.toasts.push(msg); }, timingNotice() {}, notice() {}, setSkipSegments() {},
      gamepadTarget() { return video; }, gamepad(event) { return event.action === "sources" && !!ctx.onShowSources?.(); },
      isPrompting() { return false; },
      dismissSurface() { return false; } };
    s.controls.push(control); return control;
  }`,
};
registerHooks({ resolve(specifier, context, next) {
  if (mocks[specifier] && /\/player\.ts$/.test(context.parentURL ?? "")) return { url: "data:text/javascript," + encodeURIComponent(mocks[specifier]), shortCircuit: true };
  if (/^\.\/[\w-]+$/.test(specifier) && /\/(player|trailerPlayback|liveLocks|trackPreferences|subtitleLanguageFilter|preparedEpisodeVideo|usenetReleaseMemory|subtitleCues|subtitleFile|subtitleTiming|seriesSubtitles|streamSubtitles|addon|detailCredits|castMatches|liveGuide|nativeProfileEvents|watchHistoryDevice|familyPicker|filmOrder|series|libraryTime|skip|store|profiles|settings|themeFile)\.ts$/.test(context.parentURL ?? "")) {
    return { url: new URL(specifier + ".ts", context.parentURL).href, shortCircuit: true };
  }
  if (/^\.\/[\w-]+$/.test(specifier) && /\/(seasonSubtitles|seasonSubtitleStore|series|viewerLocal|titleSkip)\.ts$/.test(context.parentURL ?? "")) {
    return { url: new URL(specifier + ".ts", context.parentURL).href, shortCircuit: true };
  }
  return next(specifier, context);
} });

class Video extends EventTarget {
  constructor() {
    super();
    Object.assign(this, { kind: "video", currentTime: 0, duration: 3600, muted: false, volume: 1, textTracks: [], paused: false,
      ended: false, readyState: 0, videoWidth: 0, videoHeight: 0 });
  }
  setAttribute() {} removeAttribute() {} load() {} canPlayType() { return ""; }
  appendChild() {} play() { this.paused = false; return Promise.resolve(); } pause() { this.paused = true; }
}
class Node extends EventTarget {
  children = [];
  appendChild(child) { this.children.push(child); }
  remove() { state.host.children = state.host.children.filter(child => child !== this); }
  contains(node) { return this.children.includes(node); }
  focus() { document.activeElement = this; }
  click() { this.dispatchEvent(new Event("click")); }
  constructor(tag) { super(); this.tag = tag; this.textContent = ""; this.attributes = {}; this.style = {}; }
  setAttribute(name, value) { this.attributes[name] = value; }
}
const classes = new Set(["hidden"]);
state.host = Object.assign(new EventTarget(), { children: [], classList: { add: (value) => classes.add(value), remove: (value) => classes.delete(value), contains: (value) => classes.has(value) },
  setAttribute() {}, appendChild(child) { this.children.push(child); },
  querySelector(selector) { return selector === "video" ? this.children.find((child) => child.kind === "video") ?? null : null; },
});
Object.defineProperty(state.host, "innerHTML", { set() { this.children = []; } });
globalThis.HTMLElement = class extends EventTarget {};
globalThis.document = new EventTarget();
document.createElement = (tag) => {
  if (tag === "track") return { track: { mode: "disabled" }, addEventListener() {} };
  if (tag === "video") return new Video();
  return new Node(tag);
};
// The player reads its timers through window; resolve them at call time so the mocked clock drives them.
globalThis.window = new EventTarget();
for (const name of ["setTimeout", "clearTimeout", "setInterval", "clearInterval"]) window[name] = (...args) => globalThis[name](...args);
Object.defineProperty(globalThis, "navigator", { configurable: true, value: { userAgent: "Chrome" } });
const player = await import("./player.ts");

const S = 1000;
const facts = (entries) => new Map(entries.map(([url, resolution, p2p = false]) => [url, { resolution, p2p }]));
const current = () => state.controls.at(-1).video;
const settle = async () => { for (let i = 0; i < 5; i++) await Promise.resolve(); };

/** Play the current source for `seconds`, one second at a time, with data in hand. */
function playFor(seconds) {
  const video = current();
  video.readyState = 4;
  for (let i = 0; i < seconds; i++) {
    video.currentTime += 1;
    mock.timers.tick(S);
  }
}
/** Hold the current source still, buffering, for `seconds`. */
function stallFor(seconds) {
  current().readyState = 2;
  for (let i = 0; i < seconds; i++) mock.timers.tick(S);
}

function withClock(run) {
  return async () => {
    mock.timers.enable({ apis: ["setInterval", "setTimeout", "Date"], now: 1_000_000 });
    state.toasts = [];
    try {
      await run();
    } finally {
      player.close();
      delete state.saved;
      delete state.progress;
      delete state.confirmedPosition;
      delete state.confirmed;
      delete state.frames;
      mock.timers.reset();
    }
  };
}

const CHAIN = ["https://media.test/a-1080.mp4", "https://media.test/b-720.mp4", "https://media.test/c-1080.mp4", "https://media.test/d-2160.mp4"];
const CHAIN_FACTS = facts([[CHAIN[0], 1080], [CHAIN[1], 720], [CHAIN[2], 1080], [CHAIN[3], 2160]]);

test("controller delivery belongs to the mounted player and expires at a replacement or close", withClock(async () => {
  let shown = 0;
  const event = { action: "sources" };
  await player.play(CHAIN[0], "Episode", { fallbacks: CHAIN, onShowSources: () => { shown++; return true; } });
  const first = current();
  const old = state.controls.at(-1).ctx.onShowSources;
  assert.equal(player.playerGamepadTarget(), first);
  assert.equal(player.handlePlayerGamepad(event), true);
  assert.equal(current(), first, "the command cannot try the next file");
  await player.play(CHAIN[1], "Another title");
  assert.notEqual(player.playerGamepadTarget(), first);
  assert.equal(old(), false);
  assert.equal(player.handlePlayerGamepad(event), false);
  assert.equal(shown, 1);
  player.close();
  assert.equal(player.playerGamepadTarget(), null);
  assert.equal(player.handlePlayerGamepad(event), false);
}));

test("a source buffering with no progress hands over to the next source at or above its picture, at the same place", withClock(async () => {
  await player.play(CHAIN[0], "Episode", { fallbacks: CHAIN, sourceFacts: CHAIN_FACTS });
  const first = current();
  playFor(120);
  stallFor(29);
  assert.equal(current(), first, "not before the stall time");
  stallFor(1);
  await settle();
  const second = current();
  assert.notEqual(second, first);
  assert.equal(second.src, CHAIN[2], "the 720p source is passed over");
  second.dispatchEvent(new Event("loadedmetadata"));
  assert.equal(second.currentTime, 120, "playback picks up where it stopped");
  assert.deepEqual(state.toasts, ["That source stopped loading. Switched to another source."]);
  // Later automatic retries must also respect the stalled picture. Only the viewer can choose 720p.
  second.dispatchEvent(new Event("error"));
  await settle();
  assert.equal(current().src, CHAIN[3]);
  current().dispatchEvent(new Event("error"));
  assert.equal(current().src, CHAIN[3], "no safe automatic retry remains");
  state.controls.at(-1).ctx.onTryNextSource();
  assert.equal(current().src, CHAIN[1], "the skipped source is still available by hand");
}));

for (const failure of ["decode", "silent"]) {
  test(`a ${failure} failure after a stall never retries P2P, unknown or lower sources automatically`, withClock(async () => {
    const chain = ["start", "torrent", "unlabelled", "missing", "hop", "lower", "safe"].map((id) => `https://media.test/${id}.mp4`);
    const sourceFacts = facts([[chain[0], 1080], [chain[1], 2160, true], [chain[2], null],
      [chain[4], 2160], [chain[5], 1080], [chain[6], 2160]]);
    await player.play(chain[0], "Episode", { fallbacks: chain, sourceFacts });
    playFor(60);
    stallFor(30);
    await settle();
    assert.equal(current().src, chain[4]);
    Object.assign(current(), { videoWidth: 3840, videoHeight: 2160, webkitAudioDecodedByteCount: 0 });
    current().dispatchEvent(new Event("playing"));
    if (failure === "silent") playFor(3);
    else current().dispatchEvent(new Event("error"));
    await settle();
    assert.equal(current().src, chain[6]);
    current().dispatchEvent(new Event("error"));
    assert.equal(current().src, chain[6]);
    for (const at of [1, 2, 3, 5]) {
      state.controls.at(-1).ctx.onTryNextSource();
      assert.equal(current().src, chain[at]);
    }
  }));
}

test("an ended event from a retired source cannot trigger the current episode's next action", withClock(async () => {
  let next = 0;
  const item = { id: "series", name: "Episode", type: "series" };
  await player.play(CHAIN[0], "Episode", { item, fallbacks: CHAIN, sourceFacts: CHAIN_FACTS, onNextEpisode: () => next++ });
  const retired = current();
  playFor(60);
  stallFor(30);
  const active = state.controls.at(-1);
  assert.notEqual(active.video, retired);
  Object.assign(retired, { currentTime: retired.duration, ended: true });
  retired.dispatchEvent(new Event("ended"));
  assert.equal(active.episodeEnds, 0);
  assert.equal(next, 0);
  Object.assign(current(), { currentTime: current().duration, ended: true });
  current().dispatchEvent(new Event("ended"));
  assert.equal(active.episodeEnds, 1);
  assert.equal(next, 1);
}));

test("the switch is announced to screen readers", withClock(async () => {
  await player.play(CHAIN[0], "Episode", { fallbacks: CHAIN, sourceFacts: CHAIN_FACTS });
  playFor(60);
  stallFor(30);
  await settle();
  mock.timers.tick(S);
  const region = state.host.children.find((child) => child.attributes?.role === "status");
  assert.ok(region, "a polite status region is in the player");
  assert.equal(region.attributes["aria-live"], "polite");
  assert.equal(region.textContent, "That source stopped loading. Switched to another source.");
}));

test("a load gets its grace: a source that never starts is not left in its first seconds", withClock(async () => {
  await player.play(CHAIN[0], "Episode", { fallbacks: CHAIN, sourceFacts: CHAIN_FACTS });
  const first = current();
  stallFor(44);
  await settle();
  assert.equal(current(), first);
  stallFor(1);
  await settle();
  assert.equal(current().src, CHAIN[2]);
}));

test("a stalled Detail start returns to Sources once without switching an unmeasured release", withClock(async () => {
  for (const action of ["wait", "pause", "retire", "disable"]) {
    let currentOwner = true, retry = true;
    const choices = [];
    await player.play(CHAIN[0], "Movie", {
      fallbacks: CHAIN, sourceFacts: CHAIN_FACTS, badSourceAutoRetry: () => retry,
      continuity: { minimumHeight: null, minimumFloor: null, current: () => currentOwner, automatic: () => true,
        measured() { assert.fail("no picture yet"); }, audioChanged() {}, choose(reason) { choices.push(reason); } },
    });
    const first = current();
    first.duration = NaN;
    stallFor(44);
    assert.deepEqual(choices, []);
    if (action === "pause") first.pause();
    if (action === "retire") currentOwner = false;
    if (action === "disable") retry = false;
    stallFor(1);
    await settle();
    const expected = action === "wait" ? ["stall"] : [];
    assert.deepEqual(choices, expected, action);
    stallFor(60);
    assert.deepEqual(choices, expected, action);
    assert.equal(current(), first);
    assert.equal(first.src, CHAIN[0]);
    player.close();
  }
}));

test("a seek is a new load with its own grace", withClock(async () => {
  await player.play(CHAIN[0], "Episode", { fallbacks: CHAIN, sourceFacts: CHAIN_FACTS });
  const first = current();
  playFor(300);
  first.currentTime = 1800;
  first.dispatchEvent(new Event("seeking"));
  stallFor(44);
  await settle();
  assert.equal(current(), first);
  stallFor(1);
  await settle();
  assert.notEqual(current(), first);
}));

test("at most one hop per play: a second stall keeps the source it moved to", withClock(async () => {
  await player.play(CHAIN[0], "Episode", { fallbacks: CHAIN, sourceFacts: CHAIN_FACTS });
  playFor(60);
  stallFor(30);
  await settle();
  const second = current();
  second.dispatchEvent(new Event("loadedmetadata"));
  playFor(60);
  stallFor(300);
  await settle();
  assert.equal(current(), second);
  assert.equal(state.toasts.length, 1);
  // A new play is a new allowance.
  await player.play(CHAIN[0], "Episode", { fallbacks: CHAIN, sourceFacts: CHAIN_FACTS });
  playFor(60);
  stallFor(30);
  await settle();
  assert.equal(current().src, CHAIN[2]);
}));

test("never to a P2P torrent, a lower picture or an unlabelled source: with none of those it keeps waiting", withClock(async () => {
  const chain = ["https://media.test/a.mp4", "https://media.test/b.mp4", "https://media.test/c.mp4", "https://media.test/d.mp4"];
  await player.play(chain[0], "Episode", {
    fallbacks: chain,
    sourceFacts: facts([[chain[0], 1080], [chain[1], 720], [chain[2], null], [chain[3], 2160, true]]),
  });
  const first = current();
  playFor(60);
  stallFor(300);
  await settle();
  assert.equal(current(), first);
  assert.deepEqual(state.toasts, []);
}));

test("the decoded picture counts when the label is missing, and with nothing known there is no hop", withClock(async () => {
  const chain = ["https://media.test/a.mp4", "https://media.test/b.mp4", "https://media.test/c.mp4"];
  const sourceFacts = facts([[chain[0], null], [chain[1], 720], [chain[2], 1080]]);
  await player.play(chain[0], "Episode", { fallbacks: chain, sourceFacts });
  Object.assign(current(), { videoWidth: 1920, videoHeight: 800 });
  playFor(60);
  stallFor(30);
  await settle();
  assert.equal(current().src, chain[2], "a scope 1080p picture hands over to 1080p, not 720p");

  await player.play(chain[0], "Episode", { fallbacks: chain, sourceFacts });
  const blind = current();
  playFor(60);
  stallFor(300);
  await settle();
  assert.equal(current(), blind);
}));

test("a paused source and one still making progress are never left", withClock(async () => {
  await player.play(CHAIN[0], "Episode", { fallbacks: CHAIN, sourceFacts: CHAIN_FACTS });
  const first = current();
  playFor(60);
  first.pause();
  stallFor(600);
  await settle();
  assert.equal(current(), first);
  first.paused = false;
  first.readyState = 2;
  for (let i = 0; i < 600; i++) {
    first.currentTime += 0.5; // slow, but moving
    mock.timers.tick(S);
  }
  await settle();
  assert.equal(current(), first);
}));

test("an offline browser keeps its source, and a reconnect gets a fresh grace before any hand over", withClock(async () => {
  await player.play(CHAIN[0], "Episode", { fallbacks: CHAIN, sourceFacts: CHAIN_FACTS });
  const first = current();
  playFor(600);
  navigator.onLine = false;
  try {
    stallFor(600);
    await settle();
    assert.equal(current(), first, "a dropped connection says nothing about the source, so it is kept");
    assert.deepEqual(state.toasts, []);
  } finally {
    navigator.onLine = true;
  }
  stallFor(44);
  await settle();
  assert.equal(current(), first, "back online, the source gets a load's grace to pick up again");
  stallFor(1);
  await settle();
  assert.equal(current().src, CHAIN[2], "a source still stuck after that hands over as usual");
}));

test("a stall in a source's last seconds keeps waiting rather than starting the episode again elsewhere", withClock(async () => {
  await player.play(CHAIN[0], "Episode", { fallbacks: CHAIN, sourceFacts: CHAIN_FACTS });
  const first = current();
  first.currentTime = 3480;
  playFor(117); // three seconds left of an hour
  stallFor(300);
  await settle();
  assert.equal(current(), first);
  assert.deepEqual(state.toasts, []);

  // Further from the end the hand over still happens, and the new source picks up at the same place.
  await player.play(CHAIN[0], "Episode", { fallbacks: CHAIN, sourceFacts: CHAIN_FACTS });
  current().currentTime = 3480;
  playFor(109); // eleven seconds left
  stallFor(30);
  await settle();
  const second = current();
  assert.equal(second.src, CHAIN[2]);
  second.dispatchEvent(new Event("loadedmetadata"));
  assert.equal(second.currentTime, 3589);
}));

test("closing the player ends the watch", withClock(async () => {
  await player.play(CHAIN[0], "Episode", { fallbacks: CHAIN, sourceFacts: CHAIN_FACTS });
  playFor(60);
  const before = state.controls.length;
  player.close();
  stallFor(600);
  await settle();
  assert.equal(state.controls.length, before);
  assert.deepEqual(state.toasts, []);
}));

test("without facts about its sources a play is never moved by a stall", withClock(async () => {
  await player.play(CHAIN[0], "Episode", { fallbacks: CHAIN });
  const first = current();
  playFor(60);
  stallFor(600);
  await settle();
  assert.equal(current(), first);
}));

test("offline waits without spending the preparation request, then mobile can prepare with Save data on", withClock(async () => {
  const prior = globalThis.localStorage;
  globalThis.localStorage = { getItem: key => key === "vortx.network-use.v1" ? "always" : null };
  try {
    let calls = 0;
    await player.play(CHAIN[0], "Episode", { onPrepareNextEpisode: () => { calls++; } });
    const video = current();
    video.duration = 1000;
    video.currentTime = 500;
    navigator.onLine = false;
    video.dispatchEvent(new Event("timeupdate"));
    assert.equal(calls, 0);
    navigator.onLine = true;
    navigator.connection = { type: "cellular", metered: true };
    video.dispatchEvent(new Event("timeupdate"));
    assert.equal(calls, 1);
  } finally {
    delete navigator.connection;
    navigator.onLine = true;
    globalThis.localStorage = prior;
  }
}));

for (const action of ["early", "late", "press", "key", "rewind", "replacement"]) {
  test("an account spot preserves the viewer's choice on " + action, withClock(async () => {
    let answer;
    state.confirmedPosition = () => answer;
    state.progress = [];
    const item = { id: "tt77", type: "movie", name: "Movie" };
    await player.play(CHAIN[0], "Movie", { item, fallbacks: CHAIN });
    const video = current();
    video.readyState = 4;
    video.currentSrc = video.src;
    video.dispatchEvent(new Event("loadedmetadata"));
    const at = action === "early" ? 30 : action === "press" || action === "key" ? 5 : 31;
    video.currentTime = at;
    if (action === "press") state.host.dispatchEvent(new Event("pointerdown"));
    if (action === "key") document.dispatchEvent(new Event("keydown"));
    answer = 100;
    window.dispatchEvent(new Event("vortx:playback-viewer-checked"));
    assert.equal(video.currentTime, action === "early" ? 100 : at);
    if (action === "replacement") {
      video.dispatchEvent(new Event("error"));
      await settle();
      assert.notEqual(current(), video);
      current().readyState = 4;
      current().dispatchEvent(new Event("loadedmetadata"));
      assert.equal(current().currentTime, at);
    }
    const move = (time) => {
      current().currentTime = time;
      mock.timers.tick(6 * S);
      current().dispatchEvent(new Event("timeupdate"));
    };
    move(40);
    assert.deepEqual(state.progress, [], "leave the higher spot intact");
    if (action === "rewind") {
      state.controls.at(-1).ctx.onViewerSeek(20);
      move(20);
      assert.deepEqual(state.progress, [20]);
    } else {
      move(101);
      assert.deepEqual(state.progress, [101]);
    }
  }));
}

test("the next episode is asked for once at forty percent and once more near the credits", withClock(async () => {
  let calls = 0;
  await player.play(CHAIN[0], "Episode", { fallbacks: CHAIN, onPrepareNextEpisode: () => { calls += 1; } });
  const video = current();
  video.duration = 1000;
  const at = (position) => { video.currentTime = position; video.dispatchEvent(new Event("timeupdate")); };
  at(399);
  assert.equal(calls, 0);
  at(400);
  at(450);
  assert.equal(calls, 1);
  // A fallback is the same play: it does not ask again.
  video.dispatchEvent(new Event("error"));
  await settle();
  const fallback = current();
  fallback.duration = 1000;
  fallback.currentTime = 500;
  fallback.dispatchEvent(new Event("timeupdate"));
  assert.equal(calls, 1);
  fallback.currentTime = 900;
  fallback.dispatchEvent(new Event("timeupdate"));
  fallback.currentTime = 950;
  fallback.dispatchEvent(new Event("timeupdate"));
  assert.equal(calls, 2);
  // A new play asks again; an observer that throws never stops playback.
  await player.play(CHAIN[0], "Episode", { onPrepareNextEpisode: () => { calls += 1; throw new Error("observer"); } });
  current().duration = 1000;
  current().currentTime = 400;
  current().dispatchEvent(new Event("timeupdate"));
  assert.equal(calls, 3);
}));

test("a seek straight to the credits asks once, not twice", withClock(async () => {
  let calls = 0;
  await player.play(CHAIN[0], "Episode", { onPrepareNextEpisode: () => { calls += 1; } });
  current().duration = 1000;
  current().currentTime = 950;
  current().dispatchEvent(new Event("timeupdate"));
  current().dispatchEvent(new Event("timeupdate"));
  assert.equal(calls, 1);
}));

test("a file source reports its decoded picture with its first frame; an adaptive stream does not", withClock(async () => {
  const outcomes = [];
  const onSourceOutcome = (url, outcome) => outcomes.push({ url, outcome });
  await player.play("https://media.test/file.mp4", "Episode", { onSourceOutcome });
  Object.assign(current(), { videoWidth: 1920, videoHeight: 1080 });
  current().dispatchEvent(new Event("playing"));
  assert.deepEqual(outcomes.at(-1), { url: "https://media.test/file.mp4", outcome: { kind: "played", width: 1920, height: 1080 } });

  await player.play("https://media.test/live.m3u8", "Episode", { onSourceOutcome });
  Object.assign(current(), { videoWidth: 640, videoHeight: 360 });
  current().dispatchEvent(new Event("playing"));
  assert.deepEqual(outcomes.at(-1), { url: "https://media.test/live.m3u8", outcome: { kind: "played" } });
}));

const prompt = () => state.host.children.find(node => node.attributes?.role === "group");
const button = name => prompt()?.children.find(node => !node.hidden && node.textContent === name);
async function interrupted(overrides = {}) {
  const run = { live: true, offered: 0, played: [], chosen: 0 };
  const continuity = {
    current: () => run.live, automatic: () => true, minimumHeight: null, minimumFloor: null,
    measured() {}, audioChanged() {}, choose() { run.chosen++; },
    reviewLower(url, height) {
      assert.equal(url, CHAIN[0]);
      assert.equal(height, 1080);
      run.offered++;
      return { resolution: 720, current: () => run.live, play: seconds => run.played.push(seconds) };
    },
  };
  await player.play(CHAIN[0], "Episode", { item: { id: "series", name: "Episode", type: "series", resumeId: "series:1:2" },
    sourceFacts: CHAIN_FACTS, continuity, ...overrides });
  Object.assign(current(), { videoWidth: 1920, videoHeight: 1080 });
  current().dispatchEvent(new Event("playing"));
  playFor(60);
  return run;
}

test("Back dismisses a quality review without closing the menu underneath", withClock(async () => {
  const run = await interrupted();
  const control = state.controls.at(-1);
  let dismissed = 0;
  control.dismissSurface = () => { dismissed++; return true; };
  stallFor(8); playFor(2); stallFor(8);
  button("Review 720p").click();
  assert.equal(player.dismissPlayerSurface(), true);
  assert.equal(prompt(), undefined);
  assert.equal(dismissed, 0);
  assert.deepEqual(run.played, []);
  assert.equal(player.dismissPlayerSurface(), true);
  assert.equal(dismissed, 1);
}));

test("two separate buffering spells offer a review, then only explicit Play can change the picture", withClock(async () => {
  const run = await interrupted();
  const first = current();
  stallFor(11);
  assert.equal(prompt(), undefined);
  playFor(3); stallFor(7);
  const offer = button("Review 720p");
  assert.ok(offer);
  assert.notEqual(document.activeElement, offer);
  offer.focus();
  assert.deepEqual(run.played, []);
  offer.click();
  assert.deepEqual(run.played, []);
  assert.equal(current(), first);
  assert.equal(run.offered, 1);
  const play = button("Play 720p");
  play.click(); play.click();
  assert.deepEqual(run.played, [63]);
  assert.equal(prompt(), undefined);
}));

test("one long interruption, a seek, offline, pause, live media or no progress never proves repeated stalls", withClock(async () => {
  for (const transition of ["one", "seek", "offline", "pause", "live", "hidden", "credits"]) {
    const run = await interrupted();
    const vid = current();
    stallFor(9);
    if (transition === "one") stallFor(75);
    else {
      if (transition === "seek") vid.dispatchEvent(new Event("seeking"));
      if (transition === "offline") navigator.onLine = false;
      if (transition === "pause") vid.paused = true;
      if (transition === "live") vid.duration = Infinity;
      if (transition === "hidden") document.hidden = true;
      if (transition === "credits") vid.currentTime = vid.duration - 9;
      playFor(3); stallFor(9);
    }
    navigator.onLine = true;
    document.hidden = false;
    assert.equal(run.offered, 0, transition);
    assert.equal(run.chosen, transition === "one" ? 1 : 0, transition);
    assert.equal(current(), vid);
  }
}));

test("dismissal, Escape, expiry, owner retirement and a replacement all invalidate old offer presses", withClock(async () => {
  for (const action of ["keep", "escape", "back", "expire", "owner", "seek", "offline", "replace", "pause", "resumed", "captions"]) {
    const run = await interrupted();
    stallFor(8); playFor(2); stallFor(8);
    button("Review 720p").click();
    const confirm = button("Play 720p");
    assert.equal(player.playerGamepadTarget(), null, "the review owns the player until dismissed");
    assert.equal(player.handlePlayerGamepad({ action: "sources" }), false);
    if (action === "keep") button("Keep watching").click();
    if (action === "escape") document.dispatchEvent(Object.assign(new Event("keydown"), { key: "Escape" }));
    if (action === "back") assert.equal(player.dismissPlayerSurface(), true);
    if (action === "expire") stallFor(48);
    if (action === "owner") run.live = false;
    if (action === "seek") current().dispatchEvent(new Event("seeking"));
    if (action === "offline") navigator.onLine = false;
    if (action === "replace") await player.play(CHAIN[3], "Another episode");
    if (action === "pause") current().paused = true;
    if (action === "resumed") playFor(2);
    if (action === "captions") state.controls.at(-1).ctx.onSelectSubtitle(null);
    confirm.click();
    navigator.onLine = true;
    assert.deepEqual(run.played, [], action);
    assert.equal(prompt(), undefined, action);
    assert.equal(run.chosen, 0, action);
    playFor(8); stallFor(8); playFor(2); stallFor(8);
    assert.equal(run.offered, 1, action);
  }
}));

test("a safe automatic mirror has priority over offering a lower picture", withClock(async () => {
  const run = await interrupted({ fallbacks: CHAIN });
  stallFor(8); playFor(2); stallFor(8);
  assert.equal(run.offered, 0);
  stallFor(22);
  assert.equal(current().src, CHAIN[2]);
  assert.deepEqual(run.played, []);
}));

test("a sustained stall still returns to choices after a dismissed lower offer", withClock(async () => {
  const run = await interrupted();
  stallFor(8); playFor(2); stallFor(35);
  assert.equal(run.chosen, 0);
  button("Keep watching").click();
  stallFor(29);
  assert.equal(run.chosen, 0);
  stallFor(1);
  assert.equal(run.chosen, 1);
  assert.equal(run.offered, 1);
  assert.deepEqual(run.played, []);
}));

test("a late autoplay rejection cannot mute a successor or restart a retired video", withClock(async () => {
  const prior = Video.prototype.play;
  let reject, attempts = 0;
  Video.prototype.play = function() {
    if (++attempts === 1) return new Promise((_, fail) => { reject = fail; });
    return prior.call(this);
  };
  try {
    await player.play(CHAIN[0], "Lower");
    const old = current();
    await player.play(CHAIN[1], "New");
    let muted = 0;
    state.controls.at(-1).setAutoMuted = () => muted++;
    reject(new Error("retired"));
    await settle();
    assert.deepEqual([muted, attempts, old.muted], [0, 2, false]);
  } finally { Video.prototype.play = prior; }
}));

for (const failure of ["decode", "silent", "stall"]) {
  test("switching off retry during playback stops automatic recovery after " + failure, withClock(async () => {
    let enabled = true, choices = 0;
    await player.play(CHAIN[0], "Episode", {
      fallbacks: CHAIN, sourceFacts: CHAIN_FACTS, badSourceAutoRetry: () => enabled,
      continuity: { minimumHeight: null, minimumFloor: null, current: () => true, automatic: () => true,
        measured() {}, audioChanged() {}, choose() { choices++; } },
    });
    const first = current();
    Object.assign(first, { videoWidth: 1920, videoHeight: 1080 });
    if (failure === "silent") first.webkitAudioDecodedByteCount = 0;
    first.dispatchEvent(new Event("playing"));
    enabled = false;
    playFor(failure === "stall" ? 60 : 3);
    if (failure === "stall") stallFor(31);
    if (failure === "decode") first.dispatchEvent(new Event("error"));
    await settle();
    assert.equal(current(), first);
    assert.deepEqual(state.toasts, []);
    assert.equal(choices, failure === "decode" ? 1 : 0);
    const before = choices;
    state.controls.at(-1).ctx.onTryNextSource();
    assert.equal(choices, before + 1, "the manual chooser stays available");
  }));
}

test("retry on still skips lower sources and off still allows an explicit manual pick", withClock(async () => {
  await interrupted({ fallbacks: CHAIN, badSourceAutoRetry: () => true });
  current().dispatchEvent(new Event("error"));
  assert.equal(current().src, CHAIN[2]);
  await player.play(CHAIN[0], "Episode", { fallbacks: CHAIN, sourceFacts: CHAIN_FACTS, badSourceAutoRetry: () => false });
  state.controls.at(-1).ctx.onTryNextSource();
  assert.equal(current().src, CHAIN[1]);
}));

test("retry off still lets a viewer review and confirm a lower resolution after repeated buffering", withClock(async () => {
  const run = await interrupted({ fallbacks: CHAIN, badSourceAutoRetry: () => false });
  stallFor(11);
  playFor(3);
  stallFor(7);
  button("Review 720p").click();
  assert.deepEqual(run.played, []);
  button("Play 720p").click();
  assert.deepEqual(run.played, [63]);
}));

async function openingPlaylist(mode = "Next") {
  const run = { current:true, enabled:true, automatic:true, choices:0, reads:[], outcomes:[] };
  const url = "https://media.test/episode.m3u8";
  const movie = mode === "movie";
  await player.play(url, "Episode", {
    item: {type:movie ? "movie" : "series", id:"show", name:"Episode", resumeId:movie ? "show" : "show:1:2"},
    episodeStart:movie ? undefined : "next", live:mode === "live",
    fallbacks:[url, CHAIN[1]], sourceFacts:facts([[url,1080],[CHAIN[1],720]]),
    onSourceOutcome:(_,outcome) => run.outcomes.push(outcome),
    badSourceAutoRetry:() => run.enabled,
    continuity:{minimumHeight:null, minimumFloor:null, language:"en", current:()=>run.current,
      automatic:()=>run.automatic, measured() {}, audioChanged() {}, choose() { run.choices++; }},
  });
  const video = current(), engine = state.hls.at(-1);
  engine.loadSource = address => run.reads.push(address);
  engine.startLoad = () => run.reads.push("level");
  const fail = (code, details = "manifestLoadError", extra = {}) =>
    engine.handlers.get("error")("error",{fatal:true,type:"network",details,response:{code},...extra});
  return {run,url,video,engine,fail};
}

for (const kind of ["movie","Next"]) for (const part of ["manifest","level"]) {
  test("HLS opening waits for the same playlist within a fixed budget (" + kind + ", " + part + ")", withClock(async () => {
    const {run,url,video,engine,fail} = await openingPlaylist(kind);
    if (part === "level") engine.levels = [{}];
    const expected = [];
    for (const [code,delay] of [[503,1500],[429,5000],[0,10000]]) {
      for (let i=0; i<12; i++) fail(code,part + (code ? "LoadError" : "LoadTimeOut"));
      mock.timers.tick(delay-1);
      assert.deepEqual(run.reads,expected);
      assert.deepEqual(run.outcomes,[]);
      assert.equal(run.choices,0);
      mock.timers.tick(1);
      expected.push(part === "level" ? "level" : url);
      assert.deepEqual(run.reads,expected);
      assert.equal(current(),video);
    }
    fail(503,part+"LoadError");
    fail(503,part+"LoadError");
    mock.timers.tick(30000);
    assert.deepEqual(run.reads,expected);
    assert.equal(run.choices,1,"do not switch to a lower file");
    assert.deepEqual(run.outcomes,[{kind:"failed",code:2,hls:true}]);
  }));
}

test("HLS Next can start after two playlist refusals without reporting a failure", withClock(async () => {
  const {run,url,video,fail} = await openingPlaylist();
  for (const delay of [1500,5000]) { fail(503); mock.timers.tick(delay); }
  Object.assign(video,{videoWidth:1920,videoHeight:1080,readyState:4});
  video.dispatchEvent(new Event("playing"));
  playFor(20);
  assert.equal(current(),video);
  assert.deepEqual(run.reads,[url,url]);
  assert.equal(run.choices,0);
  assert.deepEqual(run.outcomes,[{kind:"played"}]);
}));

for (const reason of [400,401,403,404,407,410,451,"xhr refusal","credential error","key","parse","fragment","live","live level","disabled"]) {
  test("HLS opening refuses an ineligible retry (" + reason + ")", withClock(async () => {
    const {run,engine,fail} = await openingPlaylist(reason);
    if (reason === "disabled") run.enabled = false;
    if (reason === "live level") engine.latestLevelDetails = {live:true};
    const details = {key:"keyLoadError",parse:"manifestParsingError",fragment:"fragLoadError"}[reason];
    fail(typeof reason === "number" ? reason : 503,details,reason === "xhr refusal" ? {networkDetails:{status:403}} :
      reason === "credential error" ? {response:{code:0},error:new Error("Authentication required")} : {});
    mock.timers.tick(30000);
    assert.deepEqual(run.reads,[]);
    assert.equal(run.choices,1);
  }));
}

for (const action of ["pause","hidden","offline","Back","replacement","viewer","disabled","manual","denied","other URL","other media","played"]) {
  test("a delayed HLS opening belongs to the current viewer and mount (" + action + ")", withClock(async () => {
    const {run,url,video,engine,fail} = await openingPlaylist();
    fail(408);
    if (action === "pause") video.pause();
    if (action === "hidden") document.hidden = true;
    if (action === "offline") navigator.onLine = false;
    if (action === "Back") player.close();
    if (action === "replacement") await player.play(CHAIN[0],"Different film");
    if (action === "viewer") run.current = false;
    if (action === "disabled") run.enabled = false;
    if (action === "manual") run.automatic = false;
    if (action === "denied") fail(403);
    if (action === "other URL") engine.url = "https://other.test/playlist.m3u8";
    if (action === "other media") engine.media = {};
    if (action === "played") {
      Object.assign(video,{videoWidth:1920,videoHeight:1080,readyState:4});
      video.dispatchEvent(new Event("playing"));
    }
    mock.timers.tick(1600);
    assert.deepEqual(run.reads,[]);
    if (action === "pause") { await video.play(); video.dispatchEvent(new Event("play")); }
    if (action === "hidden") { document.hidden = false; document.dispatchEvent(new Event("visibilitychange")); }
    if (action === "offline") { navigator.onLine = true; window.dispatchEvent(new Event("online")); }
    mock.timers.tick(3000);
    assert.deepEqual(run.reads,["pause","hidden","offline"].includes(action) ? [url] : []);
    assert.equal(run.choices,["disabled","manual","denied"].includes(action) ? 1 : 0);
  }));
}

for (const kind of ["network", "media", "alternating", "disabled", "no frame"]) {
  test("fatal HLS bursts have a single bounded recovery path for " + kind, withClock(async () => {
    let choices = 0;
    const outcomes = [], attempts = [], url = "https://media.test/episode.m3u8";
    await player.play(url, "Episode", {
      onSourceOutcome: (address, result) => outcomes.push([address, result]),
      fallbacks: [url, CHAIN[1]], sourceFacts: facts([[url, 1080], [CHAIN[1], 720]]),
      badSourceAutoRetry: () => kind !== "disabled",
      continuity: { minimumHeight: null, minimumFloor: null, current: () => true, automatic: () => true,
        language: "en", measured() {}, audioChanged() {}, choose() { choices++; } },
    });
    const first = current(), hls = state.hls.at(-1);
    Object.assign(first, { currentTime: 30, videoWidth: 1920, videoHeight: 1080 });
    if (kind !== "no frame") first.dispatchEvent(new Event("playing"));
    hls.startLoad = () => attempts.push("network");
    hls.recoverMediaError = () => attempts.push("media");
    const emit = hls.handlers.get("error");
    for (let i = 0; i < 24; i++) {
      const type = kind === "media" || (kind === "alternating" && i % 2) ? "media" : "network";
      emit("error", { fatal: false, type });
      emit("error", { fatal: true, type });
      if (kind !== "no frame") first.dispatchEvent(new Event("playing"));
    }
    if (kind === "no frame") assert.deepEqual(outcomes, [[url, { kind: "failed", code: 2, hls: true }]]);
    else assert.deepEqual(outcomes.map(([address, result]) => [address, result.kind]), [[url, "played"]]);
    assert.deepEqual(attempts, kind === "disabled" || kind === "no frame" ? [] :
      kind === "alternating" ? ["network", "media"] : [kind, kind]);
    assert.equal(current(), first, "the lower file stays manual");
    assert.equal(choices, 1);
    state.controls.at(-1).ctx.onTryNextSource();
    assert.equal(choices, 2, "the viewer can still ask for Sources");
  }));
}

test("exhausted HLS recovery keeps the measured floor, position and source ownership", withClock(async () => {
  const url = "https://media.test/episode.m3u8";
  const chain = [url, CHAIN[1], CHAIN[2]];
  await player.play(url, "Episode", {
    fallbacks: chain, sourceFacts: facts([[url, 1080], [CHAIN[1], 720], [CHAIN[2], 1080]]),
    continuity: { minimumHeight: null, minimumFloor: null, current: () => true, automatic: () => true,
      language: "en", measured() {}, audioChanged() {}, choose() { assert.fail("a valid mirror is available"); } },
  });
  const first = current(), hls = state.hls.at(-1);
  Object.assign(first, { currentTime: 42, videoWidth: 1920, videoHeight: 1080 });
  first.dispatchEvent(new Event("playing"));
  const emit = () => hls.handlers.get("error")("error", { fatal: true, type: "network" });
  let attempts = 0;
  hls.startLoad = () => { attempts++; };
  emit(); emit(); emit();
  assert.equal(current().src, CHAIN[2]);
  current().dispatchEvent(new Event("loadedmetadata"));
  assert.equal(current().currentTime, 42);
  emit();
  assert.equal(attempts, 2);
  assert.equal(current().src, CHAIN[2]);
}));

for (const type of ["network", "media", "other"]) {
  test("fatal HLS " + type + " offers manual choice without restarting when retry is off", withClock(async () => {
    let recoveries = 0, choices = 0;
    const url = "https://media.test/start.m3u8";
    await player.play(url, "Episode", {
      fallbacks: [url, CHAIN[2]], sourceFacts: facts([[url, 1080], [CHAIN[2], 1080]]),
      badSourceAutoRetry: () => false,
      continuity: { minimumHeight: null, minimumFloor: null, current: () => true, automatic: () => true,
        language: "en", measured() {}, audioChanged() {}, choose() { choices++; } },
    });
    const first = current();
    Object.assign(first, { videoWidth: 1920, videoHeight: 1080 });
    first.dispatchEvent(new Event("playing"));
    const hls = state.hls.at(-1);
    assert.equal(hls.url, url, "the deliberate first load still starts");
    hls.startLoad = hls.recoverMediaError = () => { recoveries++; };
    const error = hls.handlers.get("error");
    error("error", { fatal: false, type });
    assert.equal(choices, 0);
    error("error", { fatal: true, type });
    assert.equal(current(), first);
    assert.equal(recoveries, 0);
    assert.equal(choices, 1);
  }));
}

test("a deliberate HLS start and a pending automatic HLS retry check different permissions", withClock(async () => {
  const url = "https://media.test/mirror.m3u8";
  const chain = [CHAIN[0], url];
  let enabled = false, choices = 0;
  const options = {
    fallbacks: chain, sourceFacts: facts(chain.map(source => [source, 1080])),
    badSourceAutoRetry: () => enabled,
    continuity: { minimumHeight: 1080, minimumFloor: 1080, current: () => true, automatic: () => true,
      language: "en", measured() {}, audioChanged() {}, choose() { choices++; } },
  };
  const count = state.hls.length;
  await player.play(url, "Picked mirror", options);
  assert.equal(state.hls.length, count + 1);
  assert.equal(choices, 0);
  enabled = true;
  await player.play(CHAIN[0], "Episode", options);
  Object.assign(current(), { videoWidth: 1920, videoHeight: 1080 });
  current().dispatchEvent(new Event("playing"));
  playFor(5);
  const first = current();
  first.dispatchEvent(new Event("error"));
  assert.notEqual(first, current(), "the retry reached the lazy HLS import");
  enabled = false;
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(state.hls.length, count + 1);
  assert.equal(choices, 1);
}));

function trickle(seconds) {
  for (let i = 1; i <= seconds; i++) {
    if (i % 6 === 1) playFor(1);
    else stallFor(1);
  }
}
test("brief bursts of progress still take an eligible mirror once without lowering quality", withClock(async () => {
  const run = await interrupted({ fallbacks: CHAIN });
  const first = current();
  trickle(48);
  await settle();
  assert.notEqual(current(), first);
  assert.equal(current().src, CHAIN[2]);
  const second = current();
  Object.assign(second, { videoWidth: 1920, videoHeight: 1080 });
  second.dispatchEvent(new Event("loadedmetadata"));
  second.dispatchEvent(new Event("playing"));
  playFor(60);
  stallFor(40);
  assert.equal(current(), second);
  assert.equal(run.chosen, 1);
  assert.equal(run.offered, 0);
}));
test("burst recovery leaves a manual pick or disabled retry playing", withClock(async () => {
  for (const options of [{ viewerSelectedSource: true }, { badSourceAutoRetry: () => false }]) {
    const run = await interrupted({ fallbacks: CHAIN, ...options });
    const first = current();
    trickle(80);
    assert.equal(current(), first);
    assert.equal(run.chosen, 0);
    assert.deepEqual(run.played, []);
    assert.equal(state.toasts.filter(message => message.includes("keeps buffering")).length, 1);
    state.toasts = [];
  }
}));
test("burst samples never span a pause, seek, hidden page, offline interval, stale owner or speed change", withClock(async () => {
  for (const transition of ["paused", "seek", "hidden", "offline", "owner", "rate"]) {
    const run = await interrupted({ fallbacks: CHAIN });
    const first = current();
    trickle(22);
    if (transition === "seek") first.dispatchEvent(new Event("seeking"));
    if (transition === "paused") first.paused = true;
    if (transition === "hidden") document.hidden = true;
    if (transition === "offline") navigator.onLine = false;
    if (transition === "owner") run.live = false;
    if (transition === "rate") first.playbackRate = 0.75;
    stallFor(2);
    document.hidden = false;
    navigator.onLine = true;
    first.paused = false;
    trickle(22);
    assert.equal(current(), first, transition);
    assert.equal(run.chosen, 0, transition);
  }
}));

test("a mirror stuck before metadata or during resume returns to choices once", withClock(async () => {
  for (const seeking of [false, true]) {
    const run = await interrupted({ fallbacks: CHAIN, viewerSelectedSource: false });
    stallFor(30);
    await settle();
    const second = current();
    assert.equal(second.src, CHAIN[2]);
    second.duration = NaN;
    if (seeking) {
      second.seeking = true;
      second.dispatchEvent(new Event("seeking"));
    }
    stallFor(44);
    assert.equal(run.chosen, 0);
    stallFor(60);
    assert.equal(run.chosen, 1);
    assert.equal(current(), second);
  }
}));

function newsSession(next, overrides = {}) {
  const choices = [];
  const options = {
    item: { id: "series", name: "Harbour", type: "series", resumeId: "series:1:2" },
    fallbacks: [CHAIN[0]], sourceFacts: CHAIN_FACTS,
    badSourceAutoRetry: () => true,
    usenetRecovery: { current: () => true, next },
    continuity: { minimumHeight: 1080, minimumFloor: 1080, current: () => true, automatic: () => true,
      measured() {}, audioChanged() {}, choose(reason) { choices.push(reason); } },
    ...overrides,
  };
  return { choices, options };
}
function expire(video = current()) {
  video.error = { code: 4 };
  video.dispatchEvent(new Event("error"));
}
function loadedNews(video, width = 1920, height = 1080) {
  Object.assign(video, { videoWidth: width, videoHeight: height, readyState: 4 });
  video.dispatchEvent(new Event("loadedmetadata"));
  video.dispatchEvent(new Event("playing"));
}

for (const type of ["movie", "series"]) for (const message of ["HTTP 401", "HTTP 403", "HTTP 404", "HTTP 410", "", "MEDIA_ELEMENT_ERROR: Format error"]) {
  test("Watch again can renew the one previously played " + type + " link, " + (message || "hidden status"), withClock(async () => {
    let requests = 0;
    const { choices, options } = newsSession(async () => { requests++; return CHAIN[2]; }, {
      item: { id: "tt1", name: "Harbour", type, resumeId: type === "movie" ? "tt1" : "tt1:1:1" },
      startSeconds: 77, replayFromListing: true,
    });
    options.directRecovery = { ...options.usenetRecovery, expired: () => false, opening: url => url === CHAIN[0],
      refreshOpening: options.usenetRecovery.next };
    delete options.usenetRecovery;
    await player.play(CHAIN[0], "Harbour", options);
    const stale = current();
    stale.currentSrc = stale.src;
    assert.equal(requests, 0, "a working link needs no new listing");
    stale.error = { code: 4, message };
    stale.dispatchEvent(new Event("error"));
    stale.dispatchEvent(new Event("error"));
    await settle();
    if (!message || message.startsWith("MEDIA_ELEMENT_ERROR")) {
      assert.equal(requests, 0, "a generic failure must keep the first wait");
      mock.timers.tick(1500);
      await settle();
      current().currentSrc = current().src;
      current().error = { code: 4, message };
      current().dispatchEvent(new Event("error"));
      await settle();
    }
    assert.equal(requests, 1);
    assert.equal(current().src, CHAIN[2]);
    loadedNews(current());
    assert.equal(current().currentTime, 77);
    assert.deepEqual(choices, []);
  }));
}

for (const replacement of [false, true]) {
  test("a masked Watch again outage keeps both remaining waits, changed URL " + replacement, withClock(async () => {
    let requests = 0;
    const { choices, options } = newsSession(async () => assert.fail("opening must not use a running repair"),
      { startSeconds: 77, replayFromListing: true });
    options.directRecovery = { ...options.usenetRecovery, expired: () => false, opening: () => true,
      async refreshOpening() { requests++; return replacement ? CHAIN[2] : null; } };
    delete options.usenetRecovery;
    await player.play(CHAIN[0], "Harbour", options);
    const fail = async () => {
      current().currentSrc = current().src;
      expire();
      await settle();
    };
    await fail();
    assert.equal(requests, 0);
    mock.timers.tick(1500);
    await settle();
    await fail();
    assert.equal(requests, 1);
    if (replacement) await fail();
    for (const delay of [5000, 10000]) {
      const before = current();
      mock.timers.tick(delay - 1);
      assert.equal(current(), before);
      mock.timers.tick(1);
      await settle();
      assert.notEqual(current(), before);
      assert.equal(current().src, replacement ? CHAIN[2] : CHAIN[0]);
      if (delay === 5000) await fail();
    }
    loadedNews(current());
    assert.equal(current().currentTime, 77);
    assert.equal(requests, 1);
    assert.deepEqual(choices, []);
  }));
}

for (const message of ["HTTP 404", ""]) test("Watch again tries an admitted copy before a listing " + message, withClock(async () => {
  const { options, choices } = siblingOptions([CHAIN[0], CHAIN[2]]);
  options.replayFromListing = true;
  options.item = { type: "movie", id: "m", name: "Film" };
  options.continuity.episodeSiblings = false;
  options.continuity.copies = () => [CHAIN[2]];
  options.fallbacks = [CHAIN[0]];
  options.startSeconds = 77;
  options.directRecovery = { current: () => true, expired: () => false, opening: () => true,
    next: async () => assert.fail("no running recovery"), refreshOpening: async () => assert.fail("use the copy") };
  options.recoveryForEpisode = () => options.directRecovery;
  await player.play(CHAIN[0], "Film", options);
  current().currentSrc = current().src;
  current().error = { code: 4, message };
  current().dispatchEvent(new Event("error"));
  await settle();
  assert.equal(current().src, CHAIN[2]);
  loadedNews(current());
  assert.equal(current().currentTime, 77);
  assert.deepEqual(choices, []);
}));

test("a failed Watch again can request the same file on explicit Retry", withClock(async () => {
  let requests = 0, resets = 0;
  const { choices, options } = newsSession(async () => ++requests === 1 ? null : CHAIN[2],
    { startSeconds: 77, replayFromListing: true });
  options.directRecovery = { ...options.usenetRecovery, expired: () => false, opening: () => true,
    refreshOpening: options.usenetRecovery.next, rearm() { resets++; } };
  delete options.usenetRecovery;
  await player.play(CHAIN[0], "Harbour", options);
  current().currentSrc = current().src;
  current().error = { code: 4, message: "HTTP 410" };
  current().dispatchEvent(new Event("error"));
  await settle();
  assert.equal(requests, 1);
  const notice = state.host.children.find(node => node.attributes?.["aria-label"] === "Episode unavailable");
  const retry = notice?.children.find(child => child.id === "pl-retry-episode");
  assert.ok(retry);
  retry.click();
  retry.click();
  await settle();
  assert.equal(resets, 1);
  assert.equal(requests, 2);
  assert.equal(current().src, CHAIN[2]);
  loadedNews(current());
  assert.equal(current().currentTime, 77);
  assert.deepEqual(choices, []);
}));

test("direct renewal waits for Resume, retains the last good position and refreshes once", withClock(async () => {
  let attempts = 0;
  const { choices, options } = newsSession(async () => { attempts++; return CHAIN[2]; });
  options.directRecovery = options.usenetRecovery;
  delete options.usenetRecovery;
  await player.play(CHAIN[0], "Harbour", options);
  const old = current();
  loadedNews(old);
  old.currentTime = 127.25;
  old.pause(); old.dispatchEvent(new Event("pause"));
  mock.timers.tick(3_600_000);
  old.currentTime = 0;
  old.error = { code: 2 };
  old.dispatchEvent(new Event("error"));
  await settle();
  assert.equal(attempts, 0);
  assert.equal(state.controls.at(-1).ctx.onResumeFailedSource(), true);
  await settle();
  assert.equal(attempts, 1);
  assert.equal(current().src, CHAIN[2]);
  loadedNews(current());
  assert.equal(current().currentTime, 127.25);
  assert.deepEqual(choices, []);
  assert.deepEqual(state.toasts, [], "a fresh address is still the same source");
}));

function siblingOptions(fallbacks, overrides = {}) {
  const { options, choices } = newsSession(undefined, {
    usenetRecovery: undefined, fallbacks, sourceFacts: facts(fallbacks.map(url => [url, 1080])),
  });
  Object.assign(options.continuity, { language: "en", allowUnknownAudio: true, episodeSiblings: true, ...overrides });
  return { options, choices };
}

// Chrome has already set paused at the player's error listener. It queues a
// pause event for the failure itself, without a viewer operating the controls.
function chromeFailure(video, code = 2) {
  video.error = { code, message: code === 4 ? "MEDIA_ELEMENT_ERROR: Format error" : "Pipeline read failed" };
  video.paused = true;
  video.dispatchEvent(new Event("error"));
  video.dispatchEvent(new Event("pause"));
}

for (const mode of ["signed episode", "next sibling", "film", "Chrome format error"]) {
  test("Chrome's own pause does not hold the repair of " + mode, withClock(async () => {
    const { options, choices } = siblingOptions(CHAIN.slice(0, mode === "next sibling" ? 2 : 1));
    if (mode === "film") {
      options.item = { type: "movie", id: "m", name: "Film" };
      options.continuity.episodeSiblings = false;
    }
    let finish, reads = 0;
    options.directRecovery = {
      current: () => true, expired: () => false,
      next: () => { reads++; return new Promise(resolve => { finish = resolve; }); },
    };
    await player.play(CHAIN[0], "Video", options);
    const first = current();
    if (mode !== "Chrome format error") { loadedNews(first); playFor(600); }
    chromeFailure(first, mode === "Chrome format error" ? 4 : 2);
    assert.equal(reads, 1);
    finish(mode === "next sibling" ? null : CHAIN[2]); await settle();
    assert.equal(current().src, CHAIN[mode === "next sibling" ? 1 : 2]);
    loadedNews(current());
    assert.equal(current().currentTime, mode === "Chrome format error" ? 0 : 600);
    assert.deepEqual(choices, []);
  }));
}

for (const viewer of ["this video","other video","no video"]) {
  test("Picture in Picture only repairs the visible frozen video (" + viewer + ")", withClock(async () => {
    let reads = 0;
    const {options,choices} = siblingOptions(CHAIN.slice(0,2));
    options.directRecovery = { current:() => true, expired:() => false, next:async () => { reads++; return CHAIN[2]; } };
    await player.play(CHAIN[0],"Episode",options);
    const first = current();
    loadedNews(first);
    playFor(90);
    try {
      document.hidden = true;
      document.pictureInPictureElement = viewer === "this video" ? first : viewer === "other video" ? {} : null;
      stallFor(60);
      await settle();
      assert.equal(reads,viewer === "this video" ? 1 : 0);
      assert.equal(current()?.src,viewer === "this video" ? CHAIN[2] : CHAIN[0]);
      assert.deepEqual(choices,[]);
    } finally {
      document.pictureInPictureElement = null;
      document.hidden = false;
    }
  }));
}
for (const mode of ["sibling","renew","paused","seeking","short clip","hidden"]) {
  test("an episode freeze in the closing seconds respects " + mode, withClock(async () => {
    const { options, choices } = siblingOptions(CHAIN.slice(0,2));
    options.onNextEpisode = () => assert.fail("a freeze is not an end");
    options.onRetryEpisode = () => assert.fail("no inferred viewer request");
    if (mode === "renew") options.directRecovery = {
      current: () => true, expired: () => false, next: async () => CHAIN[2],
    };
    await player.play(CHAIN[0],"Episode",options);
    const first = current();
    loadedNews(first);
    first.duration = mode === "short clip" ? 60 : 1200;
    first.currentTime = first.duration - 13;
    playFor(10);
    try {
      if (mode === "paused") first.pause();
      if (mode === "seeking") first.seeking = true;
      if (mode === "hidden") document.hidden = true;
      stallFor(25);
      await settle();
      assert.ok(current() === first);
      stallFor(12);
      await settle();
      if (mode === "sibling" || mode === "renew") {
        assert.equal(current().src,mode === "renew" ? CHAIN[2] : CHAIN[1]);
        loadedNews(current());
        assert.equal(current().currentTime,1197);
      } else assert.ok(current() === first);
      assert.deepEqual(choices,[]);
    } finally { document.hidden = false; }
  }));
}
for (const condition of ["hidden", "offline", "both", "paused as well", "retired viewer", "switched episode"]) {
  test("an answered renewal waits without a second request while " + condition, withClock(async () => {
    let admitted = true, requests = 0, finish;
    const { options, choices } = siblingOptions(CHAIN.slice(0, 2), { current: () => admitted });
    options.directRecovery = { current: () => admitted, expired: () => false,
      next: (_floor, _signal, current) => {
        requests++;
        return new Promise(done => { finish = () => done(current() ? CHAIN[2] : null); });
      } };
    await player.play(CHAIN[0], "Episode", options);
    const first = current();
    loadedNews(first);
    playFor(600);
    first.error = { code: 2 };
    first.dispatchEvent(new Event("error"));
    assert.equal(requests, 1);
    try {
      if (condition !== "offline") document.hidden = true;
      if (condition === "offline" || condition === "both") navigator.onLine = false;
      if (condition === "paused as well") { first.pause(); first.dispatchEvent(new Event("pause")); }
      finish(); await settle();
      assert.equal(current(), first);
      if (condition === "retired viewer") admitted = false;
      if (condition === "switched episode") await player.play(CHAIN[3], "Another episode");
      document.hidden = false;
      document.dispatchEvent(new Event("visibilitychange"));
      await settle();
      if (condition === "both") assert.equal(current(), first);
      navigator.onLine = true;
      window.dispatchEvent(new Event("online"));
      await settle();
      if (condition === "paused as well") {
        assert.equal(current(), first);
        assert.equal(state.controls.at(-1).ctx.onResumeFailedSource(), true);
        await settle();
      }
      assert.equal(requests, 1);
      if (condition === "switched episode") assert.equal(current().src, CHAIN[3]);
      else if (condition === "retired viewer") assert.equal(current(), first);
      else {
        assert.equal(current().src, CHAIN[2]);
        loadedNews(current());
        assert.equal(current().currentTime, 600);
      }
      assert.deepEqual(choices, []);
    } finally { delete document.hidden; delete navigator.onLine; }
  }));
}

for (const skip of [false, true]) {
  test("a stalled request that heals " + (skip ? "by a jump" : "by itself") + " earns another attempt only after playback", withClock(async () => {
    const { options, choices } = siblingOptions([CHAIN[0]]);
    let firstReply, requested = false, requests = 0, rearms = 0;
    options.directRecovery = { current: () => true, expired: () => true,
      next: async (_floor, _signal, mounted) => {
        if (requested) return null;
        requested = true;
        requests++;
        if (requests > 1) return CHAIN[2];
        return new Promise(resolve => { firstReply = () => resolve(mounted() ? CHAIN[1] : null); });
      },
      rearm: () => { if (requested) { rearms++; requested = false; } } };
    await player.play(CHAIN[0], "Episode", options);
    const first = current();
    loadedNews(first);
    playFor(600);
    stallFor(30);
    assert.equal(requests, 1);
    if (skip) {
      first.currentTime += 30;
      first.dispatchEvent(new Event("seeking"));
      first.dispatchEvent(new Event("seeked"));
    } else first.currentTime += 1;
    first.readyState = 4;
    firstReply(); await settle();
    assert.equal(current(), first);
    playFor(58);
    assert.equal(rearms, 0);
    playFor(4);
    assert.equal(rearms, 1);
    const at = first.currentTime;
    expire(); await settle();
    assert.equal(requests, 2);
    assert.equal(current().src, CHAIN[2]);
    loadedNews(current());
    assert.equal(current().currentTime, at);
    assert.deepEqual(choices, []);
  }));
}

test("Play after pause and seek discards the stale answer and resumes with the first press", withClock(async () => {
  const { options, choices } = siblingOptions([CHAIN[0]]);
  const discarded = [];
  let finish;
  options.directRecovery = { current: () => true, expired: () => false,
    discard: url => discarded.push(url),
    next: () => new Promise(resolve => { finish = resolve; }) };
  await player.play(CHAIN[0], "Episode", options);
  const first = current();
  loadedNews(first);
  playFor(600);
  stallFor(30);
  first.pause(); first.dispatchEvent(new Event("pause"));
  finish(CHAIN[2]); await settle();
  first.currentTime = 590;
  first.dispatchEvent(new Event("seeking"));
  first.dispatchEvent(new Event("seeked"));
  if (!state.controls.at(-1).ctx.onResumeFailedSource()) await first.play();
  assert.equal(current(), first);
  assert.equal(first.paused, false);
  assert.equal(first.currentTime, 590);
  assert.deepEqual(discarded, [CHAIN[2]]);
  assert.deepEqual(choices, []);
}));

for (const selected of [1, 2]) for (const changed of [false, true]) {
  test("preserve selected track " + selected + " among duplicate language tracks with changed labels=" + changed, withClock(async () => {
    const { options, choices } = siblingOptions(CHAIN.slice(0, 2));
    await player.play(CHAIN[0], "Episode", options);
    current().audioTracks = [{ language: "en", enabled: true }, { language: "ja", enabled: false }, { language: "ja", enabled: false }];
    loadedNews(current());
    state.controls.at(-1).ctx.audioMenu().tracks[selected].choose();
    playFor(600);
    expire();
    const replacement = current();
    replacement.audioTracks = [
      { language: "ja", label: "Commentary", enabled: false },
      { language: "en", enabled: true },
      { language: "ja", label: changed ? "Japanese 5.1" : "", enabled: false },
      { language: "ja", label: changed ? "Japanese 2.0" : "", enabled: false },
    ];
    loadedNews(replacement);
    assert.equal(current(), replacement);
    assert.equal(replacement.audioTracks.findIndex(track => track.enabled), changed ? 2 : selected + 1);
    assert.deepEqual(choices, []);
  }));
}

for (const code of [2, 3, 4]) for (const action of ["Next", "Previous", "drawer"]) {
  test("the accepted episode proof survives error " + code + " only for explicit " + action, withClock(async () => {
    let proof, valid = true, finish;
    const { options, choices } = siblingOptions(CHAIN.slice(0, 2), { current: () => valid });
    const events = [];
    const request = action => events.push([action, proof.current(true), proof.language]);
    options.onSourceOutcome = (_url, _outcome, active) => { proof = active; };
    options.onNextEpisode = () => request("Next");
    options.browse = { previous: () => ({ id: "Previous" }), play: row => request(row.id) };
    options.directRecovery = { current: () => true, expired: () => true,
      next: () => new Promise(resolve => { finish = resolve; }) };
    await player.play(CHAIN[0], "Episode", options);
    const first = current(), { ctx } = state.controls.at(-1);
    first.currentSrc = first.src;
    first.audioTracks = [{ language: "en", enabled: true }, { language: "ja", enabled: false }];
    loadedNews(first);
    ctx.audioMenu().tracks[1].choose();
    playFor(600);
    if (code !== 2) { first.pause(); first.dispatchEvent(new Event("pause")); }
    chromeFailure(first, code);
    first.audioTracks = [];
    assert.equal(proof.current(), false, "automatic handoff must remain blocked");
    assert.equal(typeof finish, code === 2 ? "function" : "undefined");
    if (action === "Next") ctx.onNextEpisode();
    else ctx.browse.play(action === "Previous" ? ctx.browse.previous() : { id: "drawer" });
    assert.deepEqual(events, [[action, true, "ja"]]);
    finish?.(CHAIN[2]); await settle();
    assert.equal(current(), first);
    valid = false;
    assert.equal(proof.current(true), false);
    assert.deepEqual(choices, []);
  }));
}

test("a dead start, a false label, a wrong language and silence give way to the first working episode sibling", withClock(async () => {
  const links = Array.from({ length: 7 }, (_, i) => `https://media.test/episode-${i}.mkv`);
  const { options, choices } = siblingOptions(links, { minimumHeight: 1088 });
  const outcomes = [], measured = [];
  options.onSourceOutcome = (url, outcome) => outcomes.push([url, outcome.kind]);
  options.continuity.measured = (w, h) => measured.push([w, h]);
  await player.play(links[0], "Episode", options);
  const initial = current();
  initial.duration = NaN;
  expire();
  assert.equal(current().src, links[1]);
  expire(initial);
  assert.equal(current().src, links[1], "stale errors cannot skip the replacement");
  loadedNews(current(), 1280, 720);
  assert.equal(current().src, links[2]);
  current().audioTracks = [{ enabled: true, language: "fr" }];
  loadedNews(current());
  assert.equal(current().src, links[3]);
  current().webkitAudioDecodedByteCount = 0;
  loadedNews(current(), 1920, 1088);
  playFor(3);
  assert.equal(current().src, links[4]);
  expire();
  assert.equal(current().src, links[5]);
  current().audioTracks = [{ enabled: true, language: "und" }];
  loadedNews(current());
  assert.equal(current().currentTime, 3);
  assert.deepEqual(measured, [[1920, 1088], [1920, 1080]]);
  assert.deepEqual(outcomes, [[links[0], "failed"], [links[3], "played"], [links[4], "failed"], [links[5], "played"]]);
  assert.deepEqual(choices, []);
  playFor(60);
  assert.equal(current().src, links[5], "keep the first accepted sibling");
}));

test("an episode opening never exceeds nine distinct direct links and keeps the exact episode's seek through dead starts", withClock(async () => {
  const links = Array.from({ length: 12 }, (_, i) => `https://media.test/episode-${i}.mkv`);
  const { options, choices } = siblingOptions([links[0], ...links], { requiredStart: 80 });
  await player.play(links[0], "Episode", options);
  for (const link of links.slice(0, 8)) {
    assert.equal(current().src, link);
    expire();
  }
  assert.equal(current().src, links[8]);
  loadedNews(current());
  assert.equal(current().currentTime, 80);
  expire();
  assert.equal(current().src, links[8]);
  assert.deepEqual(choices, [undefined]);
}));

for (const mode of ["film", "film with copies", "expired sibling", "revoked siblings"]) {
  test("a temporary opening outage keeps control of the file (" + mode + ")", withClock(async () => {
    const links = mode === "film" ? [CHAIN[0]] : [CHAIN[0], CHAIN[2], CHAIN[3]];
    const film = mode.startsWith("film");
    const { options, choices } = siblingOptions(links);
    if (film) {
      options.item = { type: "movie", id: "m", name: "Film" };
      options.continuity.episodeSiblings = false;
      options.fallbacks = [links[0]];
      options.continuity.copies = () => links.slice(1);
    }
    const files = new Map(links.map(url => [url, {
      current: () => true, expired: () => false, opening: address => address === url,
      next: async () => null,
    }]));
    options.directRecovery = files.get(links[0]);
    options.recoveryForEpisode = url => files.get(url);
    await player.play(links[0], "Item", options);
    const fail = async () => {
      current().currentSrc = current().src;
      expire();
      await settle();
    };
    for (const link of links) {
      assert.equal(current().src, link);
      if (link === links[2] && !film) {
        files.get(links[1]).expired = () => true;
        if (mode === "revoked siblings") files.get(links[2]).opening = () => false;
      }
      await fail();
    }
    mock.timers.tick(1500);
    await settle();
    assert.equal(current().src, links[0], "a generic browser error does not retire the first address");
    if (!film) {
      const first = current();
      await fail();
      if (mode === "expired sibling") assert.equal(current().src, links[2]);
      else assert.equal(current(), first, "neither a revoked nor expired address can take over");
      return;
    }
    for (const delay of [5000, 10000, 0]) {
      for (const link of links) {
        assert.equal(current().src, link);
        await fail();
      }
      mock.timers.tick(delay);
      await settle();
    }
    assert.deepEqual(choices, []);
    const notice = state.host.children.find(child => child.attributes?.["aria-label"] === "Movie unavailable");
    const retry = notice?.children.find(child => child.id === "pl-retry-episode");
    assert.ok(retry);
    retry.click();
    await settle();
    assert.deepEqual(choices, []);
    assert.ok(links.includes(current().src));
  }));
}

for (const mode of ["expired during wait", "interleaved", "unlabelled", "last audio"]) {
  test("an opening round respects live eligibility (" + mode + ")", withClock(async () => {
    const [a,b,c] = [CHAIN[0], CHAIN[2], CHAIN[3]];
    const { options } = siblingOptions([a,b,c], {
      sameTeam: url => mode === "expired during wait" || url !== b,
      audioFallback: url => mode === "last audio" && url === c ? "last" : "eligible",
    });
    if (mode === "unlabelled") options.sourceFacts.set(c, { resolution:null, p2p:false });
    const files = new Map([a,b,c].map(url => [url, {
      current: () => true, expired: () => false, opening: candidate => candidate === url, next: async () => null,
    }]));
    options.directRecovery = files.get(a);
    options.recoveryForEpisode = url => files.get(url);
    await player.play(a,"Episode",options);
    const refuse = async () => {
      current().currentSrc = current().src;
      expire();
      await settle();
    };
    await refuse();
    if (mode === "expired during wait") {
      await refuse();
      await refuse();
      files.get(a).expired = () => true;
      mock.timers.tick(1500);
      await settle();
      assert.equal(current().src,b,"skip an expired file without losing another eligible retry");
    } else if (mode === "last audio") {
      assert.equal(current().src,a,"do not promote last-resort audio to bypass the order");
      for (const delay of [1500,5000,10000]) {
        mock.timers.tick(delay);
        await settle();
        await refuse();
      }
      assert.equal(current().src,b);
    } else {
      assert.equal(current().src,c,"use the remaining matching-team file before the other team");
    }
  }));
}

for (const entry of ["next", "drawer", "watch"]) test("an opening outage retries admitted siblings without reviving the dead first copy, " + entry, withClock(async () => {
  const links = [CHAIN[0], CHAIN[2], CHAIN[3]];
  const { options, choices } = siblingOptions(links);
  const repairs = new Map(links.map(url => [url, {
    current: () => true, expired: () => false, opening: candidate => candidate === url,
    next: async () => null,
  }]));
  options.directRecovery = repairs.get(links[0]);
  options.recoveryForEpisode = url => repairs.get(url);
  let freshListing = 0;
  if (entry !== "watch") options.episodeStart = entry;
  options.onRetryEpisode = (_, phase) => { assert.equal(phase, "opening"); freshListing++; return true; };
  await player.play(links[0], "Episode", options);
  const failOpening = async () => {
    const video = current();
    video.currentSrc = video.src;
    video.error = { code:4, message:video.src === links[0] ? "HTTP 404" : "" };
    video.dispatchEvent(new Event("error"));
    await settle();
  };
  for (const link of links) {
    assert.equal(current().src, link);
    await failOpening();
  }
  assert.equal(current().src, links[2], "the first pass is exhausted without an immediate loop to copy one");
  for (const delay of [1500, 5000, 10000]) {
    const stopped = current();
    mock.timers.tick(delay - 1);
    await settle();
    assert.equal(current(), stopped, "one shared wait before each round");
    mock.timers.tick(1);
    await settle();
    for (const link of links.slice(1)) {
      assert.equal(current().src, link, "only the 404 is retired");
      await failOpening();
    }
  }
  const notice = state.host.children.find(child => child.attributes?.["aria-label"] === "Episode unavailable");
  const retry = notice?.children.find(child => child.id === "pl-retry-episode");
  assert.ok(retry);
  const failedFile = current();
  retry.click();
  if (entry === "watch") {
    assert.equal(freshListing, 0, "first Watch has no previous episode to match");
    assert.notEqual(current(), failedFile, "manual retry opens a new element for the admitted file");
  } else {
    assert.equal(freshListing, 1, "manual retry asks Detail for a fresh listing");
  }
  assert.equal(current().src, links[2], "manual retry never brings back the dead first copy");
  assert.deepEqual(choices, []);
}));

test("a sibling must retain the direct route and quality gates, including on a local HTTP origin", withClock(async () => {
  const local = "http://media.test/episode.mkv", good = "http://media.test/another.mkv";
  const links = [local, "http://other.test/file", "https://viewer@media.test/secret", "blob:unsafe",
    "https://media.test/a%2em3u8", "https://media.test/entry%2etorrent",
    "https://media.test/manifest.mpd", "https://media.test/a.m3u8", "https://media.test/a.torrent", ...CHAIN.slice(0, 3), good];
  const { options, choices } = siblingOptions(links);
  options.sourceFacts.set(CHAIN[0], { resolution: 1080, p2p: true });
  options.sourceFacts.set(CHAIN[1], { resolution: 720, p2p: false });
  options.sourceFacts.delete(CHAIN[2]);
  await player.play(local, "Episode", options);
  expire();
  assert.equal(current().src, good);
  loadedNews(current());
  assert.deepEqual(choices, []);
}));

test("a missing first picture times out even when the browser keeps playing audio", withClock(async () => {
  const { options, choices } = siblingOptions([CHAIN[0], CHAIN[2], CHAIN[3]]);
  await player.play(CHAIN[0], "Episode", options);
  current().dispatchEvent(new Event("playing"));
  playFor(44);
  assert.equal(current().src, CHAIN[0]);
  playFor(1);
  assert.equal(current().src, CHAIN[2]);
  stallFor(45);
  assert.equal(current().src, CHAIN[3]);
  loadedNews(current());
  playFor(20);
  assert.deepEqual(choices, []);
}));

for (const count of [1, 3]) {
  test(`a slow episode keeps its normal load grace with ${count} admitted file(s)`, withClock(async () => {
    const { options, choices } = siblingOptions(CHAIN.slice(0, count), { requiredStart: 1200 });
    await player.play(CHAIN[0], "Episode", options);
    const first = current();
    stallFor(20);
    assert.equal(current(), first);
    first.seeking = true;
    first.dispatchEvent(new Event("loadedmetadata"));
    first.dispatchEvent(new Event("seeking"));
    stallFor(26);
    first.seeking = false;
    first.dispatchEvent(new Event("seeked"));
    Object.assign(first, { videoWidth: 1920, videoHeight: 1080, readyState: 4 });
    first.dispatchEvent(new Event("playing"));
    assert.equal(current(), first);
    assert.equal(first.currentTime, 1200);
    assert.deepEqual(choices, []);
  }));
}

test("an automatic picture check without sibling links cannot play a black screen forever", withClock(async () => {
  const { options, choices } = siblingOptions([CHAIN[0]], { episodeSiblings: false, requireMainEnglish: true });
  delete options.sourceFacts;
  await player.play(CHAIN[0], "Episode", options);
  current().dispatchEvent(new Event("playing"));
  playFor(44);
  assert.deepEqual(choices, []);
  playFor(90);
  assert.deepEqual(choices, ["stall"]);
}));

for (const count of [1, 3]) test("a slow first picture stays open after exhausting " + count + " file(s)", withClock(async () => {
  const { options, choices } = siblingOptions(CHAIN.slice(0, count));
  await player.play(CHAIN[0], "Episode", options);
  for (const link of count === 1 ? [] : CHAIN.slice(0, count)) {
    assert.equal(current().src, link);
    stallFor(44);
    assert.deepEqual(choices, []);
    stallFor(1);
  }
  const last = current();
  stallFor(62);
  assert.equal(current(), last);
  assert.deepEqual(choices, []);
  assert.equal(state.toasts.filter(text => text.includes("Sources")).length, 1);
  loadedNews(last);
  playFor(65);
  expire();
  assert.deepEqual(choices, [undefined], "a later hard error can still open Sources");
}));

for (const count of [1, 3]) for (const move of ["saved", "jump"]) {
  test(move + " seeking without data uses the requested offset after a full grace, with " + count + " file(s)", withClock(async () => {
    const { options, choices } = siblingOptions(CHAIN.slice(0, count));
    const offset = move === "saved" ? 1500 : 1800;
    if (move === "saved") state.saved = offset;
    let requested = 0;
    if (count === 1) options.directRecovery = {
      current: () => true, expired: () => false, next: async () => { requested++; return CHAIN[3]; },
    };
    await player.play(CHAIN[0], "Episode", options);
    const first = current();
    if (move === "jump") {
      loadedNews(first);
      playFor(300);
      first.currentTime = offset;
    } else first.dispatchEvent(new Event("loadedmetadata"));
    assert.equal(first.currentTime, offset);
    first.seeking = true;
    first.dispatchEvent(new Event("seeking"));
    stallFor(44); await settle();
    assert.equal(current(), first);
    stallFor(1); await settle();
    assert.equal(current().src, CHAIN[count === 1 ? 3 : 1]);
    loadedNews(current());
    assert.equal(current().currentTime, offset);
    assert.equal(requested, count === 1 ? 1 : 0);
    assert.deepEqual(choices, []);
  }));
}

for (const move of ["saved", "playing"]) {
  test("a frozen WebKit playhead with future data is still recoverable while " + move, withClock(async () => {
    const { options, choices } = siblingOptions(CHAIN);
    if (move === "saved") state.saved = 1200;
    await player.play(CHAIN[0], "Episode", options);
    const first = current();
    if (move === "playing") {
      loadedNews(first);
      playFor(1200);
    } else {
      first.dispatchEvent(new Event("loadedmetadata"));
      first.seeking = true;
      first.dispatchEvent(new Event("seeking"));
    }
    assert.equal(first.currentTime, 1200);
    first.readyState = 3;
    mock.timers.tick((move === "playing" ? 29 : 44) * S);
    assert.equal(current(), first);
    mock.timers.tick(S);
    assert.equal(current().src, CHAIN[1]);
    loadedNews(current());
    assert.equal(current().currentTime, 1200);
    assert.deepEqual(choices, []);
  }));
}

for (const [code, message, expired] of [[4, "401: Unauthorized", false], [4, "403: Forbidden", false],
  [2, "403: Forbidden", false], [4, "403: Forbidden", true], [4, "MEDIA_ELEMENT_ERROR: Format error", true]]) {
  test("episode link error " + code + " " + message + " with expired=" + expired + " keeps eligible alternatives", withClock(async () => {
    const { options, choices } = siblingOptions(CHAIN.slice(0, 2));
    let requests = 0;
    options.directRecovery = {
      current: () => true, expired: () => expired, next: async () => { requests++; return CHAIN[2]; },
    };
    await player.play(CHAIN[0], "Episode", options);
    if (code === 2 || expired) { loadedNews(current()); playFor(900); }
    current().error = { code, message };
    current().dispatchEvent(new Event("error"));
    await settle();
    assert.equal(requests, Number(expired));
    assert.equal(current().src, CHAIN[expired ? 2 : 1]);
    loadedNews(current());
    assert.equal(current().currentTime, code === 2 || expired ? 900 : 0);
    assert.deepEqual(choices, []);
  }));
}

test("refusing a paused opening for its decoded size waits for Resume", withClock(async () => {
  const { options, choices } = siblingOptions(CHAIN.slice(0, 2));
  await player.play(CHAIN[0], "Episode", options);
  const first = current();
  first.pause();
  first.dispatchEvent(new Event("pause"));
  Object.assign(first, { videoWidth: 1280, videoHeight: 720 });
  first.dispatchEvent(new Event("loadedmetadata"));
  stallFor(80);
  assert.equal(current(), first);
  assert.deepEqual(choices, []);
  assert.equal(state.controls.at(-1).ctx.onResumeFailedSource(), true);
  assert.equal(current().src, CHAIN[1]);
  loadedNews(current());
  assert.deepEqual(choices, []);
}));

test("a refused address does not become the return target when the remaining sibling is dead", withClock(async () => {
  const { options, choices } = siblingOptions(CHAIN.slice(0, 2));
  options.directRecovery = { current: () => true, expired: () => false, next: () => assert.fail("unexpected renewal") };
  await player.play(CHAIN[0], "Episode", options);
  loadedNews(current());
  playFor(900);
  current().error = { code: 2, message: "403: Forbidden" };
  current().dispatchEvent(new Event("error"));
  assert.equal(current().src, CHAIN[1]);
  expire();
  assert.equal(current().src, CHAIN[1]);
  assert.deepEqual(choices, [undefined]);
}));

test("a measured unlabelled link renews at the observed class and rejects a lower replacement", withClock(async () => {
  const { options, choices } = siblingOptions([CHAIN[0]]);
  options.sourceFacts = facts([[CHAIN[0], null], [CHAIN[2], null]]);
  const floors = [];
  options.directRecovery = {
    current: () => true, expired: () => true, next: async floor => { floors.push(floor); return CHAIN[2]; },
  };
  await player.play(CHAIN[0], "Episode", options);
  loadedNews(current(), 3840, 2160);
  playFor(900);
  expire(); await settle();
  assert.deepEqual(floors, [2160]);
  assert.equal(current().src, CHAIN[2]);
  loadedNews(current(), 1920, 1080);
  assert.deepEqual(choices, [undefined]);
}));

for (const change of ["viewer", "disable", "replace"]) {
  test("a completed repair waiting for Play cannot outlive " + change, withClock(async () => {
    let valid = true, enabled = true;
    const { options, choices } = siblingOptions(CHAIN.slice(0, 2), { current: () => valid });
    options.directRecovery = { current: () => valid, expired: () => true, next: async () => CHAIN[2] };
    options.badSourceAutoRetry = () => enabled;
    await player.play(CHAIN[0], "Episode", options);
    const first = current(), old = state.controls.at(-1).ctx;
    loadedNews(first);
    playFor(30);
    expire();
    first.pause(); first.dispatchEvent(new Event("pause"));
    await settle();
    assert.equal(current(), first);
    if (change === "viewer") valid = false;
    if (change === "disable") enabled = false;
    if (change === "replace") await player.play(CHAIN[3], "Another episode");
    old.onResumeFailedSource();
    await settle();
    assert.equal(current().src, change === "replace" ? CHAIN[3] : CHAIN[0]);
    assert.equal(choices.length, Number(change === "disable"));
  }));
}

for (const count of [1, 3]) test("Pause during link renewal waits for Resume with " + count + " file(s)", withClock(async () => {
  const { options, choices } = siblingOptions(CHAIN.slice(0, count));
  let finish, calls = 0;
  options.directRecovery = {
    current: () => true, expired: () => true, next: (_floor, _signal, current) => {
      calls++;
      return new Promise(resolve => { finish = () => resolve(current() ? CHAIN[3] : null); });
    },
  };
  await player.play(CHAIN[0], "Episode", options);
  const first = current();
  loadedNews(first);
  playFor(900);
  first.dispatchEvent(new Event("timeupdate"));
  first.error = { code: 2 };
  first.dispatchEvent(new Event("error"));
  first.pause(); first.dispatchEvent(new Event("pause"));
  finish(); await settle();
  stallFor(90);
  assert.equal(current(), first);
  assert.equal(calls, 1);
  assert.deepEqual(choices, []);
  assert.equal(state.controls.at(-1).ctx.onResumeFailedSource(), true);
  await settle();
  assert.equal(current().src, CHAIN[3]);
  loadedNews(current());
  assert.equal(current().currentTime, 900);
  assert.equal(calls, 1);
  assert.deepEqual(choices, []);
}));

for (const japaneseDefault of [true, false]) {
  test("the single main track in the chosen language survives changed labels, default Japanese=" + japaneseDefault, withClock(async () => {
    const { options, choices } = siblingOptions(CHAIN);
    await player.play(CHAIN[0], "Episode", options);
    current().audioTracks = [{ enabled: true, language: "en" }, { enabled: false, language: "ja", label: "Japanese" }];
    loadedNews(current());
    state.controls.at(-1).ctx.audioMenu().tracks[1].choose();
    playFor(600);
    expire();
    const replacement = current();
    replacement.audioTracks = [{ enabled: !japaneseDefault, language: "en" },
      { enabled: false, language: "jpn", label: "Commentary" },
      { enabled: japaneseDefault, language: "jpn", label: "JPN 2.0", kind: "main" }];
    loadedNews(replacement);
    assert.equal(current(), replacement);
    assert.deepEqual(current().audioTracks.map(track => track.enabled), [false, false, true]);
    assert.deepEqual(choices, []);
  }));
}

for (const type of ["series","movie"]) for (const background of [false,true]) {
  test("measured " + type + " playback restores a direct renewal after forward progress (background=" + background + ")", withClock(async () => {
    const { options, choices } = newsSession(undefined, {usenetRecovery:undefined});
    options.item.type = type;
    const renewed = [CHAIN[1],CHAIN[2]], rearmed = [];
    let used = false;
    options.directRecovery = {
      current: () => true, expired: () => false,
      next: async () => { if (used) return null; used = true; return renewed.shift(); },
      rearm: url => { if (used) { rearmed.push(url); used = false; } },
    };
    await player.play(CHAIN[0], "Harbour", options);
    loadedNews(current());
    playFor(90);
    const disconnect = async () => {
      current().error = {code:2};
      current().dispatchEvent(new Event("error")); await settle();
    };
    await disconnect();
    loadedNews(current());
    document.hidden = background;
    try {
      playFor(9);
      current().currentTime += 200;
      current().dispatchEvent(new Event("seeking"));
      current().dispatchEvent(new Event("seeked"));
      mock.timers.tick(80 * S);
      assert.deepEqual(rearmed,[]);
      playFor(20);
      assert.deepEqual(rearmed,[CHAIN[1]]);
      await disconnect();
      if (background) assert.equal(current().src,CHAIN[1]);
    } finally { delete document.hidden; }
    document.dispatchEvent(new Event("visibilitychange")); await settle();
    assert.equal(current().src,CHAIN[2]);
    assert.deepEqual(choices,[]);
  }));
}

test("a renewed episode can recover again only after a minute of accepted playback", withClock(async () => {
  const { options, choices } = siblingOptions([CHAIN[0]]);
  const renewed = [CHAIN[1], CHAIN[2]];
  let used = false;
  const armed = [];
  options.directRecovery = {
    current: () => true, expired: () => true,
    next: async () => { if (used) return null; used = true; return renewed.shift(); },
    rearm: url => { if (used) { armed.push(url); used = false; } },
  };
  await player.play(CHAIN[0], "Episode", options);
  loadedNews(current());
  playFor(600);
  expire(); await settle();
  assert.equal(current().src, CHAIN[1]);
  loadedNews(current());
  current().currentTime = 1200;
  current().dispatchEvent(new Event("seeking"));
  current().dispatchEvent(new Event("seeked"));
  playFor(40);
  current().pause(); current().dispatchEvent(new Event("pause"));
  mock.timers.tick(120 * S);
  assert.deepEqual(armed, [], "a seek and a pause do not spend a minute of playback");
  await current().play(); current().dispatchEvent(new Event("play"));
  playFor(62);
  assert.deepEqual(armed, [CHAIN[1]]);
  expire(); await settle();
  assert.equal(current().src, CHAIN[2]);
  loadedNews(current());
  assert.equal(current().currentTime, 1302);
  assert.deepEqual(choices, []);
}));

test("distant stalls get another bounded return but repeated immediate failures cannot loop", withClock(async () => {
  const { options, choices } = siblingOptions([CHAIN[0]]);
  await player.play(CHAIN[0], "Episode", options);
  for (const duration of [600, 1200]) {
    const first = current();
    loadedNews(first);
    playFor(duration);
    stallFor(30);
    assert.notEqual(current(), first);
    assert.equal(current().src, CHAIN[0]);
    assert.deepEqual(choices, []);
  }
  loadedNews(current());
  assert.equal(current().currentTime, 1800);
  const last = current();
  stallFor(45);
  assert.equal(current(), last);
  assert.deepEqual(choices, ["stall"]);
}));

test("known quality is tried before a sibling that will need a decoded picture to prove it", withClock(async () => {
  const { options, choices } = siblingOptions(CHAIN);
  options.sourceFacts = facts([[CHAIN[0], 1080], [CHAIN[1], null], [CHAIN[2], 1080], [CHAIN[3], 720]]);
  await player.play(CHAIN[0], "Episode", options);
  expire();
  assert.equal(current().src, CHAIN[2]);
  expire();
  assert.equal(current().src, CHAIN[1]);
  loadedNews(current(), 1280, 720);
  assert.deepEqual(choices, [undefined]);
}));

test("later interruptions consume remaining siblings and then give the best proven file one bounded return", withClock(async () => {
  const { options, choices } = siblingOptions(CHAIN);
  await player.play(CHAIN[0], "Episode", options);
  for (const link of CHAIN.slice(0, 2)) {
    assert.equal(current().src, link);
    loadedNews(current());
    playFor(600);
    stallFor(30);
  }
  assert.equal(current().src, CHAIN[2]);
  expire();
  assert.equal(current().src, CHAIN[3]);
  expire();
  assert.equal(current().src, CHAIN[0]);
  loadedNews(current());
  assert.equal(current().currentTime, 1200);
  assert.deepEqual(choices, []);
  expire();
  assert.deepEqual(choices, [undefined], "a failed return cannot loop through the list again");
}));

for (const seconds of [18, 25, 90]) test("an interruption prefers the watched file after a long outage of " + seconds, withClock(async () => {
  const links = [CHAIN[0], CHAIN[2]];
  const { options, choices } = siblingOptions(links, { sameTeam: url => url === links[0] });
  options.episodeStart = "next";
  const files = new Map(links.map(url => [url, {
    current: () => true, expired: () => false, opening: address => address === url, reopen: address => address === url,
    next: async () => null,
  }]));
  options.directRecovery = files.get(links[0]);
  options.recoveryForEpisode = url => files.get(url);
  await player.play(links[0], "Episode", options);
  current().currentSrc = current().src;
  loadedNews(current());
  playFor(90);
  const start = Date.now();
  const seen = [];
  let last;
  for (let tick = 0; tick <= 450 && !choices.length; tick++) {
    const video = current();
    if (last !== video) {
      last = video;
      const age = (Date.now() - start) / 1000;
      seen.push([age, links.indexOf(video.src)]);
      video.currentSrc = video.src;
      if (age >= seconds) { loadedNews(video); break; }
      video.error = { code: 4, message: "HTTP 503" };
      video.dispatchEvent(new Event("error"));
      await settle();
      continue;
    }
    mock.timers.tick(100);
    await settle();
  }
  if (seconds === 90) {
    assert.equal(links.indexOf(current().src), 1, JSON.stringify(seen));
    assert.deepEqual(seen.map(([, i]) => i), [0,0,0,1,0,1,0,1,0,1]);
  } else {
    assert.ok(seen.at(-1)[0] >= seconds, JSON.stringify(seen));
    assert.equal(links.indexOf(current().src), 0, JSON.stringify(seen));
    assert.equal(current().currentTime, 90);
    assert.deepEqual(choices, []);
  }
}));

test("a transient network break can return once to the playing file at its settled position", withClock(async () => {
  const { options, choices } = siblingOptions(CHAIN.slice(0, 3));
  await player.play(CHAIN[0], "Episode", options);
  loadedNews(current());
  playFor(600);
  for (const url of CHAIN.slice(0, 3)) {
    assert.equal(current().src, url);
    current().error = { code: 2 };
    current().dispatchEvent(new Event("error"));
  }
  assert.equal(current().src, CHAIN[0]);
  loadedNews(current());
  assert.equal(current().currentTime, 600);
  assert.deepEqual(choices, []);
}));

test("a return keeps the best measured sibling when an earlier one was a lower class", withClock(async () => {
  const { options, choices } = siblingOptions(CHAIN.slice(0, 3));
  options.sourceFacts = facts([[CHAIN[0], 1080], [CHAIN[1], 2160], [CHAIN[2], 2160]]);
  await player.play(CHAIN[0], "Episode", options);
  loadedNews(current());
  playFor(600);
  stallFor(30);
  loadedNews(current(), 3840, 2160);
  playFor(600);
  stallFor(30);
  assert.equal(current().src, CHAIN[2]);
  expire();
  assert.equal(current().src, CHAIN[1]);
  loadedNews(current(), 3840, 2160);
  assert.equal(current().currentTime, 1200);
  assert.deepEqual(choices, []);
}));

test("cropped, unlabelled episode siblings still have to prove the decoded class and exact offset", withClock(async () => {
  const { options, choices } = siblingOptions(CHAIN, { minimumHeight: 1604, minimumFloor: 2160, requiredStart: 1190 });
  options.sourceFacts = facts(CHAIN.map(url => [url, null]));
  await player.play(CHAIN[0], "Episode", options);
  loadedNews(current(), 3840, 1600);
  assert.equal(current().currentTime, 1190);
  playFor(10);
  expire();
  assert.equal(current().src, CHAIN[1]);
  loadedNews(current(), 1920, 1080);
  assert.equal(current().src, CHAIN[2]);
  loadedNews(current(), 3840, 1600);
  assert.equal(current().currentTime, 1200);
  assert.deepEqual(choices, []);
}));

test("a link start survives metadata on an episode sibling that never delivers a frame", withClock(async () => {
  const { options, choices } = siblingOptions(CHAIN);
  options.startSeconds = 600;
  await player.play(CHAIN[0], "Episode", options);
  current().dispatchEvent(new Event("loadedmetadata"));
  assert.equal(current().currentTime, 600);
  expire();
  loadedNews(current());
  assert.equal(current().currentTime, 600);
  assert.deepEqual(choices, []);
}));

for (const wait of ["paused", "offline", "hidden"]) {
  test("a failed episode waits while " + wait + " and only resumes its own play", withClock(async () => {
    const { options, choices } = siblingOptions(CHAIN);
    await player.play(CHAIN[0], "Episode", options);
    const first = current();
    loadedNews(first);
    first.currentTime = 645;
    first.dispatchEvent(new Event("timeupdate"));
    try {
      if (wait === "paused") { first.pause(); first.dispatchEvent(new Event("pause")); }
      if (wait === "offline") navigator.onLine = false;
      if (wait === "hidden") document.hidden = true;
      first.currentTime = 0;
      first.duration = NaN;
      first.error = { code: 2 };
      first.dispatchEvent(new Event("error"));
      stallFor(90);
      assert.equal(current(), first);
      assert.deepEqual(choices, []);
      if (wait === "paused") assert.equal(state.controls.at(-1).ctx.onResumeFailedSource(), true);
      if (wait === "offline") { navigator.onLine = true; window.dispatchEvent(new Event("online")); }
      if (wait === "hidden") { document.hidden = false; document.dispatchEvent(new Event("visibilitychange")); }
      assert.equal(current().src, CHAIN[1]);
      loadedNews(current());
      assert.equal(current().currentTime, 645);
      assert.deepEqual(choices, []);
    } finally { delete document.hidden; delete navigator.onLine; }
  }));
}

test("a delayed reconnect cannot replace a newer episode or request another list", withClock(async () => {
  const { options, choices } = siblingOptions(CHAIN);
  await player.play(CHAIN[0], "Episode", options);
  const failed = current();
  try {
    navigator.onLine = false;
    expire();
    assert.equal(current(), failed);
    const following = siblingOptions(CHAIN.slice(2));
    following.options.item.resumeId = "series:1:3";
    await player.play(CHAIN[2], "Next episode", following.options);
    const fresh = current();
    navigator.onLine = true;
    window.dispatchEvent(new Event("online"));
    failed.dispatchEvent(new Event("play"));
    failed.dispatchEvent(new Event("error"));
    assert.equal(current(), fresh);
    assert.deepEqual(choices, []);
    assert.deepEqual(following.choices, []);
  } finally { delete navigator.onLine; }
}));

test("a commentary selection survives a stall and the replacement track list can change order", withClock(async () => {
  const { options, choices } = siblingOptions(CHAIN);
  await player.play(CHAIN[0], "Episode", options);
  const tracks = () => [{ enabled: true, language: "en" }, { enabled: false, language: "en", label: "Commentary" }];
  current().audioTracks = tracks();
  loadedNews(current());
  state.controls.at(-1).ctx.audioMenu().tracks[1].choose();
  playFor(600);
  stallFor(30);
  assert.equal(current().src, CHAIN[1]);
  current().audioTracks = tracks().reverse();
  loadedNews(current());
  assert.equal(current().currentTime, 600);
  assert.deepEqual(current().audioTracks.map(track => track.enabled), [true, false]);
  assert.deepEqual(choices, []);
}));

for (const direct of [true, false]) {
  test((direct ? "Direct" : "Usenet") + " renewal stays with its own file and does not consume other siblings", withClock(async () => {
    const { options, choices } = siblingOptions(CHAIN.slice(0, 2));
    const calls = [];
    options[direct ? "directRecovery" : "usenetRecovery"] = {
      current: () => true, expired: () => false, next: async () => { calls.push("original"); return CHAIN[2]; },
    };
    options.recoveryForEpisode = url => url === CHAIN[1] ? {
      current: () => true, expired: () => false, next: async () => { calls.push("sibling"); return CHAIN[3]; },
    } : undefined;
    await player.play(CHAIN[0], "Episode", options);
    const tracks = () => [{ enabled: true, language: "en" }, { enabled: false, language: "ja" }];
    current().audioTracks = tracks();
    loadedNews(current());
    state.controls.at(-1).ctx.audioMenu().tracks[1].choose();
    playFor(600);
    for (const [from, target] of [[CHAIN[0], CHAIN[2]], [CHAIN[2], CHAIN[1]], [CHAIN[1], CHAIN[3]]]) {
      assert.equal(current().src, from);
      current().error = { code: 2 };
      current().dispatchEvent(new Event("error"));
      await settle();
      assert.equal(current().src, target);
      current().audioTracks = tracks();
      loadedNews(current());
      assert.equal(current().currentTime, 600);
      assert.deepEqual(current().audioTracks.map(t => t.enabled), [false, true]);
    }
    // A direct renewal that immediately failed has already used this source's request.
    assert.deepEqual(calls, direct ? ["original", "sibling"] : ["original", "original", "sibling"]);
    assert.deepEqual(choices, []);
  }));
}

test("an empty episode ending before a picture keeps the explicit restart at zero on the next file", withClock(async () => {
  const { options, choices } = siblingOptions([CHAIN[0], CHAIN[2]], { requiredStart: 0 });
  options.onNextEpisode = () => assert.fail("cannot leave the requested episode");
  await player.play(CHAIN[0], "Episode", options);
  const empty = current();
  empty.dispatchEvent(new Event("loadedmetadata"));
  empty.currentTime = empty.duration;
  empty.ended = true;
  empty.dispatchEvent(new Event("ended"));
  assert.equal(current().src, CHAIN[2]);
  current().currentTime = 70;
  loadedNews(current());
  assert.equal(current().currentTime, 0);
  assert.deepEqual(choices, []);
}));

test("turning off retry before the replacement opens ends the chain before giving it playback credit", withClock(async () => {
  let enabled = true;
  const { options, choices } = siblingOptions([CHAIN[0], CHAIN[2], CHAIN[3]], { measured: () => assert.fail("late receipt") });
  options.badSourceAutoRetry = () => enabled;
  await player.play(CHAIN[0], "Episode", options);
  expire();
  assert.equal(current().src, CHAIN[2]);
  enabled = false;
  loadedNews(current());
  assert.equal(current().src, CHAIN[2]);
  assert.deepEqual(choices, [undefined]);
}));

for (const reason of ["paused", "offline", "hidden", "owner", "settings", "opt-out", "viewer selected", "manual sources"]) {
  test("automatic episode siblings respect " + reason, withClock(async () => {
    let owner = true, enabled = true;
    const { options, choices } = siblingOptions([CHAIN[0], CHAIN[2]], { current: () => owner, automatic: () => enabled });
    options.viewerSelectedSource = reason === "viewer selected";
    options.badSourceAutoRetry = () => reason !== "opt-out";
    await player.play(CHAIN[0], "Episode", options);
    const first = current();
    try {
      if (reason === "owner") owner = false;
      if (reason === "settings") enabled = false;
      if (reason === "offline") navigator.onLine = false;
      if (reason === "hidden") document.hidden = true;
      if (reason === "paused") first.pause();
      if (reason === "manual sources") state.controls.at(-1).ctx.onTryNextSource();
      else if (["paused", "offline", "hidden"].includes(reason)) stallFor(75);
      else expire();
      assert.equal(current(), first);
      assert.equal(choices.length, Number(["settings", "opt-out", "viewer selected", "manual sources"].includes(reason)));
    } finally { delete document.hidden; delete navigator.onLine; }
  }));
}

test("a direct renewal keeps the unlabelled track and measured episode position", withClock(async () => {
  const { choices, options } = newsSession(async () => CHAIN[2]);
  options.directRecovery = options.usenetRecovery;
  delete options.usenetRecovery;
  Object.assign(options.continuity, { allowUnknownAudio: true, language: "en", episodeSiblings: true });
  await player.play(CHAIN[0], "Episode", options);
  current().audioTracks = [{ enabled: true, language: "und" }];
  loadedNews(current());
  current().currentTime = 53;
  current().error = { code: 2 };
  current().dispatchEvent(new Event("error"));
  await settle();
  assert.equal(current().src, CHAIN[2]);
  current().audioTracks = [{ enabled: true, language: "" }];
  loadedNews(current());
  assert.equal(current().currentTime, 53);
  assert.deepEqual(choices, []);
}));

for (const [code, message, allowed, expired] of [
  [2, "Network read failed", true], [4, "HTTP 410", true], [2, "HTTP 403", false],
  [4, "MEDIA_ELEMENT_ERROR: Format error", true, false],
  [2, "Access denied", false], [3, "Decoder failed", false], [4, "Unsupported format", false],
  [4, "", true, true], [4, "", false, false], [4, "HTTP 403", false, true],
]) test("direct renewal after " + (message || (expired ? "expiry" : "an unexplained failure")), withClock(async () => {
  let attempts = 0;
  const { choices, options } = newsSession(async () => { attempts++; return CHAIN[2]; });
  options.directRecovery = { ...options.usenetRecovery, expired: () => expired };
  delete options.usenetRecovery;
  await player.play(CHAIN[0], "Harbour", options);
  current().error = { code, message };
  current().dispatchEvent(new Event("error"));
  await settle();
  assert.equal(attempts, Number(allowed));
  assert.equal(choices.length, Number(!allowed));
  assert.equal(current().src, allowed ? CHAIN[2] : CHAIN[0]);
}));

test("Usenet can fail before metadata twice and keep the original episode link time and picture", withClock(async () => {
  const floors = [], urls = [CHAIN[2], CHAIN[3]];
  const { choices, options } = newsSession(async floor => { floors.push(floor); return urls.shift() ?? null; }, { startSeconds: 136.5 });
  await player.play(CHAIN[0], "Harbour", options);
  const token = player.currentPlayToken();
  const first = current();
  first.duration = NaN;
  expire(first); expire(first); await settle();
  assert.equal(current().src, CHAIN[2]);
  expire(first); expire(); await settle();
  assert.equal(current().src, CHAIN[3]);
  loadedNews(current(), 3840, 2160);
  assert.equal(current().currentTime, 136.5);
  assert.equal(player.currentPlayToken(), token);
  assert.deepEqual(floors, [1080, 1080]);
  assert.deepEqual(choices, []);
}));

test("a long pause never opens a Usenet link and a real resume failure keeps the last position", withClock(async () => {
  let calls = 0;
  const { choices, options } = newsSession(async floor => { assert.equal(floor, 2160); calls++; return CHAIN[3]; });
  await player.play(CHAIN[0], "Harbour", options);
  const paused = current();
  loadedNews(paused, 3840, 2160);
  paused.currentTime = 3594.75;
  paused.pause(); paused.dispatchEvent(new Event("pause"));
  mock.timers.tick(45 * 60_000);
  paused.currentTime = 0;
  expire(paused); await settle();
  assert.equal(calls, 0);
  assert.deepEqual(choices, []);
  assert.equal(state.controls.at(-1).ctx.onResumeFailedSource(), true);
  await settle();
  assert.equal(calls, 1);
  assert.equal(current().src, CHAIN[3]);
  loadedNews(current(), 3840, 2160);
  assert.equal(current().currentTime, 3594.75);
  assert.deepEqual(choices, []);
}));

test("a delayed Usenet lookup is single-flight, abortable, and retired by a new play or owner", withClock(async () => {
  for (const change of ["close", "replace", "owner", "disable", "recover"]) {
    let resolve, calls = 0, live = true, enabled = true, signal;
    const { options } = newsSession((_, abort) => {
      calls++; signal = abort;
      return new Promise(done => { resolve = done; });
    }, { badSourceAutoRetry: () => enabled });
    options.continuity.current = () => live;
    await player.play(CHAIN[0], "Harbour", options);
    const old = current();
    loadedNews(old);
    if (change === "recover") { playFor(50); stallFor(45); }
    else { expire(old); expire(old); }
    assert.equal(calls, 1, change);
    if (change === "close") player.close();
    if (change === "replace") await player.play(CHAIN[1], "A different episode");
    if (change === "owner") live = false;
    if (change === "disable") enabled = false;
    if (change === "recover") { old.currentTime++; old.readyState = 4; old.dispatchEvent(new Event("playing")); }
    resolve(CHAIN[3]); await settle();
    assert.equal(current().src, change === "replace" ? CHAIN[1] : CHAIN[0], change);
    if (["close", "replace"].includes(change)) assert.equal(signal.aborted, true);
    player.close();
  }
}));

test("Usenet opt-out, cancellation and lower decoded pictures never continue automatically", withClock(async () => {
  for (const change of ["disable", "cancel", "lower", "short"]) {
    let calls = 0;
    const { choices, options } = newsSession(async () => { calls++; return CHAIN[3]; }, { badSourceAutoRetry: () => change !== "disable" });
    await player.play(CHAIN[0], "Harbour", options);
    loadedNews(current());
    current().currentTime = 345;
    if (change === "cancel") {
      current().error = { code: 1 };
      current().dispatchEvent(new Event("error"));
    } else expire();
    await settle();
    if (change === "lower" || change === "short") {
      assert.equal(current().src, CHAIN[3]);
      if (change === "short") current().duration = 300;
      loadedNews(current(), 1280, 720);
      assert.equal(choices.length, 1, change);
    } else assert.equal(calls, 0, change);
    player.close();
  }
}));

test("a paused Usenet element resetting to zero cannot discard the last deliberate position", withClock(async () => {
  const { options } = newsSession(async () => CHAIN[2]);
  await player.play(CHAIN[0], "Harbour", options);
  const first = current();
  loadedNews(first);
  first.currentTime = 3421;
  first.pause(); first.dispatchEvent(new Event("pause"));
  first.currentTime = 0;
  first.readyState = 0;
  first.dispatchEvent(new Event("timeupdate"));
  first.dispatchEvent(new Event("play"));
  expire(first); await settle();
  loadedNews(current());
  assert.equal(current().currentTime, 3421);
}));

test("a Usenet resume stuck in the closing seconds recovers only after sustained buffering", withClock(async () => {
  let calls = 0;
  const { options } = newsSession(async () => { calls++; return CHAIN[2]; });
  await player.play(CHAIN[0], "Harbour", options);
  const first = current();
  loadedNews(first);
  first.currentTime = 3594;
  first.pause(); first.dispatchEvent(new Event("pause"));
  mock.timers.tick(45 * 60_000);
  await first.play(); first.dispatchEvent(new Event("play"));
  stallFor(29); await settle();
  assert.equal(calls, 0, "no lookup is due just because the source was paused");
  stallFor(1); await settle();
  assert.equal(calls, 1);
  assert.equal(current().src, CHAIN[2]);
  loadedNews(current());
  assert.equal(current().currentTime, 3594);
}));

test("a healthy Usenet resume restores the ordinary end hold as soon as playback advances", withClock(async () => {
  let calls = 0;
  const { options } = newsSession(async () => { calls++; return CHAIN[2]; });
  await player.play(CHAIN[0], "Harbour", options);
  const first = current();
  loadedNews(first);
  first.currentTime = 3594;
  first.pause(); first.dispatchEvent(new Event("pause"));
  mock.timers.tick(45 * 60_000);
  await first.play(); first.dispatchEvent(new Event("play"));
  first.currentTime++;
  first.dispatchEvent(new Event("timeupdate"));
  stallFor(60); await settle();
  assert.equal(calls, 0);
  assert.equal(current(), first);
}));

test("a failed Usenet resume seek passes the requested offset through to the next file", withClock(async () => {
  for (const failure of ["error", "stall"]) {
    const urls = [CHAIN[2], CHAIN[3]];
    const { options } = newsSession(async () => urls.shift(), { startSeconds: 1200.25 });
    await player.play(CHAIN[0], "Harbour", options);
    expire(); await settle();
    const second = current();
    second.seeking = true;
    second.dispatchEvent(new Event("loadedmetadata"));
    second.dispatchEvent(new Event("seeking"));
    second.currentTime = 19;
    if (failure === "error") expire(second);
    else stallFor(45);
    await settle();
    assert.equal(current().src, CHAIN[3], failure);
    loadedNews(current(), 3840, 2160);
    assert.equal(current().currentTime, 1200.25, failure);
    player.close();
  }
}));

for (const action of ["dead", "playing", "press then dead", "controller", "media pause", "HLS seek", "HLS clamp"]) {
  test("a pending account position belongs to the whole play · " + action, withClock(async () => {
    let answer;
    state.progress = [];
    state.confirmedPosition = () => answer;
    const item = { id: "tt77", type: "movie", name: "Movie" };
    const playlist = action.startsWith("HLS");
    await player.play(playlist ? "https://media.test/show.m3u8" : CHAIN[0], "Movie",
      { item, fallbacks: playlist ? undefined : CHAIN, onShowSources: () => true });
    const first = current();
    if (action === "press then dead") state.host.dispatchEvent(new Event("click"));
    if (action === "controller") assert.equal(player.handlePlayerGamepad({ action: "sources" }), true);
    if (action === "playing") {
      first.readyState = 4;
      first.currentSrc = first.src;
      first.dispatchEvent(new Event("loadedmetadata"));
      first.currentTime = 2;
      first.dispatchEvent(new Event("playing"));
    }
    if (!playlist && action !== "controller" && action !== "media pause") {
      first.dispatchEvent(new Event("error"));
      await settle();
      assert.notEqual(current(), first);
    }
    const video = current();
    video.currentSrc = video.src;
    video.readyState = 4;
    video.dispatchEvent(new Event("loadedmetadata"));
    const at = action === "playing" ? 12 : playlist ? 35 : 6;
    video.currentTime = at;
    if (action === "media pause") video.dispatchEvent(new Event("pause"));
    answer = 100;
    window.dispatchEvent(new Event("vortx:playback-viewer-checked"));
    assert.equal(video.currentTime, action === "dead" ? 100 : at);
    mock.timers.tick(6 * S);
    video.currentTime = at + 6;
    video.dispatchEvent(new Event("timeupdate"));
    assert.deepEqual(state.progress, []);
    if (playlist) {
      state.controls.at(-1).ctx.onViewerSeek(20);
      video.currentTime = action === "HLS seek" ? 20 : 22;
      video.dispatchEvent(new Event("seeked"));
      assert.deepEqual(state.progress, action === "HLS seek" ? [20] : []);
    }
  }));
}

for (const mode of ["paused", "ahead", "moved", "playing"]) {
  test("the first reply cannot redate a pause · " + mode, withClock(async () => {
    let checked = false;
    state.confirmed = () => checked;
    state.frames = [];
    if (mode === "ahead") state.confirmedPosition = () => checked ? 200 : undefined;
    await player.play(CHAIN[0], "Movie", { item: { id: "tt77", type: "movie", name: "Movie" } });
    const video = current();
    video.readyState = 4;
    video.currentSrc = video.src;
    video.dispatchEvent(new Event("loadedmetadata"));
    video.currentTime = 109;
    video.pause();
    const at = Date.now();
    video.dispatchEvent(new Event("pause"));
    mock.timers.tick(6000);
    window.dispatchEvent(new Event("pagehide"));
    const before = state.frames.length;
    assert.ok(before > 0);
    if (mode === "moved") video.currentTime = 200;
    if (mode === "playing") await video.play();
    checked = true;
    window.dispatchEvent(new Event("vortx:playback-viewer-checked"));
    window.dispatchEvent(new Event("vortx:playback-viewer-checked"));
    assert.deepEqual(state.frames.slice(before), mode === "paused" || mode === "ahead" ? [[109, at]] : []);
    assert.ok(state.frames.slice(0, before).every(([position, stamp]) => position === 109 && stamp === at));
  }));
}

test("an early answer applies to a Home resume but cannot retarget an explicit link", withClock(async () => {
  const item = { id: "tt77", type: "movie", name: "Movie" };
  for (const home of [true, false]) {
    state.progress = [];
    state.saved = 39;
    let answer;
    state.confirmedPosition = () => answer;
    const continuity = home ? { current: () => true, automatic: () => true, requiredStart: 39,
      measured() {}, choose: () => assert.fail("valid Home resume") } : undefined;
    await player.play(CHAIN[0], "Movie", { item, startSeconds: 39, continuity });
    const video = current();
    video.currentSrc = video.src;
    video.readyState = 4;
    video.dispatchEvent(new Event("loadedmetadata"));
    assert.equal(video.currentTime, 39);
    video.currentTime = 45;
    answer = 130;
    window.dispatchEvent(new Event("vortx:playback-viewer-checked"));
    assert.equal(video.currentTime, home ? 130 : 45);
    player.close();
  }
}));
