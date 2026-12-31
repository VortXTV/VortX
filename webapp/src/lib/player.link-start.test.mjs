import { test } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";

// The time a VortX link names, handed to the player when the viewer presses Play: the first source of that play
// to load starts there instead of at the saved place. A source that fails before it loads passes the time on to
// the next one; once a source has loaded, the time is spent and a fallback keeps the place it reached.
const state = globalThis.__playerLinkStart = { controls: [], saved: 0, progress: [] };
const mocks = {
  "./dom": "export const el = () => globalThis.__playerLinkStart.host;",
  "./store": "export const cwPosition = () => globalThis.__playerLinkStart.saved; export const recordProgress = (_item, time) => globalThis.__playerLinkStart.progress.push(time); export const captureProgressAdmission = () => () => globalThis.__playerLinkStart.allowed !== false;",
  "./settings": "export const onBrowserPermissionsChange = () => () => {}; export const getSettings = () => ({ skipStep: 10, subtitlesMode: 'off', subtitleLang: '' });",
  "./desktop": "export const nativePlaybackOwned = () => false;",
  "./nativePlayer": "export const releaseNative = () => {};",
  "./subtitleTimingStore": "export const timingKey = () => null; export const loadTiming = () => null; export const saveTiming = () => {};",
  "./playerControls": `export function mountControls(host, video, ctx) {
    const control = { ctx, video, setHls() {}, dispose() {}, refreshSubtitles() {}, setTimingStatus() {}, setAutoMuted() {},
      consumeAutoMuted() { return false; }, toast() {}, timingNotice() {}, notice() {}, setSkipSegments() {}, dismissSurface() { return false; } };
    globalThis.__playerLinkStart.controls.push(control); return control;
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
  constructor() { super(); this.kind = "video"; this.currentTime = 0; this.duration = 3600; this.muted = false; this.volume = 1; this.textTracks = []; }
  setAttribute() {} removeAttribute() {} load() {} canPlayType() { return ""; }
  appendChild() {} play() { return Promise.resolve(); } pause() {}
}
const classes = new Set(["hidden"]);
state.host = { children: [], classList: { add: (value) => classes.add(value), remove: (value) => classes.delete(value), contains: (value) => classes.has(value) },
  setAttribute() {}, appendChild(video) { this.children.push(video); },
  querySelector(selector) { return selector === "video" ? this.children.find((video) => video.kind === "video") ?? null : null; },
  addEventListener() {}, removeEventListener() {}, set innerHTML(_html) { this.children = []; },
};
globalThis.HTMLElement = class extends EventTarget {};
globalThis.document = new EventTarget();
document.createElement = (tag) => {
  if (tag === "track") return { track: { mode: "disabled" }, addEventListener() {} };
  return new Video();
};
globalThis.window = new EventTarget(); window.setTimeout = setTimeout; window.clearTimeout = clearTimeout;
Object.defineProperty(globalThis, "navigator", { configurable: true, value: { userAgent: "Chrome" } });
const player = await import("./player.ts");

const ITEM = { id: "tt5", type: "movie", name: "Film" };
const current = () => state.controls.at(-1).video;
const loaded = (video) => video.dispatchEvent(new Event("loadedmetadata"));
const failed = (video) => video.dispatchEvent(new Event("error"));

test("a link's time is where the first source starts, ahead of the saved place", async () => {
  state.saved = 600;
  await player.play("https://media.test/a.mp4", "Film", { item: ITEM, startSeconds: 90 });
  loaded(current());
  assert.equal(current().currentTime, 90);
  player.close();
});

test("a source change at zero starts at the beginning even with saved progress", async () => {
  state.saved = 90.5;
  await player.play("https://media.test/b.mp4", "Film", { item: ITEM, startSeconds: 0 });
  loaded(current());
  assert.equal(current().currentTime, 0);
  player.close();
});

test("without a link's time the saved place is used, as before", async () => {
  state.saved = 600;
  await player.play("https://media.test/a.mp4", "Film", { item: ITEM });
  loaded(current());
  assert.equal(current().currentTime, 600);
  player.close();
});

test("a source that fails before it loads passes the time to the next source", async () => {
  state.saved = 600;
  await player.play("https://media.test/a.mp4", "Film", { item: ITEM, startSeconds: 90, fallbacks: ["https://media.test/a.mp4", "https://media.test/b.mp4"] });
  const first = current();
  failed(first);
  const second = current();
  assert.notEqual(second, first, "the next source took over");
  loaded(first); // a queued event from the retired source must not spend the link time
  loaded(second);
  assert.equal(second.currentTime, 90);
  player.close();
});

test("a retired source cannot overwrite progress or mark the episode finished", async () => {
  state.progress = [];
  await player.play("https://media.test/a.mp4", "Film", { item: ITEM, fallbacks: ["https://media.test/a.mp4", "https://media.test/b.mp4"] });
  const first = current();
  failed(first);
  first.currentTime = 900;
  first.dispatchEvent(new Event("timeupdate"));
  first.dispatchEvent(new Event("ended"));
  current().currentTime = 30;
  current().dispatchEvent(new Event("timeupdate"));
  assert.deepEqual(state.progress, [30]);
  player.close();
});

test("once a source has loaded the time is spent, and a fallback keeps the place playback reached", async () => {
  state.saved = 600; // the saved place predates this play's link and may be ahead or behind
  await player.play("https://media.test/a.mp4", "Film", { item: ITEM, startSeconds: 90, fallbacks: ["https://media.test/a.mp4", "https://media.test/b.mp4"] });
  const first = current();
  loaded(first);
  assert.equal(first.currentTime, 90);
  first.currentTime = 300;
  failed(first);
  const second = current();
  loaded(second);
  assert.equal(second.currentTime, 300, "not back to the link's time");
  player.close();
});

test("a time at the very end is not used, so playback does not open on the credits", async () => {
  state.saved = 0;
  await player.play("https://media.test/a.mp4", "Film", { item: ITEM, startSeconds: 3595 });
  loaded(current());
  assert.equal(current().currentTime, 0);
  player.close();
});

test("a play that is closed before it loads does not hand its time to the next play", async () => {
  state.saved = 600;
  await player.play("https://media.test/a.mp4", "Film", { item: ITEM, startSeconds: 90 });
  player.close();
  await player.play("https://media.test/a.mp4", "Film", { item: ITEM });
  loaded(current());
  assert.equal(current().currentTime, 600);
  player.close();
});

test("a late load from a play that was replaced cannot take the new play's time", async () => {
  state.saved = 600;
  await player.play("https://media.test/a.mp4", "Film", { item: ITEM, startSeconds: 90 });
  const replaced = current();
  await player.play("https://media.test/b.mp4", "Film", { item: ITEM, startSeconds: 30 });
  loaded(replaced);
  loaded(current());
  assert.equal(current().currentTime, 30);
  player.close();
});

async function lowerPicture() {
  state.saved = 42;
  state.allowed = true;
  state.progress = [];
  const run = { current: true, choices: 0, credit: [], outcomes: [], prepared: 0 };
  const continuity = {
    current: () => run.current, automatic: () => true, minimumHeight: null, minimumFloor: 0,
    measured: (...sizes) => run.credit.push(sizes), audioChanged() {}, choose() { run.choices++; },
    requiredStart: 90, language: "en",
  };
  run.item = { ...ITEM, resumeId: "tt5:1:2" };
  await player.play("https://media.test/lower.mp4", "Film", { item: run.item, continuity,
    onPrepareNextEpisode: () => run.prepared++, onSourceOutcome: (_, out) => run.outcomes.push(out) });
  run.video = current();
  Object.assign(run.video, { videoWidth: 1280, videoHeight: 720 });
  return run;
}

test("a lower picture must resume at the chosen time before it can earn credit", async () => {
  const run = await lowerPicture();
  const { video } = run;
  try {
    video.seeking = true;
    loaded(video);
    assert.equal(video.currentTime, 90);
    video.dispatchEvent(new Event("timeupdate"));
    assert.deepEqual(state.progress, []);
    video.seeking = false;
    video.dispatchEvent(new Event("seeked"));
    video.dispatchEvent(new Event("playing"));
    video.dispatchEvent(new Event("timeupdate"));
    assert.deepEqual(run.credit, [[1280, 720]]);
    assert.equal(run.outcomes.length, 1);
    assert.deepEqual(state.progress, [90]);
    assert.equal(run.choices, 0);
  } finally { player.close(); }
});

test("a shorter cut or a failed seek returns to choices without a saved-place fallback or credit", async () => {
  for (const reason of ["short", "end", "infinite", "unknown", "throw", "clamp", "late clamp"]) {
    const run = await lowerPicture();
    const { video } = run;
    try {
      if (reason === "short") video.duration = 85;
      if (reason === "end") video.duration = 100;
      if (reason === "infinite") video.duration = Infinity;
      if (reason === "unknown") video.duration = NaN;
      if (reason === "throw" || reason === "clamp") Object.defineProperty(video, "currentTime", {
        get() { return 0; }, set() { if (reason === "throw") throw new Error("unseekable"); },
      });
      if (reason === "late clamp") video.seeking = true;
      loaded(video);
      if (reason === "late clamp") {
        video.currentTime = 2; video.seeking = false;
        video.dispatchEvent(new Event("seeked"));
      }
      assert.equal(run.choices, 1, reason);
      assert.notEqual(video.currentTime, 42, reason);
      video.dispatchEvent(new Event("playing"));
      video.dispatchEvent(new Event("timeupdate"));
      video.dispatchEvent(new Event("ended"));
      assert.deepEqual([state.progress, run.credit, run.outcomes, run.prepared], [[], [], [], 0], reason);
    } finally { player.close(); }
  }
});

test("delayed lower-source metadata never seeks after item, selection or account retirement", async () => {
  for (const reason of ["item", "episode", "owner", "admission", "closed", "newer"]) {
    const run = await lowerPicture();
    const { video } = run;
    try {
      if (reason === "item") run.item.id = "other";
      if (reason === "episode") run.item.resumeId = "tt5:1:3";
      if (reason === "owner") run.current = false;
      if (reason === "admission") state.allowed = false;
      if (reason === "closed") player.close();
      if (reason === "newer") await player.play("https://media.test/newer.mp4", "New title", { item: ITEM });
      loaded(video);
      state.allowed = true; run.current = true;
      assert.equal(video.currentTime, 0, reason);
      video.dispatchEvent(new Event("playing"));
      video.dispatchEvent(new Event("timeupdate"));
      video.dispatchEvent(new Event("ended"));
      assert.deepEqual([state.progress, run.credit, run.outcomes], [[], [], []], reason);
      if (reason === "newer") {
        loaded(current());
        assert.equal(current().currentTime, 42);
      }
    } finally { state.allowed = true; player.close(); }
  }
});

test("a conflicting enabled track on the confirmed source returns to choices before credit", async () => {
  const run = await lowerPicture();
  const { video } = run;
  try {
    video.audioTracks = [{ enabled: true, language: "fr" }];
    loaded(video);
    video.dispatchEvent(new Event("timeupdate"));
    video.dispatchEvent(new Event("playing"));
    video.dispatchEvent(new Event("ended"));
    assert.equal(run.choices, 1);
    assert.deepEqual([state.progress, run.credit, run.outcomes], [[], [], []]);
  } finally { player.close(); }
});

test("a first playing event queued during the required seek is credited only on valid settlement", async () => {
  const run = await lowerPicture();
  const { video } = run;
  try {
    video.seeking = true;
    loaded(video);
    video.dispatchEvent(new Event("playing"));
    assert.equal(run.outcomes.length, 0);
    video.seeking = false;
    video.dispatchEvent(new Event("seeked"));
    video.dispatchEvent(new Event("timeupdate"));
    assert.equal(run.outcomes.length, 1);
    assert.deepEqual(state.progress, [90]);
  } finally { player.close(); }
});

for (const mode of ["zero","latest seek","partial","already playing","start zero","link","provider","retired profile","changed mount","retired title"]) {
  test("a refused direct start respects player intent (" + mode + ")", async t => {
    const url = "https://media.test/start.mp4";
    state.saved = 150;
    state.allowed = true;
    state.progress = [];
    t.after(() => { state.allowed = true; player.close(); });
    const item = {...ITEM};
    await player.play(url,"Film",{
      item,
      providerBound: mode === "provider",
      startSeconds: mode === "start zero" ? 0 : mode === "link" ? 78 : undefined,
      badSourceAutoRetry: () => true,
      continuity: {current:() => true,automatic:() => true,minimumHeight:null,minimumFloor:0,
        measured() {}, audioChanged() {}, choose() {}},
      directRecovery: {current:() => true,expired:() => false,opening:address => address === url,
        next: async () => assert.fail("no provider refresh before a first picture")},
    });
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    const first = current();
    Object.assign(first,{currentSrc:url,readyState:1});
    loaded(first);
    const target = mode === "provider" || mode === "start zero" ? 0 : mode === "link" ? 78 : 150;
    assert.equal(first.currentTime,target);
    if (mode === "latest seek" || mode === "zero") {
      first.seeking = true;
      first.dispatchEvent(new Event("seeking"));
      for (const to of [215,mode === "zero" ? 0 : 321]) {
        first.currentTime = to;
        state.controls.at(-1).ctx.onViewerSeek(to);
      }
    }
    if (mode === "already playing") {
      first.currentTime = 180;
      first.dispatchEvent(new Event("timeupdate"));
    } else if (mode === "partial" || mode === "link") {
      first.currentTime = 0;
      first.dispatchEvent(new Event("timeupdate"));
      assert.deepEqual(state.progress,[],"an unconfirmed clock cannot replace the requested time");
    }
    first.currentTime = mode === "partial" ? 12 : 0;
    first.error = {code:2,message:"HTTP 503"};
    failed(first);
    if (mode === "retired profile") state.allowed = false;
    if (mode === "retired title") item.id = "other";
    if (mode === "changed mount") first.currentSrc = "https://other.invalid/start.mp4";
    t.mock.timers.tick(1500);
    if (mode === "retired profile" || mode === "changed mount" || mode === "retired title") {
      assert.equal(current(),first);
      first.dispatchEvent(new Event("timeupdate"));
      assert.deepEqual(state.progress,[]);
      return;
    }
    const second = current();
    assert.notEqual(second,first);
    Object.assign(second,{currentSrc:url,readyState:4,videoWidth:1920,videoHeight:1080});
    loaded(second);
    const expected = mode === "latest seek" ? 321 : mode === "zero" ? 0 : mode === "already playing" ? 180 : target;
    assert.equal(second.currentTime,expected);
    second.dispatchEvent(new Event("playing"));
    second.currentTime += 10;
    second.dispatchEvent(new Event("timeupdate"));
    assert.equal(state.progress.at(-1),mode === "provider" ? undefined : expected + 10);
  });
}

for (const mode of ["landed","zero","latest","unsettled","clamped","error","credits","stale viewer","changed mount","changed episode"]) {
  test("Back immediately after a viewer seek saves only a confirmed position (" + mode + ")", async t => {
    state.saved = 0;
    state.allowed = true;
    state.progress = [];
    t.after(() => { state.allowed = true; player.close(); });
    const item = {id:"show",resumeId:"show:1:2",type:"series",name:"Show"};
    const url = "https://media.test/episode.mp4";
    let advanced = 0;
    await player.play(url,item.name,{item,onNextEpisode() { advanced++; }});
    t.mock.timers.enable({apis:["Date"],now:Date.now()});
    const v = current();
    Object.assign(v,{readyState:4,currentSrc:url,videoWidth:1920,videoHeight:1080});
    loaded(v);
    v.dispatchEvent(new Event("playing"));
    v.currentTime = 120;
    v.dispatchEvent(new Event("timeupdate"));
    assert.deepEqual(state.progress,[120]);
    const seek = to => {
      v.currentTime = to;
      v.seeking = true;
      state.controls.at(-1).ctx.onViewerSeek?.(to);
      v.dispatchEvent(new Event("seeking"));
    };
    seek(mode === "credits" ? 3580 : mode === "zero" ? 0 : 250);
    if (mode === "latest") seek(42);
    if (mode === "clamped") v.currentTime = 239;
    if (mode === "error") v.error = {code:2};
    if (mode === "stale viewer") state.allowed = false;
    if (mode === "changed mount") v.currentSrc = "https://other.invalid/episode.mp4";
    if (mode === "changed episode") item.resumeId = "show:1:3";
    if (mode !== "unsettled") {
      v.seeking = false;
      v.dispatchEvent(new Event("seeked"));
      v.dispatchEvent(new Event("timeupdate"));
    }
    player.close();
    assert.deepEqual(state.progress,mode === "landed" ? [120,250] : mode === "zero" ? [120,0] : mode === "latest" ? [120,42] : [120]);
    assert.equal(advanced,0);
  });
}

test("provider-bound playback retains explicit seeks but cannot resume or update an ID-only title", async () => {
  state.saved = 600;
  state.progress = [];
  for (const startSeconds of [undefined, 25]) {
    await player.play("https://media.test/a.mp4", "Film", { item: ITEM, providerBound: true, startSeconds });
    try {
      loaded(current());
      assert.equal(current().currentTime, startSeconds ?? 0);
      current().currentTime = 80;
      current().dispatchEvent(new Event("timeupdate"));
      current().dispatchEvent(new Event("ended"));
    } finally { player.close(); }
  }
  assert.deepEqual(state.progress, []);
});
