import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import test from "node:test";
import { fresh, seedOwned, session } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

registerHooks({ resolve(specifier, context, next) {
  if (context.parentURL?.includes("/tvnav.ts") && ["./player", "./playerControls"].includes(specifier)) {
    return { url: "data:text/javascript,export const isPlayerOpen=()=>false,dismissPlayerSurface=()=>false,close=()=>{},hidePlayerControls=()=>false;", shortCircuit: true };
  }
  return next(specifier, context);
} });

const selected = "vortx.web.activeProfile.v1";
const roster = "vortx.web.profiles.v1";
const viewers = [{ id: "one", name: "Viewer", look: {} }, { id: "two", name: "Private name", look: {} }];
const story = { id: "tt1", type: "movie", name: "Day <&> Night", genres: ["Drama"], runtime: "90 min", ageRating: "G" };
const tale = { ...story, id: "tt2", name: "Another film", genres: ["Comedy", "Drama"] };
const film = (id, fields = {}) => ({ ...story, id, name: "Film " + id, ...fields });

async function discover(items = [story, tale], options = {}) {
  const f = await fresh();
  globalThis.HTMLElement = class {};
  globalThis.Event = FakeEvent;
  const dom = createFakeDom({ Base: HTMLElement });
  globalThis.document = dom.document;
  document.querySelectorAll = selector => document.documentElement.querySelectorAll(selector);
  document.querySelector = selector => document.documentElement.querySelector(selector);
  globalThis.window = document.parentNode = document.createElement("window");
  window.webOS = {};
  window.matchMedia = () => ({ matches: true });
  globalThis.MutationObserver = class { observe() {} };
  globalThis.getComputedStyle = () => ({ visibility: "visible" });
  globalThis.requestAnimationFrame = () => 0;
  location.hash = "#/discover/movie";
  f.local.values.set(roster, JSON.stringify([{ ...viewers[0], ...options.viewer }, viewers[1]]));
  f.local.values.set(selected, "one");
  const addon = { transportUrl: "https://catalog.invalid/manifest.json", manifest: {
    id: "catalog", name: "Catalog", resources: ["catalog"], catalogs: [
      { type: "movie", id: "one", extraSupported: ["skip"] }, { type: "movie", id: "two" },
    ], ...options.manifest,
  } };
  f.local.values.set("vortx.web.addons.v1", JSON.stringify([addon.transportUrl]));
  if (options.native) seedOwned(session("sync-fixture"));
  f.vault.startSessionAuthority();
  const profiles = await import("./profiles.ts" + f.query);
  const store = await import("./store.ts" + f.query);
  const view = await import("../views/discover.ts" + f.query);
  const tv = await import("./tvnav.ts" + f.query);
  const host = document.body.appendChild(document.createElement("main"));
  host.id = "main";
  tv.initTvPlatform();
  const requests = [];
  globalThis.fetch = async url => { requests.push(url); return Response.json({ metas: items }); };
  const find = selector => host.querySelector(selector);
  const button = action => find('[data-family="' + action + '"]');
  const click = action => {
    const node = button(action);
    assert.ok(node && !node.hidden, "reachable action " + action);
    node.click();
  };
  const picker = () => find(".family-picker");
  const begin = () => { click("open"); click("count-2"); };
  const choose = () => { begin(); click("next"); click("next"); };
  const load = async () => {
    view.renderDiscoverShell(host, [addon], "movie");
    await view.loadDiscover([addon], "movie");
    f.local.writes.length = 0;
  };
  if (!options.defer) await load();
  return { ...f, requests, host, find, picker, button, click, begin, choose, load, profiles, store, tv, view, addon };
}

test("a mood is local to one turn and clearing it restores catalog order", async () => {
  const f = await discover();
  f.begin();
  f.click("mood-upbeat");
  assert.match(f.picker().textContent, /Comedy or Family/);
  f.click("next");
  assert.equal(f.button("mood-any").getAttribute("aria-pressed"), "true");
  f.click("next");
  assert.equal(f.find("[data-family-title]").textContent, tale.name);
  assert.match(f.picker().textContent, /Person 1 · Upbeat · Comedy/);
  f.click("edit");
  f.click("mood-any");
  f.click("next");
  f.click("next");
  assert.equal(f.find("[data-family-title]").textContent, story.name);
  assert.deepEqual(f.local.writes, []);
  assert.deepEqual(f.tab.writes, []);
});

test("Discover collects explicit turns, explains a real pick, changes it, and opens plain details without playback or storage", async () => {
  const f = await discover();
  f.begin();
  assert.match(f.picker().textContent, /Person 1 of 2/);
  assert.doesNotMatch(f.picker().textContent, /Private name|Day|Another film/);
  f.click("genre-Drama");
  assert.match(f.button("genre-Drama").textContent, /Like/);
  f.click("time-90");
  f.click("age-0");
  f.click("next");
  assert.match(f.picker().textContent, /Person 2 of 2/);
  f.click("genre-Drama");
  f.click("next");
  assert.equal(f.find("[data-family-title]").textContent, story.name);
  assert.match(f.picker().textContent, /90 min/);
  assert.match(f.picker().textContent, /Person 2.*Drama/s);
  assert.equal(f.picker().querySelector("video, audio, img, iframe, a"), null);
  const stale = f.button("details");
  f.click("another");
  assert.equal(f.find("[data-family-title]").textContent, tale.name);
  stale.click();
  assert.equal(location.hash, "#/discover/movie");
  f.click("details");
  assert.equal(f.picker(), null);
  assert.equal(location.hash, "#/detail/movie/tt2");
  assert.equal(f.requests.length, 1);
  assert.deepEqual(f.local.writes, []);
  assert.deepEqual(f.tab.writes, []);
});

test("an explicit relaxation only loosens likes, editing a vote removes the previous result", async () => {
  const f = await discover([story, film("long", { genres: ["Comedy"], runtime: "3h" })]);
  f.begin();
  f.click("genre-Comedy"); f.click("time-90"); f.click("next"); f.click("next");
  assert.match(f.picker().textContent, /No match/);
  assert.equal(f.button("details"), null);
  f.click("relax");
  assert.equal(f.find("[data-family-title]").textContent, story.name);
  const stale = f.button("details");
  f.click("edit");
  assert.equal(f.find("[data-family-title]"), null);
  f.click("genre-Comedy");
  assert.match(f.button("genre-Comedy").textContent, /Avoid/);
  f.click("next"); f.click("next");
  stale.click();
  assert.equal(location.hash, "#/discover/movie");
});

test("TV action scope, hold protection, wrapping focus, Back and six private turns reset on exit", async () => {
  const f = await discover();
  const trigger = f.button("open");
  f.click("open");
  const key = (name, init) => document.activeElement.dispatchEvent(keydown(name, init));
  const first = document.activeElement;
  key("Tab", { shiftKey: true });
  assert.notEqual(document.activeElement, first);
  key("Tab");
  assert.equal(document.activeElement, first);
  // With the other controls on the first row, Down must take the geometric TV path.
  f.button("count-6").getBoundingClientRect = () =>
    ({ left: 0, top: 60, right: 100, bottom: 80, width: 100, height: 20 });
  key("ArrowDown");
  assert.equal(document.activeElement, f.button("count-6"));
  key("Enter", { repeat: true });
  assert.ok(f.button("count-6"));
  key("Enter");
  for (let i = 1; i <= 6; i++) {
    assert.match(f.picker().textContent, new RegExp("Person " + i + " of 6"));
    f.click("next");
  }
  assert.ok(f.button("details"));
  assert.equal(f.tv.controllerNavigate("back"), true);
  assert.equal(f.picker(), null);
  assert.equal(document.activeElement, trigger);
  f.click("open");
  assert.ok(f.button("count-2"));
  key("", { keyCode: 10009 });
  assert.equal(f.picker(), null);
  assert.equal(document.activeElement, trigger);
  assert.deepEqual(f.local.writes, []);
});

test("live selection, roster, installation, dismissal and catalogue changes all retire held titles and actions", async () => {
  for (const retire of [
    f => { f.local.values.set(selected, "two"); window.dispatchEvent(new FakeEvent("storage", { key: selected })); },
    f => { f.local.values.set(roster, JSON.stringify([{ ...viewers[0], maturityCeiling: 0 }])); window.dispatchEvent(new FakeEvent("storage", { key: roster })); },
    f => { f.local.values.delete("vortx.web.addons.v1"); window.dispatchEvent(new FakeEvent("vortx:addons-changed")); },
    () => window.dispatchEvent(new FakeEvent("vortx:recommendations-changed")),
    f => f.view.selectDiscoverCatalog(f.host.querySelectorAll(".catalog-switch .chip")[1].dataset.key),
    f => f.view.disposeDiscover(),
  ]) {
    const f = await discover();
    f.choose();
    const held = f.button("details");
    await retire(f);
    assert.equal(f.picker(), null);
    held.click();
    assert.equal(location.hash, "#/discover/movie");
  }
});

test("a changed age restriction or layout closes on use even before its storage event arrives", async () => {
  for (const change of [
    f => f.local.values.set(roster, JSON.stringify([{ ...viewers[0], kids: false, parental: { maturityCeiling: 12 } }])),
    f => f.store.hideRail("movie:one:catalog"),
    f => f.local.values.set(selected, "missing"),
  ]) {
    const f = await discover();
    f.choose();
    change(f);
    f.click("details");
    assert.equal(f.picker(), null);
    assert.equal(location.hash, "#/discover/movie");
  }
});

test("protected viewers and adult catalogues cannot start a session, even if public posters remain", async () => {
  for (const options of [{ viewer: { kids: true } }, { viewer: { kids: false, maturityCeiling: 0 } },
    { viewer: { parental: { maturityCeiling: 13 } } }, { manifest: { behaviorHints: { adult: true } } }]) {
    const f = await discover([story], options);
    assert.ok(!f.button("open") || f.button("open").hidden);
  }
});

test("both hidden-title formats and conflicting duplicate metadata are excluded on the mounted catalogue", async () => {
  const f = await discover([story, tale, film("dupe"), film("dupe", { certification: "15" }), film("safe")], { defer: true });
  const { openHomeChoices, pickKey } = await import("./homeChoices.ts" + f.query);
  const { hiddenRecommendations } = await import("./hiddenRecommendations.ts" + f.query);
  const choices = openHomeChoices();
  assert.ok(choices.save({ ...choices.choices, dismissed: [pickKey(story)] }));
  assert.ok(hiddenRecommendations().read().hide(tale));
  await f.load();
  f.begin(); f.click("age-0"); f.click("next"); f.click("next");
  assert.equal(f.find("[data-family-title]").textContent, "Film safe");
  assert.equal(f.button("another"), null);
  assert.equal(f.requests.length, 1);
});

test("a native maturity ceiling alone withdraws an open pick and prevents a new session", async () => {
  const f = await discover([story], { native: true, defer: true });
  const { readFileSync } = await import("node:fs");
  const { projectNativeSync } = await import("./nativeSyncProjection.ts" + f.query);
  const doc = JSON.parse(readFileSync(new URL("./fixtures/native-sync-carrier.json", import.meta.url), "utf8")).cases[0].document;
  const incoming = doc.nativeSync.profiles[doc.nativeSync.ownerProfileId].profile;
  const scope = doc.nativeSync.scope;
  const admit = () => {
    const row = projectNativeSync(doc, scope).profiles.find(p => p.main);
    assert.equal(row.kids, false);
    f.profiles.setNativeProfiles(scope, [{ ...row, restricted: false, look: {} }]);
    f.local.values.set(selected + "." + scope, row.id);
    f.store.setNativeAccountProjection({ scope, profiles: [row],
      addonsByProfile: { [row.id]: [{ identity: "catalog", addon: f.addon }] },
      addonOrderByProfile: { [row.id]: ["catalog"] } });
  };
  admit();
  await f.load();
  f.choose();
  const stale = f.button("details");
  incoming.parental = { ...incoming.parental, kids: false, maturityCeiling: 0 };
  admit();
  assert.equal(f.picker(), null);
  stale.click();
  assert.equal(location.hash, "#/discover/movie");
  await f.load();
  assert.ok(!f.button("open"));
});

test("personal and flagged catalogues are not group sources, hidden folders stay hidden", async () => {
  for (const def of [{ name: "Watch history" }, { id: "adult-videos" }, { personalized: true }]) {
    const f = await discover([story], { manifest: { catalogs: [{ type: "movie", id: "one", ...def }] } });
    assert.ok(!f.button("open"));
  }
  const f = await discover([story], { defer: true });
  const { openHomeViewer, catalogKey } = await import("./homeChoices.ts" + f.query);
  const { blankLayout, folderID } = await import("./homeLayout.ts" + f.query);
  const layout = blankLayout();
  const id = folderID(["folder"]);
  layout.folders = [{ id, name: "Hidden", rows: [catalogKey({ addon: f.addon, def: f.addon.manifest.catalogs[0] })] }];
  layout.hidden = [id];
  f.local.values.set("vortx.web.catalog-layout.v1." + openHomeViewer().binding, JSON.stringify(layout));
  await f.load();
  assert.ok(!f.button("open"));
});

test("a new loaded page can supply a match but a conflicting repeated card cannot survive", async () => {
  const f = await discover([story]);
  f.choose();
  const stale = f.button("details");
  globalThis.fetch = async () => Response.json({ metas: [{ ...story, runtime: "2 hours" }, tale] });
  await f.view.loadMoreDiscover();
  assert.equal(f.picker(), null);
  stale.click();
  assert.equal(location.hash, "#/discover/movie");
  f.begin(); f.click("time-90"); f.click("next"); f.click("next");
  assert.equal(f.find("[data-family-title]").textContent, tale.name);
});

test("a fully excluded page asks for no votes and exposes no title, even after corrupt choice storage", async () => {
  const f = await discover([film("hidden", { hidden: true })]);
  f.click("open");
  assert.match(f.picker().textContent, /No eligible titles/);
  assert.equal(f.button("count-2"), null);
  assert.doesNotMatch(f.picker().textContent, /Film hidden/);
  f.picker().querySelector('[data-preview="back"]').click();
  const { hiddenRecommendations } = await import("./hiddenRecommendations.ts" + f.query);
  f.local.values.set(hiddenRecommendations().key, "{");
  f.click("open");
  assert.equal(f.picker(), null);
  assert.match(f.host.textContent, /Check this profile/);
});

test("Pick together checks every typed alias in both exclusion lists and keeps the first route", async () => {
  const f = await discover([film("tmdb:movie:77"), film("imdb:tt881"), film("tmdb:79"),
    film("tmdb:movie:79", { name: "Film tmdb:79" })], { defer: true });
  const { hiddenRecommendations } = await import("./hiddenRecommendations.ts" + f.query);
  const { openHomeChoices, pickKey } = await import("./homeChoices.ts" + f.query);
  assert.ok(hiddenRecommendations().read().hide(film("tmdb:77")));
  const choices = openHomeChoices();
  assert.ok(choices.save({ ...choices.choices, dismissed: [pickKey(film("tt881"))] }));
  await f.load(); f.choose();
  assert.equal(f.find("[data-family-title]").textContent, "Film tmdb:79");
  assert.equal(f.button("another"), null);
  f.click("details");
  assert.match(decodeURIComponent(location.hash), /detail\/movie\/tmdb:79$/);
});

test("a later alias withdraws a held group pick, even beyond the candidate limit", async () => {
  const f = await discover([film("tmdb:movie:77"), story, ...Array.from({ length: 190 }, (_, i) => film("id" + i))]);
  f.choose();
  const held = f.button("details");
  globalThis.fetch = async () => Response.json({ metas: [film("tmdb:77", { restricted: true })] });
  await f.view.loadMoreDiscover();
  assert.equal(f.picker(), null);
  held.click();
  assert.equal(location.hash, "#/discover/movie");
  f.choose();
  assert.equal(f.find("[data-family-title]").textContent, story.name);
});

test("a repeat that supplies a hidden movie video alias vetoes every spelling across pages", async () => {
  const f = await discover([film("tmdb:77"), story], { defer: true });
  const { hiddenRecommendations } = await import("./hiddenRecommendations.ts" + f.query);
  assert.ok(hiddenRecommendations().read().hide(film("tt7777777")));
  await f.load();
  globalThis.fetch = async () => Response.json({ metas: [film("tmdb:77", { behaviorHints: { defaultVideoId: "tt7777777" } })] });
  await f.view.loadMoreDiscover();
  f.choose();
  assert.equal(f.find("[data-family-title]").textContent, story.name);
  assert.equal(f.button("another"), null);
});

test("Pick together retains every applied rule, including after saving, restoring and relaxing likes", async () => {
  const rows = [story, tale, film("hidden", { name: "Another day", imdbVotes: 50 }),
    film("low", { name: "Another film", imdbVotes: 5 }), film("long", { name: "Another film", runtime: "180 min", imdbVotes: 50 })]
    .map(row => ({ ...row, imdbVotes: row.imdbVotes ?? 50, releaseStage: "Theatrical" }));
  const f = await discover(rows);
  const press = action => f.find('[data-discover="' + action + '"]').click();
  press("edit");
  for (const [key, value] of Object.entries({ all: "another, drama", any: "film, music", exclude: "day", genre: "Drama",
    minVotes: "20", maxMinutes: "100", name: "Shared night" })) f.find('[data-filter="' + key + '"]').value = value;
  f.find('[data-value="Theatrical"]').click();
  press("save");
  press("clear");
  press("edit");
  press("saved-apply");
  f.begin();
  f.click("genre-Western"); f.click("next"); f.click("next"); f.click("relax");
  assert.equal(f.find("[data-family-title]").textContent, tale.name);
  assert.ok(!f.button("another"));
  const held = f.button("details");
  press("clear");
  held.click();
  assert.equal(location.hash, "#/discover/movie");
  assert.ok(!f.picker());
  press("edit");
  f.find('[data-filter="all"]').value = "missing";
  press("apply");
  if (f.button("open")) f.click("open");
  assert.ok(!f.button("count-2"));
  assert.equal(f.requests.length, 1);
});

test("both pickers require a single eligible public catalog while ordinary posters remain available", async () => {
  for (const change of [
    manifest => manifest.catalogs.push({ ...manifest.catalogs[0] }),
    manifest => manifest.resources.push({ name: "catalog", types: ["series"] }),
    manifest => { manifest.catalogs[0].name = "Your Watchlist"; },
    manifest => { manifest.regionBlocked = true; },
  ]) {
    const f = await discover([story], { defer: true });
    change(f.addon.manifest);
    await f.load();
    assert.ok(f.find(".discover-card"));
    assert.ok(!f.button("open") && !f.find('[data-discover="draw"]'));
  }
  const f = await discover([story]);
  f.find('[data-discover="draw"]').click();
  const solo = f.find('[data-discover="details"]');
  f.choose();
  const group = f.button("details");
  f.addon.manifest.regionBlocked = true;
  group.click(); solo.click();
  assert.equal(location.hash, "#/discover/movie");
  assert.ok(!f.picker());
});

test("future premieres remain discoverable, while retained group results expire at a stage change", async t => {
  const instant = "2027-01-01T00:00:00Z";
  t.mock.timers.enable({ apis: ["Date", "setTimeout"], now: Date.parse(instant) - 100 });
  const f = await discover([{ ...story, released: instant, releaseInfo: "2027" },
    { ...tale, releaseStage: "Theatrical", digitalReleaseDate: instant }]);
  const press = action => f.find('[data-discover="' + action + '"]').click();
  press("edit"); f.find('[data-value="Announced"]').click(); press("apply-draw");
  assert.ok(f.find('[data-discover="choice"]').textContent.includes(story.name));
  f.click("open");
  assert.ok(!f.button("count-2"));
  f.picker().querySelector('[data-preview="back"]').click();
  press("edit"); f.find('[data-value="Theatrical"]').click(); press("apply");
  f.choose();
  const stale = f.button("details");
  assert.equal(f.find("[data-family-title]").textContent, tale.name);
  t.mock.timers.tick(100);
  stale.click();
  assert.ok(!f.picker());
  assert.equal(location.hash, "#/discover/movie");
});
