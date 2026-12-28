import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";

registerHooks({ resolve(specifier, context, next) {
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL)
    return { url: new URL(specifier + ".ts", context.parentURL).href, shortCircuit: true };
  return next(specifier, context);
} });
const { catalogueFacts, browseSelection, browseMatcher, groupChoices } = await import("./catalogueIndex.ts");
const now = Date.UTC(2026, 6, 30, 12);
const film = { type: "movie", id: "tt34", name: "Étoile" };
const facts = fields => catalogueFacts({ ...film, ...fields }, true);
const select = (criteria, fields) => browseMatcher({ ...browseSelection(), ...criteria }, now)(facts(fields));

test("the last 30 UTC calendar days keep added, released and unknown evidence independent", () => {
  const old = "2026-06-30", recent = "2026-07-01";
  for (const [key, other] of [["added", "released"], ["released", "added"]]) {
    const matches = (value, extra = {}, option = "Recent") =>
      select({ [key]: option }, { [key]: value, ...extra });
    assert.ok(matches(recent, { [other]: old }));
    assert.ok(matches("2026-07-01T01:00:00+01:00"));
    assert.ok(!matches("2026-06-30T23:59:59Z"));
    assert.ok(matches(new Date(now).toISOString()));
    assert.ok(!matches(old, { [other]: recent }));
    assert.ok(!matches(new Date(now + 1).toISOString()));
    for (const value of [null, undefined, "2026", "2026-02-30", "2026-07-30T08:00:00", "2026-07-01T08:00:00+14:30", true, 1, {}]) {
      assert.ok(matches(value, { [other]: recent, releaseInfo: "2026" }, "Unknown"));
      assert.ok(!matches(value, { [other]: recent }));
    }
  }
  assert.ok(select({ added: "Recent", released: "Unknown" }, { addedAt: recent, releaseInfo: "2026" }));
  assert.ok(select({ released: "Recent", added: "Unknown" }, { release_date: recent }));
  assert.ok(select({ added: "Unknown", released: "Unknown" },
    { added: old, dateAdded: recent, released: recent, releaseDate: old }));
});

test("played evidence is explicit even for sparse, conflicting or partial history", () => {
  for (const metadata of [{}, { progress: 0 }, { watched: "false" }, { playCount: 0 }, { videos: [] },
    { userData: { Played: 1 } }, { played: true, watched: false }, { watched: true, isPlayed: "true" }]) {
    assert.ok(select({ played: "Unknown" }, metadata));
    assert.ok(!select({ played: "Unwatched" }, metadata));
  }
  assert.ok(select({ played: "Played" }, { played: true }));
  assert.ok(select({ played: "Unwatched" }, { watched: false }));
  assert.ok(select({ played: "Unwatched" }, { userData: { Played: false } }));
});

test("a large Unicode index keeps distinct initials and counts each title once per stated genre", () => {
  const rows = Array.from({ length: 6000 }, (_, i) => facts({ name: ["E\u0301toile", "Éclair", "東京", "한글", "𐐨𐐩", "7 days", "🚀"][i % 7],
    genres: ["Music", "MUSIC", "Films", "Drama", "Noir", "https://private.invalid", "token=hidden"] }));
  const { initials, genres } = groupChoices(rows);
  assert.deepEqual(new Set(initials.keys()), new Set(["E", "東", "한", "𐐀", "#"]));
  assert.equal(initials.get("E"), 1715);
  assert.equal(initials.get("#"), 1714);
  assert.equal(genres.get("Music"), 6000);
  assert.equal(genres.size, 4);
  assert.ok(select({ title: " ＥTOILE ", genre: "Noir" }, { genres: ["Music", "Films", "Drama", "NOIR"] }));
  assert.ok(!select({ title: "needle" }, { id: "needle", description: "Needle", links: [{ name: "Needle" }] }));
});

test("index only safe labels as displayed, keeping provider values intact", () => {
  const item = { ...film, name: "&Eacute;toile", detailCredits: {
    cast: [{ name: "Ren&eacute; Test" }], directors: [], writers: ["token&equals;private"],
  }, genres: ["Bearer synthetic-marker", "Sci-fi &amp; Fantasy", "abcdefghijklmnopqrstuvwxyz1234567890"] };
  const result = catalogueFacts(item, true);
  assert.equal(result.initial, "E");
  assert.deepEqual(result.genres, [["sci-fi & fantasy", "Sci-fi & Fantasy"]]);
  assert.deepEqual(result.credits.Cast, ["rene test"]);
  assert.deepEqual(result.credits.Writer, []);
  assert.equal(item.name, "&Eacute;toile");
});
