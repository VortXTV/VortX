import { test } from "node:test";
import assert from "node:assert/strict";
import { mountReceiver } from "./playerReceiver.ts";

const url = "https://media.example.com/channel/index.m3u8";
const tick = () => new Promise(resolve => queueMicrotask(resolve));
function fixture(options = {}) {
  const events = [], errors = [], watches = [], cancelled = [];
  const remote = Object.assign(new EventTarget(), {
    state: "disconnected",
    prompt(...args) { events.push({ methodOwner: this, args }); return Promise.resolve(); },
    watchAvailability(callback) { watches.push(callback); return Promise.resolve(watches.length); },
    cancelWatchAvailability(id) { cancelled.push(id); return Promise.resolve(); },
    ...options.remote,
  });
  const video = Object.assign(new EventTarget(), {
    remote, src: url, currentSrc: url, readyState: 3, paused: true, currentTime: 27, duration: Infinity,
    videoWidth: 720, isConnected: true, ...options.video,
  });
  const button = Object.assign(new EventTarget(), { hidden: false, disabled: false,
    setAttribute(key, value) { this[key] = value; } });
  const source = { url: video.src, current: () => true };
  const binding = mountReceiver(video, button, options.unowned ? undefined : source,
    () => options.ready !== false, message => errors.push(message));
  return { video, remote, binding, errors, button, source, events, watches, cancelled,
    press: () => button.dispatchEvent(new Event("click")) };
}

test("a paused live video opens exactly its browser chooser in the gesture with no URL or playback mutation", async () => {
  const session = fixture();
  const { button, video, remote, watches, events, binding, press, cancelled } = session;
  assert.equal(button.hidden, true);
  watches[0](true);
  assert.equal(button.hidden, false);
  press(); press();
  assert.deepEqual(events, [{ methodOwner: remote, args: [] }]);
  assert.deepEqual([video.src, video.currentTime, video.paused], [url, 27, true]);
  await tick();
  remote.state = "connected";
  remote.dispatchEvent(new Event("connect"));
  watches[0](false);
  assert.equal(button.hidden, false, "the viewer can manage a connected receiver");
  press();
  assert.equal(events.length, 2);
  binding.dispose(); binding.dispose();
  assert.deepEqual(cancelled, [1]);
});

test("never advertises unowned, inaccessible, protected, local or incompatible sources", () => {
  const sources = ["magnet:?xt=urn", "blob:https://example.org/uuid", "http://127.0.0.1:4040/file.mp4",
    "https://192.168.0.1/file.mp4", "https://stream.local/a.mp4", "https://user:secret@media.example.org/a.mp4",
    "https://media.example.org/a.mp4?token=private", "https://media.example.org/redirect"];
  for (const options of [{ unowned: true }, { remote: { prompt: undefined } }, { remote: { watchAvailability: false } },
    { video: { readyState: 0 } }, { video: { disableRemotePlayback: true } }, { video: { mediaKeys: {} } },
    { video: { srcObject: {} } }, { video: { currentSrc: "blob:other" } },
    ...sources.map(src => ({ video: { src, currentSrc: src } }))]) {
    const s = fixture(options);
    assert.equal(s.button.hidden, true);
    assert.equal(s.watches.length, 0);
    s.press();
    assert.equal(s.events.length, 0);
    s.binding.dispose();
  }
});

test("a late media admission activates, and changes between availability and invocation fail closed", async () => {
  for (const revoke of [
    s => { s.source.current = () => false; },
    s => { s.video.currentSrc = "https://media.example.org/other.mp4"; },
    s => { s.remote.prompt = null; },
    s => { s.video.remote = { ...s.remote }; },
    s => { s.video.disableRemotePlayback = true; },
    s => { s.video.isConnected = false; },
    s => { s.video.dispatchEvent(new Event("encrypted")); },
    s => { s.watches[0](false); },
  ]) {
    const s = fixture({ video: { readyState: 0 } });
    s.video.readyState = 3;
    s.video.dispatchEvent(new Event("playing"));
    await tick();
    s.watches[0](true);
    assert.equal(s.button.hidden, false);
    revoke(s);
    s.press();
    assert.equal(s.events.length, 0);
    assert.equal(s.button.hidden, true);
    s.binding.dispose();
  }
});

test("denied discovery and stale chooser completions cannot mutate another player", async () => {
  const denied = fixture({ remote: { watchAvailability: async () => { throw Error(); } } });
  await tick();
  assert.equal(denied.button.hidden, true);
  denied.press();
  assert.equal(denied.events.length, 0);
  denied.binding.dispose();

  const watch = Promise.withResolvers();
  const prompt = Promise.withResolvers();
  let onChange;
  const late = fixture({ remote: {
    watchAvailability(cb) { onChange = cb; return watch.promise; },
    prompt: () => prompt.promise,
  } });
  onChange(true);
  late.press();
  late.binding.dispose();
  onChange(true);
  watch.resolve(37);
  prompt.reject(Error("late failure"));
  await tick(); await tick();
  assert.deepEqual(late.cancelled, [37]);
  assert.equal(late.button.hidden, true);
  assert.deepEqual(late.errors, []);
});

test("partial APIs and a policy-denied receiver cannot offer another broken picker", async () => {
  const partial = fixture({ remote: { addEventListener: null, removeEventListener: null } });
  assert.equal(partial.button.hidden, true);
  partial.binding.dispose();
  let count = 0;
  const denied = fixture({ remote: { async prompt() { ++count; throw new DOMException("Blocked", "SecurityError"); } } });
  denied.watches[0](true);
  denied.press();
  await tick();
  assert.equal(denied.button.hidden, true);
  denied.watches[0](true);
  denied.binding.refresh();
  denied.press();
  assert.equal(count, 1);
  denied.binding.dispose();
});

test("video chooser distinguishes refusal, unavailable output and failed playback without changing the element", async () => {
  for (const [name, expected] of [
    ["AbortError", null],
    ["NotAllowedError", /permission/i],
    ["SecurityError", /blocked/i],
    ["NotFoundError", /no receiver/i],
    ["NotSupportedError", /video.*unsupported|cannot cast this video/i],
    ["NetworkError", /connection/i],
    ["UnknownError", /receiver/i],
  ]) {
    const tracks = [{ mode: "showing" }];
    const s = fixture({ video: { textTracks: tracks }, remote: {
      async prompt() { throw new DOMException("private address", name); },
    } });
    s.watches[0](true);
    s.press();
    await tick();
    if (expected) {
      assert.equal(s.errors.length, 1, name);
      assert.match(s.errors[0], expected);
      assert.doesNotMatch(s.errors[0], /private address/);
    } else assert.deepEqual(s.errors, []);
    assert.deepEqual([s.video.src, s.video.currentTime, s.video.paused], [url, 27, true]);
    assert.equal(s.video.textTracks, tracks);
    assert.equal(tracks[0].mode, "showing");
    assert.equal(s.button.hidden, ["SecurityError", "NotSupportedError"].includes(name));
    s.binding.dispose();
  }
});
