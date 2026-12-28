import { test, afterEach } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

// Exercise the actual controls. Only the device, monotonic clock and desktop bridge are synthetic.
const bridge = globalThis.__problemBridge = {};
registerHooks({ resolve(specifier, context, next) {
  if (context.parentURL?.endsWith("/nativePlayer.ts") && specifier === "./desktop") {
    const module = `const b = globalThis.__problemBridge;
      export const torrentFile = f => f, nativePlaybackOwned = () => b.owns,
        captureNativePlayback = () => () => b.owns, captureNativeSound = () => undefined, captureNativeTracks = () => undefined, captureNativeReplay = () => undefined, playTorrent = async () => b.start,
        stopTorrent = async () => {}, setNativePaused = async () => {}, seekNative = async () => {},
        onNativeProgress = async cb => { b.progress = cb; return () => {}; },
        nativeStatus = async details => { b.requests.push(details); return b.status; };`;
    return { url: "data:text/javascript," + encodeURIComponent(module), shortCircuit: true };
  }
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
    return { url: new URL(specifier + ".ts", context.parentURL).href, shortCircuit: true };
  }
  return next(specifier, context);
} });

globalThis.HTMLElement = class extends EventTarget {};
globalThis.document = createFakeDom({ Base: HTMLElement }).document;
document.documentElement.style = { setProperty() {}, removeProperty() {} };
const store = new Map(), copies = [], writes = [], timers = new Map();
let clock = 0, nextTimer = 0, controls, video;
const schedule = (fn, ms, repeat) => { timers.set(++nextTimer, { fn, ms, repeat }); return nextTimer; };
globalThis.window = Object.assign(new EventTarget(), {
  setTimeout: (fn, ms) => schedule(fn, ms, false), clearTimeout: id => timers.delete(id),
  setInterval: (fn, ms) => schedule(fn, ms, true), clearInterval: id => timers.delete(id),
});
Object.assign(globalThis, { setInterval: window.setInterval, clearInterval: window.clearInterval });
Object.defineProperty(performance, "now", { value: () => clock });
Object.defineProperty(navigator, "clipboard", { value: { writeText: async value => copies.push(value) } });
globalThis.localStorage = { getItem: key => store.get(key) ?? null, setItem(key, value) { writes.push(key); store.set(key, value); },
  removeItem(key) { writes.push(key); store.delete(key); } };
globalThis.sessionStorage = { getItem: () => null };
const profilesKey = "vortx.web.profiles.v1";
const adult = [{ id: "adult", name: "SecretViewer" }, { id: "child", name: "Junior", kids: true }];
store.set(profilesKey, JSON.stringify(adult));
store.set("vortx.web.activeProfile.v1", "adult");
(await import("./vault.ts")).startSessionAuthority();
const { mountControls } = await import("./playerControls.ts");
const { playNative, closeNative } = await import("./nativePlayer.ts");
const host = document.body.appendChild(document.createElement("div"));
host.id = "player";
const get = key => host.querySelector("[data-problem-" + key + "]");
function press(key) {
  const button = get(key);
  assert.ok(button && !button.closest("[hidden]") && !button.disabled, "enabled " + key);
  button.click();
}
function mount(options = {}) {
  host.classList.remove("hidden");
  video = Object.assign(host.appendChild(document.createElement("video")), {
    currentTime: 1234, paused: false, readyState: 0, duration: 10000, muted: false,
    playbackRate: 1, volume: 1, textTracks: [], buffered: { length: 0 },
    src: "https://private.invalid/media?token=SecretToken", pause() {}, play: async () => {},
  });
  controls = mountControls(host, video, { title: "SecretTitle", skipStep: 10,
    canSeek: () => true, onSelectSubtitle() {}, ...options });
  writes.length = 0;
}
function menu() { host.querySelector("#pl-settings-btn").click(); }
function consent() { menu(); press("open"); press("start"); }
const emit = type => video.dispatchEvent(new FakeEvent(type));
const send = (key, init) => document.activeElement.dispatchEvent(keydown(key, init));
const fire = async ms => {
  for (const [id, timer] of [...timers]) {
    if (timer.ms !== ms || !timers.has(id)) continue;
    if (!timer.repeat) timers.delete(id);
    await timer.fn();
  }
};
function native(options = {}) {
  Object.assign(bridge, { owns: true, start: true, requests: [], status: { state: "playing" }, ...options });
  return playNative({}, "SecretTitle", { canControl: () => true });
}

afterEach(async () => {
  controls?.dispose();
  controls = undefined;
  await closeNative();
  host.innerHTML = "";
  store.set("vortx.web.activeProfile.v1", "adult");
  document.hidden = false;
  document.documentElement.classList.remove("tv");
  timers.clear();
  clock = copies.length = 0;
});

for (const starting of [false, true]) {
  test("desktop Back returns from recording consent to the same More row, starting=" + starting, async () => {
    let settle;
    const pending = native(starting ? { start: new Promise(resolve => settle = resolve) } : {});
    if (!starting) await pending;
    try {
      const more = host.querySelector("[data-player-more]");
      more.click();
      get("open").focus();
      press("open");
      assert.ok(get("dialog"));
      assert.equal(more.getAttribute("aria-expanded"), "false");
      send("Escape");
      assert.equal(get("dialog"), null);
      assert.equal(get("mark"), null);
      assert.equal(more.getAttribute("aria-expanded"), "true");
      assert.ok(document.activeElement === get("open"));
      send("Escape");
      assert.equal(more.getAttribute("aria-expanded"), "false");
      assert.ok(document.activeElement === more);
    } finally {
      if (starting) { settle(true); await pending; }
    }
  });
}

test("recording needs consent, measures only this playback and copies only the reviewed text", async () => {
  mount();
  menu();
  press("open");
  assert.match(get("dialog").textContent, /30 minutes/);
  assert.match(get("dialog").textContent, /No video/);
  assert.ok(!get("mark"));
  press("close");
  assert.equal(get("dialog"), null);
  clock = 100_000;
  consent();
  assert.ok(!get("copy"));
  assert.match(get("elapsed").textContent, /0:00/);
  clock += 600;
  video.readyState = 4;
  emit("playing");
  clock += 5000;
  video.currentTime += 5;
  await fire(1000);
  clock += 100;
  video.readyState = 2;
  emit("waiting");
  press("mark");
  assert.match(get("notice").textContent, /0:05.700/);
  clock += 1400;
  video.readyState = 4;
  emit("playing");
  clock += 100;
  video.paused = true;
  emit("pause");
  clock += 4000;
  video.seeking = true;
  emit("seeking");
  video.currentTime -= 25;
  video.seeking = false;
  emit("seeked");
  press("mark");
  video.error = { code: 4, message: "SecretException" };
  emit("error");
  press("stop");
  const report = get("report").textContent;
  assert.match(report, /Browser/);
  assert.match(report, /Starting[\s\S]+0:00\.600.*Playing/);
  assert.match(report, /\+5000 ms/);
  assert.match(report, /Waiting[\s\S]+Recovered/);
  assert.match(report, /Paused[\s\S]+Seeking[\s\S]+-20000 ms/);
  assert.match(report, /Mark 1[\s\S]+Mark 2/);
  assert.match(report, /Failed/);
  assert.doesNotMatch(report, /Secret|https?|1234|undefined|null|NaN/);
  assert.deepEqual(copies, []);
  get("report").textContent = "SecretText";
  press("copy");
  assert.deepEqual(copies, [report], "copy never reads arbitrary DOM text");
  await Promise.resolve();
  press("discard");
  assert.ok(!get("report") && !get("mark"));
  assert.deepEqual(writes, []);
});

test("Back from recording consent restores its settings row without starting a capture", () => {
  mount();
  menu();
  press("open");
  send("Escape");
  assert.equal(get("dialog"), null);
  assert.equal(get("mark"), null);
  assert.equal(host.querySelector("#pl-menu-settings").hidden, false);
  assert.equal(document.activeElement, get("open"));
  assert.equal(controls.dismissSurface(), true);
  assert.equal(controls.dismissSurface(), false);
});

test("live TV can consent, mark repeatedly, stop, read and discard with the remote alone", () => {
  document.documentElement.classList.add("tv");
  mount({ live: true });
  menu();
  send("ArrowDown");
  send("ArrowDown");
  assert.equal(document.activeElement, get("open"));
  send("Select");
  assert.equal(document.activeElement, get("close"));
  send("ArrowRight");
  send("Enter");
  assert.equal(document.activeElement, get("mark"));
  send("Select");
  send("Select", { repeat: true });
  clock += 500;
  send("Select");
  send("ArrowRight");
  send("Select");
  const report = get("report");
  assert.match(report.textContent, /Live/);
  assert.match(report.textContent, /Mark 2/);
  assert.doesNotMatch(report.textContent, /Mark 3/);
  assert.ok(!get("copy"));
  report.scrollTop = 0;
  report.clientHeight = 100;
  send("ArrowDown");
  assert.ok(report.scrollTop > 0);
  assert.equal(controls.dismissSurface(), true);
  assert.ok(!get("dialog"));
  menu();
  press("open");
  assert.equal(controls.gamepad({ action: "moveRight", repeat: false }), true);
  assert.equal(controls.gamepad({ action: "select", repeat: false }), true);
  assert.ok(!get("report"));
});

test("no capture for private, kids or stale playback", () => {
  mount({ privatePlayback: true });
  menu();
  assert.ok(!get("open") || get("open").hidden);
  controls.dispose();
  host.innerHTML = "";
  store.set("vortx.web.activeProfile.v1", "child");
  mount();
  menu();
  assert.ok(!get("open") || get("open").hidden);
});

for (const loss of ["background", "profile", "storage", "source", "replacement", "pagehide"]) {
  test("recording and review are revoked on " + loss, () => {
    let current = true;
    mount({ canSeek: () => current });
    consent();
    press("mark");
    const stop = get("stop");
    if (loss === "source") current = false;
    else if (loss === "background") { document.hidden = true; document.dispatchEvent(new FakeEvent("visibilitychange")); }
    else if (loss === "profile") window.dispatchEvent(new Event("vortx:profile-changed"));
    else if (loss === "storage") window.dispatchEvent(Object.assign(new Event("storage"), { key: profilesKey }));
    else if (loss === "replacement") { controls.dispose(); host.innerHTML = ""; mount(); }
    else window.dispatchEvent(new Event("pagehide"));
    stop.click();
    assert.ok(!get("mark") && !get("report"));
    assert.deepEqual(copies, []);
  });
}

test("a stopped report cannot be copied across a viewer switch or hidden tab", async () => {
  mount();
  consent();
  press("stop");
  const copy = get("copy"), report = get("report");
  document.hidden = true;
  document.dispatchEvent(new FakeEvent("visibilitychange"));
  document.hidden = false;
  copy.click();
  assert.deepEqual(copies, []);
  assert.equal(report.textContent, "");
  consent();
  press("stop");
  store.set("vortx.web.activeProfile.v1", "child");
  press("copy");
  assert.deepEqual(copies, []);
  assert.ok(!get("report"));
});

test("bounded clock, timeline, marks and numeric values survive hostile media events", async () => {
  mount();
  video.currentTime = Infinity;
  video.readyState = 4;
  consent();
  clock = 1000;
  press("mark");
  clock = 100;
  press("mark");
  for (let i = 0; i < 100; i++) get("mark").click();
  for (let i = 0; i < 1200; i++) {
    video.currentTime = i % 2 ? 9e20 : "Secret";
    video.paused = !video.paused;
    emit(video.paused ? "pause" : "playing");
  }
  clock = 30 * 60_000 + 20_000;
  await fire(1000);
  assert.ok(!get("mark"));
  press("review");
  const report = get("report").textContent;
  assert.match(report, /30:00/);
  assert.match(report, /0:01\.000.*Mark 2/);
  assert.match(report, /Mark 32/);
  assert.doesNotMatch(report, /Mark 33|Infinity|NaN|Secret|e\+|30:20/);
  assert.ok(report.length < 64 * 1024);
});

for (const tv of [false, true]) {
  test(`ordinary loading and buffering keep the recorder inside More on ${tv ? "TV" : "web"}`, () => {
    if (tv) document.documentElement.classList.add("tv");
    mount();
    for (const event of ["loadstart", "waiting", "playing", "stalled", "waiting"]) {
      video.readyState = event === "playing" ? 4 : 1;
      emit(event);
      assert.ok(get("open").closest("[hidden]"));
      assert.ok(!get("dialog") && !get("mark"));
    }
    consent();
    emit("waiting");
    press("mark");
    press("stop");
    assert.match(get("report").textContent, /Mark 1/);
  });
}

function nativeConsent() {
  const more = host.querySelector("[data-player-more]");
  assert.ok(!more.hidden);
  more.click();
  press("open");
  assert.equal(more.getAttribute("aria-expanded"), "false");
  press("start");
}

test("desktop loading and playback keep one recorder in More, with direct access on terminal failure", async () => {
  let resolve;
  const pending = native({ start: new Promise(done => { resolve = done; }) });
  const opener = get("open"), more = host.querySelector("[data-player-more]");
  assert.ok(opener.closest("[hidden]"));
  assert.equal(opener.getAttribute("role"), "menuitem");
  assert.ok(!more.hidden);
  more.click();
  press("open"); press("close");
  assert.equal(document.activeElement, more);
  assert.ok(opener.closest("[hidden]"));
  resolve(true);
  await pending;
  assert.ok(opener.closest("[hidden]"));
  more.click();
  send("ArrowDown");
  assert.equal(document.activeElement, opener);
  send("Enter");
  press("close");
  assert.equal(document.activeElement, more);
  bridge.status = { state: "failed" };
  await fire(2000);
  assert.equal(host.querySelectorAll("[data-problem-open]").length, 1);
  assert.equal(get("open"), opener);
  assert.equal(opener.getAttribute("role"), null);
  assert.ok(more.hidden);
  press("open"); press("close");
  assert.equal(document.activeElement, opener);
});

test("native startup, pause, seek, bound progress, decoder and failure use the existing poll", async () => {
  let resolve;
  const pending = native({ start: new Promise(done => { resolve = done; }) });
  nativeConsent();
  clock = 400;
  resolve(true);
  await pending;
  bridge.progress({ positionMs: 2000, durationMs: 999000 }, false);
  bridge.progress({ positionMs: 4000, durationMs: 999000 }, true);
  clock += 5000;
  bridge.progress({ positionMs: 9000, durationMs: 999000 }, true);
  bridge.status = { state: "playing", details: { "video-params": { w: 900, h: 600 },
    "hwdec-current": "vaapi", "file-format": "SecretFormat", "current-ao": "SecretRoute" } };
  await fire(2000);
  assert.deepEqual(bridge.requests, [true]);
  const action = name => host.onclick({ target: host.querySelector('[data-native-action="' + name + '"]') });
  action("pause");
  await Promise.resolve();
  action("fwd10");
  await Promise.resolve();
  press("mark");
  bridge.status = { state: "failed", reason: "SecretException" };
  await fire(2000);
  press("review");
  const report = get("report").textContent;
  assert.match(report, /Desktop/);
  assert.match(report, /Starting[\s\S]+Playing/);
  assert.match(report, /First transport signal at 0:00\.400/);
  assert.match(report, /First measured progress at 0:05\.400/);
  assert.match(report, /\+5000 ms/);
  assert.match(report, /Hardware/);
  assert.match(report, /Paused[\s\S]+Seeking/);
  assert.match(report, /Failed/);
  assert.doesNotMatch(report, /Secret|vaapi|7000 ms/);
  const copy = get("copy");
  await native();
  copy.click();
  assert.deepEqual(copies, []);
  await fire(2000);
  assert.deepEqual(bridge.requests, [false]);
});

test("native rejection keeps the report local and a new private request cannot arm it", async () => {
  await native({ start: false, owns: false });
  press("open"); press("start"); press("mark"); press("stop");
  assert.match(get("report").textContent, /Failed/);
  await closeNative();
  await playNative({}, "SecretTitle", { privatePlayback: true });
  assert.ok(!get("open") || get("open").hidden);
});

test("browser captures known route categories and recovery, never route identifiers or stale media", async () => {
  mount();
  video.sinkId = "SecretSpeaker";
  video.readyState = 4;
  consent();
  controls.problemFailed();
  clock += 500;
  emit("playing");
  video.remote = { state: "connected", id: "SecretRoute" };
  clock += 500;
  send("r");
  press("stop");
  const report = get("report").textContent;
  assert.match(report, /Selected device/);
  assert.match(report, /Failed[\s\S]+Recovered/);
  assert.match(report, /Mark 1.*Remote playback/);
  assert.doesNotMatch(report, /Secret/);
  press("close");
  press("review");
  press("discard");
  consent();
  press("stop");
  assert.doesNotMatch(get("report").textContent, /Mark 1|Selected device/);
});

test("desktop waits require two matching position receipts, pause and seek reset the comparison", async () => {
  await native();
  nativeConsent();
  function report(positionMs) {
    bridge.progress({ positionMs, durationMs: 360000 }, true);
    clock += 5000;
  }
  report(5000);
  await fire(1000);
  report(5000);
  report(15000);
  const hit = name => host.onclick({ target: host.querySelector('[data-native-action="' + name + '"]') });
  hit("pause");
  report(15000);
  report(15000);
  hit("pause");
  hit("back10");
  await Promise.resolve();
  report(15000);
  press("stop");
  const reportText = get("report").textContent;
  assert.match(reportText, /0:05\.000.*Waiting/);
  assert.match(reportText, /0:10\.000.*Recovered/);
  assert.match(reportText, /Waits 1/);
});

test("late desktop decoder details cannot populate a new recording", async () => {
  await native();
  nativeConsent();
  let resolve;
  bridge.status = new Promise(done => { resolve = done; });
  const poll = fire(2000);
  press("stop"); press("discard"); nativeConsent();
  resolve({ state: "playing", details: { "video-params": { w: 600, h: 400 }, "hwdec-current": "no" } });
  await poll;
  press("stop");
  assert.doesNotMatch(get("report").textContent, /Software/);
});

test("Stop retains position changes in a short recording and clipboard rejection stays local", async () => {
  mount();
  video.readyState = 4;
  consent();
  clock = 1200;
  video.currentTime += 1.2;
  press("stop");
  assert.match(get("report").textContent, /0:01\.200.*\+1200 ms/);
  const original = navigator.clipboard.writeText;
  try {
    navigator.clipboard.writeText = async () => { throw Error("SecretException"); };
    press("copy");
    await Promise.resolve();
    assert.match(get("dialog").textContent, /Copy unavailable/);
    assert.doesNotMatch(get("dialog").textContent, /Secret/);
    assert.deepEqual(copies, []);
  } finally { navigator.clipboard.writeText = original; }
});

test("a delayed foreground clock cannot request decoder details after the 30 minute limit", async () => {
  await native();
  nativeConsent();
  clock = 1_800_001;
  await fire(2000);
  assert.deepEqual(bridge.requests, [false]);
  assert.ok(!get("mark"));
  press("review");
  assert.match(get("report").textContent, /30:00\.000/);
});

test("a report already on screen is cleared when the native owner is lost", async () => {
  await native();
  nativeConsent(); press("mark"); press("stop");
  const report = get("report"), copy = get("copy");
  bridge.owns = false;
  await fire(2000);
  copy.click();
  assert.equal(report.textContent, "");
  assert.deepEqual(copies, []);
  assert.ok(!get("review"));
});

test("TV OK on the picture marks once and Up from the toolbar returns to Mark", () => {
  document.documentElement.classList.add("tv");
  mount();
  consent();
  host.querySelector("#pl-stage").focus();
  send("Enter");
  send("Enter", { repeat: true });
  assert.match(get("notice").textContent, /Mark 1/);
  assert.ok(!host.querySelector(".pl-info"));
  host.querySelector("#pl-settings-btn").focus();
  send("ArrowUp");
  assert.ok(document.activeElement === get("mark"));
  send("Select");
  press("stop");
  assert.match(get("report").textContent, /Marks 2/);
});

test("legacy desktop seeks do not claim that a settled command remains pending", async () => {
  await native();
  nativeConsent();
  host.onclick({ target: host.querySelector('[data-native-action="back10"]') });
  await Promise.resolve();
  clock = 5000;
  bridge.progress({ positionMs: 42000, durationMs: 900000 }, false);
  press("mark");
  press("stop");
  const report = get("report").textContent;
  assert.match(report, /Seeking[\s\S]+Mark 1 · Transport ready/);
  assert.match(report, /No measured progress/);
  assert.doesNotMatch(report, /Playing/);
  assert.doesNotMatch(report, /42000|\+0 ms/);
});

test("a first recording from the existing fatal error view sees only the failure category", () => {
  mount();
  const error = host.appendChild(document.createElement("p"));
  error.className = "player-error";
  error.textContent = "Secret diagnostic text";
  consent();
  press("mark"); press("stop");
  const report = get("report").textContent;
  assert.match(report, /Mark 1 · Failed/);
  assert.doesNotMatch(report, /Secret/);
});

for (const change of ["projection", "roster"]) {
  test("viewer revalidation clears an open report immediately on blocked " + change, async () => {
    const { blockNativeAccountProjection, setNativeAccountProjection } = await import("./store.ts");
    const { blockNativeProfiles, setNativeProfiles } = await import("./profiles.ts");
    mount();
    consent();
    press("mark");
    window.dispatchEvent(new Event("vortx:library-changed"));
    press("stop");
    const report = get("report"), copy = get("copy");
    try {
      window.dispatchEvent(new Event("vortx:addons-changed"));
      window.dispatchEvent(new Event("vortx:library-changed"));
      assert.match(report.textContent, /Mark 1/, "ordinary updates preserve the report");
      if (change === "projection") blockNativeAccountProjection("account.synthetic");
      else {
        blockNativeProfiles("account.synthetic");
        window.dispatchEvent(new Event("vortx:addons-changed"));
      }
      assert.equal(report.textContent, "");
      assert.ok(!get("dialog") && !get("review"));
      copy.click();
      assert.deepEqual(copies, []);
    } finally {
      setNativeProfiles("", null);
      setNativeAccountProjection(null);
    }
  });
}

test("desktop transport readiness and one bound position cannot confirm progression", async () => {
  await native();
  nativeConsent();
  clock += 5000;
  await fire(2000);
  press("mark");
  bridge.progress({ positionMs: 5000, durationMs: 360000 }, true);
  clock += 5000;
  bridge.progress({ positionMs: 5000, durationMs: 360000 }, true);
  press("stop");
  const report = get("report").textContent;
  assert.match(report, /First transport signal at 0:00\.000/);
  assert.match(report, /Mark 1 · Transport ready/);
  assert.match(report, /Position received[\s\S]+Waiting/);
  assert.match(report, /No measured progress/);
  assert.doesNotMatch(report, /Playing|First playing signal/);
});
