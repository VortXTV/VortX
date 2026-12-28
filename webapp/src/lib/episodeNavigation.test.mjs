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
