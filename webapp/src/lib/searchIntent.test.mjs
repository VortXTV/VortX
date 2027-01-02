import test from "node:test";
import assert from "node:assert/strict";
import { setMaxListeners } from "node:events";
import { registerHooks, stripTypeScriptTypes } from "node:module";
import { readFileSync } from "node:fs";
import { deferred, fresh } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

// Real Search, page cursors, viewer grants and Detail. The only transport is this synthetic fixture.
registerHooks({ resolve(specifier, context, next) {
  const mocks = {
    "../lib/player": "export const play=async()=>{throw Error('unexpected Play')}, currentPlayToken=()=>1, setSkipSegments=()=>{}, close=()=>{}, isPlayerOpen=()=>false;",
    "../lib/skip": "export const fetchSkipSegments=async()=>[];",
    "../lib/trailer": "export const resolveBackendTrailer=async()=>null, userTrailerLang=()=>'en';",
    "./player": "export const isPlayerOpen=()=>false, dismissPlayerSurface=()=>false, close=()=>{};",
    "./playerControls": "export const hidePlayerControls=()=>false;",
  };
  if (mocks[specifier] && /\/(detail|tvnav)\.ts/.test(context.parentURL)) {
    return { url: "data:text/javascript," + encodeURIComponent(mocks[specifier]), shortCircuit: true };
  }
  return next(specifier, context);
} });
const owner = "vortx.web.activeProfile.v1", roster = "vortx.web.profiles.v1", installs = "vortx.web.addons.v1";
const film = { id: "opaque:É/part?A", name: "The Valley", type: "movie", year: 2001, country: "France",
  aliases: ["La Vallée", "谷", "token=leak", "https://media.invalid", "reflectedsecret"], edition: "Festival" };
const show = { id: film.id, name: film.name, type: "series", releaseInfo: "2017–2021",
  original_title: "谷物", transliterations: ["Tani Mòno"], origin_country: ["JP", "KR"],
  videos: [{ id: "part:two", season: 2, episode: 9 }] };
const provider = (label, type = "movie") => ({
  transportUrl: "https://" + label + ".invalid/reflectedsecret/manifest.json",
  manifest: { name: label, id: "example", resources: ["catalog", "meta"],
    catalogs: [{ id: label, type, extraSupported: ["search", "skip"] }] },
});
async function setup(t, reply, { query = "valley", providers = [provider("north")], dedicated = false, profile = "one", wire } = {}) {
  const f = await fresh();
  setMaxListeners(20, window);
  const dom = createFakeDom({ Base: class {} });
  globalThis.HTMLElement = dom.FakeElement;
  globalThis.document = dom.document;
  document.documentElement.style = { setProperty() {}, removeProperty() {} };
  document.querySelectorAll = s => document.documentElement.querySelectorAll(s);
  document.querySelector = s => document.documentElement.querySelector(s);
  dom.FakeElement.prototype.insertAdjacentHTML = function(where, html) {
    assert.equal(where, "beforeend");
    this.innerHTML += html;
  };
  globalThis.requestAnimationFrame = () => 1;
  Object.assign(window, { setInterval: () => 1, clearInterval() {}, localStorage });
  const host = document.body.appendChild(document.createElement("main"));
  host.id = "main";
  location.hash = dedicated ? "#/bingecat/" : "#/search/" + encodeURIComponent(query);
  localStorage.setItem(roster, JSON.stringify([{ id: "one", name: "Main", look: {} },
    { id: "two", name: "Other", look: {} }, { id: "kid", name: "Child", kids: true, look: {} }]));
  localStorage.setItem(owner, profile);
  localStorage.setItem(installs, JSON.stringify(providers.map(addon => addon.transportUrl)));
  f.vault.startSessionAuthority();
  const calls = [], visits = [], submitted = [];
  globalThis.fetch = async (url, options) => {
    const parsed = new URL(url);
    assert.ok(parsed.hostname.endsWith(".invalid") || dedicated && parsed.hostname === "bingecat.com");
    calls.push({ url: parsed, signal: options?.signal });
    const data = await reply(parsed);
    return data instanceof Response ? data : Response.json(Array.isArray(data) ? { metas: data } : data);
  };
  const search = await import("../views/search.ts" + f.query);
  const store = await import("./store.ts" + f.query);
  const get = selector => host.querySelector(selector);
  const click = selector => {
    const button = get(selector);
    assert.ok(button && !button.closest("[hidden]") && !button.disabled, selector + " should be available");
    button.focus();
    button.click();
  };
  const open = () => click("#search-refine");
  const rows = () => host.querySelectorAll("[data-search-hit]");
  const facet = (name, value) => {
    click('[data-facet="' + name + '"]');
    assert.equal(get("#search-options").getAttribute("role"), "group");
    assert.match(get("#search-options").getAttribute("aria-label"), new RegExp(name, "i"));
    const choice = host.querySelectorAll("[data-pick]").find(btn => btn.textContent === value);
    assert.ok(choice, name + " choice " + value);
    choice.focus(); choice.click();
  };
  const input = (value, selector = "#search-alternate") => {
    const field = get(selector);
    field.value = value;
    field.dispatchEvent(new FakeEvent("input", { bubbles: true }));
  };
  search.renderSearchShell(host, dedicated ? "" : query, dedicated);
  get("#search-input").value = query;
  if (wire) wire(search.bindSearchForm, providers);
  else search.bindSearchForm(() => providers, q => submitted.push(q), visit => { visits.push(visit); return true; });
  t.after(() => search.disposeSearch());
  return { ...f, providers, visits, submitted, input, queryString: query, get, click, calls, open, rows, facet, store,
    load: () => search.loadSearch(providers, query, false), ...search };
}

test("Franchise matches need a complete series prefix and preserve exact films and same-name releases", async t => {
  const series = "Demon Slayer: Kimetsu no Yaiba", castle = series + " Infinity Castle", train = series + " – The Movie: Mugen Train";
  let names;
  const f = await setup(t, () => names.map(([type, name], i) => ({ type, name, id: "title" + i })));
  async function first(query, movies, shows) {
    names = [...movies.map(name => ["movie", name]), ...shows.map(name => ["series", name])];
    await f.loadSearch(f.providers, query, false);
    return f.get("#search-grid").querySelector(".poster-name").textContent;
  }
  for (const query of ["démon sl", "kimetsu no yaiba", "demon slayer anime", "demon slayer series"])
    assert.equal(await first(query, [castle, train], [series]), series, query);
  assert.equal(await first("demon slayer", [castle], ["Demon Slayer: Training", series]), series);
  assert.equal(await first("demon slayer mugen train", [train], [series]), train);
  assert.equal(await first(train, [castle, train], [series]), train);
  assert.equal(await first("demon slayer anime", ["Demon Slayer Anime"], [series]), "Demon Slayer Anime");
  assert.equal(await first("spider", ["Spider-Man: No Way Home", "Spider-Man"], ["Spider-Man"]), "Spider-Man: No Way Home");
  assert.equal(await first("avengers", ["Avengers: Endgame"], ["Avengers Assemble"]), "Avengers: Endgame");
  assert.equal(await first("dune", ["Dune"], ["Dune: Prophecy"]), "Dune");
  assert.equal(await first("demon", ["Demon Slayers"], ["Demon Slayer"]), "Demon Slayers");
  assert.equal(await first("demon", [castle], ["Demon A", "Demon B", "Demon C", series]), castle);
  const before = f.calls.length;
  names = [...Array.from({ length: 16 }, (_, i) => ["movie", castle + " " + i]), ["series", series]];
  await f.updateSearchSuggestions(f.providers, "demon slayer");
  assert.equal(f.get("#search-suggest").querySelector(".suggest-name").textContent, series);
  assert.equal(f.calls.length, before + 1);
});

test("Search refines visible names, explicit transliterations and facts locally, preserving the original route", async t => {
  const f = await setup(t, () => [film, show, { id: "other", type: "movie", name: "Unknown Valley" }]);
  await f.load();
  assert.equal(f.get("#search-grid").querySelectorAll("a.poster").length, 3);
  const before = [...localStorage.values];
  f.open();
  assert.equal(f.get("#search-refine").getAttribute("aria-expanded"), "true");
  assert.equal(f.rows().length, 3);
  assert.match(f.rows()[2].textContent, /Year unknown/);
  assert.doesNotMatch(f.get("#search-refinements").innerHTML, /token=|reflectedsecret|media.invalid/);
  f.input("la vallee");
  assert.equal(f.rows().length, 1);
  assert.match(f.rows()[0].textContent, /La Vallée/);
  f.input("谷物");
  assert.equal(f.rows().length, 1);
  f.input("tani mono");
  f.facet("year", "2017");
  f.facet("region", "JP");
  f.facet("season", "2");
  f.facet("type", "Series");
  assert.equal(f.rows().length, 1);
  assert.match(f.rows()[0].textContent, /Tani Mòno/);
  f.facet("type", "Movies");
  assert.equal(f.rows().length, 0);
  f.click('[data-refine="reset"]');
  assert.equal(f.rows().length, 3);
  assert.equal(f.get("#search-alternate").value, "");
  assert.deepEqual(f.submitted, []);
  assert.equal(f.calls.length, 1);
  assert.equal(location.hash, "#/search/valley");
  assert.deepEqual([...localStorage.values], before);
  f.get("#search-alternate").dispatchEvent(keydown("Escape"));
  assert.equal(f.get("#search-refinements").hidden, true);
  assert.equal(document.activeElement, f.get("#search-refine"));
  assert.equal(f.get("#search-grid").hidden, false);
});

test("Search keeps provider, cuts and incompatible episode numbering through repeated pages, retry and Detail", async t => {
  const providers = [provider("north"), provider("south", "series")];
  const cut = { ...film, edition: "Extended" }, other = { ...show, videos: [{ id: "alternate", season: 3, episode: 9 }] };
  let transient = true;
  const f = await setup(t, url => {
    if (url.pathname.includes("/meta/")) return { meta: show };
    if (url.hostname === "south.invalid") return url.pathname.includes("skip=") ? [] : [show];
    if (url.pathname.includes("skip=3")) return transient ? (transient = false, new Response("", { status: 503 })) : [cut, other];
    return url.pathname.includes("skip=") ? [] : [film, film, show];
  }, { providers });
  await f.load();
  f.open();
  assert.equal(f.rows().length, 3);
  f.facet("type", "Movies");
  await f.loadMoreSearch();
  const retry = f.get('[data-action="search-retry"]');
  assert.ok(retry);
  retry.focus();
  await f.loadMoreSearch(true, retry);
  assert.equal(f.rows().length, 2);
  assert.match(f.rows()[1].textContent, /Extended/);
  assert.equal(document.activeElement, f.rows()[1]);
  await f.loadMoreSearch();
  assert.match(f.calls.at(-1).url.pathname, /skip=5/);
  f.click('[data-refine="reset"]');
  assert.equal(f.rows().length, 5);
  const selected = f.rows().find(button => /south/i.test(button.textContent));
  selected.click();
  const [visit] = f.visits;
  assert.equal(visit.provider, providers[1]);
  assert.equal(visit.id, show.id);
  assert.equal(visit.type, "series");
  assert.ok(visit.accepts(show));
  assert.equal(visit.accepts(other), false);
  assert.equal(visit.accepts(film), false);
  const { hashFor, parseRoute } = await import("./router.ts" + f.query);
  const { openDetail, closeDetail } = await import("../views/detail.ts" + f.query);
  t.after(closeDetail);
  location.hash = hashFor({ name: "detail", type: visit.type, id: visit.id });
  assert.deepEqual(parseRoute(), { name: "detail", type: show.type, id: show.id });
  assert.doesNotMatch(location.hash, /south|reflectedsecret/);
  f.disposeSearch();
  const page = document.body.appendChild(document.createElement("div"));
  await openDetail(page, providers, show.type, show.id, null, undefined, undefined, undefined, undefined, visit);
  assert.deepEqual(f.calls.filter(c => c.url.pathname.includes("/meta/")).map(c => c.url.hostname), ["south.invalid"]);
  assert.match(page.textContent, /The Valley/);
});

test("Search offers one nearby credited name only by explicit press and never contacts another source", async t => {
  const f = await setup(t, () => [{ ...film, cast: ["Zoë Marten"] }, show], { query: "Zoe matren" });
  await f.load();
  f.open();
  assert.equal(f.rows().length, 2);
  assert.match(f.get('[data-refine="person"]').textContent, /Zoë Marten/);
  f.click('[data-refine="person"]');
  assert.equal(f.rows().length, 1);
  assert.match(f.rows()[0].textContent, /Valley/);
  assert.equal(f.get("#search-input").value, "Zoe matren");
  assert.equal(f.calls.length, 1);
  assert.equal(f.submitted.length, 0);
  f.click('[data-refine="reset"]');
  assert.equal(f.rows().length, 2);
});

test("Search rejects ambiguous, exact, short, excessive and distant spelling candidates", async () => {
  const { nearbyPerson } = await import("./searchIntent.ts");
  const check = (q, names) => nearbyPerson(q, names);
  assert.equal(check("Elian", ["Elina"]), "Elina");
  assert.equal(check("Elian", ["Eliam", "Elina"]), undefined);
  assert.equal(check("Elian", ["Eliam", "Elian"]), undefined);
  assert.equal(check("Elia", ["Elias"]), undefined);
  assert.equal(check("Eliza", ["Elian"]), undefined);
  assert.equal(check("Elian", ["Elina", ...Array(1000).fill("Another"), "Eliam"]), undefined);
  assert.equal(check("Olive Stone", ["Oliver Stone"]), "Oliver Stone");
});

test("Search admits only attested saved names, excludes hidden and restricted rows and revokes on change", async t => {
  const rows = [film, { ...show, hidden: true }, { ...show, id: "age", ageRating: "18+" },
    { ...show, id: "locked", behaviorHints: { isRestricted: true } }, { ...show, id: "live", live: true }];
  const f = await setup(t, () => rows);
  localStorage.setItem("vortx.web.library.v1", JSON.stringify([{ ...film, id: "legacy", name: "Legacy Valley" }]));
  f.store.toggleLibrary({ ...film, id: "saved", name: "Saved Valléy" });
  f.store.toggleLibrary({ ...film, id: "unrelated", name: "Unrelated" });
  await f.load();
  f.open();
  assert.equal(f.rows().length, 2);
  assert.match(f.rows()[1].textContent, /Saved Valléy/);
  assert.doesNotMatch(f.get("#search-refinements").textContent, /Legacy|Unrelated|Tani/);
  const held = f.rows()[0];
  const { hiddenRecommendations } = await import("./hiddenRecommendations.ts" + f.query);
  assert.equal(hiddenRecommendations().read().hide(film), true);
  assert.doesNotMatch(f.get("#search-refinements").textContent, /Festival/);
  held.click();
  assert.equal(f.visits.length, 0);
  if (f.get("#search-refinements").hidden) f.open();
  assert.equal(f.rows().length, 1);
  f.store.toggleLibrary({ ...film, id: "saved", name: "Saved Valléy" });
  assert.doesNotMatch(f.get("#search-refinements").textContent, /Saved Valléy/);
});

for (const retirement of ["profile", "provider", "edited query", "new route"]) {
  test("Search discards retained refinements after " + retirement, async t => {
    const slow = deferred();
    const f = await setup(t, url => url.pathname.includes("skip=") ? slow.promise : [film]);
    await f.load();
    f.open();
    const held = f.rows()[0];
    const more = f.loadMoreSearch();
    if (retirement === "profile") localStorage.setItem(owner, "two");
    if (retirement === "provider") f.providers[0].transportUrl = "https://replacement.invalid/manifest.json";
    if (retirement === "edited query") { f.input("new", "#search-input"); f.get("#search-input").dispatchEvent(keydown("Escape")); }
    if (retirement === "new route") location.hash = "#/library";
    held.click();
    slow.resolve([{ ...film, id: "late", name: "Late reply" }]);
    await more;
    assert.equal(f.visits.length, 0);
    assert.doesNotMatch(f.get("#search-refinements").textContent, /Late reply|Festival/);
    assert.doesNotMatch(f.get("#search-grid").textContent, /The Valley/);
    assert.equal(f.get("#search-more-wrap").textContent, "");
    assert.equal(f.calls.length, 2);
  });
}

test("Search cannot borrow an adult's refinements for a child viewer", async t => {
  const f = await setup(t, () => [film], { profile: "kid" });
  await f.load();
  assert.ok(f.get("#search-refine")?.hidden);
  assert.equal(f.calls.length, 0);
});

test("Search remote Back collapses local options, returns focus and keeps the typed query", async t => {
  const f = await setup(t, () => [film]);
  await f.load();
  f.open();
  const { controllerNavigate } = await import("./tvnav.ts" + f.query);
  assert.equal(controllerNavigate("back"), true);
  assert.equal(f.get("#search-refinements").hidden, true);
  assert.equal(document.activeElement, f.get("#search-refine"));
  assert.equal(location.hash, "#/search/valley");
});

test("Dedicated search refines only explicitly submitted pages, without recents, saved names or an address change", async t => {
  const addon = provider("dedicated");
  addon.transportUrl = "https://bingecat.com/stremio/reflectedsecret/manifest.json";
  const f = await setup(t, () => [film], { providers: [addon], dedicated: true });
  f.store.toggleLibrary({ ...film, name: "Saved Valley", id: "saved" });
  assert.equal(f.calls.length, 0);
  f.get("#search-form").dispatchEvent(new FakeEvent("submit"));
  await new Promise(resolve => setImmediate(resolve));
  f.open();
  assert.equal(f.rows().length, 1);
  f.input("la vallee");
  assert.equal(f.rows().length, 1);
  assert.equal(f.calls.length, 1);
  assert.equal(location.hash, "#/bingecat/");
  assert.deepEqual(f.store.recentSearches(), []);
});

test("Search keeps distinct regional releases and explicit season labels, and cannot silently launch an incompatible cut", async t => {
  const regional = { ...film, country: "Canada", original_title: "Le Vallon" };
  const named = { ...show, videos: [], season_number: 3 };
  const f = await setup(t, () => [film, regional, { ...named, season_number: 1 }, named]);
  await f.load();
  f.open();
  assert.equal(f.rows().length, 4);
  f.input("Le Vallon");
  assert.equal(f.rows().length, 1);
  f.rows()[0].click();
  const [visit] = f.visits;
  assert.ok(visit.accepts(regional));
  assert.equal(visit.accepts(film), false);
  assert.equal(visit.accepts({ ...regional, edition: "Broadcast" }), false);
  f.click('[data-refine="reset"]');
  f.facet("season", "3");
  assert.equal(f.rows().length, 1);
  f.rows()[0].click();
  assert.equal(f.visits[1].accepts({ ...named, season_number: 1 }), false);
});

test("Refinement leaves unknown dates unclaimed and never invents seasons from an ambiguous or hidden inventory", async t => {
  const f = await setup(t, () => [{ ...film, year: "unknown" },
    { ...show, videos: [{ id: "x", season: 2, episode: 4 }, { id: "x", season: 3, episode: 1, hidden: true },
      { id: "z", season: 9, episode: 4, isLive: true }] }]);
  await f.load();
  f.open();
  assert.equal(f.rows().length, 2);
  assert.match(f.rows()[0].textContent, /Year unknown/);
  assert.match(f.rows()[1].textContent, /Season unknown/);
  assert.equal(f.get('[data-facet="season"]'), null);
  f.facet("year", "2017");
  assert.equal(f.rows().length, 1);
});

test("Search never resurrects a stale input or an already withdrawn repeated title", async t => {
  const f = await setup(t, url => url.pathname.includes("skip=") ? [{ ...film, isHidden: true }] : [film, show]);
  await f.load();
  f.open();
  const stale = f.get("#search-alternate");
  f.click('[data-refine="close"]');
  f.open();
  f.input("谷物");
  stale.value = "valley";
  stale.dispatchEvent(new FakeEvent("input", { bubbles: true }));
  assert.equal(f.rows().length, 1);
  f.click('[data-refine="reset"]');
  await f.loadMoreSearch();
  assert.equal(f.rows().length, 1);
  assert.doesNotMatch(f.get("#search-refinements").textContent, /Festival/);
});

test("An empty provider response can still match an attested Library name with no focus or follow-up request", async t => {
  const f = await setup(t, () => []);
  f.store.toggleLibrary({ ...film, id: "bookmark", name: "Saved Valley" });
  await f.load();
  f.open();
  assert.equal(f.rows().length, 1);
  assert.match(f.rows()[0].textContent, /Saved Valley/);
  f.rows()[0].focus();
  assert.equal(f.calls.length, 1);
  f.rows()[0].click();
  assert.equal(f.visits[0].id, "bookmark");
  assert.equal(f.visits[0].provider, undefined);
});

test("A held first page cannot publish an alias or actor after its search policy is replaced", async t => {
  const slow = deferred();
  const f = await setup(t, () => slow.promise);
  const search = f.load();
  f.open();
  const { addonOrder } = await import("./addonOrder.ts" + f.query);
  const scope = addonOrder(f.providers, "search");
  assert.equal(scope.search.toggle(f.providers[0], "movie"), true);
  window.dispatchEvent(Object.assign(new Event("storage"), { key: scope.search.key }));
  slow.resolve([{ ...film, cast: ["Lori Writer"] }]);
  await search;
  assert.equal(f.calls.length, 1);
  assert.equal(f.rows().length, 0);
  assert.equal(f.get("#search-refinements").hidden, true);
  assert.doesNotMatch(document.getElementById("main").textContent, /Vallée|Lori|Festival/);
});

test("A query edited back to the existing deep link and submitted before debounce is searchable", async t => {
  const f = await setup(t, () => [film]);
  await f.load();
  f.input("valleys", "#search-input");
  f.input("valley", "#search-input");
  f.get("#search-form").dispatchEvent(new FakeEvent("submit"));
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(f.calls.length, 2);
  assert.equal(f.get("#search-grid").querySelectorAll("a.poster").length, 1);
  f.open();
  assert.equal(f.rows().length, 1);
});

test("Search explains conflicting episode numbering and keeps non-Latin marks in local matches", async t => {
  const offset = { ...show, videos: [{ id: "part:two", season: 2, episode: 12 }] };
  const f = await setup(t, () => [show, offset, { ...film, name: "सुर", aliases: ["नदी"] }]);
  await f.load();
  f.open();
  assert.match(f.rows()[0].textContent, /S2 E9/);
  assert.match(f.rows()[1].textContent, /S2 E12/);
  f.input("नदी");
  assert.equal(f.rows().length, 1);
  f.input("नदा");
  assert.equal(f.rows().length, 0);
});

test("An actual Search press hands off the selected provider once and refuses a different Detail edition before streams", async t => {
  const text = readFileSync(new URL("../main.ts", import.meta.url), "utf8");
  const wire = text.slice(text.indexOf("function wireSearchForm("), text.indexOf("/** Global click delegation:"));
  const visits = [], historyEntries = [];
  const chosen = provider("chosen", "series"), peer = provider("peer");
  chosen.manifest.resources.push("stream");
  const f = await setup(t, url => {
    if (url.pathname.includes("/meta/")) return { meta: { ...film, edition: "Standard" } };
    return url.hostname === "chosen.invalid" ? [film] : [];
  }, { providers: [peer, chosen], wire: (bindSearchForm, addons) => {
    const env = { bindSearchForm, addons, playbackBusy: () => false, navigate: () => assert.fail("unexpected route"),
      history: { pushState(data, title, address) { historyEntries.push({ data, title, address }); location.hash = address; } },
      hashFor: route => "#/detail/" + route.type + "/" + encodeURIComponent(route.id),
      renderRoute: (...args) => visits.push(args) };
    Function(...Object.keys(env), stripTypeScriptTypes(wire) + "\nwireSearchForm()")(...Object.values(env));
  } });
  await f.load();
  f.open();
  assert.equal(f.rows().length, 1);
  f.rows()[0].click();
  assert.equal(visits.length, 1);
  assert.deepEqual(historyEntries, [{ data: null, title: "", address: "#/detail/movie/" + encodeURIComponent(film.id) }]);
  const [route, , visit] = visits[0];
  assert.deepEqual(route, { name: "detail", type: film.type, id: film.id });
  f.disposeSearch();
  const detail = await import("../views/detail.ts" + f.query);
  t.after(detail.closeDetail);
  const host = document.body.appendChild(document.createElement("div"));
  await detail.openDetail(host, [peer, chosen], route.type, route.id, undefined, undefined, undefined, undefined, undefined, visit);
  assert.match(host.textContent, /edition could not be verified/);
  assert.deepEqual(f.calls.filter(c => !c.url.pathname.includes("/catalog/")).map(c => c.url.hostname), ["chosen.invalid"]);
});

test("Every nested release, edition, region and year used for refinement survives the provider cursor", async t => {
  const cases = [
    [{ edition: { name: "Long" } }, { edition: { name: "Short" } }],
    [{ edition: [{ title: "Long" }] }, { edition: [{ title: "Short" }] }],
    [{ firstAirDate: "2002-03-05" }, { firstAirDate: "2005-03-05" }],
    [{ behaviorHints: { year: 2001 } }, { behaviorHints: { year: 2008 } }],
    [{ country: { name: "India" } }, { country: { name: "Ireland" } }],
    [{ links: [{ category: "premiered", name: "2006" }] }, { links: [{ category: "premiered", name: "2007" }] }],
  ];
  const reply = index => cases.map((pair, i) => ({ name: "Shared edition", id: "edition" + i, type: "movie", ...pair[index] }));
  const f = await setup(t, url => url.pathname.includes("skip=") ? reply(1) : reply(0));
  await f.load();
  f.open();
  assert.equal(f.rows().length, cases.length);
  await f.loadMoreSearch();
  assert.equal(f.rows().length, cases.length * 2);
  assert.ok(f.get('[data-action="search-more"]'));
  for (const expected of ["Long", "Short", "2005", "2008", "Ireland", "2007"]) {
    assert.ok(f.rows().some(row => row.textContent.includes(expected)), expected);
  }
  await f.loadMoreSearch();
  assert.equal(f.rows().length, cases.length * 2);
  assert.equal(f.get('[data-action="search-more"]'), null);
});

test("A restricted typed link, credit, alternate or release cannot supply refinement hints", async t => {
  const f = await setup(t, () => [{ ...film, aliases: [{ name: "Hidden Alias", hidden: true }],
    links: [{ category: "alias", name: "Hidden Link", hidden: true }, { category: "country", name: "India", restricted: true }],
    cast: [{ name: "Lori Writer", hidden: true }] }, { ...show, released: false }], { query: "Lori Writre" });
  await f.load();
  f.open();
  assert.equal(f.rows().length, 1);
  assert.doesNotMatch(f.get("#search-refinements").textContent, /Hidden|Lori Writer|India/);
  f.input("Hidden");
  assert.equal(f.rows().length, 0);
});

test("A catalogue-only result must verify its distinguishing facts before opening a different provider's reply", async t => {
  const addon = provider("catalogue");
  addon.manifest.resources = ["catalog"];
  const title = { id: "regional", type: "movie", name: "Same", year: 2018, region: "Ireland" };
  const f = await setup(t, () => [title], { providers: [addon] });
  await f.load();
  f.open();
  f.rows()[0].click();
  const [visit] = f.visits;
  assert.equal(visit.provider, undefined);
  assert.equal(visit.accepts({ ...title, year: undefined }), false);
  assert.equal(visit.accepts({ ...title, region: undefined }), false);
  assert.equal(visit.accepts({ ...title, name: "An unrelated local title" }), false);
  assert.equal(visit.accepts({ ...title, name: "Local title", originalTitle: title.name }), true);
  assert.equal(visit.accepts(title), true);
});

test("An exact provider can omit a repeat's date and region only when no competing edition needs that evidence", async t => {
  const partial = { id: "same", type: "movie", name: "Seen Twice" };
  const movie = { ...partial, year: 2013, country: "Finland" };
  const providers = [provider("one"), provider("two", "series")];
  const f = await setup(t, url => url.pathname.includes("skip=") ?
    (url.hostname === "one.invalid" ? [{ ...movie, year: 2022, country: "Italy" }] : []) :
    [url.hostname === "one.invalid" ? movie : partial], { providers });
  await f.load();
  f.open();
  assert.equal(f.rows().length, 2);
  f.rows()[0].click();
  assert.ok(f.visits[0].accepts(partial));
  assert.equal(f.visits[0].accepts({ ...partial, year: 2014 }), false);
  assert.equal(f.visits[0].accepts({ ...partial, country: "Chile" }), false);
  await f.loadMoreSearch();
  assert.equal(f.rows().length, 3);
  f.rows()[0].click();
  assert.equal(f.visits[1].accepts(partial), false);
  assert.ok(f.visits[1].accepts(movie));
});

test("A visible provider cannot silently hand a press to a different installation after withdrawing metadata", async t => {
  const f = await setup(t, () => [film]);
  await f.load();
  f.open();
  f.providers[0].manifest.resources.pop();
  f.rows()[0].click();
  assert.equal(f.visits.length, 0);
  assert.equal(f.calls.length, 1);
});

test("The page cursor, visible facts and Detail agree on hint fields, numeric IDs and nested editions", async t => {
  const f = await setup(t, () => []);
  const { searchFacts, searchVisit, searchPageKey } = await import("./searchIntent.ts" + f.query);
  const { detailMeta } = await import("./addon.ts" + f.query);
  const title = { id: "stable", type: "series", name: "Fixture" };
  const parse = fields => detailMeta({ ...title, ...fields }, title.type, title.id);
  for (const [first, second, expected] of [
    [{ behaviorHints: { cut: "First" } }, { behaviorHints: { cut: "Second" } }, "First"],
    [{ behaviorHints: { edition: "First" } }, { behaviorHints: { edition: "Second" } }, "First"],
    [{ editionId: 2 }, { editionId: 3 }, "Edition 2"],
    [{ behaviourHints: { edition_id: 2 } }, { behaviourHints: { edition_id: 3 } }, "Edition 2"],
    [{ edition: { id: 2, name: "Limited" } }, { edition: { id: 3, name: "Limited" } }, "Limited"],
    [{ cut: "First", edition: "English" }, { cut: "English", edition: "First" }, "First"],
    [{ behaviorHints: { country: "Italy" } }, { behaviorHints: { country: "Chile" } }, "Italy"],
    [{ behaviorHints: { season: 2 } }, { behaviorHints: { season: 3 } }, "2"],
    [{ links: [{ category: "season", name: "2" }] }, { links: [{ category: "season", name: "3" }] }, "2"],
  ]) {
    const a = parse(first), b = parse(second);
    assert.notEqual(searchPageKey(a), searchPageKey(b), JSON.stringify(first));
    const source = searchFacts(a, () => true);
    assert.ok([...source.versions, ...source.region, ...source.season].includes(expected), JSON.stringify(first));
    const visit = searchVisit(source, f.providers[0], () => true, () => true, true);
    assert.equal(visit.accepts(a), true, JSON.stringify(first));
    assert.equal(visit.accepts(b), false, JSON.stringify(second));
    assert.equal(visit.accepts(parse({})), false, "unverified " + JSON.stringify(first));
  }
});

test("Two competing releases block only the unresolved third hit, including across providers and filters", async t => {
  const providers = [provider("first"), provider("second", "series")];
  const base = { type: "movie", id: "shared", name: "Editions" };
  const a = { ...base, behaviorHints: { cut: "Extended" } }, b = { ...base, behaviorHints: { cut: "Final" } };
  const f = await setup(t, url => url.hostname === "first.invalid" ? [a, base] : [b], { providers });
  await f.load();
  f.open();
  assert.equal(f.rows().length, 3);
  const sparse = f.rows().find(row => !/Extended|Final/.test(row.textContent));
  sparse.click();
  assert.equal(f.visits.length, 0);
  assert.match(f.get("#search-count").textContent, /choose.*edition/i);
  for (const [label, yes, no] of [["Extended", a, b], ["Final", b, a]]) {
    f.rows().find(row => row.textContent.includes(label)).click();
    const target = f.visits.at(-1);
    assert.ok(target.accepts(yes));
    assert.equal(target.accepts(no), false);
    assert.equal(target.accepts(base), false);
  }
  assert.equal(f.calls.length, 2);
});

test("An ordinary same-provider repeat with thinner facts remains a playable direct choice", async t => {
  const item = { type: "movie", id: "ordinary", name: "Ordinary" };
  const f = await setup(t, () => [{ ...item, year: 2001 }, item]);
  await f.load();
  f.open();
  f.rows()[0].click();
  assert.ok(f.visits[0]?.accepts(item));
  assert.equal(f.calls.length, 1);
});

test("Cut and edition identifiers can distinguish routes without putting opaque provider IDs into labels", async t => {
  const title = { type: "movie", id: "typed", name: "Another" };
  const a = { ...title, cutId: "opaqueprivatefirst", editionId: "opaquecommon" };
  const b = { ...title, cutId: "opaqueprivatesecond", editionId: "opaquecommon" };
  const f = await setup(t, () => [a, b]);
  await f.load();
  f.open();
  assert.equal(f.rows().length, 2);
  assert.doesNotMatch(f.get("#search-refinements").textContent, /opaque/);
  f.rows()[0].click();
  assert.equal(f.visits[0].accepts(a), true);
  assert.equal(f.visits[0].accepts(b), false);
});

test("A season count is not a season label, and opaque edition identifiers get distinct local choice labels", async t => {
  const base = { type: "series", id: "count", name: "Six series" };
  const f = await setup(t, () => [{ ...base, seasons: 6, editionId: "opaque-a" }, { ...base, editionId: "opaque-b" },
    { ...base, id: "numbered", seasons: [{ season_number: 4 }] }]);
  await f.load();
  f.open();
  assert.match(f.rows()[0].textContent, /Season unknown/);
  assert.notEqual(f.rows()[0].textContent, f.rows()[1].textContent);
  assert.doesNotMatch(f.get("#search-refinements").textContent, /opaque/);
  f.click('[data-facet="season"]');
  assert.deepEqual(document.getElementById("search-options").querySelectorAll("button").map(x => x.textContent), ["Any", "4"]);
});

test("display labels in refinements keep original search input, routes and private names separate", async t => {
  const row = { ...film, name: "Night &amp;amp; Valley", aliases: ["La Vall&eacute;e", "token&#61;synthetic"], edition: "Restored &amp; Extended" };
  const f = await setup(t, () => [row, { ...film, id: "private", name: "token&#61;synthetic" }]);
  await f.load();
  f.open();
  assert.equal(f.rows().length, 1);
  assert.match(f.rows()[0].textContent, /Night & Valley/);
  assert.match(f.rows()[0].textContent, /La Vallée/);
  assert.match(f.rows()[0].textContent, /Restored & Extended/);
  assert.doesNotMatch(f.get("#search-refinements").textContent, /synthetic/);
  f.input("valley");
  assert.equal(f.rows().length, 1);
  assert.equal(row.name, "Night &amp;amp; Valley");
});

test("display labels restore focused raw region when the default and an offered option read identically", async t => {
  const f = await setup(t, url => url.pathname.includes("skip=") ? [{ ...film, id: "other", country: "Aberdeen" }] : [{ ...film, country: "Any" }]);
  await f.load();
  f.open();
  f.click('[data-facet="region"]');
  const option = f.get('[data-pick="1"]');
  assert.equal(option.textContent, "Any");
  option.focus();
  await f.loadMoreSearch();
  assert.equal(document.activeElement?.getAttribute("data-pick"), "2");
  document.activeElement.click();
  assert.equal(f.rows().length, 1);
});

test("Mixed edition labels and movie video IDs distinguish the cursor, sparse choice and Detail reply", async t => {
  const f = await setup(t, () => []);
  const { searchFacts, searchPageKey, searchCompetition, searchVisit } = await import("./searchIntent.ts" + f.query);
  const { detailMeta } = await import("./addon.ts" + f.query);
  const safe = () => true;
  for (const [first, second, type = "movie"] of [
    [{ edition: "Long" }, { cut: "Short" }],
    [{ version: "Long" }, { cutName: "Short" }],
    [{ versionName: "Long" }, { versionName: "Short" }],
    [{ edition: "Festival", version_name: "Long" }, { edition: "Festival", behaviourHints: { versionName: "Short" } }],
    [{ edition: "Long" }, { behaviorHints: { version_name: "Short" } }],
    [{ defaultVideoId: "tt111" }, { behaviorHints: { defaultVideoId: "tt222" } }],
    [{ featuredVideoId: 111 }, { featuredVideoId: 222 }],
    [{ behaviour_hints: { featured_video_id: "tt111" } }, { default_video_id: "tt222" }],
    [{ behaviorHints: { featuredVideoId: 111 } }, { behaviorHints: { featuredVideoId: "111" } }],
    [{ videos: [{ id: "tt111" }] }, { videos: [{ id: "tt222" }] }],
    [{ videos: [{ id: 111 }] }, { videos: [{ id: 222 }] }],
    [{ videos: [111] }, { videos: [222] }],
    [{ videos: [{ id: 111 }] }, { behaviorHints: { default_video_id: 222 } }],
    [{ defaultVideoId: 111, featuredVideoId: 222 }, { defaultVideoId: 222, featuredVideoId: 111 }],
    [{ season_number: 2 }, { season: 2, season_number: 3 }, "series"],
    [{ season_number: 2 }, { behaviourHints: { season_number: 3 } }, "series"],
  ]) {
    const parse = fields => detailMeta({ id: "tmdb:783", name: "Example", type, ...fields }, type, "tmdb:783");
    const [a, b, sparse] = [first, second, {}].map(parse);
    const group = [a, b, sparse].map(row => searchFacts(row, safe));
    const label = JSON.stringify([first, second]);
    assert.notEqual(searchPageKey(a), searchPageKey(b), label);
    assert.equal(searchCompetition(group[0], group), "competing", label);
    assert.equal(searchCompetition(group[2], group), "ambiguous", label);
    const visit = searchVisit(group[0], f.providers[0], safe, safe, true);
    assert.ok(visit.accepts(a), label);
    assert.equal(visit.accepts(b), false, label);
    assert.equal(visit.accepts(sparse), false, label);
  }
});

test("Shared edition labels cannot bridge different cuts, and a matching episode can expand into a full season list", async t => {
  const f = await setup(t, () => []);
  const { searchFacts, searchCompetition, searchVisit } = await import("./searchIntent.ts" + f.query);
  const safe = () => true;
  const group = [{}, { cut: "Long" }, { versionName: "Short" }].map(extra => searchFacts({ ...film, ...extra }, safe));
  assert.equal(searchCompetition(group[0], group), "ambiguous");
  assert.equal(searchCompetition(group[1], group), "competing");
  const source = searchFacts({ ...show, season_number: 2 }, safe);
  const visit = searchVisit(source, f.providers[0], safe, safe, true);
  assert.ok(visit.accepts({ ...show, videos: [...show.videos, { season: 3, episode: 1, id: "third" }] }));
  assert.equal(visit.accepts({ ...show, season_number: 3 }), false);
});

test("Movie video evidence stays private and a different Detail video stops before stream lookup", async t => {
  const chosen = provider("chosen");
  chosen.manifest.resources.push("stream");
  const base = { name: "Example", id: "tmdb:783", type: "movie" };
  const first = { ...base, videos: [{ id: "opaque-first" }] }, other = { ...base, videos: [{ id: "opaque-other" }] };
  const f = await setup(t, url => url.pathname.includes("/meta/") ? { meta: other } :
    url.pathname.includes("/stream/") ? { streams: [] } : [first, base, other], { providers: [chosen] });
  await f.load();
  f.open();
  assert.equal(f.rows().length, 3);
  assert.notEqual(f.rows()[0].textContent, f.rows()[2].textContent);
  assert.doesNotMatch(f.get("#search-refinements").textContent, /opaque/);
  f.rows()[1].click();
  assert.equal(f.visits.length, 0);
  f.rows()[0].click();
  const [visit] = f.visits;
  const { hashFor } = await import("./router.ts" + f.query);
  location.hash = hashFor({ name: "detail", type: visit.type, id: visit.id });
  f.disposeSearch();
  const detail = await import("../views/detail.ts" + f.query);
  t.after(detail.closeDetail);
  const host = document.body.appendChild(document.createElement("div"));
  await detail.openDetail(host, [chosen], visit.type, visit.id, undefined, undefined, undefined, undefined, undefined, visit);
  assert.match(host.textContent, /edition could not be verified/);
  assert.equal(f.calls.some(call => call.url.pathname.includes("/stream/")), false);
});

for (const focused of ["season", "year", "choice"]) {
  test("A withdrawn or disabled " + focused + " returns focus to the refinement input", async t => {
    const f = await setup(t, url => url.pathname.includes("skip=") ? [{ ...show, hidden: true }] : [show]);
    await f.load();
    f.open();
    if (focused === "choice") {
      f.click('[data-facet="season"]');
      f.get('[data-pick="1"]').focus();
    } else f.get('[data-facet="' + focused + '"]').focus();
    await f.loadMoreSearch();
    assert.equal(f.rows().length, 0);
    assert.equal(document.activeElement, f.get("#search-alternate"));
    assert.equal(f.get("[data-pick]"), null);
  });
}
