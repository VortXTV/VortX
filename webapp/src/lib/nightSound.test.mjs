import test from "node:test";
import assert from "node:assert/strict";
import { soundSettings, soundAt } from "./nightSound.ts";
import "./auth-adoption.fixtures.mjs";
const { nativeInfoReader } = await import("./nativePlaybackInfo.ts");

const defaults = { enabled: false, start: 1320, end: 420, ceiling: 100, codecs: 0 };
test("local day, overnight, disabled, equal and manual night policies preserve the user ceiling", () => {
  for (const [enabled, start, end, minutes, active] of [
    [false, 1320, 420, 1330, false], [true, 1320, 420, 1319, false], [true, 1320, 420, 1320, true],
    [true, 1320, 420, 419, true], [true, 1320, 420, 420, false], [true, 1320, 420, 0, true],
    [true, 810, 840, 810, true], [true, 810, 840, 840, false], [true, 730, 730, 730, false],
  ]) {
    const setting = { ...defaults, enabled, start, end, ceiling: 30, codecs: 6 };
    const date = new Date(2026, 9, 23, 0, minutes);
    assert.deepEqual(soundAt(setting, "auto", date), { night: active, ceiling: 30, codecs: 6 });
    assert.equal(soundAt(setting, "off", date).night, false);
    assert.equal(soundAt(setting, "on", date).night, true);
  }
});

test("reject forged limits, unsupported codecs, partial saves, stale editors and replaced viewers", () => {
  const data = new Map();
  globalThis.localStorage = { getItem: key => data.get(key) ?? null, setItem: (k, v) => data.set(k, v) };
  let current = true;
  const viewer = { key: "viewer", current: () => current };
  const first = soundSettings(viewer);
  assert.deepEqual(first.value, defaults);
  for (const patch of [{ start: null }, { end: 1440 }, { start: -1 }, { ceiling: 110 }, { ceiling: 0 }, { ceiling: 33 },
    { codecs: 16 }, { codecs: 32 }, { codecs: -1 }, { enabled: 1 }, { start: .2 }, { enabled: "yes" }]) {
    assert.equal(first.save({ ...defaults, ...patch }), false);
    assert.equal(data.size, 0);
  }
  const other = soundSettings(viewer);
  assert.ok(first.save({ ...defaults, enabled: true, ceiling: 65, codecs: 7 }));
  assert.equal(other.save(defaults), false);
  const replaced = soundSettings(viewer);
  current = false;
  assert.equal(replaced.save(defaults), false);
  assert.equal(soundSettings(viewer), undefined);
  current = true;
  assert.equal(soundSettings(viewer).value.ceiling, 65);
  for (const raw of ["{}", "{", JSON.stringify({ ...defaults, enabled: true, codecs: 100 })]) {
    data.set(viewer.key, raw);
    assert.equal(soundSettings(viewer)?.value.codecs, 0);
    assert.equal(soundSettings(viewer)?.value.enabled, false);
  }
});

test("only a measured open route can distinguish local PCM, an encoded carrier, and exclusive output", () => {
  const nativeInfo = nativeInfoReader();
  const summary = (driver, format, sampleRate = 48000) => nativeInfo({
    "audio-codec-name": "truehd", "current-ao": driver,
    "audio-out-params": { "channel-count": 2, samplerate: sampleRate, format },
  }).find(row => row[0] === "Audio output")[1].find(row => row[0] === "Playback path")?.[1];
  assert.match(summary("alsa", "s16"), /decoded/i);
  assert.match(summary("coreaudio_exclusive", "float"), /exclusive/i);
  assert.match(summary("alsa", "spdif-truehd"), /encoded.*receiver/i);
  assert.match(summary("coreaudio_exclusive", "spdif-ac3"), /encoded.*exclusive/i);
  for (const detail of [summary("null", "spdif-truehd"), summary("alsa", "secret"), summary("alsa", "s16", null)]) {
    assert.doesNotMatch(detail ?? "", /decoded|encoded|receiver|secret/i);
  }
});
