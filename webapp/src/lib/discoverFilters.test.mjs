import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";

registerHooks({ resolve(specifier, context, next) {
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL)
    return { url: new URL(specifier + ".ts", context.parentURL).href, shortCircuit: true };
  return next(specifier, context);
} });
const { blankFilters, compileFilters, discoverFacts, chooseTitle } = await import("./discoverFilters.ts");
const film = { type: "movie", id: "tt123", name: "Midnight Café", description: "One summer at sea",
  genres: ["Adventure", "Drama", "Family", "Unshown"], imdbRating: "7.9", releaseInfo: "2020", runtime: "1h 42min",
  vote_count: 2400, releaseStage: "Theatrical", poster: "https://never.invalid/secret",
  videos: [{ title: "Secret" }], links: [{ name: "Secret" }], behaviorHints: { defaultVideoId: "secret" } };
const show = { ...film, type: "series", releaseInfo: "2019–2025", status: "Returning Series" };
const compile = (criteria, type = "movie") => compileFilters({ ...blankFilters(), ...criteria }, type);
const admits = (criteria, item = film) => compile(criteria, item.type).matches(discoverFacts(item));

test("Discover combines comma-separated phrases, literal matches, visible fields, genre, dates, rating, runtime and votes", () => {
  const spec = { all: " cafe\u0301, AT   SEA, café ", any: "Winter, summer", exclude: "Horror, crime",
    genre: "drama", minVotes: "2400", minRating: "7.9", minYear: "2020", maxYear: "2020",
    minMinutes: "102", maxMinutes: "102", stage: "Theatrical" };
  const filter = compile(spec);
  assert.equal(filter.matches(discoverFacts(film)), true);
  for (const changed of [{ all: "Café, ocean" }, { any: "rain, snow" }, { exclude: "adventure" },
    { all: "secret" }, { all: "unshown" }, { all: "tt123" }, { all: ".*" }, { genre: "dram" },
    { minVotes: "2401" }, { minRating: "8" }, { minYear: "2021", maxYear: "" },
    { maxMinutes: "101", minMinutes: "" }, { stage: "Home release" }])
    assert.equal(admits({ ...spec, ...changed }), false, JSON.stringify(changed));
  assert.equal(admits({ all: ".*" }, { ...film, name: ".*" }), true);
  assert.equal(admits({ minYear: "2019", maxYear: "2019" }, show), true);
});

test("only explicit, consistent facts qualify. A year, elapsed date or missing schedule never implies a release or series status", () => {
  const unknown = { ...film, vote_count: undefined, releaseStage: undefined, released: "2020-01-01", releaseInfo: "2020" };
  for (const stage of ["Announced", "Theatrical", "Home release"]) {
    assert.equal(admits({ stage }, unknown), false);
    assert.equal(admits({ stage }, { ...unknown, released: undefined, release_stage: stage }), true);
  }
  assert.equal(admits({ stage: "Theatrical" }, { ...film, release_stage: "digital" }), false);
  assert.equal(admits({ stage: "Home release" }, { ...unknown, releaseStage: "Digital" }), true);
  assert.equal(admits({ stage: "Home release" }, { ...unknown, status: "Released" }), false);
  assert.equal(admits({ status: "Returning" }, show), true);
  assert.equal(admits({ status: "Ended" }, { ...show, status: "Ended" }), true);
  for (const status of ["Canceled", "In Production", undefined, ["Ended"]])
    assert.equal(admits({ status: "Ended" }, { ...show, status }), false);
  assert.equal(admits({ status: "Returning" }, { ...show, seriesStatus: "Ended" }), false);
  for (const votes of [undefined, -1, 0.5, 1e26, "2e6", "2k", "20,00", "9.9", Infinity, true, { count: 5000 }])
    assert.equal(admits({ minVotes: "1" }, { ...unknown, votes }), false);
  assert.equal(admits({ minVotes: "2400" }, { ...unknown, imdbVotes: "2,400" }), true);
  assert.equal(admits({ minVotes: "100" }, { ...film, voteCount: 2450 }), false);
  assert.equal(admits({ minMinutes: "1" }, { ...unknown, runtime: "102" }), false);
  assert.equal(admits({ minRating: "1" }, { ...unknown, imdbRating: "83%" }), false);
  assert.equal(admits({ minYear: "1800" }, { ...unknown, releaseInfo: "2020?" }), false);
});

test("invalid criteria cannot silently widen a saved draw or cross types", () => {
  for (const value of [{ minVotes: "-1" }, { minVotes: "4.0" }, { minVotes: "999999999999999999" },
    { minRating: "10.1" }, { minMinutes: "200", maxMinutes: "120" }, { maxYear: "2020", minYear: "2021" },
    { status: "Ended" }, { stage: "Upcoming" }, { all: "a,,b" }, { exclude: " " + "," }, { all: "x".repeat(300) }])
    assert.equal(typeof compile(value).error, "string", JSON.stringify(value));
  assert.ok(compile({ stage: "Announced" }, "series").error);
  assert.equal(compile({}).matches(discoverFacts(show)), false);
});

test("rerolls skip only the previous match, including the first and last positions", () => {
  const many = ["a", "b", "c"];
  assert.equal(chooseTitle([], "a"), undefined);
  assert.equal(chooseTitle(["a"], "a"), "a");
  assert.equal(chooseTitle(many, "a", () => 0), "b");
  assert.equal(chooseTitle(many, "b", () => 0.9999), "c");
  assert.equal(chooseTitle(many, "c", () => 0), "a");
  assert.equal(chooseTitle(many, "other", () => 0.9999), "c");
});

test("saved phrase normalization is idempotent and contradictory release labels fail closed", () => {
  const first = compile({ any: "Wind， Rain,  Air, AIR" });
  assert.deepEqual(compile(first.values).values, first.values);
  assert.equal(admits({ stage: "Theatrical" }, { ...film, status: "In Production" }), false);
  assert.equal(admits({ stage: "Theatrical" }, { ...film, status: "Released" }), true);
  assert.equal(admits({ minVotes: "100" }, { ...film, imdb_votes: 2000 }), false);
});

test("channel dates respect offset instants, local days and conflicting evidence without inferring availability from public dates", () => {
  const now = Date.parse("2026-01-01T17:30:00Z");
  const stage = fields => discoverFacts({ ...film, releaseStage: undefined, ...fields }, now).stage;
  assert.equal(stage({ releaseStage: "Announced", released: "2025-10-01" }), null);
  assert.equal(stage({ releaseStage: "Announced", releaseDate: "2026-01-02T01:00:00+08:00" }), null);
  assert.equal(stage({ releaseStage: "Theatrical", homeReleaseDate: "2025-10-01" }), null);
  assert.equal(stage({ releaseStage: "Home release", homeReleaseDate: "2027-10-01" }), null);
  assert.equal(stage({ releaseStage: "Home release", theatricalReleaseDate: "2025-10-01", homeReleaseDate: "2024-10-01" }), null);
  assert.equal(stage({ released: "2025-01-01", status: "Released" }), null);
  assert.equal(stage({ releaseStage: "Home release", homeReleaseDate: "2025-02-29" }), null);
  assert.equal(stage({ releaseStage: "Home release", homeReleaseDate: "2022-01-01T12:00:00" }), null);
  assert.equal(stage({ theatricalReleaseDate: "2026-01-02T01:30:00+08:00" }), "Theatrical");
  assert.equal(stage({ theatricalReleaseDate: "2026-01-02T01:30:01+08:00" }), "Announced");
  assert.equal(stage({ theatricalReleaseDate: "2025-01-01", homeReleaseDate: "2027-01-01" }), "Theatrical");
  assert.equal(stage({ theatricalReleaseDate: "2025-01-01", homeReleaseDate: "2025-06-01" }), "Home release");
  const local = new Date(2026, 0, 2).getTime();
  const future = { ...film, releaseStage: undefined, homeReleaseDate: "2026-01-02" };
  assert.equal(discoverFacts(future, local - 1).stage, "Announced");
  assert.equal(discoverFacts(future, local).stage, "Home release");
});

test("canceled and rumored films cannot be announced or released, even with a stated channel or date", () => {
  const now = Date.parse("2026-06-01T12:00:00Z");
  for (const status of ["Canceled", "cancelled", "Rumored", "RUMOURED"]) {
    for (const facts of [{ releaseStage: "Announced" }, { releaseStage: "Home release" },
      { theatricalReleaseDate: "2026-05-15" }, { homeReleaseDate: "2027-02-15" }, { release_date: "2027-01-01" }]) {
      assert.equal(discoverFacts({ ...film, releaseStage: undefined, status, ...facts }, now).stage, null, status);
    }
  }
});

test("only a future exact generic premiere establishes an announcement, expiring at its stated instant", () => {
  const at = Date.parse("2026-06-01T12:00:00Z");
  for (const key of ["released", "releaseDate", "release_date"]) {
    const item = { ...film, releaseStage: undefined, [key]: "2026-06-01T14:00:00+02:00" };
    assert.equal(discoverFacts(item, at - 1).stage, "Announced");
    assert.equal(discoverFacts(item, at - 1).next, at);
    assert.equal(discoverFacts(item, at).stage, null);
    assert.equal(discoverFacts({ ...item, status: "Released" }, at - 1).stage, null);
    assert.equal(discoverFacts({ ...item, [key]: "2027" }, at - 1).stage, null);
  }
});

test("digital and physical releases have independent milestones, with contradictions checked per channel", () => {
  const at = Date.parse("2026-06-01T12:00:00Z");
  const stage = fields => discoverFacts({ ...film, releaseStage: undefined, ...fields }, at).stage;
  assert.equal(stage({ physicalReleaseDate: "2026-05-01" }), "Home release");
  assert.equal(stage({ physical_release_date: "2027-05-01" }), "Announced");
  assert.equal(stage({ physical_release_date: "2026-05-01", digitalReleaseDate: "2026-09-01" }), "Home release");
  assert.equal(stage({ physicalReleaseDate: "2026-09-01", digital_release_date: "2026-05-01" }), "Home release");
  assert.equal(stage({ physicalReleaseDate: "2027-01-01", releaseStage: "Home release" }), null);
  assert.equal(stage({ physicalReleaseDate: "2026-05-01", physical_release_date: "2027-05-01" }), null);
  assert.equal(stage({ theatricalReleaseDate: "2026-04-01", digitalReleaseDate: "2026-03-01", physicalReleaseDate: "2026-05-01" }), null);
  assert.equal(stage({ theatricalReleaseDate: "2026-04-01", physicalReleaseDate: "2026-03-01", digitalReleaseDate: "2026-05-01" }), null);
  assert.equal(stage({ physicalReleaseDate: "2026-02-01", releaseStage: "Theatrical" }), null);
  assert.equal(stage({ physicalReleaseDate: "2026-02-01", digitalReleaseDate: "2027-05-01", releaseStage: "Digital" }), null);
});

test("movie and series draws exclude live or scheduled titles, whether the flag is on the card or in its hints", () => {
  for (const title of [film, show]) {
    for (const flag of ["isLive", "live", "is_live", "hasScheduledVideos", "has_scheduled_videos"]) {
      for (const nested of [false, true]) {
        const flags = value => nested ? { behaviorHints: { [flag]: value } } : { [flag]: value };
        const label = [title.type, nested ? "hint" : "card", flag].join(" ");
        assert.equal(admits({}, { ...title, ...flags(true) }), false, label);
        assert.equal(admits({ minVotes: "10" }, { ...title, ...flags(true) }), false, label);
        assert.equal(admits({}, { ...title, ...flags(false) }), true, label);
      }
    }
  }
});

test("moods and taste presets use exact stated genres, season completion and exclusion evidence", () => {
  const title = { ...show, genres: ["Family", "Animation", "Anthology", "Anime"], status: "Ended" };
  const rules = { mood: "Upbeat", anime: "include", anthology: "include", likes: "Family, Comedy", dislikes: "Crime", status: "Ended" };
  assert.ok(admits(rules, title));
  for (const changes of [{ status: "Canceled" }, { status: undefined }, { genres: ["Family", "Anime"] },
    { genres: ["Family", "Anthology", "Anime series"] }, { genres: [...title.genres, "Crime"] }])
    assert.equal(admits(rules, { ...title, ...changes }), false);
  for (const rule of [{ anime: "exclude" }, { dislikes: "History" }, { anthology: "exclude" }])
    assert.equal(admits(rule, { ...title, genres: [] }), false);
  assert.equal(admits({ anime: "exclude" }, { ...title, genres: ["Animation"] }), true);
  for (const [mood, genre] of [["Tense", "Mystery"], ["Heartfelt", "Romance"], ["Imaginative", "Science Fiction"]]) {
    assert.ok(admits({ mood }, { ...title, genres: [genre] }));
    assert.equal(admits({ mood }, { ...title, genres: [genre + " anthology"] }), false);
  }
  for (const rule of [{ mood: "missing" }, { anime: "yes" }, { anthology: "no" }, { likes: "bad,,set" }])
    assert.ok(compile(rule).error);
});

test("offline shortcuts produce editable constraints or refuse an unsupported phrase, with no inferred facts", async () => {
  const { shortcutFilters, matchReason } = await import("./discoverFilters.ts");
  const shortcut = shortcutFilters("acclaimed completed series without anime", "series");
  assert.deepEqual(shortcut, { minRating: "7.5", minVotes: "1000", status: "Ended", anime: "exclude" });
  const applied = compile(shortcut, "series");
  const title = { ...show, status: "Ended", imdbRating: "7.5", vote_count: 1000 };
  assert.ok(applied.matches(discoverFacts(title)));
  assert.match(matchReason(applied.values, discoverFacts(title)), /Ended|7\.5/);
  for (const bad of [{ imdbRating: "7.4" }, { vote_count: 999 }, { vote_count: undefined }, { genres: ["Anime"] }])
    assert.equal(applied.matches(discoverFacts({ ...title, ...bad })), false);
  assert.deepEqual(shortcutFilters("something funny under 90 minutes", "movie"), { mood: "Upbeat", maxMinutes: "89" });
  assert.equal(shortcutFilters("completed series", "movie"), null);
  assert.equal(shortcutFilters("funny or secret mystery", "movie"), null);
  assert.equal(shortcutFilters("acclaimed by a friend", "movie"), null);
});

test("a contradictory IMDb alias cannot supply an acclaim score", () => {
  assert.equal(admits({ minRating: "7.5" }, { ...film, imdb_rating: "6.8" }), false);
  assert.equal(admits({ minRating: "7.5" }, { ...film, imdbScore: "unrated" }), false);
  assert.ok(admits({ minRating: "7.5" }, { ...film, imdb_rating: 7.9 }));
});

test("catalog keyword tags match exactly without changing legacy phrase searches or inferring a missing exclusion", () => {
  const tags = { ...film, keywords: ["Time travel", { name: "Space Opera" }], links: [{ category: "Keyword", name: "Near future" }] };
  for (const keywordIn of ["TIME TRAVEL", "space  opera", "near future", "rain, time travel"]) {
    assert.ok(admits({ keywordIn, keywordOut: "Crime" }, tags));
  }
  assert.equal(admits({ keywordIn: "time" }, tags), false);
  assert.equal(admits({ keywordOut: "space opera" }, tags), false);
  assert.equal(admits({ keywordOut: "crime" }, film), false);
  assert.equal(admits({ keywordIn: "secret" }, film), false);
  assert.equal(admits({ all: "time travel" }, tags), false);
  for (const keywords of [["https://never.invalid/secret"], [{ name: "token=secret" }], [4], [null]])
    assert.equal(admits({ keywordOut: "drama" }, { ...film, keywords }), false);
});
