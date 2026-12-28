import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { setMaxListeners } from "node:events";
import { readFileSync } from "node:fs";
import { Storage, deferred, seedOwned, session } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

// Use the real Home rails, viewer storage, installed metadata/stream clients, ranking and Detail.
// Only the transports and final playback sink are synthetic.
registerHooks({ resolve(name, context, next) {
  if (name.endsWith(".css")) return { url: "data:text/javascript,export{}", shortCircuit: true };
  if (context.parentURL?.includes("/main.ts?")) {
    const stub = {
      "./lib/store": `export * from "${new URL("./store.ts", import.meta.url).href + new URL(context.parentURL).search}";
        export const loadInstalledAddons=async()=>globalThis.installed;`,
      "./lib/account": "export const ensureValidSession=async()=>{}, startAccountSync=()=>{}, subscribe=()=>{};",
      "./lib/episodeAlerts": "export const startEpisodeAlerts=()=>{};",
    }[name];
    if (stub) return { url: "data:text/javascript," + encodeURIComponent(stub), shortCircuit: true };
  }
  if (context.parentURL?.includes("/views/detail.ts?")) {
    const fixture = {
      "../lib/player": `export const play=async(url,title,options)=>globalThis.plays.push({url,title,options});
        export const currentPlayToken=()=>1, setSkipSegments=()=>{}, close=()=>{}, isPlayerOpen=()=>false;`,
      "../lib/nativePlayer": "export const playNative=async()=>{}, releaseNative=()=>{};",
      "../lib/trailer": 'export const resolveBackendTrailer=async()=>null, userTrailerLang=()=>"en";',
      "../lib/skip": "export const fetchSkipSegments=async()=>[];",
    }[name];
    if (fixture) return { url: "data:text/javascript," + encodeURIComponent(fixture), shortCircuit: true };
  }
  return next(name, context);
} });

const tick = () => new Promise(resolve => setImmediate(resolve));
const movie = { id: "tt71", type: "movie", name: "River" };
const series = { id: "tt72", type: "series", name: "Seaside", videos: [1, 2, 3].map(episode =>
  ({ id: "tt72:1:" + episode, episode, season: 1, title: "Episode " + episode })) };
const media = { name: "1080p WEB-DL", url: "https://media.invalid/film.mp4" };
let realm = 0;
async function setup(t, meta, resumeId = meta.type === "movie" ? meta.id : "tt72:1:2", split = false, native, localRows) {
  const query = "?auth-fixture=continue" + ++realm;
  globalThis.HTMLElement = class extends EventTarget {};
  globalThis.document = createFakeDom({ Base: HTMLElement }).document;
  document.body.innerHTML = '<main id="main"></main><div id="detail-host"></div>';
  document.documentElement.classList.toggle("tv", split);
  globalThis.location = { hash: "#/", origin: "https://shell.invalid", href: "https://shell.invalid/#/" };
  globalThis.window = Object.assign(new EventTarget(), { matchMedia: () => ({ matches: false }), setTimeout, clearTimeout });
  setMaxListeners(30, window);
  globalThis.sessionStorage = new Storage();
  const local = globalThis.localStorage = new Storage();
  local.setItem("vortx.web.profiles.v1", JSON.stringify([{ id: "owner", name: "Owner" }, { id: "other", name: "Other" }]));
  local.setItem("vortx.web.activeProfile.v1", "owner");
  const addons = [{ transportUrl: "https://fixture.invalid/manifest.json", manifest: {
    id: "demo", name: "Example", resources: ["meta", "stream"], types: ["movie", "series"] } }];
  local.setItem("vortx.web.addons.v1", JSON.stringify(addons.map(addon => addon.transportUrl)));
  const f = { meta, streams: [media], requests: [], visits: [], plays: globalThis.plays = [], local };
  globalThis.fetch = async url => {
    const { pathname } = new URL(url);
    f.requests.push(pathname);
    if (pathname.includes("/meta/")) return Response.json({ meta: await f.meta });
    if (pathname.includes("/stream/")) return Response.json({ streams: await f.streams });
    throw Error("Unexpected transport");
  };
  const vault = await import("./vault.ts" + query);
  if (native) seedOwned(session("test"));
  vault.startSessionAuthority();
  const board = await import("../views/board.ts" + query);
  const detail = await import("../views/detail.ts" + query);
  const store = await import("./store.ts" + query);
  const el = id => document.getElementById(id);
  const host = el("detail-host");
  if (native) {
    const { projectNativeSync, nativeAddonIdentity } = await import("./nativeSyncProjection.ts" + query);
    const { setNativeProfiles } = await import("./profiles.ts" + query);
    const { nativeSync } = JSON.parse(readFileSync(new URL("./fixtures/native-sync-carrier.json", import.meta.url))).websiteAddonGolden;
    const key = native.key ?? resumeId;
    nativeSync.watches.owner = {
      log: { [key]: { resume_at: 100, resume_ms: native.position, watched_at: 0, times_watched: 0, reset_at: 0, removed_at: 0 } },
      contexts: { [key]: { metaId: meta.id, videoId: resumeId, name: meta.name, type: meta.type,
        durationMs: native.duration ?? 0, updatedAt: 100 } },
    };
    const view = projectNativeSync({ nativeSync });
    const identity = nativeAddonIdentity(addons[0].transportUrl);
    view.addonsByProfile.owner = [{ addon: addons[0], identity }];
    view.addonOrderByProfile.owner = [identity];
    setNativeProfiles(view.scope, view.profiles.map(p => ({ ...p, look: {}, restricted: false })));
    store.setNativeAccountProjection(view);
  } else if (localRows) local.setItem("vortx.web.cw.v1", JSON.stringify(localRows));
  else store.recordProgress({ ...meta, resumeId }, 31.25, 120);
  const order = board.renderBoardShell(el("main"), addons);
  await board.loadBoard(addons, order, visit => {
    f.visits.push(visit);
    location.hash = f.card.getAttribute("href");
    void detail.openDetail(host, addons, meta.type, meta.id, undefined, undefined, undefined, undefined, visit);
  });
  if (split) {
    el("edit-catalogs")?.setAttribute("aria-expanded", "true");
    el("home-cw-split")?.click();
  }
  const card = el("home-viewing").querySelector("a.poster");
  assert.ok(card);
  t.after(() => { board.disposeFeatured(); detail.closeDetail(); });
  return Object.assign(f, { card, host, detail, store, addons, query, click: async init => {
    const event = new FakeEvent("click", { bubbles: true, button: 0, ...init });
    card.querySelector(".poster-name").dispatchEvent(event);
    await tick();
    return event;
  } });
}

test("one movie press starts the saved place through Watch and keeps a plain shareable Details link", async t => {
  const f = await setup(t, movie);
  assert.deepEqual(f.requests, []);
  assert.equal(f.card.getAttribute("href"), "#/detail/movie/tt71");
  await f.click();
  assert.equal(f.plays.length, 1);
  assert.deepEqual(f.requests, ["/meta/movie/tt71.json", "/stream/movie/tt71.json"]);
  const { url, options } = f.plays[0];
  assert.equal(url, media.url);
  assert.equal(options.startSeconds, 31.25);
  assert.equal(options.continuity.requiredStart, 31.25);
  assert.equal(options.continuity.automatic(), true);
  assert.equal(options.viewerSelectedSource, false);
  await f.detail.openDetail(f.host, f.addons, movie.type, movie.id);
  await tick();
  assert.equal(f.plays.length, 1, "refresh or copying a link cannot replay a press");
});

test("the resumed player keeps the viewer's recommendation controls and resolves focus on the live title", async t => {
  const f = await setup(t, movie);
  await f.click();
  const { browse, returnFocus } = f.plays[0].options;
  assert.ok(browse.recommendations?.read());
  const original = f.host.querySelector('[data-action="play-best"]');
  assert.ok(original);
  assert.equal(returnFocus(), original);
  f.host.innerHTML = '<button data-action="play-best">Resume</button>';
  assert.notEqual(returnFocus(), original);
  assert.equal(returnFocus(), f.host.querySelector("button"));
  location.hash = "#/library";
  assert.equal(returnFocus(), null);
});

test("resuming a movie keeps its optional end screen without waiting for recommendations", async t => {
  const guides = JSON.parse(readFileSync(new URL("./filmOrders.json", import.meta.url)));
  const first = guides[0].films.find(row => row.story === 1);
  const f = await setup(t, { ...movie, id: first.imdb, name: first.title });
  const { postPlaySetting } = await import("./postPlay.ts" + f.query);
  assert.equal(postPlaySetting("owner").toggle(), true);
  await f.click();
  assert.equal(f.plays.length, 1);
  const { browse } = f.plays[0].options;
  assert.equal(browse.current(), true);
  assert.ok(browse.postPlay().some(row => row.collection));
});

test("TV OK on a split series rail resolves the saved episode, never a season default", async t => {
  const f = await setup(t, series, undefined, true);
  assert.equal(f.card.closest("section").getAttribute("aria-labelledby"), "rail-cw-series");
  window.tizen = {};
  globalThis.MutationObserver = class { observe() {} };
  globalThis.requestAnimationFrame = () => 0;
  const { initTvPlatform } = await import("./tvnav.ts" + f.query);
  initTvPlatform();
  f.card.focus();
  const select = keydown("Enter");
  f.card.dispatchEvent(select);
  assert.equal(select.defaultPrevented, true);
  f.card.dispatchEvent(keydown("Enter", { repeat: true }));
  await tick();
  assert.equal(f.plays.length, 1);
  assert.equal(f.plays[0].options.item.resumeId, "tt72:1:2");
  assert.equal(f.plays[0].options.continuity.requiredStart, 31.25);
  assert.equal(f.plays[0].options.continuity.automatic(), true);
  assert.deepEqual(f.requests, ["/meta/series/tt72.json", "/stream/series/tt72:1:2.json"]);
});

test("TV rail refresh keeps focus on Details so OK cannot unexpectedly resume", async t => {
  const f = await setup(t, series, undefined, true);
  const details = f.card.closest(".card-wrap").querySelector(".card-details");
  details.focus();
  window.dispatchEvent(new Event("vortx:progress-removed"));
  assert.notEqual(document.activeElement, details);
  assert.equal(document.activeElement.classList.contains("card-details"), true);
  document.activeElement.click();
  assert.deepEqual(f.visits, []);
});

test("Details, modifiers, context menus and removal never consume a resume action", async t => {
  const f = await setup(t, movie);
  const details = f.card.closest(".card-wrap").querySelector(".card-details");
  assert.equal(details?.getAttribute("href"), f.card.getAttribute("href"));
  assert.match(f.card.getAttribute("aria-label"), /Resume.*River/);
  details.click();
  f.card.closest(".card-wrap").querySelector(".card-remove").click();
  await f.click({ ctrlKey: true });
  await f.click({ button: 1 });
  f.card.dispatchEvent(new FakeEvent("contextmenu", { bubbles: true }));
  assert.deepEqual(f.visits, []);
  assert.deepEqual(f.requests, []);
});

test("while the resolver is pending the viewer can cancel without exposing a second Play button", async t => {
  const f = await setup(t, series);
  const pending = deferred();
  f.streams = pending.promise;
  await f.click();
  assert.equal(f.requests.length, 2);
  assert.equal(f.host.querySelector('[data-action="play-best"]'), null);
  const cancel = f.host.querySelector('[data-cancel-resume]');
  assert.ok(cancel);
  cancel.click();
  pending.resolve([media]);
  await tick();
  assert.deepEqual(f.plays, []);
});

for (const change of ["progress", "profile", "route", "hidden", "removed source"]) {
  test("a delayed listing cannot start after changed " + change, async t => {
    const f = await setup(t, series);
    const pending = deferred();
    f.streams = pending.promise;
    await f.click();
    assert.equal(f.requests.length, 2);
    if (change === "progress") f.store.recordProgress({ ...series, resumeId: "tt72:1:1" }, 50, 120);
    if (change === "profile") f.local.setItem("vortx.web.activeProfile.v1", "other");
    if (change === "route") location.hash = "#/library";
    if (change === "hidden") document.hidden = true;
    if (change === "removed source") f.local.removeItem("vortx.web.addons.v1");
    pending.resolve([media]);
    await tick();
    assert.deepEqual(f.plays, []);
    if (change === "profile" || change === "removed source") {
      assert.equal(f.host.querySelector("[data-cancel-resume]"), null, "no dead pending control on a revoked listing");
    }
  });
}

test("a repainted position cannot retarget a stale poster", async t => {
  const f = await setup(t, series);
  f.store.recordProgress({ ...series, resumeId: "tt72:1:3" }, 10, 120);
  await f.click();
  assert.deepEqual(f.visits, []);
});

for (const [name, bad] of [
  ["missing", series.videos.filter(v => v.episode !== 2)],
  ["duplicate", [...series.videos, series.videos[1]]],
  ["scheduled", series.videos.map(v => ({ ...v, live: true }))],
  ["unaired", series.videos.map(v => ({ ...v, released: "2999-01-01" }))],
]) test(name + " episode stays on title choices without requesting another episode", async t => {
  const f = await setup(t, { ...series, videos: bad });
  await f.click();
  assert.deepEqual(f.requests, ["/meta/series/tt72.json"]);
  assert.deepEqual(f.plays, []);
  assert.match(f.host.textContent, /Seaside/);
});

test("a protected, wrong-episode, not-ready or archive listing falls back to the exact episode", async t => {
  const f = await setup(t, series);
  f.streams = [{ ...media, drm: true }, { ...media, name: "S01E03 1080p" },
    { ...media, behaviorHints: { notWebReady: true } }, { ...media, rarUrls: [] }, { ...media, nzbUrl: "https://example.invalid/a" }];
  await f.click();
  assert.equal(f.requests.at(-1), "/stream/series/tt72:1:2.json");
  assert.deepEqual(f.plays, []);
  assert.ok(f.host.querySelector('[data-action="close-episode"]'));
});

for (const [position, duration] of [[0, 0], [99000, 100000], [42500, 0]]) {
  test("accepted native offset " + position + " targets the same verified episode", async t => {
    const f = await setup(t, series, "tt72:1:2", true, { position, duration });
    await f.click();
    assert.equal(f.plays.length, 1);
    assert.equal(f.plays[0].options.item.resumeId, "tt72:1:2");
    assert.equal(f.plays[0].options.startSeconds, position / 1000);
    assert.equal(f.plays[0].options.continuity.requiredStart, position ? position / 1000 : undefined);
  });
}

test("a conflicting native watch context cannot attach the first episode's time to the second", async t => {
  const f = await setup(t, series, "tt72:1:2", true, { key: "tt72:1:1", position: 42120, duration: 600000 });
  await f.click();
  assert.deepEqual(f.requests, []);
  assert.equal(f.plays.length, 0);
});

test("a legacy finished episode advances only to an adjacent aired episode", async t => {
  const f = await setup(t, series, "tt72:1:2", true, null,
    [{ ...series, resumeId: "tt72:1:2", position: 119, duration: 120, updatedAt: 100 }]);
  await f.click();
  assert.equal(f.plays.length, 1);
  assert.equal(f.plays[0].options.item.resumeId, "tt72:1:3");
  assert.equal(f.plays[0].options.startSeconds, 0);
});

test("a completed finale never loops to its own first episode", async t => {
  const f = await setup(t, series, "tt72:1:3", true, null,
    [{ ...series, resumeId: "tt72:1:3", position: 119, duration: 120, updatedAt: 100 }]);
  await f.click();
  assert.deepEqual(f.requests, ["/meta/series/tt72.json"]);
  assert.equal(f.plays.length, 0);
});

test("desktop uses the same one-press direct link and never falls through to a raw torrent", async t => {
  globalThis.__TAURI__ = { core: { invoke: () => assert.fail("No native command expected") } };
  t.after(() => { delete globalThis.__TAURI__; });
  const f = await setup(t, movie);
  f.streams = [{ name: "2160p", infoHash: "1".repeat(40), fileIdx: 0 }, media];
  await f.click();
  assert.equal(f.plays.length, 1);
  assert.equal(f.plays[0].url, media.url);
  assert.equal(f.plays[0].options.startSeconds, 31.25);
});

for (const [reason, patch] of [
  ["expired", { url: "https://media.invalid/movie.mp4?expires=1" }],
  ["wrong season", { name: "Season 2 Episode 2 2160p" }],
  ["wrong season folder", { url: "https://media.invalid/Season%202/Episode%202.mp4" }],
  ["another episode in filename", { url: "https://media.invalid/stream?filename=Seaside.S01E03.mp4" }],
  ["another episode in a second filename", { url: "https://media.invalid/stream?file=S01E02.mp4&File=S01E03.mp4" }],
  ["another season in a path", { url: "https://media.invalid/stream?path=Season+2%2FEpisode+2.mp4" }],
  ["an archive name", { url: "https://media.invalid/stream?name=Seaside.7Z" }],
  ["a preview filename", { url: "https://media.invalid/stream?file=Sample%2Emp4" }],
  ["trailer", { url: "https://media.invalid/TRAILER.mp4" }],
  ["another episode range", { name: "1080p S01E02-E03" }],
  ["archive", { archive: {} }],
  ["torrent descriptor", { url: "https://media.invalid/movie.torrent" }],
]) test("reject a source with " + reason + " evidence even if it ranks first", async t => {
  const f = await setup(t, series);
  f.streams = [{ ...media, name: "2160p", ...patch }, { ...media, url: "https://media.invalid/s01e02.mp4" }];
  await f.click();
  assert.equal(f.plays.length, 1);
  assert.equal(f.plays[0].url, "https://media.invalid/s01e02.mp4");
});

test("file evidence stays separate from opaque provider metadata", async t => {
  const f = await setup(t, series);
  f.streams = [{ ...media, url: "https://media.invalid/stream?file=S01E02.mp4&opaque=S02E17.7z" }];
  await f.click();
  assert.equal(f.plays.length, 1);
  assert.equal(f.plays[0].url, f.streams[0].url);
});

test("a contradictory custom episode parent cannot be a direct resume", async t => {
  const episode = { id: "custom:123:1:2", season: 1, episode: 2 };
  const f = await setup(t, { ...series, id: "custom:555", videos: [episode] }, episode.id);
  await f.click();
  assert.equal(f.plays.length, 0);
});

test("a movie response containing an episodic inventory needs a choice", async t => {
  const f = await setup(t, { ...movie, videos: series.videos });
  await f.click();
  assert.equal(f.plays.length, 0);
});

test("resuming a verified opaque episode carries the clicked title's own position", async t => {
  const episode = { id: "cut-b", season: 1, episode: 2 };
  const meta = { ...series, videos: [episode] };
  const f = await setup(t, meta, episode.id);
  await f.click();
  assert.equal(f.plays.length, 1);
  assert.equal(f.plays[0].options.item.resumeId, episode.id);
  assert.equal(f.plays[0].options.startSeconds, 31.25);
});

test("same route reopened while a search is pending gets no earlier press", async t => {
  const f = await setup(t, series);
  const pending = deferred();
  f.streams = pending.promise;
  await f.click();
  f.streams = [media];
  await f.detail.openDetail(f.host, f.addons, series.type, series.id);
  pending.resolve([media]);
  await tick();
  assert.equal(f.plays.length, 0);
});

test("a fresh matching release cannot automatically fall back to an expired mirror", async t => {
  const f = await setup(t, series);
  const row = { name: "[RD+] 1080p WEB-DL", description: "English", infoHash: "a".repeat(40), fileIdx: 1,
    behaviorHints: { bingeGroup: "edition" } };
  const url = "https://media.invalid/s01e02.mp4";
  f.streams = [{ ...row, url }, { ...row, url: url + "?expires=1" }, { ...row, url: url + "?mirror=2" }];
  await f.click();
  assert.equal(f.plays.length, 1);
  assert.deepEqual(f.plays[0].options.fallbacks, [url, url + "?mirror=2"]);
});

test("the viewer's automatic quality protection still applies to a Home press", async t => {
  const f = await setup(t, movie);
  const { sourcePreferenceEditor } = await import("./sourcePreferences.ts" + f.query);
  sourcePreferenceEditor().toggle("guardAutoQuality");
  f.streams = [{ ...media, name: "480p" }];
  await f.click();
  assert.equal(f.plays.length, 0);
  assert.ok(f.host.querySelector('[data-action="toggle-sources"]'));
});

test("no automatic playback on a metered connection", async t => {
  const f = await setup(t, movie);
  Object.defineProperty(navigator, "connection", { value: { saveData: true }, configurable: true });
  t.after(() => { delete navigator.connection; });
  await f.click();
  assert.equal(f.plays.length, 0);
  assert.ok(f.host.querySelector('[data-action="play-best"]'));
});

test("a Cancel during metadata cannot send an episode request or accept a late reply", async t => {
  const f = await setup(t, series);
  const pending = deferred();
  f.meta = pending.promise;
  await f.click();
  f.host.querySelector("[data-cancel-resume]").click();
  pending.resolve(series);
  await tick();
  assert.equal(location.hash, "#/");
  assert.deepEqual(f.requests, ["/meta/series/tt72.json"]);
  assert.deepEqual(f.plays, []);
});

test("the shared shell handles TV select once, leaves Back available and never serializes playback authority", async t => {
  const f = await setup(t, series);
  globalThis.installed = f.addons;
  f.detail.closeDetail();
  document.body.innerHTML = '<div id="app"></div>';
  document.querySelector = selector => document.documentElement.querySelector(selector);
  document.querySelectorAll = selector => document.documentElement.querySelectorAll(selector);
  document.hasFocus = () => true;
  Object.assign(document.documentElement.style, { setProperty() {}, removeProperty() {} });
  window.webOS = {};
  window.setInterval = () => 1;
  window.clearInterval = () => {};
  globalThis.MutationObserver = class { observe() {} };
  globalThis.requestAnimationFrame = () => 0;
  location.pathname = "/";
  location.search = "?tv=1";
  const pushed = [];
  globalThis.history = { pushState(state, _, hash) { pushed.push({ state, hash }); location.hash = hash; } };
  await import("../main.ts" + f.query);
  await tick();
  const card = document.getElementById("home-viewing").querySelector("a.poster");
  card.focus();
  card.dispatchEvent(keydown("Enter"));
  assert.equal(pushed.length, 0, "a pending long press must not start the movie");
  card.dispatchEvent(keydown("Enter", { repeat: true }));
  card.dispatchEvent(new FakeEvent("keyup", { key: "Enter", bubbles: true }));
  await tick();
  assert.deepEqual(pushed, [{ state: null, hash: "#/detail/series/tt72" }]);
  assert.equal(f.plays.length, 1);
  assert.equal(f.plays[0].options.startSeconds, 31.25);
  window.dispatchEvent(new Event("hashchange"));
  await tick();
  assert.equal(f.plays.length, 1);
  location.hash = "#/";
  window.dispatchEvent(new Event("hashchange"));
  await tick();
  const second = document.getElementById("home-viewing").querySelector("a.poster");
  const pending = deferred();
  f.streams = pending.promise;
  second.focus();
  second.dispatchEvent(keydown("Enter"));
  second.dispatchEvent(new FakeEvent("keyup", { key: "Enter", bubbles: true }));
  await tick();
  assert.ok(document.activeElement.hasAttribute("data-cancel-resume"));
  document.activeElement.dispatchEvent(keydown("GoBack", { keyCode: 461 }));
  assert.equal(location.hash, "#/");
  window.dispatchEvent(new Event("hashchange"));
  pending.resolve([media]);
  await tick();
  assert.equal(f.plays.length, 1, "Back cancelled the pending press");
});

for (const change of ["position", "provider", "route", "profile"]) {
  test("a changed " + change + " before the initial seek retires the press", async t => {
    const f = await setup(t, series);
    await f.click();
    const guard = f.plays[0].options.continuity;
    assert.ok(guard.current() && guard.automatic());
    if (change === "position") f.store.recordProgress({ ...series, resumeId: "tt72:1:2" }, 42, 120);
    if (change === "provider") f.local.removeItem("vortx.web.addons.v1");
    if (change === "route") location.hash = "#/library";
    if (change === "profile") f.local.setItem("vortx.web.activeProfile.v1", "other");
    assert.equal(guard.current() && guard.automatic(), false);
  });
}

test("the first confirmed picture releases the progress check so the player's own updates remain valid", async t => {
  const f = await setup(t, series);
  await f.click();
  const guard = f.plays[0].options.continuity;
  guard.measured(1920, 1080);
  f.store.recordProgress({ ...series, resumeId: "tt72:1:2" }, 42, 120);
  assert.ok(guard.current() && guard.automatic());
});
