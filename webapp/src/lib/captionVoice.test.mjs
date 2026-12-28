import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

registerHooks({ resolve(specifier, context, next) {
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL)
    return { url: new URL(specifier + ".ts", context.parentURL).href, shortCircuit: true };
  return next(specifier, context);
} });
globalThis.HTMLElement = class extends EventTarget {};
globalThis.document = createFakeDom({ Base: HTMLElement }).document;
document.documentElement.style = { setProperty() {}, removeProperty() {} };
globalThis.window = Object.assign(new EventTarget(), {
  setTimeout: () => 0, clearTimeout: () => {},
  SpeechSynthesisUtterance: class { constructor(text) { this.text = text; } },
});
const store = new Map([["vortx.web.profiles.v1", JSON.stringify([{ id: "A", name: "Viewer", look: {} }])],
  ["vortx.web.activeProfile.v1", "A"]]);
globalThis.localStorage = { get length() { return store.size; }, key: i => [...store.keys()][i] ?? null,
  getItem: k => store.get(k) ?? null, removeItem: k => store.delete(k), setItem(k, v) { store.set(k, v); } };
globalThis.sessionStorage = { getItem: () => null };
globalThis.fetch = () => assert.fail("no requests");
(await import("./vault.ts")).startSessionAuthority();
const { readSubtitleFile } = await import("./subtitleFile.ts");
const { mountControls } = await import("./playerControls.ts");
const { initialTiming, reduceTiming, statusText } = await import("./subtitleTiming.ts");
const local = { name: "Reader", lang: "en-GB", voiceURI: "reader", localService: true };
const network = { ...local, name: "Remote", voiceURI: "remote", localService: false };

async function player(t, options = {}) {
  store.delete("vortx.web.player.volume.v2");
  document.hidden = false;
  document.documentElement.classList.add("tv");
  const spoken = [];
  const synth = window.speechSynthesis = Object.assign(new EventTarget(), {
    voices: options.voices ?? [network, local], getVoices() { return this.voices; },
    cancels: 0, speak(line) { spoken.push(line); this.speaking = true; },
    cancel() { this.cancels++; this.speaking = false; },
  });
  const lines = ["The sample is ready.", "Another line.", "♪", "[singing]", "x".repeat(600)];
  const content = lines.map((line, n) =>
    "00:00:0" + (n + 1) + ",000 --> 00:00:0" + (n + 2) + ",000\n" + line).join("\n\n");
  const { sub } = await readSubtitleFile(new File([content], "sample.srt"));
  const cues = lines.map((text, n) => ({ text, startTime: n + 1, endTime: n + 2 }));
  const track = Object.assign(new EventTarget(), { kind: "subtitles", label: sub.label,
    language: "en", mode: "showing", cues, activeCues: options.inaccessible ? null : [cues[0]] });
  const host = document.body.appendChild(document.createElement("div"));
  const video = host.appendChild(document.createElement("video"));
  Object.assign(video, { textTracks: [track], currentTime: 1.1, src: "video", currentSrc: "video", paused: false,
    playbackRate: 1.25, duration: 20, muted: false, volume: 0.5, buffered: { length: 0 }, videoWidth: 1920,
    videoHeight: 1080, readyState: 4, style: { setProperty() {}, removeProperty() {} } });
  const ctx = { settingOn: true, communityGate: false, playerCanCheck: false, delayAvailable: true, postsCommunity: false };
  const state = reduceTiming(initialTiming(ctx), { type: "mount", subtitleKey: sub.key,
    kind: "file", eligible: true, record: null }).state;
  const active = { key: sub.key, track, cues: sub.cues, own: options.forged ? { ...sub } : sub };
  let current = true;
  const controller = mountControls(host, video, {
    title: "Synthetic", skipStep: 10, canReadAloud: () => current, ...options,
    onSelectSubtitle() { assert.fail("must not change tracks"); },
    timing: () => ({ state, status: statusText(state), active }),
  });
  const button = value => host.querySelector('[data-action="player-caption-voice"][data-value="' + value + '"]');
  const choose = () => {
    assert.ok(button("open"), "offer offline reading in the subtitle menu");
    button("open").focus();
    document.activeElement.dispatchEvent(keydown("Select"));
    assert.equal(document.activeElement, button("0"));
    assert.ok(!button("1"), "no remote voice");
    button("0").click();
  };
  const media = type => video.dispatchEvent(new FakeEvent(type));
  function show(n) {
    track.activeCues = n < 0 ? [] : [cues[n]];
    video.currentTime = n + 1.1;
    track.dispatchEvent(new Event("cuechange"));
    media("timeupdate");
  }
  const close = () => { if (host.isConnected) { controller.dispose(); host.remove(); } };
  t.after(close);
  host.querySelector("#pl-subs-btn").click();
  return { synth, track, video, spoken, show, media, button, choose, close, retire: () => { current = false; } };
}

test("user chooses an installed local voice, speaks timed dialogue once and stops without mutating cues", async t => {
  const p = await player(t);
  p.media("timeupdate");
  assert.equal(p.spoken.length, 0);
  p.choose();
  p.show(0);
  assert.equal(p.spoken.length, 1);
  assert.equal(p.spoken[0].voice, local);
  assert.equal(p.spoken[0].rate, 1.25);
  assert.equal(p.spoken[0].volume, 0.5);
  assert.equal(p.spoken[0].text, "The sample is ready.");
  p.show(1);
  assert.equal(p.synth.cancels, 1);
  assert.equal(p.spoken.at(-1).text, "Another line.");
  p.video.currentTime = 3;
  p.media("timeupdate");
  assert.equal(p.synth.cancels, 2, "exclusive cue boundary");
  p.show(2); p.show(3); p.show(4);
  assert.equal(p.spoken.length, 2, "skip music, singing annotations and oversized lines");
  p.button("off").click();
  p.show(0);
  assert.equal(p.spoken.length, 2);
  assert.equal(p.track.mode, "showing");
  assert.doesNotMatch(JSON.stringify([...store]), /The sample|Reader|sample.srt/);
});

test("no control for an unavailable or mismatched voice, untrusted file, protected or private player", async t => {
  for (const options of [{ inaccessible: true }, { voices: [network] }, { voices: [{ ...local, lang: "fr" }] },
    { voices: [{ ...local, voiceURI: "" }] }, { voices: [{ ...local, name: "Reader Online" }] },
    { voices: [{ ...local, voiceURI: "https://example.invalid/" }] }, { voices: [] }, { forged: true }, { privatePlayback: true },
    { live: true }, { protectedPlayback: true }, { canReadAloud: () => false }]) {
    const p = await player(t, options);
    assert.ok(!p.button("open"), "hide unsupported read-aloud choices");
    p.close();
    assert.equal(p.synth.cancels, 0);
  }
});

test("pause, volume, rate, buffering and seek cancel immediately and never build a speech queue", async t => {
  for (const event of ["pause", "volumechange", "ratechange", "waiting", "seeking"]) {
    const p = await player(t);
    p.choose();
    if (event === "pause") p.video.paused = true;
    if (event === "volumechange") p.video.muted = true;
    if (event === "seeking") p.video.seeking = true;
    p.media(event);
    assert.equal(p.synth.cancels, 1, event);
    p.media("timeupdate");
    assert.equal(p.spoken.length, 1, event);
    Object.assign(p.video, { muted: false, paused: false, seeking: false });
    p.media("playing");
    p.show(1);
    assert.equal(p.spoken.at(-1).text, "Another line.");
    p.close();
    assert.equal(p.synth.cancels, 2, event);
  }
});

test("revoke on background, lost source, track, viewer or voice, and ignore late events", async t => {
  for (const reason of ["hidden", "encrypted", "source", "track", "viewer", "profile", "voice", "error", "close"]) {
    const p = await player(t);
    p.choose();
    if (reason === "hidden") { document.hidden = true; document.dispatchEvent(new FakeEvent("visibilitychange")); }
    if (reason === "encrypted") p.media("encrypted");
    if (reason === "source") p.video.src = "next";
    if (reason === "track") p.track.mode = "disabled";
    if (reason === "viewer") p.retire();
    if (reason === "profile") window.dispatchEvent(new Event("vortx:profile-changed"));
    if (reason === "voice") { p.synth.voices = [network]; p.synth.dispatchEvent(new Event("voiceschanged")); }
    if (reason === "error") p.spoken.at(-1).onerror();
    if (reason === "close") p.close();
    p.media("timeupdate");
    assert.equal(p.synth.cancels, 1, reason);
    document.hidden = false;
    p.track.mode = "showing";
    p.synth.voices = [local];
    p.video.src = "video";
    p.show(1);
    assert.equal(p.spoken.length, 1, reason);
    p.close();
  }
});

test("preserve other speech and refuse injected text or a voice lost before selection", async t => {
  const p = await player(t);
  p.synth.speaking = true;
  p.choose();
  p.synth.speaking = false;
  p.track.cues[1].text = "Injected text";
  p.show(1);
  p.close();
  assert.equal(p.spoken.length, 0);
  assert.equal(p.synth.cancels, 0);
  const stale = await player(t);
  stale.button("open").click();
  stale.synth.voices = [network];
  stale.button("0").click();
  assert.equal(stale.spoken.length, 0);
});

test("a late deadline cannot interrupt a newer cue, and a profile change stops immediately", async t => {
  const p = await player(t);
  const previous = window.setTimeout;
  const deadlines = [];
  window.setTimeout = (callback, delay) => { deadlines.push({ callback, delay }); return deadlines.length; };
  try {
    p.choose();
    const first = deadlines.find(d => d.delay === 720);
    assert.ok(first, "duration follows the media clock and playback speed");
    p.show(1);
    first.callback();
    assert.equal(p.synth.cancels, 1, "expired timer belongs to previous line");
    window.dispatchEvent(new Event("vortx:profile-changed"));
    assert.equal(p.synth.cancels, 2, "cancel before the next player tick");
  } finally { window.setTimeout = previous; }
});

test("seeking within a completed cue does not speak it twice", async t => {
  const p = await player(t);
  p.choose();
  p.spoken[0].onend();
  p.synth.speaking = false;
  p.media("seeking");
  p.media("seeked");
  assert.equal(p.spoken.length, 1);
  p.show(1);
  p.media("seeking");
  p.show(0);
  assert.equal(p.spoken.length, 3, "seeking back to an earlier cue can read it again");
});

test("simultaneous browser cues stay silent until the displayed line is unambiguous", async t => {
  const p = await player(t);
  const [first, second] = p.track.cues;
  first.endTime = 4;
  p.track.activeCues = [first, second];
  p.video.currentTime = 2.3;
  p.choose();
  assert.equal(p.spoken.length, 0);
  p.track.activeCues = [first];
  p.video.currentTime = 3.1;
  p.media("timeupdate");
  assert.deepEqual(p.spoken.map(line => line.text), ["The sample is ready."]);
  p.close();

  const next = await player(t);
  const [before, after] = next.track.cues;
  next.video.currentTime = 2;
  next.track.activeCues = [before, after];
  next.choose();
  assert.equal(next.spoken.length, 0);
  next.track.activeCues = [after];
  next.media("timeupdate");
  assert.deepEqual(next.spoken.map(line => line.text), ["Another line."]);
});
