import test from "node:test";
import { getEventListeners, setMaxListeners } from "node:events";
import assert from "node:assert/strict";
import { Storage } from "./auth-adoption.fixtures.mjs";
import { createFakeDom } from "./fixtures/fakeDom.mjs";

test("Home shows only the chosen visible stations from mounted catalogues and retires stale actions without another request", async t => {
  const local = globalThis.localStorage = new Storage();
  globalThis.sessionStorage = new Storage();
  globalThis.location = { hash: "#/" };
  globalThis.window = Object.assign(new EventTarget(), { matchMedia: () => ({ matches: true }),
    setTimeout: () => 1, clearTimeout() {}, setInterval: () => 1, clearInterval() {} });
  setMaxListeners(16, window);
  globalThis.document = createFakeDom().document;
  const roster = [{ id: "first", name: "First" }, { id: "other", name: "Other" }, { id: "child", name: "Kid", kids: true }];
  local.setItem("vortx.web.profiles.v1", JSON.stringify(roster));
  const selected = "vortx.web.activeProfile.v1";
  local.setItem(selected, "first");
  const addon = { transportUrl: "https://station.invalid/private/manifest.json", manifest: {
    id: "sample", name: "Playlist", resources: ["catalog", "meta", "stream"], types: ["tv"],
    catalogs: [{ id: "sample-tv", type: "tv", name: "Stations" }],
  } };
  local.setItem("vortx.web.addons.v1", JSON.stringify([addon.transportUrl]));
  const metas = ["Alpha", "Bravo", "Charlie"].map((name, i) => ({ name, type: "tv", id: "raw-" + i, "group-title": "Fixtures" }));
  let count = 0;
  globalThis.fetch = async () => { count++; return Response.json({ metas }); };
  const vault = await import("./vault.ts");
  vault.startSessionAuthority();
  const board = await import("../views/board.ts");
  board.initSavedPosters();
  t.after(() => board.disposeFeatured());
  const load = async () => {
    board.disposeFeatured();
    await board.loadBoard([addon], board.renderBoardShell(document.body, [addon]));
    return document.getElementById("home-stations");
  };
  const { sourcePreferenceProfile } = await import("./store.ts");
  const { LiveLineup, LiveGroupChoices } = await import("./liveLineup.ts");
  const { channelsFrom } = await import("./liveGuide.ts");
  const viewer = sourcePreferenceProfile();
  const owner = new LiveLineup(local, viewer, addon.transportUrl, () => true, addon.manifest.id);
  const rows = channelsFrom([{ addonBase: addon.transportUrl, items: metas }]);
  const draft = owner.draft(rows);
  assert.equal(draft.editStation(rows[0], "Private weather", "49"), "");
  draft.toggleChannel(rows[1]);
  assert.ok(owner.save(draft));
  assert.ok((await load()).hidden);
  const baseline = getEventListeners(window, "storage").length;
  const ordinary = document.getElementById("rail-body-0");
  assert.match(ordinary.textContent, /Private weather/);
  assert.doesNotMatch(ordinary.textContent, /Bravo/);
  assert.equal(ordinary.querySelector("a.poster").getAttribute("title"), "Alpha", "library metadata keeps the provider label");
  const picks = new LiveGroupChoices(local, viewer, () => true);
  assert.ok(picks.save({ home: draft.visibleGroups()[0].key }));
  metas[2].channelNumber = 49;
  const row = await load();
  assert.equal(row.hidden, false);
  assert.doesNotMatch(row.textContent, /49/, "Home never advertises an unresolved or disputed number");
  assert.match(row.textContent, /Fixtures.*Private weather.*Charlie/s);
  assert.doesNotMatch(row.innerHTML, /Bravo|station.invalid|raw-|private\//);
  assert.equal(count, 2, "uses the existing catalogue reads");
  const card = row.querySelector("[data-station]");
  card.click();
  assert.equal(location.hash, "#/live");
  location.hash = "#/";
  const old = (await load()).querySelector("[data-station]");
  local.removeItem(owner.key);
  old.click();
  assert.equal(location.hash, "#/", "a changed playlist retires a still-mounted Home action");
  local.setItem(selected, "other");
  assert.ok((await load()).hidden);
  assert.equal(getEventListeners(window, "storage").length, baseline, "no listeners retained on a new viewer");
  local.setItem(selected, "child");
  assert.equal((await load())?.textContent ?? "", "");
});

test("Live labels and hidden stations apply to catalogue search, suggestions and Discover without saving or submitting alias text", async () => {
  const local = globalThis.localStorage = new Storage();
  globalThis.sessionStorage = new Storage();
  globalThis.location = { hash: "#/search/fixture" };
  globalThis.window = Object.assign(new EventTarget(), { matchMedia: () => ({ matches: true }),
    setTimeout: () => 1, clearTimeout() {}, setInterval: () => 1, clearInterval() {} });
  setMaxListeners(16, window);
  globalThis.document = createFakeDom().document;
  local.setItem("vortx.web.profiles.v1", JSON.stringify([{ id: "viewer", name: "Owner" }, { id: "guest", name: "Guest" }]));
  local.setItem("vortx.web.activeProfile.v1", "viewer");
  const addon = { transportUrl: "https://catalogue.invalid/private/manifest.json", manifest: {
    id: "fixture", name: "Playlist", resources: ["catalog", "meta", "stream"], types: ["tv"],
    catalogs: [{ id: "tv", type: "tv", name: "Stations", extraSupported: ["search"] }],
  } };
  local.setItem("vortx.web.addons.v1", JSON.stringify([addon.transportUrl]));
  const metas = ["Alpha", "Bravo"].map((name, i) => ({ name, type: "tv", id: "raw-" + i, "group-title": "Live" }));
  const requests = [];
  globalThis.fetch = async url => { requests.push(url); return Response.json({ metas }); };
  const q = "?auth-fixture=station-catalogues";
  (await import("./vault.ts" + q)).startSessionAuthority();
  const store = await import("./store.ts" + q);
  const { LiveLineup } = await import("./liveLineup.ts" + q);
  const { channelsFrom } = await import("./liveGuide.ts" + q);
  const owner = new LiveLineup(local, store.sourcePreferenceProfile(), addon.transportUrl, () => true, addon.manifest.id);
  const rows = channelsFrom([{ addonBase: addon.transportUrl, items: metas }]);
  const draft = owner.draft(rows);
  assert.equal(draft.editStation(rows[0], "Custom weather", "497"), "");
  draft.toggleChannel(rows[1]);
  assert.ok(owner.save(draft));
  const search = await import("../views/search.ts" + q);
  const discover = await import("../views/discover.ts" + q);
  const el = id => document.getElementById(id);
  search.renderSearchShell(document.body, "fixture");
  el("search-grid").insertAdjacentHTML = function(position, html) {
    assert.equal(position, "beforeend");
    this.innerHTML += html;
  };
  await search.loadSearch([addon], "fixture");
  await search.updateSearchSuggestions([addon], "fixture");
  for (const id of ["search-grid", "search-suggest"]) {
    assert.match(el(id).textContent, /Custom weather/);
    assert.doesNotMatch(el(id).textContent, /Bravo/);
  }
  window.dispatchEvent(new Event("vortx:profile-changed"));
  assert.doesNotMatch(document.body.textContent, /Custom weather/, "retire painted search results and suggestions");
  search.disposeSearch();
  location.hash = "#/discover/tv";
  discover.renderDiscoverShell(document.body, [addon], "tv");
  await discover.loadDiscover([addon], "tv");
  assert.match(el("discover-grid").textContent, /Custom weather/);
  assert.doesNotMatch(el("discover-grid").textContent, /Bravo/);
  assert.equal(el("discover-grid").querySelector("a.poster").getAttribute("href"), "#/detail/tv/raw-0");
  assert.equal(requests.length, 3);
  assert.doesNotMatch(requests.join(" "), /weather|Custom/);
  assert.equal(metas[0].name, "Alpha");
  window.dispatchEvent(new Event("vortx:profile-changed"));
  assert.doesNotMatch(document.body.innerHTML, /Custom weather/, "retire painted cards and accessibility labels");
  discover.disposeDiscover();
  const peer = { ...addon, transportUrl: "https://second.invalid/manifest.json" };
  const installed = "vortx.web.addons.v1";
  local.setItem(installed, JSON.stringify([addon.transportUrl, peer.transportUrl]));
  location.hash = "#/search/fixture";
  search.renderSearchShell(document.body, "fixture");
  el("search-grid").insertAdjacentHTML = function(position, html) {
    assert.equal(position, "beforeend");
    this.innerHTML += html;
  };
  await search.loadSearch([addon, peer], "fixture");
  await search.updateSearchSuggestions([addon, peer], "fixture");
  assert.match(el("search-grid").textContent, /Alpha/);
  assert.doesNotMatch(el("search-grid").textContent + el("search-suggest").textContent, /Custom weather|Bravo/);
  search.disposeSearch();
  local.setItem(installed, JSON.stringify([addon.transportUrl]));

  const { liveCatalogue, catalogueName } = await import("../views/liveCatalogue.ts" + q);
  const hidden = { ...metas[0], name: "Hidden duplicate", poster: "withdrawn", "group-title": "Old group" };
  const visible = { ...metas[0], poster: "public" };
  const originals = [hidden, visible];
  assert.equal(owner.save(draft), false, "a retired editor cannot write even after returning to the same ID");
  const fresh = new LiveLineup(local, store.sourcePreferenceProfile(), addon.transportUrl, () => true, addon.manifest.id);
  const edit = fresh.draft(channelsFrom([{ addonBase: addon.transportUrl, items: originals }]));
  edit.toggleGroup(edit.groups[0]);
  assert.ok(fresh.save(edit));
  const ref = { addon, def: addon.manifest.catalogs[0] };
  const projected = liveCatalogue(ref, originals, () => true);
  assert.deepEqual(projected.map(item => item.poster), ["public"], "a hidden membership never supplies a duplicate thumbnail");
  assert.equal(catalogueName(projected[0]), "Custom weather");
  assert.equal(catalogueName(visible), "Alpha", "raw provider items are never marked with private viewer labels");
  local.setItem("vortx.web.activeProfile.v1", "guest");
  assert.equal(catalogueName(projected[0]), "Alpha", "a retired private projection loses its alias");
  assert.equal(catalogueName(liveCatalogue(ref, [visible], () => true)[0]), "Alpha");
});
