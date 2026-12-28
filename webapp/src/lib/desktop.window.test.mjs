import "./fixtures/desktopImports.mjs";
import test from "node:test";
import assert from "node:assert/strict";
const desktop = await import("./desktop.ts");

function shell(t) {
  let serial = 0;
  const events = [], timers = new Map();
  globalThis.window = Object.assign(new EventTarget(), {
    setInterval(callback) { timers.set(++serial, callback); return serial; }, clearInterval(id) { timers.delete(id); }
  });
  globalThis.document = Object.assign(new EventTarget(), { hidden: false });
  globalThis.location = { origin: "https://web.vortx.tv" };
  globalThis.__TAURI__ = {
    core: { invoke: async () => assert.fail("a web event cannot set the window level") },
    event: { emit: async (event, payload) => { events.push([event, payload]); } },
  };
  t.after(() => {
    delete globalThis.window;
    delete globalThis.document;
    delete globalThis.location;
    delete globalThis.__TAURI__;
  });
  return { timers, events, last: () => events.at(-1)?.[1] };
}

test("no menu eligibility outside a real top-level shell, without events or without an owned native session", t => {
  const { events } = shell(t);
  const bridge = __TAURI__.event;
  delete __TAURI__.event;
  assert.equal(desktop.playerWindow(false, () => true), undefined);
  __TAURI__.event = bridge;
  window.top = {};
  assert.equal(desktop.playerWindow(false, () => true), undefined);
  window.top = window;
  location.origin = "https://elsewhere.invalid";
  assert.equal(desktop.playerWindow(false, () => true), undefined);
  location.origin = "https://web.vortx.tv";
  assert.equal(desktop.playerWindow(true, () => true), undefined);
  assert.deepEqual(events, []);
});

test("only anonymous, ordered eligibility reaches the menu, and a stale owner cannot withdraw a replacement", t => {
  const { events, timers, last } = shell(t);
  let ready = false;
  const first = desktop.playerWindow(false, () => ready);
  assert.equal(events.length, 0);
  ready = true;
  first.refresh();
  const old = last()[1];
  assert.ok(old > 0);
  assert.equal(last()[2], 0);
  const tick = [...timers.values()][0];
  tick();
  assert.equal(last()[1], old);
  const next = desktop.playerWindow(false, () => true);
  assert.ok(last()[1] > old);
  const before = events.length;
  tick(); first.refresh(); first.dispose();
  assert.equal(events.length, before);
  window.dispatchEvent(new Event("pagehide"));
  assert.deepEqual(last().slice(1), [0, 0]);
  assert.equal(timers.size, 0);
  next.refresh();
  assert.deepEqual(last().slice(1), [0, 0]);
  for (const [i, [name, data]] of events.entries()) {
    assert.equal(name, "vortx://player-window");
    assert.ok(data.length === 3 && data.every(Number.isSafeInteger));
    if (i) assert.ok(data[0] > events[i - 1][1][0]);
  }
});

test("an authority or menu loss withdraws promptly, and a dead bridge cannot drive a new one", t => {
  const { timers, last } = shell(t);
  let valid = true;
  const owner = desktop.playerWindow(false, () => valid);
  assert.ok(last()[1] > 0);
  valid = false;
  window.dispatchEvent(new Event("storage"));
  assert.equal(last()[1], 0);
  valid = true;
  owner.refresh();
  assert.ok(last()[1] > 0);
  __TAURI__.core.invoke = async () => {};
  [...timers.values()][0]();
  assert.equal(last()[1], 0);
  owner.dispose();
  assert.equal(timers.size, 0);
});

test("only the exact confirmed native session can keep the menu, even before a stop finishes", async t => {
  const { timers, last } = shell(t);
  const commands = ["mpv_play", "mpv_stop", "mpv_set_paused", "mpv_seek_relative", "mpv_status"];
  __TAURI__.core.invoke = async name => {
    if (name === "server_base_url") return { contract: 1, methods: commands, base: "http://127.0.0.1:48103" };
    if (name === "mpv_play") return "378";
    assert.equal(name, "mpv_stop");
  };
  const fetch = globalThis.fetch;
  globalThis.fetch = () => assert.fail("the fixture only uses a prechecked synthetic row");
  t.after(() => { globalThis.fetch = fetch; });
  assert.ok(await desktop.primeTorrentServer());
  assert.ok(await desktop.playTorrent({ infoHash: "0".repeat(40), fileIdx: 0 }, 0,
    { id: "film", type: "movie" }, { permits: () => true }));
  const control = desktop.playerWindow(true, () => true);
  assert.equal(last()[2], 378);
  const stopped = desktop.stopTorrent();
  [...timers.values()][0]();
  assert.deepEqual(last().slice(1), [0, 0]);
  await stopped;
  control.dispose();
  assert.equal(timers.size, 0);
});
