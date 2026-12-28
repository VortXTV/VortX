import test from "node:test";
import { readFileSync } from "node:fs";
import assert from "node:assert/strict";
import { historyFile, readHistoryFile, historyByteLimit } from "./watchHistoryFile.ts";

const encoder = new TextEncoder();
const row = { type: "series", metaId: "tt0903747", videoId: "tt0903747:1:2", title: "A title",
  watchedAt: "2024-02-29T23:57:01Z", watched: true, offsetMs: 0, durationMs: 1700000, timesWatched: 2 };
const file = entries => JSON.stringify({ format: "vortx.watch-history", version: 1, entries });
const read = input => readHistoryFile(encoder.encode(input));
const header = "type,metaId,videoId,title,watchedAt,watched,offsetMs,durationMs,timesWatched";

test("the watch history guide uses real import labels and equivalent readable files", () => {
  const guide = readFileSync(new URL("../../../docs/WATCH-HISTORY.md", import.meta.url), "utf8");
  const examples = [...guide.matchAll(/^```(?:csv|json)\n([\s\S]*?)^```/gm)].map(match => read(match[1]).entries);
  assert.equal(examples.length, 2);
  assert.deepEqual(examples[0], examples[1]);
  assert.equal(examples[0].length, 2);
  assert.equal(examples[0].find(entry => entry.type === "series").offsetMs, 900000);
  for (const label of ["Choose CSV or JSON", "Import watch history", "Import history"]) {
    assert.ok(guide.includes(label), label);
  }
});

test("the shared portable history fixtures agree across Apple, Android and web", () => {
  const fixture = name => readFileSync(new URL("../../../tests/fixtures/portable-history/" + name, import.meta.url));
  const sorted = rows => rows.slice().sort((a, b) => a.videoId.localeCompare(b.videoId));
  const expected = sorted(JSON.parse(fixture("shared-expected.json")).entries);
  for (const name of ["shared-valid.csv", "shared-valid.json"]) {
    const parsed = readHistoryFile(fixture(name));
    assert.equal(parsed.duplicates, 1);
    assert.deepEqual(sorted(parsed.entries), expected);
    for (const kind of ["csv", "json"]) assert.deepEqual(sorted(read(historyFile(parsed.entries, kind)).entries), expected);
  }
  const { rows, pairs } = JSON.parse(fixture("shared-invalid.json"));
  for (const item of rows) assert.throws(() => read(file([item])));
  for (const pair of pairs) for (const items of [pair, pair.slice().reverse()]) {
    assert.throws(() => read(file(items)));
    for (const kind of ["csv", "json"]) assert.throws(() => historyFile(items, kind));
  }
});

test("Trakt history v1 uses exact units and distinct plays and rejects corrupt or unsafe files as a whole", async () => {
  const { readTraktHistory } = await import("./watchHistoryFile.ts");
  const fixture = name => readFileSync(new URL("../../../tests/fixtures/portable-history/" + name, import.meta.url));
  const raw = fixture("trakt-v1.json");
  assert.throws(() => readHistoryFile(raw));
  assert.deepEqual(readTraktHistory(raw), JSON.parse(fixture("trakt-v1-expected.json")));
  assert.throws(() => readTraktHistory(fixture("shared-valid.json")));
  for (const [index, input] of JSON.parse(fixture("trakt-v1-invalid.json")).entries()) {
    assert.throws(() => readTraktHistory(encoder.encode(input)), "Accepted unsafe row " + index);
  }
  const one = JSON.parse(raw)[0];
  const bytes = encoder.encode(JSON.stringify(Array(50_001).fill(one)));
  assert.ok(bytes.byteLength < historyByteLimit);
  assert.throws(() => readTraktHistory(bytes));
  assert.throws(() => readTraktHistory(new Uint8Array(historyByteLimit + 1)));
  assert.throws(() => readTraktHistory(new Uint8Array([0xff, ...raw])));
});

test("JSON requires distinct fields and unsigned integer literals even if decoding would normalise them", () => {
  const valid = file([row]);
  for (const replacement of ['"version":1.0', '"version":1,"\\u0076ersion":1']) {
    assert.throws(() => read(valid.replace('"version":1', replacement)));
  }
  for (const number of ["-0", "0e1", "1E+0", "0.0"]) {
    assert.throws(() => read(valid.replace('"offsetMs":0', '"offsetMs":' + number)));
  }
  for (const key of ["title", "\\u0074itle"]) {
    assert.throws(() => read(valid.replace('"title":', '"title":"Unknown","' + key + '":')));
  }
  const title = 'Part 1: A "quoted" title, with -0, 0.0, 1e0, a slash \\ and {"title":2}';
  assert.equal(read(file([{ ...row, title }]).replace('"title":', '"\\u0074itle":')).entries[0].title, title);
});

test("CSV and JSON preserve titles and offsets, never profile, poster, URL or session fields", () => {
  for (const title of ['Café, "the 🌟"\r\nPart 2', "  =A12", "\tTab", "'Keep", " +43", " @A", " -Test", "'=literal"]) {
    const entry = { ...row, title };
    for (const format of ["csv", "json"]) {
      const text = historyFile([{ ...entry, poster: "private", session: "private", profileId: "private" }], format);
      assert.ok(!text.includes("private"));
      if (format === "csv") {
        assert.ok(text.startsWith(header + "\r\n"));
        if (title !== 'Café, "the 🌟"\r\nPart 2') assert.ok(text.includes("'" + title));
      } else assert.deepEqual(JSON.parse(text), JSON.parse(file([entry])));
      assert.deepEqual(read("\uFEFF" + text).entries, [entry]);
    }
  }
});

test("a repeated episode resolves by date, completion, offset and play count, without summing", () => {
  const partial = { ...row, watched: false, offsetMs: 3000, timesWatched: 0 };
  const next = { ...partial, videoId: "tt0903747:1:3" };
  const film = { ...row, metaId: "tt123", type: "movie", videoId: "tt123", watchedAt: "2024-03-01T03:04:05.800Z" };
  const result = read(file([row, partial, { ...row, timesWatched: 1 }, next, { ...next, offsetMs: 7000 }, film]));
  assert.equal(result.duplicates, 3);
  assert.deepEqual(result.entries.find(item => item.videoId === row.videoId), row);
  assert.equal(result.entries.find(item => item.videoId === next.videoId).offsetMs, 7000);
  assert.equal(result.entries.find(item => item.metaId === "tt123").watchedAt, "2024-03-01T03:04:05Z");
  const later = { ...partial, watchedAt: "2024-03-02T03:04:05Z" };
  assert.deepEqual(read(file([row, later])).entries, [later]);
  assert.throws(() => read(file([row, { ...row, metaId: "tt0903747:1" }])));
  assert.deepEqual(read(file([{ ...row, metaId: "kitsu:2", videoId: "kitsu:2:4", timesWatched: 0 }])).entries[0].timesWatched, 1);
});

test("history files exclude addresses and reserved ID components while preserving genuine titles", () => {
  const check = value => {
    const entry = { ...row, ...value };
    assert.throws(() => read(file([row, entry])));
    assert.throws(() => historyFile([entry], "csv"));
    assert.throws(() => historyFile([entry], "json"));
  };
  for (const name of [...Object.getOwnPropertyNames(Object.prototype), "prototype"]) {
    const id = "external:" + name + ":3";
    check({ metaId: id, videoId: id });
  }
  for (const scheme of ["magnet", "FiLe", "http", "HTTPS", "data", "stremiox", "VortX"]) {
    for (const id of [scheme, scheme + ":123"]) check({ metaId: id, videoId: id });
    for (const title of [scheme + ":", "  " + scheme + ":example", scheme + ": ?xt"]) check({ title });
  }
  check({ title: "A title with example://media" });
  assert.throws(() => read(header + "\nmovie,tt2,tt2,file:example,2024-01-01T00:00:00Z,true,0,0,1"));
  for (const title of ["Magnet: A Story", "File:  101", "Data", "Movie: Part 2"]) {
    const entry = { ...row, title, metaId: "kitsu:42", videoId: "kitsu:42:4" };
    for (const kind of ["csv", "json"]) assert.deepEqual(read(historyFile([entry], kind)).entries, [entry]);
  }
});

test("invalid input rejects the whole history before any write", () => {
  for (const invalid of [
    { watchedAt: "2023-02-29T23:10:00Z" }, { watchedAt: "1970-01-01T00:00:00Z" },
    { watchedAt: "2030-01-01" }, { watchedAt: "9999-12-31T00:00:00Z" }, { watchedAt: "2024-02-29T23:57:01Zstuff" },
    { watchedAt: "2024-01-01T24:00:00Z" }, { title: "" }, { title: "🐳".repeat(257) }, { title: "a\0b" },
    { type: "movie" }, { videoId: "tt1:1:2" }, { videoId: "tt0903747:1:2:3" },
    { videoId: "constructor", metaId: "constructor" }, { videoId: "a::b", metaId: "a::b" },
    { videoId: "https://invalid.test/a", metaId: "https://invalid.test/a" }, { watched: 1 }, { watched: false },
    { timesWatched: "2" }, { timesWatched: 1_000_001 }, { durationMs: 31_536_000_001 },
    { offsetMs: 1700001 }, { offsetMs: -1 }, { offsetMs: 0.5 }, { profileId: "owner" },
  ]) assert.throws(() => read(file([row, { ...row, ...invalid }])), JSON.stringify(invalid));
  for (const text of ["", "{}", file([row]).replace('"version":1', '"version":2'), file([row]).replace("watch-history", "other"),
    header + '\n"unclosed', header + '\n"movie"x,tt7,tt7,T,2024-01-01T00:00:00Z,true,0,0,1', header + "\n" + ",",
    header + "\nmovie,tt2,tt2,Ti\"tle,2024-01-01T00:00:00Z,true,0,0,1", header + "\nmovie,tt2,tt2,T,2024-01-01T00:00:00Z,true,+1,0,1",
  ]) assert.throws(() => read(text));
  assert.throws(() => readHistoryFile(Uint8Array.of(255, 255)));
  assert.throws(() => readHistoryFile(new Uint8Array(historyByteLimit + 1)));
  assert.throws(() => read(file(Array(50_001).fill(row))));
});
