import test from "node:test";
import assert from "node:assert/strict";
import { setMaxListeners } from "node:events";
import { registerHooks } from "node:module";
import { resolveObjectURL } from "node:buffer";
import { createFakeDom, FakeEvent } from "./fixtures/fakeDom.mjs";
import { Storage, deferred } from "./auth-adoption.fixtures.mjs";

registerHooks({ resolve(name, context, next) {
  if (name.endsWith("/trailer") && context.parentURL?.includes("/views/detail.ts")) return {
    url: "data:text/javascript,export const resolveBackendTrailer=async()=>null,userTrailerLang=()=>'',backendTrailerUrl=()=>null,backendTrailerVideoUrl=()=>null",
    shortCircuit: true,
  };
  if (name === "./desktop" && /\/nativePlayer\.ts/.test(context.parentURL ?? "")) {
    const source = "export const playTorrent=async()=>true,stopTorrent=async()=>{},setNativePaused=async()=>{}," +
      "captureNativePlayback=()=>()=>true,captureNativeSound = () => undefined, captureNativeTracks = () => undefined, captureNativeReplay=()=>globalThis.clock,torrentFile=s=>s," +
      "onNativeProgress=async()=>()=>{},nativePlaybackOwned=()=>true,nativeStatus=async()=>({state:'playing'}),seekNative=async()=>globalThis.clock?.seek?.();";
    return { url: "data:text/javascript," + encodeURIComponent(source), shortCircuit: true };
  }
  return next(name, context);
} });

const title = { id: "tt1234567", name: "Test", type: "series" };
const episodes = [1, 2, 3].map(episode => ({ id: title.id + ":1:" + episode, episode, season: 1 }));
const files = (...names) => names.map((name, i) => new File(["1\n00:00:00,000 --> 00:00:03,000\n<b>Test " + i + "</b>"], name));
const tick = () => new Promise(resolve => setImmediate(resolve));
const press = key => window.dispatchEvent(Object.assign(new Event("keydown", { cancelable: true }), { key }));
let realm = 0;
async function fixture(t, mode = "always") {
  globalThis.HTMLElement = class extends EventTarget {};
  const dom = createFakeDom({ Base: HTMLElement, createElement(tag) {
    if (tag === "track") return Object.assign(new dom.FakeElement(tag), { track: new EventTarget() });
    if (tag !== "video") return;
    const video = new dom.FakeElement(tag), tracks = [];
    const append = video.appendChild.bind(video);
    return Object.assign(video, {
      duration: 100, currentTime: 1.5, videoWidth: 1280, videoHeight: 720, readyState: 4, buffered: { length: 0 },
      ended: false, paused: true, muted: false, volume: 1, playbackRate: 1, textTracks: tracks,
      appendChild(node) {
        append(node);
        if (node.track) {
          tracks.push(Object.assign(node.track, { label: node.label, kind: node.kind, language: node.srclang }));
          const remove = node.remove.bind(node);
          node.remove = () => { remove(); tracks.splice(tracks.indexOf(node.track), 1); };
        }
        return node;
      },
      play() { this.paused = false; this.dispatchEvent(new FakeEvent("play")); return Promise.resolve(); },
      pause() { this.paused = true; }, load() {}, canPlayType() { return ""; },
    });
  } });
  Object.assign(globalThis, { document: dom.document, localStorage: new Storage(), sessionStorage: new Storage(),
    window: Object.assign(new EventTarget(), { setTimeout: () => 1, clearTimeout() {}, setInterval: () => 1, clearInterval() {} }),
    fetch() { assert.fail("local captions do not contact a service"); },
  });
  // The synthetic window hosts independent title, profile, player and modal listeners.
  setMaxListeners(16, window);
  document.documentElement.style = { setProperty() {}, removeProperty() {} };
  const host = document.body.appendChild(document.createElement("div"));
  host.className = "hidden";
  host.id = "player";
  const query = "?auth-fixture=season-player-" + (++realm);
  localStorage.setItem("vortx.web.settings.v1", JSON.stringify({ subtitleLang: "en", subtitlesMode: mode }));
  localStorage.setItem("vortx.web.profiles.v1", JSON.stringify([{ id: "one", name: "One", look: {} }, { id: "two", name: "Two", look: {} }]));
  localStorage.setItem("vortx.web.activeProfile.v1", "one");
  (await import("./vault.ts" + query)).startSessionAuthority();
  const { seasonSubtitles } = await import("./seasonSubtitles.ts" + query);
  const model = seasonSubtitles(title, 1, episodes, () => true);
  const player = await import("./player.ts" + query);
  const native = await import("./nativePlayer.ts" + query);
  const options = n => ({ item: { ...title, resumeId: episodes[n - 1].id }, subtitleEpisode: episodes[n - 1],
    browse: { item: title, episode: episodes[n - 1], episodes: () => episodes, current: () => true, seasonFiles: model },
    seriesSubtitleCurrent: () => true, subtitleChoiceCurrent: () => true });
  const play = async (n, extra) => player.play("https://media.invalid/a", "Test", { ...options(n), ...extra });
  t.after(async () => { player.close(); await native.closeNative(); });
  const find = selector => host.querySelector(selector);
  const control = key => find('[data-season-file="' + key + '"]');
  const menu = () => {
    if (find("#pl-menu-subs").hidden) find("#pl-subs-btn").click();
    const button = find('[data-action="player-season-files"]');
    assert.ok(button, "known season exposes local import");
    button.click();
    assert.ok(control("files"), "choose several files");
  };
  async function choose(batch) {
    const picker = find(".season-files input[type=file]");
    picker.files = batch;
    picker.dispatchEvent(new FakeEvent("change"));
    for (let i = 0; i < 100 && !control("review-0"); ++i) await tick();
    assert.ok(control("review-0"));
  }
  return { host, query, model, player, native, find, menu, play, options, control, choose };
}

test("TV review opens without attaching, corrects an assignment, restores only the matching episode and removes the copy", async t => {
  const ui = await fixture(t);
  document.documentElement.classList.add("tv");
  await ui.play(1);
  ui.menu();
  await ui.choose(files("S01E02.en.srt", "<img>.en.srt"));
  assert.equal(ui.find("track"), null);
  assert.equal(ui.find(".season-files img"), null);
  assert.match(ui.control("review-0").textContent, /E2/);
  assert.match(ui.control("review-1").textContent, /Skip/);
  ui.control("review-1").focus();
  press("Select");
  ui.control("episode-1").click();
  assert.equal(document.activeElement, ui.control("review-1"));
  assert.equal(ui.model.read(1), undefined);
  ui.control("save").click();
  assert.equal(ui.find("track").track.mode, "showing");
  assert.match(await resolveObjectURL(ui.find("track").src).text(), /Test 1/);
  press("GoBack");
  assert.equal(ui.find(".season-files"), null);
  assert.equal(document.activeElement.dataset.action, "player-season-files");
  await ui.play(3);
  assert.equal(ui.find("track"), null);
  await ui.play(2);
  assert.match(await resolveObjectURL(ui.find("track").src).text(), /Test 0/);
  ui.menu();
  ui.control("remove-2").click();
  assert.ok(ui.model.read(2));
  ui.control("confirm").click();
  assert.equal(ui.model.read(2), undefined);
  assert.equal(ui.find("track"), null);
  assert.ok(ui.model.read(1));
});

test("Off, manual selection, private viewing and playback replacement outrank an import", async t => {
  const ui = await fixture(t);
  await ui.play(1);
  ui.find("#pl-subs-btn").click();
  ui.find('[data-action="player-subtitle"][data-value="-1"]').click();
  ui.menu();
  await ui.choose(files("S01E01.en.srt"));
  ui.control("save").click();
  assert.equal(ui.find("track").track.mode, "disabled");
  press("Escape");
  ui.find('[data-action="player-subtitle"][data-value="0"]').click();
  assert.equal(ui.find("track").track.mode, "showing");
  ui.menu();
  const stale = ui.find(".season-files input[type=file]");
  const started = deferred(), gate = deferred();
  const [file] = files("S01E02.en.srt");
  stale.files = [{ name: file.name, size: file.size, arrayBuffer() { started.resolve(); return gate.promise; } }];
  stale.dispatchEvent(new FakeEvent("change"));
  await started.promise;
  await ui.play(2);
  gate.resolve(await file.arrayBuffer());
  await tick();
  assert.equal(ui.find(".season-files"), null);
  assert.equal(ui.find("track"), null);
  assert.equal(ui.model.read(2), undefined);
  await ui.play(1, { privatePlayback: true });
  assert.equal(ui.find("track"), null);
  ui.find("#pl-subs-btn").click();
  assert.equal(ui.find('[data-action="player-season-files"]'), null);
});

test("automatic restoration respects Off, language preferences and viewer retirement", async t => {
  const ui = await fixture(t, "off");
  assert.ok((await ui.model.review(files("S1E1.en.srt", "S1E2.fr.srt"))).save([1, 2]));
  await ui.play(1);
  assert.equal(ui.find("track")?.track.mode, "disabled");
  const { updateSettings } = await import("./settings.ts" + ui.query);
  updateSettings({ subtitlesMode: "always" });
  await ui.play(2);
  assert.equal(ui.find("track")?.track.mode, "disabled");
  ui.menu();
  (await import("./profiles.ts" + ui.query)).setActiveProfile("two");
  assert.equal(ui.find("track"), null);
  assert.equal(ui.find(".season-files"), null);
});

test("native desktop uses only its bound position, renders as text, honors Off and drops late samples", async t => {
  const ui = await fixture(t);
  const gate = deferred();
  let sample = async () => ({ positionMs: 1500, durationMs: 90000, paused: false });
  globalThis.clock = { position: () => sample(), range: async () => true };
  const file = new File(["1\n00:00:00,100 --> 00:00:02,000\n&lt;img&gt;"], "S01E01.en.srt");
  assert.ok((await ui.model.review([file])).save([1]));
  const start = n => ui.native.playNative({}, "Native", { ...ui.options(n), checkedFile: { permits: () => true }, canControl: () => true });
  await start(1);
  await tick();
  assert.equal(ui.find(".season-native-cue")?.textContent, "<img>");
  assert.equal(ui.find(".season-native-cue img"), null);
  ui.find("[data-player-more]").click();
  ui.find("[data-native-season-files]").click();
  ui.control("toggle").click();
  assert.equal(ui.find(".season-native-cue").textContent, "");
  sample = () => gate.promise;
  ui.control("toggle").click();
  await start(2);
  gate.resolve({ positionMs: 1500, durationMs: 90000, paused: false });
  await tick();
  assert.equal(ui.find(".season-native-cue")?.textContent ?? "", "");
  assert.equal(ui.find(".season-files"), null);
});

test("a series detail import is available before playing and reopens on the verified player route", async t => {
  const ui = await fixture(t);
  const detail = document.body.appendChild(document.createElement("div"));
  globalThis.location = { hash: "#/detail/series/" + title.id, href: "https://local.invalid/" };
  const transportUrl = "https://local.invalid/manifest.json";
  localStorage.setItem("vortx.web.addons.v1", JSON.stringify([transportUrl]));
  const addons = [{ transportUrl, manifest: { id: "test", name: "Test", resources: ["meta", "stream"] } }];
  let calls = 0;
  globalThis.fetch = async path => {
    calls++;
    if (String(path).includes("/meta/")) return Response.json({ meta: { ...title, videos: episodes } });
    if (String(path).includes("/stream/")) return Response.json({ streams: [{ name: "1080p", url: "https://media.invalid/a" }] });
    return Response.json({});
  };
  const { openDetail, closeDetail, handleDetailClick } = await import("../views/detail.ts" + ui.query);
  t.after(closeDetail);
  await openDetail(detail, addons, "series", title.id);
  await tick();
  const launcher = detail.querySelector("[data-season-import]");
  assert.ok(launcher);
  const before = calls;
  launcher.click();
  const input = document.body.querySelector(".season-files input[type=file]");
  input.files = files("S1E1.en.srt", "S1E2.en.srt");
  input.dispatchEvent(new FakeEvent("change"));
  const save = () => document.body.querySelector('[data-season-file="save"]');
  for (let i = 0; i < 100 && !save(); ++i) await tick();
  save().click();
  press("Escape");
  assert.equal(document.activeElement, launcher);
  assert.equal(calls, before);
  assert.equal(ui.find("video"), null);
  location.hash = "#/watch/series/" + title.id + "?s=1&e=2";
  await openDetail(detail, addons, "series", title.id);
  await tick();
  await handleDetailClick(detail.querySelector('[data-action="play-best"]'));
  await tick();
  assert.match(await resolveObjectURL(ui.find("track").src).text(), /Test 1/);
});

test("a source retry honors Off, removing from playback, and a later single-file choice", async t => {
  const ui = await fixture(t);
  assert.ok((await ui.model.review(files("S1E1.en.srt"))).save([1]));
  const fallbacks = ["https://media.invalid/a", "https://media.invalid/b"];
  async function retry() {
    const previous = ui.find("video");
    previous.dispatchEvent(new FakeEvent("error"));
    await tick();
    assert.notEqual(previous, ui.find("video"));
  }
  await ui.play(1, { fallbacks });
  ui.find("#pl-subs-btn").click();
  ui.find('[data-action="player-subtitle"][data-value="-1"]').click();
  await retry();
  assert.equal(ui.find("track").track.mode, "disabled");
  await ui.play(1, { fallbacks });
  ui.find("#pl-subs-btn").click();
  ui.find('[data-action="player-subtitle-remove"]').click();
  await retry();
  assert.equal(ui.find("track"), null, "removed only for this play");
  assert.ok(ui.model.read(1));
  await ui.play(1, { fallbacks });
  const owned = new File(["WEBVTT\n\n00:01.000 --> 00:02.000\nManual"], "manual.vtt");
  const picker = ui.find("#pl-subfile");
  picker.files = [owned];
  picker.dispatchEvent(new FakeEvent("change"));
  for (let i = 0; i < 100 && ui.find("video").textTracks.length !== 2; ++i) await tick();
  assert.equal(ui.find("video").textTracks.find(row => row.mode === "showing")?.label, "manual.vtt");
  await retry();
  assert.equal(ui.find("video").textTracks.find(row => row.mode === "showing")?.label, "manual.vtt");
  ui.menu();
  await ui.choose(files("S1E1.en.srt", "S1E2.en.srt"));
  ui.control("save").click();
  assert.equal(ui.find("video").textTracks.find(row => row.mode === "showing")?.label, "manual.vtt");
});

test("a multi-file drop opens review instead of showing whichever file came first", async t => {
  const ui = await fixture(t);
  await ui.play(1);
  const batch = files("S1E3.en.srt", "S1E2.en.srt");
  const drop = new FakeEvent("drop", { bubbles: true, dataTransfer: { types: ["Files"], files: batch } });
  ui.find("#pl-stage").dispatchEvent(drop);
  for (let i = 0; i < 100 && !ui.control("review-0"); ++i) await tick();
  assert.ok(ui.control("review-0"));
  assert.equal(ui.find("track"), null);
  assert.equal(ui.model.read(2), undefined);
  ui.control("cancel").click();
  assert.equal(ui.model.read(2), undefined);
});

test("global Off disables a restored season track without hiding it from the menu", async t => {
  const ui = await fixture(t);
  assert.ok((await ui.model.review(files("S1E1.en.srt"))).save([1]));
  await ui.play(1);
  assert.equal(ui.find("track").track.mode, "showing");
  (await import("./settings.ts" + ui.query)).updateSettings({ subtitlesMode: "off" });
  assert.equal(ui.find("track").track.mode, "disabled");
  ui.find("#pl-subs-btn").click();
  assert.ok(ui.find('[data-action="player-subtitle"][data-value="0"]'));
});

test("global Off also retires a manually showing season file", async t => {
  const ui = await fixture(t);
  assert.ok((await ui.model.review(files("S1E1.en.srt"))).save([1]));
  await ui.play(1);
  ui.find("#pl-subs-btn").click();
  ui.find('[data-action="player-subtitle"][data-value="0"]').click();
  (await import("./settings.ts" + ui.query)).updateSettings({ subtitlesMode: "off" });
  assert.equal(ui.find("track").track.mode, "disabled");
});

test("native seeking hides the old cue until the new position is available", async t => {
  const ui = await fixture(t);
  const gate = deferred();
  let ms = 1200;
  globalThis.clock = { position: async () => ({ positionMs: ms, durationMs: 90000, paused: true }),
    range: async () => true, seek: () => gate.promise };
  assert.ok((await ui.model.review(files("S1E1.en.srt"))).save([1]));
  await ui.native.playNative({}, "Native", { ...ui.options(1), checkedFile: { permits: () => true }, canControl: () => true });
  await tick();
  assert.equal(ui.find(".season-native-cue").textContent, "Test 0");
  ui.host.onclick({ target: ui.find('[data-native-action="fwd10"]') });
  assert.equal(ui.find(".season-native-cue").textContent, "");
  document.dispatchEvent(new FakeEvent("visibilitychange"));
  await tick();
  assert.equal(ui.find(".season-native-cue").textContent, "");
  ms = 11500;
  gate.resolve();
  await tick();
  assert.equal(ui.find(".season-native-cue").textContent, "");
});

test("native desktop responds to changed caption settings even when initially Off", async t => {
  const ui = await fixture(t, "off");
  globalThis.clock = { position: async () => ({ positionMs: 1200, durationMs: 90000, paused: true }), range: async () => true };
  assert.ok((await ui.model.review(files("S1E1.en.srt"))).save([1]));
  await ui.native.playNative({}, "Native", { ...ui.options(1), checkedFile: { permits: () => true }, canControl: () => true });
  const { updateSettings } = await import("./settings.ts" + ui.query);
  assert.equal(ui.find(".season-native-cue").textContent, "");
  updateSettings({ subtitlesMode: "always" });
  await tick();
  assert.equal(ui.find(".season-native-cue").textContent, "Test 0");
  updateSettings({ subtitlesMode: "off" });
  assert.equal(ui.find(".season-native-cue").textContent, "");
});

for (const surface of ["detail", "browser", "native"]) test("the gamepad dispatcher keeps movement, select and Back inside the " + surface + " import", async t => {
  const ui = await fixture(t);
  if (surface === "native") {
    globalThis.clock = { position: async () => null, range: async () => true };
    await ui.native.playNative({}, "Native", { ...ui.options(1), checkedFile: { permits: () => true }, canControl: () => true });
    ui.find("[data-player-more]").click();
    ui.find("[data-native-season-files]").click();
  } else if (surface === "browser") {
    await ui.play(1);
    ui.menu();
  } else {
    const { openSeasonFiles } = await import("./seasonFilesView.ts" + ui.query);
    openSeasonFiles(document.body, ui.model, { current: () => true, closed() {} });
  }
  const get = id => document.body.querySelector('[data-season-file="' + id + '"]');
  const frames = [];
  const pad = { index: 0, id: "Synthetic", mapping: "standard", connected: true,
    buttons: Array.from({ length: 17 }, () => ({ pressed: false, value: 0 })), axes: [0, 0, 0, 0] };
  const navigator = Object.getOwnPropertyDescriptor(globalThis, "navigator");
  const raf = globalThis.requestAnimationFrame;
  t.after(() => {
    if (navigator) Object.defineProperty(globalThis, "navigator", navigator);
    else delete globalThis.navigator;
    globalThis.requestAnimationFrame = raf;
  });
  Object.defineProperty(globalThis, "navigator", { configurable: true, value: { getGamepads: () => [pad] } });
  globalThis.requestAnimationFrame = fn => frames.push(fn);
  (await import("./settings.ts" + ui.query)).updateSettings({ controllerEnabled: true });
  (await import("./controllerInput.ts" + ui.query)).initControllerInput();
  const tap = index => {
    for (const down of [true, false]) {
      pad.buttons[index] = { pressed: down, value: Number(down) };
      frames.shift()();
    }
  };
  frames.shift()();
  assert.equal(document.activeElement.dataset.seasonFile, "files");
  tap(12);
  assert.equal(document.activeElement.dataset.seasonFile, "close");
  tap(13);
  assert.equal(document.activeElement.dataset.seasonFile, "files");
  let opens = 0;
  document.body.querySelector(".season-files input[type=file]").addEventListener("click", () => opens++);
  tap(0);
  assert.equal(opens, 1);
  tap(1);
  assert.equal(get("close"), null);
  if (surface !== "detail") assert.ok(ui.player.isPlayerOpen());
});

test("a folder uses just supported basenames and ignores directory metadata and archives", async t => {
  const ui = await fixture(t);
  // This fake DOM has a distinct element class per fixture, including elements parsed from markup.
  Object.defineProperty(Object.getPrototypeOf(ui.host), "webkitdirectory", { value: false, configurable: true });
  await ui.play(1);
  ui.menu();
  const picker = ui.find(".season-files input[webkitdirectory]");
  let opened = 0;
  picker.addEventListener("click", () => opened++);
  ui.control("folder").click();
  assert.equal(opened, 1);
  const batch = files("episode.en.srt", "S1E2.en.srt", "collection.zip");
  for (const file of batch) Object.defineProperty(file, "webkitRelativePath", { value: "private-folder/S1E1/" + file.name });
  picker.files = batch;
  picker.dispatchEvent(new FakeEvent("change"));
  for (let i = 0; i < 100 && !ui.control("review-0"); ++i) await tick();
  assert.match(ui.control("review-0").textContent, /Skip/);
  assert.match(ui.control("review-1").textContent, /E2/);
  assert.equal(ui.control("review-2"), null);
  assert.doesNotMatch(ui.find(".season-files").textContent, /private-folder|collection.zip/);
  ui.control("save").click();
  assert.equal(ui.model.read(1), undefined);
  assert.equal(ui.model.read(2).cues[0].text, "Test 1");
  assert.doesNotMatch(JSON.stringify([...localStorage.values]), /private-folder|collection.zip|episode.en.srt/);
});

test("Changing only the language of a season file rechecks the preferred track", async t => {
  const ui = await fixture(t);
  assert.ok((await ui.model.review(files("S1E1.en.srt"))).save([1]));
  await ui.play(1);
  assert.equal(ui.find("track").track.mode, "showing");
  ui.menu();
  await ui.choose(files("S1E1.fr.srt"));
  ui.control("save").click();
  assert.equal(ui.model.read(1).lang, "fr");
  assert.equal(ui.find("track").track.language, "fr");
  assert.equal(ui.find("track").track.mode, "disabled");
});

for (const subview of ["review", "glossary", "timing"]) {
  test("Dropping multiple files from " + subview + " opens a cancellable season review", async t => {
    const ui = await fixture(t);
    if (subview === "timing") assert.ok((await ui.model.review(files("S1E1.en.srt"))).save([1]));
    await ui.play(1);
    ui.find("#pl-subs-btn").click();
    if (subview === "timing") {
      ui.find('[data-action="player-timing"][data-value="R_LINE"]').click();
    } else {
      ui.find('[data-action="player-reading"][data-value="open"]').click();
      ui.find('[data-action="player-reading"][data-value="' + subview + '"]').click();
    }
    const batch = files("S1E2.en.srt", "S1E3.en.srt");
    ui.find("#pl-stage").dispatchEvent(new FakeEvent("drop", {
      bubbles: true, dataTransfer: { types: ["Files"], files: batch },
    }));
    for (let i = 0; i < 100 && !ui.control("review-0"); ++i) await tick();
    assert.ok(ui.control("review-0"));
    assert.ok(ui.player.dismissPlayerSurface());
    assert.ok(ui.control("files"));
    assert.ok(ui.player.dismissPlayerSurface());
    assert.equal(document.activeElement.dataset.action, "player-season-files");
    assert.equal(ui.model.read(2), undefined);
  });
}

test("desktop caption overlay follows portrait and landscape positions without touching the native playback clock", async t => {
  const ui = await fixture(t);
  globalThis.clock = { position:async () => ({ positionMs:1500, durationMs:90000, paused:false }), range: async () => true };
  assert.ok((await ui.model.review(files("S01E01.en.srt"))).save([1]));
  const editor = (await import("./captionStyle.ts" + ui.query)).captionEditor();
  editor.edit("position:top"); editor.edit("orientation:portrait"); editor.edit("position:raised");
  Object.assign(ui.host, {clientWidth:1180, clientHeight:740});
  await ui.native.playNative({}, "Native", { ...ui.options(1), checkedFile: { permits: () => true }, canControl: () => true });
  await tick();
  const cue = ui.find(".season-native-cue");
  assert.equal(cue.dataset.position, "top");
  Object.assign(ui.host, {clientWidth:390, clientHeight:850});
  window.dispatchEvent(new Event("resize"));
  assert.equal(cue.dataset.position, "raised");
  assert.equal(cue.textContent, "Test 0");
});
