import test from "node:test";
import { setMaxListeners } from "node:events";
import assert from "node:assert/strict";
import { Storage, seedOwned, session, deferred } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

// Exercise the actual player, media controls, viewer and remote navigation. No browser, media or services.
let serial = 0;
async function fixture(t, { guest, kids, restricted, tv, limits, missingGrant } = {}) {
  let count = 0, seen = 0;
  const jobs = new Map(), routes = [], calls = [];
  globalThis.HTMLElement = class extends EventTarget {};
  const dom = createFakeDom({ Base: HTMLElement, createElement(tag) {
    if (tag !== "video") return;
    seen++;
    return Object.assign(new dom.FakeElement(tag), {
      readyState: 4, paused: true, duration: 3600, currentTime: 0, videoWidth: 1280, videoHeight: 720,
      volume: .62, muted: false, playbackRate: 1, buffered: { length: 0 }, textTracks: [],
      ended: false, seeking: false, remote: Object.assign(new EventTarget(), { state: "disconnected" }),
      play() { calls.push("play"); this.paused = false; this.dispatchEvent(new FakeEvent("play")); return Promise.resolve(); },
      pause() { calls.push("pause"); this.paused = true; this.dispatchEvent(new FakeEvent("pause")); },
      load() { calls.push("load"); },
    });
  } });
  Object.assign(globalThis, {
    document: dom.document, localStorage: new Storage(), sessionStorage: new Storage(),
    window: Object.assign(new EventTarget(), {
      setTimeout(fn, ms) { jobs.set(++count, { fn, ms }); return count; }, clearTimeout(id) { jobs.delete(id); },
      setInterval(fn, ms) { jobs.set(++count, { fn, ms }); return count; }, clearInterval(id) { jobs.delete(id); },
      webOS: tv ? {} : undefined,
    }),
    location: { hash: "#/detail/movie/film", origin: "https://web.vortx.tv", href: "https://web.vortx.tv/#/detail/movie/film" },
    history: { replaceState(_state, _unused, hash) { location.hash = hash; } },
    getComputedStyle: () => ({ visibility: "visible" }), MutationObserver: class { observe() {} disconnect() {} },
    requestAnimationFrame: () => 0,
    fetch() { calls.push("network"); throw Error("unexpected request"); },
  });
  setMaxListeners(30, window);
  document.documentElement.style = { setProperty() {}, removeProperty() {} };
  document.querySelector = selector => document.documentElement.querySelector(selector);
  document.querySelectorAll = selector => document.documentElement.querySelectorAll(selector);
  document.body.innerHTML = '<main id="main"><a href="#" id="card" class="poster">Film</a><input id="search"></main>' +
    '<div class="detail-overlay active" id="detail-host"><button id="start">Start</button></div>' +
    '<div class="player-overlay hidden" id="player"></div><nav class="tabbar"><a class="tab active" href="#/">Home</a></nav>';
  const query = "?auth-fixture=mini-" + (++serial);
  if (!guest) seedOwned(session());
  const vault = await import("./vault.ts" + query);
  vault.startSessionAuthority();
  localStorage.setItem("vortx.web.profiles.v1", JSON.stringify([{ id: "first", name: "One", kids, restricted, ...limits, look: {} }]));
  localStorage.setItem("vortx.web.activeProfile.v1", "first");
  const profiles = await import("./profiles.ts" + query);
  let granted = true;
  if (!missingGrant) profiles.registerProfileCopyAccess(id => granted && id === "first" ? () => granted : null, () => {});
  const player = await import("./player.ts" + query);
  const { parseRoute, hashFor } = await import("./router.ts" + query);
  const { installMiniPlayerNavigation, keepMiniPlayer } = await import("./miniPlayer.ts" + query);
  const tvnav = await import("./tvnav.ts" + query);
  const find = id => document.getElementById(id);
  const host = find("player"), detail = find("detail-host");
  const route = target => {
    location.hash = hashFor(target);
    if (!keepMiniPlayer(target)) player.close();
    routes.push(target.name);
  };
  installMiniPlayerNavigation({ parseRoute, hashFor, browse: route, restore: () => routes.push("restore"),
    release: () => { routes.push("release"); detail.innerHTML = ""; } });
  if (tv) tvnav.initTvPlatform();
  let valid = true;
  const item = { id: "film", type: "movie", name: "Film", resumeId: "film" };
  const browse = { item, current: () => valid, allowMiniPlayer: true, episodes: () => [], sources: () => [] };
  const play = async (options = {}) => {
    const url = "https://media.invalid/film.m4v";
    await player.play(url, "Film", { item, browse, ...options });
    const video = find("player-video");
    video.currentSrc = video.src;
    video.dispatchEvent(new FakeEvent("loadedmetadata"));
    video.dispatchEvent(new FakeEvent("playing"));
    video.currentTime = 321;
    video.dispatchEvent(new FakeEvent("timeupdate"));
    return video;
  };
  const enter = () => {
    find("pl-settings-btn").click();
    const button = find("pl-mini");
    assert.ok(button && !button.closest("[hidden]"), "an eligible film offers Mini player in More");
    button.click();
    assert.ok(host.classList.contains("pl-mini"));
  };
  t.after(() => { player.close(); assert.ok(!calls.includes("network")); });
  return { revoke: () => { granted = false; }, find, host, detail, player, play, enter, browse, calls, routes, tvnav, route, count: () => seen,
    setValid: value => { valid = value; }, docked: () => host.classList.contains("pl-mini") };
}

test("a paused film can browse, restore and dock again with one video, exact sound, captions and playhead", async t => {
  const ui = await fixture(t);
  const video = await ui.play();
  video.pause();
  const track = { kind: "subtitles", mode: "showing", language: "fr" };
  video.textTracks.push(track);
  video.playbackRate = 1.25;
  video.muted = true;
  const calls = [...ui.calls], count = ui.count(), token = ui.player.currentPlayToken();
  ui.enter();
  assert.equal(ui.detail.classList.contains("active"), false);
  assert.equal(ui.find("pl-stage").inert, true);
  assert.equal(location.hash, "#/");
  assert.equal(document.activeElement, ui.find("pl-mini-restore"));
  assert.ok(ui.player.isPlayerOpen(), "trailer and automatic starts still see a busy player");
  ui.route({ name: "discover", type: "movie" });
  ui.route({ name: "search", query: "sample" });
  ui.route({ name: "library" });
  ui.find("card").dispatchEvent(keydown("ArrowRight"));
  ui.find("card").dispatchEvent(keydown("m"));
  ui.find("card").dispatchEvent(keydown(" "));
  assert.ok(ui.docked());
  ui.find("pl-mini-restore").click();
  assert.equal(location.hash, "#/detail/movie/film");
  assert.equal(ui.find("player-video"), video);
  assert.equal(ui.find("pl-stage").inert, false);
  assert.equal(ui.player.currentPlayToken(), token);
  assert.equal(ui.count(), count);
  assert.equal(video.textTracks[0], track);
  assert.equal(track.mode, "showing");
  assert.deepEqual([video.currentTime, video.volume, video.muted, video.playbackRate, video.paused], [321, .62, true, 1.25, true]);
  assert.deepEqual(ui.calls, calls);
  assert.ok(ui.detail.classList.contains("active"));
  assert.equal(document.activeElement, ui.find("pl-stage"));
  ui.enter();
  ui.find("pl-mini-play").click();
  assert.equal(video.paused, false);
  assert.equal(ui.find("pl-mini-play").getAttribute("aria-label"), "Pause");
  ui.find("pl-mini-close").click();
  assert.deepEqual(ui.calls.slice(-3), ["play", "pause", "load"]);
  assert.ok(!ui.player.isPlayerOpen() && !ui.docked());
  assert.deepEqual(ui.routes, ["home", "discover", "search", "library", "restore", "home", "release"]);
  assert.equal(document.activeElement, document.querySelector(".tab.active"));
});

test("only the selected local signed-in VOD can dock, leaving browser picture-in-picture independent", async t => {
  const ui = await fixture(t);
  document.pictureInPictureEnabled = true;
  document.exitPictureInPicture = async () => { document.pictureInPictureElement = null; };
  const unavailable = () => assert.ok(!ui.find("pl-mini") || ui.find("pl-mini").hidden);
  for (const options of [{ live: true }, { privatePlayback: true }, { browse: undefined },
    { browse: { ...ui.browse, allowMiniPlayer: false } }]) {
    await ui.play(options);
    unavailable();
  }
  const video = await ui.play();
  for (const change of [
    () => { document.pictureInPictureElement = video; }, () => { video.remote.state = "connecting"; },
    () => { video.mediaKeys = {}; }, () => { video.srcObject = {}; },
    () => { video.webkitCurrentPlaybackTargetIsWireless = true; }, () => { video.duration = Infinity; },
    () => { video.currentSrc = "https://media.invalid/replacement"; },
  ]) {
    const undo = [video.currentSrc, video.duration];
    change();
    video.dispatchEvent(new FakeEvent("timeupdate"));
    unavailable();
    document.pictureInPictureElement = null;
    Object.assign(video, { currentSrc: undo[0], duration: undo[1], srcObject: null, mediaKeys: null,
      webkitCurrentPlaybackTargetIsWireless: false });
    video.remote.state = "disconnected";
    video.dispatchEvent(new FakeEvent("playing"));
  }
  ui.setValid(false);
  ui.find("pl-mini")?.click();
  assert.equal(ui.docked(), false);
});

for (const option of ["guest", "kids", "restricted"]) test(option + " cannot inherit a dock", async t => {
  const ui = await fixture(t, { [option]: true });
  await ui.play();
  assert.ok(!ui.find("pl-mini") || ui.find("pl-mini").hidden);
  ui.find("pl-mini")?.click();
  assert.deepEqual(ui.routes, []);
});

for (const cause of ["pagehide", "profile", "account", "output", "source", "settings", "other title", "stale restore"])
  test("docked playback and retained details retire on " + cause, async t => {
    const ui = await fixture(t);
    const old = await ui.play();
    ui.enter();
    const restore = ui.find("pl-mini-restore"), stop = ui.find("pl-mini-close"), play = ui.find("pl-mini-play");
    if (cause === "pagehide") window.dispatchEvent(new Event("pagehide"));
    if (cause === "profile") window.dispatchEvent(new Event("vortx:profile-changed"));
    if (cause === "account") { seedOwned(session("changed")); window.dispatchEvent(Object.assign(new Event("storage"), { key: "vortx.session.v1" })); }
    if (cause === "output") { old.remote.state = "connecting"; old.remote.dispatchEvent(new Event("connecting")); }
    if (cause === "source") { old.src = "https://media.invalid/other"; old.dispatchEvent(new FakeEvent("loadstart")); }
    if (cause === "settings") ui.route({ name: "settings" });
    if (cause === "other title") ui.route({ name: "detail", type: "movie", id: "another" });
    if (cause === "stale restore") { ui.setValid(false); restore.click(); }
    assert.ok(old.paused && !ui.player.isPlayerOpen() && !ui.docked());
    assert.equal(ui.routes.filter(name => name === "release").length, 1);
    const before = [...ui.routes];
    ui.setValid(true);
    const video = await ui.play();
    restore.click(); stop.click(); play.click();
    assert.equal(ui.find("player-video"), video);
    assert.equal(video.paused, false);
    assert.deepEqual(ui.routes, before);
  });

test("a cancelled fullscreen exit cannot dock a replacement, and a failed history write leaves playback in place", async t => {
  const ui = await fixture(t);
  await ui.play();
  const exit = deferred();
  document.fullscreenElement = ui.host;
  document.exitFullscreen = () => exit.promise;
  ui.find("pl-settings-btn").click();
  ui.find("pl-mini").click();
  ui.player.close();
  document.fullscreenElement = null;
  const video = await ui.play();
  exit.resolve();
  await Promise.resolve();
  assert.ok(!ui.docked());
  history.replaceState = () => { throw Error("denied"); };
  ui.find("pl-settings-btn").click();
  ui.find("pl-mini").click();
  assert.ok(!ui.docked() && !video.paused);
  assert.equal(ui.find("player-video"), video);
  assert.deepEqual(ui.routes, []);
});

test("TV remotes enter through More, browse and restore with a single Back, including a held key", async t => {
  const ui = await fixture(t, { tv: true });
  const video = await ui.play();
  const press = (key, props) => document.activeElement.dispatchEvent(keydown(key, props));
  ui.find("pl-settings-btn").focus();
  press("Enter");
  assert.equal(document.activeElement, ui.find("pl-menu-settings").querySelector('[data-action="player-info"]'));
  press("ArrowDown");
  assert.equal(document.activeElement, ui.find("pl-mini"));
  press("Enter");
  assert.ok(ui.docked());
  press("ArrowRight");
  assert.equal(document.activeElement, ui.find("pl-mini-close"));
  press("ArrowLeft");
  press("ArrowLeft");
  press("Enter");
  assert.ok(video.paused);
  press("Unidentified", { keyCode: 461 });
  assert.ok(!ui.docked() && ui.player.isPlayerOpen());
  press("Unidentified", { keyCode: 461, repeat: true });
  assert.ok(ui.player.isPlayerOpen());
  ui.enter();
  assert.ok(ui.tvnav.controllerNavigate("back"));
  assert.equal(ui.docked(), false);
  ui.enter();
  press("Unidentified", { keyCode: 10009 });
  assert.equal(ui.docked(), false);
});

test("a docked episode completes on the same player without starting another episode", async t => {
  const ui = await fixture(t);
  location.hash = "#/detail/series/show";
  const item = { id: "show", name: "Show", type: "series", resumeId: "e1" };
  let advanced = 0;
  const video = await ui.play({ item, browse: { ...ui.browse, item, episode: { id: "e1" } }, onNextEpisode: () => { advanced++; } });
  ui.enter();
  video.currentTime = video.duration;
  video.ended = true;
  video.dispatchEvent(new FakeEvent("ended"));
  await Promise.resolve();
  assert.ok(!ui.docked() && !ui.player.isPlayerOpen());
  assert.equal(advanced, 0);
});

test("P and the PiP button belong only to this video, including late requests and missing controls", async t => {
  const ui = await fixture(t);
  const calls = [], pending = deferred();
  document.pictureInPictureEnabled = true;
  document.exitPictureInPicture = async () => { calls.push("exit"); document.pictureInPictureElement = null; };
  const video = await ui.play();
  video.requestPictureInPicture = () => { calls.push("request"); return pending.promise; };
  video.dispatchEvent(new FakeEvent("playing"));
  document.pictureInPictureElement = {};
  ui.find("pl-stage").dispatchEvent(keydown("p"));
  assert.deepEqual(calls, []);
  document.pictureInPictureElement = null;
  ui.find("pl-stage").dispatchEvent(keydown("p"));
  assert.deepEqual(calls, ["request"]);
  ui.find("pl-pip").remove();
  document.pictureInPictureElement = {};
  ui.find("pl-stage").dispatchEvent(keydown("p"));
  assert.deepEqual(calls, ["request"]);
  const fresh = await ui.play();
  document.pictureInPictureElement = video;
  pending.resolve();
  await Promise.resolve();
  await Promise.resolve();
  assert.deepEqual(calls, ["request", "exit"]);
  assert.equal(ui.find("player-video"), fresh);
  assert.equal(fresh.paused, false);
});

test("a WebKit-only host uses the real supported presentation mode and returns to inline on close", async t => {
  const ui = await fixture(t);
  const video = await ui.play();
  video.webkitSupportsPresentationMode = mode => mode === "picture-in-picture";
  video.webkitSetPresentationMode = mode => { video.webkitPresentationMode = mode; video.dispatchEvent(new FakeEvent("webkitpresentationmodechanged")); };
  video.webkitPresentationMode = "inline";
  video.dispatchEvent(new FakeEvent("playing"));
  assert.equal(ui.find("pl-pip").hidden, false);
  ui.find("pl-pip").click();
  assert.equal(video.webkitPresentationMode, "picture-in-picture");
  assert.ok(ui.find("pl-mini").hidden);
  ui.player.close();
  assert.equal(video.webkitPresentationMode, "inline");
});

test("PiP rejects guest, restricted and private playback even when a browser offers it", async t => {
  const ui = await fixture(t, { guest: true });
  document.pictureInPictureEnabled = true;
  document.exitPictureInPicture = async () => {};
  for (const options of [{}, { privatePlayback: true }]) {
    const video = await ui.play(options);
    let pressed = 0;
    video.requestPictureInPicture = async () => { pressed++; };
    video.dispatchEvent(new FakeEvent("playing"));
    assert.ok(ui.find("pl-pip").hidden);
    ui.find("pl-pip").click();
    ui.find("pl-stage").dispatchEvent(keydown("p"));
    assert.equal(pressed, 0);
  }
});

for (const limits of [{ maturityCeiling: 12 }, { parental: { maturityCeiling: 12 } }, { locked: true }, { pin: "set" }, null])
  test("no dock or PiP without a positively admitted adult " + JSON.stringify(limits), async t => {
    const ui = await fixture(t, { limits, missingGrant: !limits });
    document.pictureInPictureEnabled = true;
    document.exitPictureInPicture = async () => {};
    const video = await ui.play();
    video.requestPictureInPicture = async () => assert.fail("restricted playback");
    video.dispatchEvent(new FakeEvent("playing"));
    assert.ok(ui.find("pl-mini").hidden && ui.find("pl-pip").hidden);
    assert.ok(video.disablePictureInPicture);
  });

test("a paused dock loses authority before a delayed shared-profile notification or restore", async t => {
  const ui = await fixture(t);
  const video = await ui.play();
  video.pause();
  ui.enter();
  ui.revoke();
  ui.find("pl-mini-restore").click();
  assert.ok(!ui.player.isPlayerOpen() && !ui.docked());
  assert.ok(!ui.routes.includes("restore"));
});

test("a profile change prevents platform requests on the previous video even after play resumes", async t => {
  const ui = await fixture(t);
  const video = await ui.play();
  window.dispatchEvent(new Event("vortx:profile-changed"));
  video.dispatchEvent(new FakeEvent("playing"));
  assert.ok(video.disablePictureInPicture);
  assert.ok(ui.find("pl-mini").hidden && ui.find("pl-pip").hidden);
});

test("a lost explicit audio route retires the dock even while paused", async t => {
  const ui = await fixture(t);
  const video = await ui.play();
  video.sinkId = "fixture";
  video.pause();
  ui.enter();
  video.sinkId = "";
  video.dispatchEvent(new FakeEvent("sinkchange"));
  assert.ok(!ui.docked() && !ui.player.isPlayerOpen());
});

test("the desktop menu follows the presented video and clears on dock, restore, output loss and close", async t => {
  const ui = await fixture(t);
  const sent = [];
  globalThis.__TAURI__ = {
    core: { invoke: async () => assert.fail("the renderer cannot set a native window level") },
    event: { emit: async (_name, data) => sent.push(data[1]) },
  };
  t.after(() => { delete globalThis.__TAURI__; });
  const video = await ui.play();
  assert.ok(sent.at(-1) > 0);
  ui.enter();
  assert.equal(sent.at(-1), 0);
  ui.find("pl-mini-restore").click();
  assert.ok(sent.at(-1) > 0);
  video.dispatchEvent(new FakeEvent("sinkchange"));
  assert.equal(sent.at(-1), 0);
  const fresh = await ui.play();
  assert.ok(sent.at(-1) > 0);
  ui.player.close();
  assert.equal(sent.at(-1), 0);
  fresh.dispatchEvent(new FakeEvent("playing"));
  assert.equal(sent.at(-1), 0);
});
