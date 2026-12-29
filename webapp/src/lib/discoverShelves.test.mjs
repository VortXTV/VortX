import assert from "node:assert/strict";
import test from "node:test";
import { Locks, Storage } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent } from "./fixtures/fakeDom.mjs";

const el = id => document.getElementById(id);
const option = name => document.querySelector('[data-discover="' + name + '"]');
const field = name => document.querySelector('[data-filter="' + name + '"]');
const shelf = i => el("discover-shelf-" + i);
const titles = i => shelf(i)?.querySelectorAll("a.poster").map(card => card.getAttribute("title")) ?? [];
const name = i => shelf(i)?.querySelector("h2")?.textContent;
const active = "vortx.web.activeProfile.v1";
const movie = (name, id, extras = {}) => ({ type: "movie", id, name, genres: ["Comedy"], releaseInfo: "2021", ...extras });
const flush = () => new Promise(resolve => setImmediate(resolve));
let realm = 0;

async function fixture(t) {
  globalThis.window = Object.assign(new EventTarget(), { matchMedia: () => ({ matches: true }), setTimeout, clearTimeout });
  globalThis.document = createFakeDom().document;
  document.querySelector = selector => document.documentElement.querySelector(selector);
  document.querySelectorAll = selector => document.documentElement.querySelectorAll(selector);
  const local = globalThis.localStorage = new Storage();
  globalThis.sessionStorage = new Storage();
  globalThis.location = { hash: "#/discover/movie" };
  Object.defineProperty(globalThis, "navigator", { configurable: true, value: { locks: new Locks() } });
  const roster = [{ id: "owner", name: "Owner", look: {} }, { id: "other", name: "Other", look: {} },
    { id: "kid", name: "Kid", kids: true, look: {} }];
  local.values.set("vortx.web.profiles.v1", JSON.stringify(roster));
  local.values.set(active, "owner");
  const query = "?auth-fixture=discovery" + ++realm;
  (await import("./vault.ts" + query)).startSessionAuthority();
  const discover = await import("../views/discover.ts" + query);
  const board = await import("../views/board.ts" + query);
  const { hiddenRecommendations } = await import("./hiddenRecommendations.ts" + query);
  board.initSavedPosters();
  t.after(() => { discover.disposeDiscover(); board.disposeFeatured(); });
  const addons = [0, 1].map(i => ({ transportUrl: "https://example-" + i + ".invalid/manifest.json",
    manifest: { id: "installed" + i, name: "Cinema", types: ["movie"], resources: ["catalog"],
      catalogs: [{ type: "movie", id: "popular", name: "Films", extraSupported: ["skip"] }] } }));
  local.values.set("vortx.web.addons.v1", JSON.stringify(addons.map(a => a.transportUrl)));
  const replies = [[movie("A", "tt1000001")], [movie("B", "tt1000002")]], requests = [];
  globalThis.fetch = async url => {
    requests.push(url);
    return Response.json({ metas: await replies[Number(/example-(\d)/.exec(url)[1])] });
  };
  discover.renderDiscoverShell(document.body, addons, "movie");
  await discover.loadDiscover(addons, "movie");
  function save(label, genre = "Comedy") {
    option("edit").click();
    field("name").value = label;
    field("genre").value = genre;
    assert.ok(option("shelf"), "a discovery can be saved to Home");
    option("shelf").click();
    assert.ok(el("discover-editor").hidden, option("feedback").textContent);
  }
  function load() {
    discover.disposeDiscover();
    board.disposeFeatured();
    location.hash = "#/";
    return board.loadBoard(addons, board.renderBoardShell(document.body, addons));
  }
  function switchTo(id) {
    local.values.set(active, id);
    window.dispatchEvent(Object.assign(new Event("storage"), { key: active }));
  }
  return { local, addons, requests, replies, save, load, switchTo, hiddenRecommendations, roster };
}

test("Home refresh uses mounted public rows in board order, keeps provider paging and drops terminal vetoes", async t => {
  const f = await fixture(t);
  f.save("Easy night");
  assert.equal(f.requests.length, 1);
  const a = f.replies[0][0], b = f.replies[1][0];
  f.replies[0] = [a, ...Array.from({ length: 29 }, (_, i) => movie("Skip", "discard" + i, { genres: ["Drama"] })),
    movie("C", "tt1000003")];
  f.replies[1] = [b, a, movie("Private", "tt1000004", { private: true }), movie("Hidden", "tt1000005", { hidden: true }),
    movie("Adult", "tt1000006", { adult: true }), movie("Live", "tt1000007", { isLive: true })];
  await f.load();
  assert.deepEqual(titles(0), ["A", "B"]);
  assert.equal(f.requests.length, 3);
  assert.equal(shelf(0).querySelector("[data-focus-movie]"), null);
  assert.equal(shelf(0).querySelector("a.poster").getAttribute("href"), "#/detail/movie/tt1000001");
  const more = () => el("rail-body-0").querySelector(".catalog-more");
  more().focus(); more().click();
  assert.deepEqual(titles(0), ["A", "C", "B"]);
  assert.equal(f.requests.length, 3);
  assert.equal(document.activeElement.getAttribute("title"), "C");
  f.replies[0] = [{ ...a, hidden: true }];
  more().click(); await flush();
  assert.deepEqual(titles(0), ["C", "B"]);
  assert.match(f.requests.at(-1), /skip=31\.json$/);
  f.replies[0] = [movie("Return", "tt1000008")];
  f.replies[1] = [];
  await f.load();
  assert.deepEqual(titles(0), ["Return"]);
  assert.equal(f.requests.length, 6);
});

test("Home layout really moves and removes shelves, restores focus and never changes the catalogue cursor", async t => {
  const f = await fixture(t);
  f.save("First");
  f.save("Next", "Drama");
  f.replies[1] = [movie("D", "tt1000002", { genres: ["Drama"] })];
  await f.load();
  assert.deepEqual([name(0), name(1)], ["First", "Next"]);
  el("edit-catalogs").click();
  const down = el("shelf-down-0");
  down.focus(); down.click();
  assert.deepEqual([name(0), name(1)], ["Next", "First"]);
  assert.deepEqual(titles(0), ["D"]);
  assert.equal(document.activeElement.id, "shelf-up-1");
  down.click();
  assert.equal(name(0), "Next");
  assert.equal(f.requests.length, 3);
  await f.load();
  assert.deepEqual([name(0), name(1)], ["Next", "First"]);
  el("edit-catalogs").click();
  el("shelf-remove-0").click();
  assert.equal(name(0), "First");
  assert.equal(document.activeElement.id, "shelf-remove-0");
  el("shelf-remove-0").click();
  assert.equal(document.activeElement.id, "catalog-done");
  await f.load();
  assert.deepEqual(titles(0), []);
  assert.equal([...f.local.values.keys()].some(key => key.endsWith(".draws")), false);
});

test("Home shelves obey hidden aliases, closed folders, hidden rows and current public catalogue ownership", async t => {
  const f = await fixture(t);
  f.save("Private label");
  await f.load();
  el("edit-catalogs").click();
  el("catalog-down-0").click();
  assert.deepEqual(titles(0), ["B", "A"]);
  el("folder-new").value = "Weekend";
  el("folder-add").click(); el("catalog-folder-0").click(); el("catalog-into-0").click();
  assert.deepEqual(titles(0), ["B"]);
  el("home-folder-0").click();
  assert.deepEqual(titles(0), ["B", "A"]);
  el("catalog-visibility-1").click();
  assert.deepEqual(titles(0), ["A"]);
  assert.ok(f.hiddenRecommendations().read().hide(movie("A", "imdb:tt1000001")));
  assert.deepEqual(titles(0), []);
  f.addons[0].manifest.catalogs[0].name = "Watch history";
  f.replies[0] = [movie("New", "tt1000099")];
  await f.load();
  el("home-folder-0").click();
  assert.deepEqual(titles(0), []);
});

test("stale profile actions cannot project or overwrite shelves, even before notification or across an A-B-A switch", async t => {
  const f = await fixture(t);
  f.save("Only the owner");
  await f.load();
  el("edit-catalogs").click();
  const stale = el("shelf-remove-0"), poster = shelf(0).querySelector("a.poster");
  const writes = f.local.writes.length;
  f.local.values.set(active, "other");
  assert.equal(poster.dispatchEvent(new FakeEvent("click", { bubbles: true })), false);
  stale.click();
  assert.equal(f.local.writes.length, writes);
  f.switchTo("kid");
  assert.doesNotMatch(document.body.textContent, /Only the owner/);
  await f.load();
  assert.doesNotMatch(document.body.textContent, /Only the owner/);
  f.switchTo("owner");
  stale.click();
  await f.load();
  assert.equal(name(0), "Only the owner");
});

test("a queued legacy hide or private source withdrawal blocks stale shelf clicks before a storage event", async t => {
  const f = await fixture(t);
  f.save("Shortlist");
  await f.load();
  const stale = shelf(0).querySelector("a.poster");
  f.local.values.set("vortx.web.hiddenRails.v1", JSON.stringify(["movie:popular:installed0"]));
  assert.equal(stale.dispatchEvent(new FakeEvent("click", { bubbles: true })), false);
  assert.deepEqual(titles(0), ["B"]);
  const next = shelf(0).querySelector("a.poster");
  f.addons[1].manifest.catalogs[0].name = "My library";
  assert.equal(next.dispatchEvent(new FakeEvent("click", { bubbles: true })), false);
  assert.deepEqual(titles(0), []);
});

test("a hidden alias joined on one public source also excludes the same route on another", async t => {
  const f = await fixture(t);
  f.save("Favorites");
  const row = movie("Caravan", "tmdb:movie:8888888");
  f.replies[0] = [row];
  f.replies[1] = [{ ...row, behaviorHints: { defaultVideoId: "tt1234589" } }];
  assert.ok(f.hiddenRecommendations().read().hide(movie("Caravan", "tt1234589")));
  await f.load();
  assert.deepEqual(titles(0), []);
});

test("configured, private or explicit-only evidence can never supply a Home shelf", async t => {
  const f = await fixture(t);
  f.save("Safe list");
  for (const path of ["manifest.json?token=synthetic", "settings/manifest.json", "opaque/manifest.json"]) {
    f.addons[1].transportUrl = "https://example-1.invalid/" + path;
    f.local.values.set("vortx.web.addons.v1", JSON.stringify(f.addons.map(a => a.transportUrl)));
    f.replies[0] = [movie("Ordinary", "tt1110001"),
      ...[{ keywords: ["Hentai"] }, { keyword: "nsfw" }, { behaviorHints: { keywords: [{ name: "Hentai" }] } },
        { links: [{ category: "Keywords", name: "Hentai" }] }, { explicit: true }, { spoiler: true },
        { links: [{ category: "isExplicit", name: "yes" }] }, { behaviorHints: { isSpoiler: true } },
        { releaseStage: "Announced", upcoming: true }]
        .map((fields, i) => movie("Excluded", "tt333000" + i, fields))];
    await f.load();
    assert.deepEqual(titles(0), ["Ordinary"]);
    assert.ok(el("rail-body-1").querySelector("a.poster"), "ordinary browsing remains available");
  }
});

test("a selected adult, spoiler or personal genre cannot promote sparse cards from an otherwise public catalog", async t => {
  const f = await fixture(t);
  f.save("At home");
  f.addons[0].manifest.catalogs[0].extraSupported.push("genre");
  await f.load();
  el("edit-catalogs").click();
  for (const genre of ["Explicit only", "Adult", "Spoilers", "My watchlist", "Comedy"]) {
    el("catalog-genre-0").click();
    el("catalog-custom-0").value = genre;
    el("catalog-applygenre-0").click();
    await flush();
    assert.match(f.requests.at(-1), new RegExp("genre=" + encodeURIComponent(genre)));
    assert.ok(el("rail-body-0").querySelector("a.poster"));
    assert.deepEqual(titles(0), genre === "Comedy" ? ["A", "B"] : ["B"], genre);
  }
});

test("Home shelf labels cannot disclose a hidden selection after a roster restriction or failed save", async t => {
  const f = await fixture(t);
  f.save("Private evening");
  await f.load();
  el("edit-catalogs").click();
  f.local.fault = (op, key) => { if (op === "before-remove" && key.endsWith(".draws")) throw Error("full"); };
  el("shelf-remove-0").click();
  assert.match(el("shelf-status").textContent, /Couldn’t update/);
  assert.equal(name(0), "Private evening");
  f.local.fault = undefined;
  f.local.values.set("vortx.web.profiles.v1", JSON.stringify([{ ...f.roster[0], maturityCeiling: 12 }, ...f.roster.slice(1)]));
  window.dispatchEvent(Object.assign(new Event("storage"), { key: "vortx.web.profiles.v1" }));
  assert.doesNotMatch(document.body.textContent, /Private evening/);
  assert.deepEqual(titles(0), []);
});

test("metadata labels never override a direct restriction on links or keyword objects", async t => {
  const f = await fixture(t);
  f.save("Evening");
  const base = f.replies[0][0];
  for (const fields of [{ links: [{ category: "keyword", name: "Comedy", spoiler: true }] },
    { links: [{ category: "genre", name: "Comedy", isExplicit: true }] },
    { keywords: [{ name: "Comedy", isSpoiler: true }] }, { tags: [{ name: "Fun", adultOnly: true }] }]) {
    f.replies[1] = [{ ...base, id: "imdb:" + base.id, ...fields }];
    await f.load();
    assert.deepEqual(titles(0), [], JSON.stringify(fields));
  }
});

test("a public catalog that redirects or declares a private reply withdraws earlier shelf cards only", async t => {
  const f = await fixture(t);
  f.save("At home");
  await f.load();
  assert.deepEqual(titles(0), ["A", "B"]);
  globalThis.fetch = async () => Response.json({ metas: [movie("Next", "tt5555555")], private: true });
  el("rail-body-0").querySelector(".catalog-more").click();
  await flush();
  assert.deepEqual(titles(0), ["B"]);
  assert.match(el("rail-body-0").textContent, /Next/);
});

test("saved keyword tag choices re-evaluate on Home independently from summary phrases, without persisting title metadata", async t => {
  const f = await fixture(t);
  option("edit").click();
  field("keywordIn").value = "Time travel";
  field("keywordOut").value = "Crime";
  field("name").value = "Tomorrow";
  option("shelf").click();
  assert.ok(el("discover-editor").hidden);
  f.replies[0] = [movie("Chosen", "tt1119001", { keywords: ["time travel", "Machine"] }),
    movie("Crime", "tt1119002", { keywords: ["time travel", "Crime"] }), movie("Time travel", "tt1119003")];
  await f.load();
  assert.deepEqual(titles(0), ["Chosen"]);
  f.replies[0] = [movie("Retired", "tt1119001", { keywords: ["Crime"] }),
    movie("Arrival", "tt1119004", { keyword: "Time Travel" })];
  await f.load();
  assert.deepEqual(titles(0), ["Arrival"]);
  assert.doesNotMatch(f.local.getItem([...f.local.values.keys()].find(key => key.endsWith(".draws"))), /tt111900|Arrival|Machine/);
});

test("Home admission still applies to displayed labels", async t => {
  const f = await fixture(t);
  f.save("Weekend");
  f.replies[0] = [movie("Passed", "tt8881111"),
    movie("Restricted tag", "tt8881112", { genres: ["Comedy", "18&#43;"] }),
    movie("Restricted label", "tt8881113", { keywords: ["TV&#45;MA"] }),
    movie("Restricted certificate", "tt8881114", { certification: "18&amp;#43;" }),
    movie("Rating 18&#43;", "tt8881115")];
  f.replies[1] = [];
  await f.load();
  assert.deepEqual(titles(0), ["Passed"]);
});

test("Encoded restricted source stays out of Home", async t => {
  const f = await fixture(t);
  f.save("Weekend");
  f.addons[0].manifest.catalogs[0].name = "18&#43; only";
  await f.load();
  assert.deepEqual(titles(0), ["B"]);
});

test("selected genre follows the displayed maturity label", async t => {
  const f = await fixture(t);
  f.save("Weekend");
  f.addons[0].manifest.catalogs[0].extraSupported.push("genre");
  await f.load();
  el("edit-catalogs").click();
  el("catalog-genre-0").click();
  el("catalog-custom-0").value = "Ad&lrm;ult";
  el("catalog-applygenre-0").click();
  await flush();
  assert.match(f.requests.at(-1), /genre=Ad%26lrm%3Bult/);
  assert.deepEqual(titles(0), ["B"]);
});

test("fresh Home keeps suppressed duplicates out of provider-specific release observations", async t => {
  const f = await fixture(t);
  f.save("Weekend");
  const query = "?auth-fixture=discovery" + realm;
  const store = await import("./store.ts" + query);
  const { calendarRows } = await import("./releaseCalendar.ts" + query);
  const a = movie("First", "tt9922211", { released: "2021-01-11" });
  f.replies[0] = [a]; f.replies[1] = [a];
  assert.ok(store.toggleLibrary(a));
  await f.load();
  assert.equal(el("rail-body-1").querySelector("a.poster").hidden, true);
  assert.deepEqual(titles(0), ["First"]);
  assert.deepEqual(calendarRows(f.addons).map(row => row.providerName), ["Cinema · 1"]);
  assert.equal(f.requests.length, 3);
});

test("shared Home observer updates both shelves and provider-specific calendar rows while preserving paging", async t => {
  const f = await fixture(t);
  f.save("Weekend");
  const query = "?auth-fixture=discovery" + realm;
  const store = await import("./store.ts"+query);
  const {calendarRows} = await import("./releaseCalendar.ts"+query);
  const { openHomeViewer } = await import("./homeChoices.ts" + query);
  const layout = { order: [], names: {}, pinned: [], folders: [], hidden: [], hideRepeats: false };
  f.local.values.set("vortx.web.catalog-layout.v1." + openHomeViewer().binding, JSON.stringify(layout));
  const a = movie("A &amp; B", "tt9922211", {released: "2021-01-11"});
  const b = movie("Other", "tt1112299", {released: "2021-01-11"});
  f.replies[0]=[a]; f.replies[1]=[a];
  assert.ok(store.toggleLibrary(a));
  await f.load();
  assert.deepEqual(titles(0), ["A & B"]);
  const original = calendarRows(f.addons);
  assert.equal(original.length, 2);
  assert.equal(f.requests.length, 3);
  f.replies[0]=[{...a, private: true}, b];
  el("rail-body-0").querySelector(".catalog-more").click();
  await flush(); await flush();
  assert.equal(f.requests.length, 4);
  assert.match(f.requests.at(-1), /skip=1\.json$/);
  assert.deepEqual(titles(0), ["Other"]);
  assert.equal(el("rail-body-0").querySelectorAll("a.poster").length, 2);
  assert.equal(calendarRows(f.addons).length, 1);
  assert.equal(calendarRows(f.addons)[0].providerName, "Cinema · 2");
});
