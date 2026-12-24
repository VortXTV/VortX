import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";

registerHooks({ resolve(specifier, context, next) {
  if (/^\.\/[\w-]+$/.test(specifier) && context.parentURL) {
    return { url: new URL(specifier + ".ts", context.parentURL).href, shortCircuit: true };
  }
  return next(specifier, context);
} });
const { browseCatalog, browseIndex, episodePreview, movieGroup, rating, relatedTitles, sourceLines } = await import("./playerBrowse.ts");
const { seriesEpisodes } = await import("./series.ts");

test("five words, only an actual truncation gets an ellipsis", () => {
  assert.equal(episodePreview(), "");
  assert.equal(episodePreview("One two  three\nfour five "), "One two three four five");
  assert.equal(episodePreview("One two three four five six"), "One two three four five…");
  assert.equal(episodePreview("🌕".repeat(60)), "🌕".repeat(56) + "…");
});

test("open on the next aired episode with earlier episodes to the left and unambiguous scores", () => {
  const data = seriesEpisodes("tt1234567", [
    { id: "next", season: 2, episode: 1, imdbRating: "8.7" },
    { id: "scheduled", season: 2, episode: 2, released: "2999-01-01", rating: "bad" },
    { id: "now", season: 1, episode: 2, rating: "12" }, { id: "older", season: 1, episode: 1 },
  ], "original");
  const menu = browseIndex(data, data[2]);
  assert.deepEqual(menu.episodes.map(ep => ep.id), ["older", "now", "next", "scheduled"]);
  assert.deepEqual(menu.seasons, [1, 2]);
  assert.equal(menu.anchor, 2);
  assert.equal(browseIndex(data, data[0]).anchor, 2);
  assert.equal(rating(menu.episodes[2].rating), "8.7");
  for (const invalid of [data[2].rating, data[1].rating, null, -1, 0, "N/A", Infinity]) assert.equal(rating(invalid), "");
});

test("show useful release info without addresses or split credentials", () => {
  const detail = ["Source HD", "Movie.2025.1080p.WEB-DL.H265.mkv", "English • 5.1", "📁 5 GB"];
  const hidden = ["https://private.test/route", "a@b.dev", "query=key", "Cookie:", "redacted", "Authorization:\nbad",
    "token", "value", "magnet:?xt=abc", "a".repeat(64), "payload with \u202econtrol", "x:04:05:06:07:08:66"];
  assert.deepEqual(sourceLines([...detail, ...hidden, detail[0], null]), detail);
});

const now = { id: 2, title: "Two", release_date: "2011-01-02" };
const first = { id: 1, title: "One", release_date: "2010-01-01", poster_path: "/one.jpg" };
test("only a real collection containing the movie precedes recommendations", () => {
  const group = { name: "One and Two", parts: [now, first, first, { ...first, id: 3, adult: true },
    { ...now, id: 4, release_date: "2999-01-01" }, { ...first, id: 5, release_date: "bad" }] };
  const result = movieGroup(group, 2);
  assert.deepEqual(result.parts.map(x => x.id), ["tmdb:1", "tmdb:2"]);
  assert.equal(result.active, "tmdb:2");
  assert.equal(movieGroup(group, 3), null);
  assert.equal(movieGroup({ parts: [now] }, 2), null);
  const suggestion = { type: "movie", name: "More", id: "other" };
  const choices = [suggestion, suggestion, { ...suggestion, id: "stream", live: true }, { ...suggestion, id: "https://bad" }, first];
  assert.deepEqual(relatedTitles(result.parts[1], [...choices, ...result.parts], result.parts), [suggestion]);
});

test("optional metadata stays on the fixed origin and late results cannot revive a closed drawer", async t => {
  const calls = [];
  const abort = new AbortController();
  let reply;
  const model = { item: { type: "movie", id: "tt1234567" }, current: () => !abort.signal.aborted, metadataKey: () => "" };
  t.mock.method(globalThis, "fetch", async (url, opts) => {
    assert.equal(opts.credentials, "omit");
    assert.equal(opts.redirect, "error");
    assert.equal(opts.referrerPolicy, "no-referrer");
    assert.equal(opts.headers.Authorization, "Bearer test-only");
    calls.push(url);
    return new Promise(resolve => { reply = resolve; });
  });
  assert.equal(await browseCatalog(model, abort.signal).group(), null);
  assert.equal(calls.length, 0);
  model.metadataKey = () => "test-only";
  const delayed = browseCatalog(model, abort.signal).group();
  assert.deepEqual(calls, ["https://api.themoviedb.org/3/find/tt1234567?external_source=imdb_id"]);
  abort.abort();
  reply(Response.json({ movie_results: [{ id: 2 }] }));
  assert.equal(await delayed, null);
  assert.equal(calls.length, 1);
});
