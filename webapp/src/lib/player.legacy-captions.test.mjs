import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { resolveObjectURL } from "node:buffer";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";
import { Storage, deferred } from "./auth-adoption.fixtures.mjs";

// Exercise the real subtitle attachment, controls and timing picker, with local subtitle bytes.
registerHooks({ resolve(name, context, next) {
  if (/\/player\.ts/.test(context.parentURL ?? "") && ["./desktop", "./nativePlayer"].includes(name)) {
    return { url: "data:text/javascript,export const nativePlaybackOwned=()=>false,releaseNative=()=>{}", shortCircuit: true };
  }
  return next(name, context);
} });
let realm = 0;
const lines = ["!<i>John Smith</i> +44 (0)20-5555 <b>םולש</b>", "؟١٢٣ ابحرم\n!םוֹלש", "Latin +123 only",
  "&lt;img src=x&gt; םלוע", "<c.red>םלוע םולש</c>"];
const expected = ["<b>שלום</b> <i>John Smith</i> +44 (0)20-5555!", "مرحبا ١٢٣؟\nשלוֹם!", "Latin +123 only",
  "עולם &lt;img src=x&gt;", "<c.red>שלום עולם</c>"];
const vtt = entries => "WEBVTT\n\n" + entries.map((text, i) =>
  "00:00:0" + (i + 1) + ".000 --> 00:00:0" + (i + 2) + ".000\n" + text).join("\n\n");

async function fixture(t, entries = lines) {
  const attached = deferred(), replaced = deferred(), own = deferred();
  globalThis.HTMLElement = class extends EventTarget {};
  let initialVideo;
  const dom = createFakeDom({ Base: HTMLElement, createElement(tag) {
    if (tag === "track") return Object.assign(new dom.FakeElement(tag), { track: new EventTarget() });
    if (tag !== "video") return;
    const tracks = [];
    const events = new EventTarget();
    for (const key of ["addEventListener", "removeEventListener", "dispatchEvent"]) tracks[key] = events[key].bind(events);
    const video = new dom.FakeElement(tag);
    const register = () => {
      const all = video.querySelectorAll("track");
      tracks.splice(0, tracks.length, ...all.map(e => Object.assign(e.track, {
        kind: e.kind, language: e.srclang, label: e.label,
      })));
      if (tracks.length === 2) {
        initialVideo ??= video;
        (initialVideo === video ? attached : replaced).resolve(all);
      }
      if (tracks.length === 3) own.resolve(all[2]);
    };
    const append = video.appendChild.bind(video), insert = video.insertBefore.bind(video);
    return Object.assign(video, {
      duration: 100, currentTime: 1.5, videoWidth: 1280, videoHeight: 720, readyState: 4, buffered: { length: 0 },
      ended: false, paused: true, muted: false, volume: 1, playbackRate: 1, textTracks: tracks,
      appendChild(child) { append(child); register(); return child; },
      insertBefore(child, before) { insert(child, before); register(); return child; },
      play() { this.paused = false; this.dispatchEvent(new FakeEvent("play")); return Promise.resolve(); },
      pause() { this.paused = true; this.dispatchEvent(new FakeEvent("pause")); }, load() {}, canPlayType() { return ""; },
    });
  } });
  Object.assign(globalThis, {
    document: dom.document, localStorage: new Storage(), sessionStorage: new Storage(),
    window: Object.assign(new EventTarget(), { setTimeout: () => 0, clearTimeout() {} }),
    fetch(url) {
      assert.match(String(url), /^https:\/\/subs\.invalid\/[ab]$/);
      return Promise.resolve(new Response(vtt(url.endsWith("a") ? entries : ["שלום מרים", "مرحبا Sarah 555"])));
    },
  });
  document.documentElement.style = { setProperty() {}, removeProperty() {} };
  const host = document.createElement("div");
  host.id = "player";
  host.className = "hidden";
  document.body.appendChild(host);
  const query = "?auth-fixture=legacy-" + (++realm);
  (await import("./vault.ts" + query)).startSessionAuthority();
  localStorage.setItem("vortx.web.settings.v1", JSON.stringify({ subtitleLang: "he", subtitlesMode: "always" }));
  const player = await import("./player.ts" + query);
  t.after(() => player.close());
  await player.play("https://media.invalid/test", "Test", {
    fallbacks: ["https://media.invalid/test", "https://media.invalid/retry"],
    subtitles: Promise.resolve(["a", "b"].map(id => ({ id, lang: "he", label: "Same", url: "https://subs.invalid/" + id }))),
  });
  const [first, second] = await attached.promise;
  const find = selector => host.querySelector(selector);
  const open = () => { if (find("#pl-menu-subs").hidden) find("#pl-subs-btn").click(); };
  const repair = () => find('[data-action="player-legacy-rtl"]');
  const choose = n => { open(); find('[data-action="player-subtitle"][data-value="' + n + '"]').click(); };
  const timing = id => find('[data-action="player-timing"][data-value="' + id + '"]').click();
  const video = find("video");
  const load = async element => {
    const source = await resolveObjectURL(element.src).text();
    element.track.cues = source.trim().split("\n\n").slice(1).map((block, i) => ({
      text: block.split("\n").slice(1).join("\n"), startTime: i + 1, endTime: i + 2, line: 12, align: "end",
    }));
    element.dispatchEvent(new FakeEvent("load"));
    return element.track.cues;
  };
  return { player, video, first, second, load, open, repair, choose, timing, find, replaced, own };
}
const textOf = cues => cues.map(cue => cue.text);

test("repair is manual and reversible, retaining styles, names, punctuation, phone numbers and hand timing", async t => {
  const ui = await fixture(t);
  ui.open();
  assert.equal(ui.repair(), null, "wait for loaded cues");
  const cues = await ui.load(ui.first);
  const url = ui.first.src;
  const original = structuredClone(cues);
  assert.deepEqual(textOf(cues), lines);
  assert.equal(ui.repair()?.getAttribute("aria-checked"), "false");
  ui.timing("R_STEP_LATER_COARSE");
  ui.player.__playerTestHooks.flushSubtitleTiming();
  const saved = [...localStorage.values];
  ui.repair().focus();
  ui.repair().click();
  assert.equal(ui.repair().getAttribute("aria-checked"), "true");
  assert.equal(document.activeElement, ui.repair());
  assert.deepEqual(textOf(cues), expected);
  ui.video.pause();
  ui.timing("R_LINE");
  const row = i => ui.find('[data-action="player-timing-line"][data-value="' + i + '"] .pl-line-text');
  assert.equal(row(0).getAttribute("dir"), "auto");
  assert.equal(row(0).textContent, "שלום John Smith +44 (0)20-5555!");
  assert.equal(row(3).textContent, "עולם <img src=x>");
  assert.equal(ui.find("img"), null);
  document.activeElement.dispatchEvent(keydown("Escape"));
  ui.repair().click();
  assert.deepEqual(cues, original.map(c => ({ ...c, startTime: c.startTime + 0.5, endTime: c.endTime + 0.5 })));
  assert.deepEqual([...localStorage.values], saved);
  assert.equal(ui.first.src, url);
});

test("same-label siblings, Off, native changes and closing playback always release the original text", async t => {
  const ui = await fixture(t);
  const cues = await ui.load(ui.first);
  const other = await ui.load(ui.second);
  ui.open();
  ui.repair().click();
  const held = ui.repair();
  ui.choose(1);
  assert.deepEqual(textOf(cues), lines);
  ui.open();
  held.click();
  assert.equal(ui.repair().getAttribute("aria-checked"), "false");
  assert.deepEqual(textOf(other), ["שלום מרים", "مرحبا Sarah 555"]);
  ui.choose(0);
  ui.open();
  assert.equal(ui.repair().getAttribute("aria-checked"), "false");
  ui.repair().click();
  ui.choose(-1);
  assert.deepEqual(textOf(cues), lines);
  ui.choose(0);
  ui.open();
  ui.repair().click();
  ui.first.track.mode = "disabled";
  ui.second.track.mode = "showing";
  ui.video.textTracks.dispatchEvent(new Event("change"));
  assert.deepEqual(textOf(cues), lines);
  ui.choose(0);
  ui.open();
  ui.repair().click();
  ui.player.close();
  assert.deepEqual(textOf(cues), lines);
});

test("a stale menu cannot edit another track and a rejected cue write rolls the file back", async t => {
  const ui = await fixture(t);
  const cues = await ui.load(ui.first);
  await ui.load(ui.second);
  ui.open();
  ui.second.track.mode = "showing";
  ui.repair().click();
  assert.deepEqual(textOf(cues), lines);
  ui.second.track.mode = "disabled";
  ui.choose(0);
  ui.open();
  Object.defineProperty(cues[1], "text", { value: lines[1], writable: false });
  ui.repair().click();
  assert.deepEqual(textOf(cues), lines);
  assert.equal(ui.repair().getAttribute("aria-checked"), "false");
  assert.ok(ui.find("#pl-timing-notice").textContent);
});

test("unsupported cue syntax stays intact, mixed-script lines keep their marks and paired punctuation", async t => {
  const untouched = ["<00:01.000>םולש", "םולש <b>broken", "\u202eםולש", "םולש <img src=x>", "םולש".repeat(3000)];
  const ui = await fixture(t, ["!<u>םולש</u> (John Smith) ابًحرم", "<b>!١٢:٣٠ ةعاسلا</b>", ...untouched]);
  const cues = await ui.load(ui.first);
  ui.open();
  ui.repair().click();
  assert.deepEqual(textOf(cues), ["مرحبًا (John Smith) <u>שלום</u>!", "<b>الساعة ١٢:٣٠!</b>", ...untouched]);
});

test("Latin-only app files and browser-owned captions have no repair action", async t => {
  const ui = await fixture(t, ["Hello John"]);
  await ui.load(ui.first);
  ui.open();
  assert.equal(ui.repair(), null);
  const browser = { kind: "captions", mode: "disabled", label: "Same", language: "he", cues: [{ text: "םולש" }] };
  ui.video.textTracks.push(browser);
  ui.video.textTracks.dispatchEvent(new Event("addtrack"));
  ui.choose(2);
  ui.open();
  assert.equal(ui.repair(), null);
  assert.equal(browser.cues[0].text, "םולש");
});

test("a same-file source retry starts untouched and a late original load cannot change it", async t => {
  const ui = await fixture(t);
  const cues = await ui.load(ui.first);
  ui.open();
  ui.repair().click();
  const old = ui.repair();
  ui.video.dispatchEvent(new FakeEvent("error"));
  const [retry] = await ui.replaced.promise;
  const retryCues = await ui.load(retry);
  ui.open();
  old.click();
  ui.first.dispatchEvent(new FakeEvent("load"));
  assert.deepEqual(textOf(cues), lines);
  assert.deepEqual(textOf(retryCues), lines);
  assert.equal(ui.repair().getAttribute("aria-checked"), "false");
});

test("a viewer file is never rewritten on disk, and a profile switch cancels local repairs", async t => {
  const ui = await fixture(t);
  const source = vtt(["םלוע םולש"]);
  const picked = new File([source], "local.vtt");
  const input = ui.find("#pl-subfile");
  input.files = [picked];
  input.dispatchEvent(new FakeEvent("change"));
  const own = await ui.own.promise;
  const cues = await ui.load(own);
  ui.open();
  ui.repair().click();
  assert.deepEqual(textOf(cues), ["שלום עולם"]);
  assert.equal(await picked.text(), source);
  const old = ui.repair();
  window.dispatchEvent(new Event("vortx:profile-changed"));
  old.click();
  assert.deepEqual(textOf(cues), ["םלוע םולש"]);
  assert.equal(ui.repair(), null);
});

test("removing a repaired viewer file restores its text and keeps both add-on matches playable", async t => {
  const ui = await fixture(t);
  const source = vtt(["םלוע םולש"]);
  const file = new File([source], "picked.vtt");
  const input = ui.find("#pl-subfile");
  input.files = [file];
  input.dispatchEvent(new FakeEvent("change"));
  const own = await ui.own.promise;
  // Mirror the browser's live TextTrackList when its track element leaves the video.
  const detach = own.remove.bind(own);
  own.remove = () => { detach(); ui.video.textTracks.splice(ui.video.textTracks.indexOf(own.track), 1); };
  const cues = await ui.load(own);
  ui.open();
  ui.repair().click();
  assert.deepEqual(textOf(cues), ["שלום עולם"]);
  const remove = ui.find('[data-action="player-subtitle-remove"]');
  assert.equal(remove.dataset.value, "2");
  remove.click();
  assert.deepEqual(textOf(cues), ["םלוע םולש"]);
  assert.equal(await file.text(), source);
  assert.equal(ui.find('[data-action="player-subtitle-remove"]'), null);
  assert.equal(ui.find('[data-action="player-subtitle"][data-value="-1"]').getAttribute("aria-checked"), "true");
  assert.deepEqual(ui.video.textTracks.slice(), [ui.first.track, ui.second.track]);
  ui.choose(1);
  assert.equal(ui.second.track.mode, "showing");
  assert.equal(ui.video.currentTime, 1.5);
});

test("a device refusing undo retains the original for another attempt", async t => {
  const ui = await fixture(t);
  const cues = await ui.load(ui.first);
  ui.open();
  ui.repair().click();
  let current = cues[1].text, locked = true;
  Object.defineProperty(cues[1], "text", {
    get() { return current; },
    set(text) { if (locked) throw Error("temporarily locked"); current = text; },
  });
  ui.repair().click();
  assert.deepEqual(textOf(cues), expected);
  assert.equal(ui.repair().getAttribute("aria-checked"), "true");
  assert.ok(ui.find("#pl-timing-notice").textContent);
  locked = false;
  ui.repair().click();
  assert.deepEqual(textOf(cues), lines);
  assert.equal(ui.repair().getAttribute("aria-checked"), "false");
});

test("replacing the browser's cue list on the same track retires the old preview without reapplying", async t => {
  const ui = await fixture(t);
  const old = await ui.load(ui.first);
  ui.open();
  ui.repair().click();
  ui.video.pause();
  ui.timing("R_LINE");
  const replacement = await ui.load(ui.first);
  assert.deepEqual(textOf(old), lines);
  assert.deepEqual(textOf(replacement), lines);
  assert.equal(ui.repair().getAttribute("aria-checked"), "false");
  assert.equal(ui.find('[data-action="player-timing-line"]'), null);
});

test("a stale undo action cannot silently enable repair on a new set of cues before its load event", async t => {
  const ui = await fixture(t);
  const old = await ui.load(ui.first);
  const replacement = structuredClone(old);
  ui.open();
  ui.repair().click();
  ui.first.track.cues = replacement;
  ui.repair().click();
  assert.deepEqual(textOf(old), lines);
  assert.deepEqual(textOf(replacement), lines);
  assert.equal(ui.repair().getAttribute("aria-checked"), "false");
});

test("phone groups, signed decimals, and percent units stay with their digits in playback and the picker", async t => {
  const numbers = ["(123) 456-7890", "(-12.5)", "5%", "+1 (212) 555-0107", "−١٢٫٣٪", "€15.50"];
  const ui = await fixture(t, numbers.map(number => number + " םולש"));
  const list = await ui.load(ui.first);
  ui.open();
  ui.repair().click();
  const fixed = numbers.map(number => "שלום " + number);
  assert.deepEqual(textOf(list), fixed);
  ui.video.pause();
  ui.timing("R_LINE");
  for (const [i, value] of fixed.entries()) {
    assert.equal(ui.find('[data-action="player-timing-line"][data-value="' + i + '"] .pl-line-text').textContent, value);
  }
});

test("a load can replace every cue in the same live list and must undo detached originals", async t => {
  const ui = await fixture(t);
  const list = await ui.load(ui.first);
  const original = [...list], replacement = structuredClone(list);
  ui.open();
  ui.repair().click();
  assert.deepEqual(textOf(list), expected);
  ui.video.pause();
  ui.timing("R_LINE");
  list.splice(0, list.length, ...replacement);
  ui.first.dispatchEvent(new FakeEvent("load"));
  assert.equal(ui.repair()?.getAttribute("aria-checked"), "false");
  assert.deepEqual(textOf(original), lines);
  assert.deepEqual(textOf(list), lines);
  assert.equal(ui.find('[data-action="player-timing-line"]'), null);
});

for (const enabled of [false, true]) {
  test("a single replacement inside a live list invalidates a stale " + (enabled ? "undo" : "enable") + " before load", async t => {
    const ui = await fixture(t);
    const list = await ui.load(ui.first);
    const original = [...list], replacement = structuredClone(list[1]);
    ui.open();
    if (enabled) ui.repair().click();
    list.splice(1, 1, replacement);
    ui.repair().click();
    assert.deepEqual(textOf(original), lines);
    assert.deepEqual(textOf(list), lines);
    assert.equal(ui.repair()?.getAttribute("aria-checked"), "false");
    ui.repair().click();
    assert.deepEqual(textOf(list), expected, "only a new, explicit click edits the replacement");
    assert.equal(original[1].text, lines[1]);
  });
}

test("Unicode line and paragraph separators preserve the order of subtitle lines", async t => {
  const entries = ["םולש\u2028םלוע", "םולש\u2029םלוע"];
  const ui = await fixture(t, entries);
  const cues = await ui.load(ui.first);
  ui.open();
  ui.repair().click();
  assert.deepEqual(textOf(cues), ["שלום\u2028עולם", "שלום\u2029עולם"]);
  ui.repair().click();
  assert.deepEqual(textOf(cues), entries);
});

test("balanced groups and mixed alphanumeric names keep both brackets in a left-to-right run", async t => {
  const groups = ["(John 2)", "[3 Days]", "(F1)", "(123 ABC)", "[(F1) Team 2]", "John (F1)", "(1A) 234-567"];
  const ui = await fixture(t, groups.map(group => group + " םולש"));
  const list = await ui.load(ui.first);
  ui.open();
  ui.repair().click();
  assert.deepEqual(textOf(list), groups.map(group => "שלום " + group));
});

test("brackets around the surrounding RTL phrase still mirror, including nested Latin groups", async t => {
  const input = ["(םולש John)", "(42 םולש)", "[(F1) םולש]", "(םולש [3 Days])", "![F1] ابحرم"];
  const ui = await fixture(t, input);
  const list = await ui.load(ui.first);
  ui.open();
  ui.repair().click();
  assert.deepEqual(textOf(list), ["(John שלום)", "(שלום 42)", "[שלום (F1)]", "([3 Days] שלום)", "مرحبا [F1]!"]);
  ui.repair().click();
  assert.deepEqual(textOf(list), input);
});
