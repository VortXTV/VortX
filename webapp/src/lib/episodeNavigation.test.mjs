import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";

registerHooks({ resolve(specifier, context, next) {
  if (/^\.\/[\w-]+$/.test(specifier) && context.parentURL) {
    return { url: new URL(specifier + ".ts", context.parentURL).href, shortCircuit: true };
  }
  return next(specifier, context);
} });

const { episodePage } = await import("./episodeNavigation.ts");
const row = (season, episode, metadata = {}) => ({ id: "key-" + season + "-" + episode, season, episode, ...metadata });
const view = (query = "", order = "episode", page = 0) => ({ query, order, page });

test("only eligible rows, exact episode addresses and permitted text enter an episode projection", () => {
  const masked = row(1, 14);
  for (const field of ["title", "name", "description", "overview", "thumbnail", "rating"]) {
    Object.defineProperty(masked, field, { get() { assert.fail("read concealed " + field); } });
  }
  const incomplete = row(undefined, 14);
  const visible = row(1, 114, { name: "ÉVASION", description: "Les îles grecques", rating: 8.3 });
  const other = row(2, 14, { title: "Réponse" });
  const source = Object.freeze([incomplete, masked, visible, other]);
  const filter = (text, order) => episodePage(source, 1, view(text, order), v => v !== masked).items;
  for (const query of ["S2E14", "s02e014", "2x14", "２Ｘ１４"]) assert.deepEqual(filter(query), [other]);
  for (const query of ["s0e14", "s2e1", "response", "key-1-14", "#0"]) assert.deepEqual(filter(query), []);
  for (const query of ["evasion", "EVA\u0301SIO", "iles grec"]) assert.deepEqual(filter(query), [visible]);
  assert.deepEqual(filter("14", "rating"), [masked, visible]);
  assert.equal(filter("#014")[0], masked);
  assert.deepEqual(filter("  ", "rating"), [visible, masked]);
  assert.deepEqual(filter("  "), [masked, visible]);
  assert.equal(episodePage([masked], 1, view(), () => false).canRate, false);
});

test("episode navigation bounds both range controls and results without mutating the supplied sequence", () => {
  const source = Object.freeze(Array.from({ length: 32001 }, (_, i) => Object.freeze(row(1, i+1))));
  for (const [order, start] of [["episode", 18001], ["descending", 14001]]) {
    const result = episodePage(source, 1, view("", order, 180), () => true);
    assert.equal(result.items.length, 100);
    assert.equal(result.items[0].episode, start);
    assert.ok(result.ranges.length < 25);
    assert.ok(result.ranges.some(r => r.page === 180));
    assert.ok(result.ranges.some(r => r.page === 320));
    assert.ok(result.ranges.some(r => r.page === 0));
  }
  const filtered = episodePage(source, 1, view("S1E32001", "episode", 200), () => true);
  assert.equal(filtered.items[0], source.at(-1));
  assert.deepEqual(filtered.ranges, []);
});

test("episode finder orders by explicit finishes or strict release time, with unknowns last and ties in natural order", () => {
  const videos = Object.freeze([
    row(1, 1, { released: "2024-03-01" }),
    row(1, 2, { released: "2024-02-30" }),
    row(1, 3, { released: "2024-03-01T00:30:00+01:00" }),
    row(1, 4), row(1, 5, { released: "2024-03-01" }),
  ]);
  const watched = new Set([videos[0].id, videos[2].id]);
  for (const ep of videos) for (const key of ["rating", "name", "title", "thumbnail", "overview"]) {
    Object.defineProperty(ep, key, { get() { assert.fail("read hidden " + key); } });
  }
  const project = (order, query) => episodePage(videos, 1, view(query, order), () => false, false, watched)
    .items.map(v => v.episode);
  assert.deepEqual(project("unwatched"), [2, 4, 5, 1, 3]);
  assert.deepEqual(project("oldest"), [3, 1, 5, 2, 4]);
  assert.deepEqual(project("newest"), [1, 5, 3, 2, 4]);
  assert.deepEqual(project("unwatched", "#1"), [1]);
  assert.deepEqual(project("episode"), [1, 2, 3, 4, 5]);
});

test("episode finder ranges are positions for reordered pages and a drawer anchor follows identity", () => {
  const videos = Array.from({ length: 245 }, (_, i) => row(i < 100 ? 1 : 2, i+1));
  const seen = new Set(videos.slice(0, 100).map(v => v.id));
  const projected = episodePage(videos, 1, view("", "unwatched"), () => false, true, seen, videos[90]);
  assert.equal(projected.page, 2);
  assert.equal(projected.items[projected.offset], videos[90]);
  assert.deepEqual(projected.ranges.map(r => r.label), ["1–100", "101–200", "201–245"]);
});

test("series shuffle cycles eligible exact rows without replacement, with a separate immediate-repeat guard", async () => {
  const { shuffleCandidates, shuffleBag } = await import("./episodeShuffle.ts");
  const rows = [
    row(0, 1), row(1, 0), row(1, 1), row(1, 2), row(1, 3),
    row(1, 4, { released: "2999-01-01" }), row(1, 5, { released: "2024-02-30" }),
    row(1, 6), row(2, 1), row(undefined, 1), row(2, undefined),
  ];
  const seen = new Set([rows[2].id]);
  const omit = v => v === rows[7];
  const pool = shuffleCandidates(rows, null, seen, omit);
  assert.deepEqual(pool, [rows[3], rows[4], rows[8]]);
  assert.deepEqual(shuffleCandidates(rows, 1, null, omit), [rows[2], rows[3], rows[4]]);
  assert.deepEqual(shuffleCandidates(rows, 2, seen, omit), [rows[8]]);
  const pick = shuffleBag(() => 0);
  assert.deepEqual([pick(pool, true), pick(pool, true), pick(pool, true)], pool);
  assert.equal(pick(pool, true), rows[3]);
  assert.equal(pick(pool, false), rows[4]);
  assert.equal(pick([rows[4]], false), rows[4]);
  assert.equal(pick([], true), undefined);
  assert.equal(shuffleBag(() => 0)(pool, true), rows[3], "a new visit has no saved pick state");
});

test("series shuffle treats contradictory provider aliases and malformed release flags as vetoes only", async () => {
  const { shuffleVetoes } = await import("./episodeShuffle.ts");
  const aliases = ["titleId", "titleID", "title_id", "episodeId", "episodeID", "episode_id", "partId", "partID", "part_id"];
  const conflicts = aliases.map(key => ({ [key]: "other" }));
  for (const value of ["false", "true", null, 0, 1, {}]) conflicts.push({ isReleased: value }, { is_released: value });
  for (const nested of [true, false]) {
    const rows = conflicts.map((fields, i) => row(1, i + 1, nested ? { behaviorHints: fields } : fields));
    const retained = row(1, 100);
    retained.behaviorHints = { titleID: "show", episode_id: retained.id, isReleased: true, isTrailer: false };
    retained.trailer = "Trailer preview";
    const blocked = shuffleVetoes("show", [...rows, retained]);
    assert.deepEqual([...blocked], rows.map(v => v.id));
  }
});
