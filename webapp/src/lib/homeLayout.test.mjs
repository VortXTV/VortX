import test from "node:test";
import assert from "node:assert/strict";
import "./auth-adoption.fixtures.mjs";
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

test("catalogue IDs and types cannot escape the selected provider path via dot segments", async () => {
  const { acceptsCatalog } = await import("./addon.ts");
  for (const part of [".", ".."]) {
    for (const def of [{ id: part, type: "movie" }, { id: "public", type: part }]) {
      assert.equal(acceptsCatalog(def, "browse"), false);
      assert.equal(acceptsCatalog({ ...def, extraRequired: ["search"] }, "search", "Film"), false);
    }
  }
});
