import { beforeEach, afterEach, test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { registerHooks, stripTypeScriptTypes } from "node:module";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";
import { Storage, deferred, seedOwned, session, storageEvent } from "./auth-adoption.fixtures.mjs";

// Exercise the real router, Library, metadata, Detail and provider admission. Only the final
// playback boundary and unrelated media lookups are replaced, and every transport is synthetic.
const mocks = {
  "../lib/player": `export const play = async (url, title, options) => globalThis.plays.push({url, title, options}),
    currentPlayToken = () => 1, setSkipSegments = () => {}, close = () => {}, isPlayerOpen = () => false;`,
  "../lib/trailer": 'export const resolveBackendTrailer = async () => null, userTrailerLang = () => "en";',
  "../lib/skip": "export const fetchSkipSegments = async () => [];",
};
registerHooks({ resolve(specifier, context, next) {
  if (context.parentURL?.endsWith("/views/detail.ts") && mocks[specifier]) {
    return { url: "data:text/javascript," + encodeURIComponent(mocks[specifier]), shortCircuit: true };
  }
  return next(specifier, context);
} });
globalThis.HTMLElement = class extends EventTarget {};
globalThis.document = createFakeDom({ Base: HTMLElement }).document;
globalThis.window = Object.assign(new EventTarget(), { setTimeout, clearTimeout });
globalThis.matchMedia = () => ({ matches: false });
globalThis.location = { hash: "#/library", href: "https://example.invalid/", origin: "https://example.invalid" };
globalThis.history = { replaceState(_data, _unused, url) { location.hash = url; } };
const local = globalThis.localStorage = new Storage();
globalThis.sessionStorage = new Storage();
const rosterKey = "vortx.web.profiles.v1", active = "vortx.web.activeProfile.v1", installed = "vortx.web.addons.v1";
const owner = { id: "owner", name: "Owner" }, second = { id: "second", name: "Second" }, kid = { id: "child", name: "Child", kids: true };
local.setItem(rosterKey, JSON.stringify([owner, second, kid]));
local.setItem(active, owner.id);
const store = await import("./store.ts");
const profiles = await import("./profiles.ts");
const vault = await import("./vault.ts");
vault.startSessionAuthority();
const { disposeLibrary, renderLibrary } = await import("../views/library.ts");
const { openDetail, closeDetail, handleDetailClick } = await import("../views/detail.ts");
const { navigate, parseRoute, replaceRoute } = await import("./router.ts");
const { controllerNavigate } = await import("./tvnav.ts");
const list = [{ transportUrl: "https://fixture.invalid/manifest.json",
  manifest: { id: "fixture", name: "Fixture", resources: ["meta", "stream"] } }];
const series = id => ({ type: "series", id, name: "Series " + id });
const video = (id, episode, season = 1) => ({ id: id + ":" + season + ":" + episode, season, episode, title: "Spoiler " + episode });
const title = id => ({ ...series(id), videos: [video(id, 2), video(id, 1), video(id, 1, 0), { ...video(id, 3), released: "2999-01-01" }] });
const tick = () => new Promise(resolve => setImmediate(resolve));
let requests, answers, busy, main, detail, route;
const button = (op, index = 0) => main.querySelectorAll(`[data-mix="${op}"]`)[index];
function press(op, index = 0) {
  const node = button(op, index);
  assert.ok(node && !node.disabled, op + " is available");
  node.focus();
  node.click();
}
function name(value) {
  const input = main.querySelector("#mix-name");
  input.value = value;
  input.dispatchEvent(new FakeEvent("input", { bubbles: true }));
}
const mixesKey = () => [...local.values.keys()].find(k => k.startsWith("vortx.web.series-mixes."));
const mixes = () => JSON.parse(local.getItem(mixesKey()));
function create(label = "Comedy night") {
  press("new");
  name(label);
  press("add");
  press("add");
  press("save");
}
async function preview(op = "next") { press(op); await tick(); }
async function enter() {
  press("open");
  await route(parseRoute());
  window.dispatchEvent(new Event("hashchange"));
  await tick();
}
async function play() {
  const watch = detail.querySelector('[data-action="play-best"]');
  assert.ok(watch);
  await handleDetailClick(watch);
  await tick();
  return plays.at(-1);
}
async function library() {
  location.hash = "#/library";
  await route(parseRoute());
}
function app() {
  const source = readFileSync(new URL("../main.ts", import.meta.url), "utf8");
  const state = source.slice(source.indexOf("let addons: Addon[]"), source.indexOf("const APP_SHELL ="));
  const routes = source.slice(source.indexOf("async function renderRoute("), source.indexOf("/** Wire the search box:"));
  const noop = () => {};
  const deps = { disposeLogin: noop, disposeApprove: noop, disposeFeatured: noop, disposeLibrary, disposeSearch: noop, disposeDiscover: noop,
    disposeSettingsHistory: noop, isPlayerOpen: () => busy, nativePlaybackOwned: () => false, closePlayer: () => assert.fail("replaced existing playback"),
    markActiveNav: noop, pageTitle: noop, setDetailVisible: on => { detail.classList.toggle("active", on); if (!on) closeDetail(); },
    mainHost: () => main, el: id => document.getElementById(id), renderLibrary, openDetail, liveChannelLookup: noop,
    navigate, parseRoute, replaceRoute, list };
  return Function(...Object.keys(deps), stripTypeScriptTypes(state + routes) +
    "; addons = list; focusLookup = { take: () => undefined }; return renderRoute;")(...Object.values(deps));
}
beforeEach(async () => {
  local.fault = undefined;
  store.retirePosterSaves();
  local.values.clear();
  local.setItem(rosterKey, JSON.stringify([owner, second, kid]));
  local.setItem(active, owner.id);
  local.setItem(installed, JSON.stringify(list.map(item => item.transportUrl)));
  document.body.innerHTML = '<main id="main"></main><div id="detail-host"></div>';
  document.activeElement = document.body;
  main = document.getElementById("main");
  detail = document.getElementById("detail-host");
  busy = false;
  requests = [];
  answers = {};
  globalThis.plays = [];
  globalThis.fetch = async (url, init) => {
    const path = new URL(url).pathname;
    requests.push({ path, signal: init.signal });
    const id = path.split("/").at(-1).slice(0, -5);
    if (path.startsWith("/meta/")) return Response.json({ meta: await (answers[id] ?? title(id)) });
    if (path.startsWith("/stream/")) return Response.json({ streams: [{ url: "https://media.invalid/movie", name: "HD 1080p" }] });
    throw new Error("Unexpected transport");
  };
  for (const id of ["tt3", "tt2", "tt1"]) assert.equal(store.toggleLibrary(series(id)), true);
  route = app();
  await library();
});
afterEach(() => {
  window.dispatchEvent(new Event("hashchange"));
  closeDetail();
  document.documentElement.classList.remove("tv");
});

test("Library creates and edits a named rotation without a lookup, duplicate members or private metadata in storage", async () => {
  assert.match(main.textContent, /Series Mixes/);
  press("new");
  name('Weekend <img src="x">');
  press("add");
  assert.equal(button("save").disabled, true);
  press("add");
  press("mode");
  press("up", 1);
  press("save");
  assert.equal(main.querySelector("#series-mixes img"), null);
  const [mix] = mixes();
  assert.deepEqual(mix.shows.map(row => row.mode), ["ordered", "shuffle"]);
  assert.doesNotMatch(local.getItem(mixesKey()), /tt1|tt2|https|Series |episodeId|owner/);
  await library();
  press("edit");
  name("New rotation");
  press("remove");
  press("add", 1);
  press("save");
  assert.equal(mixes()[0].name, "New rotation");
  assert.equal(mixes()[0].shows.length, 2);
  assert.equal(mixes()[0].shows[0].mode, "shuffle");
  press("delete");
  press("cancel");
  assert.equal(mixes().length, 1);
  press("delete");
  press("confirm");
  assert.equal(mixesKey(), undefined);
  assert.deepEqual(requests, []);
  assert.equal(store.browserLibraryItems().length, 3);
});

test("TV redraw, open and a failed source leave the mix intact, a played source advances once, normal Next stays in series", async () => {
  document.documentElement.classList.add("tv");
  create();
  const raw = local.getItem(mixesKey());
  await preview();
  assert.deepEqual(requests.map(r => r.path), ["/meta/series/tt1.json"]);
  assert.match(main.textContent, /S1E1/);
  assert.doesNotMatch(main.textContent, /Spoiler/);
  assert.equal(document.activeElement, button("open"));
  await preview("redraw");
  assert.match(main.querySelector("#series-mixes").textContent, /Series tt2.*S1E1/s);
  assert.equal(local.getItem(mixesKey()), raw);
  await enter();
  assert.equal(location.hash, "#/watch/series/tt2?s=1&e=1");
  assert.ok(detail.querySelector("[data-mix-return]"));
  assert.equal(requests.at(-1).path, "/stream/series/tt2:1:1.json");
  assert.deepEqual(plays, []);
  const { url, options } = await play();
  assert.equal(options.item.resumeId, "tt2:1:1");
  assert.equal(typeof options.onNextEpisode, "function");
  options.onSourceOutcome(url, { kind: "failed", code: 3 });
  assert.equal(local.getItem(mixesKey()), raw);
  options.onSourceOutcome(url, { kind: "played" });
  assert.notEqual(local.getItem(mixesKey()), raw);
  const updated = local.getItem(mixesKey());
  options.onSourceOutcome(url, { kind: "played" });
  assert.equal(local.getItem(mixesKey()), updated);
  assert.equal(controllerNavigate("back"), true);
  assert.equal(location.hash, "#/library");
  await library();
  assert.equal(document.activeElement, button("next"), "Back restores focus to this mix");
  await preview();
  assert.equal(requests.at(-1).path, "/meta/series/tt1.json");
  await enter();
  const next = await play();
  next.options.onSourceOutcome(next.url, { kind: "played" });
  await library();
  await preview();
  assert.equal(requests.at(-1).path, "/meta/series/tt2.json");
  assert.match(main.textContent, /S1E2/);
  assert.deepEqual(store.continueWatching(), []);
});

test("Unwatched skips completed episodes and unavailable series. A changed episode never takes the original selection", async () => {
  store.recordProgress({ ...series("tt1"), resumeId: "tt1:1:1" }, 120, 120);
  press("new");
  name("Fresh");
  press("add"); press("add");
  press("mode"); press("mode");
  press("save");
  await preview();
  assert.match(main.textContent, /S1E2/);
  answers.tt1 = { ...series("tt1"), videos: [{ ...video("tt1", 2), id: "replacement" }] };
  await enter();
  assert.equal(requests.some(r => r.path.startsWith("/stream/")), false);
  assert.ok(detail.querySelector("[data-mix-return]"));
  await library();
  answers.tt1 = { ...series("tt1"), videos: [video("tt1", 1)] };
  await preview();
  assert.equal(requests.at(-1).path, "/meta/series/tt2.json");
  assert.match(main.textContent, /S1E1/);
  assert.equal(mixes()[0].after, undefined);
});

test("Back cancels an in-flight preview. A disabled provider, removing a save or a busy player prevents handoff", async () => {
  create();
  const wait = deferred();
  answers.tt1 = wait.promise;
  await preview();
  const first = requests[0];
  assert.ok(first);
  assert.equal(controllerNavigate("back"), true);
  assert.equal(first.signal.aborted, true);
  wait.resolve(title("tt1")); await tick();
  assert.equal(button("open"), undefined);
  await preview();
  busy = true;
  press("open");
  assert.equal(location.hash, "#/library");
  busy = false;
  await library();
  await preview();
  local.setItem(installed, "[]");
  press("open");
  assert.equal(location.hash, "#/library");
  local.setItem(installed, JSON.stringify(list.map(item => item.transportUrl)));
  await library();
  await preview();
  store.removeFromLibrary("tt1");
  assert.equal(button("open"), undefined);
  assert.equal(button("next").disabled, true);
  assert.equal(mixes()[0].after, undefined);
});

test("stale profile, stale browser saves, blocked accounts, damaged data and write failure never grant or overwrite a mix", async () => {
  const stale = button("new");
  assert.ok(stale);
  local.setItem(active, second.id);
  stale.click();
  assert.equal(main.querySelector("#mix-name"), null);
  local.setItem(active, owner.id);
  await library();
  local.fault = (op, key) => { if (op === "before-set" && key.includes("series-mixes")) throw new Error("quota"); };
  create();
  assert.equal(mixesKey(), undefined);
  assert.match(main.textContent, /could not save/i);
  local.fault = undefined;
  await library();
  create();
  const key = mixesKey();
  local.setItem(key, "not a file");
  await library();
  assert.equal(button("new"), undefined);
  assert.equal(local.getItem(key), "not a file");
  local.removeItem(key);
  store.retirePosterSaves();
  await library();
  assert.equal(button("new")?.disabled, true);
  local.setItem(active, kid.id);
  await library();
  assert.doesNotMatch(main.textContent, /Series Mixes/);
  local.setItem(active, owner.id);
  store.blockNativeAccountProjection("account.closed");
  await library();
  assert.doesNotMatch(main.textContent, /Series Mixes/);
  store.setNativeAccountProjection(null);
  assert.deepEqual(requests, []);
});

test("a plain watch link matching an unspent preview never inherits a mix", async () => {
  create();
  await preview();
  const key = mixesKey(), raw = local.getItem(key);
  location.hash = "#/watch/series/tt1?s=1&e=1";
  await route(parseRoute()); await tick();
  assert.equal(detail.querySelector("[data-mix-return]"), null);
  const { url, options } = await play();
  options.onSourceOutcome(url, { kind: "played" });
  assert.equal(local.getItem(key), raw);
});

test("playback starting between Open and the route change keeps the Library address and the original session", async () => {
  create();
  await preview();
  press("open");
  busy = true;
  await route(parseRoute());
  window.dispatchEvent(new Event("hashchange"));
  assert.equal(location.hash, "#/library");
  assert.ok(button("open"));
  assert.equal(requests.length, 1);
  assert.equal(mixes()[0].after, undefined);
});

test("metadata needs playback admission and revoking an installation cancels its in-flight read", async () => {
  create();
  let permitted = false;
  store.registerCwSyncPusher(null, () => () => permitted);
  try {
    await preview();
    assert.deepEqual(requests, []);
    assert.match(main.textContent, /unavailable/i);
    permitted = true;
    const wait = deferred();
    answers.tt1 = wait.promise;
    await preview();
    const first = requests[0];
    assert.ok(first);
    local.setItem(installed, "[]");
    window.dispatchEvent(Object.assign(new Event("storage"), { key: installed }));
    assert.ok(first.signal.aborted);
    wait.resolve(title("tt1")); await tick();
    assert.equal(button("open"), undefined);
    assert.equal(mixes()[0].after, undefined);
  } finally {
    store.registerCwSyncPusher(null);
  }
});

test("a cross-tab mix update cancels the old preview, refreshes the list and rejects stale gestures", async () => {
  create();
  await preview();
  const old = button("open"), key = mixesKey();
  local.setItem(key, local.getItem(key).replace("Comedy night", "Rainy days"));
  window.dispatchEvent(Object.assign(new Event("storage"), { key }));
  old.click();
  assert.equal(location.hash, "#/library");
  assert.match(main.textContent, /Rainy days/);
  assert.doesNotMatch(main.textContent, /Comedy night/);
  assert.ok(button("next"));
});

test("name collisions, a cancelled edit, lost focus and a failed progress write are visible without corrupting the original", async () => {
  create();
  const key = mixesKey(), original = local.getItem(key);
  press("new"); name("COMEDY NIGHT"); press("add"); press("add");
  assert.equal(button("save").disabled, true);
  button("cancel").dispatchEvent(keydown("Escape"));
  assert.equal(local.getItem(key), original);
  const wait = deferred();
  answers.tt1 = wait.promise;
  await preview();
  const sort = main.querySelector("select");
  sort.focus();
  wait.resolve(title("tt1")); await tick();
  assert.equal(document.activeElement, sort);
  await enter();
  const { url, options } = await play();
  local.fault = (op, k) => { if (op === "before-set" && k === key) throw new Error("quota"); };
  options.onSourceOutcome(url, { kind: "played" });
  local.fault = undefined;
  await library();
  assert.match(main.textContent, /could not save.*progress/i);
  assert.equal(local.getItem(key), original);
});

test("a returning guest can still play explicitly enrolled shows without promoting other retained browser saves", async () => {
  create();
  store.retirePosterSaves();
  await library();
  await preview();
  assert.equal(requests[0].path, "/meta/series/tt1.json");
  press("cancel");
  press("edit");
  assert.equal(button("add"), undefined);
  press("cancel");
  await preview();
  local.setItem(active, kid.id);
  window.dispatchEvent(Object.assign(new Event("storage"), { key: active }));
  assert.doesNotMatch(main.textContent, /Comedy night/);
  assert.equal(button("open"), undefined);
  assert.deepEqual(plays, []);
});

test("desktop checks the exact member and keeps the file prompt. Only this accepted native launch advances", async () => {
  const { primeTorrentServer } = await import("./desktop.ts");
  const { closeNative } = await import("./nativePlayer.ts");
  const hash = "a".repeat(40);
  const transport = globalThis.fetch;
  const origin = location.origin;
  const calls = [];
  const host = document.createElement("div");
  host.id = "player"; host.classList.add("hidden"); document.body.appendChild(host);
  location.origin = "https://web.vortx.tv";
  globalThis.__TAURI__ = { core: { invoke: async (command) => {
    calls.push(command);
    if (command === "server_base_url") return { base: "http://127.0.0.1:49152", contract: 1,
      methods: ["mpv_play", "mpv_stop", "mpv_seek_relative", "mpv_set_paused", "mpv_status"] };
    if (command === "mpv_play") return "1";
  } } };
  globalThis.fetch = async (url, init) => {
    if (url.endsWith("/create")) {
      calls.push("check");
      const response = Response.json({ infoHash: hash, files: [{ name: "Series.mkv", length: 1024 }] });
      Object.defineProperty(response, "url", { value: url });
      return response;
    }
    if (url.includes("/stream/")) return Response.json({ streams: [{ name: "Release 1080p", infoHash: hash, fileIdx: 0 }] });
    return transport(url, init);
  };
  try {
    assert.equal(await primeTorrentServer(), true);
    create();
    const key = mixesKey(), raw = local.getItem(key);
    await preview(); await enter();
    assert.deepEqual(calls, ["server_base_url"]);
    await play();
    assert.deepEqual(calls, ["server_base_url", "check"]);
    assert.equal(local.getItem(key), raw);
    const confirm = detail.querySelector('[data-action="confirm-torrent-file"]');
    assert.ok(confirm);
    await handleDetailClick(confirm); await tick();
    assert.ok(calls.includes("mpv_play"));
    assert.notEqual(local.getItem(key), raw);
    assert.deepEqual(plays, []);
  } finally {
    await closeNative();
    location.origin = origin;
    delete globalThis.__TAURI__;
    globalThis.fetch = transport;
    host.remove();
  }
});

test("a deleted secondary cannot recover the mix and a changed document cannot be clobbered by an old playback", async () => {
  local.setItem(active, second.id);
  for (const id of ["tt2", "tt1"]) store.toggleLibrary(series(id));
  await library(); create();
  const key = mixesKey();
  await preview(); await enter();
  const { options, url } = await play();
  const replacement = local.getItem(key).replace("Comedy night", "Another tab");
  local.setItem(key, replacement);
  options.onSourceOutcome(url, { kind: "played" });
  assert.equal(local.getItem(key), replacement);
  local.setItem(active, owner.id);
  profiles.deleteProfile(second.id);
  assert.equal(local.getItem(key), null);
});

test("selector validates full inventories, excludes live, duplicate, special, future and malformed rows, wraps and avoids repeats", async () => {
  const { pickMixEpisode } = await import("./seriesMix.ts");
  const target = title("tt1");
  target.videos.push(video("tt1", 4), video("tt1", 4), { ...video("tt1", 5), live: true },
    { ...video("tt1", 6), released: "2026-02-30" }, { ...video("tt1", 7), id: "tt999:1:7" });
  const pick = (mode, last, done = []) => pickMixEpisode(target, { mode, last }, () => new Set(done), () => 0);
  assert.equal(pick("ordered")?.episode, 1);
  assert.equal(pick("ordered", { season: 1, episode: 2 })?.episode, 1);
  assert.equal(pick("shuffle", { season: 1, episode: 1 })?.episode, 2);
  assert.equal(pick("unwatched", undefined, ["tt1:1:1"])?.episode, 2);
  assert.equal(pick("unwatched", undefined, ["tt1:1:1", "tt1:1:2"]), null);
  target.behaviorHints = { isLive: true };
  assert.equal(pick("ordered"), null);
});

test("native Watchlist and Library can form a mix, isolated on rebind, deleted slots cleared, no old account labels reused", async () => {
  seedOwned(session("member"));
  storageEvent();
  const scope = "account.member";
  const install = binding => {
    const profile = { ...owner, binding, look: {}, restricted: false };
    profiles.setNativeProfiles(scope, [profile]);
    store.setNativeAccountProjection({ scope, profiles: [profile], libraryByProfile: { owner: [series("tt1")] },
      watchlistByProfile: { owner: [series("tt2")] }, addonsByProfile: {}, addonOrderByProfile: {} });
  };
  install("first"); await library(); create("Native evenings");
  const key = mixesKey();
  assert.ok(key);
  install("replacement"); await library();
  assert.equal(local.getItem(key), null);
  assert.doesNotMatch(main.textContent, /Native evenings/);
  assert.deepEqual(requests, []);
  profiles.setNativeProfiles("", null);
  store.setNativeAccountProjection(null);
});

test("confirmed native aliases count as one series, completed episodes are skipped, and a later reset restores them", async () => {
  const fixture = JSON.parse(readFileSync(new URL("./fixtures/native-sync-carrier.json", import.meta.url), "utf8"));
  const doc = structuredClone(fixture.cases[0].document), native = doc.nativeSync;
  const { projectNativeSync } = await import("./nativeSyncProjection.ts");
  seedOwned(session(native.scope.slice(8)));
  storageEvent();
  const state = { watched_at: 1700000000, times_watched: 1 };
  native.watches[native.ownerProfileId] = {
    identityLinks: [["tt123", "tmdb:456"]],
    log: { "tt123:1:1": state },
    contexts: { "tt123:1:1": { metaId: "tt123", type: "series", name: "Show", updatedAt: 1700000000 } },
  };
  function project() {
    const view = projectNativeSync(doc), { id } = view.profiles.find(row => row.main);
    view.libraryByProfile[id] = [series("tmdb:456"), series("tt123"), series("tt2")];
    view.watchlistByProfile[id] = [];
    view.addonsByProfile[id] = [{ identity: "test", addon: list[0] }];
    view.addonOrderByProfile[id] = ["test"];
    profiles.setNativeProfiles(view.scope, view.profiles.map(row => ({
      ...row, look: {}, restricted: row.locked || row.pending || row.kids,
    })));
    store.setNativeAccountProjection(view);
  }
  try {
    project();
    await library();
    press("new");
    assert.equal(main.querySelectorAll('[data-mix="add"]').length, 2);
    name("Account picks"); press("add"); press("add");
    press("mode"); press("mode"); press("save");
    await preview();
    assert.match(main.textContent, /S1E2/);
    assert.equal(requests.at(-1).path, "/meta/series/tmdb:456.json");
    state.reset_at = 1710000000;
    project();
    await library();
    await preview();
    assert.match(main.textContent, /S1E1/);
  } finally {
    profiles.setNativeProfiles("", null);
    store.setNativeAccountProjection(null);
  }
});

test("a token refresh retains mixes but the saved slot is unreadable after an account reset", async () => {
  const account = await import("./account.ts");
  const original = session("member", 3);
  seedOwned(original);
  storageEvent();
  assert.equal(account.currentSession().dataKey[0], 3);
  for (const id of ["tt2", "tt1"]) {
    if (!store.inLibrary(id)) store.toggleLibrary(series(id));
  }
  await library();
  create("Private rotation");
  const key = mixesKey(), saved = local.getItem(key);
  assert.ok(saved);
  seedOwned({ ...original, token: "refresh" });
  storageEvent();
  await library();
  assert.match(main.querySelector("#series-mixes").textContent, /Private rotation/);
  seedOwned(session("member", 4));
  storageEvent();
  assert.equal(account.currentSession().dataKey[0], 4);
  // Model a cold launch where the old browser slot survived sign-out.
  local.setItem(key, saved);
  await library();
  assert.doesNotMatch(main.querySelector("#series-mixes").textContent, /Private rotation/);
});
