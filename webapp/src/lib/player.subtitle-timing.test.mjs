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
