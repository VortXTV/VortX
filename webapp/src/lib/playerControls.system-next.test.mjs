import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { registerHooks } from "node:module";
import { fileURLToPath } from "node:url";
import { createFakeDom, FakeEvent } from "./fixtures/fakeDom.mjs";

registerHooks({
  resolve(specifier, context, next) {
    if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
      const candidate = new URL(specifier + ".ts", context.parentURL);
      if (existsSync(fileURLToPath(candidate))) return { url: candidate.href, shortCircuit: true };
    }
    return next(specifier, context);
  },
});

globalThis.HTMLElement = class extends EventTarget {};
const dom = createFakeDom({
  Base: globalThis.HTMLElement,
  createElement(tag) {
    if (tag !== "video") return;
    return Object.assign(new dom.FakeElement("video"), {
      currentTime: 0, duration: 3000, readyState: 0, paused: true, volume: 0.5, playbackRate: 1,
      textTracks: [], buffered: { length: 0 }, canPlayType: () => "", load() {},
      play() { this.paused = false; this.dispatchEvent(new FakeEvent("play")); return Promise.resolve(); },
      pause() { this.paused = true; this.dispatchEvent(new FakeEvent("pause")); },
    });
  },
});
const { document } = dom;
globalThis.document = document;
document.documentElement.style = { setProperty() {}, removeProperty() {} };
globalThis.window = Object.assign(new EventTarget(), {
  setTimeout() { return 1; },
  clearTimeout() {},
  setInterval() { return 1; },
  clearInterval() {},
});
const sessionKey = "vortx.session.v1";
const profileKey = "vortx.web.profiles.v1";
const selectedKey = "vortx.web.activeProfile.v1";
const roster = [{ id: "adult", name: "Adult", look: {} }, { id: "child", name: "Child", kids: true, look: {} }];
const store = new Map([
  [sessionKey, JSON.stringify({ account: { id: "fixture" }, token: "fixture", dataKey: btoa("x".repeat(32)) })],
  [profileKey, JSON.stringify(roster)],
  [selectedKey, "adult"],
]);
globalThis.localStorage = {
  getItem: key => store.get(key) ?? null,
  setItem: (key, value) => store.set(key, value),
  removeItem: key => store.delete(key),
};
globalThis.sessionStorage = { getItem: () => null };

(await import("./vault.ts")).startSessionAuthority();
const { mountControls } = await import("./playerControls.ts");

class FakeVideo extends EventTarget {
  src = "https://video.invalid/episode.mp4";
  currentSrc = this.src;
  currentTime = 600;
  duration = 3000;
  readyState = 4;
  videoWidth = 1920;
  videoHeight = 1080;
  paused = false;
  volume = 0.5;
  playbackRate = 1;
  style = {};
  isConnected = true;
  textTracks = [];
  buffered = { length: 0 };
}

function setup(t, { context = {}, media = {}, session = {} } = {}) {
  const calls = [];
  const handlers = new Map();
  let notify;
  globalThis.MutationObserver = class {
    constructor(callback) { notify = callback; }
    observe() {}
    disconnect() { notify = undefined; }
  };
  const mediaSession = Object.assign({
    setActionHandler(action, handler) {
      calls.push([action, handler]);
      handlers.set(action, handler);
    },
  }, session);
  for (const key of ["metadata", "playbackState", "setPositionState"]) {
    Object.defineProperty(mediaSession, key, {
      get() { throw Error("unexpected read of " + key); },
      set() { calls.push([key]); },
    });
  }
  Object.defineProperty(navigator, "mediaSession", { value: mediaSession, configurable: true });
  const host = document.createElement("div");
  document.body.appendChild(host);
  const video = Object.assign(new FakeVideo(), media);
  let requests = 0;
  let available = true;
  let current = true;
  const controls = mountControls(host, video, {
    title: "Synthetic episode", skipStep: 10, onSelectSubtitle() {},
    hasNextEpisode: true,
    onNextEpisode() { requests++; available = false; },
    systemNextAllowed: () => available,
    canSeek: () => current,
    ...context,
  });
  t.after(() => {
    controls.dispose(); host.remove();
    delete navigator.mediaSession;
    delete globalThis.MutationObserver;
    document.hidden = false;
  });
  return {
    calls, handlers, host, video, controls,
    next: () => handlers.get("nexttrack"),
    requests: () => requests,
    allow(value) { available = value; },
    own(value) { current = value; },
    mutation() { notify?.(); },
    signal(type) { video.dispatchEvent(new Event(type)); },
  };
}

test("system Next uses the explicit episode action once and does not publish media fields", t => {
  const ui = setup(t);
  const press = ui.next();
  assert.equal(typeof press, "function");
  document.hidden = true;
  document.dispatchEvent({ type: "visibilitychange" });
  assert.equal(ui.next(), press, "the same authorized video can use Next from the lock screen");
  press({ action: "nexttrack" });
  assert.equal(ui.requests(), 1);
  assert.equal(ui.next(), null, "a pending request retires the action immediately");
  press({ action: "nexttrack" });
  assert.equal(ui.requests(), 1, "a callback queued before removal cannot repeat the request");
  ui.allow(true);
  ui.signal("timeupdate");
  assert.notEqual(ui.next(), press);
  ui.host.querySelector("#pl-next").click();
  assert.equal(ui.requests(), 2, "the visible button still invokes the same episode action");
  assert.equal(ui.next(), null);
  assert.deepEqual(ui.calls.map(([action]) => action), ["nexttrack", "nexttrack", "nexttrack", "nexttrack"]);
});

test("loading, errors, pause, casting and stale ownership keep system Next honest", t => {
  const remote = Object.assign(new EventTarget(), { state: "disconnected" });
  const ui = setup(t, { media: { readyState: 0, remote } });
  assert.equal(ui.next(), undefined);
  ui.video.readyState = 4;
  ui.signal("playing");
  const initial = ui.next();
  assert.equal(typeof initial, "function");
  ui.video.paused = true;
  ui.signal("pause");
  assert.equal(ui.next(), initial, "the paused ordinary video still has a manual Next action");
  remote.state = "connecting";
  remote.dispatchEvent(new Event("connecting"));
  assert.equal(ui.next(), null);
  initial();
  assert.equal(ui.requests(), 0);
  remote.state = "disconnected";
  remote.dispatchEvent(new Event("disconnect"));
  const afterCast = ui.next();
  assert.equal(typeof afterCast, "function");
  ui.signal("loadstart");
  assert.equal(ui.next(), null);
  afterCast();
  assert.equal(ui.requests(), 0);
  ui.signal("loadeddata");
  const afterLoad = ui.next();
  assert.equal(typeof afterLoad, "function");
  ui.video.error = { code: 2 };
  ui.signal("error");
  assert.equal(ui.next(), null);
  ui.video.error = null;
  ui.signal("playing");
  const afterError = ui.next();
  assert.equal(typeof afterError, "function");
  ui.own(false);
  afterError();
  assert.equal(ui.requests(), 0, "ownership is checked against a queued press even before the next render");
  assert.equal(ui.next(), null);
});

test("excluded playback and unsupported browsers leave the transport alone", async t => {
  for (const context of [
    { privatePlayback: true }, { protectedPlayback: true }, { live: true },
    { hasNextEpisode: false }, { onNextEpisode: undefined }, { systemNextAllowed: undefined },
    { systemNextAllowed: () => false },
  ]) {
    await t.test(JSON.stringify(context), tt => {
      const ui = setup(tt, { context });
      assert.deepEqual(ui.calls, []);
    });
  }
  await t.test("unsupported nexttrack", tt => {
    const attempts = [];
    const ui = setup(tt, { session: { setActionHandler(action, handler) {
      attempts.push([action, handler]);
      throw Error("NotSupportedError");
    } } });
    ui.signal("playing");
    ui.signal("timeupdate");
    assert.equal(attempts.length, 1, "a rejected action is left to browser defaults");
    assert.equal(attempts[0][0], "nexttrack");
    ui.host.querySelector("#pl-next").click();
    assert.equal(ui.requests(), 1);
  });
});

test("an overlay or a profile switch invalidates an already queued system press", t => {
  const ui = setup(t);
  const press = ui.next();
  assert.equal(typeof press, "function");
  const dialog = document.createElement("dialog");
  dialog.setAttribute("open", "");
  document.body.appendChild(dialog);
  t.after(() => dialog.remove());
  press();
  assert.equal(ui.requests(), 0);
  assert.equal(ui.next(), null);
  dialog.remove();
  ui.video.paused = true;
  ui.mutation();
  const restored = ui.next();
  assert.equal(typeof restored, "function");
  ui.host.querySelector("#pl-settings-btn").click();
  restored();
  assert.equal(ui.requests(), 0);
  assert.equal(ui.next(), null);
  ui.host.querySelector("#pl-settings-btn").click();
  ui.mutation();
  const beforeSwitch = ui.next();
  assert.equal(typeof beforeSwitch, "function");
  window.dispatchEvent(new Event("vortx:profile-changed"));
  assert.equal(ui.next(), null);
  ui.signal("timeupdate");
  beforeSwitch();
  assert.equal(ui.requests(), 0);
  assert.equal(ui.next(), null, "round trips cannot revive the retired video action");
});

test("a sync repaint retains system Next only for the mounted viewer", t => {
  let same = true;
  const ui = setup(t, { context: { sameViewer: () => same } });
  const repaint = () => window.dispatchEvent(Object.assign(new Event("vortx:profile-changed"), {
    detail: { fromSync: true },
  }));
  repaint();
  const press = ui.next();
  assert.equal(typeof press, "function");
  same = false;
  repaint();
  assert.equal(ui.next(), null);
  same = true;
  repaint();
  press();
  assert.equal(ui.requests(), 0);
  assert.equal(ui.next(), null);
});

test("a deliberate profile change still retires a locally confirmed viewer", t => {
  const ui = setup(t, { context: { sameViewer: () => true } });
  assert.equal(typeof ui.next(), "function");
  window.dispatchEvent(new Event("vortx:profile-changed"));
  assert.equal(ui.next(), null);
});

test("page exit removes Next and retires its callback", t => {
  const ui = setup(t);
  const press = ui.next();
  assert.equal(typeof press, "function");
  window.dispatchEvent(new Event("pagehide"));
  assert.equal(ui.next(), null);
  press();
  ui.signal("timeupdate");
  assert.equal(ui.requests(), 0);
  assert.equal(ui.next(), null);
});

test("the real player binds Next to its loaded source and retires it before a replacement", async t => {
  const player = await import("./player.ts");
  const host = document.createElement("div");
  host.id = "player";
  host.classList.add("hidden");
  document.body.appendChild(host);
  let handler;
  let calls = 0;
  Object.defineProperty(navigator, "mediaSession", {
    configurable: true,
    value: { setActionHandler(action, callback) {
      assert.equal(action, "nexttrack");
      handler = callback;
    } },
  });
  t.after(() => { player.close(); host.remove(); delete navigator.mediaSession; });
  const first = "https://video.invalid/first.mp4", second = "https://video.invalid/second.mp4";
  const start = (url, episode) => player.play(url, "Synthetic", {
    item: { id: "tt100", name: "Synthetic", type: "series", resumeId: episode },
    systemNextAllowed: address => address === url,
    onNextEpisode: () => calls++,
  });
  const decoded = (v, url) => {
    Object.assign(v, { currentSrc: url, readyState: 4, videoWidth: 1920, videoHeight: 1080 });
    v.dispatchEvent(new FakeEvent("loadeddata"));
  };
  await start(first, "tt100:1:1");
  const old = host.querySelector("video");
  assert.equal(handler, undefined);
  decoded(old, first);
  const stale = handler;
  assert.equal(typeof stale, "function");
  old.currentSrc = second;
  stale();
  assert.equal(handler, null);
  assert.equal(calls, 0, "a decoded but replaced source cannot use the old episode's action");

  await start(second, "tt100:1:2");
  const current = host.querySelector("video");
  decoded(current, second);
  assert.equal(typeof handler, "function");
  stale();
  old.dispatchEvent(new FakeEvent("playing"));
  assert.equal(calls, 0);
  handler();
  assert.equal(calls, 1);
  assert.equal(handler, null);
});

test("child profiles are not offered Next even if a caller supplies an eligible target", t => {
  store.set(selectedKey, "child");
  t.after(() => store.set(selectedKey, "adult"));
  const ui = setup(t);
  assert.deepEqual(ui.calls, []);
});

test("canceling an automatic advance keeps the eligible manual Next action available", t => {
  let status = "ready";
  const ui = setup(t, { context: {
    autoAdvance: { status: () => status, stay: () => { status = "stay"; } },
  } });
  ui.video.currentTime = 2990;
  ui.signal("timeupdate");
  const stay = ui.host.querySelector("#pl-stay");
  assert.equal(stay.hidden, false);
  stay.click();
  assert.equal(status, "stay");
  assert.equal(ui.requests(), 0);
  const press = ui.next();
  assert.equal(typeof press, "function");
  press();
  assert.equal(ui.requests(), 1);
});

test("routine clock and overlay refreshes never request full episode confirmation", t => {
  let confirmations = 0;
  let retained = true;
  const ui = setup(t, { context: {
    systemNextAllowed(confirm) {
      if (confirm) {
        confirmations++;
        retained = false;
      }
      return retained;
    },
  } });
  const press = ui.next();
  assert.equal(typeof press, "function");
  for (let tick = 0; tick < 20; tick++) {
    ui.signal("timeupdate");
    ui.mutation();
  }
  assert.equal(confirmations, 0);
  press();
  assert.equal(confirmations, 1);
  assert.equal(ui.requests(), 0, "confirmation can withdraw an advertised target before navigation");
  assert.equal(ui.next(), null);
  ui.signal("timeupdate");
  assert.equal(ui.next(), null);
});
