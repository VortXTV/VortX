import { test } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { createKeySeek } from "./playerSeek.ts";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";
const deferred = () => { let resolve; const promise = new Promise((r) => { resolve = r; }); return { promise, resolve }; };
const state = globalThis.__playerSourceFence = { createKeySeek, gate: deferred(), importStarted: false, instances: [], controls: [], popupOpen: false };
const hlsMock = `
  const state = globalThis.__playerSourceFence;
  state.importStarted = true; await state.gate.promise;
  export const ErrorTypes = { NETWORK_ERROR: "network", MEDIA_ERROR: "media" };
  export default class Hls {
    static Events = { MEDIA_ATTACHED: "attached", ERROR: "error", AUDIO_TRACKS_UPDATED: "audio",
      MANIFEST_LOADED: "manifest", KEY_LOADING: "key" };
    static isSupported() { return true; }
    constructor() { this.handlers = new Map(); this.starts = 0; this.recovers = 0; this.destroyed = false; state.instances.push(this); }
    loadSource(url) { this.url = url; }
    attachMedia(video) { this.video = video; }
    on(event, handler) { this.handlers.set(event, handler); }
    startLoad() { this.starts++; }
    recoverMediaError() { this.recovers++; }
    destroy() { this.destroyed = true; }
  }
`;
const mocks = {
  "hls.js": hlsMock,
  "./dom": "export const el = () => globalThis.__playerSourceFence.host;",
  "./store": "export const cwPosition = () => 0; export const recordProgress = (...args) => globalThis.__playerSourceFence.recorded?.push(args); export const captureProgressAdmission = () => () => true;",
  "./settings": "export const onBrowserPermissionsChange = () => () => {}; export const getSettings = () => ({ skipStep: 10, subtitlesMode: 'always', subtitleLang: globalThis.__playerSourceFence.preferredSubtitleLanguage ?? '', ...globalThis.__playerSourceFence.languageOverrides });",
  "./desktop": "export const nativePlaybackOwned = () => false;",
  "./nativePlayer": "export const releaseNative = () => {};",
  "./subtitleTimingStore": "export const timingKey = () => null; export const loadTiming = () => null; export const saveTiming = () => {};",
  "./playerControls": `export function mountControls(host, video, ctx) {
    const keys = globalThis.__playerSourceFence.createKeySeek(video, ctx.canSeek, () => {});
    const control = { ctx, video, seekKey: keys.press, hls: undefined, disposed: false, setHls(value) { this.hls = value; }, dispose() { keys.dispose(); this.disposed = true; }, refreshSubtitles() {}, setTimingStatus() {}, setAutoMuted() {}, consumeAutoMuted() { return false; }, toast() {}, timingNotice() {}, notice() {}, setSkipSegments() {},
      // Stands in for the live controls' own dismissSurface: the timing surface tests mount real controls.
      dismissSurface() { return globalThis.__playerSourceFence.dismissSurface?.() ?? false; } };
    globalThis.__playerSourceFence.controls.push(control); return control;
  }`,
};
registerHooks({ resolve(specifier, context, next) {
  if (mocks[specifier] && /\/player\.ts$/.test(context.parentURL ?? "")) return { url: "data:text/javascript," + encodeURIComponent(mocks[specifier]), shortCircuit: true };
  if (/^\.\/[\w-]+$/.test(specifier) && /\/(trailerPlayback|cuePreview|watchTogether|captionTranslation|captionTranslationMenu|captionVoice|miniPlayer|titleSkip|titleSkipMenu|videoReplay|replayMenu|sceneCare|sceneMenu|postPlayView|upNextView|playbackShortcuts|posterOwner|offlinePlayer|offlineViewer|offlineStorage|offlineInventory)\.ts$/.test(context.parentURL ?? "")) {
    return { url: new URL(specifier + ".ts", context.parentURL).href, shortCircuit: true };
  }
  // Pure helper modules the player imports unmocked (e.g. ./subtitleCues, ./subtitleFile, ./subtitleTiming, and the timing
  // contract they import) resolve to their .ts source, as do the real controls the timing surface tests mount, the
  // real settings those controls read (which take the automatic timing default from the contract), and the TV
  // remote layer with its own imports, including the router and the link parser it reads.
  if (/^\.\/[\w-]+$/.test(specifier) && /\/(player|liveLocks|trackPreferences|subtitleLanguageFilter|preparedEpisodeVideo|usenetReleaseMemory|playerControls|playbackProblem|webPlaybackInfo|playbackMeters|playerBrowseView|playerBrowse|episodeNavigation|episodeShuffle|sourceSearch|streamRanking|archiveSource|desktop|filmOrder|series|vortxLink|playerTiming|scrubFrames|hostedPreview|router|settings|sourceBadges|sourceBadgeColours|themeFile|subtitleCues|subtitleFile|subtitleTiming|tvnav|captionStyle|viewerLocal|savedMoments|playbackSpeed|legacyCaptions|captionRenderer|profiles|store|liveGuide|nativeProfileEvents|watchHistoryDevice|familyPicker|hiddenRecommendations|homeChoices|skip|addon|detailCredits|castMatches|seriesSubtitles|streamSubtitles|seasonSubtitles|seasonSubtitleStore|seasonFilesView|captionReading|readingDictionary)\.ts$/.test(context.parentURL ?? "")) return { url: new URL(specifier + ".ts", context.parentURL).href, shortCircuit: true };
  return next(specifier, context);
} });
class Video extends EventTarget {
  constructor() { super(); this.kind = "video"; this.currentTime = 0; this.duration = 100; this.muted = false; this.volume = 1; this.paused = false; this.plays = 0; this.textTracks = []; }
  setAttribute() {} removeAttribute() {} load() {} canPlayType() { return ""; }
  appendChild(track) { this.textTracks.push(Object.assign(track.track, { language: track.srclang, kind: track.kind })); }
  play() { this.plays++; return Promise.resolve(); } pause() { this.paused = true; }
}
const classes = new Set(["hidden"]);
state.host = { children: [], classList: { add: (value) => classes.add(value), remove: (value) => classes.delete(value), contains: (value) => classes.has(value) },
  setAttribute() {}, appendChild(video) { this.children.push(video); }, querySelector(selector) {
    if (selector === "video") return this.children.find((video) => video.kind === "video") ?? null;
    // With real controls mounted (state.surfaceHost), the player asks them which surface is open.
    if (state.surfaceHost && selector.startsWith(".pl-")) return state.surfaceHost.querySelector(selector);
    if (selector === ".pl-menu:not([hidden])") return state.popupOpen ? {} : null;
    return null;
  },
  addEventListener() {}, removeEventListener() {}, set innerHTML(_html) { this.children = []; },
};
globalThis.HTMLElement = class extends EventTarget {};
globalThis.document = new EventTarget();
document.createElement = (tag) => {
  if (tag === "track") return { track: { mode: "showing" }, addEventListener() {} }; // model a browser-selected default
  assert.equal(tag, "video");
  return new Video();
};
globalThis.window = new EventTarget(); window.setTimeout = setTimeout; window.clearTimeout = clearTimeout;
Object.defineProperty(globalThis, "navigator", { configurable: true, value: { userAgent: "Chrome" } });
const player = await import("./player.ts");
const waitFor = async (ready) => { for (let attempt = 0; attempt < 100 && !ready(); attempt++) await new Promise((resolve) => setImmediate(resolve)); assert.ok(ready()); };

test("close and fallback during the lazy HLS import cannot attach an old source or overwrite current controls", async () => {
  const closing = player.play("https://media.test/closing.m3u8", "Closing");
  await waitFor(() => state.importStarted);
  const closed = state.controls.at(-1);
  let unloaded = false;
  closed.video.load = () => { unloaded = true; };
  player.close();
  assert.equal(closed.disposed, true);
  assert.equal(closed.video.paused, true);
  assert.equal(unloaded, true);
  const pending = player.play("https://media.test/old.m3u8", "Old", { fallbacks: ["https://media.test/old.m3u8", "https://media.test/new.mp4"] });
  const first = state.controls.at(-1), oldVideo = first.video;
  first.ctx.onTryNextSource();
  const current = state.controls.at(-1); assert.equal(current.video.src, "https://media.test/new.mp4"); assert.equal(first.disposed, true);
  state.gate.resolve(); await Promise.all([closing, pending]);
  assert.equal(closed.video.plays, 0);
  assert.equal(state.instances.length, 0, "a superseded import must never allocate a worker-backed HLS instance");
  assert.equal(current.hls, null); assert.equal(oldVideo.plays, 0);
  player.close();
});

test("late callbacks from a destroyed HLS instance cannot recover, play, or advance its replacement", async () => {
  await player.play("https://media.test/one.m3u8", "One", { fallbacks: ["https://media.test/one.m3u8", "https://media.test/two.m3u8", "https://media.test/three.mp4"] });
  const first = state.instances.at(-1), firstControl = state.controls.at(-1);
  firstControl.ctx.onTryNextSource(); await waitFor(() => state.instances.at(-1) !== first);
  const current = state.instances.at(-1), currentControl = state.controls.at(-1), controlsBefore = state.controls.length;
  assert.equal(first.destroyed, true); assert.equal(currentControl.hls, current);
  first.handlers.get("attached")();
  for (const type of ["network", "media", "other"]) first.handlers.get("error")(null, { fatal: true, type });
  assert.equal(first.video.plays, 0); assert.equal(first.starts, 0); assert.equal(first.recovers, 0);
  assert.equal(current.starts, 0); assert.equal(current.recovers, 0); assert.equal(state.controls.length, controlsBefore);
  current.handlers.get("error")(null, { fatal: true, type: "network" });
  current.handlers.get("error")(null, { fatal: true, type: "media" });
  assert.equal(current.starts, 1); assert.equal(current.recovers, 1);
  player.close(); assert.equal(current.destroyed, true);
  current.handlers.get("attached")(); current.handlers.get("error")(null, { fatal: true, type: "network" });
  assert.equal(current.video.plays, 0); assert.equal(current.starts, 1);
});

test("an import that completes after host removal cannot create a worker", async () => {
  const host = state.host;
  const workers = state.instances.length;
  try {
    const pending = player.play("https://media.test/removed.m3u8", "Removed");
    state.host = null;
    await pending;
    assert.equal(state.instances.length, workers);
  } finally {
    state.host = host;
    player.close();
  }
});

test("a removed host cannot keep an HLS worker or write progress after close", async () => {
  const host = state.host;
  let advances = 0;
  state.recorded = [];
  try {
    await player.play("https://media.test/closing.m3u8", "Removed", {
      item: { type: "series", id: "fixture", name: "Show", resumeId: "ep1" },
      onNextEpisode: () => { advances++; },
    });
    const control = state.controls.at(-1), stream = state.instances.at(-1);
    state.host = null;
    player.close();
    assert.ok(stream.destroyed && control.disposed);
    stream.handlers.get("attached")();
    stream.handlers.get("error")(null, { type: "network", fatal: true });
    for (const kind of ["playing", "timeupdate", "ended"]) control.video.dispatchEvent(new Event(kind));
    assert.equal(stream.starts, 0);
    assert.equal(control.video.plays, 0);
    assert.deepEqual(state.recorded, []);
    assert.equal(advances, 0);
  } finally {
    state.host = host;
    player.close();
  }
});

function pressC(options = {}) {
  const event = new Event("keydown", { cancelable: true });
  for (const [key, value] of Object.entries({ code: "KeyC", ...options })) {
    Object.defineProperty(event, key, { value });
  }
  document.dispatchEvent(event);
  return event.defaultPrevented;
}

function pressKey(code, options = {}) {
  const event = new Event("keydown", { cancelable: true });
  for (const [key, value] of Object.entries({ code, ...options })) {
    Object.defineProperty(event, key, { value });
  }
  document.dispatchEvent(event);
  return event;
}

// The shortcut stays a preview until release and the end of the tap window.
function releaseSeek(key) {
  const original = window.setTimeout;
  let settle;
  try {
    window.setTimeout = (fn, ms) => { assert.equal(ms, 200); settle = fn; return 0; };
    document.dispatchEvent(document.body ? new FakeEvent("keyup", { key }) : Object.assign(new Event("keyup"), { key }));
  } finally { window.setTimeout = original; }
  assert.equal(typeof settle, "function");
  settle();
}

test("C uses the exact preferred language, toggles a matching track off, and leaves unmatched tracks alone", async () => {
  state.preferredSubtitleLanguage = "fr-CA";
  await player.play("https://media.test/shortcuts.mp4", "Shortcuts");
  const video = state.controls.at(-1).video;
  const english = { kind: "subtitles", language: "eng", mode: "showing" };
  const french = { kind: "subtitles", language: "fr-FR", mode: "disabled" };
  const preferred = { kind: "captions", language: "fra-CA", mode: "disabled" };
  const metadata = { kind: "metadata", language: "fr-CA", mode: "hidden" };
  video.textTracks.push(english, french, preferred, metadata);

  const editable = Object.assign(new HTMLElement(), { isContentEditable: true });
  assert.equal(pressC({ ctrlKey: true }), false);
  assert.equal(pressC({ repeat: true }), false);
  assert.equal(pressC({ target: editable }), false);
  assert.equal(english.mode, "showing");
  assert.equal(pressC(), true);
  assert.deepEqual(video.textTracks.map(({ mode }) => mode), ["disabled", "disabled", "showing", "hidden"]);
  assert.equal(pressC(), true);
  assert.equal(preferred.mode, "disabled");

  french.mode = "showing";
  assert.equal(pressC(), true, "another regional variant also counts as the preferred language");
  assert.equal(french.mode, "disabled");
  english.mode = "showing";
  state.preferredSubtitleLanguage = "de";
  assert.equal(pressC(), false);
  assert.equal(english.mode, "showing");
  player.close();
  assert.equal(pressC(), false);
});

test("C matches saved two-letter languages to ISO 639-2 even when browser locale data does not", async () => {
  const canonicalize = Intl.getCanonicalLocales;
  Intl.getCanonicalLocales = (tag) => [tag];
  try {
    await player.play("https://media.test/aliases.mp4", "Language aliases");
    const video = state.controls.at(-1).video;
    const english = { kind: "subtitles", language: "eng", mode: "disabled" };
    const french = { kind: "captions", language: "fra", mode: "disabled" };
    video.textTracks.push(english, french);

    state.preferredSubtitleLanguage = "en";
    assert.equal(pressC(), true);
    assert.equal(english.mode, "showing");
    assert.equal(pressC({ shiftKey: true }), false);
    state.preferredSubtitleLanguage = "fr";
    assert.equal(pressC(), true);
    assert.deepEqual([english.mode, french.mode], ["disabled", "showing"]);
    assert.equal(pressC(), true);
    assert.equal(french.mode, "disabled");
  } finally {
    Intl.getCanonicalLocales = canonicalize;
    player.close();
  }
});

test("common player shortcuts use current controls, guard focused controls, and stay source-scoped", async () => {
  let next = 0;
  await player.play("https://media.test/keyboard.mp4", "Keyboard", { onNextEpisode: () => next++ });
  const video = state.controls.at(-1).video;
  const autoplayPlays = video.plays;

  video.paused = true;
  assert.equal(pressKey("Space").defaultPrevented, true);
  assert.equal(video.plays, autoplayPlays + 1);
  video.paused = true;
  assert.equal(pressKey("KeyK", { key: "k" }).defaultPrevented, true, "letter shortcuts use the localized key value");
  assert.equal(video.plays, autoplayPlays + 2);

  video.currentTime = 50;
  assert.equal(pressKey("KeyJ", { key: "j" }).defaultPrevented, true);
  assert.equal(video.currentTime, 50);
  releaseSeek("j");
  assert.equal(video.currentTime, 40);
  assert.equal(pressKey("KeyL", { key: "l" }).defaultPrevented, true);
  assert.equal(video.currentTime, 40);
  releaseSeek("l");
  assert.equal(video.currentTime, 50);
  assert.equal(pressKey("ArrowLeft").defaultPrevented, true);
  assert.equal(video.currentTime, 50);
  releaseSeek("ArrowLeft");
  assert.equal(video.currentTime, 40);
  assert.equal(pressKey("ArrowRight").defaultPrevented, true);
  assert.equal(video.currentTime, 40);
  releaseSeek("ArrowRight");
  assert.equal(video.currentTime, 50);

  video.volume = 0;
  video.muted = true;
  pressKey("ArrowUp");
  assert.equal(video.volume, 0.1);
  assert.equal(video.muted, false, "volume up restores sound from mute-at-zero");
  pressKey("ArrowDown");
  assert.equal(video.volume, 0);
  assert.equal(video.muted, true, "volume down to zero mutes");
  pressKey("KeyM");
  assert.equal(video.muted, false);

  assert.equal(pressKey("KeyF").defaultPrevented, false, "unsupported fullscreen is not claimed by the shortcut");
  assert.equal(pressKey("KeyN").defaultPrevented, true);
  assert.equal(next, 1);
  assert.equal(pressKey("KeyN", { repeat: true }).defaultPrevented, false);
  assert.equal(next, 1, "repeat cannot advance episodes twice");

  const editable = Object.assign(new HTMLElement(), { isContentEditable: true });
  video.currentTime = 50;
  assert.equal(pressKey("ArrowLeft", { target: editable }).defaultPrevented, false);
  assert.equal(video.currentTime, 50);

  state.popupOpen = true;
  assert.equal(pressKey("KeyJ", { key: "j" }).defaultPrevented, false, "playback shortcuts yield to an open player menu");
  assert.equal(video.currentTime, 50);
  state.popupOpen = false;

  const control = Object.assign(new HTMLElement(), { matches: (selector) => selector.startsWith("button") });
  assert.equal(pressKey("Space", { target: control }).defaultPrevented, false);
  assert.equal(video.plays, autoplayPlays + 2, "focused player controls retain native activation");

  player.close();
  assert.equal(pressKey("Space").defaultPrevented, false);
  assert.equal(video.plays, autoplayPlays + 2, "closed sources no longer own the keyboard");
});

test("late add-on subtitles preserve the active source's manual CC choice and never attach to a retired source", async () => {
  state.preferredSubtitleLanguage = "fr";
  globalThis.fetch = async () => new Response("WEBVTT");
  const subtitles = deferred();
  await player.play("https://media.test/before.mp4", "Late add-ons", {
    fallbacks: ["https://media.test/before.mp4", "https://media.test/current.mp4"],
    subtitles: subtitles.promise,
  });
  const old = state.controls.at(-1);
  old.ctx.onTryNextSource();
  const current = state.controls.at(-1);
  const english = { kind: "captions", language: "en", mode: "disabled" };
  current.video.textTracks.push(english);
  current.ctx.onSelectSubtitle(english);
  subtitles.resolve([{ lang: "fra", url: "https://media.test/late.vtt" }]);
  await waitFor(() => current.video.textTracks.length === 2);
  assert.deepEqual(current.video.textTracks.map(({ mode }) => mode), ["showing", "disabled"]);
  assert.equal(old.video.textTracks.length, 0);
  player.close();
});

test("only the fallback that delivered a current picture can supply a Continue Watching file", async () => {
  const first = "https://media.test/missing.mp4", second = "https://media.test/works.mp4";
  state.recorded = [];
  const confirmed = [];
  await player.play(first, "Film", { item: { type: "movie", id: "tt71", name: "Film" }, fallbacks: [first, second],
    continueSource: url => { confirmed.push(url); return "a".repeat(64); } });
  const missing = state.controls.at(-1).video;
  missing.error = { code: 2 };
  missing.dispatchEvent(new Event("error"));
  missing.dispatchEvent(new Event("playing"));
  assert.deepEqual(confirmed, []);
  const works = state.controls.at(-1).video;
  Object.assign(works, { videoWidth: 1280, videoHeight: 720, currentSrc: second, currentTime: 12 });
  works.dispatchEvent(new Event("playing"));
  works.dispatchEvent(new Event("timeupdate"));
  assert.deepEqual(confirmed, [second]);
  assert.equal(state.recorded.at(-1)[4], "a".repeat(64));
  player.close();
});

test("a late picture after playing can still confirm a Continue Watching file once", async () => {
  const url = "https://media.test/late-picture.mp4";
  state.recorded = [];
  const confirmed = [];
  await player.play(url, "Film", { item: { type: "movie", id: "tt71", name: "Film" },
    continueSource: value => { confirmed.push(value); return "b".repeat(64); } });
  const video = state.controls.at(-1).video;
  Object.assign(video, { currentSrc: url, currentTime: 8, readyState: 2 });
  video.dispatchEvent(new Event("playing"));
  assert.deepEqual(confirmed, []);
  Object.assign(video, { currentTime: 12, videoWidth: 1280, videoHeight: 720 });
  video.dispatchEvent(new Event("timeupdate"));
  video.dispatchEvent(new Event("timeupdate"));
  assert.deepEqual(confirmed, [url]);
  assert.equal(state.recorded.at(-1)[4], "b".repeat(64));
  player.close();
});

test("a late change of address cannot claim a picture that started on another file", async () => {
  const url = "https://media.test/late-address.mp4";
  state.recorded = [];
  const confirmed = [];
  await player.play(url, "Film", { item: { type: "movie", id: "tt71", name: "Film" },
    continueSource: value => { confirmed.push(value); return "b".repeat(64); } });
  const video = state.controls.at(-1).video;
  Object.assign(video, { currentSrc: "https://media.test/elsewhere.mp4", currentTime: 8, readyState: 2 });
  video.dispatchEvent(new Event("playing"));
  Object.assign(video, { currentSrc: url, currentTime: 12, videoWidth: 1280, videoHeight: 720 });
  video.dispatchEvent(new Event("timeupdate"));
  assert.deepEqual(confirmed, []);
  player.close();
});

test("only a full trailer can seek once in place on a stall and its old timer cannot pause a replacement", async t => {
  let callback;
  window.setInterval = (fn, ms) => { assert.equal(ms, 8000); callback = fn; return 3; };
  window.clearInterval = id => { assert.equal(id, 3); callback = undefined; };
  t.after(() => { player.close(); delete window.setInterval; delete window.clearInterval; });
  const full = async () => {
    await player.play("https://media.test/trailer.mp4", "Film · Trailer", { trailer: true });
    const video = state.controls.at(-1).video;
    const range = { length: 1, start: () => 0, end: () => 100 };
    Object.assign(video, { currentTime: 32, seekable: range, buffered: range });
    video.dispatchEvent(new Event("playing"));
    return video;
  };
  const clip = await full();
  const plays = clip.plays;
  callback();
  assert.ok(clip.currentTime > 32 && clip.currentTime < 32.25);
  assert.equal(clip.plays, plays);
  clip.dispatchEvent(new Event("playing"));
  callback();
  assert.equal(clip.paused, true);
  assert.equal(callback, undefined);
  await full();
  const stale = callback;
  await player.play("https://media.test/film.mp4", "Film · Trailer");
  const movie = state.controls.at(-1).video;
  movie.dispatchEvent(new Event("playing"));
  assert.equal(callback, undefined);
  stale();
  assert.equal(movie.paused, false);
  assert.equal(movie.currentTime, 0);
});

test("each source reports whether it failed before playing or started, and only while it is current", async () => {
  const outcomes = [];
  await player.play("https://media.test/missing.mp4", "Outcomes", {
    fallbacks: ["https://media.test/missing.mp4", "https://media.test/works.mp4", "https://media.test/spare.mp4"],
    onSourceOutcome: (url, outcome) => outcomes.push([url, outcome]),
  });
  const missing = state.controls.at(-1).video;
  missing.error = { code: 2 };
  missing.dispatchEvent(new Event("error"));
  const works = state.controls.at(-1).video;
  assert.notEqual(works, missing, "the failure advanced to the next source");
  missing.dispatchEvent(new Event("playing"));
  missing.dispatchEvent(new Event("error"));
  works.dispatchEvent(new Event("playing"));
  works.dispatchEvent(new Event("playing"));
  works.error = { code: 3 };
  works.dispatchEvent(new Event("error"));
  assert.deepEqual(outcomes, [
    ["https://media.test/missing.mp4", { kind: "failed", code: 2 }],
    ["https://media.test/works.mp4", { kind: "played" }],
  ]);
  player.close();
});

// Timing surfaces (design S3 and S5, task W5). main.ts closes the player from a document keydown listener
// added at boot (webapp/src/main.ts:335-346). The stand-in below is added the same way, before the player
// exists, on a document whose events capture down and bubble up as a browser's do.
const { initialTiming, reduceTiming, statusText } = await import("./subtitleTiming.ts");
const { TIMING_COPY } = await import("./subtitleTimingContract.ts");
const WEB_CONTEXT = { settingOn: true, communityGate: false, playerCanCheck: false, delayAvailable: true, postsCommunity: false };
const FIXTURE_CUES = [
  { startMs: 60_000, endMs: 62_000, text: "First line" },
  { startMs: 69_000, endMs: 70_500, text: "Second line" },
  { startMs: 400_000, endMs: 401_000, text: "Much later" },
];

async function withTimingSurfaces(run, { beforeControls, subtitleMenu } = {}) {
  const realDocument = globalThis.document;
  const dom = createFakeDom({
    Base: globalThis.HTMLElement,
    createElement: (tag) => (tag === "video" ? new Video() : tag === "track" ? { track: { mode: "showing" }, addEventListener() {} } : undefined),
  });
  const reached = { global: 0 };
  globalThis.document = dom.document;
  dom.document.addEventListener("keydown", (event) => { if (event.key === "Escape") reached.global += 1; });
  let controller = null;
  try {
    await player.play("https://media.test/timing-surfaces.mp4", "Timing surfaces");
    const video = state.controls.at(-1).video;
    video.style = {};
    video.textTracks.push({ kind: "subtitles", language: "fr", label: "FR", mode: "showing" });
    const machine = reduceTiming(initialTiming(WEB_CONTEXT), { type: "mount", subtitleKey: "addon:fixture", kind: "addon", eligible: true, record: null }).state;
    const snapshot = { state: machine, status: statusText(machine), active: { key: "addon:fixture", cues: FIXTURE_CUES } };
    const actions = [];
    const surface = dom.document.createElement("div");
    dom.document.body.appendChild(surface);
    state.surfaceHost = surface;
    // Anything the app wires at boot (the TV remote layer) is added before the player's controls, as it is there.
    await beforeControls?.(dom);
    const { mountControls } = await import("./playerControls.ts");
    controller = mountControls(surface, video, {
      title: "Timing surfaces", subtitleMenu,
      skipStep: 10,
      onSelectSubtitle() {},
      timing: () => snapshot,
      onTimingAction: (action) => { actions.push(action); return true; },
    });
    const live = controller;
    state.dismissSurface = () => live.dismissSurface();
    await run({ dom, surface, video, controller, actions, reached });
  } finally {
    controller?.dispose();
    state.dismissSurface = undefined;
    state.surfaceHost = undefined;
    player.close();
    globalThis.document = realDocument;
  }
}

test("Escape inside the line picker or the ear bar closes only that surface and never reaches the global handler", async () => {
  await withTimingSurfaces(async ({ dom, surface, video, actions, reached }) => {
    const menu = surface.querySelector("#pl-menu-subs");
    const bar = surface.querySelector("#pl-earbar");
    const press = (key, target = dom.document.activeElement) => { const event = keydown(key); target.dispatchEvent(event); return event; };
    const row = (id) => menu.querySelector(`[data-action="player-timing"][data-value="${id}"]`);

    surface.querySelector("#pl-subs-btn").click();
    assert.ok(row("R_LINE"), "the Subtitles menu has the Timing group with the line tool");
    row("R_LINE").click();
    assert.equal(menu.hidden, false);
    assert.equal(menu.querySelector(".pl-menu-h").textContent, TIMING_COPY.T_LINE_TITLE);
    const pause = menu.querySelector('[data-action="player-timing-pause"]');
    assert.equal(pause?.textContent, TIMING_COPY.T_LINE_PAUSE, "opened while playing: one Pause control");
    assert.equal(dom.document.activeElement, pause, "and it has focus");

    video.currentTime = 70;
    pause.click();
    video.dispatchEvent(new Event("pause"));
    const lines = menu.querySelectorAll('[data-action="player-timing-line"]');
    assert.deepEqual(lines.map((line) => line.querySelector(".pl-line-text").textContent), ["First line", "Second line"]);
    assert.equal(dom.document.activeElement, lines[1], "the line nearest the pause has focus");
    assert.equal(press("ArrowUp").defaultPrevented, true, "arrows move through the lines");
    assert.equal(dom.document.activeElement, lines[0]);

    const escape = press("Escape");
    assert.equal(escape.defaultPrevented, true);
    assert.equal(reached.global, 0, "Escape in the line picker never reaches the global handler");
    assert.equal(menu.hidden, false, "the Subtitles menu stays open");
    assert.equal(dom.document.activeElement, row("R_LINE"), "back on the Timing group, on the row that opened the picker");

    row("R_LINE").click();
    assert.equal(menu.querySelector('[data-action="player-timing-pause"]'), null, "opened while paused: the list shows at once");
    press("j", dom.document.body);
    assert.equal(video.currentTime, 70, "playback shortcuts yield while the line picker is open");
    press("Escape");
    assert.equal(reached.global, 0);

    row("R_TAP").click();
    assert.equal(menu.hidden, true, "the ear bar replaces the menu");
    assert.equal(bar.hidden, false);
    assert.equal(dom.document.activeElement?.textContent, TIMING_COPY.T_EAR_PLAY, "a paused video offers Play before the first mark");
    press("j", dom.document.body);
    assert.equal(video.currentTime, 70, "playback shortcuts yield while the ear bar is open");
    const escapeBar = press("Escape");
    assert.equal(escapeBar.defaultPrevented, true);
    assert.equal(bar.hidden, true, "Escape closes the ear bar");
    assert.equal(reached.global, 0, "Escape in the ear bar never reaches the global handler");
    assert.deepEqual(actions, [], "closing a tool changes no timing");

    assert.equal(menu.hidden, false, "Back restores Subtitles");
    assert.equal(dom.document.activeElement, row("R_TAP"));
    press("Escape");
    assert.equal(reached.global, 0);
    press("Escape", dom.document.body);
    assert.equal(reached.global, 1, "with nothing open, Escape still reaches the global handler");
    press("j", dom.document.body);
    releaseSeek("j");
    assert.equal(video.currentTime, 60, "and the shortcuts work again");
  });
});

// The TV packages (webOS, Tizen) add a document capture keydown listener at boot (tvnav.ts initTvPlatform), before
// the player's controls exist, and the remote's BACK key reaches it with keyCode 461 or 10009 and no Escape. BACK
// must close only the innermost player surface, as Escape does, and close the player only when none is open.
test("the TV remote's BACK closes the ear bar, the line picker, the menu and the bar one at a time, and only then the player", async () => {
  const stubs = { MutationObserver: globalThis.MutationObserver, requestAnimationFrame: globalThis.requestAnimationFrame };
  await withTimingSurfaces(async ({ dom, surface, actions, reached }) => {
    const menu = surface.querySelector("#pl-menu-subs");
    const bar = surface.querySelector("#pl-earbar");
    const row = (id) => menu.querySelector(`[data-action="player-timing"][data-value="${id}"]`);
    const back = (keyCode, target = dom.document.activeElement) => {
      const event = keydown("Unidentified", { keyCode });
      target.dispatchEvent(event);
      return event;
    };
    assert.equal(player.isPlayerOpen(), true);

    const stage = surface.querySelector("#pl-stage");
    for (const code of [461, 10009]) {
      stage.dispatchEvent(keydown("Select"));
      assert.ok(surface.querySelector(".pl-info")?.contains(dom.document.activeElement));
      assert.equal(back(code).defaultPrevented, true);
      assert.equal(surface.querySelector(".pl-info"), null);
      assert.equal(dom.document.activeElement.id, "pl-stage", "OK on the picture returns to the picture");
      assert.equal(player.isPlayerOpen(), true);
    }

    const settings = surface.querySelector("#pl-menu-settings");
    const info = settings.querySelector('[data-action="player-info"]');
    surface.querySelector("#pl-settings-btn").click();
    info.click();
    assert.equal(back(10009).defaultPrevented, true);
    assert.equal(settings.hidden, false);
    assert.equal(dom.document.activeElement, info);
    dom.document.activeElement.dispatchEvent(keydown("Unidentified", { keyCode: 10009, repeat: true }));
    assert.equal(settings.hidden, false);
    assert.equal((await import("./tvnav.ts")).controllerNavigate("back"), true);
    assert.equal(settings.hidden, true);
    assert.equal(dom.document.activeElement.id, "pl-settings-btn");

    surface.querySelector("#pl-subs-btn").click();
    row("R_TAP").click();
    assert.equal(bar.hidden, false, "the ear bar is open");
    assert.equal(back(461).defaultPrevented, true);
    assert.equal(bar.hidden, true, "BACK closes the ear bar");
    assert.equal(player.isPlayerOpen(), true, "and leaves the player open");

    assert.equal(menu.hidden, false, "BACK restores Subtitles from the ear bar");
    assert.equal(dom.document.activeElement, row("R_TAP"));
    row("R_LINE").click();
    assert.equal(menu.querySelector(".pl-menu-h").textContent, TIMING_COPY.T_LINE_TITLE);
    back(10009);
    assert.equal(menu.hidden, false, "BACK in the line picker goes back to the Subtitles menu");
    assert.equal(dom.document.activeElement, row("R_LINE"));
    assert.equal(player.isPlayerOpen(), true);
    back(461);
    assert.equal(menu.hidden, true, "BACK closes the menu");
    assert.equal(player.isPlayerOpen(), true);

    assert.equal(surface.querySelector("#pl-stage").classList.contains("pl-hidden"), false, "the control bar is showing");
    back(461, dom.document.body);
    assert.equal(surface.querySelector("#pl-stage").classList.contains("pl-hidden"), true, "with nothing open, BACK hides the bar");
    assert.equal(player.isPlayerOpen(), true, "and keeps playing");
    back(461, dom.document.body);
    assert.equal(player.isPlayerOpen(), false, "with the bar hidden too, BACK closes the player");
    assert.deepEqual(actions, [], "no timing changed");
    assert.equal(reached.global, 0, "BACK is not Escape");
  }, {
    async beforeControls() {
      globalThis.MutationObserver = class { observe() {} };
      globalThis.requestAnimationFrame = () => 0;
      window.webOS = {};
      const { initTvPlatform } = await import("./tvnav.ts");
      initTvPlatform();
    },
  });
  delete window.webOS;
  globalThis.MutationObserver = stubs.MutationObserver;
  globalThis.requestAnimationFrame = stubs.requestAnimationFrame;
});

test("the Timing menu reads and changes timing only through the current source", async () => {
  await player.play("https://media.test/fence-a.mp4", "Fence", { fallbacks: ["https://media.test/fence-a.mp4", "https://media.test/fence-b.mp4"] });
  const first = state.controls.at(-1);
  assert.equal(typeof first.ctx.timing, "function");
  assert.equal(typeof first.ctx.onTimingAction, "function");
  assert.equal(first.ctx.timing()?.status, TIMING_COPY.ST_ORIGINAL, "the live source reads the play session's timing");
  first.ctx.onTryNextSource();
  const current = state.controls.at(-1);
  assert.equal(first.ctx.timing(), null, "a retired source reads no timing");
  assert.equal(first.ctx.onTimingAction({ type: "step", deltaSeconds: 0.5 }), false, "and changes none");
  assert.notEqual(current.ctx.timing(), null);
  player.close();
  assert.equal(current.ctx.timing(), null, "a closed player has no timing");
});

test("automatic playback refuses a false height label before accepting progress or a source", async () => {
  let choices = 0;
  const outcomes = [];
  state.recorded = [];
  await player.play("https://media.invalid/next", "Next", {
    item: { id: "fixture", resumeId: "e2", name: "Fixture", type: "series" },
    continuity: { measured: () => {}, audioChanged: () => {}, minimumHeight: 1080, automatic: () => true, current: () => true, choose: () => { choices++; player.close(); } },
    onSourceOutcome: (_url, outcome) => outcomes.push(outcome),
  });
  const video = state.controls.at(-1).video;
  Object.assign(video, { videoWidth: 1920, videoHeight: 800 });
  for (const kind of ["loadedmetadata", "playing", "timeupdate", "error", "ended"]) video.dispatchEvent(new Event(kind));
  assert.equal(choices, 1);
  assert.deepEqual(outcomes, []);
  assert.deepEqual(state.recorded, []);
  player.close();
});

test("a failed first frame cannot automatically try a different source or follow stale controls", async () => {
  let choices = 0;
  const original = "https://media.invalid/before", alternate = "https://media.invalid/other";
  await player.play(original, "Before", {
    fallbacks: [original, alternate],
    continuity: { measured: () => {}, audioChanged: () => {}, minimumHeight: null, automatic: () => true, current: () => true, choose: () => { choices++; player.close(); } },
  });
  const first = state.controls.at(-1);
  first.video.dispatchEvent(new Event("error"));
  first.video.dispatchEvent(new Event("error"));
  assert.equal(choices, 1);
  assert.equal(state.controls.at(-1), first);
  player.close();
});

test("automatic retry keeps the accepted position and rejects a late duplicate error", async () => {
  const first = "https://media.invalid/one", second = "https://media.invalid/two";
  let choices = 0;
  const facts = new Map([first, second].map(url => [url, { resolution: 1080, p2p: false }]));
  window.setInterval = setInterval;
  window.clearInterval = clearInterval;
  try {
    await player.play(first, "First", {
      item: { id: "fixture", name: "Fixture", type: "movie" },
      fallbacks: [first, second],
      sourceFacts: facts,
      continuity: { measured: () => {}, audioChanged: () => {}, minimumHeight: null, automatic: () => true, current: () => true, choose: () => { choices++; player.close(); } },
    });
    const before = state.controls.at(-1).video;
    Object.assign(before, { videoWidth: 1920, videoHeight: 1080, currentTime: 42 });
    before.dispatchEvent(new Event("playing"));
    before.dispatchEvent(new Event("error"));
    const after = state.controls.at(-1).video;
    assert.equal(after.src, second);
    Object.assign(after, { videoWidth: 1920, videoHeight: 1080 });
    after.dispatchEvent(new Event("loadedmetadata"));
    after.dispatchEvent(new Event("playing"));
    before.dispatchEvent(new Event("error"));
    assert.equal(after.currentTime, 42);
    assert.equal(state.controls.at(-1).video, after);
    assert.equal(choices, 0);
    after.videoHeight = 720;
    after.dispatchEvent(new Event("resize"));
    assert.equal(choices, 1, "a later decoded drop stops automatic playback");
  } finally {
    player.close();
    delete window.setInterval;
    delete window.clearInterval;
  }
});

test("a conflicting selected audio track returns an automatic episode to the chooser", async () => {
  let choices = 0;
  await player.play("https://media.invalid/audio", "Audio", {
    continuity: {
      minimumHeight: 1080, language: "en", current: () => true, automatic: () => true,
      choose: () => { choices++; player.close(); },
    },
  });
  const video = state.controls.at(-1).video;
  Object.assign(video, { videoWidth: 1920, videoHeight: 1080, audioTracks: [{ enabled: true, language: "hin" }] });
  video.dispatchEvent(new Event("playing"));
  assert.equal(choices, 1);
  player.close();
});

test("a guarded HLS play retains the highest measured height despite a lower starting rung", async () => {
  state.gate.resolve();
  const measured = [];
  await player.play("https://media.invalid/fixture.m3u8", "Fixture", {
    continuity: {
      minimumHeight: null, language: "en", current: () => true, automatic: () => true,
      measured: (_width, height) => measured.push(height), choose: () => assert.fail("unexpected chooser"),
    },
  });
  const video = state.controls.at(-1).video;
  Object.assign(video, { videoWidth: 1280, videoHeight: 720 });
  video.dispatchEvent(new Event("playing"));
  Object.assign(video, { videoWidth: 1920, videoHeight: 1080 });
  video.dispatchEvent(new Event("resize"));
  Object.assign(video, { videoWidth: 1280, videoHeight: 720 });
  video.dispatchEvent(new Event("resize"));
  assert.deepEqual(measured, [720, 1080]);
  player.close();
});

test("a same-episode fallback cannot spend the episode crop allowance twice", async () => {
  const first = "https://media.invalid/two.mp4", mirror = "https://media.invalid/other.mp4";
  let choices = 0;
  window.setInterval = setInterval;
  window.clearInterval = clearInterval;
  try {
    await player.play(first, "Second", {
      item: { id: "fixture", name: "Fixture", type: "series", resumeId: "two" },
      fallbacks: [first, mirror],
      sourceFacts: new Map([first, mirror].map(url => [url, { resolution: 2160, p2p: false }])),
      continuity: {
        minimumHeight: 1744, minimumFloor: 2160,
        automatic: () => true, current: () => true, measured: () => {},
        choose() { choices++; player.close(); },
      },
    });
    const v = state.controls.at(-1).video;
    Object.assign(v, { videoWidth: 3840, videoHeight: 1740 });
    v.dispatchEvent(new Event("playing"));
    assert.equal(choices, 0);
    v.dispatchEvent(new Event("error"));
    const backup = state.controls.at(-1).video;
    assert.equal(backup.src, mirror);
    Object.assign(backup, { videoWidth: 3840, videoHeight: 1724 });
    backup.dispatchEvent(new Event("loadedmetadata"));
    assert.equal(choices, 1);
  } finally {
    player.close();
    delete window.setInterval;
    delete window.clearInterval;
  }
});

test("automatic episodes allow a small same-rung crop, never a lower class or a full-frame loss", async () => {
  for (const [width, height, previous, floor, accepted] of [
    [3840, 1740, 1744, 2160, true], [3836, 1728, 1744, 2160, true], [1920, 800, 804, 1080, true],
    [3840, 1727, 1744, 2160, false], [1910, 1740, 1744, 2160, false], [1920, 792, 804, 1080, false],
    [3840, 2159, 2160, 2160, false], [3840, 1740, 1744, 0, false], [1920, 1080, 1744, 2160, false],
  ]) {
    const measurements = [];
    let choices = 0;
    try {
      await player.play("https://media.invalid/two.mp4", "Second", {
        item: { type: "series", id: "show", resumeId: "two" },
        continuity: {
          minimumHeight: previous, minimumFloor: floor,
          measured: (w, h) => measurements.push([w, h]), current: () => true, automatic: () => true,
          choose() { choices++; player.close(); },
        },
      });
      const v = state.controls.at(-1).video;
      Object.assign(v, { videoWidth: width, videoHeight: height });
      v.dispatchEvent(new Event("loadedmetadata"));
      v.dispatchEvent(new Event("playing"));
      assert.equal(choices, accepted ? 0 : 1, [width, height, previous, floor].join("/"));
      assert.deepEqual(measurements, accepted ? [[width, height]] : []);
    } finally { player.close(); }
  }
});

for (const [width, height, floor, narrower] of [[1920, 800, 1080, 1280], [3840, 1600, 2160, 1920]]) {
  for (const path of ["next", "retry", "resize"]) {
    test(path + " rejects a lower decoded class at the same cropped height " + height, async () => {
      const first = "https://media.invalid/first", alternate = "https://media.invalid/mirror";
      const facts = new Map([first, alternate].map(url => [url, { resolution: floor, p2p: false }]));
      let choices = 0;
      window.setInterval = setInterval;
      window.clearInterval = clearInterval;
      try {
        await player.play(first, "Fixture", {
          item: { id: "fixture", name: "Fixture", type: "movie" },
          fallbacks: [first, alternate],
          sourceFacts: facts,
          continuity: {
            minimumHeight: path === "retry" ? null : height,
            minimumFloor: path === "retry" ? null : floor,
            automatic: () => true, current: () => true, measured: () => {},
            choose: () => { choices++; player.close(); },
          },
        });
        const source = state.controls.at(-1).video;
        if (path !== "next") {
          Object.assign(source, { videoWidth: width, videoHeight: height });
          source.dispatchEvent(new Event("playing"));
          assert.equal(choices, 0, "equal class and crop is admitted");
        }
        if (path === "retry") source.dispatchEvent(new Event("error"));
        const lower = state.controls.at(-1).video;
        if (path === "retry") assert.equal(lower.src, alternate);
        state.recorded = [];
        Object.assign(lower, { videoWidth: narrower, videoHeight: height });
        lower.dispatchEvent(new Event(path === "resize" ? "resize" : "loadedmetadata"));
        lower.dispatchEvent(new Event("playing"));
        lower.dispatchEvent(new Event("timeupdate"));
        assert.equal(choices, 1);
        assert.deepEqual(state.recorded, []);
      } finally {
        player.close();
        delete window.setInterval;
        delete window.clearInterval;
      }
    });
  }
}

for (const via of ["button", "key", "retry", "unknown language", "drawer"]) {
  test("an HLS track change is checked immediately before " + via, async () => {
    state.gate.resolve();
    const first = "https://media.invalid/episode.m3u8", alternate = "https://media.invalid/another";
    let changed = false, choices = 0, starts = 0;
    const decide = () => { if (changed) choices++; else starts++; };
    const facts = new Map([first, alternate].map(url => [url, { resolution: 1080, p2p: false }]));
    window.setInterval = setInterval;
    window.clearInterval = clearInterval;
    try {
      await player.play(first, "Fixture", {
        fallbacks: [first, alternate], sourceFacts: facts, onNextEpisode: decide,
        browse: { play: decide },
        continuity: {
          language: "en", minimumHeight: null, minimumFloor: null, measured: () => {}, current: () => true,
          automatic: () => !changed, audioChanged: () => { changed = true; },
          choose: () => { choices++; player.close(); },
        },
      });
      const hls = state.instances.at(-1);
      hls.audioTracks = [{ lang: "eng" }, via === "unknown language" ? {} : { lang: "hi" }];
      hls.audioTrack = 0;
      Object.assign(hls.video, { videoWidth: 1920, videoHeight: 1080 });
      hls.video.dispatchEvent(new Event("playing"));
      hls.audioTrack = 1;
      if (via === "key") pressKey("KeyN", { key: "n" });
      else if (via === "retry") hls.video.dispatchEvent(new Event("error"));
      else if (via === "drawer") state.controls.at(-1).ctx.browse.play({ id: "fixture:1:5" });
      else state.controls.at(-1).ctx.onNextEpisode();
      assert.equal(starts, 0);
      assert.equal(choices, 1);
      assert.equal(state.controls.at(-1).video, hls.video);
    } finally {
      player.close();
      delete window.setInterval;
      delete window.clearInterval;
    }
  });
}

for (const action of ["next", "drawer", "previous"]) {
  test("an explicit " + action + " during episode startup reaches Detail for the requested target", async () => {
    const events = [];
    const previous = { id: "show:1:1" };
    await player.play("https://media.test/opening.mp4", "Show", {
      item: { id: "show", name: "Show", type: "series", resumeId: "show:1:2" },
      continuity: { language: "en", allowUnknownAudio: true, minimumHeight: 1080, minimumFloor: 1080,
        current: () => true, automatic: () => true, measured() {}, choose: () => events.push("wrong list") },
      onNextEpisode: () => events.push("next"), browse: { previous: () => previous, play: row => events.push(row.id) },
    });
    try {
      const { ctx } = state.controls.at(-1);
      if (action === "next") ctx.onNextEpisode();
      else ctx.browse.play(action === "previous" ? ctx.browse.previous() : { id: "show:3:6" });
      ctx.onNextEpisode();
      assert.deepEqual(events, [action === "next" ? "next" : action === "previous" ? "show:1:1" : "show:3:6"]);
    } finally { player.close(); }
  });
}

for (const format of ["m3u8", "mp4"]) {
  test("a labelled " + format + " episode respects a manual audio change after the first frame", async () => {
    const events = [];
    const url = "https://media.test/labelled." + format;
    await player.play(url, "Show", {
      item: { id: "show", name: "Show", type: "series", resumeId: "show:1:2" },
      continuity: { language: "en", minimumHeight: 1080, minimumFloor: 1080, current: () => true,
        automatic: () => true, measured() {}, audioChanged: () => events.push("changed"), choose: () => events.push("choose") },
      onNextEpisode: () => events.push("next"),
    });
    try {
      const { ctx, video, hls } = state.controls.at(-1);
      Object.assign(video, { currentSrc: url, videoWidth: 1920, videoHeight: 1080 });
      if (hls) Object.assign(hls, { audioTracks: [{ lang: "en" }, { lang: "ja" }], audioTrack: 0 });
      else video.audioTracks = [{ enabled: true, language: "en" }, { enabled: false, language: "ja" }];
      video.dispatchEvent(new Event("playing"));
      ctx.audioMenu().tracks[1].choose();
      video.dispatchEvent(new Event("timeupdate"));
      ctx.onNextEpisode();
      assert.deepEqual(events, ["next"]);
    } finally { player.close(); }
  });
}

for (const mode of ["native", "clear VOD", "missing language", "different URL", "detached", "live", "key", "owner", "redirect", "emptied"]) {
  test("episode audio proof stays with the confirmed HLS source and viewer: " + mode, async () => {
    const native = mode === "native";
    state.gate.resolve();
    const url = "https://media.test/season/episode-2.m3u8";
    const support = Video.prototype.canPlayType, browser = navigator.userAgent;
    let proof, outcome, admitted = true;
    try {
      if (native) { navigator.userAgent = "Safari"; Video.prototype.canPlayType = () => "probably"; }
      await player.play(url, "Episode", {
        item: { id: "show", name: "Show", type: "series", resumeId: "show:1:2" },
        continuity: { current: () => admitted, automatic: () => true, measured() {}, choose() {}, allowUnknownAudio: true },
        onSourceOutcome: (_url, result, active) => { proof = active; outcome = result; },
      });
      const { video, hls, ctx } = state.controls.at(-1);
      const src = native ? url : "blob:episode-playback";
      Object.assign(video, { src, currentSrc: src, videoWidth: 1920, videoHeight: 1080, readyState: 4 });
      if (native) video.audioTracks = [{ language: "en", enabled: true }, { language: "ja", enabled: false }];
      else {
        Object.assign(hls, { media: mode === "detached" ? null : video, latestLevelDetails: { live: mode === "live" },
          audioTracks: mode === "missing language" ? [] : [{ lang: "en" }, { lang: "ja" }], audioTrack: 0 });
        hls.handlers.get("manifest")?.(null, { url, sessionKeys: null, levels: [{ attrs: {} }], iframeVariants: [],
          networkDetails: { responseText: "#EXTM3U\n#EXT-X-ENDLIST", responseURL: mode === "redirect" ? url + "?other" : url } });
        if (mode === "different URL") hls.url += "?other";
      }
      video.dispatchEvent(new Event("playing"));
      assert.deepEqual(outcome, { kind: "played" }, "the adaptive level must not be counted as a fixed source size");
      if (["different URL", "detached", "live", "redirect"].includes(mode)) {
        assert.equal(proof, null);
        return;
      }
      assert.ok(proof?.current());
      assert.deepEqual([proof.hls, proof.width, proof.height], [true, 1920, 1080]);
      if (mode === "missing language") assert.equal(proof.language, "");
      else {
        assert.equal(proof.language, "en");
        ctx.audioMenu().tracks[1].choose();
        assert.equal(proof.language, "ja");
      }
      if (mode === "key") hls.handlers.get("key")();
      else if (mode === "owner") admitted = false;
      else if (mode === "emptied") video.dispatchEvent(new Event("emptied"));
      else video.src = video.currentSrc = "blob:a-different-playback";
      assert.equal(proof.current(), false);
      assert.equal(proof.language, "");
      admitted = true;
      video.src = video.currentSrc = src;
      assert.equal(proof.current(), false, "a retired proof cannot be restored by reusing a URL or viewer");
    } finally {
      player.close();
      navigator.userAgent = browser;
      Video.prototype.canPlayType = support;
    }
  });
}

test("an HLS episode with no expected language keeps its next lookup with named renditions", async () => {
  state.gate.resolve();
  const events = [];
  await player.play("https://media.test/show.m3u8", "Show", {
    continuity: { allowUnknownAudio: true, language: "", minimumHeight: null, minimumFloor: null,
      current: () => true, automatic: () => true, measured() {}, audioChanged: () => events.push("changed") },
    onPrepareNextEpisode: () => events.push("lookup"),
  });
  try {
    const hls = state.instances.at(-1);
    Object.assign(hls, { audioTracks: [{ lang: "eng" }, { lang: "fr" }], audioTrack: 1 });
    Object.assign(hls.video, { videoWidth: 1920, videoHeight: 1080, currentTime: 75 });
    hls.video.dispatchEvent(new Event("playing"));
    hls.video.dispatchEvent(new Event("timeupdate"));
    assert.deepEqual(events, ["lookup"]);
  } finally { player.close(); }
});

for (const minimumHeight of [null, 1080]) {
  test("the live audio selection can change language, mix or role without losing the measured file, height " + minimumHeight, async () => {
    const url = "https://media.test/show.mkv";
    const events = [];
    let proof;
    await player.play(url, "Show", {
      item: { id: "show", name: "Show", type: "series", resumeId: "show:1:2" },
      continuity: { language: "en", allowUnknownAudio: true, minimumHeight, minimumFloor: minimumHeight, current: () => true,
        automatic: () => true, measured() {}, audioChanged: () => events.push("changed"), choose: () => events.push("choose") },
      onSourceOutcome: (_url, _outcome, audio) => { proof = audio; },
      onNextEpisode: () => events.push(["next", proof.current(), proof.language]),
    });
    try {
      const { video, ctx } = state.controls.at(-1);
      Object.assign(video, { videoWidth: 1920, videoHeight: 1080, currentSrc: url, audioTracks: [
        { enabled: true, language: "eng", label: "English" }, { enabled: false, language: "en", label: "English Stereo" },
        { enabled: false, language: "eng", kind: "commentary" }, { enabled: false, language: "jpn", label: "Japanese" },
      ] });
      video.dispatchEvent(new Event("playing"));
      for (const [i, language] of [[1, "en"], [2, ""], [3, "ja"]]) {
        ctx.audioMenu().tracks[i].choose();
        video.dispatchEvent(new Event("timeupdate"));
        assert.deepEqual(events, []);
        assert.equal(proof.current(), true);
        assert.equal(proof.language, language);
      }
      ctx.onNextEpisode();
      assert.deepEqual(events, [["next", true, "ja"]]);
    } finally { player.close(); }
    assert.equal(proof.current(), false);
  });
}

for (const reason of ["final seconds", "unknown duration", "different length", "pending frame", "drawer before frame"]) {
  test("a guarded retry holds for choice if it cannot resume: " + reason, async () => {
    const first = "https://media.invalid/first", alternate = "https://media.invalid/mirror";
    const facts = new Map([first, alternate].map(url => [url, { resolution: 1080, p2p: false }]));
    let choices = 0, advances = 0;
    window.setInterval = setInterval;
    window.clearInterval = clearInterval;
    try {
      await player.play(first, "Fixture", {
        item: { id: "fixture", name: "Fixture", type: "movie" },
        fallbacks: [first, alternate], sourceFacts: facts, onNextEpisode: () => { advances++; },
        browse: { play: () => { advances++; } },
        continuity: {
          minimumHeight: null, minimumFloor: null, current: () => true, automatic: () => true, measured: () => {},
          choose: () => { choices++; player.close(); },
        },
      });
      const before = state.controls.at(-1).video;
      Object.assign(before, { videoWidth: 1920, videoHeight: 1080, currentTime: reason === "final seconds" ? 98 : 42 });
      before.dispatchEvent(new Event("playing"));
      before.dispatchEvent(new Event("error"));
      const retry = state.controls.at(-1);
      if (reason === "final seconds") assert.equal(retry.video, before, "avoid opening a mirror in the last five seconds");
      else if (reason === "pending frame") retry.ctx.onNextEpisode();
      else if (reason === "drawer before frame") retry.ctx.browse.play({ id: "fixture:1:5" });
      else {
        retry.video.duration = reason === "unknown duration" ? NaN : 41;
        retry.video.dispatchEvent(new Event("loadedmetadata"));
      }
      assert.equal(choices, 1);
      assert.equal(advances, 0);
    } finally {
      player.close();
      delete window.setInterval;
      delete window.clearInterval;
    }
  });
}

test("HLS chooses a main backup over commentary and default, restores a manual pick by identity, then resets", async () => {
  state.gate.resolve();
  state.languageOverrides = { audioLang: "fr", audioFallbackLang: "ja" };
  const a = "https://media.invalid/first.m3u8", b = "https://media.invalid/second.m3u8";
  const japanese = { lang: "jpn", name: "Japanese" };
  const english = { lang: "eng", name: "English", default: true };
  const commentary = { lang: "fr", name: "Director commentary" };
  const update = async (rows, selected) => {
    const hls = state.instances.at(-1);
    Object.assign(hls, { audioTracks: rows, audioTrack: selected });
    hls.handlers.get("audio")?.();
    await Promise.resolve();
    return hls;
  };
  try {
    await player.play(a, "One", { fallbacks: [a, b] });
    const first = await update([english, commentary, japanese], 0);
    assert.equal(first.audioTrack, 2);
    const stale = state.controls.at(-1).ctx;
    assert.match(stale.audioMenu().reason, /backup/i);
    stale.audioMenu().tracks[0].choose();
    assert.equal(first.audioTrack, 0);
    await update([japanese, english, { lang: "fr", name: "French" }], 0);
    assert.equal(first.audioTrack, 1);
    stale.onTryNextSource();
    await waitFor(() => state.instances.at(-1) !== first);
    const second = await update([japanese, commentary, english], 0);
    assert.equal(second.audioTrack, 2);
    assert.match(state.controls.at(-1).ctx.audioMenu().reason, /your choice/i);
    await player.play(a, "Two");
    const next = await update([english, japanese, { lang: "fra", name: "French" }], 0);
    assert.equal(next.audioTrack, 2);
    assert.match(state.controls.at(-1).ctx.audioMenu().reason, /preferred/i);
  } finally { player.close(); delete state.languageOverrides; }
});

test("an HLS episode preserves the chosen language when duplicate tracks are renamed", async () => {
  const first = "https://media.invalid/episode.m3u8", other = "https://media.invalid/other.m3u8";
  state.gate.resolve();
  await player.play(first, "Episode", {
    item: { type: "series", id: "show", name: "Series", resumeId: "show:1:2" }, fallbacks: [first, other],
  });
  try {
    const original = state.instances.at(-1);
    const { ctx } = state.controls.at(-1);
    Object.assign(original, { audioTracks: [{ lang: "ja" }, { lang: "en" }, { lang: "en" }], audioTrack: 0 });
    ctx.audioMenu().tracks[2].choose();
    assert.equal(original.audioTrack, 2);
    ctx.onTryNextSource();
    await waitFor(() => state.instances.at(-1) !== original);
    const replacement = state.instances.at(-1);
    Object.assign(replacement, { audioTracks: [{ lang: "ja" }, { lang: "en", name: "Director commentary" },
      { lang: "en", name: "English 5.1" }, { lang: "en", name: "English Stereo" }], audioTrack: 0 });
    replacement.handlers.get("audio")();
    assert.equal(replacement.audioTrack, 2);
    assert.match(state.controls.at(-1).ctx.audioMenu().reason, /your choice/i);
  } finally { player.close(); }
});

test("native audio follows the current viewer, respects Original and ignores duplicate or absent backups", async () => {
  let live = true;
  const audio = [{ language: "en", enabled: true }, { language: "es", enabled: false }];
  try {
    for (const [primary, backup, expected] of [["", "es", 0], ["it", "it", 0], ["it", "", 0], ["it", "es", 1]]) {
      state.languageOverrides = { audioLang: primary, audioFallbackLang: backup };
      await player.play("https://media.invalid/test", "Native", { continuity: {
        current: () => live, minimumHeight: null, automatic: () => true, choose: () => assert.fail(),
      } });
      const { video, ctx } = state.controls.at(-1);
      video.audioTracks = structuredClone(audio);
      video.dispatchEvent(new Event("loadedmetadata"));
      assert.deepEqual(video.audioTracks.map(t => t.enabled), [expected === 0, expected === 1]);
      const button = ctx.audioMenu().tracks[1 - expected];
      live = false;
      button.choose();
      video.dispatchEvent(new Event("loadedmetadata"));
      assert.deepEqual(video.audioTracks.map(t => t.enabled), [expected === 0, expected === 1]);
      live = true;
    }
  } finally { player.close(); delete state.languageOverrides; }
});

for (const source of ["native", "HLS"]) {
  test(source + " forced metadata wins over a neutral label, with no match by language or name alone", async () => {
    state.gate.resolve();
    state.languageOverrides = { subtitleLang: "fr", subtitleFallbackLang: "ja", subtitlesMode: "forced", subOnlyPreferred: true };
    try {
      await player.play(source === "HLS" ? "https://media.invalid/signs.m3u8" : "https://media.invalid/signs.mp4", "Signs");
      const { video, ctx, hls } = state.controls.at(-1);
      const decoy = { kind: "subtitles", language: "it", label: "Italian", mode: "disabled" };
      const actual = { ...decoy, kind: source === "native" ? "forced" : "subtitles" };
      const full = { kind: "subtitles", language: "fr", label: "French", mode: "showing" };
      video.textTracks.push(decoy, full, actual);
      if (hls) hls.subtitleTracks = [
        { forced: true, trackNode: { track: actual } },
        { forced: false, trackNode: { track: decoy } },
        { forced: true, trackNode: { track: { ...full } } },
      ];
      video.dispatchEvent(new Event("loadedmetadata"));
      assert.deepEqual(video.textTracks.map(t => t.mode), ["disabled", "disabled", "showing"]);
      assert.match(ctx.subtitleMenu().reason, /forced/i);
      ctx.onSelectSubtitle(null);
      video.dispatchEvent(new Event("loadedmetadata"));
      assert.equal(actual.mode, "disabled");
      const kept = ctx.subtitleMenu().tracks;
      assert.deepEqual(kept, [full, actual]);
      assert.equal(kept[1], actual);
      assert.equal(kept.includes(decoy), false);
    } finally { player.close(); delete state.languageOverrides; }
  });
}

test("an admitted 1080p retry keeps manual track choices by identity without bypassing the source chooser", async () => {
  const fallbacks = ["https://media.invalid/guarded", "https://media.invalid/mirror"];
  const sourceFacts = new Map(fallbacks.map(url => [url, { resolution: 1080, p2p: false }]));
  const audio = label => ({ language: "en", label, enabled: label === "Main" });
  const caption = language => ({ language, label: language, kind: "captions", mode: "disabled" });
  state.languageOverrides = { audioLang: "en", subtitleLang: "fr", subtitlesMode: "always" };
  let holds = 0, owner = true;
  window.setInterval = setInterval;
  window.clearInterval = clearInterval;
  try {
    await player.play(fallbacks[0], "Episode", {
      fallbacks, sourceFacts, continuity: {
        language: "en", minimumHeight: 1080, minimumFloor: 1080, current: () => owner, automatic: () => true,
        measured: () => {}, choose: () => { holds++; }, audioChanged: () => assert.fail("same language"),
      },
    });
    const first = state.controls.at(-1);
    Object.assign(first.video, { videoWidth: 1920, videoHeight: 1080, currentTime: 12,
      audioTracks: [audio("Main"), audio("Alternate")], textTracks: [caption("fr"), caption("es")] });
    first.video.dispatchEvent(new Event("loadedmetadata"));
    first.video.dispatchEvent(new Event("playing"));
    first.ctx.audioMenu().tracks[1].choose();
    first.ctx.onSelectSubtitle(first.video.textTracks[1]);
    state.languageOverrides.subOnlyPreferred = true;
    first.video.dispatchEvent(new Event("error"));
    const second = state.controls.at(-1);
    assert.equal(second.video.src, fallbacks[1]);
    Object.assign(second.video, { videoWidth: 1920, videoHeight: 1080,
      audioTracks: [audio("Alternate"), audio("Main")], textTracks: [caption("es"), caption("fr")] });
    second.video.dispatchEvent(new Event("loadedmetadata"));
    second.video.dispatchEvent(new Event("playing"));
    assert.equal(second.video.currentTime, 12);
    assert.equal(holds, 0);
    assert.deepEqual(second.video.audioTracks.map(t => t.enabled), [true, false]);
    assert.deepEqual(second.video.textTracks.map(t => t.mode), ["showing", "disabled"]);
    assert.equal(second.ctx.subtitleMenu().tracks[0], second.video.textTracks[0]);
    second.ctx.onTryNextSource();
    assert.equal(holds, 1, "an explicit source change still returns to the chooser");
    owner = false;
    second.ctx.onSelectSubtitle(null);
    assert.equal(second.video.textTracks[0].mode, "showing");
  } finally {
    player.close(); delete state.languageOverrides; delete window.setInterval; delete window.clearInterval;
  }
});

test("only the current player generation can request its own source facts, including after fallback", async () => {
  const urls = ["https://media.test/start.mp4","https://media.test/next.mp4"];
  const reads = [];
  const rows = [{quality:"720p"},{quality:"1080p"}];
  await player.play(urls[0],"Film",{fallbacks:urls,sourcePresentation:url=>{ reads.push(url); return rows[urls.indexOf(url)]; }});
  try {
    assert.deepEqual(reads,[]);
    const first = state.controls.at(-1).ctx;
    assert.equal(first.sourcePresentation(),rows[0]);
    first.onTryNextSource();
    const second = state.controls.at(-1).ctx;
    assert.equal(first.sourcePresentation(),null);
    assert.equal(second.sourcePresentation(),rows[1]);
    player.close();
    assert.equal(second.sourcePresentation(),null);
    assert.deepEqual(reads,urls);
  } finally { player.close(); }
});

test("a stream row keeps remote focus while loading and follows the selected track", async () => {
  let loading = false;
  let selected;
  let choices = 0;
  const first = { slot: 3, label: "FR", choose() { choices++; loading = true; } };
  const next = { slot: 6, label: "FR 2", choose() { assert.fail("another row must not inherit a press"); } };
  const subtitleMenu = () => ({
    tracks: selected ? [selected] : [], reason: "", offered: selected ? [next] : [{ ...first, loading }, next],
    matches: selected ? new Map([[selected, { origin: "This source", streamSlot: first.slot }]]) : undefined,
  });
  await withTimingSurfaces(async ({ dom, surface, controller }) => {
    surface.querySelector("#pl-subs-btn").click();
    const button = surface.querySelector('[data-action="player-subtitle-stream"]');
    button.focus();
    button.click();
    controller.refreshSubtitles();
    assert.equal(choices, 1);
    const pending = dom.document.activeElement;
    assert.equal(pending.getAttribute("aria-disabled"), "true");
    assert.equal(pending.disabled, false);
    pending.click();
    assert.equal(choices, 1);
    selected = { mode: "showing", label: "FR", language: "fr", kind: "subtitles" };
    controller.refreshSubtitles();
    assert.equal(dom.document.activeElement.dataset.action, "player-subtitle");
    assert.equal(dom.document.activeElement.dataset.value, "0");
  }, { subtitleMenu });
});

// Official browser surface only. No CDM, transport, account or real media.
function temporaryKeys(t) {
  const original = document.createElement, platform = { ...navigator };
  const top = window.top, secure = window.isSecureContext;
  const audit = { sessions: [], calls: [], bound: [], access: null, attach: null, permission: "approved" };
  const revoked = new AbortController();
  const url = "https://media.invalid/one.mp4";
  const permit = { version: 1, route: "browser", transport: "direct-file", signal: revoked.signal,
    keySystem: "com.widevine.alpha", contentType: 'video/mp4; codecs="avc1.4d401f"', encryptionScheme: "cenc",
    decision: source => source === url ? audit.permission : "denied",
    async bind(session, signal) {
      audit.bound.push({ session, signal });
      if (audit.bind) await audit.bind;
      session.keyStatuses.set(0, "usable");
      return true;
    },
  };
  const browser = { userAgent: "Fixture", userActivation: { isActive: true },
    async requestMediaKeySystemAccess(keySystem, configurations) {
      audit.calls.push({ keySystem, configurations });
      if (audit.access) await audit.access;
      return { keySystem, getConfiguration: () => audit.configuration ?? configurations[0],
        async createMediaKeys() {
          if (audit.makeKeys) await audit.makeKeys;
          return { createSession(type) {
            const ended = deferred();
            const session = Object.assign(new EventTarget(), { type, keyStatuses: new Map(),
              closed: ended.promise, closedCount: 0,
              async close() { session.closedCount++; ended.resolve(); } });
            audit.sessions.push(session);
            return session;
          } };
        },
      };
    },
  };
  document.createElement = tag => {
    if (tag === "p") return {};
    const el = original(tag);
    if (tag === "video") Object.assign(el, {
      mediaKeys: null, canPlayType: () => audit.canPlay ?? "probably",
      async setMediaKeys(keys) { if (keys && audit.attach) await audit.attach; this.mediaKeys = keys; },
      removeAttribute(name) { if (name === "src") this.src = ""; },
    });
    return el;
  };
  window.top = window; window.isSecureContext = true;
  Object.assign(navigator, browser);
  state.recorded = [];
  t.after(() => {
    player.close();
    document.createElement = original;
    for (const key of Object.keys(browser)) delete navigator[key];
    Object.assign(navigator, platform);
    window.top = top; window.isSecureContext = secure;
    state.recorded = [];
  });
  const item = { type: "movie", id: "film", name: "Film" };
  const play = (protection = permit, options = {}) => player.play(url, item.name, { item, protection, ...options });
  return { audit, url, permit, revoked, play, video: () => state.host.querySelector("video"),
    notices: () => state.host.children.filter(el => el.className === "player-error").map(el => el.textContent) };
}

test("protected play requires a live direct-file approval before asking the browser", async t => {
  const f = temporaryKeys(t);
  for (const approval of [null, {}, { ...f.permit, version: 0 }, { ...f.permit, transport: "playlist" },
    { ...f.permit, route: "override" }, { ...f.permit, keySystem: "unknown" },
    ...["denied", "expired", "unknown", "output-restricted", "origin-denied"].map(status => ({ ...f.permit, decision: () => status }))]) {
    await f.play(approval, { fallbacks: [f.url, "https://media.invalid/other.mp4"] });
    const video = f.video();
    assert.ok(!video.src && !video.plays);
    for (const kind of ["playing", "timeupdate", "error", "ended"]) video.dispatchEvent(new Event(kind));
    assert.equal(f.video(), video);
    assert.equal(f.notices().length, 1);
    assert.match(f.notices()[0], /another source/i);
  }
  navigator.userActivation.isActive = false;
  await f.play();
  assert.ok(!f.video().src);
  assert.deepEqual([f.audit.calls.length, f.audit.bound.length, state.recorded.length], [0, 0, 0]);
});

test("a browser capability is specific to the temporary configuration and never inferred from Safari", async t => {
  const f = temporaryKeys(t);
  navigator.userAgent = "Safari";
  f.permit.keySystem = "com.apple.fps";
  f.permit.encryptionScheme = "cbcs";
  f.audit.canPlay = "";
  await f.play();
  assert.ok(!f.video().src);
  assert.equal(f.audit.calls.length, 0);
  f.audit.canPlay = "maybe";
  f.audit.configuration = { sessionTypes: ["persistent-license"] };
  await f.play();
  assert.ok(!f.video().src);
  assert.equal(f.audit.sessions.length, 0);
  f.audit.configuration = null;
  await f.play();
  const { keySystem, configurations: [config] } = f.audit.calls.at(-1);
  assert.equal(keySystem, f.permit.keySystem);
  assert.deepEqual(config.sessionTypes, ["temporary"]);
  assert.equal(config.persistentState, "not-allowed");
  assert.equal(config.distinctiveIdentifier, "not-allowed");
  assert.deepEqual(config.videoCapabilities, [{ contentType: f.permit.contentType, encryptionScheme: "cbcs" }]);
  assert.equal(f.audit.sessions[0].type, "temporary");
  assert.equal(f.video().src, f.url);
  assert.ok(f.video().mediaKeys);
  assert.equal(f.video().plays, 1);
  assert.equal(f.notices().length, 0);
});

test("a five-second browser deadline prevents late attachment and authorisation", async t => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const f = temporaryKeys(t), gate = deferred();
  f.audit.access = gate.promise;
  const pending = f.play();
  t.mock.timers.tick(4999);
  assert.equal(f.notices().length, 0);
  assert.equal(f.video().plays, 0);
  t.mock.timers.tick(1);
  await pending;
  assert.match(f.notices()[0], /timed out/i);
  gate.resolve();
  await new Promise(resolve => setImmediate(resolve));
  assert.ok(!f.video().mediaKeys && !f.video().src);
  assert.deepEqual([f.audit.sessions.length, f.audit.bound.length], [0, 0]);
});

for (const stage of ["access", "makeKeys", "attach", "bind"]) {
  test("a second selection retires an unfinished protected " + stage, async t => {
    const f = temporaryKeys(t), gate = deferred();
    f.audit[stage] = gate.promise;
    const first = f.play();
    const old = f.video();
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(old.plays, 0);
    await player.play("https://media.invalid/clear.mp4", "New");
    const current = f.video();
    gate.resolve();
    await first;
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(f.audit.bound.length, stage === "bind" ? 1 : 0);
    assert.ok(f.audit.bound.every(entry => entry.signal.aborted));
    assert.ok(f.audit.sessions.every(session => session.closedCount === 1));
    assert.ok(!old.mediaKeys && !old.src && !old.plays);
    assert.equal(current.src, "https://media.invalid/clear.mp4");
    assert.equal(current.plays, 1);
    assert.deepEqual(f.notices(), []);
  });
}

test("revocation, profile change and output restriction end protected playback before any progress or fallback", async t => {
  const f = temporaryKeys(t);
  for (const retire of [
    session => { session.keyStatuses.set(0, "output-restricted"); session.dispatchEvent(new Event("keystatuseschange")); },
    () => window.dispatchEvent(new Event("vortx:profile-changed")),
    () => f.revoked.abort(),
  ]) {
    await f.play(f.permit, { fallbacks: [f.url, "https://media.invalid/not-selected.mp4"] });
    const old = f.video(), session = f.audit.sessions.at(-1);
    assert.equal(old.plays, 1);
    retire(session);
    for (const event of ["timeupdate", "ended", "error"]) old.dispatchEvent(new Event(event));
    assert.equal(f.video(), old);
    assert.ok(!old.src && !old.mediaKeys && old.paused);
    assert.equal(session.closedCount, 1);
    assert.equal(f.notices().length, 1);
  }
  assert.deepEqual(state.recorded, []);
});

test("100 synthetic replacements leave no retired temporary session or late progress", async t => {
  const f = temporaryKeys(t);
  const retired = [];
  for (let i = 0; i < 100; i++) {
    await f.play();
    retired.push(f.video());
    assert.equal(f.audit.sessions.length, i + 1);
    assert.equal(f.audit.sessions.filter(s => !s.closedCount).length, 1);
  }
  player.close();
  for (const old of retired) {
    for (const kind of ["playing", "timeupdate", "ended", "error"]) old.dispatchEvent(new Event(kind));
    assert.ok(!old.src && !old.mediaKeys && old.paused);
  }
  assert.equal(f.audit.bound.length, 100);
  assert.ok(f.audit.bound.every(entry => entry.signal.aborted));
  assert.ok(f.audit.sessions.every(session => session.closedCount === 1));
  assert.deepEqual(state.recorded, []);
});

test("unexpected encrypted tracks cannot start key acquisition or a fallback", async t => {
  const f = temporaryKeys(t);
  await player.play(f.url, "File", { fallbacks: [f.url, "https://media.invalid/next.mp4"], item: { id: "movie", type: "movie" } });
  const old = f.video();
  for (const kind of ["encrypted", "waitingforkey", "error", "timeupdate", "ended"]) old.dispatchEvent(new Event(kind));
  assert.equal(f.video(), old);
  assert.ok(old.paused && !old.src);
  assert.equal(f.notices().length, 1);
  assert.deepEqual([f.audit.calls.length, f.audit.bound.length, state.recorded.length], [0, 0, 0]);
});

test("a silent viewer change retires the session on the next ownership check", async t => {
  const f = temporaryKeys(t);
  let current = true;
  await f.play(f.permit, { continuity: { current: () => current, minimumHeight: null, minimumFloor: null } });
  const old = f.video();
  current = false;
  old.dispatchEvent(new Event("timeupdate"));
  assert.equal(f.audit.sessions[0].closedCount, 1);
  assert.ok(!old.src && !old.mediaKeys && old.paused);
  assert.deepEqual(state.recorded, []);
});

test("protected output and permission source are rechecked before the first handoff", async t => {
  const f = temporaryKeys(t);
  for (const change of [
    () => { f.audit.permission = "output-restricted"; },
    () => { f.permit.signal = new AbortController().signal; },
  ]) {
    const gate = deferred();
    f.audit.access = gate.promise;
    f.audit.permission = "approved";
    const pending = f.play();
    change();
    gate.resolve();
    await pending;
    assert.equal(f.audit.bound.length, 0);
    assert.ok(!f.video().src && !f.video().mediaKeys);
  }
});

test("a denied or rejected browser capability never gets to the host or starts playback", async t => {
  const f = temporaryKeys(t);
  for (const access of [undefined, async () => { throw new Error("provider detail"); }]) {
    navigator.requestMediaKeySystemAccess = access;
    await f.play();
    assert.deepEqual([f.audit.sessions.length, f.audit.bound.length, f.video().plays], [0, 0, 0]);
    assert.match(f.notices()[0], /unavailable/i);
    assert.doesNotMatch(f.notices()[0], /provider detail/);
  }
});

test("protected playback closes immediately when the host withdraws a usable result", async t => {
  const f = temporaryKeys(t);
  f.permit.bind = async () => false;
  await f.play();
  assert.equal(f.audit.sessions[0].closedCount, 1);
  assert.ok(!f.video().mediaKeys && !f.video().src && !f.video().plays);
  assert.match(f.notices()[0], /not authorised/i);
});

test("a protected direct file cannot activate the playlist loader through its query", async t => {
  const f = temporaryKeys(t);
  state.gate.resolve();
  const before = state.instances.length;
  const url = f.url + "?name=clip.m3u8";
  await player.play(url, "Film", { protection: { ...f.permit, decision: source => source === url ? "approved" : "denied" } });
  assert.equal(state.instances.length, before);
  assert.equal(f.video().src, url);
  assert.equal(f.video().plays, 1);
});

test("a permitted direct file never installs an automatic quality or source switch", async t => {
  const f = temporaryKeys(t);
  const set = window.setInterval, clear = window.clearInterval;
  let watchers = 0;
  window.setInterval = () => ++watchers;
  window.clearInterval = () => {};
  try {
    await f.play(f.permit, { fallbacks: [f.url, "https://media.invalid/no.mp4"],
      continuity: { current: () => true, minimumHeight: null, minimumFloor: null, reviewLower: () => null },
      sourceFacts: new Map([[f.url, { resolution: 1080, p2p: false }]]) });
    assert.equal(watchers, 0);
    assert.equal(state.controls.at(-1).ctx.onTryNextSource, undefined);
  } finally { player.close(); window.setInterval = set; window.clearInterval = clear; }
});

for (const pending of [false, true]) {
  test("a terminal protected-media error retires " + (pending ? "the pending approval" : "the attached session"), async t => {
    const f = temporaryKeys(t), gate = deferred(), outcomes = [];
    if (pending) f.audit.bind = gate.promise;
    const start = f.play(f.permit, { onSourceOutcome: (...args) => outcomes.push(args) });
    await waitFor(() => f.audit.bound.length === 1);
    if (!pending) await start;
    const video = f.video();
    video.dispatchEvent(new Event("error"));
    gate.resolve();
    await start;
    for (const type of ["playing", "timeupdate", "ended", "error"]) video.dispatchEvent(new Event(type));
    assert.equal(f.audit.sessions[0].closedCount, 1);
    assert.ok(f.audit.bound[0].signal.aborted);
    assert.ok(!video.src && !video.mediaKeys && video.paused);
    assert.equal(f.notices().length, 1);
    assert.deepEqual(outcomes, []);
    assert.deepEqual(state.recorded, []);
  });
}

test("a protected source cannot post progress after losing its usable key while the event is queued", async t => {
  const f = temporaryKeys(t);
  await f.play();
  f.audit.sessions[0].keyStatuses.set(0, "output-restricted");
  f.video().dispatchEvent(new Event("ended"));
  assert.deepEqual(state.recorded, []);
  assert.equal(f.audit.sessions[0].closedCount, 1);
});

test("only the selected direct file passes its scrub target into the player", async () => {
  try {
    const preview = { path: "/movie/tt1111111", current: () => true };
    const options = {
      item: { id: "tt1111111", type: "movie", name: "Film" },
      momentSource: () => ({ identity: "sample", current: () => true, preview }),
      receiverEligible: () => true,
      continuity: { current: () => true, automatic: () => true, measured() {}, audioChanged() {}, choose() {},
        minimumHeight: null, minimumFloor: null },
    };
    await player.play("https://media.test/preview.mp4", "Selected", options);
    assert.equal(state.controls.at(-1).ctx.momentSource?.preview, preview);
    await player.play("https://media.test/preview.mp4", "Station", { ...options, live: true });
    assert.equal(state.controls.at(-1).ctx.momentSource?.preview, undefined);
  } finally { player.close(); }
});

test("regional picks use trusted labels, numeric regions and script, while C can switch a different variant", async () => {
  state.languageOverrides = { audioLang: "pt-BR", subtitleLang: "zh-Hant" };
  try {
    await player.play("https://media.invalid/regions.mp4", "Regions");
    const { video, ctx } = state.controls.at(-1);
    video.audioTracks = [
      { enabled: true, language: "pt-PT", label: "Brazilian Portuguese" },
      { enabled: false, language: "por", label: "Portuguese" },
      { enabled: false, language: "por", label: "Portuguese (Brazil)" },
      { enabled: false, language: "pob", label: "Commentary" },
    ];
    const caption = (language, label) => ({ kind: "subtitles", language, label, mode: "disabled" });
    const simple = caption("zh-Hans", "ZH"), traditional = caption("chi-Hant-TW", "ZH");
    video.textTracks.push(simple, traditional);
    video.dispatchEvent(new Event("loadedmetadata"));
    assert.deepEqual(video.audioTracks.map(t => t.enabled), [false, false, true, false]);
    assert.match(ctx.audioMenu().tracks[2].label, /pt-br/i);
    assert.deepEqual(video.textTracks.map(t => t.mode), ["disabled", "showing"]);
    ctx.onSelectSubtitle(simple);
    assert.equal(pressC(), true);
    assert.equal(traditional.mode, "showing");
    assert.equal(pressC(), true);
    assert.equal(traditional.mode, "disabled");
    const stale = ctx.audioMenu().tracks[0];
    video.audioTracks = [{ language: "en", label: "Main", enabled: true }];
    stale.choose();
    assert.equal(video.audioTracks[0].enabled, true);
    state.languageOverrides = { audioLang: "es-419", subtitleLang: "pt-BR" };
    await player.play("https://media.invalid/new.mp4", "Replacement");
    const next = state.controls.at(-1).video;
    next.audioTracks = [{ language: "es", enabled: true }, { language: "spa_419", enabled: false }];
    next.textTracks.push(caption("pt-PT", ""), caption("por", ""), caption("pob", ""));
    next.dispatchEvent(new Event("loadedmetadata"));
    assert.equal(next.audioTracks[1].enabled, true);
    assert.equal(next.textTracks[2].mode, "showing");
  } finally { player.close(); delete state.languageOverrides; }
});

test("Original follows only an explicit main original or the current title's language and leaves unknown defaults alone", async () => {
  state.languageOverrides = { audioLang: "" };
  try {
    for (const [titleTracks, marked, expected] of [
      [{ original: "fr-CA" }, "", 2], [undefined, "Original", 1], [undefined, "", 0],
    ]) {
      await player.play("https://media.invalid/original.mp4", "Original", { titleTracks });
      const { video, ctx } = state.controls.at(-1);
      video.audioTracks = [
        { enabled: true, language: "", label: "" },
        { enabled: false, language: "ja", label: marked },
        { enabled: false, language: "fr-CA", label: "French" },
        { enabled: false, language: "fra-CA", label: "Original commentary" },
      ];
      video.dispatchEvent(new Event("loadedmetadata"));
      assert.equal(video.audioTracks.findIndex(t => t.enabled), expected);
      assert.equal(ctx.audioMenu().tracks.length, 4);
      ctx.audioMenu().tracks[3].choose();
      video.dispatchEvent(new Event("loadedmetadata"));
      assert.equal(video.audioTracks[3].enabled, true);
    }
  } finally { player.close(); delete state.languageOverrides; }
});

test("a TV without selectable audio or a browser refusing a switch explains its fallback", async () => {
  state.languageOverrides = { audioLang: "pt-BR" };
  const root = document.documentElement;
  try {
    document.documentElement = { classList: { contains: key => key === "tv" } };
    await player.play("https://media.invalid/tv.mp4", "TV");
    const { video, ctx } = state.controls.at(-1);
    assert.match(ctx.audioMenu().reason, /TV.*source/i);
    video.audioTracks = [{ language: "en", enabled: true },
      { language: "pt-BR", get enabled() { return false; }, set enabled(_v) {} }];
    video.dispatchEvent(new Event("loadedmetadata"));
    assert.match(ctx.audioMenu().reason, /cannot switch|could not switch/i);
    assert.equal(video.audioTracks[0].enabled, true);
    video.audioTracks = [{ language: "pt-BR", enabled: true }];
    video.dispatchEvent(new Event("loadedmetadata"));
    assert.match(ctx.audioMenu().reason, /preferred/i);
  } finally { player.close(); delete state.languageOverrides; document.documentElement = root; }
});

test("thumbnail ranges cannot overlap pending, provider or mounted protected scenes, even after cue edits", async () => {
  await player.play("https://media.test/film.mp4", "Fixture", {
    item: { id: "tt1234567", type: "movie" }, skipTimingPending: true,
  });
  const { video, ctx } = state.controls.at(-1);
  try {
    assert.equal(ctx.canPreviewRange(3, 4), false);
    player.setSkipSegments(player.currentPlayToken(), { candidates: [], stories: [{ start: 93, end: 98 }] });
    assert.equal(ctx.canPreviewRange(3, 4), true);
    assert.equal(ctx.canPreviewRange(91, 94), false);
    const cue = { text: "Mid-credits scene", startTime: 80, endTime: 82 };
    video.textTracks.push({ kind: "chapters", mode: "hidden", cues: [cue] });
    assert.equal(ctx.canPreviewRange(79, 81), false);
    cue.startTime = 75;
    assert.equal(ctx.canPreviewRange(74, 77), false);
    cue.endTime = 72;
    assert.equal(ctx.canPreviewRange(76, 79), false);
    assert.equal(ctx.scene.maySkip(76, 79), false);
    cue.endTime = 82;
    assert.equal(ctx.canPreviewRange(3, 4), true);
    assert.equal(ctx.scene.maySkip(3, 4), true);
    player.setSkipSegments(player.currentPlayToken(), { candidates: [], stories: [], incompleteStory: true });
    assert.equal(ctx.canPreviewRange(3, 4), false);
  } finally { player.close(); }
  assert.equal(ctx.canPreviewRange(3, 4), false);
});

test("picture controls follow the admitted direct video, retire on a switch and exclude live channels", async () => {
  const url = "https://media.test/clear.mp4";
  const item = { id: "tt1234568", type: "movie" };
  let admitted = true;
  try {
    await player.play(url, "Fixture", { item, momentSource: () => ({ identity: "check", current: () => admitted }) });
    const { ctx, video } = state.controls.at(-1);
    assert.ok(ctx.canAdjustPicture?.());
    admitted = false;
    assert.equal(ctx.canAdjustPicture(), false);
    admitted = true;
    video.src = "https://media.test/other.mp4";
    assert.equal(ctx.canAdjustPicture(), false);
    video.src = url;
    await player.play(url, "Broadcast", { item, live: true });
    assert.equal(ctx.canAdjustPicture(), false);
    assert.equal(state.controls.at(-1).ctx.canAdjustPicture, undefined);
  } finally { player.close(); }
});

async function brokenTrailer(t, kind = "error", beforeFailure, options = {}) {
  const original = { document, location: globalThis.location, host: state.host, top: window.top };
  let watch;
  const dom = createFakeDom({ Base: globalThis.HTMLElement, createElement(tag) {
    if (tag === "iframe") return Object.assign(new dom.FakeElement(tag), { sandbox: {} });
    if (tag !== "video") return;
    const clip = Object.assign(new dom.FakeElement(tag), new Video());
    for (const key of ["play", "pause", "load", "canPlayType"]) clip[key] = Video.prototype[key];
    return clip;
  } });
  globalThis.document = dom.document;
  globalThis.location = { origin: "https://web.vortx.tv" };
  window.top = window;
  window.setInterval = fn => { watch = fn; return 3; };
  window.clearInterval = () => { watch = undefined; };
  const host = state.host = document.body.appendChild(document.createElement("div"));
  t.after(() => {
    player.close();
    state.host = original.host;
    globalThis.document = original.document;
    globalThis.location = original.location;
    window.top = original.top;
    delete window.setInterval;
    delete window.clearInterval;
  });
  let current = true;
  const url = "https://media.test/public-trailer.mp4";
  const trailerChoice = { id: "abcdefghijk", current: () => current };
  await player.play(url, "Film · Trailer", { trailer: true, trailerChoice, ...options });
  // This suite stubs the controls. Use their actual host structure for the trailer choice.
  const stage = host.appendChild(document.createElement("div"));
  stage.id = "pl-stage";
  stage.appendChild(document.createElement("div")).className = "pl-corner";
  const clip = state.controls.at(-1).video;
  Object.assign(clip, { currentSrc: url, currentTime: kind === "initial error" ? 0 : 59.72, seekable: { length: 0 } });
  if (kind !== "initial error") clip.dispatchEvent(new FakeEvent("playing"));
  beforeFailure?.(clip, host);
  if (kind === "correction") {
    clip.seekable = clip.buffered = { length: 1, start: () => 0, end: () => 90 };
    watch();
    assert.ok(clip.currentTime > 59.72 && clip.currentTime < 59.82);
    clip.seeking = true;
    clip.dispatchEvent(new FakeEvent("seeking"));
    watch();
  } else if (kind !== "stall") {
    clip.error = { code: 2 };
    clip.dispatchEvent(new FakeEvent("error"));
  } else watch();
  assert.equal(host.querySelector("iframe"), null);
  const choice = host.querySelector(".trailer-alternative");
  if (!beforeFailure) assert.ok(choice);
  return { clip, host, choice, retire() { current = false; } };
}

for (const kind of ["error", "stall", "correction"]) {
  test("title-only " + kind + " at 59s keeps Back and offers a different cut only on a fresh click", async t => {
    const f = await brokenTrailer(t, kind);
    f.choice.click();
    const frame = f.host.querySelector("iframe");
    assert.equal(frame?.src, "https://www.youtube-nocookie.com/embed/abcdefghijk?autoplay=0&rel=0");
    assert.match(frame.getAttribute("allow"), /autoplay 'none'/);
    assert.equal(f.clip.paused, true);
    assert.equal(f.host.querySelector("video"), null);
    f.choice.click();
    assert.equal(f.host.querySelectorAll("iframe").length, 1);
    f.host.querySelector(".trailer-close").click();
    assert.equal(f.host.querySelector("iframe"), null);
    assert.equal(player.isPlayerOpen(), false);
  });
}
for (const edge of ["seek", "play", "owner", "Back", "muted", "source", "profile", "stage replacement"]) {
  test("a manual fallback respects " + edge + " between failure and confirmation", async t => {
    const f = await brokenTrailer(t);
    if (edge === "owner") f.retire();
    if (edge === "source") f.clip.currentSrc = "https://media.test/replaced.mp4";
    if (edge === "Back") player.close();
    if (edge === "stage replacement") {
      f.host.querySelector("#pl-stage").remove();
      f.host.appendChild(document.createElement("div")).id = "pl-stage";
    }
    if (edge === "seek") f.clip.dispatchEvent(new FakeEvent("seeking"));
    if (edge === "play") f.clip.dispatchEvent(new FakeEvent("play"));
    if (edge === "muted") f.clip.muted = true;
    f.choice.click();
    if (edge === "profile") {
      assert.ok(f.host.querySelector("iframe"));
      f.retire();
      window.dispatchEvent(new Event("vortx:profile-changed"));
    }
    assert.equal(f.host.querySelector("iframe")?.src, edge === "muted" ?
      "https://www.youtube-nocookie.com/embed/abcdefghijk?autoplay=0&rel=0" : undefined);
  });
}

test("manual trailer recovery never grants autoplay on a fixed-volume device", async t => {
  const f = await brokenTrailer(t);
  Object.defineProperty(f.clip, "volume", { get: () => 1, set() {} });
  f.clip.volume = .2;
  assert.equal(f.clip.volume, 1);
  f.choice.click();
  const frame = f.host.querySelector("iframe");
  assert.equal(new URL(frame.src).searchParams.get("autoplay"), "0");
  assert.match(frame.getAttribute("allow"), /autoplay 'none'/);
});

test("a user-started trailer that fails before first picture can offer its confirmed metadata key without autoplay", async t => {
  const f = await brokenTrailer(t, "initial error");
  assert.equal(f.clip.currentTime, 0);
  f.choice.click();
  assert.equal(f.host.querySelector("iframe")?.src, "https://www.youtube-nocookie.com/embed/abcdefghijk?autoplay=0&rel=0");
});

for (const state of ["unchanged", "hidden", "new seek", "moved", "profile", "source", "stage"]) {
  test("a late media error after a stuck trailer correction (" + state + ")", async t => {
    const f = await brokenTrailer(t, "correction");
    const { clip, host, choice } = f;
    const position = clip.currentTime, source = clip.currentSrc;
    if (state === "hidden") {
      document.hidden = true;
      document.dispatchEvent(new FakeEvent("visibilitychange"));
    }
    if (state === "new seek") clip.dispatchEvent(new FakeEvent("seeking"));
    if (state === "moved") clip.currentTime += 0.05;
    if (state === "profile") {
      f.retire();
      window.dispatchEvent(new Event("vortx:profile-changed"));
    }
    if (state === "source") clip.currentSrc += "?changed";
    if (state === "stage") {
      const stage = host.querySelector("#pl-stage");
      stage.remove();
      const replacement = host.appendChild(document.createElement("div"));
      replacement.id = "pl-stage";
      replacement.appendChild(document.createElement("div")).className = "pl-corner";
    }
    clip.error = { code: 2 };
    clip.dispatchEvent(new FakeEvent("error"));
    if (state === "hidden") {
      assert.equal(host.querySelector(".trailer-alternative"), null);
      document.hidden = false;
      document.dispatchEvent(new FakeEvent("visibilitychange"));
    }
    clip.currentTime = position;
    if (state === "source") clip.currentSrc = source;
    window.dispatchEvent(new Event("focus"));
    assert.equal(host.querySelector("iframe"), null);
    const eligible = state === "unchanged" || state === "hidden";
    const actions = host.querySelectorAll(".trailer-alternative");
    assert.equal(actions.length, eligible ? 1 : 0);
    if (state === "unchanged") assert.equal(actions[0], choice);
    if (eligible) {
      actions[0].click();
      assert.match(host.querySelector("iframe")?.src, /autoplay=0/);
    } else {
      choice.click();
      assert.equal(host.querySelector("iframe"), null);
    }
  });
}

test("a manual trailer offer follows Remote Playback changes and stops observing on close", async t => {
  const remote = new EventTarget();
  remote.state = "disconnected";
  const f = await brokenTrailer(t, "error", clip => { clip.remote = remote; });
  assert.ok(f.choice);
  remote.state = "connecting";
  remote.dispatchEvent(new Event("connecting"));
  assert.equal(f.choice.isConnected, false);
  remote.state = "disconnected";
  remote.dispatchEvent(new Event("disconnect"));
  assert.ok(f.host.querySelector(".trailer-alternative"));
  player.close();
  remote.dispatchEvent(new Event("disconnect"));
  assert.equal(f.host.querySelector(".trailer-alternative"), null);
});

test("a suspended manual offer cannot follow a replay", async t => {
  const f = await brokenTrailer(t);
  document.hidden = true;
  document.dispatchEvent(new FakeEvent("visibilitychange"));
  f.clip.dispatchEvent(new FakeEvent("play"));
  document.hidden = false;
  document.dispatchEvent(new FakeEvent("visibilitychange"));
  assert.equal(f.host.querySelector(".trailer-alternative"), null);
});

for (const reason of ["changed target", "new seek"]) {
  test("a stuck picture correction cannot hide a later " + reason, async t => {
    const f = await brokenTrailer(t, "correction");
    if (reason === "changed target") f.clip.currentTime += 1;
    else f.clip.dispatchEvent(new FakeEvent("seeking"));
    f.choice.click();
    assert.equal(f.host.querySelector("iframe"), null);
  });
}

for (const edge of ["hidden", "PiP", "unfocused", "offline", "wireless", "mini", "TV", "controller"]) {
  for (const during of [true, false]) test("a manual trailer offer follows " + edge + (during ? " at failure" : " after failure"), async t => {
    let focused = true;
    t.after(() => { delete navigator.onLine; });
    const change = (clip, host, blocked) => {
      document.hasFocus = () => focused;
      if (edge === "hidden") document.hidden = blocked;
      if (edge === "PiP") document.pictureInPictureElement = blocked ? clip : null;
      if (edge === "unfocused") focused = !blocked;
      if (edge === "offline") navigator.onLine = !blocked;
      if (edge === "wireless") clip.webkitCurrentPlaybackTargetIsWireless = blocked;
      if (edge === "mini") host.classList.toggle("pl-mini", blocked);
      if (edge === "TV" || edge === "controller")
        document.documentElement.classList.toggle(edge === "TV" ? "tv" : "controller-focus", blocked);
      if (edge === "hidden") document.dispatchEvent(new FakeEvent("visibilitychange"));
      else if (edge === "PiP") clip.dispatchEvent(new FakeEvent(blocked ? "enterpictureinpicture" : "leavepictureinpicture"));
      else if (edge === "offline") window.dispatchEvent(new Event(blocked ? "offline" : "online"));
      else if (edge === "wireless") clip.dispatchEvent(new FakeEvent("webkitcurrentplaybacktargetiswirelesschanged"));
      else window.dispatchEvent(new Event(edge === "unfocused" && blocked ? "blur" : "focus"));
    };
    const f = await brokenTrailer(t, "error", (clip, host) => change(clip, host, during));
    const offers = () => f.host.querySelectorAll(".trailer-alternative");
    if (!during) {
      assert.ok(f.choice);
      change(f.clip, f.host, true);
    }
    assert.equal(offers().length, 0);
    assert.equal(f.host.querySelector(".trailer-choice"), null);
    change(f.clip, f.host, false);
    change(f.clip, f.host, false);
    assert.equal(offers().length, 1);
    f.choice?.click(); // an old action cannot open or dismiss a replacement
    assert.equal(f.host.querySelector("iframe"), null);
    assert.equal(offers().length, 1);
    offers()[0].click();
    assert.match(f.host.querySelector("iframe")?.src, /autoplay=0/);
  });
}

for (const edge of ["seeking", "ended", "hidden", "PiP", "mini", "TV", "controller", "owner"]) {
  test("an unannounced " + edge + " change vetoes the current manual trailer action", async t => {
    const f = await brokenTrailer(t);
    if (edge === "seeking") f.clip.seeking = true;
    if (edge === "ended") f.clip.ended = true;
    if (edge === "hidden") document.hidden = true;
    if (edge === "PiP") document.pictureInPictureElement = f.clip;
    if (edge === "mini") f.host.classList.add("pl-mini");
    if (edge === "TV" || edge === "controller") document.documentElement.classList.add(edge === "TV" ? "tv" : "controller-focus");
    if (edge === "owner") f.retire();
    f.choice.click();
    assert.equal(f.host.querySelector("iframe"), null);
  });
}

for (const event of ["storage", "vortx:profile-changed", "vortx:addons-changed"]) {
  test("a stale trailer action disappears on " + event + " without a press", async t => {
    const f = await brokenTrailer(t);
    f.retire();
    window.dispatchEvent(new Event(event));
    assert.equal(f.choice.isConnected, false);
    window.dispatchEvent(new Event("online"));
    assert.equal(f.host.querySelector(".trailer-alternative"), null);
    f.choice.click();
    assert.equal(f.host.querySelector("iframe"), null);
  });
}

for (const reason of ["kids", "restricted", "privatePlayback", "providerBound"]) {
  test("the manual trailer frame is unavailable for " + reason, async t => {
    const profile = (await import("./profiles.ts")).activeProfile();
    if (reason === "kids" || reason === "restricted") {
      const before = profile[reason];
      profile[reason] = true;
      t.after(() => { profile[reason] = before; });
    }
    const f = await brokenTrailer(t, "error", () => {}, { [reason]: true });
    assert.equal(f.choice, null);
    window.dispatchEvent(new Event("focus"));
    assert.equal(f.host.querySelector(".trailer-alternative"), null);
  });
}

test("the paused trailer frame keeps keyboard focus with Close while mounted", async t => {
  const f = await brokenTrailer(t);
  const outside = document.body.appendChild(document.createElement("a"));
  f.choice.click();
  const close = f.host.querySelector(".trailer-close");
  assert.equal(document.activeElement, close);
  const frame = f.host.querySelector("iframe");
  frame.focus();
  frame.dispatchEvent(new FakeEvent("focusin", { bubbles: true }));
  assert.equal(document.activeElement, frame);
  outside.focus();
  outside.dispatchEvent(new FakeEvent("focusin", { bubbles: true }));
  assert.equal(document.activeElement, close);
  close.click();
  outside.focus();
  outside.dispatchEvent(new FakeEvent("focusin", { bubbles: true }));
  assert.equal(document.activeElement, outside);
});
