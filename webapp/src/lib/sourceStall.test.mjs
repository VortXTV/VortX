import { test } from "node:test";
import assert from "node:assert/strict";
import {
  END_HOLD_SECONDS,
  LOAD_GRACE_SECONDS,
  STALL_HOP_SECONDS,
  decodedFloor,
  hopTargetIndex,
  lines,
  observeStall,
  persistentBuffering,
  pictureClass,
  playingFloor,
  startStallClock,
} from "./sourceStall.ts";

test("SD picture comparisons keep the measured sizes but permit the same DVD in a different standard", () => {
  for (const h of [480, 540, 576]) {
    assert.equal(decodedFloor(720, h), h);
    assert.equal(pictureClass(h), 480);
    assert.equal(hopTargetIndex(["a", "b", "c"], 0, h, url => ({ resolution: url === "b" ? 360 : 480, p2p: false })), 2);
  }
  assert.equal(pictureClass(4000), 2160);
  assert.equal(hopTargetIndex(["a","b"], 0, 720, () => ({ resolution:576, p2p:false })), -1);
});

// The stall hop's pure rules: how long a source may sit buffering, the grace every load gets, the picture a
// source is really playing, and which later source a stalled one may hand over to.

const S = 1000;
const sample = (now, currentTime, extra = {}) =>
  ({ now, currentTime, duration: Number.NaN, paused: false, ended: false, readyState: 2, online: true, ...extra });

/** Feed samples once a second from `from` to `to` (inclusive) at a fixed position, returning the first due time. */
function runStalled(clock, from, to, currentTime = 0, extra = {}) {
  let c = clock;
  for (let t = from; t <= to; t += S) {
    const step = observeStall(c, sample(t, currentTime, extra));
    c = step.clock;
    if (step.due) return { due: t, clock: c };
  }
  return { due: null, clock: c };
}

test("a 4K label reads as 2160 lines and no label as none", () => {
  assert.equal(lines(4000), 2160);
  assert.equal(lines(2160), 2160);
  assert.equal(lines(1080), 1080);
  assert.equal(lines(null), 0);
  assert.equal(lines(undefined), 0);
});

test("the decoded picture is classed by its width as well as its height", () => {
  assert.equal(decodedFloor(1920, 800), 1080, "a scope 1080p file is 1080");
  assert.equal(decodedFloor(1440, 1080), 1080, "a 4:3 1080 file is 1080");
  assert.equal(decodedFloor(2560, 1080), 1080, "an ultrawide 1080 file is not 1440");
  assert.equal(decodedFloor(3840, 1600), 2160);
  assert.equal(decodedFloor(3840, 2160), 2160);
  assert.equal(decodedFloor(1280, 720), 720);
  assert.equal(decodedFloor(1280, 536), 720);
  assert.equal(decodedFloor(1916, 1036), 1080, "a lightly cropped 1080p file is still 1080");
  assert.equal(decodedFloor(720, 576), 576, "a PAL picture keeps its own rung");
  assert.equal(decodedFloor(960, 540), 540);
  assert.equal(decodedFloor(854, 480), 480);
  assert.equal(decodedFloor(0, 0), null, "no picture yet");
  assert.equal(decodedFloor(Number.NaN, 720), null);
});

test("the picture playing is the higher of the label and the decoded picture", () => {
  assert.equal(playingFloor(1080, 1280, 720), 1080, "an adaptive stream on a lower rung keeps its label");
  assert.equal(playingFloor(null, 1920, 1080), 1080, "an unlabelled file is what it decodes to");
  assert.equal(playingFloor(720, 1920, 1080), 1080);
  assert.equal(playingFloor(2160, 0, 0), 2160);
  assert.equal(playingFloor(null, 0, 0), null, "nothing known, so no floor");
});

test("a stalled source hands over only to a later, labelled source at or above the picture playing, never P2P", () => {
  const chain = ["a", "b", "c", "d", "e", "f"];
  const facts = new Map([
    ["a", { resolution: 1080, p2p: false }],
    ["b", { resolution: 720, p2p: false }], // lower
    ["c", { resolution: null, p2p: false }], // unknown: cannot prove it is not lower
    ["d", { resolution: 2160, p2p: true }], // a P2P torrent
    ["e", { resolution: 1080, p2p: false }],
    ["f", { resolution: 2160, p2p: false }],
  ]);
  const of = (url) => facts.get(url);
  assert.equal(hopTargetIndex(chain, 0, 1080, of), 4);
  assert.equal(hopTargetIndex(chain, 4, 1080, of), 5, "entries already tried are never chosen again");
  assert.equal(hopTargetIndex(chain, 0, 2160, of), 5);
  assert.equal(hopTargetIndex(chain, 5, 1080, of), -1, "the end of the chain");
  assert.equal(hopTargetIndex(chain, 0, null, of), -1, "with nothing known about the picture playing there is no hop");
  assert.equal(hopTargetIndex(["a", "x"], 0, 720, of), -1, "a source with no facts is never chosen");
  assert.equal(hopTargetIndex(chain, 0, 4000, of), 5, "a 4K floor is 2160 lines");
});

test("a load gets its grace: no hop in its first seconds however long it has sat buffering", () => {
  const { due } = runStalled(startStallClock(0), 0, 120 * S);
  assert.equal(due, LOAD_GRACE_SECONDS * S, "the first possible hop is when the grace ends");
  assert.ok(LOAD_GRACE_SECONDS >= STALL_HOP_SECONDS, "the grace is never shorter than the stall itself");
});

test("mid-play, a source is due once it has made no progress for the whole stall time while buffering", () => {
  let clock = startStallClock(0);
  // Healthy playback for two minutes.
  for (let t = 0; t <= 120 * S; t += S) clock = observeStall(clock, sample(t, t / S, { readyState: 4 })).clock;
  const { due } = runStalled(clock, 121 * S, 300 * S, 120);
  assert.equal(due, (120 + STALL_HOP_SECONDS) * S, "timed from the last progress seen, not the first sample without it");
});

test("progress, a pause, the end and a full buffer each clear the stall", () => {
  let clock = startStallClock(0);
  clock = runStalled(clock, 60 * S, 80 * S, 10).clock;
  clock = observeStall(clock, sample(81 * S, 10.5)).clock; // it moved
  assert.equal(runStalled(clock, 82 * S, 81 * S + (STALL_HOP_SECONDS - 1) * S, 10.5).due, null);

  clock = runStalled(startStallClock(0), 60 * S, 80 * S, 10).clock;
  clock = observeStall(clock, sample(81 * S, 10, { paused: true })).clock; // the viewer paused
  assert.equal(runStalled(clock, 82 * S, 81 * S + (STALL_HOP_SECONDS - 1) * S, 10).due, null);

  assert.equal(runStalled(startStallClock(0), 60 * S, 200 * S, 10, { ended: true }).due, null);
  assert.equal(runStalled(startStallClock(0), 60 * S, 200 * S, 10, { readyState: 3 }).due, null,
    "a picture held with data in hand is not buffering");
});

test("a seek starts a new load, with its own grace", () => {
  let clock = startStallClock(0);
  for (let t = 0; t <= 300 * S; t += S) clock = observeStall(clock, sample(t, t / S, { readyState: 4 })).clock;
  clock = startStallClock(301 * S); // the viewer seeked
  const { due } = runStalled(clock, 301 * S, 600 * S, 900);
  assert.equal(due, (301 + LOAD_GRACE_SECONDS) * S);
});

test("offline, a stall is never due, and each offline moment starts the load's grace again", () => {
  let clock = startStallClock(0);
  for (let t = 0; t <= 120 * S; t += S) clock = observeStall(clock, sample(t, t / S, { readyState: 4 })).clock;
  const offline = runStalled(clock, 121 * S, 900 * S, 120, { online: false });
  assert.equal(offline.due, null, "a dropped connection teaches nothing about the source");
  const { due } = runStalled(offline.clock, 901 * S, 1200 * S, 120);
  assert.equal(due, (900 + LOAD_GRACE_SECONDS) * S, "a reconnect is a new load, with its own grace");
});

test("a stall in a known length's last seconds is never due; one before them is, and an unknown length has none", () => {
  const playedTo = (position, duration) => {
    let clock = startStallClock(0);
    for (let t = 0; t <= 120 * S; t += S) clock = observeStall(clock, sample(t, position, { readyState: 4, duration })).clock;
    return runStalled(clock, 121 * S, 900 * S, position, { duration }).due;
  };
  assert.equal(playedTo(3600 - 3, 3600), null, "three seconds from the end");
  assert.equal(playedTo(3600 - END_HOLD_SECONDS, 3600), null, "the hold's first second");
  assert.equal(playedTo(3600 - END_HOLD_SECONDS - 1, 3600), (120 + STALL_HOP_SECONDS) * S);
  assert.equal(playedTo(3597, Number.POSITIVE_INFINITY), (120 + STALL_HOP_SECONDS) * S, "a live stream has no end to hold for");
  assert.ok(END_HOLD_SECONDS > 5, "longer than the player's own resume margin, so a hand over always resumes in place");
});

test("the starvation clock ignores isolated freezes, healthy rates and suspended page gaps", () => {
  for (const kind of ["freeze", "sparse", "slowMotion", "gap", "backwards", "seek", "zeroRate", "end"]) {
    const observe = persistentBuffering();
    for (let i = 0; i < 42; i++) {
      const time = (i + (kind === "gap" && i > 24 ? 20 : 0)) * S;
      const position = kind === "freeze" ? 1 : kind === "slowMotion" ? i / 4 + 1 :
        kind === "backwards" && i > 24 ? 1 : kind === "seek" && i > 24 ? 200 : 1 + i / 8;
      assert.equal(observe(sample(time, position, {
        duration: kind === "end" ? 10 : 400,
        readyState: kind === "sparse" && i % 4 !== 0 ? 4 : 2,
      }), kind === "slowMotion" ? 0.25 : kind === "zeroRate" ? 0 : 1), false, kind);
    }
  }
});
