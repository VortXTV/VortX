import { test, beforeEach, afterEach } from "node:test";
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { registerHooks } from "node:module";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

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
  if (context.parentURL?.endsWith("/lib/tvnav.ts") && ["./player", "./playerControls"].includes(specifier)) {
    const stub = "export const isPlayerOpen=()=>false,dismissPlayerSurface=()=>false,close=()=>{},hidePlayerControls=()=>false;";
    return { url: "data:text/javascript," + encodeURIComponent(stub), shortCircuit: true };
  }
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

const check = () => get('[data-action="playback-check"]');
const panel = () => get("#playback-check");
const pick = key => get('[data-check-pick="' + key + '"]');
const undo = key => get('[data-check-undo="' + key + '"]');
const apply = () => get("[data-check-apply]");
const choicesKey = () => [...values.keys()].find(key => key.startsWith("vortx.web.playback-choices."));
function inspect() {
  assert.ok(check(), "Device playback check is in Settings");
  assert.equal(check().getAttribute("aria-expanded"), "false");
  check().click();
  assert.equal(panel().hidden, false);
  return panel().textContent;
}

test("checking is opt-in, local, searchable and distinguishes actual HTML playback from format hints", () => {
  const probe = document.createElement;
  const queries = [];
  document.createElement = tag => {
    const el = probe(tag);
    if (tag === "video") el.canPlayType = mime => {
      queries.push(mime);
      if (mime.includes("avc1")) return "probably";
      if (mime.includes("mp4a")) return "maybe";
      if (mime.includes("av01")) throw Error("private");
      return "";
    };
    return el;
  };
  window.innerWidth = 390;
  window.innerHeight = 844;
  window.matchMedia = q => ({ matches: ["(pointer: coarse)", "(dynamic-range: high)"].includes(q) });
  try {
    renderSettings(host);
    const search = get("#settings-search");
    search.value = "codec";
    emit(search, "input");
    assert.ok(check() && !check().closest("section").hidden);
    assert.deepEqual(queries, []);
    const text = inspect();
    assert.match(text, /390 × 844 CSS/);
    assert.match(text, /coarse pointer/i);
    assert.match(text, /high dynamic range/i);
    assert.match(text, /H\.264.*probably/i);
    assert.match(text, /AAC.*maybe/i);
    assert.match(text, /AV1.*unknown/i);
    assert.match(text, /not tested/i);
    assert.doesNotMatch(text, /private/);
    assert.equal(objects.size, 0);
    assert.equal(get("video"), null);
    const v = start();
    Object.assign(v, { currentTime: 4, videoWidth: 160, videoHeight: 90, readyState: 4,
      getVideoPlaybackQuality: () => ({ droppedVideoFrames: 3, totalVideoFrames: 48 }) });
    emit(v, "timeupdate");
    emit(v, "ended");
    assert.match(panel().textContent, /HTML video.*finished/i);
    assert.match(panel().textContent, /3 of 48/);
    assert.match(panel().textContent, /audio.*untested/i);
    assert.match(panel().textContent, /dropped frames/i);
    const failed = start();
    emit(failed, "error");
    assert.doesNotMatch(panel().textContent, /3 of 48|finished/i);
    assert.match(panel().textContent, /could not/i);
    const next = start();
    button().click();
    emit(next, "ended");
    assert.match(panel().textContent, /stopped/i);
    assert.deepEqual(writes, []);
  } finally {
    document.createElement = probe;
    delete window.matchMedia;
    delete window.innerWidth;
    delete window.innerHeight;
  }
});

test("select, preview, cancel, selectively apply and undo after reopening preserve all unrelated settings", async () => {
  const initial = new Map(values);
  try {
    inspect();
    assert.ok(apply().disabled);
    assert.equal(pick("linger").getAttribute("aria-pressed"), "false");
    pick("linger").click();
    assert.match(panel().textContent, /3 seconds → 6 seconds/);
    assert.equal(pick("linger").getAttribute("aria-pressed"), "true");
    assert.deepEqual(writes, []);
    pick("linger").dispatchEvent(new FakeEvent("keydown", { key: "Escape", bubbles: true }));
    assert.ok(panel().hidden);
    assert.equal(document.activeElement, check());
    inspect();
    assert.ok(apply().disabled);
    pick("linger").click();
    pick("frames").click();
    pick("contrast").click();
    pick("frames").click();
    apply().click();
    const key = choicesKey();
    assert.deepEqual(writes, [key]);
    assert.deepEqual(JSON.parse(values.get(key)), { revision: 1, applied: ["linger", "contrast"] });
    assert.ok(undo("linger") && undo("contrast") && pick("frames"));
    assert.equal(document.activeElement, undo("linger"));
    const { playbackChoices } = await import("./playbackChoices.ts?relaunch");
    const { viewerLocal } = await import("./viewerLocal.ts?relaunch");
    assert.deepEqual([...playbackChoices(viewerLocal("playback-choices")).active], ["linger", "contrast"]);
    renderSettings(host);
    inspect();
    pick("frames").click();
    undo("contrast").click();
    assert.equal(pick("frames").getAttribute("aria-pressed"), "true", "an unrelated preview survives undo");
    assert.ok(!apply().disabled);
    assert.deepEqual(JSON.parse(values.get(key)).applied, ["linger"]);
    assert.equal(document.activeElement, pick("contrast"));
    renderSettings(host);
    inspect();
    undo("linger").click();
    assert.deepEqual(JSON.parse(values.get(key)).applied, []);
    assert.deepEqual(new Map([...values].filter(([name]) => name !== key)), initial);
  } finally { values.delete(choicesKey()); }
});

test("a stale review or undo cannot write after a competing edit, corrupt receipt, storage refusal or viewer change", () => {
  const owner = profiles.activeProfileId();
  const persist = localStorage.setItem;
  let second;
  try {
    inspect();
    pick("frames").click();
    apply().click();
    const key = choicesKey();
    const changed = JSON.stringify({ revision: 2, applied: ["contrast"] });
    values.set(key, changed);
    undo("frames").click();
    assert.equal(values.get(key), changed);
    renderSettings(host);
    inspect();
    pick("linger").click();
    values.set(key, '{"revision":3,"applied":["network"]}');
    apply().click();
    assert.match(values.get(key), /network/);
    renderSettings(host);
    inspect();
    assert.equal(pick("linger"), null);
    assert.doesNotMatch(panel().textContent, /"network"/);
    values.set(key, changed);
    renderSettings(host);
    inspect();
    localStorage.setItem = () => { throw Error("private details"); };
    undo("contrast").click();
    assert.match(panel().textContent, /could not save/i);
    assert.doesNotMatch(panel().textContent, /private details/);
    assert.equal(values.get(key), changed);
    localStorage.setItem = persist;
    renderSettings(host);
    inspect();
    const staleUndo = undo("contrast");
    second = profiles.addProfile("Another viewer", "blue");
    assert.ok(panel().hidden);
    staleUndo.click();
    renderSettings(host);
    inspect();
    assert.equal(undo("contrast"), null);
    pick("frames").click();
    const staleApply = apply();
    profiles.setActiveProfile(owner);
    staleApply.click();
    assert.equal(values.get(key), changed);
    assert.deepEqual([...values.keys()].filter(k => k.startsWith("vortx.web.playback-choices.")), [key]);
    renderSettings(host);
    inspect();
    const roster = "vortx.web.profiles.v1", before = values.get(roster);
    try {
      const rows = JSON.parse(before);
      rows[0].kids = true;
      values.set(roster, JSON.stringify(rows));
      undo("contrast").click();
      assert.equal(values.get(key), changed);
      renderSettings(host);
      assert.ok(check()?.disabled || !check());
    } finally { values.set(roster, before); }
  } finally {
    localStorage.setItem = persist;
    if (second) profiles.deleteProfile(second.id);
    values.delete(choicesKey());
  }
});

test("TV mode, desktop and unavailable APIs report only their own route and retire on selection changes", () => {
  document.documentElement.classList.add("tv");
  try {
    assert.match(inspect(), /TV controls/);
    assert.match(panel().textContent, /unknown/i);
    get("[data-check-close]").click();
    assert.equal(document.activeElement, check());
    document.documentElement.classList.remove("tv");
    globalThis.location = { origin: "https://web.vortx.tv" };
    globalThis.__TAURI__ = { core: { invoke() { throw Error("must not invoke"); } } };
    renderSettings(host);
    assert.match(inspect(), /Desktop.*native player/i);
    get("#settings-search").value = "metadata";
    emit(get("#settings-search"), "input");
    assert.ok(panel().hidden);
    renderSettings(host);
    get("#settings-search").value = "";
    emit(get("#settings-search"), "input");
    inspect();
    storage("vortx.web.activeProfile.v1");
    assert.ok(panel().hidden);
    assert.equal(panel().textContent, "");
    assert.deepEqual(writes, []);
  } finally {
    document.documentElement.classList.remove("tv");
    delete globalThis.location;
    delete globalThis.__TAURI__;
  }
});

test("deleting a secondary guest also retires its choices and undo history", async () => {
  const { viewerLocal } = await import("./viewerLocal.ts");
  const other = profiles.addProfile("Device guest", "blue");
  const key = viewerLocal("playback-choices").key;
  values.set(key, JSON.stringify({ revision: 1, applied: ["frames"] }));
  profiles.deleteProfile(other.id);
  assert.ok(!values.has(key));
});

test("a read-only account transition immediately retires advice and pending changes", async () => {
  const store = await import("./store.ts");
  inspect();
  pick("frames").click();
  const stale = apply();
  try {
    store.blockNativeAccountProjection("synthetic");
    assert.ok(panel().hidden);
    assert.equal(panel().textContent, "");
    stale.click();
    assert.equal(choicesKey(), undefined);
  } finally { store.setNativeAccountProjection(null); }
});

test("a viewer change while reading optional frame counters cannot strand media or disclose results", () => {
  inspect();
  const v = start();
  Object.assign(v, { currentTime: 4, videoWidth: 160, readyState: 4, getVideoPlaybackQuality() {
    window.dispatchEvent(new Event("vortx:profile-changed"));
    return { droppedVideoFrames: 4, totalVideoFrames: 48 };
  } });
  emit(v, "timeupdate");
  emit(v, "ended");
  released(v);
  assert.ok(panel().hidden);
  assert.equal(panel().textContent, "");
});

test("TV OK previews exactly once and both packaged Back keys cancel and restore focus", async () => {
  globalThis.location = { search: "?tv=1", hash: "#/settings" };
  globalThis.MutationObserver = class { observe() {} };
  globalThis.requestAnimationFrame = () => 0;
  host.id = "main";
  const { initTvPlatform } = await import("./tvnav.ts");
  initTvPlatform();
  try {
    for (const keyCode of [461, 10009]) {
      check().focus();
      document.activeElement.dispatchEvent(keydown("Enter"));
      assert.equal(document.activeElement, get("[data-check-close]"));
      pick("frames").focus();
      document.activeElement.dispatchEvent(keydown("Enter"));
      document.activeElement.dispatchEvent(keydown("Enter", { repeat: true }));
      assert.ok(!apply().disabled);
      document.activeElement.dispatchEvent(keydown("Unidentified", { keyCode }));
      assert.ok(panel().hidden);
      assert.equal(document.activeElement, check());
      document.activeElement.dispatchEvent(keydown("Unidentified", { keyCode, repeat: true }));
      assert.equal(location.hash, "#/settings");
    }
    assert.deepEqual(writes, []);
  } finally {
    document.documentElement.classList.remove("tv");
    delete globalThis.location;
  }
});

test("opening the section editor stops the sample before Playback can move or hide", () => {
  const video = start();
  const arrange = get("[data-section-editor-toggle]");
  assert.ok(arrange);
  arrange.click();
  released(video);
  assert.deepEqual(writes, []);
});

test("arranging sections stops a restarted diagnostic on hide, an external edit and clearing search", async t => {
  const key = (await import("./viewerLocal.ts")).viewerLocal("settings-order").key;
  t.after(() => values.delete(key));
  const arrange = () => get("[data-section-editor-toggle]").click();
  const hide = () => get('[data-section-op="hide"][data-section-id="playback"]').click();
  arrange();
  const first = start();
  hide();
  assert.equal(button().closest("section").hidden, true);
  released(first);
  const box = get("#settings-search");
  box.value = "diagnostic";
  emit(box, "input");
  const second = start();
  get("[data-settings-clear]").click();
  assert.equal(button().closest("section").hidden, true);
  released(second);
  arrange();
  get('[data-section-op="reset"]').click();
  const third = start();
  values.set(key, JSON.stringify({ pinned: [], order: [], hidden: ["playback"] }));
  hide();
  assert.equal(button().closest("section").hidden, true);
  released(third);
});

test("seek preview tuning belongs to one viewer, preserves playback check choices and survives a TV redraw", async () => {
  const { viewerLocal } = await import("./viewerLocal.ts");
  const { playbackChoices } = await import("./playbackChoices.ts");
  const key = viewerLocal("playback-choices").key;
  const owner = profiles.activeProfileId();
  const choice = (field, value) => get(`[data-action="preview-${field}"][data-value="${value}"]`);
  let other;
  try {
    values.set(key, JSON.stringify({ revision: 7, applied: ["linger", "contrast"] }));
    document.documentElement.classList.add("tv");
    renderSettings(host);
    assert.equal(choice("density", "standard")?.getAttribute("aria-pressed"), "true");
    assert.equal(choice("delay", "1000"), null);
    choice("delay", "500").focus();
    choice("delay", "500").click();
    assert.equal(document.activeElement, choice("delay", "500"));
    choice("density", "dense").click();
    assert.equal(choice("density", "dense").getAttribute("aria-pressed"), "true");
    const current = playbackChoices(viewerLocal("playback-choices"));
    assert.deepEqual([...current.active], ["linger", "contrast"]);
    assert.equal(current.save(new Set(["linger"])), true);
    assert.deepEqual(playbackChoices(viewerLocal("playback-choices")).previews, { density: "dense", delay: 500 });
    choice("density", "off").click();
    assert.match(get("[data-preview-status]").textContent, /could not save/i, "a stale menu cannot overwrite a later edit");
    const retained = values.get(key);
    const stale = choice("density", "off");
    other = profiles.addProfile("Another viewer", "blue");
    stale.click();
    renderSettings(host);
    assert.equal(choice("density", "standard").getAttribute("aria-pressed"), "true");
    assert.equal(values.get(key), retained);
    choice("density", "off").click();
    assert.equal(choice("density", "off").getAttribute("aria-pressed"), "true");
    profiles.setActiveProfile(owner);
    renderSettings(host);
    assert.equal(choice("density", "dense").getAttribute("aria-pressed"), "true");
    assert.equal(choice("delay", "500").getAttribute("aria-pressed"), "true");
    assert.equal(values.get(key), retained);
    assert.equal(videos.length, 0);
  } finally {
    document.documentElement.classList.remove("tv");
    if (other) profiles.deleteProfile(other.id);
    values.delete(key);
  }
});

test("a retired account immediately loses its test and the old control", () => {
  inspect();
  const v = start();
  storage("vortx.session.v1");
  released(v);
  assert.ok(panel().hidden && !panel().textContent);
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
