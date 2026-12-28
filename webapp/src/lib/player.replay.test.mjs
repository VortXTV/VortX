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
  await video.play();
  ui.at(35.1);
  assert.equal(video.currentTime, 35.1);
  assert.equal(ui.visible("tools"), false);
});
