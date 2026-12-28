import assert from "node:assert/strict";
import test from "node:test";
import "./auth-adoption.fixtures.mjs";
const { familyCatalog, familySource, rankFamily, familyLimit } = await import("./familyPicker.ts");

const film = (id, fields = {}) => ({ type: "movie", id, name: "Film " + id, ...fields });
const vote = (fields = {}) => ({ likes: [], avoids: [], minutes: null, age: null, era: "any", ...fields });
function familyPool(rows, type, excluded) {
  const catalogue = familyCatalog(type);
  catalogue.append(rows);
  return catalogue.titles(excluded);
}
const pool = rows => familyPool(rows, "movie", () => false);
const order = (rows, votes = [vote(), vote()], relax = false) =>
  rankFamily(pool(rows), votes, relax).map(pick => pick.title.id);

test("one mood per viewer breaks ties without overriding stronger preferences or limits", () => {
  const rows = [film("calm", { genres: ["Drama"] }), film("fun", { genres: ["Comedy", "Family"] }),
    film("trip", { genres: ["Adventure"] }), film("tense", { genres: ["Mystery"] })];
  const happy = vote({ mood: "upbeat" });
  assert.deepEqual(order(rows, [happy, vote()]), ["fun", "calm", "trip", "tense"]);
  assert.deepEqual(rankFamily(pool(rows), [happy, vote()])[0].matches, [["Upbeat · Comedy"], []]);
  assert.equal(order(rows, [happy, vote({ mood: "heartfelt" })])[0], "calm");
  assert.equal(order(rows, [happy, vote({ likes: ["Mystery"] })], true)[0], "tense");
  assert.ok(!order(rows, [happy, vote({ avoids: ["Comedy"] })], true).includes("fun"));
  assert.equal(order(rows, [vote({ mood: "adventurous" }), vote()])[0], "trip");
  assert.equal(order(rows, [vote({ mood: "suspenseful" }), vote()])[0], "tense");
  assert.deepEqual(order(rows, [vote({ mood: "constructor" }), vote()]), order(rows));
});

test("each person gets equal weight and a reason, even when one chooses many genres", () => {
  const votes = [vote({ likes: ["Drama", "Action", "History", "Comedy"], era: "recent" }),
    vote({ likes: ["Adventure"], era: "earlier" })];
  const rows = [film("first", { genres: ["Drama", "History", "Action", "Comedy"], releaseInfo: "2023" }),
    film("both", { links: [{ category: "Genres", name: "drama" }], genres: ["Adventure"], releaseInfo: "2006" }),
    film("none", { genres: ["Horror"] })];
  const [pick] = rankFamily(pool(rows), votes);
  assert.equal(pick.title.id, "both");
  assert.deepEqual(pick.matches, [["Drama"], ["Adventure", "Before 2010"]]);
  assert.deepEqual(order(rows, votes, true), ["both", "first", "none"]);
  assert.deepEqual(order(rows, votes.slice(0, 1)), []);
  assert.deepEqual(order(rows, Array(7).fill(vote())), []);
  assert.deepEqual(order(rows, Array(6).fill(vote())), ["first", "both", "none"]);
});

test("only an explicit relaxation can drop a like and it never drops an avoid, time or age limit", () => {
  const votes = [vote({ likes: ["Comedy"], age: 13, minutes: 100 }), vote({ avoids: ["Drama"], minutes: 90 })];
  const facts = { runtime: "90 min", certification: "PG-13", genres: ["Action"] };
  const rows = [film("ok", facts), film("long", { ...facts, runtime: "91 min" }),
    film("older", { ...facts, certification: "15" }), film("unknown"),
    film("veto", { ...facts, links: [{ category: "genre", name: "DRAMA" }] }),
    film("missing-genre", { ...facts, genres: undefined })];
  assert.deepEqual(order(rows, votes), []);
  assert.deepEqual(order(rows, votes, true), ["ok"]);
});

test("time and age require explicit, valid, agreeing evidence including links, duplicate cards and a zero ceiling", () => {
  const facts = { runtime: "1h 30m", ageRating: "G", runtimeMinutes: 90 };
  const valid = film("links", { links: [{ category: "Duration", name: "90 minutes" }, { category: "MPAA rating", name: "G" }] });
  const rows = [valid, film("canonical", facts), film("canonical", facts), film("dupe", facts),
    film("dupe", { ...facts, ageRating: 15 }), film("time", facts), film("time", { ...facts, runtime: "12 min" }),
    ...[{}, { runtime: "90" }, { runtime: "1:30" }, { runtime: "0 min" }, { runtime: "1h60m" },
      { runtime: 90 }, { duration: "1 min" }, { runtimeMinutes: -90 }, { runtimeMinutes: 12.5 },
      { ageRating: "" }, { certification: "NR" }, { ageRating: "0+ and 18+" }, { ageRating: null },
      { contentRating: "PG" }, { ageRating: 1 }, { ageRating: -1 }, { ageRating: 0.5 },
      { links: [{ category: "Age Rating", name: "15" }] }, { links: [{ category: "runtime", name: 42 }] }]
      .map((value, i) => film("bad" + i, i === 0 ? { imdbRating: "0" } : { ...facts, ...value }))];
  assert.deepEqual(order(rows, [vote({ age: 0 }), vote({ minutes: 90 })]), ["links", "canonical"]);
  assert.deepEqual(order([film("no-facts")]), ["no-facts"]);
});

test("sensitive, hidden, region-blocked, private or live rows never enter the pool or contribute genres", () => {
  const rows = [{ adult: true }, { behaviorHints: { adult: true } }, { behaviorHints: { isLive: true } },
    { behaviorHints: { hasScheduledVideos: true } }, { type: "series" }, { type: "tv" },
    { sensitive: true }, { hidden: true }, { dismissed: true }, { regionBlocked: true }, { available: false },
    { allowedRegions: ["XX"] }, { name: "https://example.invalid/key=private" }, { id: "magnet:?xt=x" },
    { genres: ["Adult"] }, { certification: "NC-17" }, { links: [{ category: "genre", name: "XXX" }] }]
    .map((value, i) => film(String(i), value));
  rows.push(film("excluded"), film("ok"));
  const result = familyPool(rows, "movie", item => item.id === "excluded");
  assert.deepEqual(result.map(item => item.id), ["ok"]);
});

test("series must state an episode length to satisfy a time limit", () => {
  const shows = familyPool([{ type: "series", id: "a", name: "Ambiguous", runtime: "45 min" },
    { type: "series", id: "b", name: "Explicit", episodeRuntimeMinutes: 45 }], "series", () => false);
  assert.deepEqual(rankFamily(shows, [vote({ minutes: 45 }), vote()]).map(p => p.title.id), ["b"]);
});

test("large catalogues are bounded before row access, metadata parsing, hiding checks and ranking", () => {
  let reads = 0, checks = 0;
  const rows = new Proxy({ length: 1000000 }, { get(target, key) {
    if (key === "length") return target.length;
    if (++reads > 256) throw Error("inspected outside the bounded pool");
    return film(String(key), { genres: ["Drama"] });
  } });
  const titles = familyPool(rows, "movie", () => { checks++; return false; });
  assert.equal(reads, familyLimit);
  assert.equal(checks, familyLimit);
  assert.equal(rankFamily(titles, Array(6).fill(vote({ likes: ["Drama"] }))).length, familyLimit);
});

test("an avoid also covers common genre aliases and conflicting durations expressed in other units", () => {
  const rows = [
    film("science", { genres: ["Science Fiction"] }), film("compact", { genres: ["SciFi"] }),
    film("alias", { genre: "Sci-Fi", genres: ["Action"] }),
    film("long", { runtime: "90 min", durationMs: 6100000, genres: ["Action"] }),
    film("unrated", { ageRating: "G", content_rating: "12", genres: ["Action"] }),
    film("good", { genres: ["Action"] }),
  ].map(item => ({ runtime: "90 min", ageRating: "G", ...item }));
  assert.deepEqual(order(rows, [vote({ age: 0, minutes: 90 }), vote({ avoids: ["Sci-Fi"] })]), ["good"]);
});

test("an episode length cannot override contradictory series time or an invalid participant ceiling", () => {
  const show = { type: "series", name: "Show", id: "s1", episodeRuntimeMinutes: 42, ageRating: "G" };
  const titles = familyPool([{ ...show, runtime: "2 hours" }, { ...show, id: "s2" }], "series", () => false);
  assert.deepEqual(rankFamily(titles, [vote({ minutes: 45 }), vote()]).map(p => p.title.id), ["s2"]);
  assert.deepEqual(rankFamily(titles, [vote({ age: NaN }), vote()]), []);
  assert.deepEqual(rankFamily(titles, [vote({ minutes: NaN }), vote()]), []);
});

test("private and personalised feed names and IDs never supply group titles", () => {
  const labels = ["My List", "My Favorites", "My Watchlist", "Recommendations for Viewer", "Recently Played",
    "Recently Watched", "Watch history", "Your Library", "My Downloads", "your-favourites", "myList",
    "Your saved shows", "my.downloads", "based on your viewing", "for_you", "RecentlyPlayed"];
  for (const name of labels) {
    assert.equal(familySource({ id: "self", name }), false, name);
    assert.equal(familySource({ id: name, name: "Browse" }), false, name);
  }
  assert.ok(familySource({ id: "history", name: "History" }));
  assert.ok(familySource({ id: "mythology", name: "Family adventures" }));
});

test("explicit adverse links or unclear restrictions are never overridden by favourable fields", () => {
  const labels = [["adult", "yes"], ["Is Adult", "true"], ["nsfw", "1"], ["sensitive", "true"],
    ["private", "yes"], ["hidden", "1"], ["restricted", "unknown"], ["dismissed", true],
    ["region blocked", "yes"], ["available_in_region", "false"], ["available", "no"], ["visible", 0],
    ["allowed countries", "GB"], ["adult content", "yes"]];
  const rows = labels.map(([category, name], i) => film("unsafe" + i, {
    adult: false, certification: "G", available: true, links: [{ category, name }],
  }));
  rows.push(film("safe", { links: [{ category: "adult", name: "no" }, { category: "available", name: "yes" }] }));
  assert.deepEqual(order(rows), ["safe"]);
});

test("compound genres match each individual like and veto, including when likes are relaxed", () => {
  const rows = [film("action", { genres: ["Action & Adventure"] }),
    film("fantasy", { links: [{ category: "genre", name: "Sci-Fi & Fantasy" }] }),
    film("both", { genre: "Adventure and Science Fiction" }),
    film("alias", { genres: ["Sci‑Fi + Fantasy"] }), film("other", { genres: ["Drama"] })];
  assert.deepEqual(order(rows, [vote({ avoids: ["Action"] }), vote({ avoids: ["Sci-Fi"] })], true), ["other"]);
  assert.deepEqual(order(rows, [vote({ likes: ["Adventure"] }), vote({ likes: ["Sci-Fi"] })]), ["both"]);
});

test("an explicit catalogue or hint denial also outranks the public feed label", () => {
  const links = [{ category: "adult", name: "yes" }];
  assert.equal(familySource({ id: "popular", links }), false);
  assert.equal(familySource({ id: "popular", behaviorHints: { links } }), false);
  assert.equal(familySource({ id: "popular", links: [{ category: "adult", name: "no" }] }), true);
  assert.deepEqual(order([film("blocked", { behaviorHints: { links } })]), []);
});

test("visibility flags keep their meaning in rows, hints, links and catalogues under common provider spellings", () => {
  const flags = { isNSFW: true, regionAvailable: false, unavailable: true, live: true,
    is_nsfw: true, "REGION-AVAILABLE": false, is_unavailable: true, LIVE: true, isRestricted: true,
    isBlocked: true, isVisible: false, isRegionBlocked: true, adult_only: true, isLiveStream: true,
    geo_available: false, blocked_countries: ["GB"], adultContent: "unknown" };
  for (const [key, value] of Object.entries(flags)) {
    for (const fields of [{ [key]: value }, { behaviorHints: { [key]: value } },
      { behavior_hints: { [key]: value } }, { links: [{ category: key, name: String(value) }] }]) {
      assert.deepEqual(order([film("blocked", fields)], [vote(), vote()], true), [], JSON.stringify(fields));
      assert.equal(familySource({ id: "top", ...fields }), false, JSON.stringify(fields));
    }
  }
  assert.deepEqual(order([film("ok", { isNSFW: false, regionAvailable: true, live: false, unavailable: false })]), ["ok"]);
});

test("adult certificates are excluded without a limit and alternate or invalid age evidence never relaxes a limit", () => {
  for (const rating of ["R18", "R-18", "R18+", "R 18", "X18+", "18A", "NC-17", "TV-MA", "18+", "X", 18]) {
    for (const fields of [{ ageRating: rating }, { content_rating: rating }, { behaviorHints: { certification: rating } },
      { links: [{ category: "MPAA rating", name: rating }] }]) {
      assert.deepEqual(order([film("blocked", fields)]), [], JSON.stringify(fields));
    }
  }
  const conflicting = [{ AGE_RATING: 14 }, { "Content-Rating": "unknown" }, { behaviorHints: { ageRating: "PG" } }];
  assert.deepEqual(order(conflicting.map((fields, i) => film(String(i), { certification: "G", ...fields })),
    [vote({ age: 0 }), vote()]), []);
});

test("an unrecognised restriction cannot turn a supported positive field into a safe result", () => {
  for (const key of ["isNsfwContent", "geoFence", "regionAvailability", "allowedInCountry", "isAdultRated",
    "familySafe", "liveOnly", "visibleInRegion", "regionLock", "availabilityRestriction", "restrictedToMarkets"]) {
    const fields = { visible: true, available: true, ageRating: "G", [key]: "unknown" };
    assert.deepEqual(order([film("blocked", fields)]), [], key);
    assert.deepEqual(order([film("blocked", { links: [{ category: key, name: "unknown" }] })]), [], key);
  }
  assert.deepEqual(order([film("ordinary", { country: "GB", releaseInfo: "2024", imdbRating: "8.3" })]), ["ordinary"]);
});

test("typed aliases share vetoes and votes while retaining the first route and unrelated opaque IDs", () => {
  const row = (id, fields) => film(id, { name: "The title", ...fields });
  const a = row("tmdb:movie:77", { certification: "G" });
  const b = row("tmdb:77", { certification: "G" });
  assert.deepEqual(order([a, b, row("unrelated")]), [a.id, "unrelated"]);
  for (const denial of [{ certification: "R" }, { behaviorHints: { isScheduled: true } },
    { links: [{ category: "region available", name: "no" }] }, { hidden: true }]) {
    for (const rows of [[a, { ...b, ...denial }], [{ ...b, ...denial }, a]]) assert.deepEqual(order(rows), []);
  }
  const denied = item => item.id === "tmdb:show:77";
  const series = [{ ...row("tmdb:tv:77"), type: "series" }];
  assert.deepEqual(familyPool(series, "series", denied), []);
  assert.equal(familyPool([a], "movie", denied).length, 1);
});

test("contradictory release or maturity evidence and schedules cannot be relaxed", () => {
  const rows = [{ scheduled: true }, { behaviorHints: { isScheduled: true } },
    { releaseInfo: "2010", release_date: "2021-01-01" }, { releaseInfo: "2021", year: 2008 },
    { ageRating: "G", behaviorHints: { maturityRating: "R" } },
    { certification: "G", links: [{ category: "Age Rating", name: "15" }] }]
    .map((fields, i) => film("bad" + i, fields));
  assert.deepEqual(order([...rows, film("ok", { releaseInfo: "2008", releaseDate: "2008-01-01" })],
    [vote(), vote()], true), ["ok"]);
});

test("the picker rejects future releases and keeps case-sensitive opaque identifiers distinct", () => {
  const future = String(new Date().getUTCFullYear() + 5);
  const rows = [film("future", { releaseInfo: future }), film("dated", { releaseDate: future + "-01-01" }),
    film("Custom:ABC"), film("Custom:abc"), film("held"), film("held", { released: future })];
  assert.deepEqual(order(rows), ["Custom:ABC", "Custom:abc"]);
});
