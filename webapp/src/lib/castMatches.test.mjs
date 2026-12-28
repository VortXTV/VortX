import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { fresh, deferred } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, keydown } from "./fixtures/fakeDom.mjs";

// Exercise the real catalogue parser, profile admission, Detail and TV Back with synthetic responses.
const player = "export const play=()=>{throw Error('unexpected play')}, currentPlayToken=()=>0, setSkipSegments=()=>{}, close=()=>{}, isPlayerOpen=()=>false, dismissPlayerSurface=()=>false;";
registerHooks({ resolve(spec, ctx, next) {
  const mock = ctx.parentURL?.includes("/views/detail.ts") ? {
    "../lib/player": player, "../lib/nativePlayer": "export const playNative=()=>{}, releaseNative=()=>{};",
    "../lib/trailer": "export const resolveBackendTrailer=async()=>null, userTrailerLang=()=>'en';",
    "../lib/skip": "export const fetchSkipSegments=async()=>[];",
  }[spec] : ctx.parentURL?.includes("/lib/tvnav.ts") ? {
    "./player": player, "./playerControls": "export const hidePlayerControls=()=>false;",
  }[spec] : null;
  if (mock) return { url: "data:text/javascript," + encodeURIComponent(mock), shortCircuit: true };
  return next(spec, ctx);
} });

const rosterKey = "vortx.web.profiles.v1", activeKey = "vortx.web.activeProfile.v1";
const tick = () => new Promise(resolve => setImmediate(resolve));
const ada = { name: "Ada Drew", id: "nm1234567" };
const jo = "Jo René";
const title = (id, name, cast, extra) => ({ id, name, cast, genres: ["Drama"], ...extra });
const both = title("tt2", "Both & More", [{ name: "Stage Alias", imdb_id: ada.id }, " Jo  RENE\u0301 "], { genres: ["drama", "Mystery"] });
const solo = title("tt3", "One credit", [ada]);

async function setup(t, { type = "movie", rows = [both, solo], cast = [ada, jo], profile, tv = false } = {}) {
  const f = await fresh();
  globalThis.HTMLElement = globalThis.HTMLButtonElement = class {};
  globalThis.document = createFakeDom({ Base: HTMLElement }).document;
  document.documentElement.classList.toggle("tv", tv);
  document.querySelector = selector => document.documentElement.querySelector(selector);
  document.querySelectorAll = selector => document.documentElement.querySelectorAll(selector);
  const host = document.body.appendChild(document.createElement("main"));
  host.setAttribute("id", "detail-host");
  host.classList.add("active");
  f.local.setItem(rosterKey, JSON.stringify([{ id: "one", name: "One", avatar: "A", look: {}, ...profile },
    { id: "two", name: "Two", avatar: "B", look: {} }]));
  f.local.setItem(activeKey, "one");
  const provider = { transportUrl: "https://catalog.invalid/manifest.json", manifest: {
    id: "synthetic", resources: [{ name: "meta", types: [type], idPrefixes: ["tt", "tmdb:"] }, "catalog"], types: [type],
    catalogs: [{ id: "items", type, name: "Titles", extraSupported: ["genre"] }],
  } };
  f.local.setItem("vortx.web.addons.v1", JSON.stringify([provider.transportUrl]));
  f.vault.startSessionAuthority();
  const detail = await import("../views/detail.ts" + f.query);
  const { openHomeChoices, pickKey } = await import("./homeChoices.ts" + f.query);
  const { hiddenRecommendations } = await import("./hiddenRecommendations.ts" + f.query);
  const { controllerNavigate } = await import("./tvnav.ts" + f.query);
  const { parseRoute } = await import("./router.ts" + f.query);
  const requests = [], typed = row => ({ type, ...row });
  const seed = typed(title("tt1", "Starting title", cast));
  globalThis.fetch = async url => {
    const path = new URL(url).pathname;
    requests.push(path);
    if (path.includes("/catalog/")) return Response.json({ metas: (await rows).map(typed) });
    if (path.includes("/meta/")) return Response.json({ meta: path.endsWith("/tt1.json") ? seed : typed(both) });
    throw Error("Unexpected lookup");
  };
  t.after(() => detail.closeDetail());
  const find = selector => host.querySelector(selector);
  const all = selector => Array.from(host.querySelectorAll(selector));
  const open = async (id = "tt1") => {
    location.hash = "#/detail/" + type + "/" + id;
    await detail.openDetail(host, [provider], type, id, null);
    await tick();
  };
  return { ...f, open, find, all, requests, type, provider, typed, pickKey, openHomeChoices, hiddenRecommendations,
    back: () => controllerNavigate("back"), route: parseRoute, shelf: () => find("[data-cast-matches]"),
    cards: () => all("[data-cast-target]"), filters: () => all("[data-cast-filter]"),
    storage: key => window.dispatchEvent(Object.assign(new Event("storage"), { key })) };
}

for (const type of ["movie", "series"]) test(type + " Detail explains a real intersection, filters by two and returns to the same card", async t => {
  const f = await setup(t, { type, tv: type === "series" });
  await f.open();
  assert.equal(f.requests.length, 2);
  assert.ok(f.shelf(), "Detail has a cast shelf");
  assert.match(f.shelf().textContent, /More with this cast/);
  assert.equal(f.cards().length, 2);
  assert.match(f.cards()[0].textContent, /Both & More/);
  assert.match(f.cards()[0].textContent, /Ada Drew.*Jo René.*Drama/s);
  assert.doesNotMatch(f.shelf().innerHTML, /nm1234567|Stage Alias|Mystery/);
  assert.deepEqual(f.filters().map(button => button.textContent.trim()), ["Ada Drew", jo]);
  const held = keydown("Enter", { repeat: true });
  f.filters()[0].dispatchEvent(held);
  assert.equal(held.defaultPrevented, true);
  for (const i of [0, 1]) {
    const button = f.filters()[i];
    button.focus(); button.click();
    assert.equal(f.filters()[i].getAttribute("aria-pressed"), "true");
    assert.equal(document.activeElement, f.filters()[i]);
  }
  assert.equal(f.cards().length, 1);
  assert.equal(f.requests.length, 2, "no metadata, stream or playback fanout");
  f.cards()[0].click();
  assert.deepEqual(f.route(), { name: "detail", type, id: both.id });
  await f.open(both.id);
  assert.ok(f.find("[data-cast-return]"));
  if (type === "series") assert.equal(f.back(), true);
  else f.find("[data-cast-return]").click();
  assert.deepEqual(f.route(), { name: "detail", type, id: "tt1" });
  await f.open();
  assert.equal(f.cards().length, 1);
  assert.equal(document.activeElement, f.cards()[0]);
  assert.ok(f.filters().every(button => button.getAttribute("aria-pressed") === "true"));
});

test("stable identities win over names and duplicate aliases, roles and crew never invent a match", async t => {
  const same = { name: "Ada Drew", id: "nm2222222" };
  const f = await setup(t, {
    cast: [ada, { name: "A. Drew", id: ada.id }, "Unknown Actor", "Smith", "J. Morris", "Sam Jones", "Jan Tate"],
    rows: [
      title("tt2", "Verified", [{ name: "Stage Alias", imdb_id: ada.id }, ada]),
      title("tt3", "Different", [same]),
      title("tt4", "Ambiguous", ["Ada Drew"]),
      title("tt5", "Crew", [], { director: "Ada Drew", writers: ["Sam Jones"], links: [{ category: "writer", name: "Jan Tate" }] }),
      title("tt6", "Bad credit", ["Unknown Actor", "Smith", "J. Morris", { name: "Sam Jones", id: "https://invalid.invalid" }]),
      title("tt7", "Forged", [], { detailCredits: { cast: [ada] }, actors: [{ name: "Someone Else", role: "Jan Tate" }] }),
      title("tt8", "Actor link", [], { links: [{ category: "Actor", name: "JAN TATE", url: "https://private.invalid" }] }),
      title("tt9", "Homonyms", [{ name: "Sam Jones", id: "nm5566778" }, { name: "Sam Jones", id: "nm5566779" }]),
    ],
  });
  await f.open();
  assert.equal(f.cards().length, 2);
  assert.match(f.cards()[0].textContent, /Verified/);
  assert.match(f.cards()[1].textContent, /Actor link/);
  assert.deepEqual(f.filters().map(button => button.textContent.trim()), ["Ada Drew", "Jan Tate"]);
  assert.doesNotMatch(f.shelf().innerHTML, /private.invalid|https:|nm\d+/);
  f.filters()[0].click(); f.filters()[1].click();
  assert.equal(f.cards().length, 0);
  assert.match(f.shelf().textContent, /no titles|no matches/i);
  f.filters()[0].click();
  assert.equal(f.cards().length, 1);
});

test("admission excludes unsafe, live, restricted, unsupported, duplicate, dismissed and hidden aliases on every activation", async t => {
  const f = await setup(t, { rows: [
    both, solo, title("tt4", "Mature", [ada], { adult: true }), title("tt5", "Schedule", [ada], { live: true }),
    title("tt6", "Locked", [ada], { restricted: true }), title("tt7?secret", "Unsafe", [ada]),
    title("other:8", "Unsupported", [ada]), title("tmdb:movie:88", "Visible", [ada]),
    title("tmdb:88", "Duplicate", [ada]), title("tmdb:movie:77", "Hidden alias", [ada]),
  ] });
  const home = f.openHomeChoices();
  assert.ok(home.save({ ...home.choices, dismissed: [f.pickKey(f.typed(solo))] }));
  const editor = f.hiddenRecommendations();
  assert.ok(editor.read().hide(f.typed(title("tmdb:77", "Hidden", []))));
  await f.open();
  assert.equal(f.cards().length, 2);
  assert.match(f.cards()[1].textContent, /Visible/);
  const detached = f.cards()[0];
  assert.ok(editor.read().hide(f.typed(both)));
  assert.equal(f.cards().length, 1);
  detached.click();
  assert.equal(f.route().id, "tt1");
  const stale = f.cards()[0];
  f.local.setItem(home.key, "{");
  stale.click();
  assert.equal(f.route().id, "tt1");
  f.storage(home.key);
  assert.equal(f.shelf(), null);
  assert.equal(f.requests.length, 2);
});

test("a missing cast intersection remains useful and omits the unreachable filters", async t => {
  const f = await setup(t, { rows: [] });
  await f.open();
  assert.match(f.shelf()?.textContent ?? "", /no shared cast|no verified/i);
  assert.equal(f.filters().length, 0);
});

test("profile retirement removes displayed matches and invalidates detached targets", async t => {
  const f = await setup(t);
  await f.open();
  const previous = f.cards()[0];
  assert.ok(previous);
  f.local.setItem(activeKey, "two"); f.storage(activeKey);
  f.local.setItem(activeKey, "one"); f.storage(activeKey);
  assert.equal(f.shelf(), null);
  previous.click();
  assert.equal(f.route().id, "tt1");
});

test("late catalogue results cannot cross a viewer change", async t => {
  const pending = deferred();
  const f = await setup(t, { rows: pending.promise });
  await f.open();
  f.local.setItem(activeKey, "two"); f.storage(activeKey);
  pending.resolve([both]);
  await tick();
  assert.equal(f.shelf(), null);
});

for (const profile of [{ kids: true }, { restricted: true }, { limits: true }]) {
  test("a viewer without positive recommendation access cannot see matches " + JSON.stringify(profile), async t => {
    const f = await setup(t, { profile });
    await f.open();
    assert.equal(f.shelf(), null);
  });
}

test("a third title cannot supply missing proof, and bare numbers never cross providers", async t => {
  const f = await setup(t, { cast: ["Jan Tate", { name: "Lee Quinn", id: 77 }], rows: [
    title("tt2", "Direct", [{ name: "Jan Tate", id: "nm5555" }]),
    title("tt3", "Indirect", [{ name: "Alias Name", id: "nm5555" }]),
    title("tt4", "Same provider", [{ name: "Alternative Name", id: 77 }]),
  ] });
  await f.open();
  assert.equal(f.cards().length, 2);
  assert.doesNotMatch(f.shelf().textContent, /Indirect/);
  const { detailMeta } = await import("./addon.ts" + f.query);
  const { matchCast } = await import("./castMatches.ts" + f.query);
  const parse = (id, source, cast) => detailMeta(f.typed(title(id, "Title", cast)), f.type, id, source);
  const a = parse("tt1", f.provider, [{ name: "Lee Quinn", id: 77 }]);
  const b = parse("tt2", { ...f.provider }, [{ name: "Lee Quinn", id: 77 }]);
  assert.deepEqual(matchCast(a, [b]), []);
  assert.equal(JSON.stringify(a).includes("77"), false);
});

test("a dismissal during a cast hop cannot open the target or restore the old recommendation", async t => {
  const f = await setup(t);
  await f.open();
  f.cards()[0].click();
  const editor = f.hiddenRecommendations();
  assert.ok(editor.read().hide(f.typed(both)));
  const count = f.requests.length;
  await f.open(both.id);
  assert.equal(f.requests.length, count);
  assert.equal(f.find("[data-cast-return]"), null);
  assert.equal(f.shelf(), null);
});

test("Back retires if the original title becomes hidden while looking at its match", async t => {
  const f = await setup(t, { tv: true });
  await f.open();
  f.cards()[0].click();
  await f.open(both.id);
  const previous = f.find("[data-cast-return]");
  assert.ok(previous);
  assert.ok(f.hiddenRecommendations().read().hide(f.typed(title("tt1", "Starting title", []))));
  previous.click();
  assert.notEqual(f.route().id, "tt1");
  assert.equal(f.find("[data-cast-return]"), null);
});

test("malformed, unknown or non-acting entries never imply a shared performance", async t => {
  const bad = ["Not Applicable", "To Be Announced", "No Name", "Various Artists", "Unknown Actor",
    { name: "Jules Gray", department: "Directing" }, { name: "Robin Lane", job: "Writer" }, "Joe Morris as Doctor"];
  const f = await setup(t, { cast: bad, rows: [title("tt2", "Crew", bad)] });
  await f.open();
  assert.equal(f.cards().length, 0);
});

test("two selections keep a third performer disabled until a choice is removed", async t => {
  const f = await setup(t, { cast: [ada, jo, "Jan Tate"], rows: [both, title("tt3", "Third", ["Jan Tate"])] });
  await f.open();
  f.filters()[0].click();
  f.filters()[1].click();
  assert.equal(f.filters()[2].hasAttribute("disabled"), true);
  f.filters()[1].click();
  assert.equal(f.filters()[2].hasAttribute("disabled"), false);
});

test("known offline aliases protect a hidden prefixed IMDb ID against a TMDB result", async t => {
  const { default: guides } = await import("./filmOrders.json", { with: { type: "json" } });
  const ref = guides[0].films[0];
  const f = await setup(t, { rows: [title("tmdb:movie:" + ref.tmdb, "Another ID", [ada])] });
  assert.ok(f.hiddenRecommendations().read().hide(f.typed(title("imdb:" + ref.imdb, "Hidden", []))));
  await f.open();
  assert.equal(f.cards().length, 0);
});

test("matching one ID cannot override a conflicting second ID, and either explicit namespace can verify an alias", async t => {
  const f = await setup(t, { cast: [{ name: "Ada Drew", imdb_id: "nm123", tmdb_id: 45 }], rows: [
    title("tt2", "Conflict", [{ name: "Ada Drew", imdb_id: "nm123", tmdb_id: 46 }]),
    title("tt3", "Secondary", [{ name: "Screen Alias", tmdbId: 45 }]),
    title("tt4", "Malformed", [{ name: "Ada Drew", imdb_id: "nm123", tmdbId: 45, tmdb_id: 46 }]),
  ] });
  await f.open();
  assert.equal(f.cards().length, 1);
  assert.match(f.cards()[0].textContent, /Secondary/);
});

test("validated movie video IDs close a hidden alias outside the offline guide without changing the target route", async t => {
  const f = await setup(t, { rows: [
    title("tmdb:77", "Same as hidden", [ada], { behaviorHints: { defaultVideoId: "tt7777777" } }),
    title("tmdb:78", "Same as source", [ada], { behaviorHints: { defaultVideoId: "tt1" } }),
    title("tmdb:79", "Available", [ada], { behaviorHints: { defaultVideoId: "tt9999999" } }),
    title("tt9999999", "Duplicate", [ada]),
  ] });
  assert.ok(f.hiddenRecommendations().read().hide(f.typed(title("tt7777777", "Hidden", []))));
  await f.open();
  assert.equal(f.cards().length, 1);
  assert.match(f.cards()[0].textContent, /Available/);
  f.cards()[0].click();
  assert.equal(f.route().id, "tmdb:79");
});

test("a later provider alias hides the whole title even when an IMDb card arrived first", async t => {
  const f = await setup(t, { rows: [
    title("tt7777777", "Earlier card", [ada]),
    title("tmdb:77", "Later alias", [ada], { behaviorHints: { defaultVideoId: "tt7777777" } }),
    title("tmdb:tv:78", "Wrong type", [ada]),
    title("tt1234:1:3", "Episode", [ada]),
  ] });
  assert.ok(f.hiddenRecommendations().read().hide(f.typed(title("tmdb:77", "Hidden", []))));
  await f.open();
  assert.equal(f.cards().length, 0);
});

test("a changing count keeps the same live region for assistive technology", async t => {
  const f = await setup(t);
  await f.open();
  const status = f.shelf().querySelector('[role="status"]');
  assert.match(status.textContent, /2 titles/);
  f.filters()[1].click();
  assert.equal(status.isConnected, true);
  assert.match(status.textContent, /1 title/);
});

test("a hidden, restricted or adult alias vetoes an earlier matching title", async t => {
  const flags = ["hidden", "restricted", "adult"];
  const f = await setup(t, { rows: flags.flatMap((flag, i) => [
    title("tt80" + i, "Earlier card", [ada]),
    title("tmdb:" + (80 + i), "Flagged", [ada], { [flag]: true, behaviorHints: { defaultVideoId: "tt80" + i } }),
  ]) });
  await f.open();
  assert.equal(f.cards().length, 0);
});

test("a typed series episode never becomes a cast destination", async t => {
  const f = await setup(t, { type: "series", rows: ["tmdb:tv:1:2:3", "tmdb:series:1:2:3", "tmdb:show:1:2:3"]
    .map(id => title(id, "Episode", [ada])) });
  await f.open();
  assert.equal(f.cards().length, 0);
});

test("filtering, a return and teardown release every page-owned storage observer", async t => {
  const { getEventListeners } = await import("node:events");
  const f = await setup(t);
  const count = () => getEventListeners(window, "storage").length;
  const baseline = count();
  await f.open();
  const mounted = count();
  for (let i = 0; i < 4; i++) f.filters()[0].click();
  assert.equal(count(), mounted);
  f.cards()[0].click();
  await f.open(both.id);
  f.back();
  await f.open();
  assert.equal(count(), mounted);
  const { closeDetail } = await import("../views/detail.ts" + f.query);
  closeDetail();
  assert.equal(count(), baseline);
});

test("a restricted duplicate vetoes an earlier exact ID even beyond the 18-card display cap", async t => {
  const f = await setup(t, { rows: [both, ...Array.from({ length: 18 }, (_, i) => title("tt7" + i, "Safe", [ada])),
    { ...both, restricted: true }] });
  await f.open();
  assert.ok(f.cards().length > 0 && f.cards().length <= 18);
  assert.doesNotMatch(f.shelf().textContent, /Both & More/);
  assert.equal(f.requests.length, 2);
});

test("a restricted alias outside the display cap vetoes an early title", async t => {
  const f = await setup(t, { rows: [both, ...Array.from({ length: 18 }, (_, i) => title("tt7" + i, "Safe", [ada])),
    title("tmdb:998", "Restricted alias", [ada], { restricted: true, behaviorHints: { defaultVideoId: both.id } })] });
  await f.open();
  assert.ok(f.cards().length > 0);
  assert.doesNotMatch(f.shelf().textContent, /Both & More/);
  assert.equal(f.requests.length, 2);
});

test("excess restricted aliases fail closed without more catalogue requests", async t => {
  const f = await setup(t, { rows: [both, ...Array.from({ length: 65 }, (_, i) => title("tt80" + i, "Restricted", [ada], { restricted: true }))] });
  await f.open();
  assert.equal(f.shelf(), null);
  assert.equal(f.requests.length, 2);
});

test("cast admission checks raw denials, schedules and contradictory release or maturity fields", async t => {
  const denials = [{ behaviorHints: { adult: true } }, { behaviorHints: { hidden: true } }, { isNSFW: true },
    { regionAvailable: false }, { links: [{ category: "Restricted", name: "yes" }] }, { scheduled: true },
    { releaseInfo: "2001", releaseDate: "2002-01-01" }, { certification: "G", maturityRating: "R" },
    { links: [{ category: "Restricted", name: true }] }, { genres: ["Adult"] }];
  const f = await setup(t, { rows: [...denials.map((flags, i) => title("tt8" + i, "Denied", [ada], flags)), solo] });
  await f.open();
  assert.deepEqual(f.cards().map(node => node.querySelector("strong").textContent), [solo.name]);
});

test("a later unflagged duplicate can bridge a hidden alias past the cast cap", async t => {
  const f = await setup(t, { rows: [title("tmdb:77", "Hidden alias", [ada]), solo,
    ...Array.from({ length: 17 }, (_, i) => title("tt8" + i, "No credits", [])),
    title("tmdb:77", "Repeat", [], { behaviorHints: { defaultVideoId: "tt7777777" } })] });
  assert.ok(f.hiddenRecommendations().read().hide(f.typed(title("tt7777777", "Hidden", []))));
  await f.open();
  assert.deepEqual(f.cards().map(node => node.querySelector("strong").textContent), [solo.name]);
});

test("a later alias with no credits can veto release, scheduling or maturity evidence", async t => {
  const f = await setup(t, { rows: [solo, ...[
    [{ ageRating: "G" }, { certification: "R" }], [{ releaseInfo: "2008" }, { year: 2023 }],
    [{}, { behaviorHints: { isScheduled: true } }],
  ].flatMap(([first, second], i) => [title("tmdb:movie:97" + i, "Earlier", [ada], first),
    title("tmdb:97" + i, "Later", [], second)])] });
  await f.open();
  assert.deepEqual(f.cards().map(node => node.querySelector("strong").textContent), [solo.name]);
});

test("non-acting markers on fallback actors and actor links cannot supply matches", async t => {
  const f = await setup(t, { rows: [
    title("tt10", "Writer", [], { actors: [{ ...ada, role: "Writer" }] }),
    title("tt11", "Crew", [], { actor: { ...ada, known_for_department: "Directing" } }),
    title("tt12", "Production", [], { links: [{ category: "Actor", name: ada.name, type: "Producer" }] }),
    title("tt13", "Performer", [], { actor: { ...ada, role: "Captain" } }),
  ] });
  await f.open();
  assert.deepEqual(f.cards().map(node => node.querySelector("strong").textContent), ["Performer"]);
});

for (const change of ["flag", "manifest", "legacy", "folder"]) {
  test("a " + change + " restriction blocks the cast catalogue before a request and at tap", async t => {
    const f = await setup(t);
    await f.open();
    const held = f.cards()[0];
    assert.ok(held);
    const def = f.provider.manifest.catalogs[0];
    if (change === "flag") def.restricted = true;
    if (change === "manifest") f.provider.manifest.behaviorHints = { isNSFW: true };
    if (change === "legacy") f.local.setItem("vortx.web.hiddenRails.v1", JSON.stringify(["movie:items:synthetic"]));
    if (change === "folder") {
      const { openHomeViewer, catalogKey } = await import("./homeChoices.ts" + f.query);
      const { blankLayout, folderID } = await import("./homeLayout.ts" + f.query);
      const layout = blankLayout(), id = folderID(["folder"]);
      layout.folders = [{ id, name: "Hidden", rows: [catalogKey({ addon: f.provider, def })] }];
      layout.hidden = [id];
      f.local.setItem("vortx.web.catalog-layout.v1." + openHomeViewer().binding, JSON.stringify(layout));
    }
    held.click();
    assert.equal(f.route().id, "tt1");
    assert.equal(f.cards().length, 0);
    await f.open();
    assert.equal(f.cards().length, 0);
    assert.equal(f.requests.filter(path => path.includes("/catalog/")).length, 1);
  });
}

test("a catalogue withdrawn during a cast hop cannot issue the target lookup", async t => {
  const f = await setup(t);
  await f.open();
  f.cards()[0].click();
  f.provider.manifest.catalogs[0].restricted = true;
  const count = f.requests.length;
  await f.open(both.id);
  assert.equal(f.requests.length, count);
  assert.equal(f.shelf(), null);
});

test("an explicit acting credit outweighs a biographical department but never a contradictory job", async t => {
  const f = await setup(t, { rows: [
    title("tt10", "Acting", [{ ...ada, department: "Acting", known_for_department: "Sound" }]),
    title("tt11", "Director", [{ ...ada, job: "Director", department: "Acting" }]),
    title("tt12", "Writer", [], { links: [{ category: "Actor", name: ada.name, department: "Writing" }] }),
  ] });
  await f.open();
  assert.deepEqual(f.cards().map(node => node.querySelector("strong").textContent), ["Acting"]);
});

test("a future release on a late duplicate vetoes an earlier undated cast match", async t => {
  const f = await setup(t, { rows: [both, solo, { ...both, releaseInfo: String(new Date().getUTCFullYear() + 5) }] });
  await f.open();
  assert.deepEqual(f.cards().map(node => node.querySelector("strong").textContent), [solo.name]);
});

test("a new maturity limit in the viewer's settings blocks a cast hop before the storage event", async t => {
  const f = await setup(t);
  await f.open();
  const held = f.cards()[0];
  const roster = JSON.parse(f.local.getItem(rosterKey));
  roster[0].look.maturityCeiling = 0;
  f.local.setItem(rosterKey, JSON.stringify(roster));
  held.click();
  assert.equal(f.route().id, "tt1");
  assert.equal(f.cards().length, 0);
});
