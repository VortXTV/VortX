import test, { afterEach } from "node:test";
import assert from "node:assert/strict";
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
globalThis.sessionStorage = { getItem: () => null };
const sessionKey = "vortx.session.v1";
const synthetic = JSON.stringify({ account: { id: "fixture" }, token: "synthetic", dataKey: btoa("x".repeat(32)) });
saved.set(sessionKey, synthetic);
const vault = await import("./vault.ts");
vault.startSessionAuthority();
const changed = key => window.dispatchEvent(new FakeEvent("storage", { key }));
const { renderDiscoverShell, loadDiscover, loadMoreDiscover, selectDiscoverCatalog } = await import("../views/discover.ts");
const { activeProfile, mergeSyncedProfiles, setNativeProfiles } = await import("./profiles.ts");
const store = await import("./store.ts");
const { controllerNavigate, initTvPlatform } = await import("./tvnav.ts");
const host = document.createElement("main");
host.id = "main";
document.body.appendChild(host);
const addon = { transportUrl: "https://catalog.invalid/private/manifest.json", manifest: {
  id: "catalog", name: "Catalog", resources: ["catalog"], catalogs: [
    { type: "movie", id: "recent" }, { type: "movie", id: "next" }, { type: "series", id: "shows" },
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
  await leaving;
});
