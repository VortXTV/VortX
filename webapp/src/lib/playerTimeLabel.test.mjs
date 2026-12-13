import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

// The player time label (Total, Time left, Ends at), the clock and the hold speed pill: the web twin of
// PlayerTimeLabel.swift and PlayerTimeLabel.kt. Every case comes from the shared vectors file, so the web
// player, Apple and Android show the same text for the same moment.

const vectors = JSON.parse(
  readFileSync(new URL("../../../scripts/tests/fixtures/player-time-label-vectors.json", import.meta.url), "utf8"),
);
const label = await import("./playerTimeLabel.ts");

/** The vectors' fixed UTC offset clock: minutes past midnight, wrapped mathematically. */
const atOffset = (offset) => (ms) => {
  const t = Math.floor(ms / 60000) + offset;
  const minuteOfDay = ((t % 1440) + 1440) % 1440;
  return { hour: Math.floor(minuteOfDay / 60), minute: minuteOfDay % 60 };
};

test("the vectors file is the one this twin reads", () => {
  assert.equal(vectors.schema, "vortx.player-time-label.vectors");
  assert.equal(vectors.version, 1);
});

test("keys, defaults and choices match the shared file", () => {
  assert.deepEqual(label.PLAYER_TIME_KEYS, {
    timeLabelMode: vectors.keys.timeLabelMode.native,
    showClock: vectors.keys.showClock.native,
    holdSpeed: vectors.keys.holdSpeed.native,
  });
  assert.deepEqual(label.PLAYER_TIME_WEB_FIELDS, {
    timeLabelMode: vectors.keys.timeLabelMode.web,
    showClock: vectors.keys.showClock.web,
    holdSpeed: vectors.keys.holdSpeed.web,
  });
  assert.deepEqual([...label.TIME_LABEL_MODES], vectors.keys.timeLabelMode.values);
  assert.equal(label.DEFAULT_TIME_LABEL_MODE, vectors.keys.timeLabelMode.default);
  assert.equal(label.DEFAULT_SHOW_CLOCK, vectors.keys.showClock.default);
  assert.equal(label.DEFAULT_HOLD_SPEED, vectors.keys.holdSpeed.default);
  assert.deepEqual([...label.HOLD_SPEED_CHOICES], vectors.keys.holdSpeed.choices);
});

test("the viewer copy matches the shared file word for word", () => {
  assert.deepEqual({ ...label.TIME_LABEL_COPY }, vectors.copy);
});

test("stored values: a known mode, a real boolean and a listed speed are kept, anything else is the default", () => {
  for (const v of vectors.parseMode) assert.equal(label.parseTimeLabelMode(v.raw), v.mode, v.id);
  for (const v of vectors.nextMode) assert.equal(label.nextTimeLabelMode(v.mode), v.next, v.mode);
  for (const v of vectors.parseShowClock) assert.equal(label.parseShowClock(v.raw), v.showClock, v.id);
  for (const v of vectors.parseHoldSpeed) assert.equal(label.parseHoldSpeed(v.raw), v.holdSpeed, v.id);
  assert.equal(label.parseTimeLabelMode(undefined), "total");
  assert.equal(label.parseHoldSpeed(Number.NaN), 2);
  assert.equal(label.parseHoldSpeed(Number.POSITIVE_INFINITY), 2);
});

test("media time and its spoken form", () => {
  for (const v of vectors.formatMediaTime) assert.equal(label.formatMediaTime(v.seconds), v.text, v.id);
  for (const v of vectors.spokenDuration) assert.equal(label.spokenDuration(v.seconds), v.text, v.id);
  assert.equal(label.formatMediaTime(Number.NaN), "0:00");
  assert.equal(label.formatMediaTime(Number.POSITIVE_INFINITY), "0:00");
});

test("time left adds up with the position to the total shown", () => {
  for (const v of vectors.remainingSeconds) {
    assert.equal(label.remainingSeconds(v.positionSeconds, v.durationSeconds), v.remainingSeconds, v.id);
  }
  assert.equal(label.remainingSeconds(10, Number.POSITIVE_INFINITY), null, "a live stream has no time left");
});

test("ends at follows the playback rate and moves with the clock, paused or not", () => {
  for (const v of vectors.endsAtMs) {
    assert.equal(label.endsAtMs(v.nowMs, v.positionSeconds, v.durationSeconds, v.rate), v.endsAtMs, v.id);
  }
});

test("the next credits start after the position, within the title", () => {
  for (const v of vectors.creditsStart) {
    assert.equal(label.creditsStart(v.segments, v.positionSeconds, v.durationSeconds), v.creditsStart, v.id);
  }
});

test("the clock shows 12 or 24 hours with the locale's own am and pm, before or after the time", () => {
  for (const v of vectors.formatClock) assert.equal(label.formatClock(v.hour, v.minute, v.clock), v.text, v.id);
});

test("the label for each mode, with the credits time in Ends at", () => {
  for (const v of vectors.label) {
    const got = label.timeLabel(
      { mode: v.mode, positionSeconds: v.positionSeconds, durationSeconds: v.durationSeconds, rate: v.rate, nowMs: v.nowMs, segments: v.segments },
      v.clock,
      atOffset(v.utcOffsetMinutes),
    );
    assert.deepEqual(got, v.label, v.id);
  }
});

test("the current time clock and the hold speed pill", () => {
  for (const v of vectors.clock) {
    assert.deepEqual(label.clockLabel(v.nowMs, v.clock, atOffset(v.utcOffsetMinutes)), { text: v.text, accessibility: v.accessibility }, v.id);
  }
  for (const v of vectors.holdPill) assert.deepEqual(label.holdPill(v.speed), { text: v.text, accessibility: v.accessibility }, String(v.speed));
});

test("the device clock style comes from the locale", () => {
  assert.deepEqual(label.clockStyleFor("en-GB"), { uses24Hour: true, am: "am", pm: "pm", periodBefore: false }, "British English writes am and pm in lower case");
  assert.deepEqual(label.clockStyleFor("en-US"), { uses24Hour: false, am: "AM", pm: "PM", periodBefore: false });
  const korean = label.clockStyleFor("ko-KR");
  assert.equal(korean.uses24Hour, false);
  assert.equal(korean.periodBefore, true, "Korean puts the day period before the time");
  assert.notEqual(korean.am, korean.pm);
  for (const v of vectors.clockStyle) {
    const got = label.clockStyleFor(v.locale);
    assert.equal(got.uses24Hour, v.uses24Hour, `${v.id} ${v.locale} hours`);
    if (v.periodBefore !== null) assert.equal(got.periodBefore, v.periodBefore, `${v.id} ${v.locale} period side`);
    if (!v.uses24Hour) assert.ok(got.am && got.am !== got.pm, `${v.id} ${v.locale} distinct symbols`);
  }
  const style = label.clockStyleFor("not a locale !!");
  assert.equal(typeof style.uses24Hour, "boolean", "an unreadable locale still gives a usable style");
});

test("the device local time reads the device calendar", () => {
  const ms = Date.UTC(2026, 11, 13, 21, 7, 30);
  const date = new Date(ms);
  assert.deepEqual(label.deviceLocalTime(ms), { hour: date.getHours(), minute: date.getMinutes() });
});
