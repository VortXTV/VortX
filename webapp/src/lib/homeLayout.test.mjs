import test from "node:test";
import assert from "node:assert/strict";
import { Storage } from "./auth-adoption.fixtures.mjs";

globalThis.localStorage = new Storage();
const { isBingeCat, importXperience, readLayout } = await import("./homeLayout.ts");
const { catalogKey } = await import("./homeChoices.ts");

const row = { addon: { manifest: { id: "catalogues" }, transportUrl: "https://example.invalid/opaque/manifest.json" },
  def: { type: "movie", id: "recent" } };
const source = { addonId: "catalogues", type: "movie", catalogId: "recent" };
const folder = { id: "weekend", title: "Weekend", catalogSources: [source] };
const collection = { id: "personal", title: "Personal", folders: [folder] };
const parse = (c, refs = [row]) => importXperience(JSON.stringify([c]), refs);

test("BingeCat only recognises an exact HTTPS Stremio endpoint, including configured bases", () => {
  for (const value of ["https://bingecat.com/stremio/test/manifest.json", "https://bingecat.com/stremio/test",
    "https://BINGECAT.com:443/stremio/test/"]) assert.equal(isBingeCat(value), true);
  for (const value of ["https://evil.invalid/stremio/bingecat.com/manifest.json", "https://bingecat.com.evil.invalid/stremio/a",
    "https://bingecat.com:444/stremio/a", "https://user@bingecat.com/stremio/a", "http://bingecat.com/stremio/a",
    "https://bingecat.com/stremio/", "https://bingecat.com/stremio/configure", "https://bingecat.com/test/manifest.json",
    "https://bingecat.com/stremio/../test", "bad"]) assert.equal(isBingeCat(value), false, value);
});

test("Xperience maps only unique installed sources, carries pinning and ignores private fields and external artwork", () => {
  const preview = parse({ ...collection, pinToTop: true, folders: [{ ...folder, coverImageUrl: "https://art.invalid/secret",
    sources: [source, { ...source, catalogId: "missing" }, { ...source, genre: "Horror" }, { provider: "external" }] }] });
  assert.equal(preview.groups.length, 1);
  assert.deepEqual(preview.groups[0].rows, [catalogKey(row)]);
  assert.equal(preview.groups[0].pin, true);
  assert.equal(preview.skipped, 3);
  assert.doesNotMatch(JSON.stringify(preview), /secret|opaque|example\.invalid|catalogues/);
  assert.deepEqual(parse(collection).groups[0].rows, [catalogKey(row)]);
  assert.throws(() => parse(collection, [row, row]));
  assert.throws(() => parse(collection, []));
});

test("Xperience rejects empty, oversize, invalid, duplicate, unsafe and unsupported imports", () => {
  for (const text of ["", "{}", "[]", "{", JSON.stringify([collection, collection]),
    JSON.stringify([collection]).replace('"id":"personal"', '"id":"x","id":"personal"'),
    JSON.stringify({ exportType: "xperienceProfile", exportVersion: 2, name: "Test", config: { collections: [collection] } }),
    " ".repeat(524289) + JSON.stringify([collection]), "[".repeat(40) + "]".repeat(40)]) {
    assert.throws(() => importXperience(text, [row]));
  }
  for (const invalid of [{ ...folder, title: "https://example.invalid/token" }, { ...folder, title: " " },
    { ...folder, title: "api_key=123" }, { ...folder, sources: {} }, { ...folder, sources: [source, source] }]) {
    assert.throws(() => parse({ ...collection, folders: [invalid] }));
  }
});

test("Legacy layouts migrate without storing URLs and malformed folders cannot consume other rows", () => {
  const key = catalogKey(row), names = { [key]: "Recent" };
  const migrated = readLayout(JSON.stringify({ order: [key], names }));
  assert.deepEqual(migrated, { order: [key], names, folders: [], pinned: [], hidden: [] });
  for (const invalid of [{ ...migrated, pinned: [key, key] }, { ...migrated, hidden: ["private"] },
    { ...migrated, folders: [{ id: key, name: "Recent", rows: [key] }] }, { ...migrated, extra: true }]) {
    assert.equal(readLayout(JSON.stringify(invalid)), null);
  }
});

test("portable folders reject reflected configuration fragments from this or another installation", async () => {
  const { exportFolders, folderID, layoutName } = await import("./homeLayout.ts");
  const token = "sample72XY34";
  const id = folderID(["local", "test"]);
  for (const [field, value] of [
    ["title", "Auth=" + token], ["title", "weekend " + token], ["title", "weekend " + token.toLowerCase()],
    ["title", "session: abc123"], ["catalogId", "recent." + token],
    ["addonId", "provider-" + token], ["type", "movie-" + token],
  ]) {
    const ref = { addon: { manifest: { id: field === "addonId" ? value : "org.example" }, transportUrl: "https://example.invalid/manifest.json" },
      def: { id: field === "catalogId" ? value : "recent", type: field === "type" ? value : "movie" } };
    const name = field === "title" ? value : "Weekend";
    for (const url of ["https://other.invalid/%73ample72XY34/manifest.json",
      "https://other.invalid/manifest.json?opt=%73ample72XY34", "https://other.invalid/config%3Dsample72XY34/manifest.json"]) {
      const other = { addon: { manifest: { id: "org.other" }, transportUrl: url }, def: row.def };
      const result = exportFolders([ref, other], [{ id, name, rows: [catalogKey(ref)] }], []);
      assert.equal(result.json, "", field);
      assert.equal(result.omitted, 2);
    }
  }
  for (const label of ["auth=sample72XY34", "cookie: value", "apikey=sample72XY34", "Bearer sample72XY34"]) {
    assert.equal(layoutName(label), false);
  }
  const ready = exportFolders([row], [{ id, name: "Weekend", rows: [catalogKey(row)] }], []);
  assert.equal(importXperience(ready.json, [row]).groups[0].id, id);
});

test("BingeCat refuses encoded aliases, query-bearing endpoints and dot paths before URL repair", () => {
  for (const part of ["test/manifest.json?option=abc", "test%2Ffoo/manifest.json", "%63onfigure/manifest.json",
    "test/../foo/manifest.json", "test/%2e%2e/foo/manifest.json", "./manifest.json", "TEST?x=1", "configure/", "CONFIGURE",
    "test#part", "test%3foption=abc", "test/./manifest.json", "test//manifest.json"]) {
    assert.equal(isBingeCat("https://bingecat.com/stremio/" + part), false, part);
  }
});

test("old aliases that fail new privacy rules cannot strand the saved order or other valid names", () => {
  const key = catalogKey(row), other = "a".repeat(64);
  const migrated = readLayout(JSON.stringify({ order: [other, key], names: { [key]: "Secret: family", [other]: "Thrillers" } }));
  assert.deepEqual(migrated.order, [other, key]);
  assert.deepEqual(migrated.names, { [other]: "Thrillers" });
});

test("BingeCat's fixed route component does not count as secret configuration for another installed add-on", async () => {
  const { exportFolders, folderID } = await import("./homeLayout.ts");
  const ref = { ...row, addon: { ...row.addon, manifest: { id: "com.stremio.cinema" } } };
  const json = exportFolders([ref], [{ id: folderID(["local", "movie"]), name: "Tonight", rows: [catalogKey(ref)] }],
    [], [ref.addon, { transportUrl: "https://bingecat.com/stremio/synthetic/manifest.json", manifest: {} }]).json;
  assert.match(json, /com\.stremio\.cinema/);
});

test("portable exports reject standalone credential labels and email-like folder names even without a URL match", async () => {
  const { exportFolders, folderID } = await import("./homeLayout.ts");
  const id = folderID(["local", "test"]);
  for (const label of ["auth", "authorization", "access", "session", "cookie", "credential", "credentials", "key", "pwd", "signature"]) {
    const ref = { ...row, def: { id: label + ":sample72XY34", type: "movie" } };
    const result = exportFolders([ref], [{ id, name: "Weekend", rows: [catalogKey(ref)] }], []);
    assert.deepEqual(result, { json: "", omitted: 1 }, label);
  }
  const result = exportFolders([row], [{ id, name: "name@example.invalid", rows: [catalogKey(row)] }], []);
  assert.deepEqual(result, { json: "", omitted: 1 });
});

test("Xperience never turns explicit empty, private or unbound genres into ordinary catalogue reads", () => {
  const def = { ...row.def, extra: [{ name: "genre", options: ["None", "customValue", "search?x=123", "Drama"] }] };
  const addon = { ...row.addon, manifest: { ...row.addon.manifest, resources: ["catalog"], catalogs: [def] } };
  const ref = { addon, def };
  const other = { transportUrl: "https://else.invalid/customValue/manifest.json", manifest: { id: "private" } };
  const parseGenre = genre => importXperience(JSON.stringify([{ ...collection, folders: [{ ...folder, sources: [{ ...source, genre }] }] }]),
    [ref], undefined, [addon, other]);
  for (const genre of ["", "customValue", "search?x=123", "Unknown"]) assert.throws(() => parseGenre(genre), genre);
  assert.deepEqual(parseGenre(null).genres, {});
  assert.deepEqual(parseGenre("None").genres, { [catalogKey(ref)]: "None" });
  addon.manifest.catalogs = [];
  assert.throws(() => parseGenre("Drama"));
});

test("genre catalogues preserve configured query placement and decline withdrawn or ambiguous declarations", async t => {
  const { catalogPages, supportsCatalogGenre } = await import("./addon.ts");
  const def = { ...row.def, extra: [{ name: "genre", options: ["Drama & Comedy"] }, { name: "skip" }] };
  const ref = { addon: { transportUrl: "https://example.invalid/opaque/manifest.json?setting=Keep%2BCase",
    manifest: { id: "catalogues", resources: ["catalog"], catalogs: [def] } }, def };
  const requests = [];
  const prior = globalThis.fetch;
  t.after(() => { globalThis.fetch = prior; });
  globalThis.fetch = async url => {
    requests.push(url);
    return Response.json({ metas: [{ id: "a", name: "Film", type: "movie" }] });
  };
  const pages = catalogPages(ref, undefined, { genre: "Drama & Comedy", privateCatalog: true });
  await pages.read(() => true);
  await pages.read(() => true);
  assert.deepEqual(requests, [
    "https://example.invalid/opaque/catalog/movie/recent/genre=Drama%20%26%20Comedy.json?setting=Keep%2BCase",
    "https://example.invalid/opaque/catalog/movie/recent/genre=Drama%20%26%20Comedy&skip=1.json?setting=Keep%2BCase",
  ]);
  def.extra.push({ name: "genre", options: ["Mystery"] });
  assert.equal(supportsCatalogGenre(ref, "Drama & Comedy"), false);
  def.extra.pop();
  ref.addon.manifest.catalogs = [{ ...def }];
  assert.equal(supportsCatalogGenre(ref, "Drama & Comedy"), false);
  ref.addon.manifest.catalogs = [def];
  for (const url of ["https://user:pass@example.invalid/manifest.json", "https://example.invalid/manifest.json#bad", "http://example.invalid/manifest.json"]) {
    ref.addon.transportUrl = url;
    assert.equal(supportsCatalogGenre(ref, "Drama & Comedy"), false);
  }
});

test("a required-only legacy declaration enables manual Home selection without adding a background recommendation source", async t => {
  const { catalogPages, fetchSimilar } = await import("./addon.ts");
  const def = { ...row.def, extraRequired: ["genre"] };
  const ref = { addon: { ...row.addon, manifest: { resources: ["catalog"], catalogs: [def] } }, def };
  const requests = [];
  const prior = globalThis.fetch;
  t.after(() => { globalThis.fetch = prior; });
  globalThis.fetch = async url => { requests.push(url); return Response.json({ metas: [] }); };
  await fetchSimilar({ type: "movie", id: "one", genres: ["Drama"] }, [ref.addon], {
    current: () => true, owner: () => true, signal: new AbortController().signal,
  });
  assert.equal(requests.length, 0);
  await catalogPages(ref, undefined, { genre: "None", privateCatalog: true }).read(() => true);
  assert.deepEqual(requests, ["https://example.invalid/opaque/catalog/movie/recent/genre=None.json"]);
});

test("portable labels and genre choices screen hidden separators, normalized URLs and unpunctuated credentials", async () => {
  const { exportGuard, layoutGenre } = await import("./homeLayout.ts");
  const allowed = exportGuard([row.addon]);
  for (const value of ["Authorization PrivateFixture", "TOKEN PrivateFixture", "Cookie PrivateFixture", "api-key PrivateFixture",
    "Bearer PrivateFixture", "ＴＯＫＥＮ：PrivateFixture", "token\u200b:PrivateFixture", "toke\u2060n:PrivateFixture",
    "https：／／foo.example.invalid/x", "https:\u200b//foo.example.invalid/x"]) {
    assert.equal(allowed(value), false, value);
    assert.equal(layoutGenre(value, allowed), false, value);
  }
  for (const value of ["Drama", "None", "Action/Adventure", "Hockey Highlights"]) {
    assert.equal(layoutGenre(value, allowed), true, value);
  }
});

test("genre admission intersects declared manifest and resource types, including explicit empty lists", async () => {
  const { supportsCatalogGenre, catalogRefs } = await import("./addon.ts");
  const def = { ...row.def, extra: [{ name: "genre", isRequired: true, options: ["Drama"] }] };
  for (const [types, resource, allowed] of [
    [["movie"], "catalog", true], [undefined, { name: "catalog", types: ["movie"] }, true],
    [["series"], { name: "catalog" }, false], [["series"], { name: "catalog", types: ["movie"] }, false],
    [[], "catalog", false], [["movie"], { name: "catalog", types: [] }, false],
  ]) {
    const addon = { ...row.addon, manifest: { ...row.addon.manifest, types, resources: [resource], catalogs: [def] } };
    assert.equal(supportsCatalogGenre({ addon, def }, "Drama"), allowed);
    assert.equal(catalogRefs([addon], "home").length, Number(allowed));
  }
});

test("catalogue IDs and types cannot escape the selected provider path via dot segments", async () => {
  const { acceptsCatalog } = await import("./addon.ts");
  for (const part of [".", ".."]) {
    for (const def of [{ id: part, type: "movie" }, { id: "public", type: part }]) {
      assert.equal(acceptsCatalog(def, "browse"), false);
      assert.equal(acceptsCatalog({ ...def, extraRequired: ["search"] }, "search", "Film"), false);
    }
  }
});

test("portable folders omit personal hosts even when the descriptor looks public", async () => {
  const { exportFolders, folderID } = await import("./homeLayout.ts");
  for (const host of ["bingecat.com", "BiNgEcAt.CoM.:443", "api.bingecat.com", "api.bingecat.com."]) {
    const ref = { ...row, addon: { ...row.addon, transportUrl: `https://${host}/stremio/hidden/manifest.json` } };
    const group = { id: folderID(["local", "test"]), name: "Weekend", rows: [catalogKey(ref)] };
    assert.deepEqual(exportFolders([ref], [group], []), { json: "", omitted: 1 }, host);
  }
});

test("genre and search agree on split, empty and mixed catalogue grants", async () => {
  const { acceptsSearch, supportsCatalogGenre } = await import("./addon.ts");
  const def = { ...row.def, extra: [{ name: "genre", options: ["Drama"] }, { name: "search" }] };
  const grant = (...types) => ({ name: "catalog", types });
  for (const [types, resources, expected] of [
    [undefined, [grant("series"), grant("movie")], true],
    [["movie"], [grant(), grant("movie")], true],
    [[], ["catalog"], false],
    [["movie"], [grant()], false],
    [undefined, ["catalog", grant("series")], false],
    [["series"], [grant("movie")], false],
  ]) {
    const addon = { ...row.addon, manifest: { ...row.addon.manifest, types, resources, catalogs: [def] } };
    const label = JSON.stringify({ types, resources });
    assert.equal(acceptsSearch({ addon, def }, "test"), expected, label);
    assert.equal(supportsCatalogGenre({ addon, def }, "Drama"), expected, label);
  }
});

test("Catalogue presentation only admits known profile options under hashed row keys", async () => {
  const { blankLayout } = await import("./homeLayout.ts");
  const key = catalogKey(row);
  const layout = { ...blankLayout(), hideRepeats: true, rowStyles: { [key]: { order: "latest", artwork: "portrait" } } };
  const read = patch => readLayout(JSON.stringify({ ...layout, ...patch }));
  assert.deepEqual(read({}), layout);
  for (const invalid of [null, [], "", { public: { artwork: "portrait" } }, { [key]: null },
    { [key]: { order: "other" } }, { [key]: { artwork: "square" } }, { [key]: { order: "earliest", url: "private" } }]) {
    assert.equal(read({ rowStyles: invalid }), null);
  }
  for (const invalid of [null, 1, "on", {}]) assert.equal(read({ hideRepeats: invalid }), null);
  assert.equal(read({ freshDefaults: true }).freshDefaults, true);
  for (const invalid of [false, 1, null, {}, "true"]) assert.equal(read({ freshDefaults: invalid }), null);
  assert.equal(read({ extra: true }), null);
});
