import "./fixtures/desktopImports.mjs";
import test, { afterEach, beforeEach } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { stripTypeScriptTypes } from "node:module";
const desktop = await import("./desktop.ts");

// Exercise the real boot sequence and IPC. No renderer, local server or accounts.
const main = readFileSync(new URL("../main.ts", import.meta.url), "utf8");
const boot = stripTypeScriptTypes(
  main.slice(main.indexOf("let addons: Addon[]"), main.indexOf("const APP_SHELL =")) +
  main.slice(main.indexOf("async function start()"), main.lastIndexOf("void start();")));
const turn = () => new Promise(resolve => setImmediate(resolve));
const base = "http://127.0.0.1:48223";
const ready = { contract: 1, base, methods: ["mpv_play", "mpv_stop", "mpv_set_paused", "mpv_seek_relative", "mpv_status"] };
const calls = [];
const originalFetch = globalThis.fetch;
function install(reply) {
  globalThis.__TAURI__ = { core: { async invoke(name, args) {
    calls.push([name, args]);
    return reply(calls.length);
  } } };
}
function page() {
  const window = new EventTarget(), rendered = [], noop = () => {};
  let authority, liveChange, changes = 0;
  const reloads = [];
  const deps = {
    ...desktop, window, location, history: {}, APP_SHELL: "<main>", el: () => ({}),
    startSessionAuthority: noop, sessionOwner: () => ({ session: null, revision: 0, mode: "guest" }),
    subscribe: noop, onSessionAuthority: handler => { authority = handler; },
    activeScope: () => "", setReleaseScope: noop, setReleaseAccount: noop,
    normalizeApproveEntry: noop, adoptWatchPath: noop, initLocalTheme: noop, initViewLayout: noop, dismissSplash: noop,
    wireGlobalClicks: noop, initSavedPosters: noop, bindFocusLookup: () => ({}), initCardMenu: noop, initTvPlatform: noop, startServiceHealth: noop,
    startEpisodeAlerts: noop, initControllerInput: noop, ensureValidSession: async () => {}, startAccountSync: noop,
    observeLiveStorage: fn => { liveChange = fn; }, reloadAddonsAndRender: preserve => reloads.push(preserve),
    loadInstalledAddons: async () => [], isPlayerOpen: () => false,
    onRouteChange: fn => fn("detail"), renderRoute: route => rendered.push(route),
    refreshDesktopSources: () => { changes++; },
  };
  const start = Function(...Object.keys(deps),
    boot + "\nreturn start;")(...Object.values(deps));
  const started = start();
  return { window, started, rendered, reloads, liveChange: () => liveChange(), changeAccount: () => authority?.(), changes: () => changes };
}

beforeEach(t => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  globalThis.location = { origin: "https://web.vortx.tv" };
  globalThis.fetch = () => assert.fail("no web or loopback requests during discovery");
  calls.length = 0;
});
afterEach(() => {
  delete globalThis.__TAURI__;
  delete globalThis.location;
  globalThis.fetch = originalFetch;
});

test("the receiving Live tab refreshes installed add-ons without interrupting active playback", async () => {
  const app = page();
  await app.started;
  assert.deepEqual(app.reloads, []);
  app.liveChange();
  assert.deepEqual(app.reloads, [true]);
});

test("route paints during a blocked shell call, then a bounded retry admits only its own response", async t => {
  const first = Promise.withResolvers(), second = Promise.withResolvers();
  install(n => n === 1 ? first.promise : second.promise);
  const app = page();
  await turn();
  assert.deepEqual(app.rendered, ["detail"], "routing cannot wait for server startup");
  assert.equal(calls.length, 1);
  t.mock.timers.tick(3000); await turn();
  first.resolve("http://127.0.0.1:6699"); await turn();
  assert.equal(desktop.torrentsAvailable(), false, "expired reply stays retired");
  t.mock.timers.tick(1000); await turn();
  assert.equal(calls.length, 2);
  t.mock.timers.tick(3500); await turn(); // A slow but valid bridge needs longer than the initial deadline.
  second.resolve(ready); await turn();
  assert.equal(desktop.torrentsAvailable(), true);
  assert.equal(app.changes(), 1);
  assert.deepEqual(app.rendered, ["detail"], "no route remount");
  assert.deepEqual(calls, Array(2).fill(["server_base_url", { contract: 1 }]));
});

test("only startup errors retry, with a finite budget and no polling after success", async t => {
  install(n => { if (n < 3) throw "the streaming server is not running"; return ready; });
  const app = page();
  await app.started; await turn();
  t.mock.timers.tick(1000); await turn();
  t.mock.timers.tick(3000); await turn();
  assert.equal(calls.length, 3);
  assert.equal(app.changes(), 1);
  t.mock.timers.tick(90_000); await turn();
  assert.equal(calls.length, 3);
});

test("a silent shell cannot keep retrying or activate from an expired response", async t => {
  const stale = Promise.withResolvers();
  install(() => stale.promise);
  const app = page();
  await turn();
  for (const ms of [3000, 1000, 6000, 3000, 6000, 90_000]) { t.mock.timers.tick(ms); await turn(); }
  stale.resolve(ready); await turn();
  assert.equal(calls.length, 3);
  assert.equal(app.changes(), 0);
  assert.equal(desktop.torrentsAvailable(), false);
});

test("profile and account changes revoke earlier startup requests, even on a round trip", async () => {
  const gates = Array.from({ length: 4 }, () => Promise.withResolvers());
  install(n => gates[n - 1].promise);
  const app = page();
  await turn();
  app.window.dispatchEvent(new Event("vortx:profile-changed"));
  app.window.dispatchEvent(new Event("vortx:profile-changed"));
  app.changeAccount();
  assert.equal(calls.length, 4);
  for (const gate of gates.slice(0, 3)) gate.resolve(ready);
  await turn();
  assert.equal(desktop.torrentsAvailable(), false);
  assert.equal(app.changes(), 0);
  gates[3].resolve(ready); await turn();
  assert.equal(app.changes(), 1);
  app.changeAccount();
  assert.equal(calls.length, 4, "existing shell capability survives a viewer switch");
});

test("pagehide cancels timers and late replies, a restored page can start one new discovery", async t => {
  const gate = Promise.withResolvers();
  install(n => n === 1 ? gate.promise : ready);
  const app = page();
  await turn();
  app.window.dispatchEvent(new Event("pagehide"));
  app.changeAccount();
  gate.resolve(ready); await turn();
  t.mock.timers.tick(30_000); await turn();
  assert.equal(desktop.torrentsAvailable(), false);
  assert.equal(app.changes(), 0);
  assert.equal(calls.length, 1);
  app.window.dispatchEvent(Object.assign(new Event("pageshow"), { persisted: true }));
  await turn();
  assert.equal(calls.length, 2);
  assert.equal(app.changes(), 1);
});

test("a new or absent shell cannot inherit an outstanding retry", async t => {
  install(() => { throw "the streaming server is not running"; });
  const app = page(); await app.started; await turn();
  install(() => ready);
  t.mock.timers.tick(60_000); await turn();
  assert.equal(calls.length, 1);
  assert.equal(app.changes(), 0);
  assert.equal(desktop.torrentsAvailable(), false);
});

test("ordinary browsers, invalid contracts and a disabled native player do not start a retry loop", async t => {
  const browser = page(); await browser.started;
  assert.deepEqual(browser.rendered, ["detail"]);
  assert.equal(calls.length, 0);
  for (const invalid of [() => ({ ...ready, methods: [] }), () => { throw "native playback is unavailable"; }]) {
    calls.length = 0;
    install(invalid);
    const app = page(); await app.started; await turn();
    t.mock.timers.tick(60_000); await turn();
    assert.equal(calls.length, 1);
    assert.equal(app.changes(), 0);
    assert.equal(desktop.torrentsAvailable(), false);
  }
});
