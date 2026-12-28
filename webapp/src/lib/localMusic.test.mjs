import { afterEach, test } from "node:test";
import assert from "node:assert/strict";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";
import { deferred, fresh, seedOwned, session, storageEvent } from "./auth-adoption.fixtures.mjs";

// A silent PCM file, never decoded. The stand-in only reports transport events.
function silent(name) {
  const bytes = new Uint8Array(60);
  const view = new DataView(bytes.buffer);
  for (const [offset, label] of [[0, "RIFF"], [8, "WAVEfmt "], [36, "data"]]) bytes.set(new TextEncoder().encode(label), offset);
  for (const [offset, n] of [[4, 52], [16, 16], [24, 8000], [28, 16000], [40, 16]]) view.setUint32(offset, n, true);
  for (const [offset, n] of [[20, 1], [22, 1], [32, 2], [34, 16]]) view.setUint16(offset, n, true);
  return new File([bytes], name, { type: "audio/wav" });
}

let cleanup;
afterEach(() => cleanup?.());
const flush = () => new Promise(resolve => setImmediate(resolve));
const active = "vortx.web.activeProfile.v1", profiles = "vortx.web.profiles.v1";
async function page({ profile = {}, supported = true, busy = false, tv = false, native = false } = {}) {
  const f = await fresh();
  const { local, query, vault } = f;
  local.values.set(profiles, JSON.stringify([{ id: "one", name: "One", ...profile }, { id: "two", name: "Two" }]));
  local.values.set(active, "one");
  location.hash = "#/library";
  globalThis.fetch = () => assert.fail("No request for local music");
  globalThis.HTMLElement = class {};
  const { document: doc, FakeElement } = createFakeDom({ Base: HTMLElement, createElement(tag) {
    if (tag === "input") return Object.assign(new FakeElement(tag), { files: [], multiple: false, showPicker() {} });
    if (tag === "audio") return new Audio();
  } });
  globalThis.document = doc;
  Object.assign(doc, { hidden: false, hasFocus: () => true, querySelector: selector => doc.documentElement.querySelector(selector) });
  globalThis.getComputedStyle = () => ({ visibility: "visible" });
  if (tv) doc.documentElement.classList.add("tv");
  doc.body.innerHTML = '<main id="main"></main><div id="player" class="hidden"></div>';
  const host = doc.getElementById("main");
  const created = [], revoked = [], media = [];
  URL.createObjectURL = file => { assert.ok(file instanceof Blob); created.push(file); return "blob:local-" + created.length; };
  URL.revokeObjectURL = url => revoked.push(url);
  globalThis.Audio = class extends EventTarget {
    currentTime = 0; duration = 99; paused = true; ended = false; plays = 0; loads = 0;
    canPlayType() { return supported ? "maybe" : ""; }
    play() { this.paused = false; this.plays++; if (!media.includes(this)) media.push(this); return f.nextPlay?.promise ?? Promise.resolve(); }
    pause() { this.paused = true; }
    load() { this.loads++; }
    removeAttribute(key) { delete this[key]; }
    event(kind) { this.dispatchEvent(new Event(kind)); }
    finish() { this.currentTime = this.duration; this.ended = this.paused = true; this.event("ended"); }
  };
  if (native) seedOwned(session("local-audio"));
  vault.startSessionAuthority();
  if (native) {
    const scope = "account.local-audio";
    const { setNativeProfiles } = await import("./profiles.ts" + query);
    const { setNativeAccountProjection } = await import("./store.ts" + query);
    const first = { id: "one", name: "Main", main: true, binding: "first", look: {}, restricted: false };
    const shared = { id: "two", name: "Second", binding: JSON.stringify({ account: { kind: "shared", value: "one" } }),
      look: {}, restricted: false };
    local.values.set(active + "." + scope, "two");
    f.project = restricted => {
      const rows = [{ ...first, restricted }, shared];
      setNativeProfiles(scope, rows);
      setNativeAccountProjection({ scope, profiles: rows, libraryByProfile: {}, watchlistByProfile: {},
        watchRemovalsByProfile: {}, continueByProfile: {}, addonsByProfile: {}, addonOrderByProfile: {} });
    };
    f.project(false);
  }
  const library = await import("../views/library.ts" + query);
  cleanup = library.disposeLibrary;
  const render = () => library.renderLibrary(host, [], undefined, { busy: () => busy });
  render();
  const get = name => host.querySelector('[data-music="' + name + '"]');
  const click = name => {
    const button = get(name);
    assert.ok(button && !button.disabled && !button.closest("[hidden]"), "available " + name);
    button.focus(); button.click();
  };
  const pick = async (...files) => {
    click("add");
    const input = host.querySelector('input[type="file"]');
    assert.ok(input?.hasAttribute("multiple") || input?.multiple);
    input.files = files;
    input.dispatchEvent(new FakeEvent("change", { bubbles: true }));
    await flush();
    assert.equal(input.value, "");
  };
  return Object.assign(f, { host, get, click, pick, created, revoked, media, render, dispose: library.disposeLibrary });
}

test("Music appears only for a supported, unrestricted idle Library viewer", async () => {
  for (const options of [{ profile: { kids: true } }, { profile: { restricted: true } }, { supported: false }, { busy: true }]) {
    const f = await page(options);
    assert.ok(!f.get("open") || f.get("open").closest("[hidden]"));
    f.dispose();
  }
  const f = await page();
  assert.equal(f.get("open")?.textContent, "Music");
  assert.equal(f.get("add"), null);
  f.click("open");
  assert.equal(f.created.length, 0);
  f.get("add").dispatchEvent(keydown("Escape"));
  assert.equal(document.activeElement, f.get("open"));
  assert.equal(f.get("add"), null);
  f.dispose();
});

test("file selection is private and silent, searches and removes by queue position, and never accepts playlists or paths", async () => {
  const f = await page();
  f.click("open");
  await f.pick(silent("Alice & Bob.wav"), silent("Second.wav"), silent("Third.wav"), silent("bad.m3u8"),
    silent("../outside.wav"), silent("file:escape.wav"), new File(["#EXTM3U"], "renamed.wav", { type: "audio/wav" }));
  assert.match(f.host.textContent, /Alice & Bob/);
  assert.doesNotMatch(f.host.textContent, /outside|escape|renamed|m3u8/);
  assert.ok(f.get("notice").textContent);
  assert.deepEqual([f.created.length, f.media.length], [0, 0]);
  const search = f.get("search");
  search.value = "sEcOnD"; search.dispatchEvent(new FakeEvent("input"));
  assert.equal(f.host.querySelectorAll('[data-music="track"]').length, 1);
  f.click("track");
  assert.match(f.get("now").textContent, /Second/);
  assert.equal(f.media[0].src, "blob:local-1");
  f.click("remove");
  assert.equal(f.media[0].paused, true);
  assert.deepEqual(f.revoked, ["blob:local-1"]);
  assert.doesNotMatch(f.host.textContent, /Second/);
  f.click("clear");
  assert.doesNotMatch(f.host.textContent, /Alice|Third/);
  assert.equal(f.get("search").value, "");
  assert.deepEqual(f.local.writes, []);
  assert.deepEqual(f.tab.writes, []);
  f.dispose();
});

test("transport scrubs, pauses, skips and advances exactly once on successful end, never on errors or stale events", async () => {
  const f = await page();
  f.click("open");
  await f.pick(silent("First.wav"), silent("Middle.wav"), silent("Last.wav"));
  f.click("play");
  const first = f.media[0];
  first.event("playing"); first.event("loadedmetadata");
  const seek = f.get("seek");
  assert.equal(Number(seek.max), 99);
  seek.value = "15"; seek.dispatchEvent(new FakeEvent("input"));
  assert.equal(first.currentTime, 15);
  first.event("timeupdate");
  assert.match(f.get("time").textContent, /0:15.*1:39/);
  f.click("play"); first.event("pause");
  assert.equal(first.paused, true);
  f.click("play");
  assert.equal(first.plays, 2);
  first.event("playing"); first.finish(); first.finish();
  assert.match(f.get("now").textContent, /Middle/);
  assert.equal(f.media.length, 2);
  assert.ok(first.paused && !first.src && first.loads);
  f.media[1].event("error"); f.media[1].finish();
  assert.equal(f.media.length, 2);
  assert.ok(f.get("notice").textContent);
  f.click("previous");
  assert.match(f.get("now").textContent, /First/);
  f.click("next"); f.click("next");
  const last = f.media.at(-1);
  last.event("playing"); last.finish();
  assert.equal(f.media.length, 5);
  assert.equal(f.get("play").textContent, "Play");
  assert.equal(f.revoked.length, f.created.length);
  f.dispose();
});

test("a rejected launch does not spin, and an abandoned play promise cannot affect a new source", async () => {
  const f = await page();
  f.click("open");
  await f.pick(silent("First.wav"), silent("Second.wav"));
  const slow = f.nextPlay = deferred();
  f.click("play");
  f.nextPlay = undefined;
  f.click("next");
  slow.reject(new Error("private failure"));
  await flush();
  assert.match(f.get("now").textContent, /Second/);
  assert.equal(f.get("notice").textContent, "");
  const failed = f.nextPlay = deferred();
  f.click("previous");
  failed.reject(new Error("private failure"));
  await flush();
  assert.ok(f.get("notice").textContent);
  assert.doesNotMatch(f.host.textContent, /private failure/);
  assert.equal(f.media.length, 3);
  assert.equal(f.revoked.length, 3);
  f.dispose();
});

test("leaving the foreground, owner, player or Library releases the source and erases filenames even while loading", async () => {
  for (const leave of [
    f => f.click("close"), f => f.dispose(), f => f.render(),
    () => window.dispatchEvent(new Event("pagehide")),
    () => window.dispatchEvent(new Event("blur")),
    () => { document.hidden = true; document.dispatchEvent(new FakeEvent("visibilitychange")); },
    () => window.dispatchEvent(new Event("vortx:profile-changed")),
    () => storageEvent(),
    f => { f.local.values.set(active, "two"); f.media[0].event("timeupdate"); },
    f => { f.local.values.set(profiles, JSON.stringify([{ id: "one", name: "One", kids: true }])); f.media[0].event("timeupdate"); },
    f => { document.getElementById("player").className = "pl-mini"; f.media[0].event("timeupdate"); },
    () => { document.body.appendChild(document.createElement("video")).dispatchEvent(new FakeEvent("play")); },
    async f => { await (await import("./desktop.ts" + f.query)).stopTorrent(); f.media[0].event("timeupdate"); },
    f => { f.media[0].paused = true; f.media[0].event("pause"); },
  ]) {
    const f = await page();
    f.click("open");
    await f.pick(silent("Private.wav"), silent("Never.wav"));
    const late = f.nextPlay = deferred();
    f.click("play");
    const audio = f.media[0];
    await leave(f);
    late.resolve(); audio.event("playing"); audio.finish(); await flush();
    assert.equal(f.media.length, 1);
    assert.ok(audio.paused && !audio.src && audio.loads, String(leave));
    assert.deepEqual(f.revoked, ["blob:local-1"]);
    assert.doesNotMatch(f.host.textContent, /Private|Never/);
    f.dispose();
  }
});

test("clearing and changing profiles cancel unfinished imports and a stale picker cannot refill the next room", async () => {
  const f = await page();
  f.click("open");
  await f.pick(silent("Existing.wav"));
  const slow = silent("Pending.wav"), hold = deferred();
  slow.slice = () => ({ arrayBuffer: () => hold.promise });
  await f.pick(slow);
  f.click("clear");
  hold.resolve(await silent("Mock.wav").arrayBuffer()); await flush();
  assert.doesNotMatch(f.host.textContent, /Existing|Pending/);
  f.click("add");
  const old = f.host.querySelector('input[type="file"]');
  window.dispatchEvent(new Event("vortx:profile-changed"));
  old.files = [silent("Private.wav")]; old.dispatchEvent(new FakeEvent("change")); await flush();
  assert.doesNotMatch(f.host.textContent, /Private/);
  assert.deepEqual(f.created, []);
  f.dispose();
});

test("a controller can seek and close the active Music room before leaving Library", async () => {
  const f = await page({ tv: true });
  const { controllerNavigate } = await import("./tvnav.ts" + f.query);
  f.click("open");
  await f.pick(silent("First.wav"));
  f.click("play"); f.media[0].event("loadedmetadata");
  // The small DOM only reflects attributes and dispatches its own event class.
  const seek = f.get("seek");
  seek.type = seek.getAttribute("type");
  const dispatch = seek.dispatchEvent.bind(seek);
  seek.dispatchEvent = event => dispatch(new FakeEvent(event.type));
  seek.focus();
  controllerNavigate("moveRight");
  assert.ok(f.media[0].currentTime > 0);
  controllerNavigate("back");
  assert.equal(document.activeElement, f.get("open"));
  assert.doesNotMatch(f.host.textContent, /First/);
  f.dispose();
});

test("an inactive system picker never retains the old queue and accepts only a new foreground result", async () => {
  const f = await page();
  f.click("open");
  await f.pick(silent("Earlier.wav"));
  f.click("play");
  f.click("add");
  const input = f.host.querySelector('input[type="file"]');
  window.dispatchEvent(new Event("blur"));
  document.hidden = true;
  document.dispatchEvent(new FakeEvent("visibilitychange"));
  assert.doesNotMatch(f.host.textContent, /Earlier/);
  assert.deepEqual(f.revoked, ["blob:local-1"]);
  document.hidden = false;
  document.dispatchEvent(new FakeEvent("visibilitychange"));
  input.files = [silent("Selected.wav")];
  input.dispatchEvent(new FakeEvent("change"));
  await flush();
  assert.match(f.host.textContent, /Selected/);
  assert.equal(f.media.length, 1);
  f.dispose();
});

test("an unsolicited resume cannot restart a paused or closed source", async () => {
  const f = await page();
  f.click("open");
  await f.pick(silent("Private.wav"));
  f.click("play");
  const audio = f.media[0];
  audio.event("playing");
  f.click("play");
  audio.paused = false;
  audio.event("playing");
  assert.ok(audio.paused && !audio.src);
  assert.deepEqual(f.revoked, ["blob:local-1"]);
  assert.doesNotMatch(f.host.textContent, /Private/);
});

test("a truncated end or stalled local launch stops with a retryable error and never advances", async t => {
  const f = await page();
  f.click("open");
  await f.pick(silent("Short.wav"), silent("Never.wav"));
  f.click("play");
  const first = f.media[0];
  first.event("playing");
  first.currentTime = 1;
  first.ended = true;
  first.event("ended");
  assert.equal(f.media.length, 1);
  assert.equal(f.get("play").textContent, "Play");
  assert.ok(f.get("notice").textContent);
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const pending = f.nextPlay = deferred();
  f.click("play");
  t.mock.timers.tick(30000);
  assert.equal(f.get("play").textContent, "Play");
  assert.ok(f.get("notice").textContent);
  assert.deepEqual(f.revoked, ["blob:local-1", "blob:local-2"]);
  pending.resolve();
  f.media.at(-1).event("playing");
  assert.equal(f.media.length, 2);
  f.dispose();
});

test("M4A checks a standalone audio index before a player can see even a local blob", async () => {
  const f = await page();
  const box = (kind, body) => {
    const length = Buffer.alloc(4);
    length.writeUInt32BE(body.length + 8);
    return Buffer.concat([length, Buffer.from(kind), Buffer.from(body)]);
  };
  // Only the index tokens and silent placeholder payload for the container checker.
  const container = (name, index) => new File([box("ftyp", "M4A "), box("moov", index), box("mdat", Buffer.alloc(16))],
    name + ".m4a", { type: "audio/mp4" });
  const local = "sounstblstsdmp4adrefurl \0\0\0\x01";
  f.click("open");
  await f.pick(container("Local", local), container("External", local.slice(0, -1) + "\0"),
    container("Protected", local + "enca"), container("Video", local + "vide"));
  assert.match(f.host.textContent, /Local\.m4a/);
  assert.doesNotMatch(f.host.textContent, /(External|Protected|Video)\.m4a/);
  assert.equal(f.created.length, 0);
  f.click("play");
  assert.equal(f.created[0].type, "audio/mp4");
  f.dispose();
});

test("an account viewer loses the room immediately on revalidation of a restricted shared parent", async () => {
  const f = await page({ native: true });
  f.click("open");
  await f.pick(silent("Personal.wav"));
  f.click("play");
  f.project(true);
  f.media[0].event("timeupdate");
  assert.deepEqual(f.revoked, ["blob:local-1"]);
  assert.doesNotMatch(f.host.textContent, /Personal/);
  f.render();
  assert.equal(f.get("open"), null);
});
