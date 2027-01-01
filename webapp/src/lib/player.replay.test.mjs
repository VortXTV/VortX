import test from "node:test";
import { registerHooks } from "node:module";
import assert from "node:assert/strict";
import { Storage } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

// Drive the ordinary player, menus, progress admission and subtitle policy. The media element,
// its clock, tracks and the shell are synthetic. No requests are needed to use Replay.
let serial = 0;
registerHooks({ resolve(name, context, next) {
  if (name === "hls.js" && globalThis.ReplayTestPlaylist) {
    return { url: "data:text/javascript,export default globalThis.ReplayTestPlaylist#" + serial, shortCircuit: true };
  }
  return next(name, context);
} });
const track = (language = "en", mode = "disabled") => ({
  language, mode, kind: "subtitles", label: language, cues: [{ startTime: 0, endTime: 50, text: "Line" }],
});
async function fixture(t, kids = false) {
  const timers = new Map(), requests = [];
  let id = 0;
  globalThis.HTMLElement = class extends EventTarget {};
  const dom = createFakeDom({ Base: HTMLElement, createElement: tag => {
    if (tag === "track") return Object.assign(new dom.FakeElement("track"), { track: { ...track(""), cues: null } });
    if (tag === "video") return Object.assign(new dom.FakeElement("video"), {
      attachTrack(element, before) {
        if (!element.track) return;
        Object.assign(element.track, { language: element.srclang ?? "", kind: element.kind, label: element.label });
        const at = this.textTracks.indexOf(before?.track);
        this.textTracks.splice(at < 0 ? this.textTracks.length : at, 0, element.track);
      },
      appendChild(element) {
        this.attachTrack(element);
        return dom.FakeElement.prototype.appendChild.call(this, element);
      },
      insertBefore(element, reference) {
        if (!reference) return this.appendChild(element);
        this.attachTrack(element, reference);
        return dom.FakeElement.prototype.insertBefore.call(this, element, reference);
      },
      currentTime: 0, duration: 1800, videoWidth: 1280, videoHeight: 720, readyState: 4, seeking: false,
      seekable: { length: 1, start: () => 0, end: () => 1800 }, buffered: { length: 0 },
      muted: false, volume: 1, paused: true, ended: false, playbackRate: 1, textTracks: [],
      play() { this.paused = false; this.dispatchEvent(new FakeEvent("play")); return Promise.resolve(); },
      pause() { this.paused = true; this.dispatchEvent(new FakeEvent("pause")); }, load() {},
    });
  } });
  Object.assign(globalThis, {
    document: dom.document, localStorage: new Storage(), sessionStorage: new Storage(),
    window: Object.assign(new EventTarget(), {
      setTimeout(fn, ms) { timers.set(++id, { fn, ms }); return id; }, clearTimeout(i) { timers.delete(i); },
    }),
    fetch(url) { requests.push(url); throw Error("unexpected network"); },
  });
  document.documentElement.style = { setProperty() {}, removeProperty() {} };
  const host = document.createElement("div");
  host.id = "player";
  host.classList.add("hidden");
  document.body.appendChild(host);
  const realm = "?auth-fixture=replay-" + (++serial);
  localStorage.setItem("vortx.web.profiles.v1", JSON.stringify(["first", "second"].map(id => ({ id, name: id, kids: kids && id === "first", look: {} }))));
  localStorage.setItem("vortx.web.activeProfile.v1", "first");
  (await import("./vault.ts" + realm)).startSessionAuthority();
  if (kids) await import("./account.ts" + realm);
  const profiles = await import("./profiles.ts" + realm);
  const player = await import("./player.ts" + realm);
  const settings = await import("./settings.ts" + realm);
  settings.updateSettings({ subtitlesMode: "off", subtitleLang: "fr", subtitleFallbackLang: "en" });
  const item = { type: "series", id: "series", resumeId: "episode", name: "Title" };
  const find = selector => host.querySelector(selector);
  const button = action => find('[data-replay="' + action + '"]');
  const visible = action => !!button(action) && !button(action).closest("[hidden]");
  const event = type => find("video").dispatchEvent(new FakeEvent(type));
  const at = (time, kind = "timeupdate") => { find("video").currentTime = time; event(kind); };
  const open = () => {
    if (find("#pl-menu-settings").hidden) find("#pl-settings-btn").click();
    if (visible("tools") && button("tools").getAttribute("aria-expanded") === "false") button("tools").click();
  };
  const press = action => {
    open();
    assert.ok(visible(action) && !button(action).disabled, "available replay action " + action);
    button(action).focus();
    button(action).click();
  };
  const play = async (options = {}, tracks = [], url = "https://movie.invalid/v.mp4") => {
    await player.play(url, "Title", { item, ...options });
    const video = find("video");
    video.textTracks.push(...tracks);
    event("loadedmetadata");
    event("playing");
    at(20);
    return video;
  };
  t.after(() => { player.close(); assert.deepEqual(requests, []); });
  return { play, press, open, visible, button, event, at, find, player, profiles, item, timers, settings };
}

test("A and B use the playhead, accept a seek between marks and never fight scrubbing, pause or Back", async t => {
  const ui = await fixture(t);
  const video = await ui.play();
  ui.press("a");
  ui.at(21);
  ui.press("b");
  assert.equal(video.currentTime, 21);
  assert.match(ui.find("[data-replay-status]").textContent, /2 seconds/);
  ui.at(39, "seeking");
  ui.event("seeked");
  ui.press("b");
  assert.equal(video.currentTime, 20);
  ui.event("seeked");
  ui.open();
  assert.match(ui.button("tools").textContent, /A 0:20.*B 0:39/);
  assert.equal(ui.player.dismissPlayerSurface(), true);
  assert.ok(ui.find("#pl-menu-settings").hidden);
  video.pause();
  ui.at(39);
  assert.equal(video.currentTime, 39);
  await video.play();
  ui.at(39.2);
  assert.equal(video.currentTime, 20);
  ui.event("seeked");
  ui.at(42, "seeking");
  ui.event("seeked");
  ui.at(44);
  assert.equal(video.currentTime, 44);
  ui.open();
  assert.ok(!ui.visible("clear"));
  ui.press("a");
  ui.at(49);
  ui.press("b");
  ui.event("seeked");
  ui.press("clear");
  ui.at(50);
  assert.equal(video.currentTime, 50);
});

test("a rejected, ignored or outstanding loop seek cannot cause a seek storm", async t => {
  const ui = await fixture(t);
  for (const mode of ["throw", "ignore", "pending"]) {
    const video = await ui.play();
    ui.press("a");
    ui.at(30);
    let count = 0;
    Object.defineProperty(video, "currentTime", { get: () => 30, set() {
      count++;
      if (mode === "throw") throw Error("unsupported");
      if (mode === "pending") video.seeking = true;
    } });
    ui.press("b");
    for (let i = 0; i < 20; i++) ui.event("timeupdate");
    assert.equal(count, 1, mode);
    video.seeking = false;
    ui.event("seeked");
    ui.event("timeupdate");
    assert.equal(count, 1);
    ui.open();
    assert.doesNotMatch(ui.button("tools").textContent, /B 0:30/);
  }
});

test("only current seekable on-demand titles have tools, and approaching Next releases the loop", async t => {
  const ui = await fixture(t);
  for (const options of [{ item: undefined }, { live: true }, { item: { ...ui.item, type: "tv" } }]) {
    await ui.play(options);
    ui.open();
    assert.equal(ui.visible("tools"), false);
  }
  const video = await ui.play({ onNextEpisode() {} });
  const ranges = video.seekable;
  video.seekable = { length: 0 };
  ui.open();
  assert.ok(!ui.visible("tools"));
  video.seekable = ranges;
  ui.event("progress");
  ui.press("a");
  ui.at(1701);
  ui.open();
  assert.ok(!ui.visible("clear"));
  ui.at(55);
  ui.press("a");
  const stale = ui.button("b");
  ui.item.resumeId = "different";
  ui.at(62);
  stale.click();
  assert.equal(video.currentTime, 62);
  ui.open();
  assert.ok(!ui.visible("tools"));
});

test("Replay borrows one loaded preferred track until the original media time, including overlaps and pause", async t => {
  const ui = await fixture(t);
  const en = track(), fr = track("fr");
  const video = await ui.play({}, [en, fr]);
  const before = ui.settings.getSettings();
  ui.press("captions");
  assert.equal(video.currentTime, 10);
  assert.deepEqual([fr.mode, en.mode], ["showing", "disabled"]);
  ui.event("seeking");
  ui.event("seeked");
  video.pause();
  ui.at(13);
  ui.press("captions");
  assert.equal(video.currentTime, 3);
  assert.ok(video.paused);
  ui.event("seeked");
  ui.at(13);
  assert.equal(fr.mode, "showing");
  await video.play();
  ui.at(19.9);
  assert.equal(fr.mode, "showing");
  ui.at(20);
  assert.equal(fr.mode, "disabled");
  assert.deepEqual(ui.settings.getSettings(), before);
  ui.at(5);
  ui.press("captions");
  assert.equal(video.currentTime, 0);
  ui.event("seeked");
  ui.at(30, "seeking");
  assert.equal(fr.mode, "disabled");
});

test("mute uses actual volume, shares temporary captions with replay, and never overrides explicit subtitle changes", async t => {
  const ui = await fixture(t);
  const en = track(), fr = track("fr");
  const video = await ui.play({}, [en, fr]);
  const mute = on => { video.muted = on; ui.event("volumechange"); };
  mute(true);
  assert.equal(fr.mode, "disabled");
  ui.press("mute");
  assert.equal(fr.mode, "showing");
  assert.equal(ui.button("mute").getAttribute("aria-checked"), "true");
  ui.press("captions");
  ui.event("seeked");
  mute(false);
  assert.equal(fr.mode, "showing");
  ui.at(20);
  assert.equal(fr.mode, "disabled");
  video.volume = 0;
  ui.event("volumechange");
  assert.equal(fr.mode, "showing");
  ui.find("#pl-subs-btn").click();
  assert.match(ui.find("#pl-menu-subs").textContent, /Temporary/);
  ui.find('[data-action="player-subtitle"][data-value="-1"]').click();
  ui.event("volumechange");
  assert.equal(fr.mode, "disabled");
  video.volume = 1;
  mute(false);
  mute(true);
  assert.equal(fr.mode, "disabled");
  ui.find("#pl-subs-btn").click();
  ui.find('[data-action="player-subtitle"][data-value="0"]').click();
  ui.press("captions");
  ui.event("seeked");
  ui.at(21);
  assert.equal(en.mode, "showing");
  assert.equal(fr.mode, "disabled");
});

test("unloaded tracks never trigger requests and delayed track policy cannot adopt a temporary selection", async t => {
  const ui = await fixture(t);
  const unloaded = { ...track("fr"), cues: null };
  const video = await ui.play({}, [unloaded]);
  ui.open();
  assert.ok(!ui.visible("captions"));
  assert.ok(!ui.visible("mute"));
  const en = track();
  video.textTracks.push(en);
  ui.event("loadedmetadata");
  ui.press("captions");
  ui.event("seeked");
  assert.equal(en.mode, "showing");
  ui.event("loadedmetadata");
  assert.equal(en.mode, "showing");
  ui.at(21);
  assert.equal(en.mode, "disabled");
  ui.press("captions");
  const stale = ui.button("mute");
  ui.profiles.setActiveProfile("second");
  assert.equal(en.mode, "disabled");
  stale.click();
  video.muted = true;
  ui.event("volumechange");
  assert.equal(en.mode, "disabled");
});

test("a failed rewind, an external subtitle decision and source replacement release only the borrowed track", async t => {
  const ui = await fixture(t);
  const fr = track("fr"), en = track();
  const video = await ui.play({}, [fr, en]);
  Object.defineProperty(video, "currentTime", { configurable: true, get: () => 20, set() { throw Error(); } });
  ui.press("captions");
  assert.equal(fr.mode, "disabled");
  Object.defineProperty(video, "currentTime", { writable: true, value: 20 });
  ui.press("captions");
  ui.event("seeked");
  en.mode = "showing";
  ui.at(15);
  assert.equal(en.mode, "showing");
  assert.equal(fr.mode, "disabled");
  en.mode = "disabled";
  ui.press("captions");
  const old = ui.button("a");
  await ui.play();
  old.click();
  assert.equal(fr.mode, "disabled");
  ui.open();
  assert.equal(ui.visible("clear"), false);
});

test("only a genuine paused frame operation is exposed, and a delayed step cannot repeat or retarget", async t => {
  const ui = await fixture(t);
  const video = await ui.play();
  video.pause();
  ui.open();
  assert.ok(!ui.visible("frame"));
  let calls = 0;
  const pending = Promise.withResolvers();
  video.seekToNextFrame = () => { calls++; return pending.promise; };
  await video.play();
  ui.event("timeupdate");
  assert.ok(!ui.visible("frame"));
  video.pause();
  ui.press("frame");
  ui.button("frame").click();
  assert.equal(calls, 1);
  const replacement = await ui.play();
  pending.reject(Error("late"));
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(replacement.currentTime, 20);
});

test("TV OK, arrows, held keys and gamepad can reach Replay without leaving the player", async t => {
  const ui = await fixture(t);
  document.documentElement.classList.add("tv");
  await ui.play();
  ui.find("#pl-settings-btn").click();
  assert.ok(ui.visible("tools"));
  ui.button("tools").focus();
  document.activeElement.dispatchEvent(keydown("Select"));
  assert.ok(ui.visible("a"));
  ui.button("a").focus();
  document.activeElement.dispatchEvent(keydown("Enter"));
  ui.open();
  ui.button("clear").focus();
  document.activeElement.dispatchEvent(keydown("Enter", { repeat: true }));
  assert.ok(ui.visible("clear"));
  assert.ok(ui.player.handlePlayerGamepad({ action: "select", repeat: false, multiplier: 1 }));
  assert.equal(ui.visible("clear"), false);
  assert.ok(ui.player.dismissPlayerSurface());
});

test("a delayed repeat stays cancellable and cannot restart after Clear", async t => {
  const ui = await fixture(t);
  const video = await ui.play();
  ui.press("a");
  ui.at(40);
  let time = 40, tries = 0;
  Object.defineProperty(video, "currentTime", { configurable: true, get: () => time,
    set() { tries++; video.seeking = true; } });
  ui.press("b");
  ui.press("clear");
  assert.equal(ui.visible("clear"), false);
  video.seeking = false;
  time = 20;
  ui.event("seeked");
  time = 40;
  ui.event("timeupdate");
  assert.equal(tries, 1);
});

test("an interrupted or lost caption seek restores a hidden track and does not leak through a timer", async t => {
  const ui = await fixture(t);
  const fr = track("fr");
  const video = await ui.play({}, [fr]);
  fr.mode = "hidden";
  ui.press("captions");
  video.seeking = true;
  ui.event("seeking");
  const deadline = [...ui.timers.values()].findLast(job => job.ms === 15000);
  assert.ok(deadline);
  deadline.fn();
  assert.equal(fr.mode, "hidden");
  video.seeking = false;
  ui.event("seeked");
  ui.press("captions");
  assert.equal(fr.mode, "showing");
  deadline.fn();
  assert.equal(fr.mode, "showing", "retired timeout cannot cancel a later rewind");
  ui.event("ended");
  assert.equal(fr.mode, "hidden");
});

test("a finite sliding window never receives marks, closed captions or a frame action", async t => {
  const ui = await fixture(t);
  const video = await ui.play({}, [track()]);
  video.seekable = { length: 1, start: () => 12, end: () => 300 };
  video.seekToNextFrame = async () => {};
  video.pause();
  ui.open();
  assert.equal(ui.visible("tools"), false);
});

test("frame success and failure use the native step result and keep pause intact", async t => {
  const ui = await fixture(t);
  const video = await ui.play();
  video.pause();
  let attempts = 0;
  video.seekToNextFrame = async () => {
    if (attempts++) throw Error("unavailable");
    video.currentTime = 20.078;
  };
  ui.press("frame");
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(video.currentTime, 20.078);
  assert.equal(video.paused, true);
  ui.press("frame");
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(ui.visible("frame"), false);
  assert.match(ui.find("[data-replay-status]").textContent, /unavailable/);
});

test("a temporary mode cannot become the series selection or survive a source handoff", async t => {
  const ui = await fixture(t);
  const fr = track("fr");
  const video = await ui.play({ seriesSubtitleCurrent: () => true, subtitleEpisode: { season: 1, episode: 2 },
    fallbacks: ["https://movie.invalid/v.mp4", "https://movie.invalid/backup.mp4"] }, [fr]);
  ui.press("mute");
  video.muted = true;
  ui.event("volumechange");
  assert.equal(fr.mode, "showing");
  ui.find("#pl-subs-btn").click();
  assert.equal(ui.find('[data-action="player-series-remember"]'), null);
  ui.event("error");
  const replacement = ui.find("video");
  assert.notEqual(video, replacement);
  assert.equal(fr.mode, "disabled");
  const next = track("fr");
  replacement.textTracks.push(next);
  replacement.muted = true;
  ui.event("loadedmetadata");
  ui.event("volumechange");
  assert.equal(next.mode, "disabled");
});

test("a viewer's parsed file can be borrowed without a second load, timing mount or persisted selection", async t => {
  const ui = await fixture(t);
  const video = await ui.play();
  const file = new File(["1\n00:00:10,000 --> 00:00:14,000\nLine\n\n"], "local.srt");
  const input = ui.find("#pl-subfile");
  input.files = [file];
  input.dispatchEvent(new FakeEvent("change"));
  const end = Date.now() + 2000;
  while (!video.textTracks.length && Date.now() < end) await new Promise(resolve => setImmediate(resolve));
  assert.equal(video.textTracks.length, 1);
  ui.find("#pl-subs-btn").click();
  ui.find('[data-action="player-subtitle"][data-value="-1"]').click();
  const element = ui.find("track"), original = element.src;
  const stored = [...localStorage.values].filter(([key]) => /subtitle|timing|settings/.test(key));
  assert.equal(element.track.mode, "disabled");
  ui.press("captions");
  ui.event("seeked");
  assert.equal(element.track.mode, "showing");
  assert.equal(element.src, original);
  assert.equal(ui.player.__playerTestHooks.subtitleTimingSnapshot().active, null);
  ui.at(20);
  assert.equal(element.track.mode, "disabled");
  assert.deepEqual([...localStorage.values].filter(([key]) => /subtitle|timing|settings/.test(key)), stored);
  ui.press("captions");
  element.readyState = 3;
  element.dispatchEvent(new FakeEvent("error"));
  assert.equal(element.track.mode, "disabled");
});

test("a disappearing seek window releases borrowed captions, marks and any pending replay", async t => {
  const ui = await fixture(t);
  const fr = track("fr");
  const video = await ui.play({}, [fr]);
  ui.press("a");
  ui.press("captions");
  ui.event("seeked");
  assert.equal(fr.mode, "showing");
  video.seekable = { length: 0 };
  ui.event("progress");
  assert.equal(fr.mode, "disabled");
  video.seekable = { length: 1, start: () => 0, end: () => 1800 };
  ui.open();
  assert.ok(!ui.visible("clear"));
});

test("a frame operation that never completes retires only the frame command", async t => {
  const ui = await fixture(t);
  const video = await ui.play();
  video.pause();
  const gate = Promise.withResolvers();
  video.seekToNextFrame = () => gate.promise;
  const prior = new Set(ui.timers.keys());
  ui.press("frame");
  for (const [id, task] of ui.timers) if (!prior.has(id)) task.fn();
  assert.ok(!ui.visible("frame"));
  ui.press("a");
  gate.resolve();
  await new Promise(resolve => setImmediate(resolve));
  assert.ok(ui.visible("clear"));
});

test("replay never guesses an alternate language when the viewer allows only a preferred track", async t => {
  const ui = await fixture(t);
  ui.settings.updateSettings({ subOnlyPreferred: true });
  const video = await ui.play({}, [track("de")]);
  ui.open();
  assert.equal(ui.visible("captions"), false);
  const foreign = document.createElement("track");
  foreign.kind = "subtitles";
  foreign.srclang = "fr";
  foreign.src = "https://caption.invalid/fr.vtt";
  foreign.track.cues = [{ startTime: 1, endTime: 40, text: "Line" }];
  video.appendChild(foreign);
  ui.event("loadedmetadata");
  assert.equal(ui.visible("captions"), false);
});

test("a playlist must affirm VOD and a caption rendition cannot start a new download", async t => {
  const ui = await fixture(t);
  let playlist;
  globalThis.ReplayTestPlaylist = class {
    static isSupported() { return true; }
    static Events = { AUDIO_TRACKS_UPDATED: "audio", MEDIA_ATTACHED: "attached", ERROR: "error" };
    latestLevelDetails = { live: true };
    audioTracks = [];
    on() {}
    loadSource(url) { this.url = url; }
    attachMedia(media) { this.media = media; playlist = this; media.src = "blob:playlist"; }
    destroy() {}
  };
  t.after(() => { delete globalThis.ReplayTestPlaylist; });
  const video = await ui.play({}, [track("fr")], "https://movie.invalid/movie.m3u8");
  ui.open();
  assert.equal(ui.visible("tools"), false);
  playlist.latestLevelDetails.live = false;
  ui.event("progress");
  ui.press("a");
  assert.ok(!ui.visible("captions"));
  playlist.latestLevelDetails.live = true;
  ui.at(40);
  assert.equal(ui.visible("tools"), false);
  assert.equal(video.currentTime, 40);
});

test("an explicit subtitle preference change immediately retires temporary captions", async t => {
  const ui = await fixture(t);
  const fr = track("fr");
  await ui.play({}, [fr]);
  ui.press("captions");
  ui.event("seeked");
  ui.settings.updateSettings({ subtitleLang: "de", subOnlyPreferred: true });
  assert.equal(fr.mode, "disabled");
});

test("a retired source veto disables all replay actions even with media still buffered", async t => {
  const ui = await fixture(t);
  let allowed = true;
  const fr = track("fr");
  await ui.play({ replayEligible: () => allowed }, [fr]);
  ui.press("captions");
  ui.event("seeked");
  allowed = false;
  ui.at(12);
  ui.open();
  assert.equal(fr.mode, "disabled");
  assert.ok(!ui.visible("tools"));
});

test("a new repeat ending before a caption replay would finish cannot pin captions on indefinitely", async t => {
  const ui = await fixture(t);
  const fr = track("fr");
  await ui.play({}, [fr]);
  ui.press("captions");
  ui.event("seeked");
  ui.at(12);
  ui.press("a");
  ui.at(15);
  ui.press("b");
  ui.event("seeked");
  assert.equal(fr.mode, "disabled");
});

test("caption replay at a paused overshoot of B must reach its original playhead", async t => {
  const ui = await fixture(t);
  const fr = track("fr");
  const video = await ui.play({}, [fr]);
  ui.press("a");
  ui.at(40);
  ui.press("b");
  ui.event("seeked");
  video.pause();
  ui.at(40.8);
  ui.press("captions");
  ui.event("seeked");
  assert.equal(fr.mode, "showing");
  await video.play();
  ui.at(40.1);
  assert.equal(video.currentTime, 40.1);
  ui.at(40.8);
  assert.equal(fr.mode, "disabled");
  ui.open();
  assert.ok(!ui.visible("clear"));
});

async function installedReplay(t) {
  const ui = await fixture(t);
  const files = [{ lang: "zh-Hans" }, { lang: "zh-Hant", forcedLines: true }, { lang: "en" }]
    .map((row, id) => ({ ...row, id: String(id), url: "https://captions.invalid/" + id + ".srt" }));
  let granted = true;
  const load = t.mock.method(globalThis, "fetch", async url => {
    assert.ok(files.some(file => file.url === String(url)));
    return new Response("1\n00:00:10,000 --> 00:00:15,000\nLine\n\n");
  });
  ui.settings.updateSettings({ subtitleLang: "zh-Hant", subtitleFallbackLang: "en", subtitlesMode: "off" });
  const video = await ui.play({ subtitleChoiceCurrent: () => granted, subtitles: Promise.resolve(files) });
  const end = Date.now() + 2000;
  while (video.textTracks.length < files.length && Date.now() < end) await new Promise(resolve => setImmediate(resolve));
  assert.equal(video.textTracks.length, files.length);
  t.after(() => assert.equal(load.mock.callCount(), files.length, "Replay never downloads a file"));
  return { ...ui, video, revoke: () => { granted = false; },
    showing: () => video.textTracks.filter(track => track.mode === "showing").map(track => track.language) };
}

test("temporary installed subtitles use the dialogue fallback and respect the advertised script and role", async t => {
  const ui = await installedReplay(t);
  ui.press("captions");
  ui.event("seeked");
  assert.deepEqual(ui.showing(), ["en"]);
  ui.at(20);
  const [other, forced] = ui.video.textTracks;
  other.language = "zh-Hant";
  forced.label = "Dialogue";
  ui.press("captions");
  ui.event("seeked");
  assert.deepEqual(ui.showing(), ["en"], "browser metadata cannot override the installed listing");
});

for (const action of ["captions", "mute"]) test("a retired listing ends temporary installed subtitles during " + action, async t => {
  const ui = await installedReplay(t);
  ui.video.muted = action === "mute";
  ui.press(action);
  ui.event("seeked");
  assert.equal(ui.showing().length, 1);
  ui.revoke();
  ui.at(action === "mute" ? 21 : 12);
  assert.deepEqual(ui.showing(), []);
  ui.open();
  assert.ok(!ui.visible("captions") && !ui.visible("mute"));
  assert.ok(ui.visible("a"), "the video itself is still authorized");
});

test("returning to the same temporary viewer retires repeat and borrowed captions", async t => {
  const ui = await fixture(t, true);
  const en = track("en");
  assert.equal(ui.profiles.activeProfile().kids, true);
  const video = await ui.play({}, [en]);
  ui.open();
  ui.press("a"); ui.at(35); ui.press("b"); ui.event("seeked");
  video.muted = true;
  ui.press("mute");
  assert.equal(en.mode, "showing");
  const key = "vortx.web.activeProfile.v1";
  localStorage.setItem(key, "second");
  localStorage.setItem(key, "first");
  for (const newValue of ["second", "first"]) {
    window.dispatchEvent(Object.assign(new Event("storage"), { key, newValue }));
  }
  assert.equal(en.mode, "disabled");
  assert.equal(ui.find("video"), null, "a round trip through another profile retires the mounted file");
  // Late events from the detached element must not reactivate the loop or captions.
  await video.play();
  video.currentTime = 35.1;
  video.dispatchEvent(new FakeEvent("timeupdate"));
  assert.equal(video.currentTime, 35.1);
  assert.equal(en.mode, "disabled");
  assert.equal(ui.visible("tools"), false);
});

function sceneEditor(ui) {
  ui.open();
  const get = action => ui.find('[data-scene="' + action + '"]');
  assert.ok(get("tools") && !get("tools").closest("[hidden]"), "scene controls available");
  const click = action => { const button = get(action); assert.ok(button && !button.closest("[hidden]"), action); button.focus(); button.click(); };
  if (get("tools").getAttribute("aria-expanded") !== "true") click("tools");
  const save = (start, end, kind) => {
    get("start").value = String(start); get("end").value = String(end); click(kind);
  };
  return { get, click, save };
}

test("personal scenes validate, edit, undo and only persist the opaque file's opt-in", async t => {
  const ui = await fixture(t);
  const video = await ui.play();
  const { save, get, click } = sceneEditor(ui);
  const keys = () => [...localStorage.values.keys()].filter(key => key.startsWith("vortx.web.scene-care."));
  for (const [start, end] of [[-1, 5], [25, 25], [40, 25], ["1:65", "2:40"], [1, 2000], ["", 10], [30, "NaN"]]) {
    save(start, end, "warn"); assert.equal(keys().length, 0);
  }
  save("0:30", "0:40.5", "mute");
  assert.equal(keys().length, 1);
  assert.doesNotMatch(keys()[0] + localStorage.getItem(keys()[0]), /episode|https|\.invalid|Title|series/);
  save(33, 41, "skip");
  assert.match(get("status").textContent, /overlap/i);
  click("edit-0");
  save(31, 38, "mute");
  click("remove-0");
  assert.equal(keys().length, 0);
  click("undo");
  ui.player.dismissPlayerSurface();
  ui.at(30); assert.equal(video.muted, false);
  ui.at(31); assert.equal(video.muted, true);
  ui.event("volumechange");
  assert.equal(JSON.parse(localStorage.getItem("vortx.web.player.volume.v2")).muted, false);
  ui.at(38); assert.equal(video.muted, false);
  const other = await ui.play({ item: { ...ui.item, resumeId: "episode-b" } });
  ui.at(32); assert.equal(other.muted, false);
  const mirror = await ui.play({}, [], "https://movie.invalid/other.mp4");
  ui.at(32); assert.equal(mirror.muted, false);
  const same = await ui.play();
  ui.at(32); assert.equal(same.muted, true);
  sceneEditor(ui).click("toggle");
  assert.equal(same.muted, false);
  ui.at(33); assert.equal(same.muted, false);
});

test("personal scenes release their own mute on seek, output and profile changes and never contest the viewer", async t => {
  const ui = await fixture(t);
  const video = await ui.play();
  sceneEditor(ui).save(30, 40, "mute");
  ui.player.dismissPlayerSurface();
  video.muted = true; ui.at(31); ui.at(41); assert.equal(video.muted, true);
  video.muted = false; ui.at(30); assert.equal(video.muted, true);
  ui.find("#pl-mute").click(); ui.event("volumechange");
  ui.at(33); assert.equal(video.muted, false);
  ui.at(42); ui.at(31); assert.equal(video.muted, true);
  ui.at(65, "seeking"); assert.equal(video.muted, false);
  ui.at(31, "seeked"); assert.equal(video.muted, true);
  document.pictureInPictureElement = video; ui.event("enterpictureinpicture"); assert.equal(video.muted, false);
  document.pictureInPictureElement = null; ui.event("leavepictureinpicture"); ui.at(33); assert.equal(video.muted, true);
  ui.profiles.setActiveProfile("second"); assert.equal(video.muted, false);
  ui.profiles.setActiveProfile("first"); ui.at(34); assert.equal(video.muted, false);
  assert.ok(!ui.find('[data-scene="tools"]') || ui.find('[data-scene="tools"]').closest("[hidden]"));
});

test("personal skip yields to seeks, repeat, protected chapters, provider segments and credits", async t => {
  const ui = await fixture(t);
  const video = await ui.play({ skipSegments: [{ kind: "intro", start: 80, end: 95 }] },
    [{ kind: "chapters", mode: "hidden", cues: [{ text: "Post credits scene", startTime: 55, endTime: 60 }] }]);
  const scene = sceneEditor(ui);
  for (const start of [30, 50, 76, 1740]) scene.save(start, start + 12, "skip");
  ui.player.dismissPlayerSurface();
  ui.at(31, "seeking"); ui.event("seeked"); ui.at(32); assert.equal(video.currentTime, 32);
  ui.at(29); ui.at(30); assert.equal(video.currentTime, 42);
  ui.at(51); assert.equal(video.currentTime, 51);
  ui.at(77); assert.equal(video.currentTime, 77);
  ui.at(1741); assert.equal(video.currentTime, 1741);
  ui.at(27); ui.press("a"); ui.at(46); ui.press("b"); ui.event("seeked");
  ui.player.dismissPlayerSurface(); ui.at(31); assert.equal(video.currentTime, 31);
});

test("personal caption masks keep markup, cue timing and unrelated edits, including on retirement", async t => {
  const ui = await fixture(t);
  window.CustomEvent = FakeEvent;
  const a = { startTime: 10, endTime: 48, text: "<v Red><i>RED!</i> redder &amp; café, 猫" };
  const b = { startTime: 48, endTime: 61, text: "Red" };
  const original = a.text;
  const captions = { ...track(), cues: [a, b], activeCues: [a] };
  const video = await ui.play({}, [captions]);
  captions.mode = "showing";
  let changes = 0;
  video.addEventListener("vortx:scene-mask", () => { changes++; });
  const { get, click } = sceneEditor(ui);
  get("words").value = "red, café, 猫"; click("apply");
  assert.equal(a.text, "<v Red><i>•••!</i> redder &amp; •••, •••");
  assert.deepEqual([a.startTime, a.endTime, captions.mode], [10, 48, "showing"]);
  b.text = "A later viewer edit";
  click("clear");
  assert.equal(a.text, original); assert.equal(b.text, "A later viewer edit");
  get("words").value = "RED"; click("apply");
  assert.notEqual(a.text, original);
  ui.player.close(); assert.equal(a.text, original); assert.equal(video.muted, false);
  assert.equal(changes, 4);
});

test("personal scene controls are absent for Kids, private playback, live and unidentified episodes", async t => {
  for (const kids of [false, true]) {
    const ui = await fixture(t, kids);
    for (const options of kids ? [{}] : [{ live: true }, { item: { ...ui.item, resumeId: ui.item.id } }, { privatePlayback: true }]) {
      await ui.play(options);
      ui.open();
      assert.ok(!ui.find('[data-scene="tools"]') || ui.find('[data-scene="tools"]').closest("[hidden]"));
    }
  }
});

test("personal scene list changes never opt a disabled plan back in", async t => {
  const ui = await fixture(t);
  const video = await ui.play();
  const scene = sceneEditor(ui);
  scene.save("30", "40", "mute");
  scene.click("toggle");
  scene.click("clear");
  scene.save("41", "50", "warn");
  ui.player.dismissPlayerSurface();
  ui.at(31);
  assert.equal(video.muted, false);
});

test("personal scenes yield to a deliberate zero volume even if the picture is already muted", async t => {
  const ui = await fixture(t);
  const video = await ui.play();
  sceneEditor(ui).save(30, 40, "mute");
  ui.player.dismissPlayerSurface();
  ui.at(32); assert.equal(video.muted, true);
  const slider = ui.find("#pl-vol");
  slider.value = "0"; slider.dispatchEvent(new FakeEvent("input"));
  ui.event("volumechange"); ui.at(42);
  assert.equal(video.muted, true);
  assert.equal(JSON.parse(localStorage.getItem("vortx.web.player.volume.v2")).muted, true);
});

test("personal scene D-pad traversal reaches time and word inputs, then returns to a button", async t => {
  const ui = await fixture(t);
  document.documentElement.classList.add("tv");
  await ui.play();
  const {get} = sceneEditor(ui);
  for (const [from, to] of [["tools","start"], ["start","start-now"], ["start-now","end"], ["skip","words"], ["words","apply"]]) {
    get(from).focus();
    get(from).dispatchEvent(keydown("ArrowDown"));
    assert.equal(document.activeElement?.getAttribute("data-scene"), to);
  }
});

test("personal warnings appear only in their range and clear on exit without changing playback", async t => {
  const ui = await fixture(t);
  const video = await ui.play();
  const scene = sceneEditor(ui);
  scene.save(29, 37, "warn");
  ui.player.dismissPlayerSurface();
  assert.equal(ui.find(".pl-flash"), null);
  ui.at(29);
  assert.match(ui.find(".pl-flash").textContent, /personal warning/i);
  assert.equal(ui.find(".pl-flash").getAttribute("role"), "status");
  assert.equal(video.muted, false);
  assert.equal(video.currentTime, 29);
  ui.at(37); assert.equal(ui.find(".pl-flash"), null);
});

test("personal mute never restores over a fast manual unmute and remute before queued volume events", async t => {
  const ui = await fixture(t);
  const video = await ui.play();
  sceneEditor(ui).save(20, 28, "mute");
  ui.player.dismissPlayerSurface();
  ui.at(23); assert.equal(video.muted, true);
  ui.find("#pl-mute").click(); ui.find("#pl-mute").click();
  ui.event("volumechange");
  ui.at(29); assert.equal(video.muted, true);
});

test("personal scene edits outside an active mute respect a viewer's unmute for that visit", async t => {
  const ui = await fixture(t);
  const video = await ui.play();
  sceneEditor(ui).save(30, 40, "mute"); ui.player.dismissPlayerSurface();
  ui.at(33);
  ui.find("#pl-mute").click(); ui.event("volumechange");
  assert.equal(video.muted, false);
  const scene = sceneEditor(ui);
  scene.save(48, 54, "warn");
  assert.equal(video.muted, false);
  scene.get("words").value = "blue"; scene.click("apply");
  assert.equal(video.muted, false);
  ui.at(42); ui.at(33); assert.equal(video.muted, true);
});

test("personal scenes retain manual audio decisions through a transient buffer underrun", async t => {
  const ui = await fixture(t);
  const video = await ui.play();
  sceneEditor(ui).save(30, 40, "mute"); ui.player.dismissPlayerSurface();
  ui.at(32); assert.equal(video.muted, true);
  ui.find("#pl-mute").click();
  video.readyState = 1; ui.at(32.1);
  video.readyState = 4; ui.event("playing");
  assert.equal(video.muted, false);
});

test("profile anime and SDH choices reach the mounted player and retire on another title", async t => {
  const ui = await fixture(t);
  const realm = "?auth-fixture=replay-" + serial;
  const { viewerLocal } = await import("./viewerLocal.ts" + realm);
  const { trackEditor, titleTracks } = await import("./trackPreferences.ts" + realm);
  const editor = trackEditor(viewerLocal("track-preferences"));
  assert.ok(editor?.save("animeAudio", "ja"));
  assert.ok(editor.save("animeSubtitle", "en-GB"));
  assert.ok(editor.save("sdh", "prefer"));
  ui.settings.updateSettings({ audioLang: "fr", subtitleLang: "fr", subtitlesMode: "off" });
  const videoFor = async meta => {
    const video = await ui.play({ titleTracks: titleTracks(meta) }, [
      track("en-GB"), { ...track("eng_GB"), label: "English [SDH]" }, track("fr"),
    ]);
    video.audioTracks = [{ language: "fr", enabled: true }, { language: "jpn", enabled: false }];
    ui.event("loadedmetadata");
    return video;
  };
  const identified = { type: "series", id: "kitsu:12", name: "A" };
  const off = await videoFor(identified);
  assert.equal(off.audioTracks[1].enabled, true);
  assert.equal(off.textTracks.some(row => row.mode === "showing"), false, "a language alone cannot turn on subtitles");
  assert.ok(editor.save("animeMode", "always"));
  const anime = await videoFor(identified);
  assert.deepEqual(anime.textTracks.map(row => row.mode), ["disabled", "showing", "disabled"]);
  assert.ok(editor.save("sdh", "avoid"));
  const next = await videoFor({ type: "series", id: "tt1", genres: ["Anime"] });
  assert.deepEqual(next.textTracks.map(row => row.mode), ["showing", "disabled", "disabled"]);
  const unrelated = await videoFor({ type: "series", id: "tt2", genres: ["Animation"], name: "Anime" });
  assert.equal(unrelated.audioTracks[0].enabled, true);
  assert.equal(unrelated.textTracks.some(row => row.mode === "showing"), false);
  localStorage.setItem("vortx.web.activeProfile.v1", "second");
  assert.equal(editor.save("animeAudio", "fr"), false);
  const second = trackEditor(viewerLocal("track-preferences"));
  assert.ok(second);
  assert.equal(second.values.animeAudio, "");
});

test("anime full captions and temporary replay skip signs and commentary but leave them selectable", async t => {
  const ui = await fixture(t);
  const realm = "?auth-fixture=replay-" + serial;
  const { viewerLocal } = await import("./viewerLocal.ts" + realm);
  const { trackEditor } = await import("./trackPreferences.ts" + realm);
  const editor = trackEditor(viewerLocal("track-preferences"));
  assert.ok(editor?.save("animeSubtitle", "en-GB"));
  assert.ok(editor.save("animeMode", "always"));
  const mixed = () => [
    { ...track("en-GB"), kind: "forced", label: "Signs" },
    { ...track("en-GB"), label: "Director commentary" },
    track("eng_GB"),
  ];
  const options = { titleTracks: { anime: true, original: "" }, subtitleChoiceCurrent: () => true };
  const video = await ui.play(options, mixed());
  assert.deepEqual(video.textTracks.map(row => row.mode), ["disabled", "disabled", "showing"]);
  ui.find("#pl-subs-btn").click();
  const buttons = [...ui.find("#pl-menu-subs").querySelectorAll('[data-action="player-subtitle"]')];
  buttons.find(row => row.textContent.includes("commentary")).click();
  ui.event("loadedmetadata");
  assert.deepEqual(video.textTracks.map(row => row.mode), ["disabled", "showing", "disabled"]);
  assert.ok(editor.save("animeMode", "off"));
  const replay = await ui.play(options, mixed());
  ui.press("captions");
  assert.deepEqual(replay.textTracks.map(row => row.mode), ["disabled", "disabled", "showing"]);
});

test("protected playback explains why the second caption file is unavailable", async t => {
  const ui = await fixture(t);
  const video = await ui.play({}, [track("fr")]);
  video.mediaKeys = {};
  ui.find("#pl-subs-btn").click();
  assert.match(ui.find("#pl-menu-subs").textContent, /second captions.*unavailable.*protected/i);
});

test("SDH preference refines a browser default in its own language without a primary preference", async t => {
  const ui = await fixture(t);
  const realm = "?auth-fixture=replay-" + serial;
  const { viewerLocal } = await import("./viewerLocal.ts" + realm);
  const { trackEditor } = await import("./trackPreferences.ts" + realm);
  assert.ok(trackEditor(viewerLocal("track-preferences"))?.save("sdh", "prefer"));
  ui.settings.updateSettings({ subtitleLang: "", subtitlesMode: "always" });
  const video = await ui.play({ subtitleChoiceCurrent: () => true }, [
    track("fr", "showing"), { ...track("en"), label: "English CC" }, { ...track("fr"), label: "French SDH" },
  ]);
  assert.deepEqual(video.textTracks.map(row => row.mode), ["disabled", "disabled", "showing"]);
});

test("only the selected live channel with a live media clock can send time to Stats", async t => {
  const ui = await fixture(t);
  let playlist, at = Date.now(), elapsed = 0, watched = 0;
  t.mock.method(Date, "now", () => at);
  t.mock.method(performance, "now", () => elapsed);
  globalThis.ReplayTestPlaylist = class {
    static isSupported() { return true; }
    static Events = { AUDIO_TRACKS_UPDATED: "audio", MEDIA_ATTACHED: "attached", ERROR: "error", FRAG_LOADED: "fragment" };
    latestLevelDetails = { live: true };
    audioTracks = [];
    on(name, fn) { if (name === "fragment") this.onFragment = fn; }
    loadSource(url) { this.url = url; }
    attachMedia(media) { this.media = media; playlist = this; media.src = "blob:playlist"; }
    destroy() {}
  };
  t.after(() => { delete globalThis.ReplayTestPlaylist; });
  const options = { live: true, item: { type: "tv", id: "news", resumeId: "news", name: "News" },
    liveChannel: () => undefined, liveWatchTime: (_at, duration) => { watched += duration; return true; } };
  const launch = async overrides => {
    const video = await ui.play({ ...options, ...overrides }, [], "https://news.invalid/channel.m3u8");
    video.paused = false;
    ui.event("playing");
    return video;
  };
  const tick = video => {
    elapsed += 2000;
    at += 2000;
    video.currentTime += 2;
    video.dispatchEvent(new FakeEvent("timeupdate"));
  };
  const first = await launch();
  tick(first);
  assert.equal(watched, 2000);
  playlist.latestLevelDetails.live = false;
  tick(first);
  assert.equal(watched, 2000);
  playlist.latestLevelDetails.live = true;
  playlist.onFragment?.("fragment", { networkDetails: { getResponseHeader: name => name === "X-Private" ? "true" : null } });
  tick(first);
  tick(first);
  assert.equal(watched, 2000, "a private response vetoes later samples even on a clear live station");
  for (const veto of ["X-Visible", "X-Available", "replace"]) {
    const next = await launch();
    if (veto === "replace") {
      next.currentSrc = next.src = "blob:another-station";
      ui.event("emptied");
      ui.event("playing");
    } else {
      playlist.onFragment("fragment", { networkDetails: { getResponseHeader: key => key === veto ? "false" : null } });
    }
    tick(next);
    tick(next);
    assert.equal(watched, 2000, veto);
  }
  for (const change of [{ live: false }, { liveChannel: undefined }, { startSeconds: 5 }, { item: ui.item }]) {
    tick(await launch(change));
    assert.equal(watched, 2000);
  }
  tick(first);
  ui.player.close();
  tick(first);
  assert.equal(watched, 2000);
  assert.ok(![...localStorage.values].some(([key]) => key.startsWith("vortx.web.cw.") || key.startsWith("vortx.history.")));
});

test("a finite live link keeps its explicit start without using a saved VOD position", async t => {
  const ui = await fixture(t);
  await ui.player.play("https://news.invalid/window.mp4", "News", { live: true, item: ui.item, startSeconds: 75 });
  ui.event("loadedmetadata");
  assert.equal(ui.find("video").currentTime, 75);
  ui.event("timeupdate");
  ui.event("ended");
  ui.player.close();
  assert.ok(![...localStorage.values].some(([key]) => key.startsWith("vortx.web.cw.") || key.startsWith("vortx.history.")));
});

function rewind(ui, control = "#pl-rew") {
  if (!ui.find("#pl-menu-settings").hidden) ui.player.dismissPlayerSurface();
  ui.find(control).click();
}

test("Subtitles on rewind is per viewer, on by default and only borrows on confirmed manual landings", async t => {
  const ui = await fixture(t);
  document.documentElement.classList.add("tv");
  const en = track(), fr = track("fr");
  const video = await ui.play({}, [en, fr]);
  ui.open();
  const toggle = ui.button("rewind");
  assert.ok(ui.visible("rewind"));
  assert.equal(toggle.getAttribute("role"), "menuitemcheckbox");
  assert.equal(toggle.getAttribute("aria-checked"), "true");
  assert.match(toggle.textContent, /Subtitles on rewind/);
  toggle.click();
  assert.equal(toggle.getAttribute("aria-checked"), "false");
  rewind(ui); ui.event("seeked");
  assert.equal(fr.mode, "disabled");
  ui.open();
  toggle.focus();
  toggle.dispatchEvent(keydown("Select"));
  assert.equal(document.activeElement, toggle);
  assert.equal(toggle.getAttribute("aria-checked"), "true");
  toggle.dispatchEvent(keydown("Enter", { repeat: true }));
  assert.equal(toggle.getAttribute("aria-checked"), "true");
  const settings = ui.settings.getSettings();
  ui.at(60); ui.at(50, "seeking"); ui.event("seeked");
  assert.equal(fr.mode, "disabled", "an unowned backward seek does not qualify");
  fr.mode = "hidden";
  rewind(ui);
  assert.equal(video.currentTime, 50 - settings.skipStep);
  ui.event("seeking"); ui.event("timeupdate");
  assert.equal(fr.mode, "hidden", "a moving clock is not a receipt");
  ui.event("seeked");
  assert.equal(fr.mode, "showing");
  assert.equal(en.mode, "disabled");
  video.pause();
  video.playbackRate = 2;
  ui.event("ratechange");
  ui.at(44);
  assert.equal(fr.mode, "showing");
  rewind(ui); ui.event("seeked");
  ui.at(49.99);
  assert.equal(fr.mode, "showing");
  ui.at(50);
  assert.equal(fr.mode, "hidden");
  assert.deepEqual(ui.settings.getSettings(), settings);
  assert.equal(video.playbackRate, 2);
  assert.ok(video.paused);
  const next = track("fr");
  await ui.play({}, [next]);
  ui.open();
  assert.equal(ui.button("rewind").getAttribute("aria-checked"), "true");
  rewind(ui); ui.event("seeked");
  assert.equal(next.mode, "showing");
  ui.profiles.setActiveProfile("second");
  assert.equal(next.mode, "disabled");
  await ui.play({}, [track()]);
  ui.open();
  assert.equal(ui.button("rewind").getAttribute("aria-checked"), "true");
  ui.press("rewind");
  ui.profiles.setActiveProfile("first");
  await ui.play({}, [track()]);
  ui.open();
  assert.equal(ui.button("rewind").getAttribute("aria-checked"), "true");
});

test("Subtitles on rewind prefers the last eligible choice, respects Off, same-track picks, mute and explicit Replay", async t => {
  const ui = await fixture(t);
  const en = track(), fr = track("fr");
  const video = await ui.play({}, [en, fr]);
  const select = index => {
    ui.find("#pl-subs-btn").click();
    ui.find('[data-action="player-subtitle"][data-value="' + index + '"]').click();
  };
  select(0);
  rewind(ui); ui.event("seeked"); ui.at(25);
  assert.equal(en.mode, "showing", "an enabled track stays enabled");
  select(-1);
  rewind(ui); ui.event("seeked");
  assert.deepEqual([en.mode, fr.mode], ["showing", "disabled"]);
  select(0); ui.at(26);
  assert.equal(en.mode, "showing");
  select(-1); rewind(ui); select(-1); ui.event("seeked");
  assert.equal(en.mode, "disabled", "a newer Off wins while seeking");
  ui.at(60); rewind(ui); ui.event("seeked"); select(1); ui.at(65);
  assert.deepEqual([en.mode, fr.mode], ["disabled", "showing"]);
  select(-1); ui.press("mute"); video.muted = true; ui.event("volumechange");
  rewind(ui); ui.event("seeked"); ui.at(66);
  assert.equal(fr.mode, "showing");
  video.muted = false; ui.event("volumechange");
  assert.equal(fr.mode, "disabled");
  ui.press("captions"); ui.event("seeked");
  ui.press("rewind");
  assert.equal(fr.mode, "showing", "turning off automatic rewind must not cancel Replay");
  ui.at(66);
  assert.equal(fr.mode, "disabled");
});

test("Subtitles on rewind rejects seek errors, stale tracks, stale duration, jumps and late receipts", async t => {
  const ui = await fixture(t);
  const fr = track("fr");
  const video = await ui.play({}, [fr]);
  ui.at(40);
  rewind(ui);
  const deadline = [...ui.timers.values()].findLast(job => job.ms === 15000);
  assert.ok(deadline);
  deadline.fn(); ui.event("seeked");
  assert.equal(fr.mode, "disabled");
  ui.at(60); rewind(ui); ui.at(55, "seeked");
  assert.equal(fr.mode, "disabled");
  rewind(ui); video.duration++; ui.event("durationchange"); ui.event("seeked");
  assert.equal(fr.mode, "disabled");
  rewind(ui);
  const other = track();
  video.textTracks.splice(0, 1, other);
  ui.event("seeked");
  assert.equal(other.mode, "disabled", "a late fallback is not the requested track");
  ui.at(80); rewind(ui); ui.event("seeked"); deadline.fn();
  assert.equal(other.mode, "showing");
  rewind(ui, "#pl-ff"); ui.event("seeked");
  assert.equal(other.mode, "disabled");
  ui.at(0.75); rewind(ui); ui.event("seeked");
  assert.equal(other.mode, "disabled");
  ui.at(1); rewind(ui); ui.event("seeked");
  assert.equal(other.mode, "showing");
  ui.at(1);
  assert.equal(other.mode, "disabled");
  ui.at(70);
  Object.defineProperty(video, "currentTime", { configurable: true, get: () => 70, set() { throw Error("refused"); } });
  rewind(ui); ui.event("seeked");
  assert.equal(other.mode, "disabled");
  Object.defineProperty(video, "currentTime", { writable: true, value: 70 });
  rewind(ui); ui.item.resumeId = "replacement"; ui.event("seeked");
  assert.equal(other.mode, "disabled");
});

test("Subtitles on rewind accepts committed keyboard, scrub and gamepad seeks and ignores previews and chapters", async t => {
  const ui = await fixture(t);
  const sub = track();
  const video = await ui.play({}, [sub, { kind: "chapters", mode: "hidden", cues: [{ startTime: 51, endTime: 61 }] }]);
  ui.player.dismissPlayerSurface();
  const stage = ui.find(".pl-stage");
  ui.at(60);
  stage.focus();
  stage.dispatchEvent(keydown("j"));
  assert.equal(video.currentTime, 60);
  assert.equal(sub.mode, "disabled");
  stage.dispatchEvent(new FakeEvent("keyup", { key: "j", code: "KeyJ", bubbles: true }));
  [...ui.timers.values()].findLast(job => job.ms === 200).fn();
  ui.event("seeked");
  assert.equal(sub.mode, "showing");
  ui.at(60);
  const seek = ui.find("#pl-seek");
  seek.getBoundingClientRect = () => ({ left: 0, width: 1800 });
  seek.setPointerCapture = () => {};
  seek.releasePointerCapture = () => {};
  seek.hasPointerCapture = () => true;
  const pointer = (event, x) => seek.dispatchEvent(new FakeEvent(event, { button: 0, pointerId: 42, clientX: x }));
  pointer("pointerdown", 35); pointer("pointercancel", 35); ui.event("seeked");
  assert.equal(sub.mode, "disabled");
  pointer("pointerdown", 29); pointer("pointerup", 29); ui.event("seeked");
  assert.equal(sub.mode, "disabled", "31 seconds is not a short rewind");
  ui.at(60); pointer("pointerdown", 30); pointer("pointerup", 30); ui.event("seeked");
  assert.equal(sub.mode, "showing", "30 seconds qualifies");
  ui.at(60);
  assert.ok(ui.player.handlePlayerGamepad({ action: "previous", repeat: false, multiplier: 1 }));
  ui.event("seeked");
  assert.equal(sub.mode, "disabled");
  assert.ok(ui.player.handlePlayerGamepad({ action: "seekBack", repeat: false, multiplier: 1 }));
  ui.event("seeked");
  assert.equal(sub.mode, "showing");
});

test("Subtitles on rewind stays unavailable to private, kids, live, restricted and unloaded sources", async t => {
  for (const kids of [false, true]) {
    const ui = await fixture(t, kids);
    const cases = kids ? [[{}, track()]] : [[{ privatePlayback: true }, track()], [{ live: true }, track()],
      [{ replayEligible: () => false }, track()], [{}, { ...track(), cues: null }], [{}, { ...track(), label: "Commentary" }]];
    for (const [options, sub] of cases) {
      await ui.play(options, [sub]);
      ui.open();
      assert.ok(!ui.visible("rewind"));
    }
  }
});

test("Subtitles on rewind gives chapter commands priority and cannot be trapped behind B", async t => {
  const ui = await fixture(t);
  const sub = track();
  const video = await ui.play({}, [sub, { kind: "chapters", mode: "hidden", cues: [{ startTime: 40, endTime: 51 }] }]);
  ui.at(50); rewind(ui);
  video.currentTime = 50;
  assert.ok(ui.player.handlePlayerGamepad({ action: "previous", repeat: false, multiplier: 1 }));
  assert.equal(video.currentTime, 40);
  ui.event("seeking"); ui.event("seeked");
  assert.equal(sub.mode, "disabled");
  ui.at(20); ui.press("a"); ui.at(40); ui.press("b"); ui.event("seeked");
  video.pause(); ui.at(40.8, "pause"); rewind(ui); ui.event("seeked");
  assert.equal(sub.mode, "showing");
  await video.play(); ui.at(40.1);
  assert.equal(video.currentTime, 40.1);
  ui.at(40.8);
  assert.equal(sub.mode, "disabled");
});

test("Subtitles on rewind cancels before an encrypted picture and after a cross-tab opt-out", async t => {
  const ui = await fixture(t);
  const sub = track();
  await ui.play({}, [sub]);
  ui.press("rewind"); ui.press("rewind"); // Create an explicit On record, then revoke it in another tab.
  rewind(ui); ui.event("seeked");
  assert.equal(sub.mode, "showing");
  const key = [...localStorage.values.keys()].find(key => key.startsWith("vortx.web.track-preferences."));
  assert.ok(key);
  const saved = localStorage.getItem(key);
  assert.doesNotMatch(saved, /episode|Title|http|series|invalid|Line/);
  localStorage.setItem(key, JSON.stringify({ rewindCaptions: "off" }));
  window.dispatchEvent(Object.assign(new Event("storage"), { key }));
  assert.equal(sub.mode, "disabled");
  localStorage.setItem(key, saved);
  await ui.play({}, [sub]);
  rewind(ui); ui.event("encrypted"); ui.event("seeked");
  assert.equal(sub.mode, "disabled");
  ui.open();
  assert.ok(!ui.visible("rewind"));
});

test("Subtitles on rewind never changes an existing opt-in after failed storage or selection admission", async t => {
  const ui = await fixture(t);
  const sub = track();
  await ui.play({}, [sub]);
  ui.press("rewind");
  localStorage.fault = (phase, key) => {
    if (phase === "before-set" && key.startsWith("vortx.web.track-preferences.")) throw Error("quota");
  };
  ui.press("rewind");
  assert.equal(ui.button("rewind").getAttribute("aria-checked"), "false");
  assert.match(ui.find("[data-replay-status]").textContent, /Could not save/);
  rewind(ui); ui.event("seeked");
  assert.equal(sub.mode, "disabled");
});

test("Subtitles on rewind uses full dialogue even when forced signs are the regular preference", async t => {
  const ui = await fixture(t);
  ui.settings.updateSettings({ subtitlesMode: "forced" });
  const forced = { ...track("fr"), label: "French forced", kind: "forced" };
  const full = track("en");
  await ui.play({}, [forced, full]);
  ui.find("#pl-subs-btn").click();
  ui.find('[data-action="player-subtitle"][data-value="-1"]').click();
  rewind(ui); ui.event("seeked");
  assert.deepEqual([forced.mode, full.mode], ["disabled", "showing"]);
  ui.at(25);
  assert.equal(full.mode, "disabled");
  await ui.play({}, [forced]);
  ui.open();
  assert.ok(!ui.visible("rewind"));
});

test("Subtitles on rewind never extends a forced mute track after the sound returns", async t => {
  const ui = await fixture(t);
  const sub = track(), forced = { ...track("fr"), kind: "forced", label: "French forced" };
  ui.settings.updateSettings({ subtitlesMode: "forced" });
  const video = await ui.play({}, [forced, sub]);
  ui.find("#pl-subs-btn").click();
  ui.find('[data-action="player-subtitle"][data-value="-1"]').click();
  ui.press("mute"); video.muted = true; ui.event("volumechange");
  assert.equal(forced.mode, "showing");
  rewind(ui); ui.event("seeked");
  video.muted = false; ui.event("volumechange");
  assert.equal(forced.mode, "disabled");
});

function localTogether(ui, t) {
  let now = 100;
  t.mock.method(performance, "now", () => now);
  const get = id => ui.find('[data-together="' + id + '"]');
  const press = async key => {
    const button = get(key);
    assert.ok(button && !button.closest("[hidden]") && !button.disabled, "available in-person action " + key);
    button.focus();
    button.click();
    await new Promise(resolve => setImmediate(resolve));
  };
  const tick = async (step = 1000) => {
    now += step;
    const job = [...ui.timers.entries()].findLast(([, task]) => task.ms === 1000);
    assert.ok(job, "the next second is scheduled");
    ui.timers.delete(job[0]);
    job[1].fn();
    await new Promise(resolve => setImmediate(resolve));
  };
  const type = value => {
    get("time").value = value;
    get("time").dispatchEvent(new FakeEvent("input", { bubbles: true }));
  };
  ui.open();
  return { get, type, press, tick, status: () => get("status").textContent };
}

test("in-person matching uses a reviewed, bounded offset and a fresh three-second countdown", async t => {
  const ui = await fixture(t);
  const video = await ui.play();
  const local = localTogether(ui, t);
  const writes = localStorage.writes.length;
  await local.press("tools");
  assert.equal(video.paused, false, "opening the guide does not pause");
  assert.match(local.get("tools").textContent, /in person/i);
  await local.press("capture");
  assert.equal(video.paused, true);
  assert.equal(local.get("time").value, "0:20");
  local.type("1:03.500");
  for (let i = 0; i < 8; i++) await local.press("ahead");
  assert.match(local.get("offset").textContent, /2,?000 ms ahead/);
  assert.equal(video.currentTime, 20);
  await local.press("reset");
  await local.press("behind");
  assert.equal(localStorage.writes.length, writes, "no stored preference or invitation");
  await local.press("match");
  assert.equal(video.currentTime, 63.25);
  assert.equal(video.paused, true);
  await local.press("start");
  assert.match(local.status(), /3/);
  assert.match(local.get("start").textContent, /cancel.*3/i, "countdown stays on the focused control in a short menu");
  await local.tick(); assert.match(local.status(), /2/);
  assert.match(local.get("start").textContent, /cancel.*2/i);
  await local.tick(); assert.match(local.status(), /1/);
  assert.equal(video.paused, true);
  await local.tick();
  assert.equal(video.paused, false);
  assert.ok(ui.find("#pl-menu-settings").hidden);
  ui.open(); await local.press("tools");
  assert.match(local.get("offset").textContent, /250 ms behind/);
  await ui.play({ item: { ...ui.item, resumeId: "another" } });
  ui.open(); await local.press("tools");
  assert.match(local.get("offset").textContent, /0 ms/);
});

test("in-person matching cancels on Back, a manual change, a delayed timer or a retired viewer", async t => {
  const ui = await fixture(t);
  const video = await ui.play();
  const local = localTogether(ui, t);
  await local.press("tools");
  await local.press("capture");
  await local.press("start");
  const firstTick = [...ui.timers.values()].findLast(job => job.ms === 1000);
  assert.equal(ui.player.dismissPlayerSurface(), true);
  assert.equal(document.activeElement, local.get("tools"));
  firstTick.fn();
  assert.equal(video.paused, true);
  await local.press("tools");
  await local.press("capture");
  await local.press("start");
  await local.press("start");
  assert.match(local.status(), /cancel/i);
  await local.press("start");
  await local.tick(8000);
  assert.equal(video.paused, true, "sleep or timer throttling must not start playback late");
  await local.press("start");
  ui.at(35, "seeking");
  assert.match(local.status(), /cancel/i);
  const button = local.get("match");
  ui.profiles.setActiveProfile("second");
  ui.profiles.setActiveProfile("first");
  button.click();
  assert.equal(video.currentTime, 35);
  assert.ok(!local.get("tools") || local.get("tools").closest("[hidden]"));
});

test("in-person playback stays paused on visibility loss or a rejected play attempt", async t => {
  const ui = await fixture(t);
  const video = await ui.play();
  const local = localTogether(ui, t);
  await local.press("tools"); await local.press("capture"); await local.press("start");
  const pending = [...ui.timers.values()].findLast(job => job.ms === 1000);
  document.hidden = true;
  document.dispatchEvent(new FakeEvent("visibilitychange"));
  pending.fn();
  assert.equal(video.paused, true);
  document.hidden = false;
  document.dispatchEvent(new FakeEvent("visibilitychange"));
  ui.open(); await local.press("tools"); await local.press("capture");
  t.mock.method(video, "play", async () => { throw new Error("Gesture required"); });
  await local.press("start");
  await local.tick(); await local.tick(); await local.tick();
  assert.equal(video.paused, true);
  assert.match(local.status(), /press play/i);
  assert.match(local.get("start").textContent, /play in/i);
});

test("in-person tools reject invalid times, unseekable ranges and unsupported sessions", async t => {
  const ui = await fixture(t);
  const video = await ui.play();
  const local = localTogether(ui, t);
  await local.press("tools");
  for (const bad of ["-2", "1:60", "30:00", "1e2", "29:59", "NaN", ""]) {
    local.type(bad);
    await local.press("match");
    assert.equal(video.currentTime, 20);
    assert.equal(video.paused, false);
    assert.ok(local.status());
  }
  video.seekable = { length: 1, start: () => 0, end: () => 90 };
  local.type("2:00"); await local.press("match");
  assert.equal(video.currentTime, 20);
  assert.equal(video.paused, false);
  document.documentElement.classList.add("tv");
  local.get("time").focus();
  document.activeElement.dispatchEvent(keydown("ArrowDown"));
  assert.notEqual(document.activeElement, local.get("time"));
  document.documentElement.classList.remove("tv");
  for (const options of [{ live: true }, { item: { ...ui.item, resumeId: ui.item.id } },
      { privatePlayback: true }, { item: undefined }]) {
    await ui.play(options);
    ui.open();
    assert.ok(!local.get("tools") || local.get("tools").closest("[hidden]"));
  }
  const child = await fixture(t, true);
  await child.play(); child.open();
  assert.ok(!child.find('[data-together="tools"]') || child.find('[data-together="tools"]').closest("[hidden]"));
});

test("in-person countdown cannot survive a trip to Customize and Back between ticks", async t => {
  const ui = await fixture(t);
  const video = await ui.play();
  const local = localTogether(ui, t);
  await local.press("tools"); await local.press("capture"); await local.press("start");
  const tick = [...ui.timers.values()].findLast(task => task.ms === 1000);
  ui.find("[data-player-edit]").click();
  assert.equal(ui.find("#pl-menu-settings").hidden, true);
  assert.equal(ui.player.dismissPlayerSurface(), true);
  assert.equal(ui.find("#pl-menu-settings").hidden, false);
  assert.match(local.status(), /cancel/i);
  tick.fn();
  assert.equal(video.paused, true);
  await local.press("start");
  ui.find("[data-player-edit]").dispatchEvent(new FakeEvent("focusin", { bubbles: true }));
  assert.match(local.status(), /cancel/i, "keyboard focus leaving the guide cancels immediately");
});

test("in-person web matching verifies the actual frame only after seeking settles", async t => {
  const ui = await fixture(t);
  const video = await ui.play();
  const local = localTogether(ui, t);
  let time = video.currentTime;
  Object.defineProperty(video, "currentTime", { configurable: true, get: () => time, set() { video.seeking = true; } });
  await local.press("tools"); await local.press("capture");
  local.type("1:13.250");
  await local.press("match");
  assert.match(local.status(), /checking/i);
  time = 73.25;
  video.seeking = false;
  ui.event("seeked");
  await new Promise(resolve => setImmediate(resolve));
  assert.match(local.status(), /Paused at 1:13\.250/);
  local.type("1:16");
  await local.press("match");
  assert.equal(ui.player.dismissPlayerSurface(), true);
  video.seeking = false;
  ui.event("seeked");
  await new Promise(resolve => setImmediate(resolve));
  await local.press("tools");
  assert.equal(local.status(), "");
  assert.equal(video.paused, true);
});
