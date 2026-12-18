import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { existsSync, readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

// The shared source search vectors run against the real web matcher and ranker facts. The Apple and Android
// runners read the same file (test/fixtures/source-search-v1.json), so a search finds the same rows everywhere.
registerHooks({ resolve(specifier, context, next) {
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
    const url = new URL(specifier + ".ts", context.parentURL);
    if (existsSync(fileURLToPath(url))) return { url: url.href, shortCircuit: true };
  }
  return next(specifier, context);
} });
const search = await import("./sourceSearch.ts");
const fixture = JSON.parse(readFileSync(new URL("../../../test/fixtures/source-search-v1.json", import.meta.url), "utf8"));
const rows = fixture.rows.filter((row) => row.platforms.includes("web"));
const ids = new Set(rows.map((row) => row.id));
const documents = rows.map((row) => search.sourceSearchDocument(row.addon, row.stream));

test("the help explains this query's exact alternatives and word prefixes", () => {
  const describe = text => search.sourceSearchExplanation(search.sourceSearchQuery(text));
  assert.equal(describe("  --- "), "");
  assert.equal(describe("Dölby Vision 2160p Kes kes"), "(dv or dovi or dolbyvision) and (4k or 2160 or 2160p) and kes…");
  assert.equal(describe("HDR10"), "(hdr10 or hdr10plus)");
  assert.equal(describe("hdr10+"), "hdr10plus…");
  assert.equal(describe("a b c d e"), "a… and b… and c… +2");
  assert.equal(describe("a".repeat(200)), "a".repeat(24) + "…");
});

test("the shared vectors are the version this runner reads", () => {
  assert.equal(fixture.schemaVersion, 1);
  assert.equal(rows.length, 14);
  assert.ok(!rows.some((row) => row.stream.vortxProvider), "the web has no media server rows");
  assert.ok(fixture.sorts.every((sort) => !sort.platforms.includes("web")), "the web list has no sort yet");
});

test("every query reads the same terms and finds the same rows", () => {
  const bad = [];
  for (const vector of fixture.queries) {
    const query = search.sourceSearchQuery(vector.query);
    const want = vector.expect.filter((id) => ids.has(id));
    const got = rows.filter((_, index) => !search.isSourceSearchActive(query) || search.matchesSourceSearch(query, documents[index]))
      .map((row) => row.id);
    if (JSON.stringify(query.terms) !== JSON.stringify(vector.terms)) bad.push(`'${vector.query}' terms: got ${JSON.stringify(query.terms)} want ${JSON.stringify(vector.terms)}`);
    if (search.isSourceSearchActive(query) !== vector.terms.length > 0) bad.push(`'${vector.query}' isActive`);
    if (query.text !== vector.query) bad.push(`'${vector.query}' text`);
    if (JSON.stringify(got) !== JSON.stringify(want)) bad.push(`'${vector.query}' rows: got ${JSON.stringify(got)} want ${JSON.stringify(want)}`);
  }
  assert.equal(bad.length, 0, `${bad.length} mismatches over ${fixture.queries.length} queries:\n${bad.join("\n")}`);
});

test("plain links have no inferred cache keyword and add-on text stays searchable", () => {
  const query = search.sourceSearchQuery("cached");
  assert.ok(search.matchesSourceSearch(query, search.sourceSearchDocument("Harbor", {
    title: "Cached", description: "English", url: "https://media.invalid/file" })));
  for (const [name, expected] of [["1080p", false], ["1080p Cached", true]]) {
    const document = search.sourceSearchDocument("Harbor", { name, url: "https://media.invalid/file" });
    assert.equal(search.matchesSourceSearch(query, document), expected);
  }
});

test("a long query and a long release text are read only up to their limits", () => {
  const long = "kestrel ".repeat(64);
  assert.equal(search.sourceSearchQuery(long).text, long);
  assert.deepEqual(search.sourceSearchQuery(long).terms, ["kestrel"]);
  const tail = search.sourceSearchWords(["a".repeat(search.SOURCE_SEARCH_TEXT_LIMIT), "osprey"]);
  assert.ok(!tail.words.includes(" osprey "), "text past the limit is not searched");
});

test("blank and punctuation queries are no search", () => {
  assert.equal(search.isSourceSearchActive(search.EMPTY_SOURCE_SEARCH), false);
  assert.equal(search.isSourceSearchActive(search.sourceSearchQuery("  + - . ")), false);
});
