import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";
import { Storage, seedOwned, session } from "./auth-adoption.fixtures.mjs";

// Real Detail, installation and profile admission, browser player and menus. No native shell or external requests.
registerHooks({ resolve(name, context, next) {
  const stub = name.endsWith("/nativePlayer") ? "export const playNative=async()=>{},releaseNative=()=>{}" :
    name.endsWith("/trailer") ? 'export const resolveBackendTrailer=async()=>null,userTrailerLang=()=>"",trailerTitle=()=>false,backendTrailerUrl=()=>null,backendTrailerVideoUrl=()=>null' :
    name.endsWith("/skip") && context.parentURL?.includes("/views/detail.ts") ? "export const fetchSkipSegments=async()=>[]" : null;
  return stub ? { url: "data:text/javascript," + encodeURIComponent(stub), shortCircuit: true } : next(name, context);
} });

const keys = () => [...localStorage.values].filter(([key]) => key.startsWith("vortx.web.saved-moments."));
const tick = () => new Promise(resolve => setImmediate(resolve));
let realm = 0;
async function fixture(t, account, existing) {
  globalThis.HTMLElement = class extends EventTarget {};
  const dom = createFakeDom({ Base: HTMLElement, createElement: tag => tag === "video" ? media() : undefined });
  function media() {
    return Object.assign(new dom.FakeElement("video"), {
      duration: NaN, currentTime: 0, videoWidth: 1280, videoHeight: 720, readyState: 4, ended: false,
      paused: true, muted: false, volume: 1, playbackRate: 1, textTracks: [], buffered: { length: 0 },
      seekable: { length: 1, start: () => 0, end: () => 1800 },
      play() { this.paused = false; this.dispatchEvent(new FakeEvent("play")); return Promise.resolve(); },
      pause() { this.paused = true; }, load() {}, canPlayType() { return ""; },
    });
  }
  const storage = new Storage();
  for (const [key, value] of existing ?? []) storage.setItem(key, value);
  Object.assign(globalThis, {
    document: dom.document, localStorage: storage, sessionStorage: new Storage(),
    location: { hash: "#/", href: "https://web.invalid/" },
    window: Object.assign(new EventTarget(), { setTimeout: () => 1, clearTimeout() {}, setInterval: () => 1, clearInterval() {} }),
  });
  document.documentElement.style = { setProperty() {}, removeProperty() {} };
  const playerHost = document.body.appendChild(document.createElement("div"));
  playerHost.id = "player";
  playerHost.className = "hidden";
  const detailHost = document.body.appendChild(document.createElement("div"));
  const query = "?auth-fixture=moments-" + (++realm);
  if (account) seedOwned(session(account));
  const auth = await import("./vault.ts" + query);
  auth.startSessionAuthority();
  storage.setItem("vortx.web.profiles.v1", JSON.stringify(["first", "second"].map(id => ({ id, name: id, look: {} }))));
  storage.setItem("vortx.web.activeProfile.v1", "first");
  const { openDetail, handleDetailClick, closeDetail } = await import("../views/detail.ts" + query);
  const player = await import("./player.ts" + query);
  const store = await import("./store.ts" + query);
  const profiles = await import("./profiles.ts" + query);
  const sync = [];
  store.registerCwSyncPusher(hint => sync.push(hint));
  t.after(() => { player.close(); closeDetail(); });
  const find = selector => playerHost.querySelector(selector);
  const menu = () => {
    if (find("#pl-menu-settings").hidden) find("#pl-settings-btn").click();
    return find("#pl-menu-settings");
  };
  const actions = (action) => menu().querySelectorAll(`[data-action="player-moment-${action}"]`);
  const save = () => {
    const button = actions("add")[0];
    assert.ok(button, "a current on-demand selection offers Save moment");
    button.focus();
    button.click();
  };
  let requests = 0;
  async function play({ episode = 2, type = "series", held = false, duration = 1800, file = "a", base = "one",
                        duplicate = false, playing = true, scheduled = false, height = 720, hints = {}, fields = {}, alias = false, title } = {}) {
    player.close();
    const url = "https://media.invalid/" + file + ".mp4?signature=private";
    const stream = { name: "1080p", title, url, ...fields, behaviorHints: { filename: file + ".mp4", ...hints } };
    const videos = [1, 2].map(episode => ({ id: "tt9:1:" + episode, season: 1, episode, title: "Episode " + episode }));
    const meta = { type, id: "tt9", name: "Private title", videos: type === "series" ? videos : undefined };
    if (scheduled) meta.behaviorHints = { hasScheduledVideos: true };
    const addons = (duplicate ? [base, "other"] : [base]).map(name => ({
      transportUrl: `https://${name}.invalid/key/manifest.json`, manifest: { id: "one", name: "One", resources: ["meta", "stream"] },
    }));
    storage.setItem("vortx.web.addons.v1", JSON.stringify(addons.map(a => a.transportUrl)));
    globalThis.fetch = async path => {
      requests++;
      if (String(path).includes("/meta/")) return Response.json({ meta });
      if (String(path).includes("/stream/")) return Response.json({ streams: alias ?
        [stream, { ...stream, url: url.replace("media.invalid", "MEDIA.invalid:443") }] : [stream] });
      return Response.json({});
    };
    location.hash = type === "series" ? "#/watch/series/tt9?s=1&e=" + episode : "#/detail/" + type + "/tt9";
    await openDetail(detailHost, addons, type, "tt9");
    await tick();
    const best = detailHost.querySelector('[data-action="play-best"]');
    assert.ok(best, "the selected episode has a play control");
    await handleDetailClick(best);
    await tick();
    const v = find("video");
    if (held) {
      assert.equal(v, null);
      assert.match(detailHost.textContent, /protected.*another source/i);
      return;
    }
    assert.equal(v?.src, url);
    v.currentSrc = v.src;
    v.videoHeight = height;
    v.duration = duration;
    v.dispatchEvent(new FakeEvent("loadedmetadata"));
    if (playing) v.dispatchEvent(new FakeEvent("playing"));
    return v;
  }
  return { play, actions, save, menu, find, player, store, profiles, sync, requests: () => requests };
}

test("two moments in one episode survive reopening, seek only on command and remove with focus intact", async t => {
  const f = await fixture(t);
  const v = await f.play();
  const before = f.store.exportBackup(), calls = f.requests();
  v.currentTime = 78;
  f.save();
  assert.equal(document.activeElement, f.actions("add")[0]);
  f.save();
  v.currentTime = 17;
  f.save();
  assert.deepEqual(f.actions("seek").map(b => b.textContent.trim()), ["Go to 0:17", "Go to 1:18"]);
  assert.equal(f.requests(), calls);
  assert.deepEqual(f.sync, []);
  assert.equal(f.store.exportBackup(), before);
  assert.doesNotMatch(JSON.stringify(keys()), /private|invalid|tt9|one|second|first|mp4/i);
  assert.ok(keys().length);
  const reopened = await f.play();
  assert.equal(reopened.currentTime, 0);
  f.actions("seek")[1].click();
  assert.equal(reopened.currentTime, 78);
  assert.ok(f.find("#pl-menu-settings").hidden);
  const remove = f.actions("remove")[1];
  remove.focus(); remove.click();
  assert.equal(document.activeElement, f.actions("add")[0]);
  assert.equal(f.actions("seek").length, 1);
  f.actions("remove")[0].click();
  assert.equal(keys().length, 0);
});

test("episode, runtime, picture, installation, source, viewer and account are independent", async t => {
  const f = await fixture(t, "alice");
  const v = await f.play();
  v.currentTime = 145; f.save();
  for (const variant of [{ episode: 1 }, { duration: 1799 }, { height: 1080 }, { type: "movie" }, { file: "b" }, { base: "two" }, { hints: { filename: "other.mp4" } }, { title: "Extended cut" }]) {
    await f.play(variant);
    assert.equal(f.actions("seek").length, 0, JSON.stringify(variant));
  }
  await f.play();
  assert.equal(f.actions("seek").length, 1);
  localStorage.setItem("vortx.web.activeProfile.v1", "second");
  window.dispatchEvent(new Event("vortx:profile-changed"));
  assert.equal(f.actions("seek").length, 0);
  await f.play(); assert.equal(f.actions("seek").length, 0);
  const other = await fixture(t, "bob", keys());
  await other.play();
  assert.ok(other.actions("add").length);
  assert.equal(other.actions("seek").length, 0);
});

test("no controls before acceptance, for ambiguous, live or unseekable rows, or a restricted viewer", async t => {
  const f = await fixture(t);
  for (const variant of [{ playing: false }, { duration: Infinity }, { duplicate: true }, { type: "tv" }, { scheduled: true },
      { hints: { isLive: true } }, { alias: true }]) {
    await f.play(variant);
    assert.equal(f.actions("add").length, 0, JSON.stringify(variant));
  }
  const v = await f.play();
  assert.equal(f.actions("add").length, 1);
  f.find("#pl-settings-btn").click();
  v.seekable.length = 0;
  assert.equal(f.actions("add").length, 0);
  await f.play();
  f.profiles.activeProfile().kids = true;
  window.dispatchEvent(new Event("vortx:profile-changed"));
  assert.equal(f.actions("add").length, 0);
  assert.equal(keys().length, 0);
});

test("a stale selection cannot seek, remove or write after replacement, runtime change or profile switch", async t => {
  const f = await fixture(t);
  for (const retire of [
    v => { v.duration--; }, v => { v.currentSrc += "changed"; }, v => { v.seekable.start = () => 80; },
    () => { localStorage.setItem("vortx.web.activeProfile.v1", "second"); window.dispatchEvent(new Event("vortx:profile-changed"));
      localStorage.setItem("vortx.web.activeProfile.v1", "first"); window.dispatchEvent(new Event("vortx:profile-changed")); },
  ]) {
    const v = await f.play();
    v.currentTime = 23; f.save();
    const [seek, remove, add] = ["seek", "remove", "add"].map(k => f.actions(k)[0]);
    const before = keys();
    v.currentTime = 90; retire(v);
    seek.click(); remove.click(); add.click();
    assert.equal(v.currentTime, 90);
    assert.deepEqual(keys(), before);
  }
});

test("blocked storage, malformed entries and cross-tab replacement cannot silently save or activate old times", async t => {
  const f = await fixture(t);
  const v = await f.play();
  v.currentTime = 10;
  localStorage.fault = (op, key) => { if (op === "before-set" && key.includes("saved-moments")) throw Error("quota"); };
  f.save();
  assert.match(f.menu().textContent, /could not save/i);
  assert.equal(keys().length, 0);
  localStorage.fault = undefined;
  f.save();
  const seek = f.actions("seek")[0], remove = f.actions("remove")[0];
  const [[key]] = keys();
  localStorage.setItem(key, "[9e99]");
  v.currentTime = 60; seek.click(); remove.click();
  assert.equal(v.currentTime, 60);
  assert.equal(localStorage.getItem(key), "[9e99]");
  assert.equal(f.actions("seek").length, 0);
});

test("a profile becoming restricted and an installation removal immediately clear a visible menu", async t => {
  for (const retire of [
    f => f.profiles.mergeSyncedProfiles([{ id: "first", name: "first", main: true, kids: true }]),
    () => {
      localStorage.removeItem("vortx.web.addons.v1");
      window.dispatchEvent(Object.assign(new Event("storage"), { key: "vortx.web.addons.v1" }));
    },
  ]) {
    const f = await fixture(t);
    const v = await f.play();
    v.currentTime = 13; f.save();
    const seek = f.actions("seek")[0];
    retire(f);
    assert.equal(f.actions("seek").length, 0);
    v.currentTime = 7; seek.click();
    assert.equal(v.currentTime, 7);
  }
});

test("a viewer switch during a storage read prevents a write or a jump", async t => {
  const f = await fixture(t);
  const v = await f.play();
  v.currentTime = 10; f.save();
  const before = keys(), seek = f.actions("seek")[0];
  const save = f.actions("add")[0];
  localStorage.fault = (op, key) => {
    if (op === "get" && key.startsWith("vortx.web.saved-moments.")) localStorage.values.set("vortx.web.activeProfile.v1", "second");
  };
  v.currentTime = 55; seek.click(); save.click();
  assert.equal(v.currentTime, 55);
  assert.deepEqual(keys(), before);
});

test("a movie's exact time survives a fresh session but an unknown seekable end permits no jump", async t => {
  const first = await fixture(t, "alice");
  const v = await first.play({ type: "movie" });
  v.currentTime = 15.125; first.save();
  const second = await fixture(t, "alice", keys());
  const restored = await second.play({ type: "movie" });
  second.actions("seek")[0].click();
  assert.equal(restored.currentTime, 15.125);
  const seek = second.actions("seek")[0];
  restored.currentTime = 200;
  restored.seekable.end = () => NaN;
  seek.click();
  assert.equal(restored.currentTime, 200);
});

test("a menu opened before the first picture gains controls only after the same source is admitted", async t => {
  const f = await fixture(t);
  const video = await f.play({ type: "movie", playing: false });
  assert.equal(f.actions("add").length, 0);
  video.dispatchEvent(new FakeEvent("playing"));
  await tick();
  assert.equal(f.actions("add").length, 1);
  f.save();
  video.ended = true;
  video.dispatchEvent(new FakeEvent("ended"));
  assert.equal(f.actions("seek").length, 0);
});

test("deleting a synced secondary forgets just its cuts, even after the same id returns", async t => {
  const other = await fixture(t, "bob");
  other.profiles.setActiveProfile("second");
  const foreign = await other.play();
  foreign.currentTime = 37; other.save();
  const f = await fixture(t, "alice", keys());
  const owner = await f.play();
  owner.currentTime = 5; f.save();
  const kept = keys();
  assert.equal(kept.length, 2);
  f.profiles.setActiveProfile("second");
  const secondary = await f.play({ episode: 1 });
  secondary.currentTime = 12; f.save();
  const v = await f.play();
  v.currentTime = 17; f.save();
  const held = f.actions("add")[0];
  assert.equal(keys().length, 4);
  f.profiles.deleteProfile("second");
  assert.deepEqual(keys(), kept);
  f.profiles.mergeSyncedProfiles([{ id: "first", name: "Owner", main: true }, { id: "second", name: "Restored" }]);
  f.profiles.setActiveProfile("second");
  v.currentTime = 33;
  held.click();
  assert.deepEqual(keys(), kept);
  for (const episode of [1, 2]) {
    await f.play({ episode });
    assert.equal(f.actions("add").length, 1);
    assert.equal(f.actions("seek").length, 0);
  }
  f.profiles.setActiveProfile("first");
  await f.play();
  assert.equal(f.actions("seek")[0].textContent, "Go to 0:05");
});

test("an inactive deletion cannot clear a neighbour or an unrecognised profile", async t => {
  const f = await fixture(t);
  f.profiles.setActiveProfile("second");
  const v = await f.play();
  v.currentTime = 29; f.save();
  const [[key]] = keys();
  const adjacent = key.slice(0, key.lastIndexOf(".")) + "x.other";
  localStorage.setItem(adjacent, "untouched");
  f.profiles.setActiveProfile("first");
  f.profiles.deleteProfile("missing");
  assert.equal(keys().length, 2);
  f.profiles.deleteProfile("second");
  assert.deepEqual(keys(), [[adjacent, "untouched"]]);
});

test("holding Enter or Space on a moment cannot activate Save again after removal", async t => {
  const f = await fixture(t);
  const video = await f.play();
  video.currentTime = 19; f.save();
  const remove = f.actions("remove")[0];
  remove.focus();
  assert.equal(remove.dispatchEvent(keydown("Enter", { repeat: true })), false);
  remove.click();
  video.currentTime = 25;
  assert.equal(document.activeElement, f.actions("add")[0]);
  for (const key of ["Enter", " "]) {
    const repeat = keydown(key, { repeat: true });
    document.activeElement.dispatchEvent(repeat);
    if (!repeat.defaultPrevented) document.activeElement.click();
    assert.equal(repeat.defaultPrevented, true);
  }
  assert.equal(keys().length, 0);
  assert.equal(document.activeElement.dispatchEvent(keydown("Enter")), true);
});

test("a current bookmark cannot give a protected or managed Detail row permission to use the picture", async t => {
  const f = await fixture(t);
  location.origin = "https://media.invalid";
  let draws = 0;
  const create = document.createElement.bind(document);
  document.createElement = tag => {
    const el = create(tag);
    if (tag === "canvas") el.getContext = () => ({ drawImage() { draws++; } });
    return el;
  };
  for (const row of [{ fields: { drm: {} } }, { hints: { drm: {} } }]) {
    await f.play({ type: "movie", held: true, ...row });
    assert.equal(draws, 0);
    assert.equal(f.find("#pl-snap"), null);
  }
  for (const row of [{ fields: { proxyHeaders: {} } },
    { hints: { proxyHints: {} } }, { hints: { requestHeaders: {} } }]) {
    const video = await f.play({ type: "movie", ...row });
    const before = f.requests();
    video.currentTime = 23;
    video.dispatchEvent(new FakeEvent("timeupdate"));
    assert.equal(draws, 0, JSON.stringify(row));
    assert.equal(f.find("#pl-snap").hidden, true);
    assert.ok(f.actions("add")[0], "position bookmarks remain available");
    assert.equal(f.requests(), before);
  }
  const clear = await f.play({ type: "movie" });
  clear.currentTime = 23;
  clear.dispatchEvent(new FakeEvent("timeupdate"));
  assert.equal(draws, 1);
  assert.equal(f.find("#pl-snap").hidden, false);
});
