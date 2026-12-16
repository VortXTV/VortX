import test from "node:test";
import assert from "node:assert/strict";
import { normaliseSkipSegments, skipLabel, fetchSkipSegments, skipKey } from "./skip.ts";

const live = {
  intro: { start_ms: 448000, end_ms: 461000 },
  outro: { start_ms: 3630000, end_ms: 3699000 },
  recap: { start_ms: 0, end_ms: 59000 },
};
test("live worker object-map and milliseconds survive normalisation", () => {
  assert.deepEqual(normaliseSkipSegments(live), [
    { kind: "recap", start: 0, end: 59 },
    { kind: "intro", start: 448, end: 461 },
    { kind: "credits", start: 3630, end: 3699 },
  ]);
});
test("provider aliases retain all four kinds without guessing unknowns", () => {
  const labels = ["op", "ed", "previously", "next episode", "opening", "credits", "unknown", "post_credit"];
  assert.deepEqual(normaliseSkipSegments(labels.map((type, i) => ({ type, start: i + 1, end: i + 2 }))).map(s => s.kind),
    ["intro", "credits", "recap", "preview", "intro", "credits"]);
  assert.deepEqual(["intro", "recap", "credits", "preview"].map(skipLabel),
    ["Skip Intro", "Skip Recap", "Skip Credits", "Skip Preview"]);
});
test("malformed neighbours, unknown types and nonfinite spans are rejected individually", () => {
  assert.deepEqual(normaliseSkipSegments([
    null, 8, [], { type: 1, start: 0, end: 1 }, { type: "intro", start: -1, end: 2 },
    { type: "intro", start: NaN, end: 2 }, { type: "credits", start: 1, end: Infinity },
    { type: "recap", start: 3, end: 2 }, { type: "intro", start: 0, end: 1 },
  ]), [{ kind: "intro", start: 0, end: 1 }]);
  for (const value of [undefined, null, 9, "invalid"]) assert.deepEqual(normaliseSkipSegments(value), []);
});
test("actual fetch accepts the live schema and remains fail soft", async () => {
  const original = globalThis.fetch;
  try {
    globalThis.fetch = async (url, options) => {
      assert.equal(url, "https://skip.vortx.tv/skip?key=imdb%3Att0944947%3A1%3A1");
      assert.ok(options.signal);
      return { ok: true, json: async () => ({ segments: live }) };
    };
    assert.equal((await fetchSkipSegments("tt0944947", 1, 1)).candidates.length, 3);
    globalThis.fetch = async () => { throw new Error("offline"); };
    assert.deepEqual(await fetchSkipSegments("tt0944947"), { candidates: [], stories: [] });
    assert.deepEqual(await fetchSkipSegments("kitsu:42"), { candidates: [], stories: [] });
  } finally { globalThis.fetch = original; }
});

test("provider order cannot lose disjoint observed opening boundaries", () => {
  const chain = [10, 18, 26].map(start => ({ type: "intro", start, end: start + 10 }));
  for (const order of ["012", "021", "102", "120", "201", "210"]) {
    assert.deepEqual(normaliseSkipSegments([...order].map(i => chain[i])).map(s => s.start), [10, 26]);
  }
});

test("a story protects against broad credits and overlapping previews", () => {
  const rows = [{ type: "credits", start: 68, end: 100 }, { type: "post_credit", start: 78.125, end: 83 },
    { type: "outro", start: 83, end: 95 }, { type: "post_credit", start: 94, end: null },
    { type: "preview", start: 96, end: 99 }];
  for (const input of [rows, [...rows].reverse()]) {
    assert.deepEqual(normaliseSkipSegments(input), [{ kind: "credits", start: 68, end: 78.125 },
      { kind: "credits", start: 83, end: 94 }]);
  }
});

test("invalid or foreign episode coordinates do not become movie lookups", () => {
  assert.equal(skipKey("tt0944947:1:1", 1, 2), null);
  assert.equal(skipKey("tt0944947:1:1"), null);
  assert.equal(skipKey("tt0944947", undefined, 2), null);
  assert.equal(skipKey("tt0944947", 0, 2), "imdb:tt0944947:0:2");
});

test("an open credits marker uses the current duration and never swallows the stinger", async () => {
  const { normaliseSkipTimeline, mountedSkipTimeline } = await import("./skip.ts");
  const timing = normaliseSkipTimeline({
    outro: { start_ms: 74000, end_ms: null }, post_credit: { start_ms: 91000, end_ms: null },
  });
  assert.deepEqual(mountedSkipTimeline(timing).segments, []);
  assert.deepEqual(mountedSkipTimeline(timing, { duration: 100 }).segments,
    [{ kind: "credits", start: 74, end: 91, manualOnly: true }]);
});

test("split chapter recap and opening veto an intro estimate inside later dialogue", async () => {
  const { normaliseSkipTimeline, mountedSkipTimeline } = await import("./skip.ts");
  const cues = [
    { text: "Recap", startTime: 0, endTime: 40 },
    { text: "Opening", startTime: 40, endTime: 120 },
    { text: "Opening theme", startTime: 310, endTime: 345 },
  ];
  const provider = normaliseSkipTimeline({ intro: { start_ms: 180000, end_ms: 260000 } });
  for (const ordered of [cues, [...cues].reverse()]) {
    const plan = mountedSkipTimeline(provider, {
      duration: 1400, textTracks: [{ kind: "chapters", mode: "hidden", cues: ordered }],
    });
    assert.deepEqual(plan.segments.map(s => [s.kind, s.start, s.end]), [
      ["recap", 0, 40], ["intro", 40, 120], ["intro", 310, 345],
    ]);
  }
});

test("a known scene ends at the mounted runtime and an open one waits for real EOF", async () => {
  const { normaliseSkipTimeline, mountedSkipTimeline } = await import("./skip.ts");
  for (const [end_ms, expected] of [[101000, 100], [null, Infinity]]) {
    const timing = normaliseSkipTimeline({ post_credit: { start_ms: 94000, end_ms } });
    assert.equal(mountedSkipTimeline(timing, { duration: 100 }).protectedUntil, expected);
  }
});

test("only exact mounted story titles accept one index from 1 to 99", async () => {
  const { normaliseSkipTimeline, mountedSkipTimeline } = await import("./skip.ts");
  const plan = text => mountedSkipTimeline(normaliseSkipTimeline({}), {
    duration: 100, textTracks: [{ kind: "chapters", mode: "hidden", cues: [{ text, startTime: 85, endTime: 100 }] }],
  });
  for (const label of ["Mid-Credit", "Mid-Credit 2", "Post-Credits Scene 1", "Stinger 99", "彩蛋 9"]) {
    assert.equal(plan(label).protectedUntil, 100, label);
    assert.deepEqual(normaliseSkipTimeline([{ type: label, start: 85, end: 100 }]).stories, [], label);
  }
  for (const label of ["Stinger 0", "Stinger 01", "Stinger 100", "Stinger1", "Stinger 4 2",
    "Post credits scene of the year", "Ending 2", "Preview 3", "Intro 1", "Main 99"]) {
    assert.deepEqual(plan(label), { segments: [], protectedUntil: 0 }, label);
  }
});

test("malformed post-credit evidence keeps valid buttons and blocks automatic credits", async () => {
  const { normaliseSkipTimeline, mountedSkipTimeline } = await import("./skip.ts");
  const video = { duration: 110, textTracks: [{ kind: "chapters", mode: "hidden",
    cues: [{ text: "Credits", startTime: 75, endTime: 100 }] }] };
  for (const story of [{ start_ms: -1, end_ms: 96000 }, { start_ms: "bad", end_ms: 96000 },
    { start_ms: 95000, end_ms: 85000 }, "damaged"]) {
    const marked = normaliseSkipTimeline({ intro: { start_ms: 0, end_ms: 10000 }, post_credit: story });
    const plan = mountedSkipTimeline(marked, video);
    assert.deepEqual(plan.segments.map(s => s.end), [10, 100]);
    assert.equal(plan.segments.at(-1).manualOnly, true);
    assert.equal(plan.protectedUntil, Infinity);
  }
  const other = normaliseSkipTimeline({ post_credit: { start_ms: -1, end_ms: 96000, match: "out-of-range" } });
  assert.equal(mountedSkipTimeline(other, video).protectedUntil, 0);
});
