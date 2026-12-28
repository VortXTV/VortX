import { test, beforeEach, afterEach } from "node:test";
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { registerHooks } from "node:module";
import { createFakeDom, FakeEvent } from "./fixtures/fakeDom.mjs";

// Use the actual row, Settings action handler, viewer and MP4. Simulate only the bundler's inline
// asset, media element and unrelated device/account services. Nothing here decodes or contacts a host.
const fixture = readFileSync(new URL("./playback-sample.mp4", import.meta.url));
const objects = new Map(), writes = [], values = new Map(), requests = [], videos = [];
let bundled = true, play;
const FileURL = URL;
globalThis.URL = class extends FileURL {
  constructor(path, base) {
    if (path === "./playback-sample.mp4?inline" && bundled) return new FileURL("data:video/mp4;base64," + fixture.toString("base64"));
    super(path, base);
  }
  static createObjectURL(blob) {
    const key = "blob:local-" + videos.length;
    objects.set(key, blob);
    return key;
  }
  static revokeObjectURL(key) { assert.ok(objects.delete(key)); }
};
const stubs = {
  "../lib/account": "export const currentSession=()=>null,accountSyncStatus=()=>({}),signOut=()=>{},retryAccountSync=()=>{};",
  "../lib/controllerInput": "export const connectedControllerFamily=()=>null;",
};
registerHooks({ resolve(specifier, context, next) {
  if (context.parentURL?.endsWith("/views/settings.ts") && stubs[specifier]) {
    return { url: "data:text/javascript," + encodeURIComponent(stubs[specifier]), shortCircuit: true };
  }
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
    return { url: new URL(specifier + ".ts", context.parentURL).href, shortCircuit: true };
  }
  return next(specifier, context);
} });
globalThis.window = new EventTarget();
globalThis.HTMLElement = class {};
globalThis.document = createFakeDom({ Base: HTMLElement }).document;
document.documentElement.style = { setProperty() {}, removeProperty() {} };
globalThis.localStorage = { getItem: k => values.get(k) ?? null, setItem(k, v) { writes.push(k); values.set(k, v); },
  removeItem(k) { writes.push(k); values.delete(k); } };
globalThis.sessionStorage = { getItem: () => null, setItem: k => writes.push(k), removeItem: k => writes.push(k) };
globalThis.fetch = async url => { requests.push(url); throw Error("offline"); };
Object.defineProperty(navigator, "mediaSession", { get() { writes.push("Now Playing"); return {}; } });
const create = document.createElement.bind(document);
document.createElement = tag => {
  const v = create(tag);
  if (tag === "video") {
    videos.push(v);
    Object.defineProperties(v, {
      src: { set: value => v.setAttribute("src", value), get: () => v.getAttribute("src") },
      volume: { set: () => writes.push("volume") },
      muted: { set: () => writes.push("mute") },
    });
    Object.assign(v, { currentTime: 0, videoWidth: 0, readyState: 0, pauses: 0, resets: 0,
      play: () => play(), pause() { this.pauses++; }, load() { this.resets++; } });
  }
  return v;
};
const { renderSettings, handleSettingsClick } = await import("../views/settings.ts");
const profiles = await import("./profiles.ts");
const { startSessionAuthority } = await import("./vault.ts");
startSessionAuthority();
const host = document.body.appendChild(create("main"));
host.addEventListener("click", e => handleSettingsClick(e.target));
const get = selector => host.querySelector(selector);
const button = () => get('[data-action="playback-sample"]');
const restart = () => get('[data-action="restart-sample"]');
const status = () => get("#playback-sample-status").textContent;
const emit = (v, type) => v.dispatchEvent(new FakeEvent(type));
const storage = key => window.dispatchEvent(Object.assign(new Event("storage"), { key }));
function start() {
  button().click();
  const v = get("video");
  assert.ok(v && objects.has(v.src));
  assert.match(button().textContent, /Stop/);
  return v;
}
function released(v) {
  assert.equal(v.isConnected, false);
  assert.equal(v.src, null);
  assert.deepEqual([v.pauses, v.resets, objects.size], [1, 1, 0]);
}
beforeEach(() => {
  play = () => Promise.resolve();
  bundled = true;
  document.hidden = false;
  profiles.setActiveProfile(profiles.profiles()[0].id);
  renderSettings(host);
  writes.length = requests.length = videos.length = 0;
});
afterEach(() => {
  window.dispatchEvent(new Event("pagehide"));
  assert.equal(objects.size, 0);
  assert.deepEqual(requests, []);
});

test("the local diagnostic needs a click and plays only the checked, silent H.264 fixture", async () => {
  assert.equal(createHash("sha256").update(fixture).digest("hex"), "1cf2e73c71600839b02ac1da2d3fcf9cc29a84a1ae1b092f0986445f8bb34a7b");
  assert.ok(fixture.includes("avc1") && fixture.includes("vide") && !fixture.includes("soun"));
  const search = get("#settings-search");
  search.value = "diagnostic";
  emit(search, "input");
  assert.equal(button().closest("section").hidden, false);
  assert.equal(videos.length, 0);
  assert.equal(objects.size, 0);
  const v = start();
  assert.equal(objects.get(v.src).type, "video/mp4");
  assert.deepEqual(Buffer.from(await objects.get(v.src).arrayBuffer()), fixture);
  assert.ok(v.playsInline && v.disablePictureInPicture && v.disableRemotePlayback);
  assert.match(status(), /square/);
  Object.assign(v, { currentTime: 1, videoWidth: 160, readyState: 4 });
  emit(v, "timeupdate");
  restart().focus();
  restart().click();
  assert.equal(v.currentTime, 0);
  assert.equal(videos.length, 1);
  v.currentTime = 4;
  emit(v, "timeupdate");
  emit(v, "ended");
  assert.match(status(), /sample finished/i);
  assert.match(status(), /network/i);
  assert.equal(document.activeElement, button());
  released(v);
  assert.deepEqual(writes, [], "no history, settings, session, media session or audio changes");
});

test("Stop, a late rejection and player contention cannot hijack another run", async () => {
  let reject;
  play = () => new Promise((_, fail) => { reject = fail; });
  const first = start();
  button().click();
  released(first);
  play = () => Promise.resolve();
  const second = start();
  reject(Error("do not disclose"));
  emit(first, "ended");
  await Promise.resolve();
  assert.equal(get("video"), second);
  window.dispatchEvent(Object.assign(new Event("keydown"), { key: "Escape" }));
  released(second);
  const player = document.body.appendChild(create("div"));
  player.id = "player";
  try { button().click(); assert.equal(videos.length, 2); } finally { player.remove(); }
  assert.deepEqual(writes, []);
});

test("failure, a premature end, an unavailable asset and a stalled decode never report success", async t => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  for (const reason of ["rejected", "error", "ended", "timeout"]) {
    play = () => reason === "rejected" ? Promise.reject(Error("do not disclose")) : Promise.resolve();
    const v = start();
    if (reason === "rejected") await Promise.resolve();
    else if (reason === "timeout") t.mock.timers.tick(10000);
    else emit(v, reason);
    released(v);
    assert.match(status(), /could not|timed out/i);
    assert.doesNotMatch(status(), /finished|do not disclose/i);
  }
  const seek = start();
  Object.assign(seek, { currentTime: 1, videoWidth: 160, readyState: 4 });
  emit(seek, "timeupdate");
  Object.defineProperty(seek, "currentTime", { set() { throw Error("seek failed"); } });
  restart().click();
  released(seek);
  assert.match(status(), /could not/i);
  bundled = false;
  button().click();
  assert.equal(objects.size, 0);
  assert.equal(get("video"), null);
  assert.match(status(), /unavailable/i);
  assert.deepEqual(writes, []);
});

test("route, hidden page, filter and Settings redraw release the sample", () => {
  const exits = [
    () => window.dispatchEvent(new Event("hashchange")),
    () => window.dispatchEvent(new Event("pagehide")),
    () => { document.hidden = true; emit(document, "visibilitychange"); document.hidden = false; },
    () => renderSettings(host),
    () => { const field = get("#settings-search"); field.value = "metadata"; emit(field, "input"); field.value = ""; emit(field, "input"); },
  ];
  for (const exit of exits) {
    renderSettings(host);
    const v = start();
    exit();
    released(v);
  }
  assert.deepEqual(writes, []);
});

test("profile change, delayed roster change and stale controls cannot replay a retired sample", () => {
  const first = button(), v = start();
  const second = profiles.addProfile("Second", "green");
  released(v);
  profiles.setActiveProfile(profiles.profiles()[0].id);
  first.click();
  assert.equal(get("video"), null);
  renderSettings(host);
  const next = start();
  storage("vortx.web.activeProfile.v1.account.synthetic");
  released(next);
  button().click();
  assert.equal(get("video"), null);
  renderSettings(host);
  const delayed = start();
  const roster = "vortx.web.profiles.v1", saved = values.get(roster);
  try {
    const changed = JSON.parse(saved);
    changed[0].kids = true;
    values.set(roster, JSON.stringify(changed));
    emit(delayed, "timeupdate");
    released(delayed);
    button().click();
    assert.equal(get("video"), null);
  } finally {
    values.set(roster, saved);
    profiles.deleteProfile(second.id);
  }
});

test("a retired account immediately loses its test and the old control", () => {
  const v = start();
  storage("vortx.session.v1");
  released(v);
  button().click();
  assert.equal(get("video"), null);
});

test("search finds local problem recording help without starting a sample or capture", () => {
  const search = get("#settings-search");
  search.value = "record a problem";
  emit(search, "input");
  const row = button().closest(".settings-row");
  assert.equal(row.closest("section").hidden, false);
  assert.match(row.textContent, /Record a problem/);
  assert.ok(!get("[data-problem-dialog]"));
  assert.equal(videos.length, 0);
  assert.deepEqual(writes, []);
});
