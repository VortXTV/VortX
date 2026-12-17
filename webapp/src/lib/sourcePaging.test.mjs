import test from "node:test";
import assert from "node:assert/strict";
import { fileAlternatives, sourceRows, paginateSourceRows, firstPerAddon, SourcePage } from "./sourcePaging.ts";

const groups = ["a", "b", "c"].map(base => ({ base, addon: base,
  streams: Array.from({ length: 50 }, (_, i) => ({ url: `${base}${i}` })) }));
test("a large source pool renders 40 rows without changing group order or click indices", () => {
  const rows = sourceRows(groups);
  const page = paginateSourceRows(rows, 1);
  assert.equal(page.rows.length, 40);
  assert.deepEqual([page.pageCount, page.total, page.first, page.last], [4, 150, 41, 80]);
  assert.deepEqual(page.rows.slice(8, 12).map(r => [r.group.base, r.index, r.stream.url]),
    [["a", 48, "a48"], ["a", 49, "a49"], ["b", 0, "b0"], ["b", 1, "b1"]]);
  for (const row of page.rows) assert.equal(row.group.streams[row.index], row.stream);
});
test("off-page alternatives use the same file, route, limits and eligibility checks as local matches", () => {
  const exact = (i, fields = {}) => ({ name: "1080p", infoHash: "ab".repeat(20), fileIdx: 0,
    url: "https://media.invalid/" + i + ".mp4", ...fields });
  const rows = sourceRows([{ addon: "Studio", base: "A", streams: [
    exact(0), exact(1), exact(2), exact(3, { name: "4k" }), exact(4, { fileIdx: 1 }), exact(5, { drm: true }),
    exact(6, { url: "https://media.invalid/6.mp4?audio=2" }), exact(7), exact(1), exact(2), exact(8),
  ] }]);
  const [bundle] = fileAlternatives(rows.slice(0, 2), s => s !== rows[7].stream, rows.slice(0, -1));
  assert.equal(bundle.first, rows[0]);
  assert.deepEqual(bundle.alternatives, [rows[1]]);
  assert.deepEqual(bundle.otherPages, [rows[2]]);
  const [last] = fileAlternatives([rows[2]], () => true, rows.slice(0, 3));
  assert.deepEqual(last.otherPages, [rows[0], rows[1]]);
});

test("filtering retains indices and page bounds remain finite", () => {
  const rows = sourceRows(groups.filter(g => g.base === "b"));
  assert.equal(paginateSourceRows(rows, 0).rows[0].stream.url, "b0");
  assert.equal(paginateSourceRows(rows, 1).rows[0].index, 40);
  assert.equal(paginateSourceRows(rows, 999).page, 1);
  assert.equal(paginateSourceRows(rows, -1).page, 0);
  assert.equal(paginateSourceRows(rows, NaN, NaN).page, 0);
  assert.equal(paginateSourceRows(rows, Infinity, Infinity).rows.length, 40);
  assert.equal(paginateSourceRows(rows, 0, 0).rows.length, 1);
  assert.deepEqual(paginateSourceRows([], 100).rows, []);
});

test("late installations do not inherit somebody else's expansion, even when names and bases match", () => {
  const shared = i => ({ addon: "Same", base: "same", streams: Array.from({ length: 112 }, (_, n) => ({ name: i + n })) });
  const first = shared(1), other = shared(2), earlier = shared(3);
  const page = new SourcePage();
  function draw(installs) {
    const visible = installs.map(g => ({ ...g, streams: [...g.streams] }));
    const ordered = sourceRows(visible);
    return page.expand(visible, installs, [ordered, []], firstPerAddon(ordered, 3));
  }
  const before = draw([first, other]);
  before.controls.get(before.rows[3]).more();
  const after = draw([earlier, first, other]);
  assert.deepEqual([earlier, first, other].map(g => after.rows.filter(r => g.streams.includes(r.stream)).length), [3, 3, 43]);
  const next = draw([earlier, first]);
  assert.equal(next.rows.length, 6);
});

test("large pools keep every route reachable without rendering an unbounded list", () => {
  const one = { base: "A", addon: "Studio", streams: Array.from({ length: 2048 }, (_, index) => ({ index })) };
  const ordered = sourceRows([one]);
  const page = new SourcePage();
  const seen = new Set();
  let previous;
  for (let clicks = 0; clicks < 60; clicks++) {
    const view = page.expand([one], [one], [ordered, []], ordered.slice(0, 40));
    assert.ok(view.rows.length <= 160);
    assert.equal(new Set(view.rows).size, view.rows.length);
    for (const row of view.rows) {
      assert.equal(row.group.streams[row.index], row.stream);
      seen.add(row.stream);
    }
    const target = view.controls.get(view.rows[0]);
    previous = target.earlier;
    if (!target.more) break;
    target.more();
  }
  assert.equal(seen.size, 2048);
  assert.ok(previous);
  const back = previous();
  assert.ok(page.expand([one], [one], [ordered, []], ordered.slice(0, 40)).rows.includes(back));

  const many = Array.from({ length: 40 }, () => ({ ...one, streams: one.streams.slice(0, 1000) }));
  const all = sourceRows(many);
  const top = firstPerAddon(all, 1);
  const view = page.expand(many, many, [all, []], top);
  for (const row of top) view.controls.get(row).more();
  assert.equal(page.expand(many, many, [all, []], top).rows.length, 160);
});
