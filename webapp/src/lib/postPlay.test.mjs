import assert from "node:assert/strict";
import test from "node:test";
import { registerHooks } from "node:module";
import { fresh, seedOwned, session } from "./auth-adoption.fixtures.mjs";

const films = [1, 2, 3, 4].map(i => ({ imdb: "tt900000" + i, tmdb: i, title: "Story " + i,
  story: [2, 1, 4, 3][i - 1], year: 2010 + i }));
registerHooks({ resolve(specifier, context, next) {
  if (specifier === "./filmOrders.json") return {
    url: "data:application/json," + encodeURIComponent(JSON.stringify([{ name: "Story", films }])), shortCircuit: true,
  };
  return next(specifier, context);
} });
const f = await fresh();
const { postPlayPicks, postPlaySetting } = await import("./postPlay.ts" + f.query);
const { seriesEpisodes } = await import("./series.ts" + f.query);
const movie = (id, extra) => ({ id, type: "movie", name: "Film " + id, ...extra });
const show = (id, extra) => ({ id, type: "series", name: "Show " + id, ...extra });
const marks = (entries = []) => ({ entries, retired: new Map(), skipped: 0 });
const watched = (metaId, type = "movie") => ({ metaId, videoId: metaId, type, at: 20, watched: true });
const hidden = (...ids) => ({ has: row => ids.includes(row.id) });
const ids = rows => rows.map(({ item, collection }) => [item.id, collection]);

test("follow story or release order forward, skip watched and hidden aliases, then offer related titles offline", () => {
  const anchor = movie("tmdb:movie:1"), related = [movie("tt9000002"), movie("tmdb:3"), movie("other"),
    movie("tt9010001"), movie("imdb:tt9010001"), movie("next"), movie("fourth")];
  const pick = (history, ignore, release) => ids(postPlayPicks(anchor, undefined, related, history, ignore, release));
  assert.deepEqual(pick(marks(), hidden()), [["tt9000004", true], ["other", false], ["tt9010001", false]]);
  assert.deepEqual(pick(marks(), hidden(), true)[0], ["tt9000002", true]);
  assert.deepEqual(pick(marks([watched("tmdb:movie:4"), watched("other")]), hidden("imdb:tt9010001")),
    [["tt9000003", true], ["next", false], ["fourth", false]]);
  assert.deepEqual(pick(marks(), hidden("tmdb:4"))[0], ["tt9000003", true]);
  assert.deepEqual(ids(postPlayPicks(movie("tmdb:3"), undefined, [], marks(), hidden())), [],
    "no wrapping to a prior film after the last entry");
  assert.deepEqual(pick(null, hidden()), []);
  assert.deepEqual(pick(marks(), null), []);
});

test("supplementary IDs from an admitted catalogue respect hidden titles, history and duplicates", () => {
  const linked = new Map([["tmdb:77", ["tt7777777"]], ["tmdb:78", ["tt8888888"]], ["tmdb:79", ["tt9999999"]]]);
  const rows = ["tmdb:77", "tmdb:78", "tmdb:79", "tt9999999"].map(id => movie(id));
  const picks = postPlayPicks(movie("seed"), undefined, rows, marks([watched("tt8888888")]), hidden("tt7777777"),
    false, id => linked.get(id) ?? []);
  assert.deepEqual(ids(picks), [["tmdb:79", false]]);
});

test("related titles cannot cross type, profile decisions, history, adult, live, future or invalid route boundaries", () => {
  const choices = [show("other"), movie("same"), movie("new", { releaseInfo: "2999" }),
    movie("unsafe", { adult: true }), movie("live", { behaviorHints: { isLive: true } }),
    movie("https://bad"), movie("movie?private"), movie("opaque", { name: "https://bad.invalid/sensitive" }),
    movie("tmdb:tv:1"), movie("tt9000999:1:2"), movie("tmdb:movie:10:1:2"),
    movie("hidden"), movie("a"), movie("b"), movie("c"), movie("d", { released: "2999-01-01" })];
  const history = marks([watched("a"), watched("b", "series"), watched("c")]);
  history.retired.set("c", 30);
  assert.deepEqual(ids(postPlayPicks(movie("same"), undefined, choices, history, hidden("hidden"))),
    [["b", false], ["c", false]]);
  assert.deepEqual(postPlayPicks(movie("live", { scheduled: true }), undefined, choices, history, hidden()), []);
});

test("only the aired, unambiguous end of a completed series with positive evidence can offer another series", () => {
  const rows = [1, 2].map(episode => ({ id: "seed:1:" + episode, season: 1, episode, released: "2020-01-01" }));
  const related = [show("watched"), show("fresh")];
  const check = (fields, raw = rows, index = 1, watchedPrior = true) => {
    const videos = seriesEpisodes("seed", raw, "original");
    return ids(postPlayPicks(show("seed", { videos, ...fields }), videos[index], related,
      marks([{ ...watched("watched", "series"), videoId: "watched:1:2" },
        ...(watchedPrior ? [{ ...watched("seed", "series"), videoId: rows[0].id }] : [])]), hidden()));
  };
  assert.deepEqual(check({ status: "Ended", number_of_episodes: 2 }), [["fresh", false]]);
  assert.deepEqual(check({}, [rows[0], { ...rows[1], isSeriesFinale: true }]), [["fresh", false]]);
  assert.deepEqual(check({ status: "Ended", number_of_episodes: 2 }, rows, 1, false), [], "jumped to the finale");
  assert.deepEqual(check({ status: "Ended" }), [], "provider may have only a prefix");
  assert.deepEqual(check({ status: "Ended", last_episode_to_air: { season_number: 1, episode_number: 2 } }),
    [["fresh", false]]);
  for (const fields of [{}, { status: "Returning Series" }, { releaseInfo: "2019-2020" },
    { status: "Ended", number_of_episodes: 3 }, { status: "Ended", in_production: true },
    { status: "Ended", next_episode_to_air: { episode_number: 3 } }]) assert.deepEqual(check(fields), []);
  assert.deepEqual(check({ status: "Ended" }, rows, 0), []);
  assert.deepEqual(check({ status: "Ended" }, [...rows, { id: "later", season: 2, episode: 1, released: "2999-01-01" }]), []);
  for (const patch of [{ season: 0 }, { episode: 4 }, { released: "2999-01-01" }, { released: "unclear" }]) {
    assert.deepEqual(check({ status: "Ended" }, [rows[0], { ...rows[1], ...patch }]), []);
  }
});

test("end suggestions default on, preserve Off and reject stale or altered local choices", async () => {
  f.local.setItem("vortx.web.profiles.v1", JSON.stringify([{ id: "owner", name: "Owner" }]));
  f.local.setItem("vortx.web.activeProfile.v1", "owner");
  const { viewerLocal } = await import("./viewerLocal.ts" + f.query);
  const key = viewerLocal("post-play").key;
  const first = postPlaySetting("owner");
  assert.equal(first.enabled, true);
  assert.equal(first.permitted(), true);
  assert.equal(f.local.getItem(key), null, "reading the default never writes a choice");
  assert.equal(postPlaySetting("foreign"), null);
  f.local.fault = (op, name) => { if (op === "before-set" && name === key) throw Error("denied"); };
  assert.equal(first.toggle(), false);
  assert.equal(first.permitted(), true);
  f.local.fault = undefined;
  f.local.setItem(key, "1");
  assert.equal(first.toggle(), false);
  assert.equal(postPlaySetting("owner").enabled, false);
  f.local.removeItem(key);
  assert.equal(postPlaySetting("owner").toggle(), true);
  assert.equal(postPlaySetting("owner").enabled, false);
  assert.equal(postPlaySetting("owner").permitted(), false);
  assert.ok(f.local.getItem(key), "Off is durable even though a missing setting now means On");
  assert.equal(postPlaySetting("owner").toggle(), true);
  const active = postPlaySetting("owner");
  assert.ok(active.permitted());
  f.local.removeItem(key);
  assert.equal(active.permitted(), false);
});

test("a new vault generation cannot inherit consent for reused profile and account identifiers", async () => {
  async function load(account, previous) {
    const fixture = await fresh();
    if (previous) fixture.local.values = new Map(previous);
    fixture.local.setItem("vortx.web.profiles.v1", JSON.stringify([{ id: "one", name: "One", look: {} }]));
    fixture.local.setItem("vortx.web.activeProfile.v1", "one");
    seedOwned(account);
    fixture.vault.startSessionAuthority();
    const mod = await import("./postPlay.ts" + fixture.query);
    return { local: fixture.local, setting: mod.postPlaySetting("one") };
  }
  const first = await load(session());
  assert.equal(first.setting.toggle(), true);
  const disabled = await load(session(), first.local.values);
  assert.equal(disabled.setting.enabled, false);
  assert.equal(disabled.setting.toggle(), true);
  assert.equal((await load(session(), disabled.local.values)).setting.enabled, true);
  assert.equal((await load(session("synthetic-a", 9), disabled.local.values)).setting.enabled, false);
});
