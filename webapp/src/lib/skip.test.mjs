import test from "node:test";
import assert from "node:assert/strict";
import { Storage, deferred } from "./auth-adoption.fixtures.mjs";

globalThis.localStorage = new Storage();
globalThis.window = new EventTarget();
globalThis.document = { documentElement: { dataset: {}, style: { setProperty() {}, removeProperty() {} } } };
const { normaliseSkipSegments, skipLabel, fetchSkipSegments, skipKey, mountedSkipTimeline } = await import("./skip.ts");
const { getSettings, updateSettings, canonicalizeSettings } = await import("./settings.ts");

function delayedJson(promise) {
  return new Response(new ReadableStream({
    async start(stream) {
      const data = await promise;
      if (!stream.desiredSize) return; // A withdrawn permission may already have cancelled this body.
      stream.enqueue(new TextEncoder().encode(JSON.stringify(data)));
      stream.close();
    },
  }));
}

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
test("without a current viewer and an explicit local opt-in no lookup starts and file chapters still work", async t => {
  const original = globalThis.fetch;
  let calls = 0;
  globalThis.fetch = async () => { calls++; return Response.json({ segments: live }); };
  t.after(() => { globalThis.fetch = original; updateSettings({ onlineSkipSuggestions: false }); });
  assert.equal(getSettings().onlineSkipSuggestions, false);
  for (const value of [undefined, "true", 1, null]) {
    assert.equal(canonicalizeSettings({ ...getSettings(), onlineSkipSuggestions: value }).onlineSkipSuggestions, false);
  }
  const empty = await fetchSkipSegments("tt0944947", 1, 1, () => true);
  updateSettings({ onlineSkipSuggestions: true });
  await fetchSkipSegments("tt0944947", 1, 1, () => false);
  await fetchSkipSegments("tt0944947");
  assert.equal(calls, 0);
  const local = mountedSkipTimeline(empty, { duration: 1800, textTracks: [
    { kind: "chapters", mode: "hidden", cues: [{ text: "Intro", startTime: 5, endTime: 37 }] },
  ] });
  assert.deepEqual(local.segments, [{ kind: "intro", start: 5, end: 37, manualOnly: false }]);
});

test("withdrawal aborts an in-flight lookup and a later opt-in cannot revive a stale reply", async t => {
  const original = globalThis.fetch;
  t.after(() => { globalThis.fetch = original; updateSettings({ onlineSkipSuggestions: false }); });
  updateSettings({ onlineSkipSuggestions: true });
  for (const change of ["owner", "permission"]) {
    const pending = deferred();
    let current = true, signal;
    globalThis.fetch = async (_, options) => {
      signal = options.signal;
      assert.equal(options.credentials, "omit");
      assert.equal(options.redirect, "error");
      assert.equal(options.referrerPolicy, "no-referrer");
      return delayedJson(pending.promise);
    };
    const read = fetchSkipSegments("tt0944947", 1, 1, () => current);
    await Promise.resolve();
    if (change === "owner") current = false;
    else {
      updateSettings({ onlineSkipSuggestions: false });
      assert.equal(signal.aborted, true);
      updateSettings({ onlineSkipSuggestions: true });
    }
    pending.resolve({ segments: live });
    assert.deepEqual(await read, { candidates: [], stories: [] });
  }
});

test("actual fetch accepts the live schema and remains fail soft", async () => {
  updateSettings({ onlineSkipSuggestions: true });
  const original = globalThis.fetch;
  try {
    globalThis.fetch = async (url, options) => {
      assert.equal(url, "https://skip.vortx.tv/skip?key=imdb%3Att0944947%3A1%3A1");
      assert.ok(options.signal);
      return Response.json({ segments: live });
    };
    assert.equal((await fetchSkipSegments("tt0944947", 1, 1, () => true)).candidates.length, 3);
    globalThis.fetch = async () => Response.json({ segments: live }, { headers: { "content-length": "99999999" } });
    assert.deepEqual(await fetchSkipSegments("tt0944947", 1, 1, () => true), { candidates: [], stories: [] });
    globalThis.fetch = async () => { throw new Error("offline"); };
    assert.deepEqual(await fetchSkipSegments("tt0944947", undefined, undefined, () => true), { candidates: [], stories: [] });
    assert.deepEqual(await fetchSkipSegments("kitsu:42", undefined, undefined, () => true), { candidates: [], stories: [] });
  } finally { globalThis.fetch = original; updateSettings({ onlineSkipSuggestions: false }); }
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

const permissionKey = "vortx.web.settings.v1";
const permissionFields = ["onlineSkipSuggestions", "trailerAutoplayAllowed", "trailerAutoplaySound"];

test("other-tab withdrawal aborts an outstanding lookup, even across a quick re-enable", async t => {
  const original = globalThis.fetch;
  t.after(() => { globalThis.fetch = original; updateSettings({ onlineSkipSuggestions: false }); });
  updateSettings({ onlineSkipSuggestions: true });
  const pending = deferred();
  let signal;
  globalThis.fetch = async (_, options) => {
    signal = options.signal;
    return delayedJson(pending.promise);
  };
  const request = fetchSkipSegments("tt0944947", 1, 1, () => true);
  await Promise.resolve();
  const revoked = JSON.stringify({ ...getSettings(), onlineSkipSuggestions: false });
  // Events may still be queued after the other tab has switched the preference back on.
  window.dispatchEvent(Object.assign(new Event("storage"), { storageArea: localStorage, key: permissionKey, newValue: revoked }));
  pending.resolve({ segments: live });
  assert.deepEqual(await request, { candidates: [], stories: [] });
  assert.equal(signal.aborted, true);
});

test("permission checks and unrelated writes see a withdrawal before its storage event", async t => {
  const original = globalThis.fetch;
  t.after(() => { globalThis.fetch = original; });
  const all = value => Object.fromEntries(permissionFields.map(key => [key, value]));
  let calls = 0;
  globalThis.fetch = async () => { calls++; return Response.json({ segments: live }); };
  updateSettings(all(true));
  localStorage.setItem(permissionKey, JSON.stringify(all(false)));
  await fetchSkipSegments("tt0944947", 1, 1, () => true);
  assert.equal(calls, 0);
  updateSettings(all(true));
  localStorage.setItem(permissionKey, JSON.stringify(all(false)));
  updateSettings({ skipStep: 15 });
  const persisted = JSON.parse(localStorage.getItem(permissionKey));
  for (const key of permissionFields) assert.equal(persisted[key], false, key);
  assert.equal(persisted.skipStep, 15);
});

test("other-tab removal, clear and malformed browser settings fail closed and notify without writing", async t => {
  const { onBrowserPermissionsChange } = await import("./settings.ts");
  const seen = [];
  t.after(onBrowserPermissionsChange(next => seen.push(next)));
  for (const [key, newValue] of [[permissionKey, null], [null, null], [permissionKey, "bad JSON"]]) {
    updateSettings({ onlineSkipSuggestions: true, trailerAutoplaySound: true, trailerAutoplayAllowed: true, skipStep: 15 });
    if (newValue === null) localStorage.removeItem(permissionKey);
    else localStorage.setItem(permissionKey, newValue);
    const writes = localStorage.writes.length;
    seen.length = 0;
    window.dispatchEvent(Object.assign(new Event("storage"), { storageArea: localStorage, key, newValue }));
    assert.equal(seen.length, 1);
    for (const field of permissionFields) assert.equal(seen[0][field], false, field);
    assert.equal(getSettings().skipStep, 15);
    assert.equal(localStorage.writes.length, writes);
  }
});
