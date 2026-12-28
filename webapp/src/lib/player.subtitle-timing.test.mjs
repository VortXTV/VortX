// Subtitle timing on the web player's own tracks (design S5 and 5.8, task W4). Each add-on file the player
// attaches keeps its parsed cues; the timing machine of subtitleTiming.ts runs for the whole play session, so
// the hand timing and the chosen file survive a source fallback; a timing change rewrites cue times in place on
// the same TextTrack and never writes the track element's source again; work for a retired source never
// reaches the source that replaced it; and a track the browser owns is never changed.
import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { registerHooks } from "node:module";
import { fileURLToPath } from "node:url";
import { resolveObjectURL } from "node:buffer";

const state = globalThis.__playerSubtitleTiming = { host: null, controls: [], toasts: [], notices: [] };
const mocks = {
  "./dom": "export const el = () => globalThis.__playerSubtitleTiming.host;",
  "./desktop": "export const nativePlaybackOwned = () => false;",
  "./nativePlayer": "export const releaseNative = () => {};",
  "./playerControls": `export function mountControls(host, video, ctx) {
    const state = globalThis.__playerSubtitleTiming;
    const changes = new EventTarget();
    const control = { ctx, video, changes, refreshes: 0, disposed: false, setHls() {}, dispose() { this.disposed = true; },
      refreshSubtitles() { this.refreshes += 1; changes.dispatchEvent(new Event("change")); }, setAutoMuted() {}, consumeAutoMuted() { return false; },
      toast(message) { state.toasts.push(message); },
      timingNotice(message) { state.notices.push(message); changes.dispatchEvent(new Event("change")); },
      setTimingStatus(text) { this.status = text; }, notice() {}, setSkipSegments() {} };
    state.controls.push(control);
    return control;
  }`,
};
registerHooks({
  resolve(specifier, context, next) {
    if (mocks[specifier] && /\/player\.ts$/.test(context.parentURL ?? "")) {
      return { url: "data:text/javascript," + encodeURIComponent(mocks[specifier]), shortCircuit: true };
    }
    if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
      const candidate = new URL(specifier + ".ts", context.parentURL);
      if (existsSync(fileURLToPath(candidate))) return { url: candidate.href, shortCircuit: true };
    }
    return next(specifier, context);
  },
});

const values = new Map([["vortx.web.settings.v1", JSON.stringify({ subtitleLang: "fr", subtitlesMode: "always" })]]);
globalThis.sessionStorage = { getItem: () => null };
globalThis.localStorage = {
  get length() { return values.size; },
  key: (index) => [...values.keys()][index] ?? null,
  getItem: (key) => (values.has(key) ? values.get(key) : null),
  setItem: (key, value) => values.set(key, String(value)),
  removeItem: (key) => values.delete(key),
  clear: () => values.clear(),
};

/** A cue as a browser keeps it: times in seconds, and a count of every time the player writes them. */
class FakeCue {
  #start; #end;
  constructor(start, end, text) { this.#start = start; this.#end = end; this.text = text; this.writes = 0; }
  get startTime() { return this.#start; }
  set startTime(value) { assert.ok(Number.isFinite(value) && value >= 0); this.#start = value; this.writes += 1; }
  get endTime() { return this.#end; }
  set endTime(value) { assert.ok(Number.isFinite(value) && value >= 0); this.#end = value; this.writes += 1; }
}

class FakeTextTrack {
  constructor(kind = "", language = "") { this.kind = kind; this.language = language; this.label = ""; this.mode = "disabled"; this.cues = null; }
}

/** A <track> element: its source can be written and read, and every write is counted. */
function trackElement() {
  const element = new EventTarget();
  let src = "";
  element.srcWrites = 0;
  Object.defineProperty(element, "src", { get: () => src, set: (value) => { src = String(value); element.srcWrites += 1; } });
  return Object.assign(element, { kind: "", srclang: "", label: "", track: new FakeTextTrack() });
}

class FakeVideo extends EventTarget {
  constructor() {
    super();
    Object.assign(this, { kind: "video", currentTime: 0, duration: 100, muted: false, volume: 1, paused: false, src: "" });
    this.children = [];
    this.builtins = [];
  }
  get textTracks() { return [...this.builtins, ...this.children.map((element) => element.track)]; }
  setAttribute() {} removeAttribute() {} load() {} canPlayType() { return ""; }
  play() { return Promise.resolve(); } pause() { this.paused = true; }
  appendChild(element) { this.children.push(element); return this.#attached(element); }
  insertBefore(element, reference) {
    const at = this.children.indexOf(reference);
    assert.ok(at >= 0, "a track is only inserted before a track this video holds");
    this.children.splice(at, 0, element);
    return this.#attached(element);
  }
  #attached(element) {
    Object.assign(element.track, { kind: element.kind, language: element.srclang, label: element.label });
    element.remove = () => { this.children = this.children.filter(child => child !== element); };
    return element;
  }
  trackLabelled(label) { return this.children.find((element) => element.label === label); }
}

const classes = new Set(["hidden"]);
state.host = {
  children: [],
  classList: { add: (value) => classes.add(value), remove: (value) => classes.delete(value), contains: (value) => classes.has(value) },
  setAttribute() {}, addEventListener() {}, removeEventListener() {},
  appendChild(video) { this.children.push(video); },
  querySelector(selector) { return selector === "video" ? this.children.at(-1) ?? null : null; },
  set innerHTML(_html) { this.children = []; },
};
globalThis.HTMLElement = class extends EventTarget {};
globalThis.document = Object.assign(new EventTarget(), {
  documentElement: { dataset: {}, style: { setProperty() {}, removeProperty() {} } },
  fullscreenElement: null,
  createElement(tag) {
    if (tag === "track") return trackElement();
    assert.equal(tag, "video");
    return new FakeVideo();
  },
});
globalThis.window = Object.assign(new EventTarget(), { setTimeout });
Object.defineProperty(globalThis, "navigator", { configurable: true, value: { userAgent: "Chrome" } });

const routes = new Map();
globalThis.fetch = async (url) => {
  const route = routes.get(String(url));
  assert.ok(route, `unexpected fetch ${url}`);
  return route();
};
const deferred = () => {
  let resolve;
  const promise = new Promise((done) => { resolve = done; });
  return { promise, resolve };
};
const waitFor = async (ready, what) => {
  // A file's SHA-256 digest can still be queued after hundreds of event-loop turns. Wait for this
  // control to refresh the tracks or answer the file request, then check the actual player state.
  if (!ready()) {
    const { changes } = state.controls.at(-1);
    const observed = deferred();
    const check = () => { if (ready()) observed.resolve(true); };
    changes.addEventListener("change", check);
    const timeout = setTimeout(() => observed.resolve(false), 5_000);
    const signalled = await observed.promise;
    clearTimeout(timeout);
    changes.removeEventListener("change", check);
    assert.ok(signalled, what);
  }
  assert.ok(ready(), what);
};

const srtTime = (ms) => {
  const pad = (value, width = 2) => String(value).padStart(width, "0");
  return `${pad(Math.floor(ms / 3_600_000))}:${pad(Math.floor(ms / 60_000) % 60)}:${pad(Math.floor(ms / 1000) % 60)},${pad(ms % 1000, 3)}`;
};
const srt = (cues) => cues.map(([start, end, text], index) => `${index + 1}\r\n${srtTime(start)} --> ${srtTime(end)}\r\n${text}\r\n`).join("\r\n");
const serve = (url, cues) => routes.set(url, () => new Response(srt(cues), { status: 200 }));
const FILE_CUES = [[1_000, 2_500, "One"], [62_050, 63_100, "Two"], [3_600_001, 3_601_999, "Three"]];

/** What a browser does once a showing track's file is read: it parses the WebVTT into cues and fires load. */
async function browserLoads(element) {
  const text = await resolveObjectURL(element.src).text();
  const seconds = (value) => {
    const [, hours = "0", minutes, secs, millis] = /^(?:(\d+):)?(\d{2}):(\d{2})\.(\d{3})$/.exec(value.trim());
    return (Number(hours) * 60 + Number(minutes)) * 60 + Number(secs) + Number(millis) / 1000;
  };
  const cues = [];
  for (const block of text.split(/\n\n+/)) {
    const lines = block.split("\n");
    const at = lines.findIndex((line) => line.includes("-->"));
    if (at < 0) continue;
    const [start, end] = lines[at].split("-->");
    cues.push(new FakeCue(seconds(start), seconds(end.trim().split(/\s+/)[0]), lines.slice(at + 1).join("\n")));
  }
  element.track.cues = cues;
  element.dispatchEvent(new Event("load"));
  return cues;
}

const ms = (seconds) => Math.round(seconds * 1000);
const timesOf = (cues) => cues.map((cue) => [ms(cue.startTime), ms(cue.endTime)]);
const shifted = (times, deltaMs) => times.map(([start, end]) => [start + deltaMs, end + deltaMs]);
/** Exactly the given milliseconds as seconds: no rounding drift from repeated additions. */
const assertExactTimes = (cues, times, what) => {
  assert.deepEqual(cues.map((cue) => [cue.startTime, cue.endTime]), times.map(([start, end]) => [start / 1000, end / 1000]), what);
};

const player = await import("./player.ts");
const { TIMING_COPY, SUBTITLE_TIMING_STORE_KEY, VIEWER_FILE_MAX_BYTES } = await import("./subtitleTimingContract.ts");
const { retimeCues } = await import("./subtitleCues.ts");
const hooks = player.__playerTestHooks;
const status = () => hooks.subtitleTimingSnapshot()?.status;
const fill = (id, d) => TIMING_COPY[id].replace("{d}", d);

test("a timing step rewrites every cue of the showing add-on track in place, by exactly the step, and never its source", async () => {
  serve("https://subs.test/a/fr.srt", FILE_CUES);
  await player.play("https://media.test/a.mp4", "A", {
    subtitles: Promise.resolve([{ id: "fr", lang: "fr", label: "FR", url: "https://subs.test/a/fr.srt" }]),
  });
  const video = state.controls.at(-1).video;
  await waitFor(() => video.children[0]?.track.mode === "showing", "the preferred add-on file attaches and shows");
  const element = video.children[0];
  const track = element.track;
  const cues = await browserLoads(element);
  const loaded = timesOf(cues);
  assert.equal(status(), TIMING_COPY.ST_ORIGINAL_PLAYER, "the web player says it cannot check timing itself");
  assert.equal(cues.reduce((sum, cue) => sum + cue.writes, 0), 0, "loading at the original timing writes nothing");

  assert.equal(hooks.subtitleTimingAction({ type: "step", deltaSeconds: 0.5 }), true);
  assert.equal(status(), fill("ST_HAND", "+0.5"), "the status follows the step at once");
  hooks.flushSubtitleTiming();
  assertExactTimes(cues, shifted(loaded, 500), "every cue moves by exactly +0.5 s");
  assert.equal(video.children[0], element, "the same track element stays attached");
  assert.equal(element.track, track, "the same TextTrack object is changed");
  assert.equal(video.textTracks[0], track);
  assert.equal(track.cues, cues, "the cues are changed in place, not replaced");
  assert.equal(track.mode, "showing", "the track stays showing");

  const writesBefore = cues.map((cue) => cue.writes);
  for (let press = 0; press < 5; press += 1) hooks.subtitleTimingAction({ type: "step", deltaSeconds: 0.1 });
  assertExactTimes(cues, shifted(loaded, 500), "a burst of steps waits for one update");
  hooks.flushSubtitleTiming();
  assertExactTimes(cues, shifted(loaded, 1_000), "the burst lands as one update of exactly +0.5 s more");
  assert.deepEqual(cues.map((cue, index) => cue.writes - writesBefore[index]), cues.map(() => 2), "each cue edge is written once for the burst");
  assert.equal(status(), fill("ST_HAND", "+1.0"));

  hooks.subtitleTimingAction({ type: "step", deltaSeconds: -1.5 });
  hooks.flushSubtitleTiming();
  assertExactTimes(cues, shifted(loaded, -500), "an earlier step moves every cue back by exactly the step");
  assert.equal(element.srcWrites, 1, "the track element's source is written once, when it is attached");
  player.close();
});

test("a frame rate fix and the hand value are applied from the loaded times, and a fix past the cue timeline is refused", async () => {
  serve("https://subs.test/b/fr.srt", FILE_CUES);
  serve("https://subs.test/b/long.srt", [[1_000, 2_000, "Start"], [594_000_000, 594_001_000, "Far"]]);
  await player.play("https://media.test/b.mp4", "B", {
    subtitles: Promise.resolve([
      { id: "fr", lang: "fr", label: "FR 1", url: "https://subs.test/b/fr.srt" },
      { id: "long", lang: "fr", label: "FR 2", url: "https://subs.test/b/long.srt" },
    ]),
  });
  const { ctx, video } = state.controls.at(-1);
  await waitFor(() => video.children.length === 2 && video.children[0].track.mode === "showing", "both files attach");
  const element = video.children[0];
  const cues = await browserLoads(element);
  const loaded = timesOf(cues);

  hooks.subtitleTimingAction({ type: "step", deltaSeconds: 0.3 });
  assert.equal(hooks.subtitleTimingAction({ type: "chooseRatio", ratioId: "r25_24" }), true);
  hooks.flushSubtitleTiming();
  const expected = retimeCues(loaded.map(([startMs, endMs]) => ({ startMs, endMs, text: "" })), { numerator: 25, denominator: 24 }, 0.3);
  assertExactTimes(cues, expected.map(({ startMs, endMs }) => [startMs, endMs]), "ratio first, then the hand value");
  assert.equal(status(), TIMING_COPY.ST_HAND_RATIO.replace("{d}", "+0.3").replace("{label}", "25 to 24 fps"));
  hooks.subtitleTimingAction({ type: "chooseRatio", ratioId: null });
  hooks.flushSubtitleTiming();
  assertExactTimes(cues, shifted(loaded, 300), "Off returns to the file's own times with the same hand value");

  const long = video.trackLabelled("FR 2");
  ctx.onSelectSubtitle(long.track);
  const longCues = await browserLoads(long);
  const longLoaded = timesOf(longCues);
  const before = hooks.subtitleTimingSnapshot();
  assert.equal(hooks.subtitleTimingAction({ type: "chooseRatio", ratioId: "r25_24" }), false, "a cue would end past the timeline");
  hooks.flushSubtitleTiming();
  assertExactTimes(longCues, longLoaded, "nothing changes");
  assert.deepEqual(hooks.subtitleTimingSnapshot().state.phase, before.state.phase);
  assert.equal(element.srcWrites + long.srcWrites, 2);
  player.close();
});

test("the chosen file and its hand timing survive a source fallback, and the retired source is never touched again", async () => {
  serve("https://subs.test/c/fr1.srt", FILE_CUES);
  serve("https://subs.test/c/fr2.srt", [[5_000, 6_000, "Deux"], [7_250, 9_000, "Trois"]]);
  const subtitles = Promise.resolve([
    { id: "fr1", lang: "fr", label: "FR 1", url: "https://subs.test/c/fr1.srt" },
    { id: "fr2", lang: "fr", label: "FR 2", url: "https://subs.test/c/fr2.srt" },
  ]);
  await player.play("https://media.test/c-one.mp4", "C", { fallbacks: ["https://media.test/c-one.mp4", "https://media.test/c-two.mp4"], subtitles });
  const first = state.controls.at(-1);
  await waitFor(() => first.video.children.length === 2, "both files attach to the first source");
  assert.equal(first.video.trackLabelled("FR 1").track.mode, "showing", "the language policy shows the first French file");
  const oldChosen = first.video.trackLabelled("FR 2");
  first.ctx.onSelectSubtitle(oldChosen.track);
  const oldCues = await browserLoads(oldChosen);
  const loaded = timesOf(oldCues);
  hooks.subtitleTimingAction({ type: "step", deltaSeconds: 1.5 });
  hooks.flushSubtitleTiming();
  assertExactTimes(oldCues, shifted(loaded, 1_500));
  const toastsBefore = state.toasts.length;
  const noticesBefore = state.notices.length;

  first.ctx.onTryNextSource();
  const current = state.controls.at(-1);
  assert.notEqual(current.video, first.video, "the fallback builds a new video");
  await waitFor(() => current.video.children.length === 2, "both files attach to the new source");
  const chosen = current.video.trackLabelled("FR 2");
  assert.equal(chosen.track.mode, "showing", "the file the viewer chose shows again, not the policy's first file");
  assert.equal(current.video.trackLabelled("FR 1").track.mode, "disabled");
  assert.equal(status(), fill("ST_HAND", "+1.5"), "the hand timing is carried by the play session");
  const cues = await browserLoads(chosen);
  assertExactTimes(cues, shifted(loaded, 1_500), "the new track shows the same hand timing once its cues load");

  const retired = oldCues.map((cue) => [cue.startTime, cue.endTime, cue.writes]);
  hooks.subtitleTimingAction({ type: "step", deltaSeconds: 0.1 });
  hooks.flushSubtitleTiming();
  oldChosen.dispatchEvent(new Event("load"));
  assertExactTimes(cues, shifted(loaded, 1_600), "a step after the fallback changes the new track");
  assert.deepEqual(oldCues.map((cue) => [cue.startTime, cue.endTime, cue.writes]), retired, "the retired track is never written again");
  assert.deepEqual(state.toasts.slice(toastsBefore), ["Switched to another source."], "the source change is still a toast");
  assert.deepEqual(state.notices.slice(noticesBefore), [], "a fallback restores the timing with no timing notice");
  for (const element of [...first.video.children, ...current.video.children]) assert.equal(element.srcWrites, 1);
  player.close();
});

test("when the chosen file fails on the new source, the language policy picks once every file has settled", async () => {
  let chosenFetches = 0;
  serve("https://subs.test/h/fr1.srt", FILE_CUES);
  routes.set("https://subs.test/h/fr2.srt", () => {
    chosenFetches += 1;
    return chosenFetches === 1 ? new Response(srt(FILE_CUES)) : new Response("", { status: 503 });
  });
  await player.play("https://media.test/h-one.mp4", "H", {
    fallbacks: ["https://media.test/h-one.mp4", "https://media.test/h-two.mp4"],
    subtitles: Promise.resolve([
      { id: "fr1", lang: "fr", label: "FR 1", url: "https://subs.test/h/fr1.srt" },
      { id: "fr2", lang: "fr", label: "FR 2", url: "https://subs.test/h/fr2.srt" },
    ]),
  });
  const first = state.controls.at(-1);
  await waitFor(() => first.video.children.length === 2, "both files attach to the first source");
  first.ctx.onSelectSubtitle(first.video.trackLabelled("FR 2").track);
  hooks.subtitleTimingAction({ type: "step", deltaSeconds: 0.4 });

  first.ctx.onTryNextSource();
  const current = state.controls.at(-1);
  await waitFor(() => current.video.trackLabelled("FR 1")?.track.mode === "showing", "the policy shows the file that did load");
  assert.equal(current.video.children.length, 1, "the failed file attaches nothing");
  assert.equal(status(), TIMING_COPY.ST_ORIGINAL_PLAYER, "another file starts from its own timing");
  player.close();
});

test("a late file never reaches a retired source and never replaces a newer choice, timing or notice", async () => {
  const gate = deferred();
  routes.set("https://subs.test/d/slow-en.srt", async () => { await gate.promise; return new Response(srt(FILE_CUES)); });
  serve("https://subs.test/d/fr.srt", FILE_CUES);
  await player.play("https://media.test/d-one.mp4", "D", {
    fallbacks: ["https://media.test/d-one.mp4", "https://media.test/d-two.mp4"],
    subtitles: Promise.resolve([
      { id: "en", lang: "en", label: "EN", url: "https://subs.test/d/slow-en.srt" },
      { id: "fr", lang: "fr", label: "FR", url: "https://subs.test/d/fr.srt" },
    ]),
  });
  const first = state.controls.at(-1);
  await waitFor(() => first.video.trackLabelled("FR")?.track.mode === "showing", "the fast file shows on the first source");
  const oldCues = await browserLoads(first.video.trackLabelled("FR"));
  hooks.subtitleTimingAction({ type: "step", deltaSeconds: 0.3 });
  hooks.flushSubtitleTiming();
  const retired = oldCues.map((cue) => [cue.startTime, cue.endTime, cue.writes]);

  first.ctx.onTryNextSource();
  const current = state.controls.at(-1);
  await waitFor(() => current.video.trackLabelled("FR")?.track.mode === "showing", "the chosen file shows on the new source");
  current.ctx.onSelectSubtitle(null);
  assert.equal(status(), TIMING_COPY.ST_ORIGINAL, "subtitles off: no timing in effect");
  const phase = hooks.subtitleTimingSnapshot().state.phase;
  const toasts = state.toasts.length;
  const notices = state.notices.length;

  gate.resolve();
  await waitFor(() => current.video.children.length === 2, "the slow file attaches to the current source only");
  await new Promise((done) => setTimeout(done, 20));
  assert.equal(first.video.children.length, 1, "nothing attaches to the retired source");
  assert.deepEqual(current.video.children.map((element) => element.track.mode), ["disabled", "disabled"], "the viewer's choice stands");
  assert.deepEqual(hooks.subtitleTimingSnapshot().state.phase, phase, "no timing change");
  assert.equal(state.toasts.length, toasts, "no toast");
  assert.equal(state.notices.length, notices, "no notice");
  assert.deepEqual(oldCues.map((cue) => [cue.startTime, cue.endTime, cue.writes]), retired, "the retired track is untouched");
  assert.equal(hooks.subtitleTimingAction({ type: "step", deltaSeconds: 0.1 }), false, "no subtitle showing: nothing to time");
  player.close();
});

test("a track the browser owns is never changed, and closing the player drops pending work", async () => {
  serve("https://subs.test/e/fr.srt", FILE_CUES);
  await player.play("https://media.test/e.mp4", "E", {
    subtitles: Promise.resolve([{ id: "fr", lang: "fr", label: "FR", url: "https://subs.test/e/fr.srt" }]),
  });
  const { ctx, video } = state.controls.at(-1);
  await waitFor(() => video.children[0]?.track.mode === "showing", "the add-on file shows");
  const appCues = await browserLoads(video.children[0]);
  const appLoaded = timesOf(appCues);
  const builtin = new FakeTextTrack("subtitles", "en");
  builtin.cues = [new FakeCue(1, 2, "In-band"), new FakeCue(3.5, 4.25, "Caption")];
  video.builtins.push(builtin);

  hooks.subtitleTimingAction({ type: "step", deltaSeconds: 0.5 });
  hooks.flushSubtitleTiming();
  ctx.onSelectSubtitle(builtin);
  assert.equal(builtin.mode, "showing");
  assert.equal(hooks.subtitleTimingAction({ type: "step", deltaSeconds: 0.5 }), false, "a browser track has no hand timing here");
  hooks.subtitleTimingAction({ type: "chooseRatio", ratioId: "r25_24" });
  hooks.flushSubtitleTiming();
  assert.deepEqual(builtin.cues.map((cue) => [cue.startTime, cue.endTime, cue.writes]), [[1, 2, 0], [3.5, 4.25, 0]], "never changed");
  assert.equal(hooks.subtitleTimingSnapshot().active, null);

  ctx.onSelectSubtitle(video.children[0].track);
  assert.equal(status(), TIMING_COPY.ST_ORIGINAL_PLAYER, "picking the file again with nothing saved starts from its own timing");
  assertExactTimes(appCues, appLoaded, "the file shows its own times again");
  hooks.subtitleTimingAction({ type: "step", deltaSeconds: 0.2 });
  player.close();
  hooks.flushSubtitleTiming();
  await new Promise((done) => setTimeout(done, 300));
  assertExactTimes(appCues, appLoaded, "the step pending at close never lands");
  assert.deepEqual(builtin.cues.map((cue) => cue.writes), [0, 0]);
  assert.equal(hooks.subtitleTimingAction({ type: "step", deltaSeconds: 0.1 }), false, "a closed player takes no timing");
});

test("a saved timing restores on the next play of the same title, under a key that holds no subtitle address", async () => {
  const url = "https://subs.test/f/fr.srt?token=private-value";
  serve(url, FILE_CUES);
  const subtitles = () => Promise.resolve([{ id: "fr", lang: "fr", label: "FR", url }]);
  const item = { id: "tt0000006", type: "movie", name: "F" };
  await player.play("https://media.test/f.mp4", "F", { item, subtitles: subtitles() });
  let video = state.controls.at(-1).video;
  await waitFor(() => video.children[0]?.track.mode === "showing", "the file shows");
  await browserLoads(video.children[0]);
  hooks.subtitleTimingAction({ type: "step", deltaSeconds: 0.7 });
  player.close();

  const saved = [...values.entries()].filter(([key]) => key === SUBTITLE_TIMING_STORE_KEY || key.startsWith(SUBTITLE_TIMING_STORE_KEY + "."));
  assert.equal(saved.length, 1, "one saved timing");
  const [, stored] = saved[0];
  assert.doesNotMatch(stored, /subs\.test|private-value|https?:/, "the subtitle address is never stored");
  assert.match(stored, /addon:[0-9a-f]{64}/, "the add-on file is keyed by a hash of its address");

  await player.play("https://media.test/f.mp4", "F", { item, subtitles: subtitles() });
  video = state.controls.at(-1).video;
  await waitFor(() => video.children[0]?.track.mode === "showing", "the file shows again");
  assert.equal(status(), fill("ST_HAND", "+0.7"), "the saved timing is restored on mount");
  const cues = await browserLoads(video.children[0]);
  assertExactTimes(cues, shifted(FILE_CUES.map(([start, end]) => [start, end]), 700));
  player.close();

  await player.play("https://media.test/g.mp4", "G", { item: { ...item, id: "tt0000007" }, subtitles: subtitles() });
  video = state.controls.at(-1).video;
  await waitFor(() => video.children[0]?.track.mode === "showing", "the same file on another title");
  assert.equal(status(), TIMING_COPY.ST_ORIGINAL_PLAYER, "another title has no saved timing for the file");
  player.close();
});

test("private playback keeps hand timing out of a previous subtitle preset, including a source retry", async t => {
  t.after(() => player.close());
  const url = "https://subs.test/private/fr.srt";
  serve(url, FILE_CUES);
  const hints = () => ({ item: { id: "tt9999998", type: "movie", name: "Film" },
    subtitles: Promise.resolve([{ id: "fr", lang: "fr", label: "FR", url }]) });
  const current = () => state.controls.at(-1).video;
  const loaded = () => waitFor(() => current().children[0]?.track.mode === "showing", "the fixture file shows");
  const files = ["https://media.test/one.mp4", "https://media.test/two.mp4"];
  await player.play(files[0], "Film", hints());
  await loaded();
  assert.equal(hooks.subtitleTimingAction({ type: "step", deltaSeconds: 0.5 }), true);
  player.close();
  const before = [...values];
  await player.play(files[0], "Film", { ...hints(), privatePlayback: true, fallbacks: files });
  await loaded();
  assert.equal(hooks.subtitleTimingAction({ type: "step", deltaSeconds: 0.3 }), true);
  const temporary = status();
  current().dispatchEvent(new Event("error"));
  await loaded();
  assert.equal(status(), temporary);
  assert.equal(hooks.subtitleTimingAction({ type: "backToAutomatic" }), true);
  player.close();
  assert.deepEqual([...values], before);
  await player.play(files[0], "Film", hints());
  await loaded();
  assert.equal(status(), fill("ST_HAND", "+0.5"));
});

// A viewer's own subtitle file (design S6, task W6): it is added through the controls, shown at once, timed
// like any app file, carried by the play session across a source fallback, and dropped when the title ends.

/** A picked or dropped file: a name, a declared size, and bytes counted each time they are read. */
function ownFile(name, content, { size, gate } = {}) {
  const bytes = typeof content === "string" ? new TextEncoder().encode(content) : content;
  return {
    name,
    size: size ?? bytes.byteLength,
    reads: 0,
    async arrayBuffer() {
      this.reads += 1;
      if (gate) await gate;
      return bytes.slice().buffer;
    },
  };
}
const OWN_CUES = [[2_000, 3_000, "Mine one"], [9_500, 11_000, "Mine two"]];
const settle = () => new Promise((done) => setTimeout(done, 20));

test("the picker describes each source and removes only the viewer file from this play", async () => {
  const url = "https://subs.test/picker/fr.srt";
  serve(url, FILE_CUES);
  const fallbacks = ["https://media.test/picker-one.mp4", "https://media.test/picker-two.mp4"];
  await player.play(fallbacks[0], "Picker", { fallbacks,
    subtitles: Promise.resolve([{ id: "fr", lang: "fr", label: "FR", url, sourceNumber: 2 }]) });
  const { ctx, video } = state.controls.at(-1);
  await waitFor(() => video.trackLabelled("FR"), "the available add-on file attaches");
  const external = video.trackLabelled("FR").track;
  const embedded = new FakeTextTrack("forced", "fr");
  video.builtins.push(embedded);
  const earlier = deferred();
  const pending = ctx.onSubtitleFile(ownFile("overlap.srt", srt(OWN_CUES), { gate: earlier.promise }));
  const gate = deferred();
  ctx.onSubtitleFile(ownFile("late.srt", srt(OWN_CUES), { gate: gate.promise }));
  ctx.onSelectSubtitle(null);
  gate.resolve();
  await waitFor(() => video.trackLabelled("late.srt"), "the file remains selectable after Off");
  const own = video.trackLabelled("late.srt");
  const { tracks, matches } = ctx.subtitleMenu();
  assert.deepEqual(tracks, [embedded, external, own.track]);
  assert.equal(tracks.some(t => t.mode === "showing"), false, "the newer Off choice wins");
  assert.equal(matches.get(embedded).origin, "Embedded");
  assert.equal(matches.get(embedded).forced, true);
  assert.equal(matches.get(external).origin, "Add-on 2");
  assert.equal(matches.get(own.track).origin, "Your file");
  assert.equal(matches.get(own.track).endSeconds, 11);
  assert.equal(ctx.onRemoveSubtitle(embedded), false);
  assert.equal(ctx.onRemoveSubtitle(external), false);
  ctx.onSelectSubtitle(own.track);
  video.currentTime = 19;
  assert.equal(ctx.onRemoveSubtitle(own.track), true);
  assert.equal(ctx.onRemoveSubtitle(own.track), false);
  earlier.resolve();
  await pending;
  assert.equal(video.trackLabelled("overlap.srt"), undefined, "an older read cannot resurrect the removed file");
  assert.equal(resolveObjectURL(own.src), undefined);
  assert.equal(video.currentTime, 19);
  assert.deepEqual(ctx.subtitleMenu().tracks, [embedded, external]);
  ctx.onTryNextSource();
  const retry = state.controls.at(-1);
  await waitFor(() => retry.video.trackLabelled("FR"), "the provider file remains available on retry");
  assert.equal(retry.video.trackLabelled("late.srt"), undefined);
  assert.equal(retry.video.trackLabelled("FR").track.mode, "disabled", "Off survives retry");
  retry.ctx.onSelectSubtitle(retry.video.trackLabelled("FR").track);
  assert.equal(retry.video.trackLabelled("FR").track.mode, "showing");
  player.close();
});

test("an old picker cannot remove the current viewer's file, and removing an inactive file leaves the choice alone", async t => {
  let current = true;
  const { registerCwSyncPusher } = await import("./store.ts");
  registerCwSyncPusher(null, () => () => current);
  t.after(() => { player.close(); registerCwSyncPusher(null); });
  const fallbacks = ["https://media.test/local-one.mp4", "https://media.test/local-two.mp4"];
  await player.play(fallbacks[0], "Viewer", { fallbacks, item: { id: "tt0000142", type: "movie", name: "Viewer" } });
  const first = state.controls.at(-1);
  first.ctx.onSubtitleFile(ownFile("first.srt", srt(OWN_CUES)));
  await waitFor(() => first.video.trackLabelled("first.srt"), "first file");
  first.ctx.onSubtitleFile(ownFile("second.srt", srt(FILE_CUES)));
  await waitFor(() => first.video.trackLabelled("second.srt"), "second file");
  first.ctx.onTryNextSource();
  const retry = state.controls.at(-1);
  const [a, b] = retry.video.textTracks;
  assert.equal(first.ctx.onRemoveSubtitle(first.video.textTracks[0]), false);
  assert.equal(first.ctx.onRemoveSubtitle(a), false);
  assert.equal(retry.ctx.onRemoveSubtitle(a), true);
  assert.equal(b.mode, "showing");
  const { timing, onTimingAction } = retry.ctx; // Controls captured while this viewer still owns the play.
  const step = { type: "step", deltaSeconds: 0.5 };
  assert.equal(timing().active.track, b);
  const before = [...values];
  assert.equal(onTimingAction(step), true);
  hooks.flushSubtitleTiming();
  const saved = [...values];
  assert.notDeepEqual(saved, before, "the open controls can save a real hand timing");
  const snapshot = timing();
  current = false;
  assert.deepEqual(retry.ctx.subtitleMenu().tracks, []);
  assert.equal(retry.ctx.onRemoveSubtitle(b), false);
  assert.equal(timing(), null);
  for (const action of [step, { type: "useOriginal" }, { type: "backToAutomatic" }]) {
    assert.equal(onTimingAction(action), false);
    assert.deepEqual([...values], saved, "no stale save or forget");
    assert.equal(hooks.subtitleTimingSnapshot().state, snapshot.state);
  }
  assert.equal(b.mode, "showing");
});

test("an explicit match among identical add-on URLs keeps its listing identity across retry", async () => {
  const url = "https://subs.test/picker/shared.srt";
  serve(url, FILE_CUES);
  const fallbacks = ["https://media.test/shared-one.mp4", "https://media.test/shared-two.mp4"];
  await player.play(fallbacks[0], "Same", { fallbacks,
    subtitles: Promise.resolve([1, 2].map(sourceNumber => ({ id: "same", lang: "fr", label: "FR", url, sourceNumber }))) });
  const first = state.controls.at(-1);
  await waitFor(() => first.video.children.length === 2, "both files attach");
  first.ctx.onSelectSubtitle(first.video.children[1].track);
  first.ctx.onTryNextSource();
  const retry = state.controls.at(-1);
  await waitFor(() => retry.video.children.length === 2, "both files return");
  assert.deepEqual(retry.video.textTracks.map(t => t.mode), ["disabled", "showing"]);
  player.close();
});

test("an own file shows at once, takes timing, survives a source fallback, and is gone when the title ends", async () => {
  serve("https://subs.test/i/fr.srt", FILE_CUES);
  const subtitles = () => Promise.resolve([{ id: "fr", lang: "fr", label: "FR", url: "https://subs.test/i/fr.srt" }]);
  await player.play("https://media.test/i-one.mp4", "I", {
    fallbacks: ["https://media.test/i-one.mp4", "https://media.test/i-two.mp4"],
    subtitles: subtitles(),
  });
  const first = state.controls.at(-1);
  await waitFor(() => first.video.trackLabelled("FR")?.track.mode === "showing", "the add-on file shows");
  const toasts = state.toasts.length;
  const notices = state.notices.length;
  first.ctx.onSubtitleFile(ownFile("Movie.en.srt", srt(OWN_CUES)));
  await waitFor(() => first.video.trackLabelled("Movie.en.srt")?.track.mode === "showing", "the own file attaches and shows");
  assert.equal(first.video.trackLabelled("FR").track.mode, "disabled", "it replaces the add-on file on screen");
  assert.deepEqual(state.notices.slice(notices), [TIMING_COPY.N_FILE_ADDED], "said in the timing notice slot");
  assert.equal(state.toasts.length, toasts, "never the stacking toast");
  const snapshot = hooks.subtitleTimingSnapshot();
  assert.match(snapshot.active.key, /^file:[0-9a-f]{64}$/, "keyed by the hash of its bytes");
  assert.deepEqual(snapshot.active.cues.map((cue) => cue.text), ["Mine one", "Mine two"], "its lines are kept for the tools");
  assert.equal(snapshot.state.subtitle.kind, "file", "the machine knows it is an own file");
  const { pickedSubtitle } = await import("./subtitleFile.ts");
  assert.equal(pickedSubtitle(snapshot.active.own)?.format, "SRT", "the exact local read is retained with this track");
  assert.equal(snapshot.active.own.cues, snapshot.active.cues);
  assert.equal(status(), TIMING_COPY.ST_ORIGINAL_PLAYER);
  const ownElement = first.video.trackLabelled("Movie.en.srt");
  const oldCues = await browserLoads(ownElement);
  const loaded = timesOf(oldCues);
  assert.deepEqual(loaded, OWN_CUES.map(([start, end]) => [start, end]));
  hooks.subtitleTimingAction({ type: "step", deltaSeconds: 0.5 });
  hooks.flushSubtitleTiming();
  assertExactTimes(oldCues, shifted(loaded, 500), "a step moves the own file's cues in place");
  const retired = oldCues.map((cue) => [cue.startTime, cue.endTime, cue.writes]);

  first.ctx.onTryNextSource();
  const current = state.controls.at(-1);
  const restored = current.video.trackLabelled("Movie.en.srt");
  assert.ok(restored, "the own file is attached to the new source from memory, with no fetch");
  assert.equal(restored.track.mode, "showing", "and shown again");
  await waitFor(() => current.video.trackLabelled("FR"), "the add-on file attaches to the new source");
  await settle();
  assert.equal(current.video.trackLabelled("FR").track.mode, "disabled", "the language policy does not replace the own file");
  assert.equal(current.video.children.at(-1), restored, "add-on files are listed before own files");
  assert.equal(status(), fill("ST_HAND", "+0.5"), "its hand timing is carried by the play session");
  const cues = await browserLoads(restored);
  assertExactTimes(cues, shifted(loaded, 500), "the new track shows the same timing once its cues load");
  ownElement.dispatchEvent(new Event("load"));
  assert.deepEqual(oldCues.map((cue) => [cue.startTime, cue.endTime, cue.writes]), retired, "the retired track is never written again");
  assert.equal(restored.srcWrites, 1);

  await player.play("https://media.test/j.mp4", "J", { subtitles: subtitles() });
  const next = state.controls.at(-1);
  await waitFor(() => next.video.trackLabelled("FR")?.track.mode === "showing", "the next title shows its own add-on file");
  await settle();
  assert.equal(next.video.trackLabelled("Movie.en.srt"), undefined, "the own file does not follow to the next title");
  assert.equal(next.video.children.length, 1);
  assert.equal(status(), TIMING_COPY.ST_ORIGINAL_PLAYER);
  player.close();
});

test("a file too big or not a subtitle adds nothing and says why; a read that ends after the title is dropped", async () => {
  await player.play("https://media.test/k-one.mp4", "K", { fallbacks: ["https://media.test/k-one.mp4", "https://media.test/k-two.mp4"] });
  const first = state.controls.at(-1);
  const toasts = state.toasts.length;
  const notices = state.notices.length;
  const big = ownFile("big.srt", srt(OWN_CUES), { size: VIEWER_FILE_MAX_BYTES + 1 });
  first.ctx.onSubtitleFile(big);
  await waitFor(() => state.notices.length === notices + 1, "a too big file is answered");
  assert.equal(state.notices.at(-1), TIMING_COPY.N_FILE_TOO_BIG);
  assert.equal(big.reads, 0, "it is refused before it is read");
  for (const refused of [
    ownFile("subs.zip", new Uint8Array([0x50, 0x4b, 0x03, 0x04, 0x00, 0x00, 0x08, 0x00, 0x31, 0x0a])),
    ownFile("page.srt", "<!doctype html><title>Not found</title>"),
  ]) {
    const before = state.notices.length;
    first.ctx.onSubtitleFile(refused);
    await waitFor(() => state.notices.length === before + 1, `${refused.name} is answered`);
    assert.equal(state.notices.at(-1), TIMING_COPY.N_FILE_UNREADABLE, refused.name);
  }
  assert.equal(state.toasts.length, toasts, "refusals are timing notices, never toasts");
  assert.equal(first.video.children.length, 0, "nothing is attached");
  assert.equal(hooks.subtitleTimingSnapshot().active, null);
  assert.equal(status(), TIMING_COPY.ST_ORIGINAL);

  // A read that ends after a source fallback still belongs to this title: it joins the new source.
  const acrossFallback = deferred();
  first.ctx.onSubtitleFile(ownFile("slow.srt", srt(OWN_CUES), { gate: acrossFallback.promise }));
  first.ctx.onTryNextSource();
  const current = state.controls.at(-1);
  acrossFallback.resolve();
  await waitFor(() => current.video.trackLabelled("slow.srt")?.track.mode === "showing", "the file joins the current source");
  assert.equal(first.video.children.length, 0, "nothing reaches the retired source");

  // A read that ends after the title ended is dropped: no track, no notice, no timing.
  const afterTitle = deferred();
  current.ctx.onSubtitleFile(ownFile("late.srt", srt(OWN_CUES), { gate: afterTitle.promise }));
  await player.play("https://media.test/m.mp4", "M", {});
  const next = state.controls.at(-1);
  const toastsBefore = state.toasts.length;
  const noticesBefore = state.notices.length;
  afterTitle.resolve();
  await settle();
  assert.equal(next.video.children.length, 0, "the late file is not attached to the next title");
  assert.equal(current.video.trackLabelled("late.srt"), undefined);
  assert.equal(state.toasts.length, toastsBefore, "no toast");
  assert.equal(state.notices.length, noticesBefore, "no notice");
  assert.equal(hooks.subtitleTimingSnapshot().active, null);
  player.close();
});

test("the same file again shows its one track, and the same bytes restore their saved timing on a later play", async () => {
  const item = { id: "tt0000011", type: "movie", name: "L" };
  await player.play("https://media.test/l.mp4", "L", { item });
  let { ctx, video } = state.controls.at(-1);
  ctx.onSubtitleFile(ownFile("Private Name.srt", srt(OWN_CUES)));
  await waitFor(() => video.children[0]?.track.mode === "showing", "the file shows");
  hooks.subtitleTimingAction({ type: "step", deltaSeconds: -0.3 });
  ctx.onSelectSubtitle(null);
  assert.equal(status(), TIMING_COPY.ST_ORIGINAL, "subtitles off");
  const notices = state.notices.length;
  ctx.onSubtitleFile(ownFile("Private Name.srt", srt(OWN_CUES)));
  await waitFor(() => video.children[0].track.mode === "showing", "adding it again shows the track already attached");
  assert.equal(video.children.length, 1, "no second track");
  assert.deepEqual(state.notices.slice(notices), [TIMING_COPY.N_FILE_ADDED]);
  assert.equal(status(), fill("ST_HAND", "-0.3"), "its saved timing comes back with it");
  player.close();

  const saved = [...values.entries()].filter(([key]) => key === SUBTITLE_TIMING_STORE_KEY || key.startsWith(SUBTITLE_TIMING_STORE_KEY + "."));
  const stored = saved.map(([, value]) => value).join("\n");
  assert.match(stored, /file:[0-9a-f]{64}/, "the own file is saved under the hash of its bytes");
  assert.doesNotMatch(stored, /Private|Name\.srt|Mine one/, "never its name or its text");

  await player.play("https://media.test/l.mp4", "L", { item });
  ({ ctx, video } = state.controls.at(-1));
  ctx.onSubtitleFile(ownFile("renamed copy.srt", srt(OWN_CUES)));
  await waitFor(() => video.children[0]?.track.mode === "showing", "the same bytes under another name show");
  assert.equal(status(), fill("ST_HAND", "-0.3"), "and restore the saved timing");
  const cues = await browserLoads(video.children[0]);
  assertExactTimes(cues, shifted(OWN_CUES.map(([start, end]) => [start, end]), -300));
  player.close();
});

test("a title keeps at most eight own files; one more is refused with the limit notice, a known one still shows", async () => {
  await player.play("https://media.test/n.mp4", "N", {});
  const { ctx, video } = state.controls.at(-1);
  const file = (n, gate) => ownFile(`own-${n}.srt`, srt([[1_000 + n, 2_000 + n, `Line ${n}`]]), { gate });
  for (let n = 0; n < 8; n += 1) {
    const held = deferred();
    const before = state.notices.length;
    ctx.onSubtitleFile(file(n, held.promise));
    await new Promise((done) => setImmediate(done));
    assert.equal(video.children.length, n, "a pending read has not attached a track");
    assert.equal(state.notices.length, before, "a pending read has not been answered");
    held.resolve();
    await waitFor(() => video.trackLabelled(`own-${n}.srt`)?.track.mode === "showing", `file ${n} shows`);
    assert.deepEqual(state.notices.slice(before), [TIMING_COPY.N_FILE_ADDED]);
  }
  const notices = state.notices.length;
  ctx.onSubtitleFile(file(8));
  await waitFor(() => state.notices.length === notices + 1, "the ninth file is answered");
  assert.equal(state.notices.at(-1), TIMING_COPY.N_SUB_LIMIT);
  assert.equal(video.children.length, 8, "nothing more is attached");
  assert.equal(video.trackLabelled("own-7.srt").track.mode, "showing", "the subtitle on screen stays");
  ctx.onSubtitleFile(file(2));
  await waitFor(() => video.trackLabelled("own-2.srt").track.mode === "showing", "a file already kept is shown again");
  assert.equal(state.notices.at(-1), TIMING_COPY.N_FILE_ADDED);
  assert.equal(video.children.length, 8);
  player.close();
});

test("a notice from the timing machine goes to the timing notice slot, never the stacking toast", async () => {
  serve("https://subs.test/p/fr.srt", FILE_CUES);
  await player.play("https://media.test/p.mp4", "P", {
    subtitles: Promise.resolve([{ id: "fr", lang: "fr", label: "FR", url: "https://subs.test/p/fr.srt" }]),
  });
  const video = state.controls.at(-1).video;
  await waitFor(() => video.children[0]?.track.mode === "showing", "the add-on file shows");
  const toasts = state.toasts.length;
  const notices = state.notices.length;
  assert.equal(hooks.subtitleTimingAction({ type: "toolDelta", tool: "line", deltaSeconds: 0.8 }), true);
  assert.equal(hooks.subtitleTimingAction({ type: "toolRefused", reason: "N_TAPS_APART" }), true);
  assert.deepEqual(state.notices.slice(notices), [fill("N_HAND", "+0.8"), TIMING_COPY.N_TAPS_APART]);
  assert.equal(state.toasts.length, toasts, "no toast");
  player.close();
});

// The "Automatic subtitle timing" setting (design S1, task W7). The web player never checks timing itself, so
// the setting only decides what the Timing group says: with it off, the status line says automatic timing is
// off and the back row is "Remove my timing". Hand tools work either way. It is read when a title starts.
test("with automatic subtitle timing off the Timing group says so and offers to remove a hand timing; it is read when a title starts", async () => {
  const { updateSettings } = await import("./settings.ts");
  const { timingGroupView } = await import("./playerTiming.ts");
  const rows = () => timingGroupView(hooks.subtitleTimingSnapshot(), true).rows.map((row) => row.value);
  const subtitles = (url) => Promise.resolve([{ id: "fr", lang: "fr", label: "FR", url }]);
  serve("https://subs.test/o/fr.srt", FILE_CUES);
  updateSettings({ subtitleAutoTiming: false });
  try {
    await player.play("https://media.test/o.mp4", "O", { subtitles: subtitles("https://subs.test/o/fr.srt") });
    let video = state.controls.at(-1).video;
    await waitFor(() => video.children[0]?.track.mode === "showing", "the add-on file shows");
    const cues = await browserLoads(video.children[0]);
    const toasts = state.toasts.length;
    const notices = state.notices.length;
    assert.equal(status(), TIMING_COPY.ST_ORIGINAL_OFF, "the status line says automatic timing is off");
    assert.equal(cues.reduce((sum, cue) => sum + cue.writes, 0), 0, "nothing automatic touches the file");

    hooks.subtitleTimingAction({ type: "step", deltaSeconds: 0.4 });
    assert.equal(status(), fill("ST_HAND", "+0.4"), "the hand tools still work with the setting off");
    assert.equal(rows()[0], "R_REMOVE_HAND");
    assert.equal(rows().includes("R_BACK_AUTO"), false, "no offer of automatic timing the viewer turned off");
    assert.equal(hooks.subtitleTimingAction({ type: "backToAutomatic" }), true);
    assert.equal(status(), TIMING_COPY.ST_ORIGINAL_OFF, "removing the hand timing goes back to the file's own timing");
    assert.deepEqual(state.toasts.slice(toasts), [], "no toast");
    assert.deepEqual(state.notices.slice(notices), [], "and claims nothing about automatic timing");
    player.close();

    updateSettings({ subtitleAutoTiming: true });
    await player.play("https://media.test/o.mp4", "O", { subtitles: subtitles("https://subs.test/o/fr.srt") });
    video = state.controls.at(-1).video;
    await waitFor(() => video.children[0]?.track.mode === "showing", "the file shows on the next title");
    assert.equal(status(), TIMING_COPY.ST_ORIGINAL_PLAYER, "turned back on, the next title says this player cannot check");
    hooks.subtitleTimingAction({ type: "step", deltaSeconds: 0.4 });
    assert.equal(rows()[0], "R_BACK_AUTO");
    player.close();
  } finally {
    updateSettings({ subtitleAutoTiming: true });
  }
});

test("backup subtitles, a manual language outside the filter and Off survive source replacement", async () => {
  const { updateSettings } = await import("./settings.ts");
  const files = ["en", "it", "de", "es"].map(lang => ({ lang, url: "https://subs.test/backup/" + lang }));
  for (const file of files) serve(file.url, FILE_CUES);
  const fallbacks = ["a", "b", "c"].map(name => "https://media.test/backup/" + name);
  updateSettings({ subtitleLang: "fr", subtitleFallbackLang: "es", subtitlesMode: "always", subOnlyPreferred: false });
  try {
    await player.play(fallbacks[0], "Choice", { fallbacks, subtitles: Promise.resolve(files) });
    const first = state.controls.at(-1);
    await waitFor(() => first.video.children.length === 4, "all four subtitles attach");
    assert.equal(first.video.trackLabelled("ES").track.mode, "showing");
    assert.match(first.ctx.subtitleMenu().reason, /backup/i);
    first.ctx.onSelectSubtitle(first.video.trackLabelled("DE").track);
    updateSettings({ subOnlyPreferred: true });
    assert.deepEqual(first.ctx.subtitleMenu().tracks.map(t => t.language), ["de", "es"]);
    first.ctx.onTryNextSource();
    const second = state.controls.at(-1);
    await waitFor(() => second.video.children.length === 2, "keep the selected file beside the backup");
    assert.equal(second.video.trackLabelled("DE").track.mode, "showing");
    assert.match(second.ctx.subtitleMenu().reason, /your choice/i);
    const lateDefault = Object.assign(new FakeTextTrack("captions", "fr"), { mode: "showing" });
    second.video.builtins.push(lateDefault);
    second.video.trackLabelled("DE").track.mode = "disabled";
    second.video.dispatchEvent(new Event("loadedmetadata"));
    assert.equal(second.video.trackLabelled("DE").track.mode, "showing", "a late browser default cannot replace the restored file");
    assert.equal(lateDefault.mode, "disabled");
    assert.match(second.ctx.subtitleMenu().reason, /your choice/i);
    second.ctx.onSelectSubtitle(null);
    second.ctx.onTryNextSource();
    const third = state.controls.at(-1);
    await waitFor(() => third.video.children.length === 1, "only the backup remains after Off");
    assert.equal(third.video.children[0].track.mode, "disabled");
    assert.match(third.ctx.subtitleMenu().reason, /off/i);
  } finally {
    player.close();
    updateSettings({ subtitleLang: "fr", subtitleFallbackLang: "", subOnlyPreferred: false });
  }
});

test("forced and unknown browser captions stay accessible, and a manual caption follows the same play by language and label", async () => {
  const { updateSettings } = await import("./settings.ts");
  updateSettings({ subtitleLang: "fr", subtitleFallbackLang: "es", subOnlyPreferred: true, subtitlesMode: "forced" });
  const caption = (language, label) => Object.assign(new FakeTextTrack("captions", language), { label });
  const fallbacks = ["a", "b"].map(name => "https://media.test/forced/" + name);
  try {
    await player.play(fallbacks[0], "Forced", { fallbacks });
    const first = state.controls.at(-1);
    first.video.builtins.push(caption("es", "ES"), caption("it", "IT forced"), caption("", "Unknown"), caption("fr", "FR"));
    first.video.dispatchEvent(new Event("loadedmetadata"));
    assert.equal(first.video.builtins[1].mode, "showing");
    assert.match(first.ctx.subtitleMenu().reason, /forced/i);
    assert.equal(first.ctx.subtitleMenu().tracks.length, 4);
    first.ctx.onSelectSubtitle(first.video.builtins[0]);
    first.ctx.onTryNextSource();
    const second = state.controls.at(-1);
    second.video.builtins.push(caption("es", "Commentary"), caption("fr", "FR forced"), caption("es", "ES"));
    second.video.dispatchEvent(new Event("loadedmetadata"));
    assert.deepEqual(second.video.builtins.map(t => t.mode), ["disabled", "disabled", "showing"]);
    second.ctx.onSelectSubtitle(null);
    second.video.dispatchEvent(new Event("loadedmetadata"));
    assert.ok(second.video.builtins.every(t => t.mode === "disabled"));
  } finally {
    player.close();
    updateSettings({ subtitlesMode: "always", subtitleFallbackLang: "", subOnlyPreferred: false });
  }
});

test("no language match leaves browser defaults alone, including an existing forced track", async () => {
  const { updateSettings } = await import("./settings.ts");
  updateSettings({ subtitlesMode: "always", subtitleLang: "", subtitleFallbackLang: "fr" });
  try {
    await player.play("https://media.test/defaults", "Defaults");
    const { video, ctx } = state.controls.at(-1);
    const full = new FakeTextTrack("subtitles", "fr");
    const forced = Object.assign(new FakeTextTrack("captions", "it"), { label: "IT forced", mode: "showing" });
    video.builtins.push(full, forced);
    video.dispatchEvent(new Event("loadedmetadata"));
    assert.deepEqual(video.textTracks.map(t => t.mode), ["disabled", "showing"]);
    assert.match(ctx.subtitleMenu().reason, /browser|forced/i);
    forced.mode = "disabled";
    video.dispatchEvent(new Event("loadedmetadata"));
    assert.deepEqual(video.textTracks.map(t => t.mode), ["disabled", "disabled"]);
  } finally { player.close(); updateSettings({ subtitleLang: "fr", subtitleFallbackLang: "" }); }
});

test("a file read that outlives its viewer cannot attach, announce or carry to a fallback", async () => {
  let current = true;
  const gate = deferred(), count = state.notices.length;
  const fallbacks = ["https://media.test/file/one", "https://media.test/file/two"];
  try {
    await player.play(fallbacks[0], "Ownership", { fallbacks, continuity: { current: () => current, minimumHeight: null } });
    const { ctx, video } = state.controls.at(-1);
    const file = ownFile("Late.srt", srt(OWN_CUES), { gate: gate.promise });
    ctx.onSubtitleFile(file);
    assert.equal(file.reads, 1);
    current = false;
    gate.resolve();
    await settle();
    assert.equal(video.children.length, 0);
    assert.equal(state.notices.length, count);
  } finally { player.close(); }
});

// Build ZIP32 fixtures with an independent compressor and CRC, without reading or writing a file.
const { deflateRawSync, crc32 } = await import("node:zlib");
function subtitleZip(entries) {
  const body = [], directory = [];
  let offset = 0;
  for (const [path, text = srt(FILE_CUES), options = {}] of entries) {
    const name = Buffer.from(path), plain = Buffer.from(text);
    const method = options.method ?? 8;
    const data = method === 8 ? deflateRawSync(plain) : plain;
    const header = Buffer.alloc(30), record = Buffer.alloc(46);
    header.writeUInt32LE(0x04034b50);
    header.writeUInt16LE(20, 4);
    header.writeUInt16LE(options.flags ?? 0x800, 6);
    header.writeUInt16LE(method, 8);
    header.writeUInt32LE(options.crc ?? crc32(plain), 14);
    header.writeUInt32LE(data.length, 18);
    header.writeUInt32LE(options.size ?? plain.length, 22);
    header.writeUInt16LE(name.length, 26);
    record.writeUInt32LE(0x02014b50);
    header.copy(record, 6, 4);
    record.writeUInt32LE(options.attributes ?? 0, 38);
    record.writeUInt32LE(offset, 42);
    body.push(header, name, data);
    directory.push(record, name);
    offset += header.length + name.length + data.length;
  }
  const end = Buffer.alloc(22), central = Buffer.concat(directory);
  end.writeUInt32LE(0x06054b50);
  end.writeUInt16LE(entries.length, 8);
  end.writeUInt16LE(entries.length, 10);
  end.writeUInt32LE(central.length, 12);
  end.writeUInt32LE(offset, 16);
  return Buffer.concat([...body, central, end]);
}

const zipSub = { id: "pack", lang: "fre", label: "French", url: "https://subs.test/pack.bin" };
const seriesSub = { subtitleEpisode: { season: 1, episode: 2 }, subtitles: Promise.resolve([zipSub]) };
const zipVideo = async (bytes, options = {}) => {
  const video = new FakeVideo();
  routes.set(zipSub.url, () => new Response(bytes));
  await hooks.addSubtitleTracks(video, [zipSub], undefined, undefined, undefined, undefined, undefined, undefined, options.subtitleEpisode);
  return video;
};

test("ZIP chooses only the exact episode and language from the contents, including mixed scripts", async () => {
  const bytes = subtitleZip([
    ["Show.S01E12.fr.srt"], ["Show.S02E02.fr.srt"], ["Show.S01E02.en.srt"],
    ["Show.S01E02/Show.S01E12.fr.srt"], ["Show.S01E02E03.fr.srt"], ["Show.S01E02-E03.fr.srt"],
    ["Show.S01E02.S01E12.fr.srt"], ["Show.1x12.fr.srt"], ["Show.Season 1 Episode 12.fr.srt"],
    ["Season 1/Show.S01E02.fr.srt", srt([[1_000, 2_000, "Merci 世界 مرحبا"]])],
  ]);
  const video = await zipVideo(bytes, seriesSub);
  assert.deepEqual(video.textTracks.map(t => t.mode), ["showing"]);
  assert.equal((await browserLoads(video.children[0]))[0].text, "Merci 世界 مرحبا\n");
  assert.equal((await zipVideo(subtitleZip([["Film.fre.srt", undefined, { method: 0 }]]))).textTracks[0]?.mode, "showing");
});

test("ZIP choices require a menu selection, keep their own timing and restore the same member on retry", async () => {
  const names = ["Show.S01E02.A.fr.srt", "Show.S01E02.B.fr.srt"];
  routes.set(zipSub.url, () => new Response(subtitleZip(names.map(name => [name]))));
  const fallbacks = ["https://media.test/first.mp4", "https://media.test/second.mp4"];
  try {
    await player.play(fallbacks[0], "Two", { ...seriesSub, fallbacks });
    const first = state.controls.at(-1);
    await waitFor(() => first.refreshes > 0, "archive response settled");
    const menu = first.ctx.subtitleMenu();
    assert.deepEqual(menu.tracks.map(t => t.label), names);
    assert.ok(menu.tracks.every(t => menu.matches.get(t).origin === "Add-on · ZIP" && !menu.matches.get(t).local));
    assert.match(menu.reason, /choose/i);
    assert.deepEqual(menu.tracks.map(t => t.mode), ["disabled", "disabled"]);
    first.ctx.onSelectSubtitle(menu.tracks[1]);
    const cues = await browserLoads(first.video.children[1]);
    hooks.subtitleTimingAction({ type: "step", deltaSeconds: 1.5 });
    hooks.flushSubtitleTiming();
    assert.equal(cues[0].startTime, 2.5);
    first.ctx.onTryNextSource();
    const second = state.controls.at(-1);
    await waitFor(() => second.video.children.length === 2, "archive attaches again");
    assert.deepEqual(second.video.textTracks.map(t => t.mode), ["disabled", "showing"]);
    assert.equal((await browserLoads(second.video.children[1]))[0].startTime, 2.5);
    second.ctx.onSelectSubtitle(second.video.children[0].track);
    assert.equal((await browserLoads(second.video.children[0]))[0].startTime, 1);
    second.ctx.onSelectSubtitle(null);
    second.video.dispatchEvent(new Event("loadedmetadata"));
    assert.deepEqual(second.video.textTracks.map(t => t.mode), ["disabled", "disabled"]);
  } finally { player.close(); }
});

test("ZIP never guesses a missing language or episode, or admits an explicit mismatch", async () => {
  for (const name of ["Show.S01E02.srt", "Unknown.fr.srt", "FR.Show.S01E02.srt"]) {
    const video = await zipVideo(subtitleZip([[name]]), seriesSub);
    assert.deepEqual(video.textTracks.map(t => t.mode), ["disabled"], name);
  }
  for (const name of ["Show.S01E12.fr.srt", "Show.S01E02.en.srt", "Show.S01E02.en.fr.srt", "Show.S01E02-E04.fr.srt",
    "Show.S01E02S01E12.fr.srt", "ShowS01E12.S01E02.fr.srt", "Show.S01E02 and E03.fr.srt", "Season 2/Show.S01E02.fr.srt",
    "Show.S01E02.en.cutA.fr.srt", "Show.S01E02.hi.srt", "Show.S01E02.03.fr.srt", "en/Show.S01E02.fr.srt"]) {
    assert.equal((await zipVideo(subtitleZip([[name]]), seriesSub)).children.length, 0, name);
  }
});

test("ZIP rejects unsupported, unsafe, corrupt, nested and over-budget replies before attaching any member", async () => {
  const good = ["Film.fr.srt"], html = "<html>Not a subtitle</html>";
  const mismatch = subtitleZip([good]);
  mismatch[30] ^= 1;
  const invalid = [
    mismatch, subtitleZip([good]).subarray(0, -1),
    ...["../a.srt", "/a.srt", "C:\\a.srt", "safe\\a.srt", "a//b.srt", "%2e%2e/a.srt", "FILM.FR.SRT", "bad.zip", "app.js"].map(name => subtitleZip([good, [name]])),
    ...[{ crc: 1 }, { method: 12 }, { flags: 1 }, { attributes: 0xa0000000 }].map(option => subtitleZip([good, ["other.fr.srt", undefined, option]])),
    subtitleZip([good, ["nested.srt", subtitleZip([good])]]), subtitleZip([good, ["other.srt", html]]),
    subtitleZip(Array.from({ length: 33 }, (_, i) => [i + ".fr.srt"])),
    subtitleZip([good, ["big.srt", srt(FILE_CUES) + "a".repeat(200_000)]]),
    subtitleZip([good, ["lying.srt", srt(FILE_CUES) + "b".repeat(200_000), { size: 120 }]]),
    subtitleZip([good, ["large.srt", "a".repeat(1_048_577), { method: 0 }]]),
    subtitleZip(Array.from({ length: 5 }, (_, i) => [i + ".fr.srt", "a".repeat(900_000), { method: 0 }])),
  ];
  for (const [i, bytes] of invalid.entries()) assert.equal((await zipVideo(bytes)).children.length, 0, "bad archive " + i);
});

test("an invalid ZIP leaves other captions alone and a retired owner cannot attach an archive", async () => {
  const other = { ...zipSub, label: "Separate", url: "https://subs.test/other.srt" };
  serve(other.url, FILE_CUES);
  routes.set(zipSub.url, () => new Response(subtitleZip([["bad.fr.srt", undefined, { crc: 1 }]])));
  const video = new FakeVideo();
  await hooks.addSubtitleTracks(video, [zipSub, other]);
  assert.deepEqual(video.textTracks.map(t => [t.label, t.mode]), [["Separate", "showing"]]);
  const pending = deferred();
  let live = true;
  routes.set(zipSub.url, () => pending.promise);
  try {
    await player.play("https://media.test/retired.mp4", "Two", { ...seriesSub, continuity: { current: () => live, minimumHeight: null } });
    const original = state.controls.at(-1);
    live = false;
    pending.resolve(new Response(subtitleZip([["Show.S01E02.fr.srt"]])));
    await settle();
    assert.equal(original.video.children.length, 0);
  } finally { player.close(); }
});

test("ZIP retries keep the chosen member even without browser crypto and never write names to storage", async () => {
  const original = Object.getOwnPropertyDescriptor(globalThis, "crypto");
  const names = ["A.S01E02.fr.srt", "B.S01E02.fr.srt"];
  const fallbacks = ["https://media.test/c-one.mp4", "https://media.test/c-two.mp4"];
  let requests = 0;
  routes.set(zipSub.url, () => new Response(subtitleZip((requests++ ? [...names].reverse() : names).map(name => [name]))));
  try {
    Object.defineProperty(globalThis, "crypto", { configurable: true, value: undefined });
    await player.play(fallbacks[0], "Two", { ...seriesSub, item: { id: "series", type: "series", name: "Two", resumeId: "series:1:2" }, fallbacks });
    const first = state.controls.at(-1);
    await waitFor(() => first.video.children.length === 2, "first pack");
    first.ctx.onSelectSubtitle(first.video.trackLabelled(names[0]).track);
    hooks.subtitleTimingAction({ type: "step", deltaSeconds: 0.5 });
    hooks.flushSubtitleTiming();
    first.ctx.onTryNextSource();
    const second = state.controls.at(-1);
    await waitFor(() => second.video.children.length === 2, "reordered pack");
    assert.equal(second.video.trackLabelled(names[0]).track.mode, "showing");
    assert.equal(second.video.trackLabelled(names[1]).track.mode, "disabled");
    assert.equal((values.get(SUBTITLE_TIMING_STORE_KEY) ?? "").includes(names[0]), false);
  } finally {
    player.close();
    Object.defineProperty(globalThis, "crypto", original);
  }
});

test("ZIP reads stop on abort and enforce the sum of inflated bytes independently of compressed size", async () => {
  const { readSubtitleArchive } = await import("./subtitleArchive.ts");
  let seed = 321;
  const block = Buffer.from(Array.from({ length: 32_768 }, () => {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    return seed >>> 24;
  }));
  const one = Buffer.concat(Array(28).fill(block.subarray(0, 28_000)));
  const bundle = (count) => subtitleZip(Array.from({ length: count }, (_, i) => [i + ".srt", one]));
  const good = bundle(5), tooMuch = bundle(6);
  assert.ok(tooMuch.length < 4 * 1_048_576, "compressed body remains below its separate limit");
  const controller = new AbortController();
  assert.equal((await readSubtitleArchive(good, controller.signal)).length, 5);
  await assert.rejects(readSubtitleArchive(tooMuch, controller.signal));
  const pending = readSubtitleArchive(good, controller.signal);
  controller.abort();
  await assert.rejects(pending);
});

test("ZIP accepts explicit matching aliases and a clear quality suffix", async () => {
  for (const name of ["Show.1x02.fre.srt", "Show.Season 1 Episode 02.French.srt", "Show.S01E02 - 1080p.fr-FR.srt", "French/Show.S01E02.srt", "Show.S01E02-FR.srt"]) {
    const video = await zipVideo(subtitleZip([[name]]), seriesSub);
    assert.deepEqual(video.textTracks.map(t => t.mode), ["showing"], name);
  }
});

test("ZIP title words and hyphenated show folders cannot prove a subtitle language", async () => {
  for (const [lang, name] of [["fr", "Show.S01E02.The.French.Connection.srt"], ["it", "Show.S01E02.Take.It.Easy.srt"],
    ["fr", "French-Connection/Show.S01E02.srt"], ["it", "It-Starts-Here/Show.S01E02.srt"]]) {
    routes.set(zipSub.url, () => new Response(subtitleZip([[name]])));
    const video = new FakeVideo();
    await hooks.addSubtitleTracks(video, [{ ...zipSub, lang }], undefined, undefined, undefined, undefined, undefined, undefined, seriesSub.subtitleEpisode);
    assert.deepEqual(video.textTracks.map(t => t.mode), ["disabled"], name);
  }
});

test("expanded packs share real per-language and total track limits without guessing from a truncated list", async () => {
  const subs = ["fr", "de", "en", "pt", "it", "ja", "es", "zh", "ru", "ar", "ko", "hi"].map(lang => ({
    ...zipSub, lang, url: "https://subs.test/" + lang + ".zip",
  }));
  const names = lang => ["A", "B", "C", "D"].map(cut => "Show.S01E02." + cut + "." + lang + ".srt");
  for (const sub of subs) routes.set(sub.url, () => new Response(subtitleZip(names(sub.lang).map(name => [name]))));
  try {
    await player.play("https://media.test/pack.mp4", "Two", { ...seriesSub, subtitles: Promise.resolve(subs) });
    const { video, ctx } = state.controls.at(-1);
    await waitFor(() => new Set(video.textTracks.map(t => t.language)).size === 12, "all original add-ons represented");
    assert.equal(video.children.length, 12);
    assert.ok(video.textTracks.every(t => t.mode === "disabled"));
    assert.match(ctx.subtitleMenu().reason, /36 .*not shown/i);
    const limited = await zipVideo(subtitleZip([...names("fr").map(name => [name]), ["Show.S01E02.unknown.srt"]]), seriesSub);
    assert.equal(limited.children.length, 3);
    assert.ok(limited.textTracks.every(t => t.mode === "disabled"));
    const exact = await zipVideo(subtitleZip([["Unknown.A.srt"], ["Unknown.B.srt"], ["Unknown.C.srt"], ["Show.S01E02.fr.srt"]]), seriesSub);
    assert.equal(exact.children.length, 3);
    assert.equal(exact.trackLabelled("Show.S01E02.fr.srt").track.mode, "showing");
  } finally { player.close(); }
});

test("manual ZIP members survive reordering past the cap, then stay off on a changed or missing file", async () => {
  for (const missing of [true, false]) {
    const names = ["A", "B", "C", "D"].map(cut => "Show.S01E02." + cut + ".fr.srt");
    const fallbacks = ["a", "b", "c"].map(id => "https://media.test/" + id + ".mp4");
    const replies = [
      names.map(name => [name]),
      [names[0], names[2], names[3], names[1]].map(name => [name]),
      [missing ? [names[0]] : [names[1], srt([[1_000, 2_000, "Changed"]])]],
    ];
    routes.set(zipSub.url, () => new Response(subtitleZip(replies.shift())));
    try {
      await player.play(fallbacks[0], "Two", { ...seriesSub, fallbacks });
      const first = state.controls.at(-1);
      await waitFor(() => first.video.trackLabelled(names[1]), "selected cut arrives");
      first.ctx.onSelectSubtitle(first.video.trackLabelled(names[1]).track);
      first.ctx.onTryNextSource();
      const second = state.controls.at(-1);
      await waitFor(() => second.video.trackLabelled(names[1]), "same cut retained in the menu");
      assert.equal(second.video.trackLabelled(names[1]).track.mode, "showing");
      second.ctx.onTryNextSource();
      const last = state.controls.at(-1);
      await waitFor(() => last.video.children.length === 1, "last archive arrives");
      assert.equal(last.video.textTracks[0].mode, "disabled");
      assert.match(last.ctx.subtitleMenu().reason, /unavailable/i);
      last.ctx.onSelectSubtitle(last.video.textTracks[0]);
      assert.equal(last.video.textTracks[0].mode, "showing");
    } finally { player.close(); }
  }
});

test("an explicit series choice uses exact embedded facts across episodes and forgets without changing global settings", async t => {
  const { profiles } = await import("./profiles.ts");
  profiles();
  const { updateSettings } = await import("./settings.ts");
  updateSettings({ subtitleLang: "fr", subtitlesMode: "always", subOnlyPreferred: false });
  const profile = "vortx.web.activeProfile.v1";
  const before = values.get(profile);
  t.after(() => { player.close(); if (before == null) values.delete(profile); else values.set(profile, before); });
  const episode = async (n, labels, id = "tt0123456") => {
    await player.play("https://media.test/private-signed.mp4", "Test", {
      item: { type: "series", id, resumeId: id + ":1:" + n, name: "Test" },
      subtitleEpisode: { season: 1, episode: n }, seriesSubtitleCurrent: () => true,
    });
    const { video, ctx } = state.controls.at(-1);
    const tracks = labels.map(([language, label]) => Object.assign(new FakeTextTrack("subtitles", language), { label }));
    video.builtins.push(...tracks);
    video.dispatchEvent(new Event("loadedmetadata"));
    return { tracks, ctx, video };
  };
  const en = ["en", "Private release text"], fr = ["fr", "FR"];
  const initial = await episode(1, [fr, en]);
  initial.ctx.onSelectSubtitle(initial.tracks[1]);
  const records = () => [...values].filter(([key]) => key.startsWith("vortx.web.series-subs.v1."));
  assert.equal(records().length, 0, "the normal picker is a one-play choice");
  const originalAction = initial.ctx.subtitleMenu().series.remember;
  initial.tracks[0].mode = "showing";
  assert.equal(initial.ctx.subtitleMenu().series, undefined, "two showing tracks cannot identify the chosen subtitle");
  assert.equal(originalAction(), false, "the current selection is rechecked on click");
  initial.tracks[0].mode = "disabled";
  assert.equal(initial.ctx.subtitleMenu().series.remember(), true);
  assert.equal(records().length, 1);
  assert.doesNotMatch(JSON.stringify(records()), /tt0123456|Private|private-signed|Test|https:/);
  const second = await episode(2, [en, fr]);
  assert.equal(second.tracks[0].mode, "showing");
  assert.equal(second.ctx.subtitleMenu().reason, "Series choice");
  const late = await episode(3, [en]);
  assert.equal(late.tracks[0].mode, "showing");
  late.video.builtins.push(Object.assign(new FakeTextTrack("subtitles", "en"), { label: en[1] }));
  late.video.dispatchEvent(new Event("loadedmetadata"));
  assert.ok(late.video.textTracks.every(track => track.mode !== "showing"), "a late duplicate retires a series pick, even with no preferred match");
  assert.equal((await episode(3, [en, en, fr])).tracks[2].mode, "showing", "ambiguous labels use preferences");
  assert.equal((await episode(4, [["en", "Other"], fr])).tracks[1].mode, "showing");
  assert.equal((await episode(1, [en, fr], "tt7654321")).tracks[1].mode, "showing");
  assert.equal((await episode(1, [en, fr], "https://private.invalid/")).ctx.subtitleMenu().series, undefined);
  const restored = await episode(5, [en, fr]);
  const stale = restored.ctx.subtitleMenu().series;
  values.set(profile, "missing");
  assert.equal(stale.forget(), false);
  assert.equal(records().length, 1);
  if (before == null) values.delete(profile); else values.set(profile, before);
  const last = await episode(6, [en, fr]);
  assert.equal(last.ctx.subtitleMenu().series.forget(), true);
  assert.equal((await episode(7, [en, fr])).tracks[1].mode, "showing");
});

test("series add-on choice follows the exact installation, never a list position or a self-reported subtitle ID", async t => {
  t.after(() => player.close());
  const { profiles } = await import("./profiles.ts");
  profiles();
  const { updateSettings } = await import("./settings.ts");
  updateSettings({ subtitleLang: "fr", subtitlesMode: "always", subOnlyPreferred: false });
  const { fetchSubtitles } = await import("./addon.ts");
  let granted = true;
  const episode = async (n, sources) => {
    const id = "tt1234567", resumeId = id + ":1:" + n;
    const addons = sources.map(([installation, langs]) => {
      const base = "https://private.test/config-" + installation;
      const subtitles = langs.map((lang, i) => {
        const url = base + "/" + n + "/" + i + ".srt";
        serve(url, FILE_CUES);
        return { lang, url, id: "same", sourceNumber: 12, installation: "forged" };
      });
      routes.set(base + "/subtitles/series/" + resumeId + ".json", () => new Response(JSON.stringify({ subtitles })));
      return { transportUrl: base + "/manifest.json", manifest: { id: "same", resources: ["subtitles"], types: ["series"] } };
    });
    const subs = await fetchSubtitles(addons, "series", resumeId);
    await player.play("https://media.test/sub.mp4", "Test", { item: { id, type: "series", name: "Test", resumeId },
      subtitleEpisode: { season: 1, episode: n }, seriesSubtitleCurrent: () => granted, subtitles: Promise.resolve(subs) });
    const { video, ctx } = state.controls.at(-1);
    await waitFor(() => video.children.length === subs.length, "all provider files arrive");
    return { video, ctx };
  };
  const a = ["A", ["fr", "en"]], b = ["B", ["en"]];
  const first = await episode(1, [a, b]);
  first.ctx.onSelectSubtitle(first.video.textTracks[2]);
  assert.equal(first.ctx.subtitleMenu().series.remember(), true);
  const second = await episode(2, [b, a]);
  assert.equal(second.video.textTracks[0].mode, "showing");
  assert.equal(second.ctx.subtitleMenu().reason, "Series choice");
  const revoke = second.ctx.subtitleMenu().series.forget;
  granted = false;
  assert.equal(revoke(), false, "a revoked installation cannot change the preference");
  second.video.dispatchEvent(new Event("loadedmetadata"));
  assert.equal(second.video.textTracks[1].mode, "showing");
  granted = true;
  const moved = await episode(3, [["C", ["en"]], a]);
  assert.equal(moved.video.textTracks[1].mode, "showing", "unavailable provider uses preferred French");
  const ambiguous = await episode(4, [a, ["B", ["en", "en", "en"]]]);
  assert.equal(ambiguous.video.textTracks[0].mode, "showing");
  ambiguous.ctx.onSelectSubtitle(ambiguous.video.textTracks[2]);
  assert.equal(ambiguous.ctx.subtitleMenu().series.remember, undefined, "truncated duplicate results are not a stable choice");
  assert.equal(ambiguous.ctx.subtitleMenu().series.forget(), true);
});

test("installed captions respect the full dialogue language chain without replacing manual choices", async t => {
  const { updateSettings } = await import("./settings.ts");
  const { fetchSubtitles } = await import("./addon.ts");
  t.after(() => {
    player.close();
    updateSettings({ subtitleLang: "fr", subtitleFallbackLang: "", subtitlesMode: "always", subOnlyPreferred: false });
  });
  const id = "tt1234567", base = "https://installed.test";
  const addon = { transportUrl: base + "/manifest.json", manifest: { id: "captions", resources: ["subtitles"], types: ["movie"] } };
  const data = [
    { lang: "zh-Hans", subtitleFileName: "Other.srt" },
    { lang: "zh-Hant", subtitleFileName: "Private.Title_FORCED.srt" },
    { lang: "en", subtitleFileName: "Unforced.srt", label: "Forced", user: "forced" },
  ].map((row, i) => ({ ...row, id: String(i), url: base + "/" + i + ".srt" }));
  for (const { url } of data) serve(url, FILE_CUES);
  routes.set(base + "/subtitles/movie/" + id + ".json", () => Response.json({ subtitles: data }));
  const files = await fetchSubtitles([addon], "movie", id);
  assert.doesNotMatch(JSON.stringify(files), /Private\.Title/);
  const open = async (mode, granted = true) => {
    updateSettings({ subtitleLang: "zh-Hant", subtitleFallbackLang: "en", subtitlesMode: mode, subOnlyPreferred: false });
    await player.play("https://media.test/choice.mp4", "Choice", { item: { type: "movie", id, resumeId: id, name: "Choice" },
      subtitleChoiceCurrent: () => granted, subtitles: Promise.resolve(files) });
    const control = state.controls.at(-1);
    await waitFor(() => control.video.children.length === files.length, "all three subtitle files attach");
    return control;
  };
  const showing = ({video}) => video.textTracks.filter(track => track.mode === "showing").map(track => track.language);
  const first = await open("always");
  assert.deepEqual(showing(first), ["en"], "the matching script is forced only, so use configured full dialogue");
  assert.match(first.ctx.subtitleMenu().reason, /backup/i);
  first.video.textTracks[0].language = "zh-Hant";
  first.video.textTracks[1].label = "Dialogue";
  first.video.dispatchEvent(new Event("loadedmetadata"));
  assert.deepEqual(showing(first), ["en"], "a browser language or role disagreement cannot promote a file");
  first.video.textTracks[0].language = "zh-Hans";
  first.ctx.onSelectSubtitle(first.video.textTracks[0]);
  first.video.dispatchEvent(new Event("loadedmetadata"));
  assert.deepEqual(showing(first), ["zh-Hans"]);
  first.ctx.onSelectSubtitle(null);
  first.video.dispatchEvent(new Event("loadedmetadata"));
  assert.deepEqual(showing(first), []);
  assert.deepEqual(showing(await open("forced")), ["zh-Hant"]);
  assert.deepEqual(showing(await open("off")), []);
  assert.deepEqual(showing(await open("always", false)), [], "retired listing cannot choose a track");
  updateSettings({ subtitleLang: "en", subtitleFallbackLang: "", subOnlyPreferred: true });
  assert.deepEqual(player.__playerTestHooks.listedSubtitles(files).map(track => track.lang), ["en"],
    "provider roles do not add any file requests excluded by the viewer");
});

test("an authored browser default remains selected when installed caption files arrive", async t => {
  const { updateSettings } = await import("./settings.ts");
  t.after(() => { player.close(); updateSettings({ subtitleLang: "fr", subtitleFallbackLang: "" }); });
  updateSettings({ subtitleLang: "en", subtitleFallbackLang: "", subtitlesMode: "always" });
  const file = { id: "1", lang: "en", url: "https://subs.test/installed.srt" };
  serve(file.url, FILE_CUES);
  let publish;
  await player.play("https://media.test/authored.mp4", "Choice", {
    subtitleChoiceCurrent: () => true, subtitles: new Promise(resolve => { publish = resolve; }),
  });
  const { video } = state.controls.at(-1);
  const authored = new FakeTextTrack("forced", "fr");
  authored.mode = "showing";
  video.builtins.push(authored);
  publish([file]);
  await waitFor(() => video.children.length === 1, "installed caption arrives after the authored selection");
  assert.equal(authored.mode, "showing");
  assert.equal(video.children[0].track.mode, "disabled");
});

test("a disallowed script cannot reappear as the automatic first subtitle", async t => {
  const { updateSettings } = await import("./settings.ts");
  t.after(() => { player.close(); updateSettings({ subtitleLang: "fr", subtitleFallbackLang: "" }); });
  updateSettings({ subtitleLang: "zh-Hant", subtitleFallbackLang: "", subtitlesMode: "always" });
  const file = { id: "1", lang: "zh-Hans", url: "https://subs.test/other-script.srt" };
  serve(file.url, FILE_CUES);
  await player.play("https://media.test/no-script.mp4", "Choice", {
    subtitleChoiceCurrent: () => true, subtitles: Promise.resolve([file]),
  });
  const { video, ctx } = state.controls.at(-1);
  await waitFor(() => video.children.length === 1, "other script stays available in the menu");
  assert.equal(video.textTracks[0].mode, "disabled");
  assert.match(ctx.subtitleMenu().reason, /no matching/i);
  const installed = video.textTracks[0];
  video.builtins.push(new FakeTextTrack("subtitles", "es"));
  video.dispatchEvent(new Event("loadedmetadata"));
  assert.equal(installed.mode, "disabled", "an unrelated embedded track cannot bypass language checks");
  ctx.onSelectSubtitle(installed);
  assert.equal(installed.mode, "showing");
  updateSettings({ subtitleFallbackLang: "zh-Hans" });
  await player.play("https://media.test/other-script.mp4", "Backup", {
    subtitleChoiceCurrent: () => true, subtitles: Promise.resolve([file]),
  });
  const backup = state.controls.at(-1);
  await waitFor(() => backup.video.children.length === 1, "the same script can be explicitly requested as backup");
  assert.equal(backup.video.textTracks[0].mode, "showing");
  assert.match(backup.ctx.subtitleMenu().reason, /backup/i);
});

for (const mode of ["always", "forced"]) {
  test(`a provisional embedded track yields to the preferred installed caption in ${mode} mode`, async t => {
    const { updateSettings } = await import("./settings.ts");
    t.after(() => { player.close(); updateSettings({ subtitleLang: "fr", subtitleFallbackLang: "", subtitlesMode: "always" }); });
    updateSettings({ subtitleLang: "en", subtitleFallbackLang: "fr", subtitlesMode: mode });
    const file = { id: "1", lang: "en", url: "https://subs.test/preferred.srt", forcedLines: mode === "forced" };
    serve(file.url, FILE_CUES);
    const pending = deferred();
    await player.play("https://media.test/late.mp4", "Late", { subtitleChoiceCurrent: () => true, subtitles: pending.promise });
    const { video } = state.controls.at(-1);
    const embedded = new FakeTextTrack("subtitles", "fr");
    if (mode === "forced") embedded.mode = "showing";
    video.builtins.push(embedded);
    video.dispatchEvent(new Event("loadedmetadata"));
    if (mode === "always") assert.equal(embedded.mode, "showing", "the policy chooses the backup until English arrives");
    pending.resolve([file]);
    await waitFor(() => video.children.length === 1, "the preferred caption arrives");
    assert.equal(embedded.mode, "disabled");
    assert.equal(video.children[0].track.mode, "showing");
  });
}

for (const changed of ["owner", "missing", "script", "mode", "preferred", "manual", "off"]) {
  test(`an installed caption rechecks automatic choices on source fallback after a change in ${changed}`, async t => {
    const { updateSettings } = await import("./settings.ts");
    t.after(() => {
      player.close();
      updateSettings({ subtitleLang: "fr", subtitleFallbackLang: "", subtitlesMode: "always", subOnlyPreferred: false });
    });
    updateSettings({ subtitleLang: "zh-Hant", subtitleFallbackLang: "", subtitlesMode: "always", subOnlyPreferred: false });
    const files = ["zh-Hant", "zh-Hans", "zh-Hant"].map((lang, n) =>
      ({ id: String(n), lang, forcedLines: n === 2, url: "https://subs.test/recheck/" + n + ".srt" }));
    if (changed === "preferred") files.push({ id: "3", lang: "en", url: "https://subs.test/recheck/en.srt" });
    const requests = [];
    for (const file of files) routes.set(file.url, () => {
      requests.push(file.lang);
      return new Response(srt(FILE_CUES));
    });
    let current = true;
    const fallbacks = ["https://media.test/start.mp4", "https://media.test/fallback.mp4"];
    await player.play(fallbacks[0], "Retry", { fallbacks, subtitleChoiceCurrent: () => current, subtitles: Promise.resolve(files) });
    const first = state.controls.at(-1);
    await waitFor(() => first.video.children.length === files.length, "source A has all files");
    assert.equal(first.video.textTracks[0].mode, "showing");
    if (changed === "owner") current = false;
    if (changed === "missing") routes.set(files[0].url, () => new Response("", { status: 503 }));
    if (changed === "script") files[0].lang = "zh-Hans";
    if (changed === "mode") updateSettings({ subtitlesMode: "off" });
    if (changed === "preferred") updateSettings({ subtitleLang: "en", subOnlyPreferred: true });
    if (changed === "manual") first.ctx.onSelectSubtitle(first.video.textTracks[1]);
    if (changed === "off") first.ctx.onSelectSubtitle(null);
    requests.length = 0;
    first.ctx.onTryNextSource();
    const second = state.controls.at(-1);
    const expected = changed === "missing" ? 2 : changed === "preferred" ? 1 : files.length;
    await waitFor(() => second.video.children.length >= expected, "source B has its available files");
    if (changed === "preferred") assert.deepEqual(requests, ["en"], "download only the current preferred language");
    assert.equal(second.video.children.length, expected, "an old automatic choice cannot widen the current filter");
    assert.deepEqual(second.video.textTracks.filter(track => track.mode === "showing").map(track => track.language),
      changed === "manual" ? ["zh-Hans"] : changed === "preferred" ? ["en"] : []);
  });
}

test("only a browser-owned default can outlive a withdrawn automatic backup", async t => {
  const { updateSettings } = await import("./settings.ts");
  t.after(() => { player.close(); updateSettings({ subtitleLang: "fr", subtitleFallbackLang: "" }); });
  updateSettings({ subtitleLang: "en", subtitleFallbackLang: "fr", subtitlesMode: "always" });
  await player.play("https://media.test/changed.mp4", "Changed", { subtitleChoiceCurrent: () => true });
  const { video } = state.controls.at(-1);
  const backup = new FakeTextTrack("subtitles", "fr");
  video.builtins.push(backup);
  video.dispatchEvent(new Event("loadedmetadata"));
  assert.equal(backup.mode, "showing");
  updateSettings({ subtitleFallbackLang: "" });
  video.dispatchEvent(new Event("loadedmetadata"));
  assert.equal(backup.mode, "disabled");
  updateSettings({ subtitleFallbackLang: "fr" });
  video.dispatchEvent(new Event("loadedmetadata"));
  assert.equal(backup.mode, "showing");
  const external = Object.assign(new FakeTextTrack("forced", "es"), { mode: "showing" });
  video.builtins.push(external);
  video.dispatchEvent(new Event("loadedmetadata"));
  assert.deepEqual(video.textTracks.map(track => track.mode), ["disabled", "showing"]);
});

for (const action of ["choose", "off", "other file", "retired viewer", "new source"]) {
  test("stream captions are manual and source-bound during " + action, async t => {
    t.after(() => player.close());
    const urls = ["https://media.example.org/feature.mp4", "https://media.example.org/next.mp4"];
    const tracks = [
      { id: "normal", lang: "fr", label: "FR", url: "https://media.example.org/dialogue.srt" },
      { id: "signs", lang: "fr", label: "FR · Signs", url: "https://media.example.org/signs.vtt", forcedLines: true },
    ];
    let current = true;
    const gate = deferred();
    const reads = [];
    const original = globalThis.fetch;
    t.after(() => { globalThis.fetch = original; });
    globalThis.fetch = async (address, options) => {
      reads.push([address, options]);
      if (address === tracks[0].url) await gate.promise;
      return new Response(srt(FILE_CUES));
    };
    await player.play(urls[0], "Attached", {
      fallbacks: urls,
      subtitleChoiceCurrent: () => current,
      streamSubtitles: url => url === urls[0] ? tracks : [],
    });
    const { video, ctx } = state.controls.at(-1);
    const offered = ctx.subtitleMenu().offered ?? [];
    assert.deepEqual(offered.map(row => row.label), ["FR", "FR · Signs"]);
    assert.equal(reads.length, 0, "opening the menu never reads a track");
    const pending = offered[0].choose();
    assert.equal(reads.length, 1);
    assert.equal(reads[0][0], tracks[0].url);
    const options = reads[0][1];
    assert.equal(options.credentials, "omit");
    assert.equal(options.referrerPolicy, "no-referrer");
    assert.equal(options.redirect, "error");
    assert.equal(options.headers, undefined);
    if (action === "off") ctx.onSelectSubtitle(null);
    if (action === "other file") await offered[1].choose();
    if (action === "retired viewer") current = false;
    if (action === "new source") {
      ctx.onTryNextSource();
      assert.equal(state.controls.at(-1).ctx.subtitleMenu().offered?.length ?? 0, 0);
    }
    gate.resolve();
    await pending;
    const visible = video.children.filter(row => row.track.mode === "showing");
    assert.deepEqual(visible.map(row => row.label), action === "choose" ? ["FR"] : action === "other file" ? ["FR · Signs"] : []);
    if (action === "choose") {
      assert.deepEqual((await browserLoads(visible[0])).map(cue => cue.text.trimEnd()), ["One", "Two", "Three"]);
      assert.deepEqual(ctx.subtitleMenu().offered.map(row => row.label), ["FR · Signs"]);
    } else if (action === "retired viewer" || action === "new source") {
      await offered[1].choose();
      assert.equal(reads.length, 1, "stale action cannot fetch");
    }
  });
}

for (const mode of ["pending index", "language limit", "total limit"]) {
  test("stream and indexed captions share available tracks at " + mode, async t => {
    const lang = mode === "total limit" ? ["en", "es", "ja", "pt", "it", "nl", "ar", "hi", "zh", "ko", "ru", "de"] :
      ["fr", "fr-CA", "fre"];
    const rows = lang.map((language, n) => ({
      id: String(n), url: "https://indexed.example.org/" + n + ".srt", label: "Indexed " + n, lang: language,
    }));
    const files = [{ id: "stream", lang: "fr", label: "Current source", url: "https://media.example.org/dialogue.srt" }];
    const waiting = deferred();
    t.after(() => { waiting.resolve(); player.close(); });
    let directReads = 0;
    for (const row of rows) routes.set(row.url, async () => {
      if (mode === "pending index") await waiting.promise;
      return new Response(srt(FILE_CUES));
    });
    routes.set(files[0].url, () => { directReads++; return new Response(srt(FILE_CUES)); });
    await player.play("https://media.example.org/feature.mp4", "Attached", {
      subtitles: Promise.resolve(rows), subtitleChoiceCurrent: () => true,
      streamSubtitles: (_url, installed) => installed.length === rows.length ? files : [],
    });
    const { video, ctx } = state.controls.at(-1);
    if (mode === "pending index") await new Promise(resolve => setImmediate(resolve));
    else {
      await waitFor(() => video.children.length === rows.length, "all unrequested indexed options stay available");
      ctx.onSelectSubtitle(video.children.at(-1).track);
    }
    const manual = ctx.subtitleMenu().offered;
    assert.equal(manual.length, 1, "manual options become available when the index is known");
    assert.equal(directReads, 0);
    await manual[0].choose();
    assert.equal(directReads, 1);
    waiting.resolve();
    await waitFor(() => video.children.length >= rows.length, "indexed responses settle");
    assert.equal(video.children.length, rows.length, "the track budget includes the selected stream file");
    assert.deepEqual(video.children.filter(item => item.track.mode === "showing").map(item => item.label), ["Current source"]);
    if (mode !== "pending index") assert.ok(video.trackLabelled(rows.at(-1).label), "retain the previous visible choice");
  });
}

test("regional installed captions allow a neutral fallback, preserve SDH metadata and avoid an incompatible script", async t => {
  const { updateSettings } = await import("./settings.ts");
  const { keepSubtitleTracks } = await import("./addon.ts");
  t.after(() => { player.close(); updateSettings({ subtitleLang: "fr", subtitleFallbackLang: "", subtitlesMode: "always" }); });
  updateSettings({ subtitleLang: "fr-CA", subtitleFallbackLang: "en", subtitlesMode: "always" });
  const files = keepSubtitleTracks([
    { lang: "fr-FR", url: "https://subs.test/paris.srt" },
    { lang: "fra", url: "https://subs.test/neutral.srt", subtitleFileName: "Secret.Release.SDH.srt" },
    { lang: "en", url: "https://subs.test/backup.srt" },
  ]);
  for (const { url } of files) serve(url, FILE_CUES);
  await player.play("https://media.test/variant.mp4", "Variant", {
    subtitleChoiceCurrent: () => true, subtitles: Promise.resolve(files),
  });
  const { video, ctx } = state.controls.at(-1);
  await waitFor(() => video.children.length === 3, "installed captions attach");
  assert.equal(video.textTracks.find(t => t.mode === "showing")?.language, "fra");
  assert.match(video.textTracks[1].label, /SDH/);
  assert.doesNotMatch(JSON.stringify(files), /Secret|Release/);
  ctx.onSelectSubtitle(video.textTracks[0]);
  video.dispatchEvent(new Event("loadedmetadata"));
  assert.equal(video.textTracks[0].mode, "showing");
});

test("a region can refine a browser default without overriding manual or forced selections", async t => {
  const { updateSettings } = await import("./settings.ts");
  t.after(() => { player.close(); updateSettings({ subtitleLang: "fr", subtitleFallbackLang: "" }); });
  updateSettings({ subtitleLang: "pt-BR", subtitleFallbackLang: "", subtitlesMode: "always" });
  await player.play("https://media.test/regional.mp4", "Regional", { subtitleChoiceCurrent: () => true });
  const { video, ctx } = state.controls.at(-1);
  const neutral = Object.assign(new FakeTextTrack("subtitles", "por"), { mode: "showing" });
  const exact = new FakeTextTrack("subtitles", "pob");
  video.builtins.push(neutral, exact);
  video.dispatchEvent(new Event("loadedmetadata"));
  assert.deepEqual(video.textTracks.map(row => row.mode), ["disabled", "showing"]);
  ctx.onSelectSubtitle(neutral);
  video.dispatchEvent(new Event("loadedmetadata"));
  assert.deepEqual(video.textTracks.map(row => row.mode), ["showing", "disabled"]);
});

test("measured line timing stays on the selected track of this cut, without a saved or fallback correction", async t => {
  t.after(() => player.close());
  const url = "https://subs.test/measured/fr.srt";
  const item = { id: "tt1234567", type: "movie", name: "Synthetic" };
  const fallbacks = ["https://media.test/cut-a.mp4", "https://media.test/cut-b.mp4"];
  serve(url, FILE_CUES);
  const subtitles = Promise.resolve([{ id: "fr", lang: "fr", label: "FR", url }]);
  await player.play(fallbacks[0], "Synthetic", { item, subtitles, fallbacks });
  const first = state.controls.at(-1);
  await waitFor(() => first.video.children[0]?.track.mode === "showing", "first cut shows");
  const initial = values.get(SUBTITLE_TIMING_STORE_KEY);
  const original = await browserLoads(first.video.children[0]);
  const times = timesOf(original);
  assert.ok(first.ctx.onTimingAction({ type: "toolDelta", tool: "line", deltaSeconds: 4.2 }, true));
  assert.ok(first.ctx.onTimingAction({ type: "chooseRatio", ratioId: "r25_24" }, true));
  assert.ok(first.ctx.onTimingAction({ type: "step", deltaSeconds: -4.2 }, true));
  hooks.flushSubtitleTiming();
  assert.notDeepEqual(timesOf(original), times);
  assert.equal(values.get(SUBTITLE_TIMING_STORE_KEY), initial);
  first.ctx.onTryNextSource();
  const next = state.controls.at(-1);
  await waitFor(() => next.video.children[0]?.track.mode === "showing", "other cut shows");
  assert.equal(status(), TIMING_COPY.ST_ORIGINAL_PLAYER);
  assert.deepEqual(timesOf(await browserLoads(next.video.children[0])), times);
});

for (const event of ["durationchange", "loadstart", "emptied"]) {
  test(`a corrected subtitle reverts on a mounted timeline reset via ${event}`, async t => {
    t.after(() => player.close());
    const url = "https://subs.test/retimed/fr.srt";
    serve(url, FILE_CUES);
    await player.play("https://media.test/retimed.mp4", "Synthetic", {
      item: { id: "tt1234568", type: "movie", name: "Synthetic" },
      subtitles: Promise.resolve([{ id: "fr", lang: "fr", label: "FR", url }]),
    });
    const { ctx, video } = state.controls.at(-1);
    await waitFor(() => video.children[0]?.track.mode === "showing", "subtitle shows");
    const cues = await browserLoads(video.children[0]);
    const times = timesOf(cues);
    assert.ok(ctx.onTimingAction({ type: "toolDelta", tool: "line", deltaSeconds: 2 }, true));
    hooks.flushSubtitleTiming();
    assert.notDeepEqual(timesOf(cues), times);
    if (event === "durationchange") video.duration = 200;
    video.dispatchEvent(new Event(event));
    assert.deepEqual(timesOf(cues), times);
    assert.equal(status(), TIMING_COPY.ST_ORIGINAL_PLAYER);
  });
}
