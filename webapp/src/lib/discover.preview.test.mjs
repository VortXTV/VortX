import test, { afterEach } from "node:test";
import assert from "node:assert/strict";
import { Locks } from "./auth-adoption.fixtures.mjs";
import { registerHooks } from "node:module";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

// Use the real catalogue, posters, router, profile, store and TV key handler. Only the player is absent.
registerHooks({ resolve(specifier, context, next) {
  if (context.parentURL?.endsWith("/tvnav.ts") && ["./player", "./playerControls"].includes(specifier)) {
    const stub = "export const isPlayerOpen=()=>false, dismissPlayerSurface=()=>false, close=()=>{}, hidePlayerControls=()=>false;";
    return { url: "data:text/javascript," + encodeURIComponent(stub), shortCircuit: true };
  }
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
    return { url: new URL(specifier + ".ts", context.parentURL).href, shortCircuit: true };
  }
  return next(specifier, context);
} });
globalThis.Event = FakeEvent; // This synthetic window sets target and currentTarget during dispatch.
globalThis.HTMLElement = class extends EventTarget {};
const dom = createFakeDom({ Base: HTMLElement });
globalThis.document = dom.document;
document.querySelectorAll = selector => document.documentElement.querySelectorAll(selector);
document.querySelector = selector => document.documentElement.querySelector(selector);
globalThis.window = document.parentNode = document.createElement("window");
window.matchMedia = () => ({ matches: true });
window.webOS = {};
globalThis.location = { hash: "#/discover/movie" };
globalThis.requestAnimationFrame = () => 0;
globalThis.MutationObserver = class { observe() {} disconnect() {} };
globalThis.getComputedStyle = () => ({ visibility: "visible" });
const saved = new Map();
const writes = [];
globalThis.localStorage = {
  getItem: k => saved.get(k) ?? null,
  setItem: (k, v) => { writes.push(k); saved.set(k, v); },
  removeItem: k => { writes.push(k); saved.delete(k); },
};
const rosterKey = "vortx.web.profiles.v1";
const roster = [{ id: "one", name: "Owner", look: {} }, { id: "two", name: "Guest", look: {} }];
saved.set(rosterKey, JSON.stringify(roster));
globalThis.sessionStorage = { getItem: () => null, removeItem: () => {} };
// A real logout takes the exclusive browser lock even on test runners without Web Locks.
Object.defineProperty(globalThis, "navigator", { configurable: true, value: { locks: new Locks() } });
const sessionKey = "vortx.session.v1";
const synthetic = JSON.stringify({ account: { id: "fixture" }, token: "synthetic", dataKey: btoa("x".repeat(32)) });
saved.set(sessionKey, synthetic);
const vault = await import("./vault.ts");
vault.startSessionAuthority();
const changed = key => window.dispatchEvent(new FakeEvent("storage", { key }));
const { discoverTypes, renderDiscoverShell, loadDiscover, loadMoreDiscover, selectDiscoverCatalog } = await import("../views/discover.ts");
const { activeProfile, mergeSyncedProfiles, setNativeProfiles } = await import("./profiles.ts");
const store = await import("./store.ts");
const { controllerNavigate, initTvPlatform } = await import("./tvnav.ts");
const host = document.createElement("main");
host.id = "main";
document.body.appendChild(host);
const addon = { transportUrl: "https://catalog.invalid/private/manifest.json", manifest: {
  id: "catalog", name: "Catalog", resources: ["catalog"], catalogs: [
    { type: "movie", id: "recent", extra: [{ name: "skip" }] }, { type: "movie", id: "next" }, { type: "series", id: "shows", extraSupported: ["skip"] },
  ],
} };
const film = {
  id: "tt123", type: "movie", name: 'West < & "East"', description: "A day at sea. <img src=x>",
  genres: ["Drama", "History"], releaseInfo: "2026", runtime: "101 min", imdbRating: "8.2",
  poster: "https://img.invalid/poster.jpg", trailerStreams: [{ url: "https://never.invalid/trailer" }],
  videos: [{ id: "secret", streams: [{ url: "https://never.invalid/stream" }] }],
};
const requests = [];
let account = 0;
store.registerCwSyncPusher(null, () => { const owner = account; return () => owner === account; });
const triggers = () => [...host.querySelectorAll(".discover-preview-trigger")];
const modal = () => document.getElementById("discover-preview");
const back = () => modal()?.querySelector('[data-preview="back"]');
const details = () => modal()?.querySelector('[data-preview="details"]');
const key = (name, init) => {
  const e = keydown(name, init);
  document.activeElement.dispatchEvent(e);
  return e;
};
function open(index = 0) {
  const trigger = triggers()[index];
  assert.ok(trigger, "a secondary Preview action is available");
  trigger.focus();
  trigger.click();
  assert.ok(modal(), "a preview dialog opens");
  return trigger;
}
async function setup(items = [film], type = "movie") {
  location.hash = "#/discover/" + type;
  requests.length = 0;
  saved.set("vortx.web.addons.v1", JSON.stringify([addon.transportUrl]));
  globalThis.fetch = async url => {
    requests.push(String(url));
    return Response.json({ metas: items });
  };
  renderDiscoverShell(host, [addon], type);
  await loadDiscover([addon], type);
  writes.length = 0;
}
afterEach(() => {
  window.dispatchEvent(new FakeEvent("hashchange"));
  saved.delete("vortx.web.activeProfile.v1");
  saved.set(rosterKey, JSON.stringify(roster));
  for (const field of ["kids", "restricted", "nativeBinding", "badgeAccount"]) delete activeProfile()[field];
  store.setNativeAccountProjection(null);
  document.activeElement = document.body;
});

test("switching to an unavailable catalogue clears the previous featured title and action", async () => {
  await setup();
  const hero = document.getElementById("featured");
  assert.ok(!hero.hidden && hero.querySelector("a.btn-primary"));
  const next = host.querySelectorAll(".catalog-switch .chip")[1];
  const held = Promise.withResolvers();
  globalThis.fetch = () => held.promise;
  const selection = selectDiscoverCatalog(next.dataset.key);
  const cleared = hero.hidden && !hero.querySelector("a.btn-primary");
  held.resolve(new Response("", { status: 503 }));
  await selection;
  const retired = hero.hidden && !hero.querySelector("a.btn-primary");
  globalThis.fetch = async () => Response.json({ metas: [film] });
  await selectDiscoverCatalog(host.querySelectorAll(".catalog-switch .chip")[0].dataset.key);
  assert.ok(cleared && retired);
});

test("a malformed title cannot hide a later valid copy or corrupt the raw offset", async () => {
  await setup([{ ...film, name: 5 }, { ...film, poster: 4, genres: [false] }]);
  assert.equal(triggers().length, 1);
  await loadMoreDiscover();
  assert.ok(requests[1].endsWith("/skip=2.json"));
  assert.equal(triggers().length, 1);
});

test("a retired Discover button cannot advance the new selection", async () => {
  await setup();
  const retired = document.getElementById("discover-more-wrap").querySelector("button");
  await setup();
  await loadMoreDiscover(retired);
  assert.equal(requests.length, 1);
});

test("Discover retries an identical offset, keeps typed overlaps, and retires a reordered repeat", async () => {
  const b = { ...film, id: "b" }, series = { ...film, type: "series" };
  await setup([film, null, b, film]);
  const more = () => document.getElementById("discover-more-wrap").textContent;
  assert.equal(triggers().length, 2);
  const responses = [new Response("", { status: 503 }), Response.json({ metas: [film, series] }),
    Response.json({ metas: [b, film] })];
  globalThis.fetch = async url => { requests.push(url); return responses.shift(); };
  await loadMoreDiscover();
  assert.match(more(), /Retry/);
  document.getElementById("discover-more-wrap").querySelector("button").focus();
  await loadMoreDiscover();
  assert.equal(document.activeElement, host.querySelectorAll("a.poster")[2]);
  assert.equal(triggers().length, 3);
  await loadMoreDiscover();
  await loadMoreDiscover();
  assert.equal(more(), "");
  assert.equal(triggers().length, 3);
  assert.deepEqual(requests.slice(1).map(url => url.split("/").pop()), ["skip=4.json", "skip=4.json", "skip=6.json"]);
});

test("Discover ignores concurrent end events and completions after a route or owner change", async () => {
  for (const change of [() => { location.hash = "#/home"; },
    () => { saved.set("vortx.web.activeProfile.v1", "missing"); }]) {
    await setup();
    const work = Promise.withResolvers();
    globalThis.fetch = async url => { requests.push(url); return work.promise; };
    const load = loadMoreDiscover();
    await loadMoreDiscover();
    change();
    work.resolve(Response.json({ metas: [{ ...film, id: "late" }] }));
    await load;
    assert.equal(requests.length, 2);
    assert.equal(host.querySelectorAll("a.poster").length, 1);
    saved.delete("vortx.web.activeProfile.v1");
  }
});

test("a catalogue without skip never sends a speculative offset", async () => {
  await setup();
  await selectDiscoverCatalog(host.querySelectorAll(".catalog-switch .chip")[1].dataset.key);
  await loadMoreDiscover();
  assert.equal(requests.length, 2);
  assert.equal(document.getElementById("discover-more-wrap").textContent, "");
  await selectDiscoverCatalog(host.querySelectorAll(".catalog-switch .chip")[0].dataset.key);
});

test("Preview is a separate action. Focus and return leave the loaded grid, scroll, media, storage and route alone", async () => {
  await setup();
  const grid = document.getElementById("discover-grid");
  const poster = grid.querySelector("a.poster");
  const href = poster.getAttribute("href");
  assert.match(href, /tt123/);
  const preview = triggers()[0];
  assert.equal(preview?.tagName, "BUTTON");
  assert.equal(preview.closest("a"), null);
  assert.equal(preview.getAttribute("aria-haspopup"), "dialog");
  assert.ok(preview.getAttribute("aria-label").includes(film.name));
  host.scrollTop = 380;
  poster.focus();
  preview.focus();
  assert.equal(modal(), null);
  const before = grid.innerHTML;
  preview.click();
  assert.equal(document.activeElement, back());
  assert.equal(modal().getAttribute("aria-modal"), "true");
  assert.equal(document.getElementById(modal().getAttribute("aria-labelledby")).textContent, film.name);
  for (const word of ["2026", "101 min", "Drama", "History", "8.2", film.description]) assert.ok(modal().textContent.includes(word));
  assert.equal(modal().querySelector("img, iframe, video, audio, source"), null);
  assert.doesNotMatch(modal().innerHTML, /never.invalid|private|secret/);
  assert.equal(key("Tab").defaultPrevented, true);
  assert.equal(document.activeElement, details());
  key("Tab", { shiftKey: true });
  assert.equal(document.activeElement, back());
  assert.equal(key("Escape").defaultPrevented, true);
  assert.equal(document.activeElement, preview);
  assert.equal(modal(), null);
  assert.equal(host.scrollTop, 380);
  assert.equal(grid.innerHTML, before);
  assert.equal(grid.querySelector("a.poster"), poster);
  assert.equal(poster.getAttribute("href"), href);
  assert.equal(location.hash, "#/discover/movie");
  assert.equal(requests.length, 1);
  assert.deepEqual(writes, []);
});

test("an appended page gets its own preview and the ordinary series Details route needs a fresh press", async () => {
  const show = { id: "tt456", type: "series", name: "A show" };
  await setup([show], "series");
  const first = triggers()[0];
  globalThis.fetch = async url => {
    requests.push(String(url));
    return Response.json({ metas: [{ ...show, id: "opaque/35", name: "More & more" }, show] });
  };
  await loadMoreDiscover();
  assert.equal(triggers().length, 2);
  assert.equal(triggers()[0], first);
  const trigger = open(1);
  assert.match(modal().textContent, /More & more/);
  back().click();
  assert.equal(document.activeElement, trigger);
  open(1);
  const next = details();
  next.focus();
  key("Enter", { repeat: true });
  assert.equal(location.hash, "#/discover/series");
  key("Enter");
  assert.equal(location.hash, host.querySelectorAll("a.poster")[1].getAttribute("href"));
  assert.doesNotMatch(location.hash, /play=|t=/);
  assert.equal(modal(), null);
  assert.equal(requests.length, 2);
  assert.deepEqual(writes, []);
});

for (const field of ["kids", "restricted"]) {
  test(field + " profiles keep ordinary posters without a new preview", async () => {
    activeProfile()[field] = true;
    await setup();
    assert.ok(host.querySelector("a.poster"));
    assert.equal(triggers().length, 0);
  });
}
for (const [name, revoke] of Object.entries({
  kids: () => { activeProfile().kids = true; },
  restriction: () => { activeProfile().restricted = true; },
  account: () => { account++; },
  profile: () => saved.set("vortx.web.activeProfile.v1", "two"),
  credentials: () => { activeProfile().nativeBinding = "replacement"; },
  removed: () => saved.delete("vortx.web.addons.v1"),
  blocked: () => store.blockNativeAccountProjection("old"),
})) {
  test("an existing preview cannot navigate after a change to " + name, async () => {
    await setup();
    const trigger = open();
    const button = details();
    revoke();
    button.click();
    assert.equal(modal(), null);
    trigger.click();
    assert.equal(modal(), null);
    assert.equal(location.hash, "#/discover/movie");
    assert.equal(requests.length, 1);
  });
}

test("switching the catalogue retires the old tile and its dialog before the response", async () => {
  await setup();
  const old = open();
  const button = details();
  const other = host.querySelector(".catalog-switch .chip:not(.selected)");
  const switching = selectDiscoverCatalog(other.dataset.key);
  assert.equal(modal(), null);
  await switching;
  old.click();
  button.click();
  assert.equal(modal(), null);
  assert.equal(location.hash, "#/discover/movie");
  assert.equal(requests.length, 2);
});

test("profile changes dismiss immediately without focusing stale controls or activating a detached dialog", async () => {
  await setup();
  const trigger = open();
  const button = details();
  activeProfile().kids = true;
  window.dispatchEvent(new FakeEvent("vortx:profile-changed"));
  assert.equal(modal(), null);
  assert.notEqual(document.activeElement, trigger);
  button.click();
  assert.equal(location.hash, "#/discover/movie");
});

test("dialog cancel, backdrop and a new shell do not leave a keyboard handler behind", async () => {
  await setup();
  const trigger = open();
  modal().dispatchEvent(new FakeEvent("cancel"));
  assert.equal(document.activeElement, trigger);
  open();
  modal().click();
  assert.equal(modal(), null);
  open();
  renderDiscoverShell(host, [addon], "movie");
  assert.equal(modal(), null);
  document.body.focus();
  assert.equal(key("Escape").defaultPrevented, false);
});

test("native modal dialog path returns focus on the same card", async () => {
  let shown = 0;
  dom.FakeElement.prototype.showModal = function () { shown++; this.setAttribute("open", ""); };
  try {
    await setup();
    const trigger = open();
    assert.equal(shown, 1);
    back().click();
    assert.equal(document.activeElement, trigger);
  } finally { delete dom.FakeElement.prototype.showModal; }
});

test("a provider's optional fields cannot become markup, controls or another request", async () => {
  await setup([{ ...film, poster: undefined, releaseInfo: [], runtime: 82, genres: ["<video>", null],
    description: { url: "https://never.invalid/" }, imdbRating: "8<img src=x>" }]);
  open();
  assert.match(modal().textContent, /<video>/);
  assert.equal(modal().querySelector("video, img, iframe"), null);
  assert.equal(modal().querySelectorAll("button").length, 2);
  assert.doesNotMatch(modal().innerHTML, /never.invalid|object Object/);
  assert.equal(requests.length, 1);
});

test("a page from a retired account cannot gain a preview when the response arrives", async () => {
  await setup();
  const later = Promise.withResolvers();
  globalThis.fetch = () => later.promise;
  const pending = loadDiscover([addon], "movie");
  account++;
  later.resolve(Response.json({ metas: [film] }));
  await pending;
  assert.equal(triggers().length, 0);
  assert.equal(modal(), null);
});

test("a control cannot carry a film into another Discover route before the hash change event", async () => {
  await setup();
  open();
  location.hash = "#/discover/series";
  details().click();
  assert.equal(location.hash, "#/discover/series");
  assert.equal(modal(), null);
});

test("a cross-tab add-on change retires an open preview only when permission disappears", async () => {
  await setup();
  open();
  window.dispatchEvent(new FakeEvent("storage"));
  assert.ok(modal());
  saved.delete("vortx.web.addons.v1");
  window.dispatchEvent(new FakeEvent("storage"));
  assert.equal(modal(), null);
  assert.equal(requests.length, 1);
});

for (const tv of [false, true]) {
  test("controller Back restores the same tile in the " + (tv ? "TV fallback" : "browser"), async () => {
    if (tv) initTvPlatform();
    await setup();
    const trigger = triggers()[0];
    trigger.focus();
    assert.equal(controllerNavigate("select"), true);
    assert.ok(modal());
    assert.equal(controllerNavigate("back"), true);
    assert.equal(location.hash, "#/discover/movie");
    assert.equal(modal(), null);
    assert.equal(document.activeElement, trigger);
    assert.equal(requests.length, 1);
    assert.deepEqual(writes, []);
  });
}

test("controller movement and select cannot reach a nearer poster behind a fallback preview", async () => {
  await setup();
  open();
  const poster = host.querySelector("a.poster");
  const at = (node, left) => {
    node.getBoundingClientRect = () => ({ left, top: 10, right: left + 40, bottom: 50, width: 40, height: 40 });
  };
  at(back(), 100); at(poster, 160); at(details(), 240);
  let backgroundClicks = 0;
  poster.addEventListener("click", () => { backgroundClicks++; });
  assert.equal(controllerNavigate("moveRight"), true);
  assert.ok(document.activeElement === details(), "the nearer poster is outside the modal scope");
  assert.equal(controllerNavigate("moveLeft"), true);
  assert.ok(document.activeElement === back());
  for (const action of ["moveDown", "moveUp", "moveLeft"]) controllerNavigate(action);
  assert.ok(modal().contains(document.activeElement));
  poster.focus(); // An older TV may retain background focus despite the dialog.
  assert.equal(controllerNavigate("select"), true);
  assert.equal(backgroundClicks, 0);
  assert.ok(document.activeElement === back(), "the first press restores modal focus");
  controllerNavigate("moveRight");
  controllerNavigate("select");
  assert.equal(location.hash, poster.getAttribute("href"));
  assert.equal(modal(), null);
  assert.equal(requests.length, 1);
  assert.deepEqual(writes, []);
});

test("TV OK and D-pad stay on the preview and both platform Back keys return to the tile", async () => {
  initTvPlatform();
  for (const code of [461, 10009]) {
    await setup();
    const trigger = triggers()[0];
    assert.ok(trigger);
    trigger.focus();
    key("Enter");
    assert.equal(document.activeElement, back());
    key("ArrowRight");
    assert.equal(document.activeElement, details());
    key("Enter", { repeat: true });
    assert.ok(modal());
    key("ArrowLeft");
    assert.equal(document.activeElement, back());
    assert.equal(key("Unidentified", { keyCode: code }).defaultPrevented, true);
    assert.equal(modal(), null);
    assert.equal(document.activeElement, trigger);
    assert.equal(location.hash, "#/discover/movie");
    assert.equal(requests.length, 1);
  }
});

for (const [reason, replacement] of Object.entries({
  Kids: JSON.stringify([{ ...roster[0], kids: true }, roster[1]]),
  restricted: JSON.stringify([{ ...roster[0], restricted: true }, roster[1]]),
  deleted: JSON.stringify([roster[1]]),
  ambiguous: JSON.stringify([...roster, { ...roster[0], kids: true }]),
  unreadable: "{",
})) {
  test("a cached adult cannot keep or reopen a preview after a cross-tab roster change to " + reason, async () => {
    await setup();
    const trigger = open();
    const stale = details();
    saved.set(rosterKey, replacement);
    changed(rosterKey);
    assert.ok(!activeProfile().kids, "this tab still caches the original profile");
    assert.ok(!modal(), "the synopsis disappears without a manifest reload");
    stale.click();
    trigger.click();
    assert.ok(!modal());
    assert.equal(location.hash, "#/discover/movie");
    assert.equal(requests.length, 1);
    assert.deepEqual(writes, []);
    await setup();
    assert.equal(triggers().length, 0);
  });
}

test("same-tab profile hydration retires the active preview without another catalogue request", async () => {
  await setup();
  const trigger = open();
  try {
    mergeSyncedProfiles([{ ...roster[0], main: true, kids: true }]);
    assert.ok(!modal());
    trigger.click();
    assert.ok(!modal());
    assert.equal(requests.length, 1);
  } finally { mergeSyncedProfiles(roster); }
});

test("an accepted native profile uses its own permissions and leaves the signed-out roster alone", async () => {
  const stored = JSON.stringify([{ ...roster[0], kids: true }]);
  saved.set(rosterKey, stored);
  const native = { ...roster[0], restricted: false, binding: "native" };
  setNativeProfiles("scope", [native]);
  try {
    await setup();
    open();
    back().click();
    setNativeProfiles("scope", [{ ...native, restricted: true }]);
    await setup();
    assert.equal(triggers().length, 0);
    assert.equal(saved.get(rosterKey), stored);
    assert.deepEqual(writes, []);
  } finally { setNativeProfiles("", null); }
});

test("a delivered authority change retires the preview, old tile and pending catalogue with identical final bytes", async () => {
  await setup();
  const trigger = open();
  const before = vault.sessionOwner();
  changed(sessionKey);
  assert.ok(!modal());
  trigger.click();
  assert.ok(!modal());
  assert.ok(vault.sessionOwner().revision > before.revision);
  assert.equal(vault.sessionOwner().mode, "persisted");
  const delayed = Promise.withResolvers();
  globalThis.fetch = () => delayed.promise;
  const pending = loadDiscover([addon], "movie");
  changed(sessionKey);
  delayed.resolve(Response.json({ metas: [film] }));
  await pending;
  assert.equal(triggers().length, 0);
  assert.equal(location.hash, "#/discover/movie");
});

test("a blocked account loses its synopsis immediately, even without a storage event", async () => {
  await setup();
  const trigger = open();
  const owns = vault.captureSessionOwnership(vault.sessionOwner().session);
  saved.delete(sessionKey);
  try {
    assert.equal(owns(), false);
    assert.equal(vault.sessionOwner().mode, "blocked");
    assert.ok(!modal());
    trigger.click();
    assert.ok(!modal());
    await setup();
    assert.equal(triggers().length, 0);
  } finally {
    saved.set(sessionKey, synthetic);
    changed(sessionKey);
  }
});

const channel = { type: "tv", id: "ch:1/east", name: "East & West" };
const station = (path) => ({
  transportUrl: "https://tv.invalid/" + path + "/manifest.json",
  manifest: { id: "shared", name: "Live", resources: ["catalog", { name: "meta", types: ["tv"], idPrefixes: ["ch:"] }],
    catalogs: [{ id: "news", type: "tv", name: "News", extraSupported: ["skip"] }] },
});
const guides = () => host.querySelectorAll(".discover-guide-trigger");
const settle = () => new Promise(resolve => setImmediate(resolve));
const video = (day, hour, title) => {
  const at = new Date();
  at.setDate(at.getDate() + day);
  at.setHours(hour, 30, 0, 0);
  return { title, released: at.toISOString() };
};
async function liveGrid(addons = [station("one")], metas = [channel], routeType = "tv") {
  location.hash = "#/discover/" + routeType;
  requests.length = 0;
  saved.set("vortx.web.addons.v1", JSON.stringify(addons.map(a => a.transportUrl)));
  globalThis.fetch = async url => { requests.push(url); return Response.json({ metas }); };
  const types = discoverTypes(addons);
  const type = types.includes(routeType) ? routeType : (types[0] ?? "movie");
  renderDiscoverShell(host, addons, type);
  await loadDiscover(addons, type);
  writes.length = 0;
}

test("the default Discover link opens the only live catalogue but a later hash change retires its Guide", async () => {
  await liveGrid([station("only")], [channel], "movie");
  const button = guides()[0];
  assert.ok(button, "the rendered TV catalogue owns the Guide, even at the default movie URL");
  const response = Promise.withResolvers();
  globalThis.fetch = async url => { requests.push(url); return response.promise; };
  button.click();
  assert.ok(modal());
  assert.equal(requests[1], "https://tv.invalid/only/meta/tv/ch:1%2Feast.json");
  assert.equal(location.hash, "#/discover/movie");
  location.hash = "#/discover/tv"; // Before the hashchange callback, the old request is already stale.
  response.resolve(Response.json({ meta: { ...channel, videos: [video(0, 10, "Old listing")] } }));
  await settle();
  assert.equal(modal(), null);
  button.click();
  assert.equal(modal(), null);
  assert.equal(requests.length, 2);
});

test("Guide follows the selected installation, not a duplicate channel, and Back preserves the loaded page", async () => {
  const a = station("one"), b = station("two");
  await liveGrid([a, b]);
  const chip = host.querySelectorAll(".catalog-switch .chip")[1];
  await selectDiscoverCatalog(chip.dataset.key);
  const late = { ...channel, id: "ch:2/east" };
  globalThis.fetch = async url => { requests.push(url); return Response.json({ metas: [late] }); };
  await loadMoreDiscover();
  const grid = document.getElementById("discover-grid");
  const button = guides()[1];
  assert.ok(button, "each admitted live channel has a separate Guide button");
  assert.equal(button.closest("a"), null);
  assert.match(button.getAttribute("aria-label"), /East & West/);
  host.scrollTop = 580;
  button.focus();
  assert.equal(requests.length, 3);
  const poster = grid.querySelectorAll("a.poster")[1];
  const listing = [video(0, 23, "Overnight <news>"), video(1, 1, "Morning"), video(2, 1, "Later")];
  let options;
  globalThis.fetch = async (url, init) => {
    requests.push(url); options = init;
    return Response.json({ meta: { ...late, videos: listing } });
  };
  const history = globalThis.history = {
    state: null, pushState(state) { this.state = state; },
    back() { this.state = null; window.dispatchEvent(new FakeEvent("popstate")); },
  };
  try {
    button.click();
    await settle();
    assert.deepEqual(requests.slice(3), ["https://tv.invalid/two/meta/tv/ch:2%2Feast.json"]);
    assert.equal(options.redirect, "error");
    assert.equal(options.credentials, "omit");
    assert.ok(history.state);
    assert.doesNotMatch(JSON.stringify(history.state), /tv.invalid|east|one|two|news/);
    assert.equal(document.activeElement, back());
    assert.match(modal().textContent, /Overnight <news>/);
    assert.doesNotMatch(modal().textContent, /Morning|Later/);
    assert.equal(modal().querySelector("a, img, news, iframe, video, audio"), null);
    assert.doesNotMatch(modal().innerHTML, /tv.invalid|\/meta\//);
    key("ArrowRight");
    key("ArrowRight");
    key("Enter");
    assert.match(modal().textContent, /Overnight <news>/);
    assert.match(modal().textContent, /Morning/);
    assert.doesNotMatch(modal().textContent, /Later/);
    modal().querySelector('[data-day="0"]').click();
    assert.doesNotMatch(modal().textContent, /Morning/);
    history.back();
    assert.equal(modal(), null);
    assert.equal(document.activeElement, button);
    assert.equal(host.scrollTop, 580);
    assert.equal(grid.querySelectorAll("a.poster")[1], poster);
    assert.ok(chip.classList.contains("selected"));
    assert.equal(requests.length, 4);
    assert.equal(location.hash, "#/discover/tv");
    assert.deepEqual(writes, []);
  } finally { delete globalThis.history; }
});

test("Guide requires the live catalogue, channel type, declared metadata scope and a current unrestricted viewer", async () => {
  const a = station("one");
  await liveGrid([a], [{ ...channel, type: "movie" }, { ...channel, id: "other" }]);
  assert.equal(guides().length, 0);
  await liveGrid([a]);
  assert.equal(guides().length, 1);
  const stale = guides()[0];
  window.dispatchEvent(new FakeEvent("vortx:addons-changed"));
  stale.click();
  assert.equal(modal(), null);
  assert.equal(requests.length, 1);
  const duplicate = station("two");
  duplicate.manifest.catalogs.push({ ...duplicate.manifest.catalogs[0] });
  await liveGrid([duplicate]);
  assert.equal(guides().length, 0);
  const catalogOnly = station("catalog-only");
  catalogOnly.manifest.resources = ["catalog"];
  await liveGrid([catalogOnly]);
  assert.equal(guides().length, 0);
  activeProfile().kids = true;
  await liveGrid([a]);
  assert.equal(guides().length, 0);
  assert.ok(host.querySelector("a.poster"));
});

test("missing and mismatched listings cannot imply availability or borrow another provider, and retry is deliberate", async () => {
  await liveGrid([station("one"), station("two")]);
  const responses = [
    new Response(null, { status: 503 }),
    Response.json({ meta: { ...channel, videos: [video(0, 12, "Wrong listing")] } },
      { headers: { "content-range": "bytes 0-99/200" } }),
    ...[{ ...channel, id: "wrong" }, { ...channel, type: "channel" }, channel,
      { ...channel, videos: [{ released: "invalid" }] }, { ...channel, videos: [video(0, 18, "Real listing")] }]
      .map(meta => Response.json({ meta: { videos: [video(0, 12, "Wrong listing")], ...meta,
        ...(meta === channel ? { videos: [] } : {}) } })),
  ];
  globalThis.fetch = async url => { requests.push(url); return responses.shift(); };
  const button = guides()[0];
  assert.ok(button);
  button.click();
  for (let i = 0; i < 6; i++) {
    await settle();
    assert.equal(requests.length, i + 2);
    assert.doesNotMatch(modal().textContent, /Wrong listing|Watch|Play|Real listing/);
    assert.equal(modal().querySelector("a"), null);
    modal().querySelector("[data-guide-retry]").click();
  }
  await settle();
  assert.match(modal().textContent, /Real listing/);
  assert.ok(requests.slice(1).every(url => url === "https://tv.invalid/one/meta/tv/ch:1%2Feast.json"));
  assert.equal(controllerNavigate("back"), true);
  assert.equal(document.activeElement, button);
  assert.equal(modal(), null);
  assert.deepEqual(writes, []);
});

test("a pending Guide retires on Back, catalogue change and viewer changes, including a late successful response", async () => {
  for (const retire of [
    () => key("Escape"),
    () => { account++; },
    () => window.dispatchEvent(new FakeEvent("vortx:profile-changed")),
    () => { saved.delete("vortx.web.addons.v1"); changed("vortx.web.addons.v1"); },
    () => selectDiscoverCatalog(host.querySelector(".catalog-switch .chip:not(.selected)").dataset.key),
  ]) {
    await liveGrid([station("one"), station("two")]);
    const response = Promise.withResolvers();
    globalThis.fetch = async url => String(url).includes("/meta/") ? response.promise : Response.json({ metas: [channel] });
    assert.equal(guides().length, 1);
    guides()[0].click();
    const previous = modal();
    assert.ok(previous);
    await retire();
    response.resolve(Response.json({ meta: { ...channel, videos: [video(0, 7, "Retired")] } }));
    await settle();
    assert.equal(modal(), null);
    assert.doesNotMatch(previous.textContent, /Retired/);
    assert.deepEqual(writes, []);
  }
});

test("a replaced installation cannot publish into a newer Guide for the same channel", async () => {
  const a = station("retiring"), b = station("new");
  await liveGrid([a, b]);
  const old = Promise.withResolvers();
  let signal;
  globalThis.fetch = async (url, options) => {
    if (url.includes("/catalog/")) return Response.json({ metas: [channel] });
    if (url.includes("/retiring/")) { signal = options.signal; return old.promise; }
    return Response.json({ meta: { ...channel, videos: [video(0, 10, "Current channel")] } });
  };
  guides()[0].click();
  await selectDiscoverCatalog(host.querySelectorAll(".catalog-switch .chip")[1].dataset.key);
  assert.equal(signal.aborted, true);
  guides()[0].click();
  await settle();
  old.resolve(Response.json({ meta: { ...channel, videos: [video(0, 7, "Retired channel")] } }));
  await settle();
  assert.match(modal().textContent, /Current channel/);
  assert.doesNotMatch(modal().textContent, /Retired channel/);
  window.dispatchEvent(new FakeEvent("vortx:profile-changed"));
  assert.equal(modal(), null);
});

test("date-only, nameless and malformed entries cannot create listings or suppress a valid neighbour", async () => {
  await liveGrid();
  const valid = video(0, 23, "One late show");
  globalThis.fetch = async () => Response.json({ meta: { ...channel, videos: [
    { ...video(0, 11, "Cancelled"), released: valid.released.slice(0, 10) }, video(0, 10, "  "),
    { ...video(0, 12, "Afternoon"), overview: {} }, valid, { ...valid, title: "Simulcast" },
  ] } });
  guides()[0].click();
  await settle();
  assert.match(modal().textContent, /Afternoon/);
  assert.match(modal().textContent, /One late show/);
  assert.doesNotMatch(modal().textContent, /Cancelled|Programme/);
  modal().querySelector('[data-day="1"]').click();
  assert.match(modal().textContent, /Nothing listed/);
  assert.doesNotMatch(modal().textContent, /One late show|Simulcast/);
});

test("sparse event lists cannot turn an old start into today's or tomorrow's schedule", async () => {
  await liveGrid();
  globalThis.fetch = async () => Response.json({ meta: { ...channel, videos: [
    video(-4, 19, "Last week"), video(2, 21, "Later"),
  ] } });
  guides()[0].click();
  await settle();
  for (const day of [0, 1]) {
    modal().querySelector(`[data-day="${day}"]`).click();
    assert.match(modal().textContent, /Nothing listed/);
    assert.doesNotMatch(modal().textContent, /Last week|Later/);
  }
});

test("an old retry button cannot request the schedule again after success", async () => {
  await liveGrid();
  let calls = 0;
  globalThis.fetch = async () => ++calls === 1 ? Response.json({}) :
    Response.json({ meta: { ...channel, videos: [video(0, 6, "Morning")] } });
  guides()[0].click();
  await settle();
  const retry = modal().querySelector("[data-guide-retry]");
  retry.click();
  await settle();
  assert.match(modal().textContent, /Morning/);
  retry.click();
  assert.equal(calls, 2);
});

const browse = (action, option) => host.querySelectorAll('[data-browse="' + action + '"]')
  .find(node => option === undefined || node.dataset.option === option);

const watchRows = [
  { ...film, id: "tt4010", name: "Ocean", UserData: { Played: true } },
  { ...film, id: "tt4011", name: "Lake", watched: false },
  { ...film, id: "tt4012", name: "Sea" },
];
function applyWatch(value) {
  browse("open").click();
  browse("played", value).click();
  browse("apply").click();
}

async function checkSharedWatch() {
  await setup([...watchRows, { ...watchRows[0], UserData: { Played: false } }]);
  assert.deepEqual(posters(), ["Ocean", "Lake", "Sea"]);
  applyWatch("Played");
  assert.deepEqual(posters(), []);
  applyWatch("Unwatched");
  assert.deepEqual(posters(), []);
  applyWatch("Unknown");
  assert.deepEqual(posters(), ["Ocean", "Lake", "Sea"], "even a conflicting repeat must reveal nothing");
  browse("open").click();
  browse("title").value = "Ocean";
  browse("apply").click();
  assert.deepEqual(posters(), ["Ocean"]);
  globalThis.fetch = async () => Response.json({ metas: [{ ...watchRows[0], UserData: {} }] });
  await loadMoreDiscover();
  assert.deepEqual(posters(), ["Ocean"]);
  assert.deepEqual(writes, []);
}

test("a local overlay shares the catalogue but never the provider owner's played state or conflicting watch evidence", async () => {
  saved.set("vortx.web.activeProfile.v1", "two");
  changed("vortx.web.activeProfile.v1");
  await checkSharedWatch();
});

function projectProvider(mode) {
  const scope = "account.fixture";
  const binding = (kind, value) => JSON.stringify({ account: { kind, value }, revision: 0, transactionId: null });
  const viewers = roster.map((row, index) => ({ ...row, main: index === 0, pending: false, locked: false,
    restricted: false, kids: false, settings: { disabledAddons: [] }, binding: index && mode === "account"
      ? binding("shared", roster[0].id) : binding("own", "account-" + index) }));
  saved.set("vortx.web.activeProfile.v1." + scope, mode === "main" ? "one" : "two");
  setNativeProfiles(scope, viewers);
  const entries = [{ identity: addon.transportUrl, live: true, addon }];
  const ownerAddons = mode === "own" || mode === "account" ? [] : entries;
  const secondary = mode === "copy" ? structuredClone(entries) : entries;
  store.setNativeAccountProjection({ scope, profiles: viewers, ownerProfileId: "one", ownerAddons,
    addonsByProfile: { one: ownerAddons, two: secondary },
    addonOrderByProfile: { one: ownerAddons.map(row => row.identity), two: [addon.transportUrl] } });
}

for (const mode of ["shared", "copy", "account"]) {
  test("an inherited native installation keeps ordinary title filters and masks watch data " + mode, async () => {
    try {
      projectProvider(mode);
      await checkSharedWatch();
    } finally { setNativeProfiles("", null); }
  });
}

test("only the identified native installation owner may filter played and a same-address regrant retires it", async () => {
  try {
    for (const mode of ["main", "own"]) {
      projectProvider(mode);
      await setup(watchRows);
      applyWatch("Played");
      assert.deepEqual(posters(), ["Ocean"]);
      applyWatch("Unwatched");
      assert.deepEqual(posters(), ["Lake"]);
    }
    const stale = browse("open");
    projectProvider("shared");
    stale.click();
    assert.deepEqual(posters(), []);
    await checkSharedWatch();
  } finally { setNativeProfiles("", null); }
});

test("same-tab logout hides the synopsis synchronously before any replacement manifests arrive", async () => {
  await setup();
  const trigger = open();
  const stale = details();
  const leaving = vault.clearSession();
  assert.ok(!modal());
  trigger.click();
  stale.click();
  assert.ok(!modal());
  assert.equal(location.hash, "#/discover/movie");
  assert.equal(requests.length, 1);
  assert.equal((await leaving).status, "not-persisted");
  assert.equal(saved.has(sessionKey), false);
});

test("Discover gestures stay with the current catalogue and yield to the open preview", async () => {
  await setup([film, { ...film, name: "Next title", id: "tt124" }]);
  const featured = document.getElementById("featured");
  const title = () => featured.querySelector(".featured-title").textContent;
  const scroll = timeStamp => featured.dispatchEvent(new FakeEvent("wheel", {
    bubbles: true, deltaX: 85, deltaY: 2, deltaMode: 0, timeStamp,
  }));
  assert.equal(scroll(1), false);
  assert.equal(title(), "Next title");
  open();
  assert.equal(scroll(1001), true);
  assert.equal(title(), "Next title");
  back().click();
  assert.equal(scroll(2001), false);
  assert.equal(title(), film.name);
  location.hash = "#/discover/series";
  assert.equal(scroll(3001), true);
  assert.equal(title(), film.name);
  assert.equal(requests.length, 1);
});

const filters = (action) => host.querySelector('[data-discover="' + action + '"]');
const field = (name) => host.querySelector('[data-filter="' + name + '"]');
const posters = () => host.querySelectorAll("#discover-grid a.poster").map(card => card.getAttribute("title"));
const newFilm = (name, votes = 500) => ({ ...film, id: name, name, imdbVotes: votes, releaseStage: "Home release" });
const pool = [newFilm("Sea Wind"), newFilm("Sea Air"), newFilm("Sea Rain", 10), { ...newFilm("River Mist"), description: "Upstream" }];

test("local Discover filters apply and cancel without reads or writes. Saved draws restore the exact catalogue and never start playback", async () => {
  initTvPlatform();
  await setup(pool);
  const open = filters("edit");
  assert.ok(open);
  open.focus();
  key("Enter");
  assert.equal(open.getAttribute("aria-expanded"), "true");
  field("all").value = "Wind";
  key("Unidentified", { keyCode: 461 });
  assert.equal(document.activeElement, open);
  assert.deepEqual(posters(), pool.map(item => item.name));
  open.click();
  assert.equal(field("all").value, "");
  field("all").value = "Sea";
  field("minVotes").value = "100";
  field("genre").value = "Drama";
  field("maxMinutes").value = "110";
  host.querySelectorAll('[data-discover="stage"]').find(button => button.dataset.value === "Home release").click();
  filters("apply").click();
  assert.deepEqual(posters(), ["Sea Wind", "Sea Air"]);
  assert.ok(document.getElementById("featured").hidden);
  assert.equal(requests.length, 1);
  assert.deepEqual(writes, []);
  filters("edit").click();
  field("name").value = "Ocean night";
  filters("save").click();
  assert.equal(writes.length, 1);
  const [slot] = writes;
  assert.doesNotMatch(slot + saved.get(slot), /private|catalog.invalid|manifest|Sea Wind|Sea Air|fixture|synthetic/);
  try {
    await selectDiscoverCatalog(host.querySelectorAll(".catalog-switch .chip")[1].dataset.key);
    filters("edit").click();
    assert.doesNotMatch(host.textContent, /Ocean night/);
    await selectDiscoverCatalog(host.querySelectorAll(".catalog-switch .chip")[0].dataset.key);
    await setup(pool);
    filters("edit").click();
    assert.match(host.textContent, /Ocean night/);
    filters("saved-draw").click();
    assert.deepEqual(posters(), ["Sea Wind", "Sea Air"]);
    const pick = () => filters("choice").textContent;
    const previous = pick();
    assert.match(previous, /Sea Wind|Sea Air/);
    filters("draw").focus();
    key("Enter", { repeat: true });
    assert.equal(previous, pick());
    key("Enter");
    assert.notEqual(previous, pick());
    assert.equal(location.hash, "#/discover/movie");
    assert.deepEqual(writes, []);
    assert.equal(requests.length, 1);
    filters("edit").click();
    assert.equal(field("minVotes").value, "100");
    filters("cancel").click();
    const selected = pick();
    filters("details").click();
    assert.match(decodeURIComponent(location.hash), /#\/detail\/movie\/Sea (Air|Wind)$/);
    assert.ok(selected.includes(decodeURIComponent(location.hash).split("/").pop()));
    assert.equal(requests.length, 1);
    await setup(pool);
    filters("edit").click();
    filters("remove").click();
    assert.doesNotMatch(host.textContent, /Ocean night/);
    assert.equal(saved.has(slot), false);
  } finally { saved.delete(slot); }
});

test("filtering across Load more preserves real offsets, focus, hot drafts and a zero-match state until explicit clear", async () => {
  await setup(pool);
  assert.ok(filters("edit"));
  filters("edit").click();
  field("minVotes").value = "2e3";
  filters("apply").click();
  assert.match(filters("feedback").textContent, /vote/i);
  field("minVotes").value = "2500";
  filters("apply").click();
  assert.deepEqual(posters(), []);
  assert.match(filters("count").textContent, /0 of 4/);
  assert.equal(filters("draw").disabled, true);
  assert.equal(requests.length, 1);
  const later = Promise.withResolvers();
  globalThis.fetch = url => { requests.push(url); return later.promise; };
  const more = host.querySelector(".discover-more");
  more.focus();
  const pending = loadMoreDiscover(more);
  filters("edit").click();
  field("all").value = "unsaved";
  later.resolve(Response.json({ metas: [pool[0], newFilm("Tiny"), newFilm("Popular", 2500)] }));
  await pending;
  assert.equal(field("all").value, "unsaved");
  assert.deepEqual(posters(), ["Popular"]);
  assert.equal(requests.length, 2);
  assert.match(requests[1], /skip=4\.json$/);
  filters("cancel").click();
  filters("clear").click();
  assert.equal(posters().length, 6);
  assert.deepEqual(writes, []);
});

test("saved filters and picks retire on owner changes and do not widen hidden, restricted or ambiguous catalogues", async () => {
  const { hiddenRecommendations } = await import("./hiddenRecommendations.ts");
  await setup(pool.slice(0, 2));
  const recommendations = hiddenRecommendations();
  assert.ok(recommendations.read().hide(pool[0]));
  try {
    await setup(pool.slice(0, 2));
    assert.ok(filters("draw"));
    filters("draw").click();
    assert.match(filters("choice").textContent, /Sea Air/);
    const stale = filters("details");
    assert.ok(recommendations.read().hide(pool[1]));
    stale.click();
    assert.equal(location.hash, "#/discover/movie");
    assert.doesNotMatch(document.getElementById("discover-filters").textContent, /Sea Air/);
    await setup(pool);
    filters("edit").click();
    field("all").value = "Only me";
    field("name").value = "Private choice";
    const save = filters("save");
    saved.set("vortx.web.activeProfile.v1", "two");
    changed("vortx.web.activeProfile.v1");
    save.click();
    assert.equal(filters("edit"), null);
    assert.deepEqual(writes, []);
    saved.delete("vortx.web.activeProfile.v1");
    saved.set("vortx.web.hiddenRails.v1", JSON.stringify(["movie:recent:catalog"]));
    await setup(pool);
    assert.equal(filters("edit"), null);
    saved.delete("vortx.web.hiddenRails.v1");
    activeProfile().kids = true;
    await setup(pool);
    assert.equal(filters("draw"), null);
    assert.equal(requests.length, 1);
  } finally {
    saved.delete(recommendations.key);
    saved.delete("vortx.web.hiddenRails.v1");
  }
});

test("series status chips filter only stated metadata. TV Back and controller Back discard edits without a new request", async () => {
  initTvPlatform();
  const shows = ["Returning Series", "Ended", undefined].map((status, i) => ({
    ...film, type: "series", name: "Show " + i, id: "s" + i, status,
  }));
  await setup(shows, "series");
  assert.ok(filters("edit"));
  filters("edit").click();
  host.querySelector('[data-value="Returning"]').click();
  filters("apply").click();
  assert.deepEqual(posters(), ["Show 0"]);
  filters("edit").click();
  host.querySelector('[data-value="Ended"]').click();
  assert.equal(controllerNavigate("back"), true);
  assert.deepEqual(posters(), ["Show 0"]);
  filters("edit").click();
  assert.equal(key("Unidentified", { keyCode: 10009 }).defaultPrevented, true);
  assert.equal(document.activeElement, filters("edit"));
  assert.equal(location.hash, "#/discover/series");
  assert.equal(requests.length, 1);
});

test("active criteria retire before a withdrawn row can send another page or open an old preview", async () => {
  for (const attempt of [() => loadMoreDiscover(), () => triggers()[0].click()]) {
    await setup(pool);
    filters("edit").click();
    field("all").value = "Sea Wind";
    filters("apply-draw").click();
    const stale = filters("details");
    const legacy = "vortx.web.hiddenRails.v1";
    saved.set(legacy, JSON.stringify(["movie:recent:catalog"]));
    try {
      await attempt();
      assert.equal(requests.length, 1, "guard before another cursor read");
      assert.equal(modal(), null);
      assert.deepEqual(posters(), []);
      stale.click();
      assert.equal(location.hash, "#/discover/movie");
      assert.deepEqual(writes, []);
    } finally { saved.delete(legacy); }
  }
});

test("one admitted title has no reroll and a change of viewer cancels a page with an active draw", async () => {
  await setup(pool);
  filters("edit").click();
  field("any").value = "Sea Air, needle";
  filters("apply-draw").click();
  assert.equal(filters("draw").disabled, true);
  assert.equal(document.activeElement, filters("details"));
  const stale = filters("details");
  const late = Promise.withResolvers();
  let signal;
  globalThis.fetch = (_, options) => { signal = options.signal; return late.promise; };
  const reading = loadMoreDiscover();
  await settle();
  saved.set("vortx.web.activeProfile.v1", "two");
  changed("vortx.web.activeProfile.v1");
  late.resolve(Response.json({ metas: [newFilm("Needle")] }));
  await reading;
  assert.ok(signal.aborted);
  assert.equal(filters("edit"), null);
  assert.doesNotMatch(document.getElementById("discover-grid").textContent, /Sea Air|Needle/);
  stale.click();
  assert.equal(location.hash, "#/discover/movie");
  assert.deepEqual(writes, []);
});

test("damaged or stale saved sets cannot widen, overwrite, or disclose an earlier viewer's draw", async () => {
  await setup(pool);
  filters("edit").click();
  field("any").value = "Sea Air";
  field("name").value = "Danger <img>";
  filters("save").click();
  assert.equal(writes.length, 1);
  const [slot] = writes;
  const good = saved.get(slot);
  try {
    saved.set("vortx.web.activeProfile.v1", "two");
    changed("vortx.web.activeProfile.v1");
    await setup(pool);
    filters("edit").click();
    assert.doesNotMatch(host.textContent, /Danger/);
    saved.delete("vortx.web.activeProfile.v1");
    changed("vortx.web.activeProfile.v1");
    await setup(pool);
    filters("edit").click();
    assert.match(filters("saved").textContent, /Danger <img>/);
    assert.equal(filters("saved").querySelector("img"), null);
    const stale = filters("saved-draw");
    saved.set(slot, good.replace('"minVotes":""', '"minVotes":"unknown"'));
    stale.click();
    assert.equal(filters("choice"), null);
    assert.deepEqual(writes, []);
    await setup(pool);
    filters("edit").click();
    assert.equal(filters("saved-draw"), null);
    assert.equal(filters("save").disabled, true);
    assert.deepEqual(writes, []);
  } finally { saved.delete(slot); }
});

test("cached matches survive typing and rerolls. Applying a set changes only membership and never replaces poster elements", async () => {
  const titles = Array.from({ length: 120 }, (_, i) => newFilm((i % 3 === 0 ? "Read " : "Skip ") + i));
  await setup(titles);
  const before = host.querySelectorAll("#discover-grid a.poster");
  filters("edit").click();
  const query = field("all");
  for (const text of ["R", "Re", "Rea", "Read"]) {
    query.value = text;
    query.dispatchEvent(new FakeEvent("input", { bubbles: true }));
    assert.equal(host.querySelectorAll("#discover-grid a.poster").length, titles.length);
  }
  query.focus();
  key("Enter");
  const filtered = host.querySelectorAll("#discover-grid a.poster");
  assert.equal(filtered.length, 40);
  assert.ok(filtered.every((node, i) => node === before[i * 3]));
  for (let i = 0; i < 15; i++) filters("draw").click();
  filters("clear").click();
  assert.ok(host.querySelectorAll("#discover-grid a.poster").every((node, i) => node === before[i]));
  assert.equal(requests.length, 1);
  assert.deepEqual(writes, []);
});

test("remote and controller vertical keys reach every filter without stealing caret movement or composition", async () => {
  initTvPlatform();
  await setup(pool);
  filters("edit").click();
  const fields = host.querySelectorAll(".discover-fields input");
  assert.equal(fields.length, 10);
  for (let i = 0; i < fields.length; ++i) {
    assert.ok(document.activeElement === fields[i], String(i));
    assert.equal(key("ArrowRight").defaultPrevented, false);
    assert.equal(key("ArrowDown", { isComposing: true }).defaultPrevented, false);
    assert.ok(document.activeElement === fields[i]);
    if (i + 1 < fields.length) key("ArrowDown");
  }
  controllerNavigate("moveDown");
  assert.ok(document.activeElement === filters("stage"));
  controllerNavigate("moveUp");
  for (let i = fields.length - 1; i >= 0; --i) {
    assert.ok(document.activeElement === fields[i], String(i));
    if (i) controllerNavigate("moveUp");
  }
  field("name").focus();
  controllerNavigate("moveDown");
  assert.ok(document.activeElement === filters("save"));
  key("ArrowUp");
  assert.ok(document.activeElement === field("name"));
  key("Escape");
  assert.ok(document.activeElement === filters("edit"));
  assert.deepEqual(writes, []);
});

test("a channel date passing during an active draw cannot open the former stage", async t => {
  const at = Date.parse("2026-12-01T00:00:00Z");
  t.mock.timers.enable({ apis: ["Date", "setTimeout"], now: at - 10 });
  await setup([{ ...film, theatricalReleaseDate: "2026-12-01T00:00:00Z", releaseStage: "Announced" }]);
  filters("edit").click();
  host.querySelector('[data-value="Announced"]').click();
  filters("apply-draw").click();
  const stale = filters("details");
  assert.equal(posters().length, 1);
  t.mock.timers.tick(10);
  stale.click();
  assert.equal(location.hash, "#/discover/movie");
  assert.deepEqual(posters(), []);
  assert.equal(requests.length, 1);
  assert.deepEqual(writes, []);
});

test("an ambiguous catalog, a narrower explicit resource, a hidden folder and a maturity ceiling cannot contribute draws", async () => {
  const { catalogKey, openHomeViewer } = await import("./homeChoices.ts");
  const { blankLayout, folderID } = await import("./homeLayout.ts");
  const original = addon.manifest.resources;
  try {
    for (const types of [[], ["series"]]) {
      addon.manifest.resources = ["catalog", { name: "catalog", types }];
      await setup(pool);
      assert.equal(!!filters("draw"), false);
    }
  } finally { addon.manifest.resources = original; }
  addon.manifest.catalogs.push({ ...addon.manifest.catalogs[0] });
  try {
    await setup(pool);
    assert.equal(filters("draw"), null);
  } finally { addon.manifest.catalogs.pop(); }
  const slot = "vortx.web.catalog-layout.v1." + openHomeViewer().binding;
  const id = folderID(["catalog"]);
  const key = catalogKey({ addon, def: addon.manifest.catalogs[0] });
  try {
    saved.set(slot, JSON.stringify({ ...blankLayout(), hidden: [id], folders: [{ id, name: "Hidden", rows: [key] }] }));
    await setup(pool);
    assert.equal(filters("draw"), null);
    saved.delete(slot);
    saved.set(rosterKey, JSON.stringify([{ ...roster[0], maturityLimit: 15 }, roster[1]]));
    await setup(pool);
    assert.equal(filters("edit"), null);
    assert.deepEqual(writes, []);
  } finally { saved.delete(slot); }
});

test("Discover picks require a public source and every raw copy, including terminal pages and malformed aliases", async () => {
  const row = { ...newFilm("Harbour Watch"), id: "tt123456789" };
  const denied = [{ regionBlocked: true }, { available: false }, { adult: true }, { hiddenFromRecommendations: true },
    { private: true }, { links: [{ category: "Geo blocked", name: "yes" }] }, { behaviorHints: { isRestricted: true } }];
  for (const flags of denied) {
    await setup([{ ...row, ...flags }]);
    assert.deepEqual(posters(), [row.name]);
    assert.ok(filters("draw").disabled);
    assert.ok(!host.querySelector(".discover-facts"));
    filters("edit").click();
    field("all").value = "Harbour";
    filters("apply-draw").click();
    assert.deepEqual(posters(), []);
    assert.ok(!filters("choice").textContent);
    filters("clear").click();
    assert.deepEqual(posters(), [row.name]);
  }
  for (const flags of [{ hidden: true }, { name: null, restricted: true }, { isLive: true, id: "imdb:" + row.id },
    { certification: "18" }, { imdbVotes: 1 }, { runtime: "4h" }, { releaseStage: "Theatrical" }]) {
    const veto = { ...row, ...flags };
    for (const later of [false, true]) {
      await setup(later ? [row] : [row, veto]);
      filters("edit").click();
      field("minVotes").value = "100";
      filters("apply-draw").click();
      const held = filters("details");
      if (later) {
        assert.match(filters("choice").textContent, /Harbour/);
        globalThis.fetch = async url => { requests.push(url); return Response.json({ metas: [veto] }); };
        await loadMoreDiscover();
      }
      held.click();
      assert.equal(location.hash, "#/discover/movie");
      assert.deepEqual(posters(), [], JSON.stringify(flags));
      assert.ok(!filters("choice").textContent);
      assert.equal(requests.length, later ? 2 : 1);
      assert.deepEqual(writes, []);
    }
  }
});

test("a draw uses the first alias once, checks every hidden alias and never mixes a series into a movie group", async () => {
  const { hiddenRecommendations } = await import("./hiddenRecommendations.ts");
  const row = { ...pool[0], id: "tmdb:movie:123456789" };
  const alias = { ...row, id: "tmdb:123456789" };
  const show = { ...row, type: "series", restricted: true };
  await setup([row, alias, show]);
  assert.equal(posters().length, 3);
  filters("edit").click();
  field("genre").value = "Drama";
  filters("apply-draw").click();
  assert.deepEqual(posters(), [row.name]);
  assert.ok(filters("draw").disabled);
  filters("clear").click();
  const hidden = hiddenRecommendations();
  assert.ok(hidden.read().hide({ ...row, id: "imdb:tt123456789" }));
  try {
    await setup([row]);
    filters("draw").click();
    const old = filters("details");
    globalThis.fetch = async () => Response.json({ metas: [{ ...alias, videos: [], behaviorHints: { defaultVideoId: "tt123456789" } }] });
    await loadMoreDiscover();
    old.click();
    assert.equal(location.hash, "#/discover/movie");
    assert.ok(!filters("choice").textContent);
    assert.ok(filters("draw").disabled);
    assert.equal(posters().length, 2, "ordinary posters keep both routes");
  } finally { saved.delete(hidden.key); }
});

test("a long public catalog still admits solo filters and a late veto closes its filtered preview", async () => {
  const row = { ...pool[0], id: "tt234567890" };
  const publicTitle = { ...pool[1], id: "tt234567891" };
  await setup(Array.from({ length: 1024 }, () => row));
  filters("edit").click();
  field("all").value = "Sea";
  filters("apply").click();
  globalThis.fetch = async () => Response.json({ metas: [publicTitle] });
  await loadMoreDiscover();
  assert.deepEqual(posters(), [row.name, publicTitle.name]);
  open();
  const held = details();
  globalThis.fetch = async () => Response.json({ metas: [{ ...row, id: "imdb:" + row.id, regionBlocked: true }] });
  await loadMoreDiscover();
  assert.ok(!modal());
  held.click();
  assert.equal(location.hash, "#/discover/movie");
  assert.deepEqual(posters(), [publicTitle.name]);
  filters("draw").click();
  assert.ok(filters("choice").textContent.includes(publicTitle.name));
  assert.deepEqual(writes, []);
});

test("a late veto closes the preview of a withdrawn filtered title, even when no fresh cards arrive", async () => {
  await setup(pool);
  filters("edit").click();
  field("all").value = "Sea Wind";
  filters("apply").click();
  open();
  const held = details();
  globalThis.fetch = async () => Response.json({ metas: [{ ...pool[0], hidden: true }] });
  await loadMoreDiscover();
  assert.ok(!modal());
  held.click();
  assert.equal(location.hash, "#/discover/movie");
  assert.deepEqual(posters(), []);
});

test("repeated titles must agree on every release milestone beyond the first upcoming transition", async t => {
  const first = Date.parse("2027-01-01T00:00:00Z");
  t.mock.timers.enable({ apis: ["Date", "setTimeout"], now: first - 1000 });
  const premiere = { ...film, id: "tt234567892", name: "Bay", theatricalReleaseDate: "2027-01-01T00:00:00Z",
    digitalReleaseDate: "2027-01-01T00:00:02Z" };
  const conflict = { ...premiere, digitalReleaseDate: "2027-01-01T00:00:04Z" };
  const consistent = { ...premiere, id: "tt234567893", name: "Harbour" };
  const alias = { ...consistent, digitalReleaseDate: undefined, digital_release_date: "2027-01-01T01:00:02+01:00" };
  const late = { ...premiere, id: "tt234567894", name: "Coast" };
  await setup([premiere, conflict, consistent, alias, late]);
  filters("edit").click();
  host.querySelectorAll('[data-discover="stage"]').find(button => button.dataset.value === "Home release").click();
  filters("apply-draw").click();
  assert.deepEqual(posters(), []);
  globalThis.fetch = async () => Response.json({ metas: [{ ...conflict, id: "imdb:" + late.id, name: late.name }] });
  await loadMoreDiscover();
  t.mock.timers.tick(3500);
  assert.deepEqual(posters(), ["Harbour"]);
  filters("draw").click();
  assert.ok(filters("choice").textContent.includes("Harbour"));
  assert.ok(filters("draw").disabled);
  assert.deepEqual(writes, []);
});

test("offline shortcuts keep the draft editable, show optional reasons, save distinct tastes and handle TV Back", async () => {
  initTvPlatform();
  const row = { ...pool[0], id: "tt1000001", genres: ["Comedy", "Family"], runtime: "84 min" };
  await setup([row, { ...row, name: "Dark", genres: ["Crime"], id: "tt1000002" }]);
  try {
    filters("edit").click();
    field("shortcut").value = "something funny under 90 minutes";
    filters("interpret").click();
    assert.equal(field("maxMinutes").value, "89");
    assert.equal(host.querySelector('[data-mood="Upbeat"]').getAttribute("aria-pressed"), "true");
    assert.deepEqual(posters(), [row.name, "Dark"]);
    assert.equal(requests.length, 1);
    assert.deepEqual(writes, []);
    field("likes").value = "Comedy";
    field("dislikes").value = "Crime";
    field("name").value = "Bright";
    filters("save").click();
    assert.deepEqual(posters(), [row.name]);
    filters("why").click();
    assert.match(host.querySelector("#discover-grid .discover-reason").textContent, /comedy|84 min/i);
    filters("edit").click();
    field("shortcut").value = "this is unsupported";
    filters("interpret").click();
    assert.match(filters("feedback").textContent, /try|shortcut/i);
    assert.equal(field("likes").value, "comedy");
    field("name").value = "Second";
    field("likes").value = "Drama";
    filters("save").click();
    filters("edit").click();
    assert.equal(host.querySelectorAll('[data-discover="saved-apply"]').length, 2);
    host.querySelectorAll('[data-discover="saved-apply"]')[1].click();
    assert.deepEqual(posters(), [row.name]);
    filters("edit").click();
    field("likes").focus();
    key("Unidentified", { keyCode: 10009 });
    assert.ok(document.activeElement === filters("edit"));
    assert.equal(requests.length, 1);
  } finally { for (const slot of writes) saved.delete(slot); }
});

function publicDiscovery(t) {
  const original = addon.transportUrl;
  addon.transportUrl = "https://catalog.invalid/manifest.json";
  t.after(() => { addon.transportUrl = original; });
}

test("Share preview is explicit, contains only current public IMDb title IDs, and retires before copy on a veto", async t => {
  publicDiscovery(t);
  const row = { ...pool[0], id: "tt1000003" };
  const copied = [];
  navigator.clipboard = { writeText: async text => copied.push(text) };
  await setup([row, ...["tt0000000", "tt1000004:1:2", "private:token", "tt12", "tt1000005", "tt1000006"].map((id, i) =>
    ({ ...row, id, hidden: i === 4, adult: i === 5 }))]);
  filters("edit").click();
  field("genre").value = "Drama";
  filters("apply").click();
  assert.deepEqual(copied, []);
  filters("share").click();
  assert.ok(modal());
  assert.equal(modal().querySelector("[data-share-ids]").textContent, "movie tt1000003");
  assert.deepEqual(copied, []);
  modal().querySelector("[data-share-copy]").click();
  assert.deepEqual(copied, ["movie tt1000003"]);
  key("Unidentified", { keyCode: 461 });
  assert.ok(document.activeElement === filters("share"));
  filters("share").click();
  const stale = modal().querySelector("[data-share-copy]");
  globalThis.fetch = async () => Response.json({ metas: [{ ...row, hidden: true }] });
  await loadMoreDiscover();
  stale.click();
  assert.equal(modal(), null);
  assert.deepEqual(copied, ["movie tt1000003"]);
  assert.deepEqual(writes, []);
});

test("legacy Discover sets remain editable and Home saves validate names without leaking provider data", async t => {
  publicDiscovery(t);
  await setup(pool);
  filters("edit").click();
  field("genre").value = "Drama";
  field("name").value = "Before";
  filters("save").click();
  const [slot] = writes;
  try {
    const doc = JSON.parse(saved.get(slot));
    for (const key of ["mood", "anime", "anthology", "likes", "dislikes", "keywordIn", "keywordOut"]) delete doc.rows[0].filters[key];
    saved.set(slot, JSON.stringify(doc));
    await setup(pool);
    filters("edit").click();
    filters("saved-apply").click();
    filters("edit").click();
    assert.equal(field("genre").value, "Drama");
    for (const name of ["https://redacted.invalid/key", "a".repeat(49), "token=masked"]) {
      field("name").value = name;
      filters("shelf").click();
      assert.deepEqual(writes, []);
    }
    field("name").value = "Light picks";
    filters("shelf").click();
    assert.equal(writes.length, 1);
    assert.doesNotMatch(saved.get(slot), /catalog.invalid|transport|tt123|Sea Wind|private|synthetic/);
    filters("edit").click();
    field("name").value = "LIGHT PICKS";
    filters("shelf").click();
    assert.equal(writes.length, 1);
    assert.equal(requests.length, 1);
  } finally { saved.delete(slot); }
});

test("TV can reach new fields, the saved shelf action and reversible numeric shortcut chips without moving the caret", async t => {
  publicDiscovery(t);
  initTvPlatform();
  await setup(pool);
  filters("edit").click();
  assert.ok(document.activeElement === field("all"));
  controllerNavigate("moveUp");
  assert.ok(document.activeElement === field("dislikes"));
  controllerNavigate("moveUp");
  assert.ok(document.activeElement === field("likes"));
  assert.equal(controllerNavigate("moveLeft"), false);
  field("shortcut").focus();
  field("shortcut").value = "anthologies from 2020";
  key("Enter");
  assert.equal(field("minYear").value, "2020");
  assert.equal(field("maxYear").value, "2020");
  const year = host.querySelector('[data-shortcut-clear="year"]');
  assert.ok(year && year.textContent.includes("2020"));
  year.focus(); key("Enter");
  assert.equal(field("minYear").value, "");
  assert.equal(field("maxYear").value, "");
  assert.ok(document.activeElement === filters("interpret"));
  field("name").focus();
  controllerNavigate("moveDown");
  controllerNavigate("moveDown");
  assert.ok(document.activeElement === filters("shelf"));
  controllerNavigate("moveUp");
  assert.ok(document.activeElement === filters("save"));
  controllerNavigate("back");
  assert.deepEqual(writes, []);
});

test("a conflicting shortcut never silently drops the first constraint", async () => {
  await setup(pool);
  filters("edit").click();
  field("maxMinutes").value = "90";
  for (const phrase of ["tense and upbeat", "anime without anime", "under 50 minutes and under 70 minutes", "from 2020 from 2021"]) {
    field("shortcut").value = phrase;
    filters("interpret").click();
    assert.match(filters("feedback").textContent, /haven’t changed/);
    assert.equal(field("maxMinutes").value, "90");
  }
});

test("configured private catalogs keep ordinary filters but cannot save Home shelves, use Library or export IDs", async t => {
  const original = addon.transportUrl;
  t.after(() => { addon.transportUrl = original; });
  for (const path of ["manifest.json?token=synthetic", "opaque/manifest.json", "stremio/secret/manifest.json", "a/../manifest.json"]) {
    addon.transportUrl = "https://catalog.invalid/" + path;
    await setup([{ ...pool[0], id: "tt1110001" }]);
    filters("edit").click();
    field("genre").value = "Drama";
    field("name").value = "Local";
    assert.ok(filters("shelf").hidden);
    assert.ok(filters("interests").hidden);
    filters("shelf").click();
    assert.deepEqual(writes, []);
    filters("apply").click();
    assert.deepEqual(posters(), ["Sea Wind"]);
    assert.ok(filters("share").hidden);
    filters("share").click();
    assert.equal(modal(), null);
  }
});

test("Library genres are a deliberate local draft from admitted saved cards of the same kind", async t => {
  publicDiscovery(t);
  const one = { ...pool[0], id: "tt2220001", genres: ["Comedy"] };
  const denied = { ...pool[1], id: "tt2220002", genres: ["Drama"], keywords: ["hentai"] };
  const other = { ...pool[2], id: "tt2220003", type: "series", genres: ["Adventure"] };
  await setup([one, denied, other]);
  for (const row of [one, denied, other]) assert.ok(store.toggleLibrary(row));
  try {
    writes.length = 0;
    filters("edit").click();
    assert.equal(field("likes").value, "");
    filters("interests").click();
    assert.equal(field("likes").value, "comedy");
    assert.equal(requests.length, 1);
    assert.deepEqual(writes, []);
  } finally { for (const row of [one, denied, other]) store.toggleLibrary(row); }
});

test("Share and shelves reject source restrictions and silent spoiler, explicit or upcoming evidence", async t => {
  publicDiscovery(t);
  const flags = [{ explicit: true }, { isSpoiler: true }, { behaviorHints: { isExplicit: true } },
    { links: [{ category: "spoiler", name: "yes" }] }, { links: [{ category: "keyword", name: "nsfw" }] },
    { keywords: ["Hentai"] }, { releaseStage: "Announced", upcoming: true }];
  await setup([{ ...pool[0], id: "tt3339999" }, ...flags.map((row, i) => ({ ...pool[0], ...row, id: "tt111000" + i }))]);
  filters("edit").click();
  field("genre").value = "Drama";
  filters("apply").click();
  filters("share").click();
  assert.equal(modal().querySelector("[data-share-ids]").textContent, "movie tt3339999");
  back().click();
  for (const restriction of flags.slice(0, 6)) {
    const def = addon.manifest.catalogs[0];
    Object.assign(def, restriction);
    try {
      await setup(pool);
      assert.ok(!filters("shelf") || filters("shelf").hidden, JSON.stringify(restriction));
    } finally { for (const key of Object.keys(restriction)) delete def[key]; }
  }
});

test("a local-network manifest is never a public share or shelf source", async t => {
  const original = addon.transportUrl;
  t.after(() => { addon.transportUrl = original; });
  for (const host of ["fixture.local", "fixture.lan", "sub.localhost", "example.home.arpa", "catalog.internal"]) {
    addon.transportUrl = "https://" + host + "/manifest.json";
    await setup(pool);
    assert.ok(!filters("shelf") || filters("shelf").hidden, host);
  }
});

test("a redirected or private page retires the share preview and Home action while ordinary paging survives", async t => {
  publicDiscovery(t);
  for (const policy of ["redirect", "header", "envelope"]) {
    const row = { ...pool[0], id: "tt1010101" };
    await setup([row]);
    filters("edit").click();
    field("genre").value = "Drama";
    filters("apply").click();
    filters("share").click();
    const held = modal().querySelector("[data-share-copy]");
    const next = Response.json({ metas: [{ ...row, id: "tt1010102" }], private: policy === "envelope" },
      { headers: policy === "header" ? { "Cache-Control": "private, max-age=30" } : {} });
    if (policy === "redirect") Object.defineProperty(next, "redirected", { value: true });
    globalThis.fetch = async () => next;
    await loadMoreDiscover();
    assert.equal(modal(), null);
    held.click();
    assert.ok(filters("share").hidden, policy);
    assert.ok(filters("shelf").hidden, policy);
    assert.equal(posters().length, 2);
    assert.deepEqual(writes, []);
  }
});

test("catalogue text stays inert and readable on posters, artwork and preview without rewriting the route", async () => {
  const item = { ...film, id: "opaque&amp;17", name: "Sky &amp;amp; Sea &#x1F31B;",
    description: "One&lt;br/&gt;Two &#x3c;img src=x&#x3e;", genres: ["Action &amp; Adventure"] };
  await setup([item]);
  const poster = host.querySelector("a.poster");
  assert.equal(poster.querySelector(".poster-name").textContent, "Sky & Sea 🌛");
  assert.equal(poster.querySelector("img").getAttribute("alt"), "Sky & Sea 🌛");
  assert.equal(poster.getAttribute("title"), "Sky & Sea 🌛");
  assert.match(poster.getAttribute("href"), /opaque%26amp%3B17/);
  assert.equal(triggers()[0].getAttribute("aria-label"), "Preview Sky & Sea 🌛");
  const trigger = open();
  try {
    assert.equal(modal().querySelector("h2").textContent, "Sky & Sea 🌛");
    assert.match(modal().textContent, /One\nTwo <img src=x>/);
    assert.match(modal().textContent, /Action & Adventure/);
    assert.equal(modal().querySelector("img"), null);
    assert.equal(requests.length, 1);
  } finally { key("Escape"); }
  assert.equal(document.activeElement, trigger);
  assert.deepEqual(writes, []);
});

test("preview horizontal remote steps follow the layout direction while Tab and Back retain their order", async () => {
  await setup();
  const trigger = open();
  const style = globalThis.getComputedStyle;
  globalThis.getComputedStyle = () => ({ visibility: "visible", direction: "rtl" });
  try {
    key("ArrowLeft");
    assert.equal(document.activeElement === details(), true);
    key("ArrowRight");
    assert.equal(document.activeElement === back(), true);
    key("Tab");
    assert.equal(document.activeElement === details(), true);
  } finally {
    globalThis.getComputedStyle = style;
    key("GoBack");
  }
  assert.equal(document.activeElement === trigger, true);
});

test("display labels in Discover choices preserve the original result", async () => {
  const row = { ...pool[0], name: "Sea &amp; Sky" };
  await setup([row]);
  filters("edit").click();
  field("all").value = "Sea";
  filters("apply-draw").click();
  assert.match(filters("choice").textContent, /Sea & Sky/);
  assert.equal(row.name, "Sea &amp; Sky");
  assert.deepEqual(writes, []);
});

test("catalogue index jumps to exact Unicode groups on the real grid and cancels drafts with TV Back", async () => {
  initTvPlatform();
  const titles = Array.from({ length: 350 }, (_, i) => ({ id: "local:" + i, type: "movie", name: "Alpha " + i }));
  const rows = [...titles, { ...film, name: "Étoile" }, { ...film, id: "local:8/42", name: "東京" }];
  await setup(rows);
  const last = host.querySelectorAll("#discover-grid a.poster").at(-1);
  browse("open").click();
  assert.equal(document.activeElement, browse("title"));
  assert.equal(key("ArrowRight").defaultPrevented, false);
  assert.equal(key("ArrowDown", { isComposing: true }).defaultPrevented, false);
  key("ArrowDown");
  assert.equal(document.activeElement, browse("person"));
  browse("person").value = "draft";
  key("Unidentified", { keyCode: 10009 });
  assert.equal(document.activeElement, browse("open"));
  browse("open").click();
  assert.equal(browse("person").value, "");
  browse("initial", "東").focus();
  key("Enter", { repeat: true });
  assert.equal(posters().length, rows.length);
  key("Enter");
  assert.equal(document.activeElement, last);
  assert.deepEqual(posters(), ["東京"]);
  assert.equal(last.getAttribute("href"), "#/detail/movie/local%3A8%2F42");
  assert.equal(controllerNavigate("back"), true);
  assert.equal(posters().length, rows.length);
  assert.equal(document.activeElement, browse("open"));
  assert.equal(location.hash, "#/discover/movie");
  assert.equal(requests.length, 1);
  assert.deepEqual(writes, []);
});

test("selecting credited roles only admits returned, visible pages in this catalogue, with exact offsets and poster routes", async () => {
  const first = { ...film, name: "Shared", id: "tt401", cast: [{ name: "Áda Green" }], watched: false };
  const director = { ...first, id: "tt402", cast: undefined, director: ["Ada Green"] };
  const hidden = { ...first, id: "tt403", hidden: true };
  await setup([first, director, hidden, { ...first, type: "series" },
    { ...first, id: "tt405", cast: undefined, detailCredits: { cast: [{ name: "Ada Green" }] } }]);
  browse("open").click();
  browse("title").value = "share";
  browse("person").value = "ada";
  browse("role", "Cast").click();
  browse("played", "Unwatched").click();
  browse("genre", "Drama").click();
  browse("apply").click();
  const hrefs = () => host.querySelectorAll("#discover-grid a.poster").map(card => card.getAttribute("href"));
  assert.deepEqual(hrefs(), ["#/detail/movie/tt401"]);
  assert.equal(requests.length, 1);
  globalThis.fetch = async url => {
    requests.push(String(url));
    return Response.json({ metas: [first, { ...first, id: "tt406" }, { ...director, id: "tt407" }] });
  };
  const more = host.querySelector(".discover-more");
  more.focus();
  await loadMoreDiscover(more);
  assert.match(requests[1], /skip=5\.json$/);
  assert.deepEqual(hrefs(), ["#/detail/movie/tt401", "#/detail/movie/tt406"]);
  assert.equal(document.activeElement.getAttribute("href"), "#/detail/movie/tt406");
  browse("open").click();
  browse("role", "Director").click();
  browse("person").focus();
  key("Enter");
  assert.deepEqual(hrefs(), ["#/detail/movie/tt402", "#/detail/movie/tt407"]);
  globalThis.fetch = async () => Response.json({ metas: [{ ...director, director: ["Other"] }] });
  await loadMoreDiscover();
  assert.deepEqual(hrefs(), ["#/detail/movie/tt407"]);
  assert.deepEqual(writes, []);
});

test("unknown and recent metadata work on a personal catalogue without picking, importing or widening the next profile", async t => {
  t.mock.timers.enable({ apis: ["Date", "setTimeout"], now: Date.UTC(2026, 6, 30, 23, 59, 59) });
  const def = addon.manifest.catalogs[0];
  def.name = "My Library";
  try {
    await setup([{ ...film, id: "1", name: "Recent", releaseInfo: "2026", addedAt: "2026-07-01", watched: false },
      { ...film, name: "Sparse", id: "2", progress: 0 }, { ...film, id: "3", name: "Release", released: "2026-07-02", played: true }]);
    assert.equal(filters("draw"), null);
    assert.equal(filters("save"), null);
    browse("open").click();
    browse("played", "Unwatched").click();
    browse("added", "Recent").click();
    browse("released", "Unknown").click();
    browse("apply").click();
    assert.deepEqual(posters(), ["Recent"]);
    t.mock.timers.tick(1000);
    assert.deepEqual(posters(), []);
    browse("clear").click();
    browse("open").click();
    browse("played", "Unknown").click();
    browse("apply").click();
    assert.deepEqual(posters(), ["Sparse"]);
    const stale = browse("open");
    saved.set("vortx.web.activeProfile.v1", "two");
    changed("vortx.web.activeProfile.v1");
    stale.click();
    assert.equal(browse("open"), undefined);
    assert.deepEqual(posters(), []);
    assert.equal(requests.length, 1);
    assert.deepEqual(writes, []);
  } finally { delete def.name; }
});

test("Back keeps a selected poster with its local query only on a fresh, admitted matching route", async () => {
  await setup(pool);
  browse("open").click();
  browse("title").value = "sea";
  browse("apply").click();
  const anchor = host.querySelectorAll("#discover-grid a.poster")[1];
  anchor.click();
  location.hash = anchor.getAttribute("href");
  window.dispatchEvent(new FakeEvent("hashchange"));
  await setup(pool.toReversed());
  assert.deepEqual(posters(), ["Sea Rain", "Sea Air", "Sea Wind"]);
  assert.equal(document.activeElement.getAttribute("title"), "Sea Air");
  document.activeElement.click();
  location.hash = document.activeElement.getAttribute("href");
  window.dispatchEvent(new FakeEvent("hashchange"));
  saved.set("vortx.web.activeProfile.v1", "two");
  changed("vortx.web.activeProfile.v1");
  await setup(pool);
  assert.equal(posters().length, 4);
  browse("open").click();
  assert.equal(browse("title").value, "");
  assert.deepEqual(writes, []);
});

test("duplicate catalogue labels identify the source without exposing its URL, and a switched page cannot leak stale results", async () => {
  const providers = ["North", "South"].map(name => ({
    transportUrl: "https://" + name.toLowerCase() + ".invalid/private/manifest.json",
    manifest: { ...addon.manifest, name, catalogs: [{ ...addon.manifest.catalogs[0], name: "Films" }] },
  }));
  saved.set("vortx.web.addons.v1", JSON.stringify(providers.map(row => row.transportUrl)));
  location.hash = "#/discover/movie";
  globalThis.fetch = async () => Response.json({ metas: pool });
  renderDiscoverShell(host, providers, "movie");
  await loadDiscover(providers, "movie");
  const chips = host.querySelectorAll(".catalog-switch .chip");
  assert.match(chips[0].textContent, /North/);
  assert.match(chips[1].textContent, /South/);
  assert.doesNotMatch(host.querySelector(".catalog-switch").innerHTML, /private|invalid/);
  browse("open").click();
  browse("title").value = "wind";
  browse("apply").click();
  const pending = Promise.withResolvers();
  let signal;
  globalThis.fetch = async (_, options) => { signal = options.signal; return pending.promise; };
  const load = loadMoreDiscover();
  await settle();
  globalThis.fetch = async () => Response.json({ metas: [{ ...film, name: "Another" }] });
  await selectDiscoverCatalog(chips[1].dataset.key);
  pending.resolve(Response.json({ metas: [{ ...film, name: "Old wind" }] }));
  await load;
  assert.ok(signal.aborted);
  assert.deepEqual(posters(), ["Another"]);
  browse("open").click();
  assert.equal(browse("title").value, "");
});

test("the browse panel keeps private and ambiguous classifications and retired profile grants out", async () => {
  const def = addon.manifest.catalogs[0];
  for (const change of [{ id: "adult" }, { id: "xxx" }, { id: "x".repeat(300) }, { name: "My Library", restricted: true }]) {
    const old = { ...def };
    Object.assign(def, change);
    try {
      await setup(pool);
      assert.equal(!!browse("open"), false);
    } finally {
      for (const key of Object.keys(change)) delete def[key];
      Object.assign(def, old);
    }
  }
  addon.manifest.catalogs.push({ ...def });
  try {
    await setup(pool);
    assert.equal(browse("open"), undefined);
  } finally { addon.manifest.catalogs.pop(); }
  activeProfile().kids = true;
  await setup(pool);
  assert.equal(browse("open"), undefined);
  delete activeProfile().kids;
  await setup(pool);
  browse("open").click();
  const previous = browse("apply");
  browse("person").value = "private draft";
  saved.set(rosterKey, JSON.stringify([{ ...roster[0], maturityCeiling: 0 }, roster[1]]));
  previous.click();
  assert.equal(browse("open"), undefined);
  assert.deepEqual(posters(), []);
  assert.deepEqual(writes, []);
});

test("a later-page return is viewer-driven, retains the original exact title and handles a shorter catalogue", async () => {
  const follow = async () => {
    await setup([pool[0]]);
    browse("open").click();
    browse("title").value = "sea";
    browse("apply").click();
    globalThis.fetch = async () => Response.json({ metas: pool.slice(1) });
    await loadMoreDiscover();
    const anchor = host.querySelectorAll("#discover-grid a.poster")[2];
    anchor.click();
    location.hash = anchor.getAttribute("href");
    window.dispatchEvent(new FakeEvent("hashchange"));
    await setup([pool[0]]);
    assert.equal(requests.length, 1);
    assert.match(filters("feedback").textContent, /Load more/);
  };
  await follow();
  globalThis.fetch = async () => Response.json({ metas: pool.slice(1) });
  const more = host.querySelector(".discover-more");
  more.focus();
  await loadMoreDiscover(more);
  assert.equal(document.activeElement.getAttribute("title"), "Sea Rain");
  await follow();
  globalThis.fetch = async () => Response.json({ metas: [] });
  await loadMoreDiscover();
  assert.equal(host.querySelector(".discover-more"), null);
  assert.doesNotMatch(filters("feedback").textContent, /Load more/);
  assert.deepEqual(writes, []);
});

test("clearing a series search reconnects artwork for previously filtered pages, with paged initial and genre controls", async () => {
  const { getSettings } = await import("./settings.ts");
  const old = getSettings().lightweightBrowsing;
  const observed = new Set();
  const original = globalThis.IntersectionObserver;
  globalThis.IntersectionObserver = class {
    observe(image) { observed.add(image); }
    disconnect() {}
  };
  const savedTimeout = window.clearTimeout;
  window.clearTimeout = () => {};
  try {
    getSettings().lightweightBrowsing = true;
    const shows = Array.from("ABCDEFGHIJKLMNOPQRSTUVWXYZ", (letter, i) =>
      ({ ...film, type: "series", id: "s" + i, name: letter + " Show", genres: ["Genre " + letter] }));
    await setup(shows, "series");
    browse("open").click();
    const page = browse("genres-page");
    page.click();
    assert.equal(document.activeElement.dataset.option, "Genre Y");
    browse("genre", "Genre Z").click();
    browse("initials-page").click();
    browse("initial", "Z").click();
    assert.deepEqual(posters(), ["Z Show"]);
    globalThis.fetch = async () => Response.json({ metas: [{ ...shows[0], id: "other", name: "Other" }] });
    await loadMoreDiscover();
    assert.deepEqual(posters(), ["Z Show"]);
    browse("clear").click();
    const images = host.querySelectorAll("#discover-grid img");
    assert.equal(images.length, shows.length + 1);
    assert.ok(images.every(image => observed.has(image)));
    assert.deepEqual(writes, []);
  } finally {
    const { disposeDiscover } = await import("../views/discover.ts");
    disposeDiscover();
    getSettings().lightweightBrowsing = old;
    globalThis.IntersectionObserver = original;
    window.clearTimeout = savedTimeout;
  }
});

test("a different viewer never inherits the last selected catalogue, including an unsafe duplicate source label", async () => {
  const sources = ["token=synthetic", "Other"].map((name, i) => ({
    transportUrl: "https://provider" + i + ".invalid/manifest.json",
    manifest: { ...addon.manifest, name, catalogs: [{ ...addon.manifest.catalogs[0], name: "Films" }] },
  }));
  location.hash = "#/discover/movie";
  saved.set("vortx.web.addons.v1", JSON.stringify(sources.map(row => row.transportUrl)));
  globalThis.fetch = async url => Response.json({ metas: [{ ...film, name: new URL(url).hostname }] });
  renderDiscoverShell(host, sources, "movie");
  await loadDiscover(sources, "movie");
  await selectDiscoverCatalog(host.querySelectorAll(".catalog-switch .chip")[1].dataset.key);
  assert.deepEqual(posters(), ["provider1.invalid"]);
  saved.set("vortx.web.activeProfile.v1", "two");
  changed("vortx.web.activeProfile.v1");
  renderDiscoverShell(host, sources, "movie");
  await loadDiscover(sources, "movie");
  assert.deepEqual(posters(), ["provider0.invalid"]);
  assert.doesNotMatch(host.querySelector(".catalog-switch").innerHTML, /token=|synthetic/);
});

test("Back never replays local browsing on a replacement grant with the same configured address and catalogue ID", async () => {
  await setup(pool);
  browse("open").click();
  browse("title").value = "sea";
  browse("apply").click();
  const poster = host.querySelector("#discover-grid a.poster");
  poster.click();
  location.hash = poster.getAttribute("href");
  window.dispatchEvent(new FakeEvent("hashchange"));
  const original = addon.manifest;
  try {
    addon.manifest = structuredClone(original);
    await setup(pool);
    assert.deepEqual(posters(), pool.map(item => item.name));
    assert.equal(browse("clear").hidden, true);
  } finally { addon.manifest = original; }
});

test("personal catalogue filters accept typed title and cast, without needing a public draw", async () => {
  const def = addon.manifest.catalogs[0];
  const original = def.name;
  def.name = "My Library";
  try {
    await setup([{ ...film, name: "&Eacute;toile", cast: ["Ren&eacute; Test"] }]);
    assert.equal(filters("draw"), null);
    browse("open").click();
    for (const [field, value] of [["title", "Etoile"], ["person", "Rene"]]) {
      const node = browse(field);
      node.value = value;
      node.dispatchEvent(new FakeEvent("input", { bubbles: true }));
    }
    browse("apply").click();
    assert.deepEqual(posters(), ["Étoile"]);
    assert.equal(host.querySelector("#discover-grid a.poster").getAttribute("href"), "#/detail/movie/tt123");
    assert.equal(requests.length, 1);
  } finally {
    if (original === undefined) delete def.name;
    else def.name = original;
  }
});

for (const [label, status, body] of [["empty", 200, { metas: [] }], ["failed", 403, {}], ["malformed", 200, {}]]) {
  test("a private header on a later " + label + " page withdraws the current share", async t => {
    publicDiscovery(t);
    const row = { ...pool[0], id: "tt1234567" };
    await setup([row, { ...row, id: "tt1234568", public: false }, { ...row, id: "tt1234569", withdrawn: true }]);
    browse("open").click();
    browse("title").value = "Sea";
    browse("apply").click();
    filters("share").click();
    assert.equal(modal().querySelector("[data-share-ids]").textContent, "movie tt1234567");
    globalThis.fetch = async () => Response.json(body, { status, headers: { "x-is-public": "false" } });
    await loadMoreDiscover();
    assert.ok(filters("share").hidden && filters("shelf").hidden);
  });
}
