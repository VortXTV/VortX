import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import "./auth-adoption.fixtures.mjs"; // Resolve extensionless imports from the provider client under Node.

// Key-only MDBList lists on the web: the twin of MDBListUserLists.swift and MdbListUserLists.kt. Every case
// comes from the shared test-fixtures/mdblist-user-lists.json, so the web, Apple and Android parse, page,
// classify and word the viewer's own MDBList lists the same way. No network: a fake fetch replays the fixture.

const fixture = JSON.parse(readFileSync(new URL("../../../test-fixtures/mdblist-user-lists.json", import.meta.url), "utf8"));
const mdblist = await import("./mdblist.ts");
const KEY = "KEY";

function response(spec) {
  const body = typeof spec.body === "string" ? spec.body : spec.body == null ? "" : JSON.stringify(spec.body);
  return { status: spec.status, headers: new Headers(spec.headers ?? {}), text: async () => body };
}

/** Replays responses in order and records every request, including the options it was sent with. */
function fakeFetch(responses) {
  const queue = [...responses];
  const calls = [];
  const impl = async (url, init) => {
    calls.push({ url: new URL(url), init });
    const next = queue.shift();
    if (!next) throw new TypeError("Failed to fetch");
    return next;
  };
  return { impl, calls };
}

const query = (url) => Object.fromEntries(url.searchParams.entries());

test("constants match every platform", () => {
  assert.equal(fixture.version, 1);
  assert.equal(mdblist.MDBLIST_API_HOST, fixture.host);
  assert.equal(mdblist.MDBLIST_SHOWN_LISTS_KEY, fixture.shownListsKey);
  assert.equal(mdblist.MDBLIST_MAX_SHOWN_LISTS, fixture.maxShownLists);
  assert.equal(mdblist.MDBLIST_ITEM_CAP, fixture.itemCap);
  assert.equal(mdblist.MDBLIST_MAX_PAGES, fixture.maxPages);
  assert.equal(mdblist.mdblistRowId(101), `${fixture.rowIDPrefix}101`);
});

test("my lists parse, read the quota and send only the key, with no cookies or referrer", async () => {
  const my = fixture.myLists;
  const fake = fakeFetch([response(my)]);
  const result = await mdblist.fetchMyLists(KEY, fake.impl);
  assert.equal(result.ok, true);
  assert.deepEqual(result.value.lists, my.expected);
  assert.deepEqual(result.value.quota, my.expectedQuota);
  assert.equal(fake.calls.length, 1);
  const { url, init } = fake.calls[0];
  assert.equal(url.protocol, "https:");
  assert.equal(url.host, fixture.host);
  assert.equal(url.pathname, my.expectedRequest.path);
  assert.deepEqual(query(url), my.expectedRequest.query);
  assert.equal(init.credentials, "omit");
  assert.equal(init.redirect, "manual");
  assert.equal(init.referrerPolicy, "no-referrer");
  assert.equal(init.cache, "no-store");
});

test("list items follow the cursor in rank order and drop adult, season and empty entries", async () => {
  const items = fixture.items;
  const fake = fakeFetch(items.pages.map(response));
  const result = await mdblist.fetchListItems(items.listID, KEY, items.cap, fake.impl);
  assert.equal(result.ok, true);
  assert.deepEqual(result.value.entries, items.expectedEntries);
  assert.equal(result.value.requestCount, 2);
  assert.deepEqual(result.value.quota, items.expectedQuota);
  assert.equal(fake.calls.length, items.expectedRequests.length);
  fake.calls.forEach(({ url }, index) => {
    assert.equal(url.host, fixture.host);
    assert.equal(url.pathname, items.expectedRequests[index].path);
    assert.deepEqual(query(url), items.expectedRequests[index].query);
  });
});

test("a huge list stops at the cap and saves the next request", async () => {
  const items = fixture.items;
  const fake = fakeFetch(items.pages.map(response));
  const result = await mdblist.fetchListItems(items.listID, KEY, items.capCase.cap, fake.impl);
  assert.equal(result.value.entries.length, items.capCase.expectedCount);
  assert.equal(fake.calls.length, items.capCase.expectedRequestCount);
});

test("a flat item array is read in rank order", async () => {
  const items = fixture.items;
  const result = await mdblist.fetchListItems(items.listID, KEY, items.cap, fakeFetch([response(items.unifiedArrayPage)]).impl);
  assert.deepEqual(result.value.entries.map((entry) => entry.imdb).filter(Boolean), items.unifiedArrayPage.expectedImdbOrder);
});

test("endless paging stops at the page guard and a repeated cursor ends paging", async () => {
  let count = 0;
  const endless = async () => {
    count += 1;
    return response({
      status: 200,
      headers: { "X-Has-More": "true" },
      body: { movies: [{ id: 900000 + count, rank: count, title: `Page ${count}`, imdb_id: `tt9${count}`, mediatype: "movie" }], shows: [], pagination: { has_more: true, next_cursor: `cursor-${count}` } },
    });
  };
  const result = await mdblist.fetchListItems(101, KEY, 10000, endless);
  assert.equal(count, mdblist.MDBLIST_MAX_PAGES);
  assert.equal(result.value.entries.length, mdblist.MDBLIST_MAX_PAGES);

  const repeat = { status: 200, headers: {}, body: { movies: [{ id: 1, rank: 1, title: "Loop", imdb_id: "tt1", mediatype: "movie" }], pagination: { has_more: true, next_cursor: "same" } } };
  const fake = fakeFetch([response(repeat), response(repeat), response(repeat)]);
  await mdblist.fetchListItems(101, KEY, 10000, fake.impl);
  assert.equal(fake.calls.length, 2);
});

test("failures are classified and a redirect is never followed", async () => {
  for (const vector of fixture.errors) {
    const fake = fakeFetch([response(vector)]);
    const result = await mdblist.fetchMyLists(KEY, fake.impl);
    assert.equal(result.ok, false, vector.name);
    assert.equal(result.failure, vector.expected, vector.name);
    assert.equal(fake.calls.length, 1);
    assert.ok(fake.calls.every(({ url }) => url.host === fixture.host));
  }
  const opaqueRedirect = await mdblist.fetchMyLists(KEY, async () => ({ status: 0, type: "opaqueredirect", headers: new Headers(), text: async () => "" }));
  assert.equal(opaqueRedirect.failure, "unavailable");
  const offline = await mdblist.fetchMyLists(KEY, fakeFetch([]).impl);
  assert.equal(offline.failure, "network");
  const noKey = fakeFetch([]);
  assert.equal((await mdblist.fetchMyLists("   ", noKey.impl)).failure, "missingKey");
  assert.equal(noKey.calls.length, 0);
  const badKey = fakeFetch([]);
  assert.equal((await mdblist.fetchMyLists("abc def\n", badKey.impl)).failure, "invalidKey");
  assert.equal(badKey.calls.length, 0);
  const daily = await mdblist.fetchListItems(101, KEY, 150, fakeFetch([response(fixture.errors[1])]).impl);
  assert.equal(daily.failure, "dailyLimit");
});

test("the key only ever goes to the MDBList API host", () => {
  assert.equal(mdblist.isMdblistApi("https://api.mdblist.com/lists/user"), true);
  assert.equal(mdblist.isMdblistApi("http://api.mdblist.com/lists/user"), false);
  assert.equal(mdblist.isMdblistApi("https://api.mdblist.com.example/lists/user"), false);
  assert.equal(mdblist.isMdblistApi("https://user@api.mdblist.com/lists/user"), false);
  assert.equal(mdblist.isMdblistApi("https://api.mdblist.com:8443/lists/user"), false);
  assert.equal(new URL(mdblist.myListsUrl("a+b/c&d")).searchParams.get("apikey"), "a+b/c&d");
});

test("selection keeps only lists this key owns, in MDBList order, capped", () => {
  for (const vector of fixture.selection) {
    assert.deepEqual(mdblist.effectiveShownLists(vector.stored, vector.available), vector.expected, vector.name);
  }
  for (const vector of fixture.storedSelection) {
    assert.deepEqual(mdblist.decodeShownLists(vector.raw), vector.expected, vector.raw);
  }
  assert.deepEqual(mdblist.decodeShownLists(null), []);
  assert.deepEqual(mdblist.decodeShownLists(mdblist.encodeShownLists([7, 3, 7])), [7, 3]);
});

test("copy is shared word for word and has no em or en dashes", () => {
  for (const [name, text] of Object.entries(fixture.copy)) {
    if (name === "kids") assert.equal(mdblist.MDBLIST_KIDS_MESSAGE, text);
    else if (name === "noLists") assert.equal(mdblist.MDBLIST_NO_LISTS_MESSAGE, text);
    else assert.equal(mdblist.mdblistFailureMessage(name), text, name);
  }
  for (const vector of fixture.quotaText) {
    assert.equal(mdblist.mdblistQuotaText({ limit: vector.limit, remaining: vector.remaining, resetEpochSeconds: null }), vector.expected);
  }
  for (const vector of fixture.itemCountText) {
    assert.equal(mdblist.mdblistItemCountText(vector.count), vector.expected);
  }
  const all = Object.keys(fixture.copy).map((name) => mdblist.mdblistFailureMessage(name) ?? "").concat(mdblist.MDBLIST_KIDS_MESSAGE, mdblist.MDBLIST_NO_LISTS_MESSAGE);
  assert.ok(all.every((text) => !/[\u2013\u2014]/.test(text)));
});

test("a resolved list becomes poster items with tt ids only", () => {
  const items = mdblist.listPosterItems(fixture.items.expectedEntries);
  assert.deepEqual(items.map((item) => item.id), ["tt2049403", "tt20782190", "tt7654321"]);
  assert.deepEqual(items.map((item) => item.type), ["movie", "series", "movie"]);
  assert.ok(items.every((item) => item.poster === `https://images.metahub.space/poster/medium/${item.id}/img`));
});

test("a request that never answers gives up after the timeout and reads as a network failure", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  assert.equal(mdblist.MDBLIST_REQUEST_TIMEOUT_MS, 20_000);
  let signal = null;
  const stalled = mdblist.fetchMyLists(KEY, (url, init) => {
    signal = init.signal ?? null;
    return new Promise((_resolve, reject) => init.signal?.addEventListener("abort", () => reject(new DOMException("timed out", "AbortError"))));
  });
  t.mock.timers.tick(mdblist.MDBLIST_REQUEST_TIMEOUT_MS);
  assert.equal((await stalled).failure, "network");
  assert.equal(signal?.aborted, true, "the stalled request is cancelled, not left open");

  // A transport that ignores the signal and never settles still gives up.
  const deaf = mdblist.fetchListItems(101, KEY, 150, () => new Promise(() => {}));
  t.mock.timers.tick(mdblist.MDBLIST_REQUEST_TIMEOUT_MS);
  assert.equal((await deaf).failure, "network");
});

test("one oversized detail ratings answer cannot replace a later valid read", async t => {
  const original = globalThis.fetch;
  t.after(() => { globalThis.fetch = original; });
  const root = { ratings: [{ source: "imdb", value: 8.5 }] };
  globalThis.fetch = async () => Response.json(root, { headers: { "content-length": "99999999" } });
  assert.equal(await mdblist.fetchRatings("tt1234567", "movie", KEY), null);
  globalThis.fetch = async () => Response.json(root);
  assert.deepEqual(await mdblist.fetchRatings("tt1234567", "movie", KEY), { imdb: 8.5 });
});

test("a list response with no finite complete body cannot be imported as a full selection", async t => {
  const original = globalThis.fetch;
  t.after(() => { globalThis.fetch = original; });
  let whole = 0, cancelled = 0;
  for (const headers of [{ "content-length": String(32 * 1024 * 1024) }, { "content-range": "bytes 0-1/320" }]) {
    globalThis.fetch = async () => {
      const answer = new Response(new ReadableStream({
        start(controller) { controller.enqueue(new TextEncoder().encode("[]")); },
        cancel() { cancelled++; },
      }), { headers });
      answer.text = async () => { whole++; return "[]"; };
      return answer;
    };
    const result = await mdblist.fetchMyLists(KEY);
    assert.deepEqual(result, { ok: false, failure: "badResponse" });
  }
  assert.equal(whole, 0);
  assert.equal(cancelled, 2);
  globalThis.fetch = async () => Response.json([]);
  assert.equal((await mdblist.fetchMyLists(KEY)).ok, true);
  globalThis.fetch = async () => new Response(null, { status: 401 });
  assert.equal((await mdblist.fetchMyLists(KEY)).failure, "invalidKey");
});
