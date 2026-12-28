import { beforeEach, test } from "node:test";
import assert from "node:assert/strict";
import "./auth-adoption.fixtures.mjs";

const { readTraktComments } = await import("./traktComments.ts");
const id = "tt1234567";
const client = "a".repeat(64);
const movie = { type: "movie", id };
const show = { type: "series", id };
const episode = { ...show, video: { id: id + ":0:3", season: 0, episode: 3 } };
const row = { id: 1, user: { username: "Artist", name: "Extra", avatar: "https://ignored.invalid" },
  comment: "Four stars for the soundtrack.", review: true, spoiler: false, likes: 42, created_at: "2026-06-18T01:02:03.000Z" };
const page = (rows = [row], headers = {}) => Response.json(rows, { headers });
let calls, reply;
beforeEach(() => {
  calls = [];
  reply = () => page();
  globalThis.fetch = async (url, options) => { calls.push({ url, options }); return reply(options.signal); };
});
const read = (target = movie, sort = "likes", n = 1, key = client, signal = new AbortController().signal) =>
  readTraktComments(target, key, sort, n, signal);

test("send just an explicit public GET for the movie, show or exact episode, never cookies or a referrer", async () => {
  for (const [target, path, sort] of [[movie, "movies/" + id, "likes"], [show, "shows/" + id, "newest"],
    [episode, "shows/" + id + "/seasons/0/episodes/3", "oldest"]]) {
    const result = await read(target, sort, 4);
    assert.equal(result.rows.length, 1);
    const { url, options } = calls.at(-1);
    assert.equal(url, "https://api.trakt.tv/" + path + "/comments/" + sort + "?page=4&limit=10");
    assert.equal(options.method, "GET");
    assert.equal(options.credentials, "omit");
    assert.equal(options.redirect, "error");
    assert.equal(options.referrerPolicy, "no-referrer");
    assert.equal(options.cache, "no-store");
    assert.equal(options.body, undefined);
    assert.deepEqual(Object.fromEntries(new Headers(options.headers)), {
      "content-type": "application/json", "trakt-api-key": client, "trakt-api-version": "2",
    });
  }
});

test("no network for invalid IDs, ambiguous episode coordinates, unknown sorts, page bounds or non-client input", async () => {
  const invalid = [null, false, 12, "tt123", "tt0000000", "tt12345678901", "tt1234567\n", "tt1234567?key", "tmdb:1234567", ["tt1234567"]];
  for (const value of invalid) assert.ok((await read({ ...movie, id: value })).error);
  for (const target of [{ ...show, type: "tv" }, { ...movie, video: episode.video }, { ...show, video: {} },
    { ...episode, video: { ...episode.video, id: "another" } }]) assert.ok((await read(target)).error);
  for (const [season, number] of [[-1, 3], [10000, 1], [0, 0], [2, 100000], [1.1, 4], ["1", 3], [1, true]]) {
    assert.ok((await read({ ...show, video: { season, episode: number, id: id + ":" + season + ":" + number } })).error);
  }
  for (const n of [0, 0.5, 1001, "1", NaN]) assert.ok((await read(movie, "likes", n)).error);
  for (const sort of ["likes?x", "new", ["likes"], "constructor"]) assert.ok((await read(movie, sort)).error);
  for (const key of ["", client + "1", client + "\n", "Bearer " + client, "z".repeat(64)]) assert.ok((await read(movie, "likes", 1, key)).error);
  assert.ok((await read(movie, "likes", 1, client, AbortSignal.abort())).error);
  assert.equal(calls.length, 0);
});

test("one page of whitelisted fields, exact flags, safe byline, inline and malformed spoiler markings", async () => {
  reply = () => page([row, { ...row, id: 2, comment: "Oops [SpOiLeR] ending", user: { username: "A\u202eB" } },
    { ...row, id: 3, spoiler: true }, { ...row, id: 4, spoiler: undefined, review: "true" },
    { ...row, id: 5, comment: "||secret||" }, { ...row, id: 6, comment: ">!secret!<" },
    { ...row, id: 7, user: { username: "a".repeat(81) }, likes: -2, created_at: "fake" },
    { ...row, id: 8, comment: "x".repeat(16001) }, { ...row, id: 9, comment: "  " }, { ...row, id: 1, comment: "duplicate" }]);
  const result = await read();
  assert.equal(result.rows.length, 7);
  assert.deepEqual(result.rows.map(r => r.spoiler), [false, true, true, true, true, true, false]);
  assert.equal(result.rows[3].review, false);
  assert.equal(result.rows[0].author, "Artist");
  assert.equal(result.rows[0].date, "2026-06-18");
  assert.doesNotMatch(JSON.stringify(result.rows), /ignored|Extra|\u202e|duplicate|fake|a{81}/);
  assert.equal(result.next, true, "wire length determines fallback, even with discarded rows");
});

test("honour effective page size, server counts, hidden headers, empty replies and the hard navigation cap", async () => {
  for (const [n, rows, headers, next] of [
    [1, [row], { "X-Pagination-Page": "1", "X-Pagination-Limit": "2", "X-Pagination-Page-Count": "3" }, true],
    [2, [row], { "X-Pagination-Page-Count": "2", "X-Pagination-Limit": "1" }, false],
    [1, [row], { "X-Pagination-Limit": "1" }, true], [1, [row], {}, false],
    [1, [], { "X-Pagination-Page-Count": "0" }, false], [2, [], {}, false],
    [1000, [row], { "X-Pagination-Page-Count": "1200" }, false],
  ]) {
    reply = () => page(rows, headers);
    assert.equal((await read(movie, "likes", n)).next, next);
  }
  for (const headers of [{ "X-Pagination-Page": "2" }, { "X-Pagination-Limit": "500" },
    { "X-Pagination-Page-Count": "-1" }, { "X-Pagination-Page-Count": "0" }, { "X-Pagination-Page": "1e3" }]) {
    reply = () => page([row], headers);
    assert.ok((await read()).error);
  }
});

test("reject redirected, partial, malformed, over-limit and non-JSON pages without echoing untrusted diagnostics", async () => {
  for (const answer of [Response.redirect("https://ignored.invalid"), new Response("rejected", { status: 403 }),
    new Response("server data", { status: 500 }), new Response("[]", { status: 206 }), new Response("[]"),
    new Response("broken", { headers: { "Content-Type": "application/json" } }), page({ error: "server data" }),
    page([null, { comment: 42 }]), page(Array(11).fill(row)), page([row], { "Content-Length": 524289 }),
    page([row], { "Content-Range": "bytes 0-200/1000" }),
    Object.defineProperty(page(), "redirected", { value: true }),
    Object.defineProperty(page(), "url", { value: "https://ignored.invalid" })]) {
    reply = () => answer;
    const result = await read();
    assert.ok(result.error);
    assert.doesNotMatch(result.error, /server data|rejected|ignored|broken/);
  }
  let cancelled = false;
  reply = () => new Response(new ReadableStream({
    start(c) { c.enqueue(new Uint8Array(262144)); c.enqueue(new Uint8Array(262145)); },
    cancel() { cancelled = true; },
  }), { headers: { "Content-Type": "application/json" } });
  assert.ok((await read()).error);
  assert.equal(cancelled, true);
});

test("cancellation reaches a stalled stream, and a stalled connection has a deadline", async t => {
  const stop = new AbortController();
  let cancelled = false;
  reply = () => new Response(new ReadableStream({
    start(c) { c.enqueue(new TextEncoder().encode("[")); }, cancel() { cancelled = true; },
  }), { headers: { "Content-Type": "application/json" } });
  const incoming = read(movie, "likes", 1, client, stop.signal);
  await new Promise(resolve => setImmediate(resolve));
  stop.abort();
  assert.ok((await incoming).error);
  assert.equal(cancelled, true);
  assert.equal(calls[0].options.signal.aborted, true);
  t.mock.timers.enable({ apis: ["setTimeout"] });
  reply = signal => new Promise((_, reject) => signal.addEventListener("abort", () => reject(Error("timeout"))));
  const hanging = read();
  t.mock.timers.tick(30000);
  assert.match((await hanging).error, /timed out/i);
});

test("respect Retry-After across titles and fallback cooldown without automatic retries", async t => {
  let now = 100000;
  t.mock.method(Date, "now", () => now);
  reply = () => new Response("", { status: 429, headers: { "Retry-After": "124" } });
  assert.match((await read()).error, /124/);
  now += 123000;
  assert.match((await read(show)).error, /1 second/);
  assert.equal(calls.length, 1);
  now += 1000;
  reply = () => new Response("", { status: 429 });
  assert.match((await read(show)).error, /60/);
  now += 59000;
  assert.ok((await read()).error);
  assert.equal(calls.length, 2);
  now += 1000;
  reply = () => page();
  assert.equal((await read()).rows.length, 1);
});
