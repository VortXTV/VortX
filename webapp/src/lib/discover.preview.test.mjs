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
globalThis.MutationObserver = class { observe() {} };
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
