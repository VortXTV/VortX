import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

// Links that open VortX: the web twin of VortXLink.swift and Android's VortXDeepLinks. Every case comes from the
// shared vectors file, so the web app, Apple and Android read and write the same links.

const vectors = JSON.parse(
  readFileSync(new URL("../../../scripts/tests/fixtures/vortx-link-vectors.json", import.meta.url), "utf8"),
);
const link = await import("./vortxLink.ts");

/** The fixture's shape for a parsed link, so a twin value compares field by field. */
const asFixture = (value) => value && ({
  type: value.type, id: value.id, season: value.season, episode: value.episode, t: value.startSeconds, play: value.play,
});
const fromFixture = (value) => ({
  type: value.type, id: value.id, season: value.season, episode: value.episode, startSeconds: value.t, play: value.play,
});

test("the vectors file is the one this twin reads", () => {
  assert.equal(vectors.schema, "vortx.link.vectors");
  assert.equal(vectors.version, 1);
  assert.deepEqual(vectors.limits, {
    maxIdScalars: link.MAX_ID_SCALARS, maxDigits: link.MAX_DIGITS, maxSeason: link.MAX_SEASON,
    maxEpisode: link.MAX_EPISODE, maxSeconds: link.MAX_SECONDS,
  });
});

test("parse: every shared vector", () => {
  assert.ok(vectors["parse"].length > 0);
  for (const v of vectors["parse"]) {
    assert.deepEqual(asFixture(link.parseVortXLink(v.url)), v.link, v.id);
  }
});

test("parse: VortX Lite reads its own scheme and not the other app's", () => {
  assert.equal(link.parseVortXLink("vortx-lite://open?type=movie&id=tt1", "vortx-lite")?.id, "tt1");
  assert.equal(link.parseVortXLink("vortx://open?type=movie&id=tt1", "vortx-lite"), null);
  assert.equal(link.appUrlFor(fromFixture({ type: "movie", id: "tt1", season: null, episode: null, t: null, play: false }),
    "vortx-lite"), "vortx-lite://open?type=movie&id=tt1");
});

test("build: every shared vector, and the result reads back", () => {
  assert.ok(vectors["build"].length > 0);
  for (const v of vectors["build"]) {
    const value = fromFixture(v.link);
    assert.equal(link.appUrlFor(value), v.app, `${v.id} app`);
    assert.equal(link.webUrlFor(value), v.web, `${v.id} web`);
    if (v.app === null) continue;
    const canonical = { ...v.link, t: v.link.t || null };
    assert.deepEqual(asFixture(link.parseVortXLink(v.app)), canonical, `${v.id} app reads back`);
    assert.deepEqual(asFixture(link.parseVortXLink(v.web)), canonical, `${v.id} web reads back`);
  }
});

test("build: every accepted parse vector round trips through both forms", () => {
  for (const v of vectors["parse"]) {
    if (!v.link) continue;
    const value = fromFixture(v.link);
    assert.deepEqual(asFixture(link.parseVortXLink(link.appUrlFor(value) ?? "")), v.link, `${v.id} app`);
    assert.deepEqual(asFixture(link.parseVortXLink(link.webUrlFor(value) ?? "")), v.link, `${v.id} web`);
  }
});

test("episode: found by its numbers in the title's own videos", () => {
  assert.ok(vectors["episode"].length > 0);
  for (const v of vectors["episode"]) {
    assert.equal(link.videoIdFor(v.want, v.videos), v.videoId, v.id);
  }
  // A video with no numbers yet is never the linked episode.
  assert.equal(link.videoIdFor({ season: 1, episode: 2 },
    [{ id: "a", episode: 2 }, { id: "b", season: 1 }, { id: "c", season: 1, episode: 2 }]), "c");
});

test("the watch path in the hash reads the same as the web form", () => {
  assert.deepEqual(link.parseWatchPath("/watch/series/tt1?s=1&e=2&t=90&play=1"),
    link.parseVortXLink("https://vortx.tv/watch/series/tt1?s=1&e=2&t=90&play=1"));
  assert.equal(link.parseWatchPath("/watch/series/tt1?t=90"), null);
  assert.equal(link.parseWatchPath("watch/movie/tt1"), null);
});

test("a link never asks for playback to start by itself", () => {
  assert.equal(link.parseVortXLink("vortx://open?type=movie&id=tt1&play=1")?.play, true);
  assert.equal(link.STARTS_PLAYBACK_WITHOUT_A_TAP, false);
});
