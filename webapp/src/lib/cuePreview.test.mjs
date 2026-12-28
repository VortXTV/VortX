import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { createFakeDom, FakeEvent, keydown, waitForElement } from "./fixtures/fakeDom.mjs";

registerHooks({ resolve(specifier, context, next) {
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL)
    return { url: new URL(specifier + ".ts", context.parentURL).href, shortCircuit: true };
  return next(specifier, context);
} });
globalThis.HTMLElement = class extends EventTarget {};
globalThis.document = createFakeDom({ Base: HTMLElement }).document;
document.documentElement.style = { setProperty() {}, removeProperty() {} };
globalThis.window = Object.assign(new EventTarget(), { setTimeout: () => 0, clearTimeout: () => {} });
const store = new Map([["vortx.web.profiles.v1", JSON.stringify([{ id: "A", name: "Viewer", look: {} }])],
  ["vortx.web.activeProfile.v1", "A"]]);
globalThis.localStorage = { get length() { return store.size; }, key: i => [...store.keys()][i] ?? null,
  getItem: k => store.get(k) ?? null, removeItem: k => store.delete(k), setItem(k, v) { store.set(k, v); } };
globalThis.sessionStorage = { getItem: () => null };
globalThis.fetch = () => assert.fail("no caption or media requests");
(await import("./vault.ts")).startSessionAuthority();
const { readSubtitleFile, pickedSubtitle } = await import("./subtitleFile.ts");
const { mountControls } = await import("./playerControls.ts");
const { initialTiming, reduceTiming, statusText } = await import("./subtitleTiming.ts");
const { frameRatioById } = await import("./subtitleTimingContract.ts");
const { subtitleSidecar, localWaveform, cueWindow, mountFilePreview, mountCuePreview } = await import("./cuePreview.ts");

const text = "1\n00:00:01,250 --> 00:00:02,500\n<i>Olá</i> &lt;img&gt;\n\n2\n00:00:04,000 --> 00:00:05,750\nمرحبا\n";
const own = async (bytes = text) => (await readSubtitleFile(new File([bytes], "private-name.srt"))).sub;
const tick = () => new Promise(resolve => setImmediate(resolve));

test("only the exact picked file can export escaped UTF-8, with rate correction before the complete hand offset", async () => {
  const file = await own();
  assert.deepEqual(pickedSubtitle(file), { format: "SRT", encoding: "UTF-8", issue: "" });
  const output = subtitleSidecar(file, frameRatioById("r25_24"), 0.5);
  assert.equal(output.type, "text/vtt;charset=utf-8");
  assert.equal(await output.text(), "WEBVTT\n\n00:00:01.802 --> 00:00:03.104\nOlá &lt;img&gt;\n\n00:00:04.666 --> 00:00:06.489\nمرحبا\n");
  assert.equal(file.cues[0].startMs, 1250);
  assert.equal(pickedSubtitle({ ...file }), undefined, "a copied key cannot grant export");
  for (const forged of [{ ...file }, { ...file, key: "addon:x" }, { ...file, cues: [] }])
    assert.equal(subtitleSidecar(forged, null, 0), null);
  for (const shift of [-1.3, Infinity, NaN, 120.1]) assert.equal(subtitleSidecar(file, null, shift), null);
});

test("ambiguous encoding, discarded cues, invalid clocks and timeline overflow cannot silently change an export", async () => {
  const legacy = await own(Uint8Array.from(text.split("\n\n")[0], ch => ch.charCodeAt(0)));
  assert.match(pickedSubtitle(legacy).encoding, /1252/);
  assert.match(pickedSubtitle(legacy).issue, /UTF/);
  assert.equal(subtitleSidecar(legacy, null, 0), null);
  const valid = await own(Buffer.from("\uFEFF" + text, "utf16le"));
  assert.match(pickedSubtitle(valid).encoding, /UTF-16/);
  assert.ok(subtitleSidecar(valid, null, 0));
  for (const bad of [text.replace("04,000", "09,000"), text.replace("04,000", "66,000").replace("05,750", "67,750"),
    text.replace("04,000", "xx,000"), text.replace("Olá", "Ol\ufffd")]) {
    const partial = await own(bad);
    assert.ok(pickedSubtitle(partial).issue);
    assert.equal(subtitleSidecar(partial, null, 0), null);
  }
  const edge = await own("167:59:58,000 --> 168:00:00,000\nEnd");
  assert.equal(subtitleSidecar(edge, null, 0.1), null);
});

function impulse(seconds, channels = 2) {
  const rate = 8000;
  const bytes = Buffer.alloc(44 + seconds * rate * channels * 2);
  bytes.write("RIFF"); bytes.writeUInt32LE(bytes.length - 8, 4);
  bytes.write("WAVEfmt ", 8); bytes.writeUInt32LE(16, 16);
  bytes.writeUInt16LE(1, 20); bytes.writeUInt16LE(channels, 22);
  bytes.writeUInt32LE(rate, 24); bytes.writeUInt32LE(rate * channels * 2, 28);
  bytes.writeUInt16LE(channels * 2, 32); bytes.writeUInt16LE(16, 34);
  bytes.write("data", 36); bytes.writeUInt32LE(bytes.length - 44, 40);
  bytes.writeInt16LE(-32768, 44 + 2 * (rate * 3 * channels + channels - 1));
  return bytes;
}
test("a bounded local PCM window uses both channels and absolute time, rejecting malformed, silent or cancelled reads", async () => {
  const bytes = impulse(12), wav = new Blob([bytes]);
  const reads = [];
  const bounded = {size: wav.size, slice(start, end) {
    reads.push([start, end]); return wav.slice(start, end);
  }};
  const job = new AbortController();
  const peaks = await localWaveform(bounded, 1000, job.signal);
  assert.equal(peaks.length, 160);
  assert.equal(peaks.indexOf(1), 40, "an impulse 2 seconds into the 8-second window");
  assert.equal(peaks.filter(n => n > 0).length, 1, "no artificial peaks");
  assert.ok(reads.length === 2 && reads[0][1] <= 65536 && reads[1][1] - reads[1][0] <= 8000 * 4 * 8);
  assert.equal(await localWaveform(wav, 4000, job.signal), null, "silence");
  assert.equal(await localWaveform(wav, 13000, job.signal), null, "after file end");
  for (const index of [0, 4, 8, 20, 22, 32, 34, 40]) {
    const damaged = Uint8Array.from(bytes);
    damaged[index] = 255;
    assert.equal(await localWaveform(new Blob([damaged]), 0, job.signal), null);
  }
  const late = Promise.withResolvers();
  const pending = localWaveform({ size: wav.size, slice() { return { arrayBuffer: () => late.promise }; } }, 0, job.signal);
  job.abort();
  late.resolve(await wav.slice(0, 65536).arrayBuffer());
  assert.equal(await pending, null);
  assert.equal(await localWaveform({ size: wav.size, slice() { assert.fail("cancelled"); } }, 0, job.signal), null);
});

test("timeline has a fixed time axis across orientation, clips edge cues and moves later cues right", () => {
  const cues = [{ startMs: 0, endMs: 2300, text: "One" }, { startMs: 6000, endMs: 12000, text: "Two" }];
  const frame = cueWindow(cues, 1, 0, 0);
  assert.equal(frame.startMs, 2000);
  assert.deepEqual(frame.markers.map(m => [m.index, m.left, m.width]), [[0,0,3.75],[1,50,50]]);
  const later = cueWindow(cues, 1, 0, 0.5);
  assert.equal(later.startMs, frame.startMs);
  assert.equal(later.markers[1].left, 56.25);
  assert.equal(cueWindow(cues, 0, 0, 0).startMs, 0);
  assert.equal(cueWindow(cues, 1, 0, 12).markers.find(marker => marker.index === 1).left, 50, "keep the selected cue in range");
});

async function player(t, { origin = "Your file", live, privatePlayback, protectedPlayback, allowExport = true, turnOff } = {}) {
  const file = await own(), local = origin === "Your file";
  const track = { kind: "subtitles", label: local ? file.label : "file:///private/hidden.srt", language: "und",
    mode: "showing", cues: [{ text: "sample", startTime: 1, endTime: 2 }] };
  const host = document.body.appendChild(document.createElement("div"));
  const video = host.appendChild(document.createElement("video"));
  Object.assign(video, { textTracks: [track], currentTime: 4, src: "source", currentSrc: "source", paused: false,
    playbackRate: 1, duration: 20, muted: false, volume: 0.5, buffered: { length: 0 }, videoWidth: 1920,
    videoHeight: 1080, readyState: 4, style: { setProperty() {}, removeProperty() {} } });
  const ctx = { settingOn: true, communityGate: false, playerCanCheck: false, delayAvailable: true, postsCommunity: false };
  let state = reduceTiming(initialTiming(ctx), { type: "mount", subtitleKey: file.key,
    kind: local ? "file" : "addon", eligible: true, record: null }).state;
  const active = origin === "Embedded" ? null :
    { key: file.key, track, cues: file.cues, own: local ? file : undefined };
  const changes = [];
  const controller = mountControls(host, video, {
    title: "Synthetic", skipStep: 10, live, privatePlayback, protectedPlayback,
    offlineSource: { url: "source", title: "Synthetic", current: () => typeof allowExport === "function" ? allowExport() : allowExport },
    onSelectSubtitle(next) {
      if (turnOff && next === null) { track.mode = "disabled"; turnOff(); return; }
      assert.fail("must not select or replace tracks");
    },
    subtitleMenu: () => ({ tracks: [track], reason: "", matches: new Map([[track,
      { origin, local, forced: true, sdh: true, language: "und" }]]) }),
    timing: () => ({ state, status: statusText(state), active }),
    onTimingAction(action, measured) {
      changes.push({ ...action, measured });
      state = reduceTiming(state, action).state;
      controller.setTimingStatus(statusText(state));
      controller.refreshSubtitles();
      return true;
    },
  });
  const menu = host.querySelector("#pl-menu-subs");
  const button = value => menu.querySelector('[data-cue="' + value + '"]');
  const open = () => menu.querySelector('[data-action="player-cue-preview"]');
  const dispose = () => { if (host.isConnected) { controller.dispose(); host.remove(); } };
  t.after(() => { dispose(); document.documentElement.classList.remove("tv"); });
  host.querySelector("#pl-subs-btn").click();
  return { file, controller, menu, button, open, track, video, changes, dispose };
}

test("selected embedded metadata is bounded and read-only, including inaccessible and disabled tracks", async t => {
  const ui = await player(t, { origin: "Embedded" });
  assert.match(ui.menu.textContent, /Embedded · Language unknown · Forced · SDH.*Text.*Playback only/);
  assert.doesNotMatch(ui.menu.textContent, /private|hidden\.srt/);
  assert.equal(ui.open(), null);
  Object.defineProperty(ui.track, "cues", {get() { throw Error("inaccessible"); }});
  ui.controller.refreshSubtitles();
  assert.match(ui.menu.textContent, /Format unknown/);
  assert.equal(ui.track.mode, "showing");
  ui.track.mode = "disabled";
  ui.controller.refreshSubtitles();
  assert.equal(ui.open(), null);
  assert.equal(ui.track.mode, "disabled");
});

test("the viewer opens a preview deliberately, reads nearby cues and nudges a temporary offset with TV, keyboard and touch", async t => {
  document.documentElement.classList.add("tv");
  const ui = await player(t);
  assert.equal(ui.button("later"), null);
  assert.ok(ui.open());
  ui.open().click();
  assert.match(ui.menu.textContent, /2 of 2.*04\.000.*05\.750/s);
  assert.equal(ui.menu.querySelector("[data-cue-ruler]").getAttribute("dir"), "ltr");
  assert.equal(ui.button("save"), null);
  assert.match(ui.menu.textContent, /Export unavailable/);
  const right = keydown("ArrowRight");
  document.activeElement.dispatchEvent(right);
  assert.equal(right.defaultPrevented, true);
  assert.match(ui.menu.textContent, /Total offset \+0\.1 s/);
  ui.button("later").click();
  assert.match(ui.menu.textContent, /Total offset \+0\.2 s/);
  assert.equal(ui.controller.gamepad({action: "moveLeft", repeat: false, multiplier: 1}), true);
  assert.match(ui.menu.textContent, /Total offset \+0\.1 s/);
  ui.button("undo").click();
  assert.match(ui.menu.textContent, /Total offset \+0\.0 s/);
  assert.ok(ui.changes.length > 0 && ui.changes.every(change => change.measured));
  ui.button("previous").click();
  assert.match(ui.menu.textContent, /Olá <img>/);
  assert.equal(ui.menu.querySelector("img"), null);
  assert.equal(ui.video.currentTime, 4);
  assert.equal(ui.video.paused, false);
  assert.equal(ui.controller.dismissSurface(), true);
  assert.equal(document.activeElement, ui.open());
});

test("stream, add-on, private, protected and live tracks never become export sources", async t => {
  for (const options of [{origin: "This source"}, { origin: "Add-on 1" }, { privatePlayback: true },
      { live: true }, { protectedPlayback: true }]) {
    const ui = await player(t, options);
    assert.equal(ui.open(), null);
    assert.equal(ui.button("save"), null);
    ui.dispose();
  }
});

test("a local cue panel retires on changed timeline, selection, encryption or viewer, including a late waveform read", async t => {
  for (const reason of ["source", "duration", "profile", "tracks", "encrypted", "hidden"]) {
    const ui = await player(t);
    ui.open().click();
    const earlier = ui.button("earlier"), input = ui.menu.querySelector("[data-cue-wav]");
    const pending = Promise.withResolvers();
    const wav = new Blob([impulse(12)]);
    ui.button("audio").click();
    input.files = [{ size: wav.size, slice: () => ({arrayBuffer: () => pending.promise}) }];
    input.dispatchEvent(new FakeEvent("change"));
    if (reason === "source") ui.video.src = "replacement";
    if (reason === "duration") ui.video.duration++;
    if (reason === "profile") window.dispatchEvent(new Event("vortx:profile-changed"));
    if (reason === "tracks") ui.track.mode = "disabled";
    if (reason === "encrypted") ui.video.dispatchEvent(new FakeEvent("encrypted"));
    if (reason === "hidden") { document.hidden = true; document.dispatchEvent(new FakeEvent("visibilitychange")); }
    ui.controller.refreshSubtitles();
    pending.resolve(await wav.slice(0, 65536).arrayBuffer());
    await tick();
    assert.equal(ui.button("earlier"), null, reason);
    assert.equal(ui.menu.querySelector("[data-cue-wave]"), null);
    earlier.click();
    assert.deepEqual(ui.changes, []);
    document.hidden = false;
    ui.dispose();
  }
});

test("separate local sidecars on offline and desktop screens cancel without opening playback", async t => {
  const host = document.body.appendChild(document.createElement("div"));
  let current = true;
  const tool = mountFilePreview(host, () => current, () => 4);
  t.after(() => { tool.dispose(); host.remove(); });
  const choose = blob => {
    host.querySelector("[data-cue-pick]").click();
    const picker = host.querySelector("[data-cue-file]");
    picker.files = [blob];
    picker.dispatchEvent(new FakeEvent("change"));
  };
  const wait = Promise.withResolvers();
  choose({ size: 90, name: "private.srt", arrayBuffer: () => wait.promise });
  assert.ok(tool.back());
  wait.resolve(new TextEncoder().encode(text).buffer);
  await tick();
  assert.equal(host.querySelector("[data-cue-ruler]"), null);
  choose(new File([text], "private.srt"));
  await waitForElement(selector => host.querySelector(selector), "[data-cue-ruler]");
  assert.match(host.textContent, /2 of 2/);
  assert.doesNotMatch(host.textContent, /private\.srt/);
  assert.ok(tool.adjust(1));
  assert.match(host.textContent, /Total offset \+0\.1 s/);
  current = false;
  host.querySelector('[data-cue="later"]').click();
  assert.equal(host.querySelector("[data-cue-ruler]"), null);
});

test("WebVTT download is explicit, uses a generic name, revokes its URL and rechecks export rights", async t => {
  const create = document.createElement.bind(document), downloads = [], revoked = [];
  const revoke = URL.revokeObjectURL;
  URL.revokeObjectURL = url => { revoked.push(url); revoke(url); };
  document.createElement = tag => {
    const element = create(tag);
    if (tag === "a") Object.assign(element, {download: "", click() { downloads.push([this.download, this.href]); }});
    return element;
  };
  t.after(() => { document.createElement = create; URL.revokeObjectURL = revoke; });
  const ui = await player(t);
  ui.open().click();
  assert.equal(downloads.length, 0);
  ui.button("save").click();
  assert.equal(downloads.length, 1);
  assert.equal(downloads[0][0], "subtitles.vtt");
  ui.controller.dismissSurface();
  assert.ok(revoked.includes(downloads[0][1]));
  ui.dispose();
  let allowed = true;
  const lost = await player(t, { allowExport: () => allowed });
  lost.open().click();
  allowed = false;
  lost.button("save").click();
  assert.match(lost.menu.textContent, /Export unavailable/);
  assert.equal(lost.button("save").disabled, true);
  lost.dispose();
  const replacement = await player(t);
  replacement.video.currentSrc = "replacement";
  replacement.open().click();
  assert.equal(replacement.button("save"), null);
  replacement.dispose();
  const retired = await player(t);
  retired.open().click();
  retired.track.mode = "disabled";
  retired.button("save").click();
  assert.equal(retired.button("save"), null);
  assert.equal(retired.open(), null);
  retired.dispose();
  const blocked = await player(t, {allowExport:false});
  blocked.open().click();
  assert.equal(blocked.button("save"), null);
  assert.equal(downloads.length, 1);
});

test("an impulse renders only after choosing audio and stays aligned when the device rotates", async t => {
  const ui = await player(t);
  ui.open().click();
  const input = ui.menu.querySelector("[data-cue-wav]");
  let reads = 0;
  const wav = new Blob([impulse(12)]);
  const choose = () => {
    input.files = [{ size: wav.size, slice(start, end) { reads++; return wav.slice(start, end); } }];
    input.dispatchEvent(new FakeEvent("change"));
  };
  choose();
  assert.equal(reads, 0);
  ui.button("audio").click();
  choose();
  const signal = () => ui.menu.querySelector("[data-cue-wave]");
  await waitForElement(selector => ui.menu.querySelector(selector), "[data-cue-wave]");
  assert.match(signal().querySelector("path").getAttribute("d"), /^M60\.5 0v64$/);
  assert.match(ui.menu.textContent, /peak near 00:03\.000/);
  const focused = document.activeElement;
  window.dispatchEvent(new Event("resize"));
  window.dispatchEvent(new Event("orientationchange"));
  assert.equal(document.activeElement, focused);
  assert.equal(reads, 2);
  assert.equal(ui.video.currentTime, 4);
});

test("fractional ruler labels preserve the time origin", async t => {
  const host = document.body.appendChild(document.createElement("div"));
  const tool = mountFilePreview(host, () => true, () => 6);
  t.after(() => { tool.dispose(); host.remove(); });
  host.querySelector("[data-cue-pick]").click();
  const input = host.querySelector("[data-cue-file]");
  input.files = [new File(["00:00:06,250 --> 00:00:07,250\nA"], "a.srt")];
  input.dispatchEvent(new FakeEvent("change"));
  await waitForElement(selector => host.querySelector(selector), "[data-cue-ruler]");
  assert.match(host.querySelector("[data-cue-scale]").textContent, /00:02\.250/);
});

test("a file with missing separators or more cues than the playback limit cannot export partially", async () => {
  const bad = await own("WEBVTT\n00:01.000 --> 00:02.000\nHidden\n\n00:03.000 --> 00:05.000\nVisible");
  assert.ok(pickedSubtitle(bad).issue);
  assert.equal(subtitleSidecar(bad, null, 0), null);
  const many = await own("00:00:01,000 --> 00:00:02,000\nLine\n\n".repeat(12000) + "\n\n" + text);
  assert.ok(pickedSubtitle(many).issue);
  assert.equal(subtitleSidecar(many, null, 0), null);
});

test("cancelled local text reads do not inspect names, parse or offer stale subtitles", async () => {
  const abort = new AbortController();
  const pending = Promise.withResolvers();
  let inspected = 0;
  const blob = {size: 44, get name() { inspected++; return "private.srt"; }, arrayBuffer: () => pending.promise };
  const result = readSubtitleFile(blob, abort.signal);
  abort.abort();
  pending.resolve(new TextEncoder().encode(text).buffer);
  assert.equal((await result).ok, false);
  assert.equal(inspected, 0);
});

test("children do not receive local export tools", async t => {
  const key = "vortx.web.profiles.v1", original = store.get(key);
  t.after(() => store.set(key, original));
  store.set(key, JSON.stringify([{ id: "A", name: "Viewer", kids: true, look: {} }]));
  const ui = await player(t);
  assert.equal(ui.open(), null);
});

test("the player masks local text before truncation, including after a cue change", async t => {
  const host = document.body.appendChild(document.createElement("div"));
  const file = await own(text.replace("Olá", "x".repeat(2000) + "Olá"));
  const panel = mountCuePreview(host, file, {
    hand: 0, position: 1, ratio: null, current: () => true, canExport: () => false, close() {},
    mask: value => value.replace(/x+Olá|مرحبا/g, "•••"),
  });
  t.after(() => { panel.dispose(); host.remove(); });
  assert.equal(host.querySelector("[data-cue-text]").textContent, "••• <img>");
  host.querySelector('[data-cue="next"]').click();
  assert.equal(host.querySelector("[data-cue-text]").textContent, "•••");
});

test("a cue shifted entirely before zero keeps its position on a signed ruler and reads no audio", async t => {
  const host = document.body.appendChild(document.createElement("div"));
  const panel = mountCuePreview(host, await own("00:00:00,100 --> 00:00:00,200\nStart"), {
    hand: 0, position: 0, ratio: null, current: () => true, canExport: () => true, close() {},
  });
  t.after(() => { panel.dispose(); host.remove(); });
  assert.ok(panel.adjust(-3));
  assert.ok(host.querySelector('[aria-current="true"]'));
  assert.match(host.querySelector("[data-cue-scale]").textContent, /^−00:03\.900/);
  assert.match(host.querySelector("[data-cue-time]").textContent, /−00:00\.200/);
  let reads = 0;
  host.querySelector('[data-cue="audio"]').click();
  const input = host.querySelector("[data-cue-wav]");
  input.files = [{ size: 1000, slice() { reads++; } }];
  input.dispatchEvent(new FakeEvent("change"));
  await tick();
  assert.equal(reads, 0);
  assert.match(host.querySelector("[data-cue-signal-note]").textContent, /starts at 00:00/);
  assert.ok(panel.adjust(3));
  assert.match(host.querySelector("[data-cue-scale]").textContent, /^00:00/);
  assert.ok(host.querySelector('[aria-current="true"]'));
});

test("translated captions are opt-in, stay on the selected file clock and never change another track", async t => {
  let requests = 0;
  const native = {
    availability: async () => "available",
    create: async () => ({ translate: async text => { requests++; return "ES " + text; }, destroy() {} }),
  };
  t.after(() => { delete globalThis.Translator; delete globalThis.isSecureContext; });
  Object.defineProperty(globalThis.navigator, "userActivation", { value: { isActive: false }, configurable: true });
  t.after(() => { delete globalThis.navigator.userActivation; });
  globalThis.Translator = native;
  globalThis.isSecureContext = true;
  const ui = await player(t);
  const action = key => ui.menu.querySelector('[data-action="player-translate"][data-value="' + key + '"]');
  const layer = () => document.body.querySelector(".pl-reading");
  assert.ok(action("open"));
  action("open").click();
  assert.equal(requests, 0);
  action("check").click();
  await tick();
  assert.equal(requests, 0);
  action("translate").click();
  await tick();
  assert.equal(requests, 2);
  assert.match(ui.menu.textContent, /ES /);
  assert.equal(ui.menu.querySelector("img"), null);
  assert.equal(layer().hidden, true);
  action("show").click();
  assert.match(layer().textContent, /ES مرحبا/);
  const reading = key => ui.menu.querySelector('[data-action="player-reading"][data-value="' + key + '"]');
  action("back").click();
  reading("open").click();
  reading("pinyin").click();
  assert.doesNotMatch(layer().textContent, /ES /);
  reading("pinyin").click();
  assert.match(layer().textContent, /ES مرحبا/);
  reading("back").click();
  action("open").click();
  ui.video.seeking = true;
  ui.video.dispatchEvent(new FakeEvent("seeking"));
  assert.equal(layer().hidden, true);
  ui.video.seeking = false;
  ui.video.currentTime = 1.5;
  ui.video.dispatchEvent(new FakeEvent("seeked"));
  assert.match(layer().textContent, /ES Olá <img>/);
  assert.equal(layer().querySelector("img"), null);
  action("hide").click();
  assert.equal(layer().hidden, true);
  action("show").click();
  assert.equal(ui.track.mode, "showing");
  assert.equal(ui.file.cues[0].text, "Olá <img>");
  ui.track.mode = "disabled";
  ui.controller.refreshSubtitles();
  assert.equal(layer().hidden, true);
  assert.equal(action("show"), null);
  assert.doesNotMatch(ui.menu.textContent, /ES Olá/);
});

test("no translation entry for an embedded, add-on, private, live or protected selection", async t => {
  for (const options of [{ origin: "Embedded" }, { origin: "Add-on" }, { privatePlayback: true },
      { live: true }, { protectedPlayback: true }]) {
    const ui = await player(t, options);
    assert.equal(ui.menu.querySelector('[data-action="player-translate"]'), null);
    ui.dispose();
  }
});

test("a translated file is previewed separately, and a failed or aborted replacement keeps its predecessor", async t => {
  const jobs = [];
  globalThis.Worker = class {
    postMessage(file) { jobs.push({ file, worker: this }); }
    terminate() { this.retired = true; }
  };
  t.after(() => { delete globalThis.Worker; });
  const ui = await player(t);
  const action = key => ui.menu.querySelector('[data-action="player-translate"][data-value="' + key + '"]');
  const choose = () => {
    action("file").click();
    const input = ui.menu.querySelector("input");
    input.files = [new File([text], "translation.srt")];
    input.dispatchEvent(new FakeEvent("change"));
    return jobs.at(-1).worker;
  };
  action("open").click();
  assert.equal(action("check"), null);
  choose().onmessage({ data: [{ startMs: 4000, endMs: 5600, text: "Translated file line" }] });
  await tick();
  const layer = document.body.querySelector(".pl-reading");
  assert.equal(layer.hidden, true);
  action("show").click();
  assert.equal(layer.textContent, "Translated file line");
  choose().onmessage({ data: null });
  await tick();
  assert.equal(layer.textContent, "Translated file line");
  const late = choose();
  action("cancel").click();
  assert.equal(late.retired, true);
  late.onmessage({ data: [{ startMs: 4000, endMs: 5600, text: "Discarded" }] });
  await tick();
  assert.equal(layer.textContent, "Translated file line");
  action("clear").click();
  assert.equal(layer.hidden, true);
  assert.equal(ui.track.mode, "showing");
  assert.equal(ui.controller.dismissSurface(), true);
  assert.equal(document.activeElement, action("open"));
});

test("turning both captions off retains the file and remote output discards the preview", async t => {
  globalThis.Worker = class {
    postMessage() { this.onmessage({data: [{ startMs: 4000, endMs: 5600, text: "Synthetic cue" }] }); }
    terminate() {}
  };
  t.after(() => { delete globalThis.Worker; });
  for (const reason of ["wireless", "off", "duration", "profile", "kids"]) {
    let off = 0;
    const key = "vortx.web.profiles.v1", original = store.get(key);
    if (reason === "kids") store.set(key, JSON.stringify([{ id: "A", name: "Viewer", kids: true, look: {} }]));
    const ui = await player(t, { turnOff: () => { off++; } });
    const action = key => ui.menu.querySelector('[data-action="player-translate"][data-value="' + key + '"]');
    if (reason === "kids") {
      store.set(key, original);
      assert.equal(action("open"), null);
      ui.dispose();
      continue;
    }
    action("open").click();
    action("file").click();
    const input = ui.menu.querySelector("input");
    input.files = [new File([text], "translation.srt")];
    input.dispatchEvent(new FakeEvent("change"));
    await tick();
    action("show").click();
    assert.match(ui.menu.textContent, /Synthetic cue/);
    if (reason === "off") {
      assert.ok(action("remove"));
      action("remove").click();
      assert.equal(off, 1);
      assert.equal(ui.track.mode, "disabled");
      assert.equal(ui.file.cues.length, 2);
    } else if (reason === "wireless") {
      ui.video.webkitCurrentPlaybackTargetIsWireless = true;
      ui.video.dispatchEvent(new FakeEvent("webkitcurrentplaybacktargetiswirelesschanged"));
      assert.equal(action("open"), null);
    } else if (reason === "duration") ui.video.dispatchEvent(new FakeEvent("durationchange"));
    else window.dispatchEvent(new Event("vortx:profile-changed"));
    assert.doesNotMatch(ui.menu.textContent, /Synthetic cue/, reason);
    assert.ok(ui.menu.textContent, reason);
    assert.doesNotMatch(document.body.querySelector(".pl-reading")?.textContent ?? "", /Synthetic cue/, reason);
    ui.dispose();
  }
});
