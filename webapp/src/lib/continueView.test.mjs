import test from "node:test";
import assert from "node:assert/strict";
import "./auth-adoption.fixtures.mjs";

const now = Date.parse("2026-03-29T01:15:00Z");
const day = 86400000;
const movie = (id, left, updatedAt = now) => ({ id, name: id, type: "movie", resumeId: id,
  position: 10.001, duration: left + 10.001, updatedAt });
const series = id => ({ ...movie(id, 75), type: "series", resumeId: id + ":1:2" });
const history = { entries: [], skipped: 0, retired: new Map() };
const none = () => new Set();
const ids = rows => rows.map(row => row.id);
const dates = ["2026-03-27", "2026-03-28", "2026-03-29T02:00:00+01:00", "2026-03-30"];
const videos = (id, when = dates) => when.map((released, i) =>
  ({ id: id + ":1:" + (i + 1), season: 1, episode: i + 1, released }));

test("Finish within uses the exact played duration at millisecond boundaries, with Unknown kept separate", async () => {
  const { continueRows } = await import("./continueView.ts");
  for (const mode of ["30", "60", "120"]) {
    const limit = Number(mode) * 60;
    const rows = [movie("long", limit + 0.001), movie("fits", limit), movie("short", limit - 0.001),
      movie("missing", NaN), { ...movie("undated", 1), duration: 0, runtime: "30 min" },
      { ...movie("zero", 1), position: 0 }, { ...series("show"), resumeId: "other:1:2" },
      { ...movie("done", 1), position: 96, duration: 100 }, { ...movie("station", 30), live: true }];
    const view = continueRows(rows, { mode }, history, none, now);
    assert.deepEqual(ids(view.rows), ["fits", "short"]);
    assert.deepEqual(ids(view.unknown), ["missing", "undated", "zero", "show", "done", "station"]);
    assert.equal(view.facts.get(rows[1]).minutes, +mode);
    assert.equal(view.facts.get(rows[0]).minutes, +mode + 1);
    assert.deepEqual(continueRows(rows, undefined, history, none, now).rows, rows);
  }
});

test("long idle uses elapsed days across DST and never assigns a missing or future activity date", async () => {
  const { continueRows } = await import("./continueView.ts");
  const rows = [movie("old", 50, now - 30 * day), movie("recent", 50, now - 30 * day + 1),
    movie("future", 50, now + day), movie("none", 50, 0), movie("broken", 50, NaN)];
  const view = continueRows(rows, { mode: "idle" }, history, none, now);
  assert.deepEqual(ids(view.rows), ["old"]);
  assert.deepEqual(ids(view.unknown), ["future", "none", "broken"]);
  assert.equal(view.wake, now + 1);
});

test("native timing requires an exact active winner, not a context or an approximate position", async () => {
  const { continueRows } = await import("./continueView.ts");
  const row = { ...series("tt1"), nativeAccepted: true };
  const winner = { type: "series", metaId: row.id, videoId: row.resumeId, watched: false,
    at: now / 1000, durationMs: 85001, offsetMs: 10001 };
  for (const patch of [{ videoId: "tt1:1:3" }, { offsetMs: 10000 }, { durationMs: 1 }, { watched: true }, { at: 1 }]) {
    assert.deepEqual(continueRows([row], { mode: "30" }, { ...history, entries: [{ ...winner, ...patch }] }, none, now).rows, []);
  }
  assert.deepEqual(continueRows([row], { mode: "30" }, { ...history, entries: [winner] }, none, now).rows, [row]);
  assert.deepEqual(continueRows([row], { mode: "30" }, null, none, now).unknown, [row]);
});

test("latest aired is stable, uses an exact inventory and counts all aired unwatched episodes including a rewatch", async () => {
  const { continueRows, rememberContinueEpisodes } = await import("./continueView.ts");
  let allowed = true;
  const rows = [movie("m", 100), series("a"), series("b"), series("c"), series("d")];
  for (const id of ["a", "b", "c"]) {
    const list = videos(id, id === "a" ? dates.slice(0, 2) : dates);
    rememberContinueEpisodes(id, list, list, new Set(), () => allowed);
  }
  const source = { ...history, entries: [
    { type: "series", metaId: "b", videoId: "b:1:1", watched: true, at: 101 },
    { type: "series", metaId: "b", videoId: "b:1:2", watched: true, at: 102 },
    { type: "series", metaId: "c", videoId: "c:1:1", watched: true, at: 103 },
  ], retired: new Map([["c:1:1", 104]]) };
  const completed = id => new Set(id === "a" ? [] : [id + ":1:3"]);
  const view = continueRows(rows, { latest: true }, source, completed, now);
  assert.deepEqual(ids(view.rows), ["b", "c", "a", "m", "d"]);
  assert.deepEqual(ids(rows), ["m", "a", "b", "c", "d"]);
  const b = view.facts.get(rows[2]);
  assert.equal(b.remaining, 1);
  assert.equal(b.lastAir, Date.parse("2026-03-29T01:00:00Z"));
  assert.equal(b.nextAir, Date.parse("2026-03-30T00:00:00Z"));
  assert.equal(view.facts.get(rows[3]).remaining, 2);
  assert.equal(view.facts.get(rows[4]).remaining, undefined);
  assert.equal(continueRows(rows, {}, { ...source, skipped: 1 }, completed, now).facts.get(rows[2]).remaining, undefined);
  const aired = continueRows(rows, {}, source, completed, b.nextAir).facts.get(rows[2]);
  assert.equal(aired.remaining, 2);
  assert.equal(aired.nextAir, undefined);
  allowed = false;
  assert.deepEqual(continueRows(rows, { latest: true }, source, completed, now).rows, rows);
  allowed = true;
  assert.equal(continueRows(rows, {}, source, completed, now).facts.get(rows[2]).remaining, undefined);
});

test("missing, contradictory or withdrawn inventories stay unknown and never synthesize season lengths", async () => {
  const { continueRows, rememberContinueEpisodes } = await import("./continueView.ts");
  const row = series("bad"), list = videos(row.id);
  const read = () => continueRows([row], {}, history, none, now).facts.get(row);
  for (const bad of [list.slice(1), [list[0], list[2]], [...list, list[0]], list.slice(0, 1),
    videos("other"), videos("bad", ["2026-02-31", "2026-03-01"]),
    videos("bad", ["2026-01-01", "2026-03-01T01:30:00"]), videos("bad", ["", "2026-01-01"]),
    [list[0], { ...list[1], season: 2 }], [list[0], { ...list[1], live: true }]]) {
    rememberContinueEpisodes(row.id, bad, bad, new Set(), () => true);
    assert.equal(read().remaining, undefined);
    assert.equal(read().lastAir, undefined);
    assert.equal(read().nextAir, undefined);
  }
  rememberContinueEpisodes(row.id, list, list, new Set(), () => true);
  assert.equal(read().remaining, 3);
  rememberContinueEpisodes(row.id, list, [], new Set(), () => true);
  assert.equal(read().remaining, undefined);
  rememberContinueEpisodes(row.id, list, list, new Set([list[2].id]), () => true);
  assert.equal(read().remaining, undefined);
});

test("10k entries preserve folded order, visit history once and only inspect exact available listings", async () => {
  const { continueRows, rememberContinueEpisodes } = await import("./continueView.ts");
  const rows = Array.from({ length: 10_000 }, (_, i) => series("many" + i));
  const list = videos(rows[333].id);
  rememberContinueEpisodes(rows[333].id, list, list, new Set(), () => true);
  let scans = 0, lookups = 0;
  const entries = { *[Symbol.iterator]() { scans++; for (const row of rows) yield {
    type: row.type, metaId: row.id, videoId: row.id + ":1:1", at: 100, watched: true,
  }; } };
  const view = continueRows(rows, {}, { ...history, entries }, () => { lookups++; return new Set(); }, now);
  assert.deepEqual(view.rows, rows);
  assert.equal(view.facts.get(rows[333]).remaining, 2);
  assert.equal(scans, 1);
  assert.equal(lookups, 1);
});

test("an open long-idle row refreshes its elapsed-day labels at the next day boundary", async () => {
  const { continueRows } = await import("./continueView.ts");
  const row = movie("older", 50, now - 50 * day + 250);
  const view = continueRows([row], { mode: "idle" }, history, none, now);
  assert.equal(view.facts.get(row).idleDays, 49);
  assert.equal(view.wake, now + 250);
  assert.equal(continueRows([row], { mode: "idle" }, history, none, view.wake).facts.get(row).idleDays, 50);
});

test("the provider projection cannot erase live, release, identity or availability vetoes", async () => {
  const { continueRows, rememberContinueEpisodes } = await import("./continueView.ts");
  const { seriesEpisodes } = await import("./series.ts");
  const row = series("tt72");
  const read = () => continueRows([row], {}, history, none, now).facts.get(row);
  for (const flag of [
    { live: true }, { scheduled: true }, { isReleased: false }, { is_released: 0 }, { isReleased: "false" },
    { isSpecial: true }, { is_trailer: true }, { available: false }, { isAvailable: false }, { withdrawn: true },
    { series_id: "tt12" }, { seriesID: "tt12" }, { parentId: "tt12" }, { meta_id: "tt12" },
    { video_id: "another" }, { episodeID: "another" }, { partNumber: 2 }, { isPart: true },
  ]) {
    for (const patch of [flag, { behaviorHints: flag }]) {
      const raw = videos(row.id);
      Object.assign(raw[2], patch);
      const live = new WeakSet();
      const listed = seriesEpisodes(row.id, raw, "original", live);
      assert.equal(listed.length, raw.length);
      rememberContinueEpisodes(row.id, raw, listed, new Set(), () => true);
      const info = read();
      assert.equal(info.remaining, undefined, JSON.stringify(patch));
      assert.equal(info.lastAir, undefined, JSON.stringify(patch));
      assert.equal(info.nextAir, undefined, JSON.stringify(patch));
    }
  }
  const raw = videos(row.id);
  Object.assign(raw[2], { behaviorHints: { series_id: row.id, videoId: raw[2].id, isReleased: true } });
  const listed = seriesEpisodes(row.id, raw, "original");
  rememberContinueEpisodes(row.id, raw, listed, new Set(), () => true);
  assert.equal(read().remaining, 3);
  rememberContinueEpisodes(row.id, raw, listed, new Set(), () => true, new WeakSet([listed[2]]));
  assert.equal(read().remaining, undefined, "a live marker on the projected row is independently binding");
  rememberContinueEpisodes(row.id, raw, [...listed].reverse(), new Set(), () => true);
  assert.equal(read().remaining, undefined, "matching lengths do not grant a different projection");
});

test("an accepted but missing episode contradicts a contiguous listing until retired", async () => {
  const { continueRows, rememberContinueEpisodes } = await import("./continueView.ts");
  const row = series("tt83"), list = videos(row.id).slice(0, 2);
  rememberContinueEpisodes(row.id, list, list, new Set(), () => true);
  const play = { type: "series", metaId: row.id, videoId: row.id + ":1:3", at: 126, watched: true };
  const read = (entry, retired = new Map()) => continueRows([row], {}, { ...history, entries: [entry], retired }, none, now).facts.get(row);
  assert.equal(read(play).remaining, undefined);
  assert.equal(read({ ...play, watched: false }).remaining, undefined);
  assert.equal(read(play, new Map([[play.videoId, 125]])).remaining, undefined);
  assert.equal(read(play, new Map([[play.videoId, 126]])).remaining, 2);
  assert.equal(read({ ...play, metaId: "tt99" }).remaining, 2);
  assert.equal(continueRows([row], {}, history, () => new Set([play.videoId]), now).facts.get(row).remaining, undefined);
});
