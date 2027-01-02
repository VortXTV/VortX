import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";
import { Storage, seedOwned, session } from "./auth-adoption.fixtures.mjs";

// Real HTML player, menu, profile selection and authority checks. Only the native shell and video device are absent.
registerHooks({ resolve(name, context, next) {
  if (/\/player\.ts/.test(context.parentURL ?? "") && ["./desktop", "./nativePlayer"].includes(name)) {
    return { url: "data:text/javascript,export const nativePlaybackOwned=()=>false,releaseNative=()=>{}", shortCircuit: true };
  }
  if (name === "hls.js" && globalThis.TestAnimationHls) {
    return { url: "data:text/javascript,export const ErrorTypes={NETWORK_ERROR:'network',MEDIA_ERROR:'media'};export default globalThis.TestAnimationHls#" + realm, shortCircuit: true };
  }
  return next(name, context);
} });
let realm = 0;
const rateKeys = () => [...localStorage.values].filter(([key]) => key.startsWith("vortx.web.playback-rate."));
async function fixture(t, account, nativeHLS = false) {
  const timers = new Map();
  let id = 0;
  globalThis.HTMLElement = class extends EventTarget {};
  const dom = createFakeDom({ Base: HTMLElement, createElement: tag => tag === "video" ? media() : undefined });
  function media() {
    return Object.assign(new dom.FakeElement("video"), {
      duration: NaN, currentTime: 0, videoWidth: 1280, videoHeight: 720, readyState: 4,
      ended: false, paused: true, muted: false, volume: 1, playbackRate: 1, textTracks: [], buffered: { length: 0 },
      play() { this.paused = false; this.dispatchEvent(new FakeEvent("play")); return Promise.resolve(); },
      pause() { this.paused = true; }, load() {}, canPlayType() { return nativeHLS ? "probably" : ""; },
    });
  }
  Object.assign(globalThis, {
    document: dom.document, localStorage: new Storage(), sessionStorage: new Storage(),
    window: Object.assign(new EventTarget(), {
      setTimeout(fn, ms) { timers.set(++id, { fn, ms }); return id; }, clearTimeout(i) { timers.delete(i); },
    }),
    fetch() { throw Error("unexpected network"); },
  });
  document.documentElement.style = { setProperty() {}, removeProperty() {} };
  const host = document.createElement("div");
  host.id = "player";
  host.className = "hidden";
  document.body.appendChild(host);
  const query = "?auth-fixture=speed-" + (++realm);
  if (account) seedOwned(session(account));
  const auth = await import("./vault.ts" + query);
  auth.startSessionAuthority();
  localStorage.setItem("vortx.web.profiles.v1", JSON.stringify(["first", "second"].map(id => ({ id, name: id, look: {} }))));
  localStorage.setItem("vortx.web.activeProfile.v1", "first");
  const profiles = await import("./profiles.ts" + query);
  const player = await import("./player.ts" + query);
  const store = await import("./store.ts" + query);
  const { mountControls, hidePlayerControls } = await import("./playerControls.ts" + query);
  t.after(() => player.close());
  const find = selector => host.querySelector(selector);
  const video = () => find("video");
  const open = () => {
    if (find("#pl-menu-settings").hidden) find("#pl-settings-btn").click();
    return find("#pl-menu-settings");
  };
  const button = value => open().querySelector('[data-action="player-speed"][data-value="' + value + '"]');
  const choose = value => {
    const control = button(value);
    assert.ok(control && !control.disabled, "enabled speed control " + value);
    control.focus();
    control.click();
  };
  const play = async (episode, duration = 1500, options = {}) => {
    await player.play("https://media.invalid/a", "Test", {
      item: { id: "series", type: "series", resumeId: episode, name: "Test" }, ...options,
    });
    const v = video();
    v.duration = duration;
    v.dispatchEvent(new FakeEvent("loadedmetadata"));
    return v;
  };
  const hold = () => {
    find("#pl-stage").dispatchEvent(new FakeEvent("pointerdown", { button: 0, pointerId: 4, bubbles: true, isPrimary: true }));
    const job = [...timers.values()].find(t => t.ms === 450);
    assert.ok(job);
    job.fn();
  };
  const closeMenu = () => {
    if (!find("#pl-menu-settings").hidden) find("#pl-settings-btn").click();
    find("#pl-stage").focus();
  };
  const { captionEditor } = await import("./captionStyle.ts" + query);
  return { choose, button, play, video, open, profiles, player, find, store, hold, closeMenu, host, mountControls, hidePlayerControls, timers, captionEditor };
}

test("normal speed starts at 1, custom controls keep focus and enforce 0.05 steps inside 0.5–2", async t => {
  const ui = await fixture(t);
  const video = await ui.play("E1");
  assert.equal(video.playbackRate, 1);
  ui.choose("faster");
  assert.equal(video.playbackRate, 1.05);
  assert.equal(document.activeElement, ui.button("faster"));
  assert.match(ui.open().textContent, /1\.05×/);
  assert.equal(ui.button("remember").getAttribute("role"), "menuitemcheckbox");
  assert.equal(ui.button("remember").getAttribute("aria-checked"), "false");
  ui.choose("slower");
  ui.choose("0.5");
  assert.ok(ui.button("slower").disabled);
  ui.choose("2");
  assert.ok(ui.button("faster").disabled);
  ui.choose("slower");
  assert.equal(video.playbackRate, 1.95);
  ui.choose("faster");
  assert.ok(document.activeElement.isConnected && !document.activeElement.disabled, "the upper bound keeps usable focus");
  assert.equal(rateKeys().length, 0);
  assert.equal((await ui.play("E2")).playbackRate, 1, "unsaved changes last one play");
});

test("remembered normal speed reaches Next, brackets and reset, never a temporary hold or an external rate", async t => {
  const ui = await fixture(t);
  let started;
  const video = await ui.play("E1", 1500, { onNextEpisode() { started = ui.play("E2"); } });
  const backup = ui.store.exportBackup();
  ui.choose("1.25");
  ui.choose("faster");
  ui.choose("remember");
  assert.equal(ui.button("remember").getAttribute("aria-checked"), "true");
  assert.equal(ui.store.exportBackup(), backup);
  assert.equal(rateKeys().length, 1);
  const saved = rateKeys();
  ui.closeMenu();
  ui.hold();
  assert.equal(video.playbackRate, 2);
  video.dispatchEvent(new FakeEvent("ratechange"));
  assert.deepEqual(rateKeys(), saved);
  window.dispatchEvent(new Event("blur"));
  assert.equal(video.playbackRate, 1.3);
  video.playbackRate = 1.6;
  video.dispatchEvent(new FakeEvent("ratechange"));
  assert.match(ui.open().textContent, /1\.6×/);
  assert.deepEqual(rateKeys(), saved);
  ui.closeMenu();
  document.body.dispatchEvent(keydown("]", { code: "BracketRight" }));
  assert.equal(video.playbackRate, 1.75);
  video.currentTime = video.duration;
  video.ended = true;
  video.dispatchEvent(new FakeEvent("ended"));
  assert.equal((await started).playbackRate, 1.75);
  ui.choose("reset");
  assert.equal(ui.video().playbackRate, 1);
  assert.equal(rateKeys().length, 0);
  assert.equal((await ui.play("E3")).playbackRate, 1);
});

test("unsaved speed follows one source rebuild and a retired menu cannot save it", async t => {
  const ui = await fixture(t);
  const first = await ui.play("E1", 1500, { fallbacks: ["https://media.invalid/a", "https://media.invalid/b"] });
  ui.choose("slower");
  const old = ui.button("remember");
  first.dispatchEvent(new FakeEvent("error"));
  const current = ui.video();
  assert.notEqual(current, first);
  current.duration = 1500;
  current.dispatchEvent(new FakeEvent("loadedmetadata"));
  assert.equal(current.playbackRate, 0.95);
  old.click();
  assert.equal(rateKeys().length, 0);
  assert.equal((await ui.play("E2")).playbackRate, 1);
});

test("another profile and an A to B to A switch never retarget an old editor", async t => {
  const ui = await fixture(t, "account-first");
  const first = await ui.play("E1");
  ui.choose("1.5");
  ui.choose("remember");
  const stale = ui.button("reset"), saved = rateKeys();
  assert.doesNotMatch(JSON.stringify(saved), /account-first|second/);
  assert.equal(stale.disabled, false);
  stale.focus();
  ui.profiles.setActiveProfile("second");
  assert.equal(ui.find("#pl-menu-settings").hidden, false);
  assert.ok(ui.button("reset").disabled);
  const active = document.activeElement;
  assert.ok(active.isConnected && !active.disabled, "focus moves off the retired speed button");
  assert.equal(active, ui.open().querySelector('[data-action="player-aspect"][aria-checked="true"]'));
  ui.profiles.setActiveProfile("first");
  stale.click();
  ui.button("1.75")?.click();
  assert.deepEqual(rateKeys(), saved);
  assert.equal(first.playbackRate, 1);
  ui.profiles.setActiveProfile("second");
  assert.equal((await ui.play("E2")).playbackRate, 1);
  ui.choose("0.75");
  ui.choose("remember");
  ui.profiles.setActiveProfile("first");
  assert.equal((await ui.play("E3")).playbackRate, 1.5);
  ui.choose("remember");
  assert.equal(ui.video().playbackRate, 1.5, "opting out preserves the current speed");
  assert.equal((await ui.play("E4")).playbackRate, 1);
});

test("a guest editor cannot save or recall across a tab sign-in before a storage event", async t => {
  const ui = await fixture(t);
  await ui.play("E1");
  ui.choose("1.25");
  ui.choose("remember");
  const reset = ui.button("reset");
  const before = rateKeys();
  seedOwned(session("another"));
  sessionStorage.values.clear();
  reset.click();
  assert.deepEqual(rateKeys(), before);
  assert.equal((await ui.play("E2")).playbackRate, 1);
  assert.ok(ui.button("remember").disabled);
});

test("unknown and live durations and a finite HLS live window never inherit saved speed", async t => {
  const ui = await fixture(t);
  await ui.play("E1");
  ui.choose("1.75");
  ui.choose("remember");
  const saved = rateKeys();
  const v = await ui.play("live", NaN);
  assert.equal(v.playbackRate, 1);
  v.duration = Infinity;
  v.dispatchEvent(new FakeEvent("durationchange"));
  assert.ok(ui.button("faster").disabled);
  ui.closeMenu();
  document.body.dispatchEvent(keydown("]", { code: "BracketRight" }));
  assert.equal(v.playbackRate, 1);
  v.duration = 400;
  v.dispatchEvent(new FakeEvent("durationchange"));
  assert.equal(v.playbackRate, 1.75);
  v.duration = Infinity;
  v.dispatchEvent(new FakeEvent("durationchange"));
  assert.equal(v.playbackRate, 1);
  ui.player.close();
  const media = document.createElement("video");
  ui.host.appendChild(media);
  const controller = ui.mountControls(ui.host, media, { title: "Live", skipStep: 10, onSelectSubtitle() {} });
  controller.setHls({ latestLevelDetails: { live: true } });
  media.duration = 450;
  media.dispatchEvent(new FakeEvent("loadedmetadata"));
  assert.equal(media.playbackRate, 1);
  assert.ok(ui.button("faster").disabled);
  assert.deepEqual(rateKeys(), saved);
  controller.dispose();
});

test("Quality follows the requested HLS setting while the current rendition changes", async t => {
  const ui = await fixture(t);
  const video = document.createElement("video");
  ui.host.appendChild(video);
  const controller = ui.mountControls(ui.host, video, { title: "Film", skipStep: 10, onSelectSubtitle() {} });
  try {
    const hls = { levels: [{ height: 720 }, { height: 1080 }], currentLevel: 0, manualLevel: -1 };
    controller.setHls(hls);
    const checked = () => [...ui.open().querySelectorAll('[data-action="player-quality"]')]
      .filter(row => row.getAttribute("aria-checked") === "true").map(row => row.getAttribute("data-value"));
    assert.deepEqual(checked(), ["-1"]);
    ui.closeMenu();
    hls.manualLevel = 1;
    assert.deepEqual(checked(), ["1"]);
    assert.equal(hls.currentLevel, 0);
  } finally { controller.dispose(); }
});

for (const kind of ["throw", "ignore", "clamp"]) {
  test("an unsupported rate must report the actual speed and leave saved settings intact on " + kind, async t => {
    const ui = await fixture(t);
    const v = await ui.play("E1");
    ui.choose("1.25");
    ui.choose("remember");
    const before = rateKeys();
    let actual = 1.25;
    Object.defineProperty(v, "playbackRate", {
      get() { return actual; },
      set(value) {
        if (value === 1.25) actual = value;
        else if (kind === "throw") throw Error("unsupported");
        else if (kind === "clamp") actual = 1.1;
      },
    });
    ui.choose("1.75");
    assert.equal(actual, 1.25);
    assert.deepEqual(rateKeys(), before);
    assert.match(ui.open().textContent, /unavailable/i);
    assert.equal(ui.button("1.25").getAttribute("aria-checked"), "true");
    ui.closeMenu();
    ui.hold();
    assert.ok(ui.find("#pl-rate").hidden);
    assert.equal(actual, 1.25);
  });
}

test("a finite channel never adopts VOD speed, while a new episode confirms the rate at first playback", async t => {
  const ui = await fixture(t);
  await ui.play("E1");
  ui.choose("1.75");
  ui.choose("remember");
  const channel = await ui.play("channel", 120, { item: { id: "station", type: "TV", name: "Live" } });
  assert.equal(channel.playbackRate, 1);
  assert.ok(ui.button("faster").disabled);
  const episode = await ui.play("E2");
  assert.equal(episode.playbackRate, 1.75);
  episode.playbackRate = 1; // a browser reset between durationchange and the first frame
  episode.dispatchEvent(new FakeEvent("playing"));
  assert.equal(episode.playbackRate, 1.75);
  episode.playbackRate = 1.1;
  episode.dispatchEvent(new FakeEvent("playing"));
  assert.equal(episode.playbackRate, 1.1, "ordinary resume does not fight external controls");
});

test("a changed viewer during the preference read blocks the old rate and its editor", async t => {
  const ui = await fixture(t);
  await ui.play("E1");
  ui.choose("1.75");
  ui.choose("remember");
  const before = rateKeys();
  localStorage.fault = (op, key) => {
    if (op === "get" && key === before[0][0]) localStorage.values.set("vortx.web.activeProfile.v1", "second");
  };
  const v = await ui.play("E2");
  assert.equal(v.playbackRate, 1);
  assert.ok(ui.button("remember").disabled);
  localStorage.fault = undefined;
  localStorage.values.set("vortx.web.activeProfile.v1", "first");
  ui.button("reset").click();
  assert.deepEqual(rateKeys(), before);
});

test("one observed silent viewer change retires both speed and caption editors through A to B to A", async t => {
  const ui = await fixture(t);
  const v = await ui.play("E1");
  ui.choose("1.5");
  ui.choose("remember");
  const stale = ui.button("reset");
  const captions = ui.captionEditor();
  const before = rateKeys();
  localStorage.values.set("vortx.web.activeProfile.v1", "second");
  assert.ok(ui.captionEditor().current());
  localStorage.values.set("vortx.web.activeProfile.v1", "first");
  assert.equal(captions.current(), false);
  stale.click();
  assert.deepEqual(rateKeys(), before);
  assert.equal(v.playbackRate, 1);
  assert.ok(ui.button("remember").disabled);
});

test("a fixed profile id in a different account or native binding cannot borrow a speed", async t => {
  const a = await fixture(t, "account-a");
  await a.play("E1");
  a.choose("1.75");
  a.choose("remember");
  const [key, value] = rateKeys()[0];
  a.player.close();
  const b = await fixture(t, "account-b");
  localStorage.values.set(key, value);
  assert.equal((await b.play("E2")).playbackRate, 1);
  const select = binding => {
    const profile = { id: "first", name: "Viewer", binding, look: {} };
    b.profiles.setNativeProfiles("account.account-b", [profile]);
    b.store.setNativeAccountProjection({ scope: "account.account-b", profiles: [profile], watchRemovalsByProfile: {}, continueByProfile: {} });
  };
  select("original");
  await b.play("E3");
  b.choose("1.25");
  b.choose("remember");
  select("new");
  assert.equal((await b.play("E4")).playbackRate, 1);
  select("original");
  assert.equal((await b.play("E5")).playbackRate, 1.25);
});

test("malformed preferences and a denied save never manufacture a chosen speed", async t => {
  const ui = await fixture(t);
  await ui.play("E1");
  ui.choose("1.75");
  ui.choose("remember");
  const [key] = rateKeys()[0];
  for (const value of ["1.01", "3", "1e0", "NaN", "<script>", "<SCRIPT>"]) {
    localStorage.values.set(key, value);
    assert.equal((await ui.play("E2")).playbackRate, 1);
    assert.equal(ui.button("remember").getAttribute("aria-checked"), "false");
    assert.equal(ui.open().querySelector("script"), null);
    assert.match(ui.open().textContent, /Speed · 1×/);
  }
  localStorage.fault = (op, name) => { if (op === "before-set" && name === key) throw Error("full"); };
  ui.choose("remember");
  assert.equal(ui.button("remember").getAttribute("aria-checked"), "false");
  assert.match(ui.open().textContent, /could not save/i);
});

test("pausing or choosing normal speed during a hold cannot leave it active or persist its rate", async t => {
  const ui = await fixture(t);
  const v = await ui.play("E1");
  ui.choose("1.25");
  ui.choose("remember");
  const saved = rateKeys();
  ui.closeMenu();
  ui.hold();
  v.paused = true;
  v.dispatchEvent(new FakeEvent("pause"));
  assert.equal(v.playbackRate, 1.25);
  assert.deepEqual(rateKeys(), saved);
  await v.play();
  ui.hold();
  document.body.dispatchEvent(keydown("]", { code: "BracketRight" }));
  assert.equal(v.playbackRate, 1.5);
  assert.ok(ui.find("#pl-rate").hidden);
  assert.equal((await ui.play("E2")).playbackRate, 1.5);
});

test("a refused hold release falls back to normal and cannot replace the remembered rate", async t => {
  const ui = await fixture(t);
  const v = await ui.play("E1");
  ui.choose("1.25");
  ui.choose("remember");
  const saved = rateKeys();
  ui.closeMenu();
  ui.hold();
  let rate = v.playbackRate;
  Object.defineProperty(v, "playbackRate", { get: () => rate, set(value) {
    if (value === 1.25) throw Error("no longer supported");
    rate = value;
  } });
  window.dispatchEvent(new Event("blur"));
  assert.equal(v.playbackRate, 1);
  assert.match(ui.open().textContent, /unavailable/i);
  assert.deepEqual(rateKeys(), saved);
  assert.equal((await ui.play("E2")).playbackRate, 1.25);
});

test("a profile change during a preference write check refuses the edit", async t => {
  const ui = await fixture(t);
  await ui.play("E1");
  ui.choose("1.25");
  ui.choose("remember");
  const before = rateKeys();
  localStorage.fault = (op, key) => {
    if (op === "get" && key === before[0][0]) localStorage.values.set("vortx.web.activeProfile.v1", "second");
  };
  ui.choose("reset");
  assert.deepEqual(rateKeys(), before);
  assert.ok(ui.button("remember").disabled);
});

test("an open live menu withdraws a retired profile's remember state without changing live playback", async t => {
  const ui = await fixture(t);
  await ui.play("E1");
  ui.choose("1.25");
  ui.choose("remember");
  const live = await ui.play("Live", Infinity);
  assert.equal(ui.button("remember").getAttribute("aria-checked"), "true");
  ui.profiles.setActiveProfile("second");
  assert.equal(ui.button("remember").getAttribute("aria-checked"), "false");
  assert.ok(ui.button("remember").disabled);
  assert.equal(live.playbackRate, 1);
});

const storage = key => window.dispatchEvent(Object.assign(new Event("storage"), { key, storageArea: localStorage }));
const activeKey = "vortx.web.activeProfile.v1";

test("cross-tab active A to B to A retires the open speed and caption controls immediately", async t => {
  const ui = await fixture(t);
  const v = await ui.play("E1");
  ui.choose("1.75");
  ui.choose("remember");
  const saved = rateKeys(), stale = ui.button("reset"), caption = ui.captionEditor();
  storage("unrelated");
  assert.equal(v.playbackRate, 1.75);
  assert.equal(ui.button("remember").getAttribute("aria-checked"), "true");
  localStorage.values.set(activeKey, "second");
  storage(activeKey);
  assert.equal(v.playbackRate, 1);
  assert.equal(ui.button("remember").getAttribute("aria-checked"), "false");
  assert.ok(ui.button("remember").disabled);
  localStorage.values.set(activeKey, "first");
  storage(activeKey);
  stale.click();
  ui.button("1.5").click();
  assert.equal(caption.current(), false);
  assert.equal(v.playbackRate, 1);
  assert.deepEqual(rateKeys(), saved);
  assert.equal((await ui.play("E2")).playbackRate, 1.75);
});

for (const key of [activeKey + ".account.account-a", "vortx.web.profiles.v1", null]) {
  test("delayed cross-tab change ends a hold even if the same selection is back: " + key, async t => {
    const ui = await fixture(t);
    const v = await ui.play("E1");
    ui.choose("1.75");
    ui.choose("remember");
    const saved = rateKeys();
    ui.closeMenu();
    ui.hold();
    assert.equal(v.playbackRate, 2);
    storage(key);
    assert.equal(v.playbackRate, 1);
    assert.ok(ui.find("#pl-rate").hidden);
    window.dispatchEvent(new Event("blur"));
    assert.equal(v.playbackRate, 1);
    assert.deepEqual(rateKeys(), saved);
  });
}

test("a live menu withdraws remembered state on a cross-tab change and close removes its listener", async t => {
  const ui = await fixture(t);
  const listeners = new Set();
  const add = window.addEventListener.bind(window), remove = window.removeEventListener.bind(window);
  window.addEventListener = (type, fn, ...rest) => {
    if (type === "storage") listeners.add(fn);
    add(type, fn, ...rest);
  };
  window.removeEventListener = (type, fn, ...rest) => {
    if (type === "storage") listeners.delete(fn);
    remove(type, fn, ...rest);
  };
  await ui.play("E1");
  ui.choose("1.25");
  ui.choose("remember");
  const live = await ui.play("live", Infinity);
  assert.equal(ui.button("remember").getAttribute("aria-checked"), "true");
  storage(activeKey);
  assert.equal(ui.button("remember").getAttribute("aria-checked"), "false");
  assert.equal(live.playbackRate, 1);
  ui.player.close();
  assert.equal(listeners.size, 0);
});

test("the explicit schedule hint blocks a finite media speed independently of the progress item type", async t => {
  const ui = await fixture(t);
  await ui.play("E1");
  ui.choose("1.5");
  ui.choose("remember");
  const v = await ui.play("E2", 7200, { live: true });
  assert.ok(ui.button("faster").disabled);
  assert.equal(v.playbackRate, 1);
  assert.equal((await ui.play("E3")).playbackRate, 1.5);
});

test("a playing source drops its applied rate before a delayed storage event", async t => {
  const ui = await fixture(t);
  const v = await ui.play("E1");
  ui.choose("1.75");
  ui.choose("remember");
  localStorage.values.set(activeKey, "second");
  v.dispatchEvent(new FakeEvent("timeupdate"));
  assert.equal(v.playbackRate, 1);
  assert.equal(ui.button("remember").getAttribute("aria-checked"), "false");
  assert.ok(ui.button("remember").disabled);
});

test("H holds the configured speed only for an active picture and never saves the temporary rate", async t => {
  const ui = await fixture(t);
  const video = await ui.play("E1");
  ui.choose("1.25");
  ui.choose("remember");
  const saved = rateKeys();
  const press = (init = {}, target = ui.find("#pl-stage")) => {
    const event = keydown("h", init);
    target.dispatchEvent(event);
    return event.defaultPrevented;
  };
  const release = (key, code) => document.body.dispatchEvent(new FakeEvent("keyup", { key, code, bubbles: true }));
  assert.equal(press(), false, "open menu");
  ui.closeMenu();
  for (const flag of ["repeat", "isComposing", "metaKey", "altKey", "ctrlKey", "shiftKey"]) {
    assert.equal(press({ [flag]: true }), false, flag);
  }
  for (const target of [ui.find("#pl-play"), ui.find("#pl-vol"), ui.find("#pl-subfile")]) {
    assert.ok(target);
    assert.equal(press({}, target), false);
  }
  assert.equal(press(), true);
  assert.equal(video.playbackRate, 2);
  assert.equal(ui.find("#pl-rate").hidden, false);
  press({ repeat: true });
  release("x");
  assert.equal(video.playbackRate, 2);
  release("H");
  assert.equal(video.playbackRate, 1.25);
  assert.equal(ui.find("#pl-rate").hidden, true);
  assert.deepEqual(rateKeys(), saved);
  assert.equal(press({ code: "KeyJ" }), true);
  release("d", "KeyH");
  release("h", "KeyK");
  assert.equal(video.playbackRate, 2, "unrelated physical keys cannot release a remapped H");
  release("j", "KeyJ");
  assert.equal(video.playbackRate, 1.25, "the original key releases even after a layout change");
  assert.equal(press({ code: "" }), true);
  release("x", "KeyH");
  assert.equal(video.playbackRate, 2);
  release("H", "KeyJ");
  assert.equal(video.playbackRate, 1.25, "missing physical identity falls back to the logical key");
  for (const interrupt of [
    () => window.dispatchEvent(new Event("blur")),
    () => window.dispatchEvent(new Event("pagehide")),
    () => document.dispatchEvent(new FakeEvent("visibilitychange")),
    () => video.dispatchEvent(new FakeEvent("pause")),
    () => video.dispatchEvent(new FakeEvent("emptied")),
    () => ui.find("#pl-subs-btn").click(),
  ]) {
    assert.equal(press(), true);
    interrupt();
    assert.equal(video.playbackRate, 1.25);
    assert.equal(press({ repeat: true }), false);
  }
  ui.find("#pl-subs-btn").click();
  video.paused = true;
  assert.equal(press(), false);
  video.paused = false;
  assert.equal(press(), true);
  const live = await ui.play("E2", 120, { live: true });
  assert.equal(video.playbackRate, 1.25);
  assert.equal(press(), false);
  assert.equal(live.playbackRate, 1);
  assert.deepEqual(rateKeys(), saved);
});

test("live settings seek the admitted programme, return to live, and reject changed grants", async t => {
  const ui = await fixture(t, undefined, true);
  const old = Object.getOwnPropertyDescriptor(globalThis, "navigator");
  Object.defineProperty(globalThis, "navigator", { configurable: true, value: { userAgent: "iPhone Safari" } });
  t.after(() => old ? Object.defineProperty(globalThis, "navigator", old) : delete globalThis.navigator);
  const origin = Math.floor(Date.now() / 1000) * 1000 - 200000;
  const show = { id: "news", title: "News <img>", start: origin + 60000, end: origin + 300000 };
  let active = show;
  const url = "https://media.invalid/news.m3u8";
  await ui.player.play(url, "Channel", {
    live: true, item: { id: "station", resumeId: "station", type: "tv", name: "News" },
    liveProgramme: source => source === url ? active : undefined,
    liveChannel: () => undefined,
  });
  const video = ui.video();
  let first = 10;
  Object.assign(video, { duration: Infinity, currentTime: 190, getStartDate: () => new Date(origin),
    seekable: { length: 1, start: () => first, end: () => 195 } });
  video.dispatchEvent(new FakeEvent("loadedmetadata"));
  video.dispatchEvent(new FakeEvent("playing"));
  const restart = () => ui.open().querySelector('[data-action="player-live-restart"]');
  assert.ok(restart());
  assert.equal(restart().querySelector("img"), null);
  restart().click();
  assert.equal(video.currentTime, 60);
  active = null;
  ui.open().querySelector('[data-action="player-live-edge"]').click();
  assert.equal(video.currentTime, 192, "still able to return after the programme has ended");
  active = show;
  const stale = restart();
  first = 61;
  stale.click();
  assert.equal(video.currentTime, 192, "the beginning has left the window");
  first = 10;
  ui.closeMenu();
  const changed = restart();
  video.src = "https://media.invalid/replaced.m3u8";
  changed.click();
  assert.equal(video.currentTime, 192, "the mounted URL must still match");
  video.src = url;
  ui.closeMenu();
  const retired = restart();
  active = undefined;
  retired.click();
  assert.equal(video.currentTime, 192, "retired viewer or source");
});

test("only current live playback admits a channel press, with menus, focus and retired nodes fenced", async t => {
  const ui = await fixture(t);
  const opened = [];
  const liveChannel = step => ({ label: step < 0 ? "One" : "Two <img>", open: () => opened.push(step) });
  const item = { type: "tv", id: "news", resumeId: "news", name: "News" };
  const video = await ui.play("news", 60, { live: true, item, liveChannel });
  const next = ui.find("#pl-channel-next");
  const previous = ui.find("#pl-channel-previous");
  assert.ok(next?.hidden && previous?.hidden);
  video.dispatchEvent(new FakeEvent("playing"));
  assert.equal(next.hidden, false);
  assert.match(next.getAttribute("aria-label"), /Next channel.*Two <img>/);
  assert.equal(next.querySelector("img"),null);
  next.focus();
  ui.open();
  previous.click();
  assert.deepEqual(opened,[]);
  ui.closeMenu();
  previous.click();
  assert.deepEqual(opened,[-1]);
  const vod = await ui.play("vod", 1200, { liveChannel });
  vod.dispatchEvent(new FakeEvent("playing"));
  next.click();
  assert.deepEqual(opened,[-1],"the old channel control cannot move the new player");
  assert.equal(ui.find("#pl-channel-next"),null);
  const catchup = await ui.play("show", 1200, { live: true, liveChannel, item:{ ...item, resumeId:"programme" } });
  catchup.dispatchEvent(new FakeEvent("playing"));
  assert.equal(ui.find("#pl-channel-next"),null);
});

for (const key of ["vortx.web.addons.v1", "vortx.web.addon-order.viewer.catalog"]) {
  test("a hidden channel control is inert and storage changes remove its programme cue on " + key, async t => {
    const ui = await fixture(t);
    let allowed = true;
    const liveChannel = () => allowed ? { label: "One · Now News", open: () => assert.fail("hidden activation") } : undefined;
    const item = { type: "tv", id: "news", resumeId: "news", name: "News" };
    const video = await ui.play("news", 60, { live: true, item, liveChannel });
    video.dispatchEvent(new FakeEvent("playing"));
    const next = ui.find("#pl-channel-next");
    const stage = ui.find("#pl-stage");
    const cue = ui.find("#pl-channel-preview");
    const focus = () => {
      next.focus();
      next.dispatchEvent(new FakeEvent("focus"));
      next.dispatchEvent(new FakeEvent("focusin", { bubbles: true }));
      assert.match(cue.textContent,/Now News/);
    };
    focus();
    const hide = [...ui.timers.values()].find(job => job.ms === 3000);
    assert.ok(hide);
    hide.fn();
    assert.equal(document.activeElement, stage);
    assert.ok(stage.classList.contains("pl-hidden"));
    assert.ok(cue.hidden);
    next.click();
    assert.ok(!stage.classList.contains("pl-hidden"));
    focus();
    assert.ok(ui.hidePlayerControls());
    assert.equal(document.activeElement, stage);
    const enter = keydown("Enter");
    next.dispatchEvent(enter);
    assert.ok(enter.defaultPrevented);
    focus();
    allowed = false;
    storage(key);
    assert.ok(cue.hidden && next.hidden);
    assert.equal(cue.textContent, "");
    assert.equal(next.title, "");
    assert.equal(next.getAttribute("aria-label"), null);
    assert.equal(document.activeElement, stage);
    next.click();
  });
}

test("animation upscaling reaches Settings only on an eligible current HLS movie, clears on key or account changes", async t => {
  const ui = await fixture(t);
  const selector = '[data-action="player-animation"]';
  let stream, pending = 0, releases = 0;
  const oldLocation = globalThis.location;
  t.after(() => { delete globalThis.TestAnimationHls; globalThis.location = oldLocation; });
  globalThis.location = { origin: "https://app.invalid" };
  document.pictureInPictureElement = null;
  Object.assign(window, {
    WebGL2RenderingContext: class {}, devicePixelRatio: 1,
    getComputedStyle: () => ({ objectFit: "contain", objectPosition: "50% 50%" }),
  });
  const create = document.createElement.bind(document);
  document.createElement = tag => {
    const element = create(tag);
    if (tag === "canvas") element.getContext = () => ({
      getExtension: () => ({ loseContext() { releases++; } }),
      createProgram: () => ({}), createShader: () => ({}), createTexture: () => ({}),
      getShaderParameter: () => true, getProgramParameter: () => true,
      shaderSource() {}, compileShader() {}, attachShader() {}, deleteShader() {},
      linkProgram() {}, useProgram() {}, bindTexture() {}, texParameteri() {}, texStorage2D() {},
    });
    return element;
  };
  globalThis.TestAnimationHls = class {
    static isSupported() { return true; }
    static Events = { MANIFEST_LOADED: "master", KEY_LOADING: "key", AUDIO_TRACKS_UPDATED: "tracks",
      MEDIA_ATTACHED: "attached", ERROR: "error" };
    handlers = new Map();
    config = { emeEnabled: false };
    latestLevelDetails = { live: false, fragments: [{ encrypted: false }], encryptedFragments: [], m3u8: "#EXTM3U\n#EXT-X-ENDLIST" };
    levels = [{ attrs: { "HDCP-LEVEL": "NONE" }, _attrs: [{}], videoRange: "SDR", videoCodec: "avc1.4d401f", width: 1280, height: 720, details: this.latestLevelDetails }];
    currentLevel = 0;
    audioTracks = [];
    on(type, handler) { this.handlers.set(type, handler); }
    loadSource(url) {
      this.handlers.get("master")?.("master", { sessionKeys: null, url, levels: this.levels, iframeVariants: [],
        networkDetails: { responseText: "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1," + declaration + "\nlevel.m3u8" } });
    }
    attachMedia(video) {
      stream = this;
      this.media = video;
      ui.host.clientWidth = 1920;
      ui.host.clientHeight = 1080;
      Object.assign(video, {
        clientWidth: 1920, clientHeight: 1080, duration: 600, paused: false,
        src: "blob:https://app.invalid/asset", currentSrc: "blob:https://app.invalid/asset", mediaKeys: null, srcObject: null,
        requestVideoFrameCallback() { return ++pending; }, cancelVideoFrameCallback() { pending--; },
        getVideoPlaybackQuality: () => ({ totalVideoFrames: 1, droppedVideoFrames: 0 }),
      });
    }
    destroy() {}
  };
  let declaration = "HDCP-LEVEL=NONE";
  const play = async (live = false, permitted = true) => {
    await ui.player.play("https://media.invalid/movie.m3u8", "Film", {
      live, item: { id: "film", type: "movie", resumeId: "film", name: "Film" },
      animationEligible: () => permitted,
      sourcePresentation: () => ({ quality: "720p", pills: [], facts: [], factsLine: "", showsCached: false }),
      continuity: { minimumHeight: null, minimumFloor: null, current: () => true, automatic: () => true,
        choose() {}, measured() {}, audioChanged() {} },
    });
    ui.video().dispatchEvent(new FakeEvent("loadedmetadata"));
    ui.video().dispatchEvent(new FakeEvent("playing"));
    return ui.open().querySelector(selector);
  };
  await ui.play("direct");
  assert.equal(ui.open().querySelector(selector), null);
  assert.equal(await play(true), null);
  assert.equal(await play(false, false), null);
  for (const bad of ["HDCP-LEVEL=TYPE-1,HDCP-LEVEL=NONE", "HDCP-LEVEL=UNKNOWN", "VIDEO-RANGE=HLG",
    "HDCP-LEVEL=TYPE-0", 'SUPPLEMENTAL-CODECS="dvh1.08.06/db4h"']) {
    declaration = bad;
    assert.equal(!!(await play()), false, bad);
  }
  declaration = "HDCP-LEVEL=NONE";
  const off = await play();
  assert.equal(off?.getAttribute("role"), "menuitemcheckbox");
  assert.equal(off.getAttribute("aria-checked"), "false");
  assert.equal(pending, 0);
  off.focus();
  stream.handlers.get("key")();
  assert.equal(ui.open().querySelector(selector), null);
  assert.equal(document.activeElement, ui.find("#pl-settings-btn"));
  off.click();
  assert.equal(pending, 0);
  const toggle = await play();
  toggle.focus();
  toggle.click();
  assert.equal(pending, 1);
  assert.equal(ui.open().querySelector(selector).getAttribute("aria-checked"), "true");
  assert.equal(document.activeElement, ui.open().querySelector(selector));
  ui.profiles.setActiveProfile("second");
  assert.equal(ui.open().querySelector(selector), null);
  assert.equal(pending, 0);
  assert.equal(releases, 1);
  assert.equal(ui.video().paused, false);
});

async function frameFixture(t) {
  const ui = await fixture(t);
  const drawn = [], pending = [], saved = [], urls = [], revoked = [];
  const create = document.createElement.bind(document);
  const location = globalThis.location;
  globalThis.location = { origin: "https://media.invalid" };
  t.after(() => { globalThis.location = location; delete globalThis.TestAnimationHls; });
  t.mock.method(URL, "createObjectURL", blob => { urls.push(blob); return "blob:frame"; });
  t.mock.method(URL, "revokeObjectURL", url => revoked.push(url));
  document.createElement = tag => {
    const el = create(tag);
    if (tag === "video") el.remote = Object.assign(new EventTarget(), { state: "disconnected" });
    if (tag === "canvas") {
      el.getContext = () => ({ drawImage: image => drawn.push(image) });
      el.toBlob = (callback, type) => {
        assert.equal(type, "image/png");
        pending.push(callback);
      };
    }
    if (tag === "a") el.click = () => saved.push([el.href, el.download]);
    return el;
  };
  let current = true, clear = true;
  const play = async ({ live = false, url = "https://media.invalid/movie.mp4", owned = true, preview, duration = 3600,
    item = { id: "movie", type: "movie", name: "Movie" } } = {}) => {
    current = clear = true;
    await ui.player.play(url, "Movie", {
      item, live,
      momentSource: () => owned ? { identity: "item", current: () => current, preview } : null,
      receiverEligible: () => owned && current && clear,
      continuity: { current: () => true, automatic: () => true, minimumHeight: null, minimumFloor: 0,
        choose() {}, measured() {}, audioChanged() {} },
    });
    const video = ui.video();
    Object.assign(video, { currentSrc: video.src, srcObject: null, mediaKeys: null,
      duration: live ? Infinity : duration, currentTime: 70.9 });
    video.dispatchEvent(new FakeEvent("loadedmetadata"));
    video.dispatchEvent(new FakeEvent("playing"));
    return video;
  };
  const save = () => ui.find("#pl-snap").click();
  return { ...ui, drawn, pending, saved, urls, revoked, play, save, revoke: () => { current = false; }, restrict: () => { clear = false; } };
}

test("Save frame exports only the clicked picture once, leaves playback alone and reports the actual result", async t => {
  const ui = await frameFixture(t);
  const video = await ui.play();
  video.pause();
  ui.save();
  ui.save();
  assert.equal(ui.drawn.length, 1);
  assert.equal(ui.drawn[0], video);
  assert.equal(ui.find(".pl-flash"), null, "wait for the encoder");
  assert.equal(video.currentTime, 70.9);
  assert.ok(video.paused);
  video.currentTime = 73;
  ui.pending.shift()(new Blob());
  assert.deepEqual(ui.saved, [["blob:frame", "vortx-frame-70s.png"]]);
  assert.match(ui.find(".pl-flash").textContent, /Frame download started/);
  // A clock tick schedules the next second. Run only timers pending at this instant.
  for (const job of [...ui.timers.values()]) if (job.ms === 1000) job.fn();
  assert.deepEqual(ui.revoked, ["blob:frame"]);
  await ui.play({ live: true });
  ui.save();
  ui.pending.shift()(null);
  assert.equal(ui.saved.length, 1);
  assert.match(ui.find(".pl-flash").textContent, /unavailable|isn't available/);
  ui.save();
  ui.pending.shift()(new Blob());
  assert.equal(ui.saved.length, 2, "the local live picture is still usable");
});

test("closing the real player preserves an exact local preview through personal scene teardown and a renewed link", async t => {
  const ui = await frameFixture(t);
  const preview = { path: "/movie/tt1111111", edition: "video:1234567890abcdef:4200", current: () => true };
  const first = await ui.play({ preview });
  first.dispatchEvent(new FakeEvent("timeupdate"));
  assert.deepEqual(ui.drawn, [first]);
  ui.player.close();
  const next = await ui.play({ preview, duration: 3602, url: "https://media.invalid/movie.mp4?sig=renewed" });
  next.pause();
  const seek = ui.find("#pl-seek"), frame = ui.find("#pl-frame");
  const copied = [];
  frame.getContext = () => ({ drawImage: image => copied.push(image) });
  seek.getBoundingClientRect = () => ({ left: 0, width: next.duration });
  next.seeking = true;
  seek.dispatchEvent(new FakeEvent("pointermove", { bubbles: true, clientX: 65 }));
  assert.equal(frame.hidden, false, "the saved picture is visible before another frame is captured");
  assert.equal(copied.length, 1);
  assert.equal(copied[0].localName, "canvas");
  assert.deepEqual(ui.drawn, [first]);
});

for (const type of ["movie", "series"]) for (const direction of [-1, 1]) {
  test(`a mounted file keeps its atlas across duration corrections without a new capture or drift · ${type} ${direction}`, async t => {
    const ui = await frameFixture(t);
    const item = type === "series" ? { type, id: "tt1111111", name: "Show", resumeId: "tt1111111:1:2" }
      : { type, id: "tt1111111", name: "Movie" };
    const video = await ui.play({ item });
    video.dispatchEvent(new FakeEvent("timeupdate"));
    video.pause();
    const seek = ui.find("#pl-seek"), frame = ui.find("#pl-frame");
    frame.getContext = () => ({ drawImage() {} });
    seek.getBoundingClientRect = () => ({ left: 0, width: video.duration });
    // The window stays anchored to the original duration, even on successive corrections.
    const limit = type === "movie" ? 300 : 150;
    for (const delta of [0, 1.5, 2.4, 2.5, limit - 1, limit, limit + 0.01]) {
      video.duration = 3600 + direction * delta;
      video.dispatchEvent(new FakeEvent("durationchange"));
      seek.dispatchEvent(new FakeEvent("pointermove", { bubbles: true, clientX: 72 }));
      assert.equal(frame.hidden, delta > limit, "duration " + video.duration);
    }
    assert.deepEqual(ui.drawn, [video]);
  });
}

test("losing the row's clear transport withdraws a cached thumbnail even when the bookmark is still current", async t => {
  const ui = await frameFixture(t);
  const video = await ui.play();
  const frame = ui.find("#pl-frame");
  frame.getContext = () => ({ drawImage() {} });
  const seek = ui.find("#pl-seek");
  seek.getBoundingClientRect = () => ({ left: 0, width: video.duration });
  const hover = () => seek.dispatchEvent(new FakeEvent("pointermove", { bubbles: true, clientX: 72 }));
  video.dispatchEvent(new FakeEvent("timeupdate"));
  hover();
  assert.equal(frame.hidden, false);
  ui.restrict();
  hover();
  assert.equal(frame.hidden, true);
  assert.equal(frame.width, 0);
  video.currentTime = 300;
  video.dispatchEvent(new FakeEvent("timeupdate"));
  ui.save();
  assert.equal(ui.drawn.length, 1, "only the original admitted cell was captured");
  assert.equal(ui.pending.length, 0);
});

test("Save frame follows a hidden first picture, output changes and late protection without another seek", async t => {
  const ui = await frameFixture(t);
  document.hidden = true;
  const video = await ui.play();
  const button = ui.find("#pl-snap");
  assert.ok(button.hidden && button.disabled);
  document.hidden = false;
  document.dispatchEvent(new FakeEvent("visibilitychange"));
  await Promise.resolve();
  assert.ok(!button.hidden && !button.disabled, "already playing in the visible tab");
  video.remote.state = "connected";
  video.remote.dispatchEvent(new Event("connect"));
  assert.ok(button.hidden && button.disabled);
  video.remote.state = "disconnected";
  video.remote.dispatchEvent(new Event("disconnect"));
  await Promise.resolve();
  assert.ok(!button.hidden && !button.disabled);
  video.dispatchEvent(new FakeEvent("encrypted"));
  await Promise.resolve();
  assert.ok(button.hidden && button.disabled);
  assert.equal(ui.drawn.length, 0);
  await ui.play();
  ui.restrict();
  window.dispatchEvent(new Event("vortx:addons-changed"));
  await Promise.resolve();
  assert.ok(ui.find("#pl-snap").hidden);
});

test("Save frame drops delayed PNGs across viewer, source, receiver, visibility and playback transitions", async t => {
  const ui = await frameFixture(t);
  for (const invalidate of [
    () => ui.revoke(),
    () => ui.restrict(),
    video => { video.currentSrc = video.src = "https://media.invalid/replacement.mp4"; },
    video => video.dispatchEvent(new FakeEvent("loadstart")),
    video => video.dispatchEvent(new FakeEvent("seeking")),
    video => video.dispatchEvent(new FakeEvent("encrypted")),
    video => { video.remote = Object.assign(new EventTarget(), { state: "connected" }); },
    () => window.dispatchEvent(new Event("vortx:addons-changed")),
    video => { video.mediaKeys = {}; },
    video => { video.webkitCurrentPlaybackTargetIsWireless = true; },
    () => window.dispatchEvent(new Event("pagehide")),
    () => { ui.profiles.setActiveProfile("second"); ui.profiles.setActiveProfile("first"); },
    () => ui.play(),
    () => ui.player.close(),
  ]) {
    const video = await ui.play();
    ui.save();
    assert.equal(ui.pending.length, 1);
    await invalidate(video);
    ui.pending.shift()(new Blob());
    assert.equal(ui.urls.length, 0, String(invalidate));
    assert.equal(ui.saved.length, 0);
  }
});

test("Save frame cannot read a protected, unowned, unavailable or off-device picture", async t => {
  const ui = await frameFixture(t);
  for (const changes of [
    { mediaKeys: {} }, { srcObject: {} }, { readyState: 1 }, { seeking: true }, { error: {} },
    { webkitCurrentPlaybackTargetIsWireless: true }, { currentSrc: "https://media.invalid/replaced" },
  ]) {
    const video = await ui.play();
    Object.assign(video, changes);
    ui.save();
    assert.equal(ui.drawn.length, 0, JSON.stringify(changes));
  }
  for (const event of ["encrypted", "waitingforkey", "webkitneedkey"]) {
    const video = await ui.play();
    video.dispatchEvent(new FakeEvent(event));
    ui.save();
    assert.equal(ui.drawn.length, 0, event);
  }
  await ui.play({ owned: false });
  ui.save();
  await ui.play({ url: "https://other.invalid/media.mp4" });
  assert.equal(ui.find("#pl-snap").hidden, true, "no cross-origin readback on this player");
  ui.save();
  localStorage.setItem("vortx.web.profiles.v1", JSON.stringify([{ id: "first", name: "Viewer", kids: true }]));
  await ui.play();
  ui.save();
  assert.equal(ui.drawn.length, 0);
});

test("Save frame requires a verified clear local HLS picture, including for live playback", async t => {
  const ui = await frameFixture(t);
  const url = "https://media.invalid/live.m3u8";
  let stream, managed = false, manifest = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=80000\nlow.m3u8";
  globalThis.TestAnimationHls = class {
    static isSupported() { return true; }
    static Events = { MANIFEST_LOADED: "master", KEY_LOADING: "key", AUDIO_TRACKS_UPDATED: "audio",
      MEDIA_ATTACHED: "attached", ERROR: "error" };
    handlers = new Map();
    config = { emeEnabled: false };
    latestLevelDetails = { live: true, fragments: [{ encrypted: false }], encryptedFragments: [], m3u8: "#EXTM3U\nclear.ts" };
    levels = [{ attrs: {}, _attrs: [{}], details: this.latestLevelDetails }];
    currentLevel = 0;
    audioTracks = [];
    on(event, handler) { this.handlers.set(event, handler); }
    loadSource(url) {
      this.handlers.get("master")?.("master", { sessionKeys: null, url, levels: this.levels, iframeVariants: [],
        networkDetails: { responseText: manifest } });
    }
    attachMedia(video) { stream = this; this.media = video; video.src = managed ? "" : "blob:https://media.invalid/source"; }
    destroy() {}
  };
  const video = await ui.play({ url, live: true });
  ui.save();
  assert.equal(ui.drawn.length, 1);
  assert.equal(ui.drawn[0], video);
  ui.pending.shift()(new Blob());
  assert.equal(ui.saved.length, 1);
  ui.save();
  stream.handlers.get("key")?.();
  assert.ok(ui.find("#pl-snap").hidden, "the playlist now requires a key");
  ui.pending.shift()(new Blob());
  assert.equal(ui.saved.length, 1, "key loading retires a queued frame");
  ui.save();
  await ui.play({ url, live: true });
  stream.latestLevelDetails.fragments[0].encrypted = true;
  ui.save();
  manifest += "\n#EXT-X-SESSION-KEY:METHOD=AES-128";
  await ui.play({ url, live: true });
  ui.save();
  assert.equal(ui.drawn.length, 2);
  managed = true;
  manifest = "#EXTM3U\nclear.ts";
  await ui.play({ url, live: true });
  assert.equal(ui.find("#pl-snap").hidden, true, "managed output has no directly attached blob");
});

test("mirrored bracket keys and non-Latin H keep their physical positions", async t => {
  const ui = await fixture(t);
  const video = await ui.play("keyboard");
  document.body.dispatchEvent(keydown("[", { code: "BracketRight" }));
  assert.ok(video.playbackRate > 1);
  document.body.dispatchEvent(keydown("]", { code: "BracketLeft" }));
  assert.equal(video.playbackRate, 1);
  document.body.dispatchEvent(keydown("р", { code: "KeyH" }));
  assert.equal(video.playbackRate, 2);
  document.body.dispatchEvent(new FakeEvent("keyup", { key: "h", code: "KeyJ", bubbles: true }));
  assert.equal(video.playbackRate, 2);
  document.body.dispatchEvent(new FakeEvent("keyup", { key: "р", code: "", bubbles: true }));
  assert.equal(video.playbackRate, 1);
});

test("Live alternatives use the active player menu, reject stale actions and stay out of catch-up and VOD", async t => {
  const ui = await fixture(t);
  const item = { type: "tv", id: "news", resumeId: "news", name: "News" };
  let opened = 0, allowed = true;
  const liveAlternatives = () => allowed ? [{ key: "station.abc", label: "News <img>", detail: "Source 2 · Programme unavailable",
    primary: false, open: () => { opened++; return true; } }] : [];
  const options = { live: true, liveChannel: () => undefined, liveAlternatives, item };
  const video = await ui.play("news", 60, options);
  video.dispatchEvent(new FakeEvent("playing"));
  const target = '[data-action="player-live-alternative"]';
  const opener = ui.find("#pl-live-alternatives");
  assert.ok(opener && !opener.hidden);
  opener.click();
  const backup = ui.find(target);
  assert.ok(backup && document.activeElement === backup);
  assert.match(backup.textContent, /Backup.*News <img>.*Source 2/s);
  assert.equal(backup.querySelector("img"), null);
  assert.equal(opened, 0);
  assert.equal(ui.player.dismissPlayerSurface(), true);
  assert.equal(document.activeElement === opener, true);
  backup.click();
  assert.equal(opened, 0, "closed menu cannot navigate");
  document.documentElement.classList.add("tv");
  const remote = ui.open().querySelector(target);
  remote.focus();
  remote.dispatchEvent(keydown("Enter", { repeat: true }));
  assert.equal(opened, 0);
  remote.dispatchEvent(keydown("Enter"));
  assert.equal(opened, 1);
  allowed = false;
  remote.click();
  assert.equal(opened, 1);
  assert.equal(ui.find(target), null);
  ui.closeMenu();
  allowed = true;
  await ui.play("catchup", 60, { ...options, item: { ...item, resumeId: "past" } });
  assert.equal(ui.open().querySelector(target), null);
  remote.click();
  assert.equal(opened, 1);
  await ui.play("vod", 60, { liveAlternatives });
  assert.equal(ui.open().querySelector(target), null);
});

for (const native of [true, false]) test("Live alternatives keep " + (native ? "native HLS" : "HLS.js") +
  " failure and the TV remote on explicit choices", async t => {
  const ui = await fixture(t, undefined, native);
  const old = Object.getOwnPropertyDescriptor(globalThis, "navigator");
  Object.defineProperty(globalThis, "navigator", { configurable: true, value: { userAgent: native ? "iPhone Safari" : "Chrome" } });
  t.after(() => {
    if (old) Object.defineProperty(globalThis, "navigator", old);
    else delete globalThis.navigator;
    delete globalThis.TestAnimationHls;
  });
  let fatal, opens = 0, failed = 0;
  if (!native) globalThis.TestAnimationHls = class {
    static isSupported() { return true; }
    static Events = { MEDIA_ATTACHED: "attached", AUDIO_TRACKS_UPDATED: "audio", ERROR: "error" };
    on(event, fn) { if (event === "error") fatal = fn; }
    loadSource(url) { this.url = url; }
    attachMedia(video) { this.media = video; video.src = "blob:https://media.invalid/test"; }
    destroy() {}
  };
  document.documentElement.classList.add("tv");
  const options = { item: { type: "tv", id: "relay", name: "Relay", resumeId: "relay" },
    live: true, liveChannel: () => undefined, badSourceAutoRetry: () => false,
    continuity: { current: () => true, choose: () => failed++, minimumHeight: null, automatic: () => false },
    liveAlternatives: () => [{ key: "station.main", primary: true, label: "Main", detail: "Source 1", open: () => { opens++; return true; } }] };
  await ui.player.play("https://media.invalid/relay.m3u8", "Relay", options);
  const opener = ui.find("#pl-live-alternatives");
  assert.ok(opener && !opener.hidden);
  opener.focus();
  opener.dispatchEvent(keydown("Select", { repeat: true }));
  assert.equal(ui.find("#pl-menu-settings").hidden, true);
  opener.dispatchEvent(keydown("Select"));
  assert.match(document.activeElement.textContent, /Return to primary/);
  assert.equal(ui.player.dismissPlayerSurface(), true);
  assert.equal(document.activeElement === opener, true);
  if (native) ui.video().dispatchEvent(new FakeEvent("error"));
  else fatal("error", { fatal: true, type: "network" });
  assert.equal(failed, 1);
  assert.equal(opens, 0, "recovery never switches to the primary automatically");
});

test("a refreshed HLS playlist or fragment can withdraw recording without stopping ordinary playback", async t => {
  const ui = await frameFixture(t);
  const url = "https://media.invalid/live.m3u8", selector = '[data-action="player-recording"]';
  const m3u8 = "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXT-X-MEDIA-SEQUENCE:3\n#EXTINF:4,\na.ts\n";
  let engine;
  globalThis.TestAnimationHls = class {
    static isSupported() { return true; }
    static Events = { MANIFEST_LOADED: "master", LEVEL_LOADED: "level", FRAG_LOADED: "fragment",
      KEY_LOADING: "key", AUDIO_TRACKS_UPDATED: "audio", MEDIA_ATTACHED: "attached", ERROR: "error" };
    handlers = new Map();
    config = { emeEnabled: false };
    latestLevelDetails = { url, live: true, fragments: [{ encrypted: false }], encryptedFragments: [], m3u8 };
    levels = [{ attrs: {}, _attrs: [{}], details: this.latestLevelDetails }];
    currentLevel = 0;
    audioTracks = [];
    on(event, handler) { this.handlers.set(event, [...(this.handlers.get(event) ?? []), handler]); }
    emit(event, data) { for (const handler of this.handlers.get(event) ?? []) handler(event, data); }
    loadSource(address) { this.url = address; }
    attachMedia(video) {
      engine = this;
      this.media = video;
      video.src = video.currentSrc = "blob:https://media.invalid/source";
      this.emit("master", { url, levels: this.levels, iframeVariants: [], sessionKeys: null,
        networkDetails: { responseURL: url, responseText: m3u8, getResponseHeader: () => null } });
    }
    destroy() {}
  };
  for (const event of ["level", "fragment"]) {
    await ui.player.play(url, "Channel", {
      live: true, liveChannel: () => undefined, viewerSelectedSource: true, receiverEligible: () => true,
      item: { id: "news", type: "tv", name: "Channel", resumeId: "news" },
      liveRecording: { station: "station." + "a".repeat(64), owner: { current: () => true },
        current: () => true, programmes: () => [] },
      continuity: { current: () => true, automatic: () => true, minimumHeight: null, minimumFloor: 0,
        choose() {}, measured() {}, audioChanged() {} },
    });
    const video = ui.video();
    Object.assign(video, { duration: Infinity, currentTime: 30, mediaKeys: null, srcObject: null });
    video.dispatchEvent(new FakeEvent("loadedmetadata"));
    await video.play();
    video.dispatchEvent(new FakeEvent("playing"));
    await new Promise(resolve => setImmediate(resolve));
    assert.ok(ui.open().querySelector(selector), "clear rendition can be selected");
    ui.closeMenu();
    engine.emit(event, { networkDetails: { responseURL: url,
      getResponseHeader: key => key === "X-Allow-Recording" ? "false" : null } });
    assert.equal(!!ui.open().querySelector(selector), false, event);
    assert.equal(video.paused, false, "ordinary playback continues");
  }
});

test("Station panel supports TV navigation, current source checks and manual device-only track and fit choices", async t => {
  const ui = await fixture(t);
  document.documentElement.classList.add("tv");
  let opened = 0, saved = { language:"es", fit:"cover" }, valid = true;
  let enabled = true, programmeCurrent = true;
  const panel = {
    history(value) { enabled = value; saved = {}; return true; },
    guide: () => ({ current:() => programmeCurrent, enabled, label:"Station", now:"News <img>", next:"Weather", recent:["One","Two"].map(label => ({
      key:label, label, open() { opened++; return true; },
    })) }),
    read: () => saved,
    save: patch => { saved = patch ? {...saved,...patch} : {}; return true; },
  };
  const item = { type:"tv", id:"news", resumeId:"news", name:"News" };
  const options = { live:true, item, liveChannel:() => undefined, livePanel:() => valid ? panel : undefined };
  const video = await ui.play("news", 60, options);
  video.audioTracks = [{language:"en",enabled:true},{language:"spa",enabled:false}];
  video.dispatchEvent(new FakeEvent("loadedmetadata"));
  assert.equal(video.audioTracks[1].enabled, true, "station language wins before a manual override");
  assert.equal(video.style.objectFit,"cover");
  const launcher = ui.find("#pl-stations");
  assert.ok(launcher?.hidden);
  video.dispatchEvent(new FakeEvent("playing"));
  const stage = ui.find("#pl-stage");
  stage.focus();
  stage.dispatchEvent(keydown("ArrowUp"));
  assert.ok(document.activeElement === launcher, "TV Up reaches the live control");
  launcher.dispatchEvent(keydown("Select"));
  const overlay = ui.find("#pl-station-menu");
  assert.equal(overlay.hidden,false);
  assert.match(overlay.textContent,/News <img>.*Weather/s);
  assert.equal(overlay.querySelector("img"),null);
  assert.equal(overlay.querySelector('[data-station-action="later"]'),null, "direct video cannot enter Web Audio");
  const first = overlay.querySelector("[data-station-pick]");
  const refresh = [...ui.timers.values()].find(job => job.ms === 15000);
  refresh.fn();
  assert.ok(document.activeElement === first, "the periodic check must not rebuild or steal remote focus");
  programmeCurrent = false;
  overlay.querySelector('[data-station-action="history"]').click();
  assert.equal(enabled,true, "a stale control cannot erase history");
  programmeCurrent = true;
  const [one,two] = overlay.querySelectorAll("[data-station-pick]");
  assert.ok(document.activeElement === one);
  one.dispatchEvent(keydown("ArrowRight"));
  assert.ok(document.activeElement === two);
  two.dispatchEvent(keydown("Select",{ repeat:true }));
  assert.equal(opened,0);
  two.dispatchEvent(keydown("Escape"));
  assert.ok(overlay.hidden && document.activeElement === launcher);
  two.click();
  assert.equal(opened,0);
  ui.open().querySelector('[data-action="player-audio"][data-value="0"]').click();
  assert.equal(saved.language,"en");
  ui.open().querySelector('[data-action="player-aspect"][data-value="fill"]').click();
  assert.equal(saved.fit,"fill");
  assert.equal(localStorage.getItem("vortx.web.player.aspect.v1"),null);
  ui.closeMenu();
  launcher.click();
  const choice = overlay.querySelector("[data-station-pick]");
  valid = false;
  choice.click();
  assert.equal(opened,0);
  assert.equal(overlay.hidden,true);
  valid = true;
  video.dispatchEvent(new FakeEvent("playing"));
  launcher.click();
  overlay.querySelector('[data-station-action="history"]').click();
  assert.equal(enabled,false);
  assert.equal(overlay.querySelector('[data-station-action="aspect"]'),null);
  assert.equal(overlay.querySelector("[data-station-pick]"),null);
  assert.match(overlay.textContent,/Weather/);
  overlay.querySelector('[data-station-action="history"]').click();
  assert.equal(enabled,true);
  overlay.querySelector('[data-station-action="clear"]').click();
  assert.equal(enabled,true);
  const selected = overlay.querySelector("[data-station-pick]");
  selected.focus();
  selected.dispatchEvent(keydown("Enter"));
  assert.equal(opened,1);
  await ui.play("past",60,{...options,item:{...item,resumeId:"past"}});
  assert.equal(ui.find("#pl-stations"),null);
  selected.click();
  assert.equal(opened,1);
  await ui.play("movie",100,{livePanel:options.livePanel});
  assert.equal(ui.find("#pl-stations"),null);
});

test("Station audio delay reaches only one verified MSE source and retires on a key request", async t => {
  const ui = await fixture(t), oldLocation = globalThis.location;
  let stream, sources = 0, closes = 0, connections = 0, delay = 200, enabled = true, resume;
  globalThis.location = {origin:"https://app.invalid"};
  t.after(() => { delete globalThis.TestAnimationHls; globalThis.location = oldLocation; });
  const time = {value:0};
  window.AudioContext = class {
    state = delay ? "running" : "suspended";
    resume() { return new Promise(done => { resume = () => { this.state = "running"; done(); }; }); }
    createDelay() { return {delayTime:time,connect() {},disconnect() {}}; }
    createMediaElementSource(video) {
      assert.ok(video === ui.video());
      sources++;
      return {connect() {},disconnect() {}};
    }
    async close() { closes++; }
  };
  globalThis.TestAnimationHls = class {
    static isSupported() { return true; }
    static Events = { MANIFEST_LOADED:"master", KEY_LOADING:"key", AUDIO_TRACKS_UPDATED:"tracks",
      MEDIA_ATTACHED:"attached", ERROR:"error" };
    handlers = new Map();
    config = {emeEnabled:false};
    latestLevelDetails = {live:true, fragments:[{encrypted:false}], encryptedFragments:[], m3u8:"#EXTM3U\n#EXTINF:6,\n1.ts"};
    levels = [{attrs:{}, details:this.latestLevelDetails}];
    currentLevel = 0;
    audioTracks = [];
    on(type, handler) { this.handlers.set(type,handler); }
    loadSource(url) {
      this.url = url;
      connections++;
      this.handlers.get("master")("master", {sessionKeys:null, url, levels:this.levels, iframeVariants:[],
        networkDetails:{responseText:"#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nlevel.m3u8"}});
    }
    attachMedia(video) {
      stream = this;
      this.media = video;
      Object.assign(video, {duration:Infinity, paused:false, src:"blob:https://app.invalid/asset",
        currentSrc:"blob:https://app.invalid/asset", mediaKeys:null, srcObject:null});
    }
    destroy() {}
  };
  const panel = {
    guide:() => ({current:() => true, enabled, label:"News", recent:[]}),
    read:() => ({delay}),
    save:patch => { delay = patch?.delay ?? 0; return true; },
    history:value => { enabled = value; delay = 0; return true; },
  };
  const options = {live:true, item:{type:"tv", id:"n", resumeId:"n", name:"News"},
    liveChannel:() => undefined, livePanel:() => panel};
  await ui.player.play("https://media.invalid/channel.m3u8","News",options);
  const video = ui.video();
  video.dispatchEvent(new FakeEvent("loadedmetadata"));
  video.dispatchEvent(new FakeEvent("playing"));
  assert.equal(time.value,0.2);
  ui.find("#pl-stations").click();
  const step = '[data-station-action="later"]';
  ui.find(step).click();
  await Promise.resolve();
  assert.equal(delay,250);
  assert.equal(time.value,0.25);
  document.hidden = true;
  document.dispatchEvent(new FakeEvent("visibilitychange"));
  assert.ok(ui.find("#pl-station-menu").hidden);
  assert.ok(ui.find("#pl-stations").hidden);
  document.hidden = false;
  document.dispatchEvent(new FakeEvent("visibilitychange"));
  assert.equal(ui.find("#pl-stations").hidden,false);
  assert.equal(time.value,0.25);
  ui.find("#pl-stations").click();
  stream.handlers.get("key")();
  assert.equal(time.value,0);
  assert.equal(ui.find(step),null);
  assert.equal(connections,1);
  assert.equal(sources,1);
  ui.player.close();
  assert.equal(closes,1);

  delay = 0;
  await ui.player.play("https://media.invalid/second.m3u8","News",options);
  ui.video().dispatchEvent(new FakeEvent("loadedmetadata"));
  ui.video().dispatchEvent(new FakeEvent("playing"));
  ui.find("#pl-stations").click();
  for (const action of ["forget", "clear", "history", "close"]) {
    resume = undefined;
    ui.find(step).click();
    assert.equal(typeof resume,"function");
    ui.find('[data-station-action="' + action + '"]').click();
    if (action === "history") ui.find('[data-station-action="history"]').click();
    if (action === "close") ui.find("#pl-stations").click();
    resume();
    await new Promise(done => setImmediate(done));
    assert.equal(sources,1, action + " must cancel pending capture");
    assert.equal(delay,0, action + " must retire a deferred save");
  }
  const { purgeAllLiveMemory } = await import("./liveGuide.ts?auth-fixture=speed-" + realm);
  purgeAllLiveMemory();
  assert.ok(ui.find("#pl-station-menu").hidden, "purge clears the open panel without waiting for a timer");
  assert.ok(ui.find("#pl-stations").hidden);
});

test("source fallback during one video preserves a manual night choice", async t => {
  const ui=await fixture(t);
  const first=await ui.play("E1",1500,{fallbacks:["https://media.invalid/a","https://media.invalid/b"]});
  const choice=mode=>ui.open().querySelector('[data-action="player-night"][data-value="'+mode+'"]');
  assert.equal(first.volume,1);
  choice('on').click();
  assert.equal(first.volume,.5);
  assert.equal(choice('on').getAttribute("aria-checked"),"true");
  first.dispatchEvent(new FakeEvent("error"));
  const next=ui.video();
  assert.notEqual(next,first);
  next.duration=1500;next.dispatchEvent(new FakeEvent("loadedmetadata"));
  assert.deepEqual({level:next.volume,choice:choice("on").getAttribute("aria-checked")},{level:.5,choice:"true"});
  assert.equal((await ui.play("E2")).volume,1);
  assert.equal(choice('auto').getAttribute("aria-checked"),"true");
});
