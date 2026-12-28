import test, { beforeEach } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

registerHooks({ resolve(specifier, context, next) {
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
    return { url: new URL(specifier + ".ts", context.parentURL).href, shortCircuit: true };
  }
  return next(specifier, context);
} });
globalThis.HTMLElement = class extends EventTarget {};
globalThis.document = createFakeDom({ Base: HTMLElement }).document;
document.documentElement.style = { setProperty() {}, removeProperty() {} };
let serial = 0;
const timers = new Map();
globalThis.window = Object.assign(new EventTarget(), {
  setTimeout(fn, ms) { timers.set(++serial, { fn, ms }); return serial; },
  clearTimeout(id) { timers.delete(id); },
});
const values = new Map([["vortx.web.profiles.v1", JSON.stringify([{ id: "A", name: "Viewer", look: {} }])],
  ["vortx.web.activeProfile.v1", "A"]]);
let quota = false;
globalThis.localStorage = {
  get length() { return values.size; }, key: i => [...values.keys()][i] ?? null,
  getItem: k => values.get(k) ?? null, removeItem: k => values.delete(k),
  setItem(k, v) { if (quota) throw Error("full"); values.set(k, String(v)); },
};
globalThis.sessionStorage = { getItem: () => null };
(await import("./vault.ts")).startSessionAuthority();
const { mountControls } = await import("./playerControls.ts");
const { viewerLocal } = await import("./viewerLocal.ts");
const profiles = await import("./profiles.ts");
const { updateSettings } = await import("./settings.ts");
const key = () => viewerLocal("caption-reading").key;
beforeEach(() => {
  quota = false;
  document.documentElement.classList.remove("tv");
  document.pictureInPictureElement = null;
  document.hidden = false;
  profiles.setActiveProfile("A");
  values.delete(key());
  timers.clear();
  updateSettings({ subtitleScale: 1, subtitleLang: "zh" });
});
function file(text, name = "do-not-save.tsv") {
  const bytes = new TextEncoder().encode(text);
  return { name, size: bytes.length, async arrayBuffer() { return bytes.buffer; } };
}
const tick = () => new Promise(resolve => setImmediate(resolve));
const cue = text => ({ text, startTime: 1, endTime: 7 });
function fixture(t, { text = "<i>你好</i>，銀行！行龘", language = "zh-Hant", privatePlayback = false, active } = {}) {
  const track = Object.assign(new EventTarget(), { kind: "subtitles", mode: "showing", language,
    activeCues: active ?? [cue(text)] });
  track.cues = track.activeCues;
  const tracks = Object.assign([track], { events: new EventTarget(),
    addEventListener(...args) { this.events.addEventListener(...args); },
    removeEventListener(...args) { this.events.removeEventListener(...args); } });
  const host = document.body.appendChild(document.createElement("div"));
  const video = host.appendChild(document.createElement("video"));
  Object.assign(video, { textTracks: tracks, currentTime: 2, paused: true, playbackRate: 1, duration: 20, muted: false,
    volume: 0.5, buffered: { length: 0 }, videoWidth: 1920, videoHeight: 1080, readyState: 4,
    style: { setProperty() {}, removeProperty() {} } });
  const controller = mountControls(host, video, { title: "Do not save", skipStep: 10, privatePlayback,
    onSelectSubtitle() { assert.fail("must not select or replace tracks"); } });
  t.after(() => { controller.dispose(); host.remove(); });
  const find = selector => host.querySelector(selector);
  const button = value => find(`[data-action="player-reading"][data-value="${value}"]`);
  const choose = value => {
    const btn = button(value);
    assert.ok(btn && !btn.disabled, "enabled reading action " + value);
    btn.focus(); btn.click();
  };
  const open = () => { find("#pl-subs-btn").click(); choose("open"); };
  const pick = (action, file) => {
    choose(action);
    const input = find(".pl-reading-file");
    assert.ok(input && input.hidden);
    input.files = [file];
    input.dispatchEvent(new FakeEvent("change"));
  };
  const change = (...cues) => { track.activeCues = cues; track.dispatchEvent(new Event("cuechange")); };
  const media = name => video.dispatchEvent(new FakeEvent(name));
  return { host, track, tracks, video, controller, find, button, choose, open, change, pick, media,
    menu: find("#pl-menu-subs"), overlay: () => find(".pl-reading")?.textContent ?? "" };
}

test("opt in once, follow active Chinese text and keep the original track, clock and cue intact", t => {
  const ui = fixture(t), before = structuredClone(ui.track.activeCues);
  assert.equal(ui.overlay(), "");
  ui.open();
  assert.equal(ui.overlay(), "");
  ui.choose("pinyin");
  assert.match(ui.overlay(), /nǐ hǎo.*yín háng/);
  assert.match(ui.overlay(), /行.*龘/);
  assert.doesNotMatch(ui.overlay(), /[<>]/);
  assert.equal(ui.find(".pl-reading").getAttribute("aria-live"), "off");
  assert.deepEqual(ui.track.activeCues, before);
  assert.equal(ui.video.currentTime, 2);
  assert.equal(ui.track.mode, "showing");
  assert.equal(ui.tracks.length, 1);
  ui.change(cue("音乐"), cue("快乐"));
  assert.match(ui.overlay(), /yīn yuè.*kuài lè/s);
  ui.change();
  assert.equal(ui.overlay(), "");
  ui.change(cue("再见"));
  assert.match(ui.overlay(), /zài jiàn/);
  ui.choose("pinyin");
  assert.equal(ui.overlay(), "");
  assert.equal(values.has(key()), false);
});

test("remote focus, stable review, device glossary, removal and Back", t => {
  document.documentElement.classList.add("tv");
  const ui = fixture(t);
  ui.open();
  assert.equal(document.activeElement, ui.button("pinyin"));
  document.activeElement.dispatchEvent(keydown("Select"));
  assert.match(ui.overlay(), /nǐ hǎo/);
  document.activeElement.dispatchEvent(keydown("ArrowDown"));
  assert.equal(document.activeElement, ui.button("review"));
  document.activeElement.dispatchEvent(keydown("Enter"));
  assert.match(ui.menu.textContent, /你好.*nǐ hǎo.*hello/s);
  assert.match(ui.menu.textContent, /龘/);
  ui.change(cue("再见"));
  assert.match(ui.menu.textContent, /你好/);
  ui.choose("save:0");
  assert.match(values.get(key()), /你好/);
  assert.doesNotMatch(values.get(key()), /銀行|龘|Do not save/);
  assert.equal(ui.controller.dismissSurface(), true);
  assert.equal(document.activeElement, ui.button("review"));
  ui.choose("glossary");
  assert.match(ui.menu.textContent, /你好/);
  ui.choose("remove:0");
  assert.equal(values.has(key()), false);
  assert.equal(ui.controller.dismissSurface(), true);
  assert.equal(ui.controller.dismissSurface(), true);
  assert.equal(document.activeElement, ui.button("open"));
  assert.equal(ui.menu.hidden, false);
});

test("private play never loads or saves the personal glossary, no text capture from non-Chinese or image tracks", t => {
  const priv = fixture(t, { privatePlayback: true });
  priv.open();
  priv.choose("pinyin");
  assert.match(priv.overlay(), /nǐ hǎo/);
  priv.choose("review");
  assert.ok(!priv.button("save:0"));
  assert.match(priv.menu.textContent, /private/i);
  assert.equal(values.has(key()), false);
  priv.controller.dispose(); priv.host.remove();
  for (const options of [{ language: "ja" }, { active: [{ startTime: 0, endTime: 4 }] }]) {
    const ui = fixture(t, options);
    ui.open();
    assert.match(ui.menu.textContent, /Chinese text|image/i);
    if (!ui.button("pinyin")?.disabled) ui.choose("pinyin");
    assert.equal(ui.overlay(), "");
    ui.controller.dispose(); ui.host.remove();
  }
});

test("pronunciation import is bounded, local, atomic, and safe even with HTML in a meaning", async t => {
  const ui = fixture(t, { text: "旅行女儿水牛", language: "" });
  ui.open(); ui.choose("pinyin");
  ui.pick("dictionary", file("旅行\tlv3 xing2\t<img src=x>\n女儿\tnü3 er2\tdaughter\n水牛\tshui3 niu2\tbuffalo"));
  await tick();
  assert.match(ui.overlay(), /lǚ xíng nǚ ér shuǐ niú/);
  ui.choose("review");
  assert.equal(ui.menu.querySelector("img"), null);
  assert.match(ui.menu.textContent, /<img src=x>/);
  ui.controller.dismissSurface();
  for (const source of ["旅行\tlv3", "旅行\tlv3 22", "旅行\tlv3 xing2\n旅行\tlv3 hang2", "女\t\u202ee4", "x\tz5"]) {
    ui.pick("dictionary", file(source));
    await tick();
    assert.match(ui.menu.textContent, /could not|invalid/i);
    assert.match(ui.overlay(), /lǚ xíng nǚ ér shuǐ niú/);
  }
  ui.pick("dictionary", { name: "huge.tsv", size: 2**24, arrayBuffer() { assert.fail("oversized file read"); } });
  await tick();
  assert.match(ui.menu.textContent, /large|size|limit/i);
  assert.equal(values.has(key()), false);
  ui.choose("forget-dictionary");
  assert.doesNotMatch(ui.overlay(), /lǚ xíng nǚ ér shuǐ niú/);
});

const subtitle = "1\n00:00:01,000 --> 00:00:02,500\nHello &lt;world&gt;\n\n2\n00:00:02,500 --> 00:00:04,000\nBye";
test("selected local second track follows half-open media times, seeks and its own delay without changing the first", async t => {
  const ui = fixture(t);
  ui.open();
  ui.pick("second", file(subtitle, "private.srt"));
  await tick();
  assert.match(ui.overlay(), /Hello <world>/);
  assert.equal(ui.host.querySelector("world"), null);
  ui.video.currentTime = 2.5; ui.media("timeupdate");
  assert.match(ui.overlay(), /Bye/);
  ui.choose("later");
  assert.match(ui.overlay(), /Hello/);
  assert.equal(ui.video.currentTime, 2.5);
  assert.equal(ui.track.activeCues[0].startTime, 1);
  ui.video.seeking = true; ui.media("seeking");
  assert.equal(ui.overlay(), "");
  ui.video.seeking = false; ui.video.currentTime = 3.5; ui.media("seeked");
  assert.match(ui.overlay(), /Bye/);
  ui.video.currentTime = 4.5; ui.media("timeupdate");
  assert.equal(ui.overlay(), "");
  ui.video.currentTime = 2; ui.media("seeked");
  assert.match(ui.overlay(), /Hello/);
  ui.choose("remove-second");
  assert.equal(ui.overlay(), "");
  assert.equal(values.has(key()), false);
  assert.equal(ui.tracks.length, 1);
});

test("pending reads cannot replace a newer choice or survive Back, owner change or teardown", async t => {
  const ui = fixture(t);
  ui.open(); ui.choose("pinyin");
  let release;
  const slow = () => ui.pick("second", { name: "a.srt", size: 100, arrayBuffer: () =>
    new Promise(resolve => { release = async () => { resolve(await file(subtitle).arrayBuffer()); await tick(); }; }) });
  slow(); ui.pick("second", file(subtitle.replace("Hello", "New"), "b.srt")); await tick(); await release();
  assert.match(ui.overlay(), /New/);
  slow(); ui.controller.dismissSurface(); await release();
  assert.doesNotMatch(ui.overlay(), /Hello/);
  ui.choose("open"); slow();
  const first = key();
  profiles.addProfile("Other", "🍿");
  profiles.setActiveProfile("A");
  await release();
  assert.equal(ui.overlay(), "");
  assert.doesNotMatch(ui.menu.textContent, /你好|New/);
  assert.equal(values.has(first), false);
  ui.controller.dispose();
  ui.change(cue("再见"));
  assert.equal(ui.overlay(), "");
});

test("retired outputs, changed tracks and source resets never paint a retired cue", t => {
  const ui = fixture(t);
  ui.open(); ui.choose("pinyin");
  document.pictureInPictureElement = ui.video;
  ui.media("enterpictureinpicture");
  assert.equal(ui.overlay(), "");
  document.pictureInPictureElement = null;
  ui.media("leavepictureinpicture");
  assert.match(ui.overlay(), /nǐ hǎo/);
  ui.track.mode = "disabled"; ui.tracks.events.dispatchEvent(new Event("change"));
  ui.change(cue("谢谢"));
  assert.equal(ui.overlay(), "");
  ui.track.mode = "showing"; ui.controller.refreshSubtitles();
  assert.match(ui.overlay(), /xiè xie/);
  ui.media("emptied");
  assert.equal(ui.overlay(), "");
  ui.change(cue("再见"));
  assert.equal(ui.overlay(), "");
});

test("quota errors and malformed storage do not overwrite a glossary, deletion retires the slot", t => {
  const id = profiles.addProfile("Learner", "🙂");
  const k = key();
  const ui = fixture(t);
  ui.open(); ui.choose("review");
  quota = true; ui.choose("save:0"); quota = false;
  assert.match(ui.menu.textContent, /could not/i);
  values.set(k, "{");
  ui.choose("save:0");
  assert.equal(values.get(k), "{");
  profiles.deleteProfile(id.id);
  assert.equal(values.has(k), false);
});

test("companion follows caption size and the opposite edge, preserves focus and cannot intercept touches", async t => {
  const ui = fixture(t);
  Object.assign(ui.track.activeCues[0], { line: "auto", snapToLines: true, lineAlign: "start", vertical: "" });
  ui.open(); ui.choose("pinyin");
  const overlay = ui.find(".pl-reading");
  let scale;
  overlay.style.setProperty = (k, v) => { if (k === "--reading-scale") scale = v; };
  updateSettings({ subtitleScale: 1.6 });
  assert.equal(scale, "1.6");
  ui.controller.dismissSurface();
  ui.find('[data-action="caption-style"][data-value="position:top"]').click();
  assert.ok(overlay.classList.contains("pl-reading-low"));
  ui.find('[data-action="caption-style"][data-value="position:auto"]').click();
  const { readFileSync } = await import("node:fs");
  const css = readFileSync(new URL("../styles/app.css", import.meta.url), "utf8");
  assert.match(css, /\.pl-reading\s*\{[^}]*pointer-events:\s*none/);
  assert.match(css, /\.pl-reading\s*\{[^}]*var\(--reading-scale/);
  assert.match(css, /\.pl-reading-low\s*\{[^}]*bottom:/);
});

test("mask changes recheck both captions and clear a frozen review before another press", async t => {
  const { mountReading } = await import("./captionReading.ts");
  const ui = fixture(t);
  ui.controller.dispose();
  let masking = false, roman = false, reading;
  reading = mountReading(ui.video, ui.host, ui.menu, {
    privatePlayback: true, current: () => true, look: () => ({ subtitleScale: 1, position: "auto" }),
    redraw: () => { ui.menu.innerHTML = reading.panel(); },
    mask: text => masking ? text.replace(/你好|Hello/g, "••") : roman ? text.replace(/nǐ/g, "••") : text,
  });
  t.after(() => reading.dispose());
  reading.click("open"); reading.click("pinyin");
  reading.click("second");
  const input = ui.find(".pl-reading-file");
  input.files = [file(subtitle, "test.srt")];
  input.dispatchEvent(new FakeEvent("change"));
  await tick();
  reading.click("review");
  assert.match(ui.menu.textContent, /你好/);
  assert.match(ui.overlay(), /nǐ hǎo.*Hello/);
  masking = true;
  ui.media("vortx:scene-mask");
  assert.doesNotMatch(ui.overlay() + ui.menu.textContent, /你好|nǐ hǎo|Hello/);
  assert.match(ui.overlay(), /••/);
  masking = false;
  roman = true;
  ui.media("vortx:scene-mask");
  assert.doesNotMatch(ui.overlay() + ui.menu.textContent, /nǐ/);
  assert.match(ui.overlay(), /•• hǎo.*Hello/);
  roman = false;
  ui.media("vortx:scene-mask");
  assert.match(ui.overlay(), /nǐ hǎo.*Hello/);
});

test("playback-rate boundaries use media time, short gaps clear, cancel and teardown drop in-flight reads", async t => {
  const ui = fixture(t);
  ui.open();
  ui.video.paused = false;
  ui.video.playbackRate = 2;
  ui.pick("second", file(subtitle, "captions.srt"));
  await tick();
  const boundary = [...timers].find(([, ticket]) => ticket.ms === 250);
  assert.ok(boundary);
  ui.video.currentTime = 2.5;
  boundary[1].fn();
  assert.match(ui.overlay(), /Bye/);
  let deliver;
  const read = () => ui.pick("second", { name: "b.vtt", size: 100, arrayBuffer: () => new Promise(resolve => {
    deliver = async () => { resolve(await file("WEBVTT\n\n00:02.000 --> 00:05.000\nLate").arrayBuffer()); await tick(); };
  }) });
  read(); ui.choose("cancel"); await deliver();
  assert.match(ui.overlay(), /Bye/);
  read(); ui.controller.dispose(); await deliver();
  assert.equal(ui.overlay(), "");
  assert.doesNotMatch(ui.menu.textContent, /Late/);
});

test("protected media, retired owners and blocklisted guest profiles are never admitted", t => {
  const ui = fixture(t);
  ui.open(); ui.choose("pinyin"); ui.choose("review");
  ui.media("encrypted");
  assert.equal(ui.overlay(), "");
  assert.equal(ui.button("open"), null);
  assert.doesNotMatch(ui.menu.textContent, /你好/);
  ui.controller.dispose(); ui.host.remove();
  const original = values.get("vortx.web.profiles.v1");
  const rows = JSON.parse(original);
  rows[0].kids = true;
  values.set("vortx.web.profiles.v1", JSON.stringify(rows));
  t.after(() => values.set("vortx.web.profiles.v1", original));
  const kid = fixture(t);
  kid.find("#pl-subs-btn").click();
  assert.equal(kid.button("open"), null);
});

test("untagged Japanese and Korean dialogue cannot become Mandarin captions or glossary words", t => {
  const ui = fixture(t, { text: "昨日は晴れ", language: "und" });
  ui.open(); ui.choose("pinyin");
  for (const text of ["昨日は晴れ", "今天 アニメ", "今天 한글"]) {
    ui.change(cue(text));
    assert.equal(ui.overlay(), "");
    ui.choose("review");
    assert.equal(ui.button("save:0"), null);
    assert.match(ui.menu.textContent, /No readable Chinese/);
    ui.controller.dismissSurface();
  }
  ui.change(cue("今天"));
  assert.match(ui.overlay(), /jīn tiān/);
});

test("manual retiming or an authored top line immediately refreshes the companion placement and visible text", t => {
  const ui = fixture(t, { active: [{ ...cue("你好"), line: 5, snapToLines: false, lineAlign: "start", vertical: "" }] });
  ui.open(); ui.choose("pinyin");
  assert.ok(ui.find(".pl-reading").classList.contains("pl-reading-low"));
  ui.track.activeCues[0].startTime = 3;
  ui.controller.setTimingStatus("+2.0 s");
  assert.equal(ui.overlay(), "");
  ui.change({ ...cue("走"), line: 86, snapToLines: false });
  assert.ok(!ui.find(".pl-reading").classList.contains("pl-reading-low"));
  assert.match(ui.overlay(), /zǒu/);
});

test("stalled media cannot repeatedly arm a near-boundary timer, and resuming uses the new clock", async t => {
  const ui = fixture(t);
  ui.open();
  ui.video.currentTime = 2.49;
  ui.video.paused = false;
  ui.pick("second", file(subtitle, "clock.srt"));
  await tick();
  const pending = () => [...timers].filter(([, ticket]) => ticket.ms <= 40);
  assert.equal(pending().length, 1);
  const [id, task] = pending()[0];
  timers.delete(id);
  task.fn();
  assert.equal(pending().length, 0);
  assert.match(ui.overlay(), /Hello/);
  ui.video.currentTime = 2.6;
  ui.media("playing");
  assert.match(ui.overlay(), /Bye/);
});

test("language hints for assistive technology, cross-tab invalidation and explicit glossary persistence", t => {
  const ui = fixture(t);
  ui.open(); ui.choose("review");
  assert.match(ui.menu.querySelector('[lang="zh"]').textContent, /你好/);
  assert.match(ui.menu.querySelector('[lang="zh-Latn-pinyin"]').textContent, /nǐ hǎo/);
  ui.choose("save:0");
  const scoped = key();
  ui.controller.dispose(); ui.host.remove();
  const next = fixture(t);
  next.open(); next.choose("glossary");
  assert.match(next.menu.textContent, /你好/);
  values.delete(scoped);
  window.dispatchEvent(Object.assign(new Event("storage"), { key: scoped }));
  assert.doesNotMatch(next.menu.textContent, /你好/);
});

test("a private viewer never reads persisted words, and sign-out retires only that account’s local glossary", t => {
  const guest = key();
  values.set(guest, JSON.stringify([{ word: "今天", pinyin: "jīn tiān", meaning: "unrelated" }]));
  const account = profiles.localGlossaryKey("First", "A");
  const other = profiles.localGlossaryKey("Second", "A");
  values.set(account, "one");
  values.set(other, "two");
  profiles.forgetAccountSeriesData("first");
  assert.equal(values.has(account), false);
  assert.equal(values.get(other), "two");
  let reads = 0;
  const get = localStorage.getItem;
  t.mock.method(localStorage, "getItem", k => { if (k === guest) reads++; return get(k); });
  const ui = fixture(t, { privatePlayback: true });
  ui.open(); ui.choose("review");
  assert.equal(reads, 0);
  assert.doesNotMatch(ui.menu.textContent, /今天|unrelated/);
  assert.equal(values.has(guest), true);
});

test("held keyboard activation cannot toggle or save multiple entries as focus moves", t => {
  const ui = fixture(t);
  ui.open();
  const hold = keydown("Enter", { repeat: true });
  ui.button("pinyin").dispatchEvent(hold);
  assert.equal(hold.defaultPrevented, true);
  ui.choose("review");
  const press = keydown(" ", { repeat: true });
  ui.button("save:0").dispatchEvent(press);
  assert.equal(press.defaultPrevented, true);
  assert.equal(values.has(key()), false);
});

test("an unreadable replacement keeps the installed second file and its offset", async t => {
  const ui = fixture(t);
  ui.open(); ui.pick("second", file(subtitle, "example.srt"));
  await tick();
  ui.choose("later");
  ui.video.currentTime = 2.7; ui.media("seeked");
  assert.match(ui.overlay(), /Hello/);
  ui.pick("second", file("<img src=x>", "lie.vtt"));
  await tick();
  assert.match(ui.menu.textContent, /could not open/i);
  assert.match(ui.overlay(), /Hello/);
  ui.choose("reset");
  assert.match(ui.overlay(), /Bye/);
  ui.choose("earlier");
  ui.video.currentTime = 3.5; ui.media("timeupdate");
  assert.equal(ui.overlay(), "");
});

test("the reading surface reuses player profile notifications and releases its cue listener on disposal", async t => {
  const { mountReading } = await import("./captionReading.ts");
  const { getEventListeners } = await import("node:events");
  const ui = fixture(t);
  ui.controller.dispose();
  const listeners = () => ["storage", "vortx:profile-changed", "vortx:addons-changed"]
    .map(type => getEventListeners(window, type).length);
  const baseline = listeners();
  const reading = mountReading(ui.video, ui.host, ui.menu, {
    current: () => true, look: () => ({ subtitleScale: 1, position: "auto" }), redraw() {},
  });
  try {
    reading.click("open"); reading.click("pinyin");
    assert.equal(getEventListeners(ui.track, "cuechange").length, 1);
    assert.deepEqual(listeners(), baseline);
  } finally { reading.dispose(); }
  assert.equal(getEventListeners(ui.track, "cuechange").length, 0);
  assert.deepEqual(listeners(), baseline);
});
