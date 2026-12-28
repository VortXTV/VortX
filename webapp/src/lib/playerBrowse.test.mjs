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

test("the current film's larger story is immediately browsable offline and opens only its own films", async () => {
  const previous = globalThis.fetch;
  let calls = 0, current = true;
  globalThis.fetch = async () => { calls++; throw new Error("No service needed"); };
  try {
    const controller = new AbortController();
    const model = { item: { type: "movie", id: "tmdb:movie:1726" }, current: () => current, metadataKey: () => "test" };
    const catalog = browseCatalog(model, controller.signal);
    const order = await catalog.group();
    assert.ok(order, "a known movie should not need an online collection");
    assert.equal(order.active, "tt0371746");
    assert.match(order.name, /Marvel/);
    assert.equal(order.parts[0].id, "tt0458339");
    assert.equal(order.parts[2].id, order.active);
    assert.equal((await catalog.resolve(order.parts[0])).name, "Captain America: The First Avenger");
    assert.equal(await catalog.resolve({ id: "tt2911666", type: "movie" }), null);
    assert.equal(await catalog.resolve({ id: "tt0458339", type: "series" }), null);
    assert.equal(await catalog.resolve({ id: "tmdb:1", type: "movie" }), null);
    assert.equal(calls, 0);
    current = false;
    assert.equal(await catalog.group(), null);
    assert.equal(await catalog.resolve(order.parts[1]), null);
    current = true;
    controller.abort();
    assert.equal(await catalog.group(), null);
  } finally { globalThis.fetch = previous; }
});

test("film guides cover each movie once in both orders, accept both aliases and exclude duplicates from recommendations", async () => {
  const { filmOrder } = await import("./filmOrder.ts");
  const { default: guides } = await import("./filmOrders.json", { with: { type: "json" } });
  const seen = new Set();
  assert.ok(guides.length >= 8);
  for (const guide of guides) {
    assert.deepEqual(guide.films.map(f => f.story).sort((a,b) => a-b), guide.films.map((_, i) => i+1));
    for (const [i, film] of guide.films.entries()) {
      assert.match(film.imdb, /^tt\d{5,12}$/);
      assert.ok(Number.isSafeInteger(film.tmdb) && film.tmdb > 0 && film.title.trim());
      assert.ok(film.year >= (guide.films[i-1]?.year ?? 1900));
      for (const id of [film.imdb, "tmdb:" + film.tmdb, "tmdb:movie:" + film.tmdb]) {
        assert.ok(!seen.has(id), id);
        seen.add(id);
        const item = { type: "movie", id };
        assert.equal(filmOrder(item).parts[film.story - 1].id, film.imdb);
        assert.equal(filmOrder(item, true).parts[i].id, film.imdb);
        assert.equal(filmOrder({ ...item, type: "series" }), null);
      }
    }
  }
  assert.ok(seen.size > 300);
  for (const id of ["tmdb:tv:1726", "tmdb:01726", "kitsu:1726", "tt0371746:1:1", "tt0371746\n", "tt0000000"]) {
    assert.equal(filmOrder({ id, type: "movie" }), null);
  }
  const current = { type: "movie", id: "tt0371746", name: "Iron Man" };
  const another = { ...current, id: "tt2911666", name: "John Wick" };
  const duplicate = { ...current, id: "tmdb:movie:1771", name: "Captain America" };
  assert.deepEqual(relatedTitles(current, [current, another, duplicate], filmOrder(current).parts), [another]);
});

test("movie guides count completed films once and do not carry them between viewers", async () => {
  const { filmOrder } = await import("./filmOrder.ts");
  const item = {id:"tmdb:1726",type:"movie"};
  const first = filmOrder(item, false, new Set(["tt0371746", "tmdb:1726", "tmdb:movie:1771", "tt2911666"]));
  assert.deepEqual([...first.completed].sort(), ["tt0371746","tt0458339"]);
  assert.equal(filmOrder(item, true).completed, null);
  assert.equal(filmOrder(item, true, new Set()).completed.size, 0);
  let reads = 0;
  const watched = () => { reads++; return new Set(["tmdb:1726"]); };
  assert.equal(filmOrder({ id:"tt0000001", type:"movie" }, false, watched), null);
  assert.equal(reads, 0);
  assert.equal(filmOrder(item, false, watched).completed.size, 1);
  assert.equal(reads, 1);
});

test("only an admitted current film guide may read viewer completions", async () => {
  for (const state of ["unknown", "stale", "aborted", "current"]) {
    const controller = new AbortController();
    if (state === "aborted") controller.abort();
    let reads = 0;
    const catalog = browseCatalog({
      item: { type: "movie", id: state === "unknown" ? "tt0000000" : "tt0371746" },
      current: () => state !== "stale", metadataKey: () => "",
      watchedMovies: () => { reads++; return new Set(["tmdb:1726"]); },
    }, controller.signal);
    const group = await catalog.group();
    assert.equal(!!group, state === "current");
    if (group) assert.deepEqual([...group.completed], ["tt0371746"]);
    assert.equal(reads, state === "current" ? 1 : 0);
  }
});

test("collection artwork keeps the real backdrop, rejects malformed paths, and retains a fallback poster", () => {
  const parts = [{ ...first, backdrop_path: "/one-wide.jpg" }, { ...now, backdrop_path: "/../bad.png" }];
  const group = movieGroup({ parts }, 2);
  assert.equal(group.parts[0].background, "https://image.tmdb.org/t/p/w500/one-wide.jpg");
  assert.equal(group.parts[0].poster, "https://image.tmdb.org/t/p/w342/one.jpg");
  assert.equal(group.parts[1].background, undefined);
});

test("the title pane has one quarter-strength accent layer, local ink and an opaque accessibility fallback", async () => {
  const { readFileSync } = await import("node:fs");
  const css = readFileSync(new URL("../styles/playerBrowse.css", import.meta.url), "utf8");
  assert.match(css, /\.pb-titles\s*\{[^}]*background:\s*transparent/);
  assert.match(css, /\.pb-titles \.pb-panel\s*\{[^}]*background: color-mix\(in srgb, var\(--accent\) 25%, transparent\)/);
  assert.match(css, /\.pb-titles \.pb-header\s*\{[^}]*background:\s*transparent/);
  assert.match(css, /\.pb-titles button\s*\{[^}]*text-shadow: var\(--glass-ink\)/);
  assert.match(css, /prefers-reduced-transparency: reduce[^{]*\{\s*\.pb-titles \.pb-panel\s*\{[^}]*background: var\(--bg\)/);
  assert.match(css, /\.pb-landscape \.pb-art\s*\{[^}]*aspect-ratio: 16\/9/);
});

test("the HTML video stage cannot override the drawer's local ink with the source chooser reset", async () => {
  const { readFileSync } = await import("node:fs");
  const css = readFileSync(new URL("../styles/playerBrowse.css", import.meta.url), "utf8");
  assert.doesNotMatch(css, /\.pl-stage \.pb-overlay button\s*\{\s*text-shadow: none/);
  assert.match(css, /\.pb-titles \.pb-card\s*\{[^}]*box-shadow: none/);
});

test("the desktop shell hides the native Back button and title while its controls are inert", async () => {
  const { readFileSync } = await import("node:fs");
  const css = readFileSync(new URL("../styles/playerBrowse.css", import.meta.url), "utf8");
  const hidden = /#player > :is\(([^)]+)\)\[inert\]\s*\{ visibility: hidden;/.exec(css);
  for (const selector of [".player-close", ".player-title", ".native-transport", ".pb-opener", ".pb-sources-btn"]) {
    assert.ok(hidden?.[1].split(", ").includes(selector), selector);
  }
});

test("player text is decoded before privacy screening, leaving a literal filename and intact episode boundaries", () => {
  assert.deepEqual(sourceLines(["Film &amp;amp; Co", "h&#116;tps&#58;//private.invalid", "A&#117;thorization&#58;",
    "private-value", "Dolby &#x26; Stereo"], "Film&amp;Co.mkv"), ["Film & Co", "Dolby & Stereo", "Film&amp;Co.mkv"]);
  assert.equal(episodePreview("Caf&eacute; &amp; Bar at noon today"), "Café & Bar at noon…");
});
