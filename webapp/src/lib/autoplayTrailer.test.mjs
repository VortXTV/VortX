import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { Storage, deferred } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent } from "./fixtures/fakeDom.mjs";

const movie = { id: "tt1234567", type: "movie", name: "Film" };
const prefs = { autoplayTrailers: true, trailerAutoplayAllowed: true, trailerAutoplaySound: false, trailerAutoplayOrder: "any",
  trailerAutoplayTeasersOnly: false, audioLang: "en", trailerLanguage: "", tmdbKey: "" };
const video = (id, date, name = "Trailer", type = "Trailer") =>
  ({ site: "YouTube", key: id.repeat(11), type, name, published_at: date, iso_639_1: "en" });
const first = video("a", "2025-03-09T17:00:00Z", "Official TEASER Trailer");
const last = video("z", "2025-03-09T20:00:00+01:00", "Final Trailer");
const teaser = video("b", "2025-03-09T18:00:00Z", "First look", "Teaser");
const flush = () => new Promise(resolve => setImmediate(resolve));

test("old and corrupt preferences never opt into audio or an unrecognised selection", async () => {
  globalThis.localStorage = new Storage();
  localStorage.setItem("vortx.web.settings.v1", "{}");
  const { getSettings, canonicalizeSettings } = await import("./settings.ts");
  const { hostSettingField } = await import("./nativeHostEdits.ts");
  const { mergeWebappSettingsIntoProfile } = await import("./syncSettings.ts");
  for (const key of ["trailerAutoplaySound", "trailerAutoplayOrder", "trailerAutoplayTeasersOnly"]) {
    assert.equal(getSettings()[key], prefs[key]);
    assert.equal(hostSettingField(key), null);
    for (const junk of [undefined, null, 1, "true", "Latest", {}]) {
      assert.equal(canonicalizeSettings({ ...getSettings(), [key]: junk })[key], prefs[key]);
    }
  }
  assert.doesNotMatch(JSON.stringify(mergeWebappSettingsIntoProfile({}, { ...getSettings(),
    trailerAutoplaySound: true, trailerAutoplayOrder: "latest", trailerAutoplayTeasersOnly: true })), /trailerAutoplay/);
});

test("oldest and latest compare real publication instants across languages, use language for ties and ignore invalid dates", async () => {
  const { selectAutoplayTrailer } = await import("./autoplayTrailer.ts");
  const choose = (rows, trailerAutoplayOrder, trailerAutoplayTeasersOnly = false) =>
    selectAutoplayTrailer(rows, { ...prefs, trailerAutoplayOrder, trailerAutoplayTeasersOnly }, "en");
  const rows = [video("x", "2019-02-31"), last, { ...first, key: "bad/id" }, first, teaser,
    { ...first, name: "Bande-annonce", key: "f".repeat(11), iso_639_1: "fr", published_at: "2021-01-01" },
    { ...last, site: "Vimeo", key: "r".repeat(11), published_at: "2030-01-01" }];
  assert.equal(choose(rows, "oldest"), "f".repeat(11));
  const sameTime = { ...last, key: "q".repeat(11), iso_639_1: "fr" };
  assert.equal(choose([sameTime, last], "latest"), last.key);
  assert.equal(choose(rows, "latest"), last.key);
  assert.equal(choose(rows, "latest", true), first.key);
  assert.equal(choose(rows, "oldest", true), first.key);
  const undated = [video("u"), video("j", "yesterday")];
  assert.equal(choose(undated, "latest"), undated[0].key);
  assert.equal(choose(undated, "oldest"), undated[0].key);
  assert.equal(choose([last, first], "any"), last.key);
});

test("restricted previews reject adverts, vertical clips, invalid ids and misleading names without relaxing the filter", async () => {
  const { selectAutoplayTrailer } = await import("./autoplayTrailer.ts");
  const imax = { ...first, name: "IMAX Official Teaser" };
  assert.equal(selectAutoplayTrailer([imax], { ...prefs, trailerAutoplayTeasersOnly: true }, "en"), imax.key);
  const named = { ...teaser, type: "Trailer", name: "Official_Teaser_2" };
  assert.equal(selectAutoplayTrailer([first, named], { ...prefs, trailerAutoplayOrder: "latest", trailerAutoplayTeasersOnly: true }, "en"), named.key);
  const portrait = { ...teaser, name: "Official Teaser" };
  const candidates = [null, 1, { ...first, key: "bad?payload" }, last, { ...first, name: "Teaserish" }, portrait, teaser,
    { ...first, name: "TeaserÉ" }, { ...first, name: "Vertical_Teaser_2" },
    { ...first, name: "Social_Teaser_9x16" }, { ...first, name: "Watch_IMAX_Teaser" },
    { ...first, type: "Featurette" }, ...["#Shorts", "9:16", "Promo", "Get tickets now", "Watch in IMAX",
      "Vertical teaser", "Tickets on sale", "TV spot", "TikTok", "Commercial", "Advert", "Social spot", "IMAX - Book now"].map(name => ({ ...first, name: "Teaser " + name }))];
  for (const trailerAutoplayOrder of ["any", "latest", "oldest"]) {
    assert.equal(selectAutoplayTrailer(candidates, { ...prefs, trailerAutoplayOrder, trailerAutoplayTeasersOnly: true }, "en"), null);
  }
});

test("Any uses the existing language resolver, filtered TV previews use a validated id and never leak the TMDB token", async () => {
  const { autoplayTrailerUrl } = await import("./autoplayTrailer.ts");
  const { backendTrailerUrl } = await import("./trailer.ts");
  const calls = [];
  globalThis.fetch = async (url, options) => {
    calls.push([new URL(url), options]);
    return Response.json(String(url).includes("/find/") ? { movie_results: [{ id: 7 }], tv_results: [{ id: 12 }] } :
      { results: [last, first, teaser] });
  };
  const signal = new AbortController().signal;
  assert.equal(await autoplayTrailerUrl(movie, prefs, signal), backendTrailerUrl(movie.id, movie.type, "en"));
  assert.equal(calls.length, 0);
  const filtered = { ...prefs, trailerAutoplayTeasersOnly: true, trailerAutoplayOrder: "latest", tmdbKey: "fixture" };
  const url = await autoplayTrailerUrl({ ...movie, type: "series" }, filtered, signal);
  assert.equal(url, "https://trailer.vortx.tv/yt/" + first.key);
  assert.deepEqual(calls.map(([url]) => url.pathname), ["/3/find/tt1234567", "/3/tv/12/videos"]);
  for (const [url, options] of calls) {
    assert.equal(url.origin, "https://api.themoviedb.org");
    assert.equal(url.href.includes("fixture"), false);
    assert.equal(new Headers(options.headers).get("Authorization"), "Bearer fixture");
    assert.equal(options.redirect, "error");
    assert.equal(options.credentials, "omit");
    assert.equal(options.signal, signal);
  }
  globalThis.fetch = async () => new Response(null, { status: 404 });
  assert.equal(await autoplayTrailerUrl(movie, filtered, signal), null);
  const streams = [{ ytId: last.key, title: "Final Trailer" }, { ytId: first.key, title: first.name }];
  const item = { ...movie, trailerStreams: streams };
  // A title from an add-on cannot establish that TMDB labelled the video as a Trailer.
  assert.equal(await autoplayTrailerUrl(item, filtered, signal), null);
  assert.equal(await autoplayTrailerUrl(item, { ...filtered, tmdbKey: "" }, signal), null);
  globalThis.fetch = async () => Response.json({ results: [{ ...teaser, name: first.name }] });
  assert.equal(await autoplayTrailerUrl({ ...item, id: "tmdb:7" }, filtered, signal), null);
  assert.equal(await autoplayTrailerUrl(item, { ...filtered, trailerAutoplayTeasersOnly: false, tmdbKey: "" }, signal),
    "https://trailer.vortx.tv/yt/" + last.key);
});

let realm = 0;
async function hero(t, config, play = async () => {}, readOnlyVolume = false) {
  const query = "?auth-fixture=preview" + ++realm;
  globalThis.localStorage = new Storage();
  globalThis.sessionStorage = new Storage();
  globalThis.window = new EventTarget();
  const starts = [], observers = [];
  globalThis.IntersectionObserver = class {
    constructor(run) { this.run = run; }
    observe(target) { observers.push(visible => this.run([{ target, isIntersecting: visible, intersectionRatio: Number(visible) }])); }
    disconnect() {}
  };
  const { document, FakeElement } = createFakeDom({ createElement(tag) {
    if (tag !== "video") return;
    const player = new FakeElement(tag);
    if (readOnlyVolume) Object.defineProperty(player, "volume", { get: () => 1, set: () => {} });
    return Object.assign(player, { volume: 1, currentTime: 0, readyState: 4, paused: true, pause() { this.paused = true; }, load() {},
      async play() { starts.push(this.muted); await play(this); this.paused = false; } });
  } });
  globalThis.document = document;
  document.documentElement.style = { setProperty() {}, removeProperty() {} };
  const timers = new Map(), intervals = new Map();
  let tick = 0;
  Object.assign(window, { matchMedia: () => ({ matches: false }), setTimeout(fn, ms) { timers.set(++tick, { fn, ms }); return tick; },
    clearTimeout(id) { timers.delete(id); },
    setInterval(fn, ms) { intervals.set(++tick, { fn, ms }); return tick; }, clearInterval(id) { intervals.delete(id); } });
  document.body.innerHTML = '<section id="featured"></section>';
  const settings = await import("./settings.ts" + query);
  settings.updateSettings(config);
  const board = await import("../views/board.ts" + query);
  t.after(() => board.disposeFeatured());
  const open = async (items = [movie]) => {
    board.mountFeatured(items);
    for (const notify of observers) notify(true);
    for (const [id, { fn, ms }] of [...timers]) if (ms < 5000) { timers.delete(id); fn(); }
    await flush();
  };
  const tickFor = duration => {
    for (const [id, { fn, ms }] of [...timers]) if (duration === ms) { timers.delete(id); fn(); }
    for (const { fn, ms } of [...intervals.values()]) if (duration === ms) fn();
  };
  const host = document.getElementById("featured");
  return { open, board, starts, settings, observers, host, tickFor, video: () => host.querySelector("video"),
    scheduled: duration => [...timers.values()].filter(job => job.ms === duration).map(job => job.fn) };
}

test("scrolling back to an interrupted hero can restart it once, but an ended trailer stays retired", async t => {
  const f = await hero(t, prefs);
  await f.open();
  const first = f.video();
  f.observers.at(-1)(false);
  await flush();
  assert.ok(first.paused);
  assert.equal(f.video(), null);
  f.observers.at(-1)(true);
  f.tickFor(500);
  await flush();
  const next = f.video();
  assert.ok(next && next !== first);
  next.dispatchEvent(new FakeEvent("ended"));
  window.dispatchEvent(new Event("focus"));
  f.tickFor(500);
  await flush();
  assert.equal(f.video(), null);
  assert.deepEqual(f.starts, [true, true]);
});

async function detailSurface(t, item, config = {}, streams = []) {
  const f = await hero(t, { ...prefs, ...config });
  const query = "?auth-fixture=preview" + realm;
  const original = { fetch: globalThis.fetch, HTMLElement: globalThis.HTMLElement, location: globalThis.location };
  globalThis.HTMLElement = f.host.constructor;
  globalThis.location = { hash: "#/detail/" + item.type + "/" + item.id, origin: "https://shell.invalid" };
  const host = document.body.appendChild(document.createElement("section"));
  host.id = "detail-host";
  host.classList.add("active");
  const addon = { transportUrl: "https://catalog.invalid/manifest.json",
    manifest: { id: "fixture", name: "Test", resources: ["meta", "stream"], types: [item.type] } };
  localStorage.setItem("vortx.web.profiles.v1", JSON.stringify([{ id: "one", name: "One", look: {} }]));
  localStorage.setItem("vortx.web.activeProfile.v1", "one");
  localStorage.setItem("vortx.web.addons.v1", JSON.stringify([addon.transportUrl]));
  const { startSessionAuthority } = await import("./vault.ts" + query);
  startSessionAuthority();
  const hook = registerHooks({ resolve(name, context, next) {
    if (name === "../lib/player" && context.parentURL?.endsWith("/views/detail.ts" + query)) {
      const source = `export const play = async (url,title,opts) => window.manual.push({url,title,opts}),
        currentPlayToken=()=>1, setSkipSegments=()=>{}, close=()=>{}, isPlayerOpen=()=>false;`;
      return { url: "data:text/javascript," + encodeURIComponent(source), shortCircuit: true };
    }
    return next(name, context);
  } });
  const detail = await import("../views/detail.ts" + query);
  hook.deregister();
  window.manual = [];
  t.after(() => { detail.closeDetail(); Object.assign(globalThis, original); });
  globalThis.fetch = async url => {
    if (new URL(url).pathname.includes("/meta/")) return Response.json({ meta: item });
    if (new URL(url).pathname.includes("/stream/")) return Response.json({ streams: await streams });
    if (new URL(url).hostname === "trailer.vortx.tv") return new Response(null, { status: 302 });
    throw Error("Unexpected transport");
  };
  return { ...f, host, detail, clip: () => host.querySelector(".detail-bg video"),
    async openDetail() {
      await detail.openDetail(host, [addon], item.type, item.id);
      await flush();
      f.observers.at(-1)?.(true);
      f.tickFor(500);
      await flush();
    } };
}

for (const type of ["movie", "series"]) {
  test("Details plays an idle " + type + " preview, then releases it to the manual trailer without progress", async t => {
    const f = await detailSurface(t, { ...movie, type });
    await f.openDetail();
    const clip = f.clip();
    assert.ok(clip && clip.muted);
    assert.equal(f.starts.length, 1);
    clip.currentTime = 5;
    f.tickFor(5000);
    // Only Home and Discover give the screen to a preview. Details keeps its source search readable.
    assert.equal(f.host.querySelector(".detail-bg").classList.contains("preview-idle"), false);
    assert.equal(f.host.classList.contains("detail-preview-idle"), false);
    assert.equal(clip.paused, false);
    const url = clip.src;
    await f.detail.handleDetailClick(f.host.querySelector('[data-action="play-trailer"]'));
    assert.ok(clip.paused);
    assert.equal(f.clip(), null);
    assert.deepEqual(window.manual, [{ url, title: movie.name + " · Trailer", opts: { trailer: true } }]);
  });
}

test("a late source reply updates Details without restarting the trailer and private mode retires its picture", async t => {
  const pending = deferred();
  const f = await detailSurface(t, movie, {}, pending.promise);
  await f.openDetail();
  const clip = f.clip();
  assert.ok(clip);
  clip.currentTime = 12;
  pending.resolve([{ name: "1080p", url: "https://media.invalid/film.mp4" }]);
  await flush();
  assert.ok(f.host.querySelector('[data-action="play-best"]'));
  assert.equal(f.clip(), clip);
  assert.equal(clip.currentTime, 12);
  assert.equal(clip.paused, false);
  await f.detail.handleDetailClick(f.host.querySelector('[data-action="private-playback"]'));
  assert.equal(f.clip(), null);
  assert.ok(clip.paused);
});

for (const mode of ["Save data", "autoplay off"]) {
  test(mode + " suppresses only the automatic Details preview", async t => {
    const f = await detailSurface(t, movie, { trailerAutoplayAllowed: mode !== "autoplay off" });
    if (mode === "Save data") localStorage.setItem("vortx.network-use.v1", "always");
    await f.openDetail();
    assert.equal(f.clip(), null);
    assert.deepEqual(f.starts, []);
    await f.detail.handleDetailClick(f.host.querySelector('[data-action="play-trailer"]'));
    assert.equal(window.manual.length, 1);
    assert.deepEqual(window.manual[0].opts, { trailer: true });
  });
}

test("a clean browser starts muted and permits sound only on the advancing idle picture", async t => {
  const f = await hero(t, {});
  assert.equal(f.settings.getSettings().onlineSkipSuggestions, false);
  assert.equal(f.settings.getSettings().trailerAutoplayAllowed, true);
  assert.equal(f.settings.getSettings().trailerAutoplaySound, true);
  await f.open();
  assert.deepEqual(f.starts, [true]);
  const clip = f.video();
  clip.currentTime = 5;
  f.tickFor(5000);
  assert.equal(clip.muted, false);
  document.dispatchEvent(new FakeEvent("pointermove"));
  assert.equal(clip.muted, true);
  f.settings.updateSettings({ trailerAutoplaySound: false });
  f.settings.applySettingsSnapshot({ trailerAutoplaySound: true });
  assert.equal(f.settings.getSettings().trailerAutoplaySound, false);
});

test("idle sound never derives from a damaged or pre-preview settings record", async () => {
  globalThis.window = new EventTarget();
  for (const raw of ["", "bad", "null", "{}", "[]", '{"autoplayTrailers":true}', '{"trailerAutoplayAllowed":"true","trailerAutoplaySound":1}']) {
    globalThis.window = new EventTarget();
    globalThis.localStorage = new Storage();
    localStorage.setItem("vortx.web.settings.v1", raw);
    const { getSettings } = await import("./settings.ts?auth-fixture=damaged" + ++realm);
    assert.equal(getSettings("permissions").trailerAutoplayAllowed, false);
    assert.equal(getSettings("permissions").trailerAutoplaySound, false);
  }
  globalThis.localStorage = new Storage();
  const { getSettings } = await import("./settings.ts?auth-fixture=denied" + ++realm);
  assert.equal(getSettings().trailerAutoplaySound, true);
  localStorage.fault = () => { throw new Error("Storage unavailable"); };
  assert.equal(getSettings("permissions").trailerAutoplayAllowed, false);
  assert.equal(getSettings("permissions").trailerAutoplaySound, false);
});

test("disabled browser or account autoplay create no media and make no preview requests", async t => {
  const f = await hero(t, { trailerAutoplayAllowed: false });
  const calls = [];
  globalThis.fetch = async url => { calls.push(url); return Response.json({}); };
  await f.open();
  assert.equal(f.video(), null);
  f.settings.updateSettings({ ...prefs, autoplayTrailers: false, trailerAutoplaySound: true });
  await f.open();
  assert.equal(f.video(), null);
  assert.deepEqual(calls, []);
});

test("a single featured title starts muted and stops when hidden", async t => {
  const f = await hero(t, prefs);
  await f.open();
  assert.deepEqual(f.starts, [true]);
  assert.match(f.video().src, /\/yt\/lang\/tt1234567/);
  const playing = f.video();
  document.hidden = true;
  document.dispatchEvent(new FakeEvent("visibilitychange"));
  assert.equal(playing.paused, true);
  assert.equal(f.video(), null);
});

test("each preview starts muted, never forces a denied unmute and honours a stored mute", async t => {
  const f = await hero(t, { ...prefs, trailerAutoplaySound: true }, player => {
    Object.defineProperty(player, "muted", { get: () => true, set(value) {
      if (!value) throw new DOMException("blocked", "NotAllowedError");
    } });
  });
  await f.open();
  f.video().currentTime = 5;
  f.tickFor(5000);
  assert.deepEqual(f.starts, [true]);
  assert.equal(f.video().muted, true);
  assert.equal(f.settings.getSettings().trailerAutoplaySound, true);
  localStorage.setItem("vortx.web.player.volume.v2", JSON.stringify({ muted: true, volume: 0.8 }));
  await f.open();
  assert.deepEqual(f.starts, [true, true]);
  f.settings.updateSettings({ autoplayTrailers: false });
  assert.equal(f.video(), null);
});

test("leaving the featured surface aborts an outstanding lookup and late results cannot play", async t => {
  const f = await hero(t, { ...prefs, trailerAutoplayOrder: "oldest", tmdbKey: "fixture" });
  const pending = deferred();
  let signal;
  globalThis.fetch = async (_, options) => { signal = options.signal; return pending.promise; };
  await f.open();
  f.board.disposeFeatured();
  assert.equal(signal?.aborted, true);
  pending.resolve(Response.json({ tv_results: [], movie_results: [{ id: 8 }] }));
  await flush();
  assert.deepEqual(f.starts, []);
});

test("a device that ignores a low volume starts the preview muted", async t => {
  const f = await hero(t, { ...prefs, trailerAutoplaySound: true }, undefined, true);
  const key = "vortx.web.player.volume.v2";
  const saved = JSON.stringify({ volume: 0.2, muted: false });
  localStorage.setItem(key, saved);
  await f.open();
  assert.deepEqual(f.starts, [true]);
  assert.equal(localStorage.getItem(key), saved);
});

test("muting a playing preview leaves the full player's saved volume alone", async t => {
  const f = await hero(t, { ...prefs, trailerAutoplaySound: true });
  const key = "vortx.web.player.volume.v2";
  localStorage.setItem(key, JSON.stringify({ volume: 0.2, muted: false }));
  await f.open();
  assert.deepEqual(f.starts, [true]);
  assert.equal(f.video().volume, 0.2);
  f.video().currentTime = 5; f.tickFor(5000);
  assert.equal(f.video().muted, false);
  document.getElementById("featured").querySelector("[data-mute-previews]").click();
  assert.equal(f.video().muted, true);
  assert.equal(f.settings.getSettings().trailerAutoplaySound, false);
  assert.deepEqual(JSON.parse(localStorage.getItem(key)), { volume: 0.2, muted: false });
  await f.open();
  assert.deepEqual(f.starts, [true, true]);
});

test("offscreen, reduced-motion and protected surfaces cannot keep playing previews", async t => {
  const f = await hero(t, prefs);
  await f.open();
  assert.equal(f.starts.length, 1);
  f.observers.at(-1)(false);
  assert.equal(f.video(), null);
  f.settings.updateSettings({ performance: "reduced" });
  await f.open();
  assert.equal(f.starts.length, 1);
  f.settings.updateSettings({ performance: "full" });
  f.board.mountFeatured([movie], () => true, () => false);
  assert.equal(f.observers.length, 1);
  assert.equal(f.video(), null);
});

test("other-tab sound withdrawal mutes a playing preview and autoplay withdrawal stops it", async t => {
  const f = await hero(t, { ...prefs, trailerAutoplaySound: true });
  await f.open();
  const clip = f.video();
  assert.equal(clip.muted, true);
  clip.currentTime = 5; f.tickFor(5000);
  assert.equal(clip.muted, false);
  const key = "vortx.web.settings.v1";
  function revoke(field) {
    const newValue = JSON.stringify({ ...JSON.parse(localStorage.getItem(key)), [field]: false });
    localStorage.setItem(key, newValue);
    window.dispatchEvent(Object.assign(new Event("storage"), { storageArea: localStorage, key, newValue }));
  }
  revoke("trailerAutoplaySound");
  assert.equal(clip.muted, true);
  assert.equal(f.video(), clip);
  revoke("trailerAutoplayAllowed");
  assert.equal(clip.paused, true);
  assert.equal(f.video(), null);
  await f.open();
  assert.deepEqual(f.starts, [true]);
});

test("an autoplay withdrawal before storage delivery stops a pending lookup before its second request", async t => {
  const f = await hero(t, { ...prefs, trailerAutoplayOrder: "oldest", tmdbKey: "fixture" });
  const pending = deferred();
  const calls = [];
  globalThis.fetch = async (url, options) => {
    calls.push(options.signal);
    return calls.length === 1 ? pending.promise : Response.json({ results: [first] });
  };
  await f.open();
  assert.equal(calls.length, 1);
  localStorage.removeItem("vortx.web.settings.v1");
  pending.resolve(Response.json({ movie_results: [{ id: 8 }] }));
  await flush();
  assert.equal(calls.length, 1);
  assert.equal(calls[0].aborted, true);
  assert.deepEqual(f.starts, []);
  assert.equal(f.video(), null);
});

test("an audible preview follows another tab's lower volume and mute without raising sound or writing back", async t => {
  const f = await hero(t, { ...prefs, trailerAutoplaySound: true });
  const key = "vortx.web.player.volume.v2";
  localStorage.setItem(key, JSON.stringify({ volume: 0.8, muted: false }));
  await f.open();
  const clip = f.video();
  const muteButton = () => document.getElementById("featured").querySelector("[data-mute-previews]");
  assert.equal(clip.muted, true);
  clip.currentTime = 5; f.tickFor(5000);
  assert.equal(clip.muted, false);
  assert.equal(clip.volume, 0.8);
  assert.ok(muteButton());
  function change(volume, muted) {
    const newValue = JSON.stringify({ volume, muted });
    localStorage.setItem(key, newValue);
    const writes = localStorage.writes.length;
    window.dispatchEvent(Object.assign(new Event("storage"), { storageArea: localStorage, key, newValue }));
    assert.equal(localStorage.writes.length, writes);
    assert.equal(localStorage.getItem(key), newValue);
    assert.equal(f.settings.getSettings().trailerAutoplaySound, true);
    assert.equal(f.video(), clip);
  }
  change(0.25, false);
  assert.equal(clip.volume, 0.25);
  assert.equal(clip.muted, false);
  change(0.9, false);
  assert.equal(clip.volume, 0.25);
  change(0.9, true);
  assert.equal(clip.muted, true);
  assert.equal(muteButton(), null);
  change(1, false);
  assert.equal(clip.muted, true);
  assert.equal(clip.volume, 0.25);
  assert.deepEqual(f.starts, [true]);
});

test("a queued zero volume or cleared browser storage silences the current preview", async t => {
  const f = await hero(t, { ...prefs, trailerAutoplaySound: true });
  const key = "vortx.web.player.volume.v2";
  await f.open();
  const clip = f.video();
  // A newer saved value must not cancel an earlier, still queued mute.
  localStorage.setItem(key, JSON.stringify({ volume: 0.6, muted: false }));
  window.dispatchEvent(Object.assign(new Event("storage"), {
    storageArea: localStorage, key, newValue: JSON.stringify({ volume: 0, muted: false }),
  }));
  assert.equal(clip.muted, true);
  await f.open();
  const next = f.video();
  assert.equal(next.muted, true);
  next.currentTime = 5; f.tickFor(5000);
  assert.equal(next.muted, false);
  localStorage.values.clear();
  const writes = localStorage.writes.length;
  window.dispatchEvent(Object.assign(new Event("storage"), { storageArea: localStorage, key: null, newValue: null }));
  assert.equal(next.muted, true);
  assert.equal(next.paused, true);
  assert.equal(f.video(), null);
  assert.equal(localStorage.writes.length, writes);
});

test("live TV identifiers and scheduled rows never resolve to a movie or series trailer", async t => {
  const { autoplayTrailerUrl } = await import("./autoplayTrailer.ts");
  const original = globalThis.fetch;
  const calls = [];
  globalThis.fetch = async url => { calls.push(url); return Response.json({ results: [first] }); };
  t.after(() => { globalThis.fetch = original; });
  for (const overrides of [
    { type: "tv", id: "42" }, { type: "live", id: "42" }, { type: "series", live: true },
    { type: "movie", isLive: true }, { type: "series", id: "channel:42", behaviorHints: { hasScheduledVideos: true } },
    { type: "series", behaviorHints: { hasScheduledVideos: true, featuredVideoId: "channel:42" } },
    { type: "movie", behaviorHints: { isLive: true } },
  ]) {
    const item = { ...movie, trailerStreams: [{ ytId: first.key, title: "Official Trailer" }], ...overrides };
    for (const settings of [prefs, { ...prefs, tmdbKey: "fixture", trailerAutoplayOrder: "latest" }]) {
      assert.equal(await autoplayTrailerUrl(item, settings, new AbortController().signal), null, JSON.stringify(overrides));
    }
  }
  const calendar = { ...movie, type: "series", behaviorHints: { hasScheduledVideos: true } };
  assert.match(await autoplayTrailerUrl(calendar, prefs, new AbortController().signal), /tt1234567.*type=tv/);
  assert.deepEqual(calls, []);
});

test("oversized TMDB video metadata is cancelled before reading and a labelled trailer still works", async t => {
  const { autoplayTrailerUrl } = await import("./autoplayTrailer.ts");
  const original = globalThis.fetch;
  t.after(() => { globalThis.fetch = original; });
  let cancelled = 0, reads = 0;
  globalThis.fetch = async () => new Response(new ReadableStream({
    pull(stream) {
      reads++;
      stream.enqueue(new TextEncoder().encode(JSON.stringify({ results: [last] })));
      stream.close();
    },
    cancel() { cancelled++; },
  }, { highWaterMark: 0 }), { headers: { "content-length": String(8 * 1024 * 1024 + 1) } });
  const item = { ...movie, id: "tmdb:7", trailerStreams: [{ ytId: first.key, title: first.name }] };
  const url = await autoplayTrailerUrl(item, { ...prefs, trailerAutoplayOrder: "latest", tmdbKey: "fixture" },
    new AbortController().signal);
  assert.equal(url, "https://trailer.vortx.tv/yt/" + first.key);
  assert.equal(cancelled, 1);
  assert.equal(reads, 0);
});

test("a moving preview expands after five idle seconds and wakes muted without eating input", async t => {
  const f = await hero(t, { ...prefs, trailerAutoplaySound: true });
  await f.open([movie, { ...movie, id: "tt5678900", name: "Next" }]);
  const clip = f.video();
  const expanded = () => f.host.classList.contains("preview-idle");
  assert.equal(clip.muted, true);
  clip.currentTime += 0.5;
  f.tickFor(4999);
  assert.equal(clip.muted, true);
  assert.equal(expanded(), false);
  document.dispatchEvent(new FakeEvent("pointermove"));
  f.tickFor(5000); // No progress yet.
  assert.equal(expanded(), false);
  clip.dispatchEvent(new FakeEvent("playing"));
  clip.currentTime += 4;
  f.tickFor(5000);
  assert.equal(expanded(), true);
  f.tickFor(6000);
  f.tickFor(280);
  clip.currentTime += 6;
  f.tickFor(10000); // Real progress keeps audible previews alive beyond the silent clip limit.
  assert.equal(f.video(), clip);
  for (const type of ["pointerdown", "pointermove", "keydown", "touchstart", "wheel", "focusin", "input", "scroll"]) {
    const event = new FakeEvent(type);
    assert.equal(document.dispatchEvent(event), true);
    assert.equal(event.propagationStopped, false);
    assert.equal(expanded(), false, type);
    assert.equal(clip.muted, true, type);
    clip.currentTime += 5;
    f.tickFor(5000);
    assert.equal(expanded(), true, type);
    assert.equal(clip.muted, false, type);
    clip.dispatchEvent(new FakeEvent("volumechange"));
    assert.equal(expanded(), true, "the browser's unmute event is not user activity");
  }
  const link = f.host.querySelector("a");
  link.focus();
  link.dispatchEvent(new FakeEvent("focusin"));
  clip.currentTime += 5;
  f.tickFor(5000);
  assert.equal(expanded(), false, "focused controls should stay readable");
  clip.dispatchEvent(new FakeEvent("ended"));
  assert.equal(f.video(), null);
  link.blur();
  link.dispatchEvent(new FakeEvent("focusout", { bubbles: true }));
  f.tickFor(6000);
  assert.equal(f.host.classList.contains("preview-playing"), false);
  assert.equal(f.host.classList.contains("is-swapping"), true);
});

test("a buffering, muted, finished or retired preview immediately gives the text back", async t => {
  const f = await hero(t, { ...prefs, trailerAutoplaySound: true });
  await f.open();
  const clip = f.video();
  const idle = () => {
    clip.currentTime += 5;
    f.tickFor(5000);
    return f.host.classList.contains("preview-idle");
  };
  assert.equal(idle(), true);
  for (const type of ["waiting", "pause", "seeking", "stalled"]) {
    clip.dispatchEvent(new FakeEvent(type));
    assert.equal(idle(), false, type);
    clip.dispatchEvent(new FakeEvent("playing"));
    assert.equal(idle(), true);
  }
  f.settings.updateSettings({ trailerAutoplaySound: false });
  assert.equal(f.host.classList.contains("preview-idle"), false);
  assert.equal(idle(), true, "a moving preview can still expand silently");
  assert.equal(clip.muted, true);
  f.board.disposeFeatured();
  clip.dispatchEvent(new FakeEvent("playing"));
  assert.equal(idle(), false);
  assert.equal(f.video(), null);
});

test("a silent preview can expand, while stronger contrast keeps controls visible", async t => {
  const f = await hero(t, prefs);
  await f.open([movie, { ...movie, id: "tt5678900" }]);
  const clip = f.video();
  clip.currentTime += 5;
  f.tickFor(5000);
  assert.equal(f.host.classList.contains("preview-idle"), true);
  assert.equal(clip.muted, true);
  f.tickFor(6000); f.tickFor(280); f.tickFor(10000);
  assert.equal(f.video(), clip, "rotation and the startup timeout cannot cut a moving preview short");
  f.settings.updateSettings({ trailerAutoplaySound: true });
  window.matchMedia = query => ({ matches: query.includes("prefers-contrast") });
  await f.open();
  f.video().currentTime += 5;
  f.tickFor(5000);
  assert.equal(f.video().muted, true);
  assert.equal(f.host.classList.contains("preview-idle"), false);
});

test("a resolved play promise alone cannot pin a frozen hero", async t => {
  const f = await hero(t, { ...prefs, trailerAutoplaySound: true });
  await f.open();
  f.video().dispatchEvent(new FakeEvent("timeupdate"));
  f.tickFor(10000);
  assert.equal(f.video(), null);
  assert.equal(f.host.classList.contains("preview-playing"), false);
});

function instrumentFrames(clip) {
  const callbacks = new Map();
  let next = 0;
  Object.assign(clip, {
    duration: 90, seekable: { length: 1, start: () => 0, end: () => 90 },
    buffered: { length: 1, start: () => 0, end: () => 90 },
    requestVideoFrameCallback(callback) { callbacks.set(++next, callback); return next; },
    cancelVideoFrameCallback(id) { callbacks.delete(id); },
    present(seconds) {
      this.currentTime = seconds;
      for (const [id, callback] of [...callbacks]) {
        callbacks.delete(id);
        callback(0, { mediaTime: seconds });
      }
    },
    callbacks,
  });
}

test("audio advancing over a frozen picture cannot hide the catalogue or keep the trailer audible", async t => {
  const f = await hero(t, { ...prefs, trailerAutoplaySound: true }, instrumentFrames);
  await f.open();
  const clip = f.video();
  clip.present(0.1);
  clip.currentTime = 5;
  f.tickFor(5000);
  assert.equal(f.host.classList.contains("preview-idle"), false);
  assert.equal(clip.muted, true);
  clip.currentTime = 10;
  f.tickFor(10000);
  assert.equal(f.video(), null);
  assert.equal(clip.callbacks.size, 0);
  assert.deepEqual(f.starts, [true]);
});

test("older TVs can reject a stalled picture from frame counters even when their audio clock advances", async t => {
  const f = await hero(t, { ...prefs, trailerAutoplaySound: true }, clip => {
    clip.getVideoPlaybackQuality = () => ({ totalVideoFrames: 75, droppedVideoFrames: 4 });
  });
  await f.open();
  const clip = f.video();
  clip.currentTime = 5;
  f.tickFor(5000);
  assert.equal(clip.muted, true);
  assert.equal(f.host.classList.contains("preview-idle"), false);
  clip.currentTime = 10;
  f.tickFor(10000);
  assert.equal(f.video(), null);
});

test("a moving picture idles normally but restores artwork if only its audio clock remains", async t => {
  const f = await hero(t, { ...prefs, trailerAutoplaySound: true }, instrumentFrames);
  await f.open();
  const clip = f.video();
  clip.present(4.95);
  clip.currentTime = 5;
  f.tickFor(5000);
  assert.equal(f.host.classList.contains("preview-idle"), true);
  assert.equal(clip.muted, false);
  clip.currentTime = 10;
  f.tickFor(10000);
  assert.equal(f.video(), null);
  assert.equal(clip.muted, true);
  assert.equal(clip.callbacks.size, 0);
});

test("expanded playback recovers in place once at the last picture and never replays the beginning", async t => {
  const f = await hero(t, prefs, instrumentFrames);
  await f.open();
  const clip = f.video(), address = clip.src;
  clip.present(32);
  f.host.querySelector("[data-expand-trailer]").click();
  clip.present(33);
  clip.currentTime = 40;
  f.tickFor(8000);
  assert.ok(clip.currentTime >= 33 && clip.currentTime < 33.25);
  assert.equal(clip.src, address);
  clip.present(33.14);
  clip.currentTime = 41;
  f.tickFor(8000);
  assert.equal(f.video(), null);
  assert.equal(clip.callbacks.size, 0);
  assert.deepEqual(f.starts, [true]);
  assert.equal(document.activeElement, f.host.querySelector(".featured-actions a"));
  assert.equal(f.host.querySelector('[role="status"]')?.textContent, "Trailer unavailable.");
});

test("manual pause, wireless playback and a later user seek retain ownership of an expanded trailer", async t => {
  const f = await hero(t, prefs, instrumentFrames);
  await f.open();
  const clip = f.video();
  clip.present(32);
  f.host.querySelector("[data-expand-trailer]").click();
  clip.paused = true;
  f.tickFor(8000);
  f.tickFor(8000);
  clip.paused = false;
  clip.webkitCurrentPlaybackTargetIsWireless = true;
  f.tickFor(8000);
  f.tickFor(8000);
  clip.webkitCurrentPlaybackTargetIsWireless = false;
  clip.currentTime = 11;
  clip.dispatchEvent(new FakeEvent("seeked"));
  clip.present(18);
  f.tickFor(8000);
  assert.equal(f.video(), clip);
  assert.equal(clip.currentTime, 18);
  assert.equal(clip.callbacks.size, 1);
  f.host.querySelector("[data-trailer-back]").click();
  assert.equal(clip.callbacks.size, 1, "only the ambient player now watches frames");
  f.board.disposeFeatured();
  f.tickFor(8000);
  assert.equal(clip.callbacks.size, 0);
  assert.deepEqual(f.starts, [true]);
});

test("a frozen media clock releases a dimmed hero even with repeated events", async t => {
  const f = await hero(t, { ...prefs, trailerAutoplaySound: true });
  await f.open();
  const clip = f.video();
  clip.currentTime += 6;
  f.tickFor(5000);
  assert.equal(f.host.classList.contains("preview-idle"), true);
  f.tickFor(10000);
  assert.equal(f.video(), clip);
  clip.dispatchEvent(new FakeEvent("waiting"));
  clip.dispatchEvent(new FakeEvent("timeupdate"));
  assert.equal(f.host.classList.contains("preview-playing"), false);
  f.tickFor(10000);
  assert.equal(f.video(), null);
  assert.equal(f.host.classList.contains("preview-idle"), false);
});

for (const trackInfo of [{ mozHasAudio: false }, { audioTracks: { length: 0 } }]) {
  test("a known video-only clip expands silently with " + Object.keys(trackInfo)[0], async t => {
    const f = await hero(t, { ...prefs, trailerAutoplaySound: true }, clip => Object.assign(clip, trackInfo));
    await f.open();
    f.video().currentTime += 5;
    f.tickFor(5000);
    assert.equal(f.host.classList.contains("preview-idle"), true);
    assert.equal(f.video().muted, true);
  });
}

test("a brief interruption just before the watchdog wakes text without ending a moving preview", async t => {
  const f = await hero(t, { ...prefs, trailerAutoplaySound: true });
  await f.open();
  const clip = f.video();
  clip.currentTime = 9.99;
  clip.dispatchEvent(new FakeEvent("waiting"));
  f.tickFor(10000);
  assert.equal(f.video(), clip);
  assert.equal(f.host.classList.contains("preview-idle"), false);
  clip.dispatchEvent(new FakeEvent("playing"));
  clip.currentTime += 8;
  f.tickFor(10000);
  assert.equal(f.video(), clip);
});

test("TV's automatically focused Play link can idle, while an open title menu never does", async t => {
  const f = await hero(t, { ...prefs, trailerAutoplaySound: true });
  document.documentElement.classList.add("tv");
  await f.open();
  const link = f.host.querySelector("a");
  link.focus();
  const clip = f.video();
  clip.currentTime = 5; f.tickFor(5000);
  assert.equal(f.host.classList.contains("preview-idle"), true);
  assert.equal(clip.muted, false);
  document.dispatchEvent(new FakeEvent("keydown", { key: "Enter" }));
  assert.equal(clip.muted, true);
  assert.equal(f.host.classList.contains("preview-idle"), false);
  const menu = document.body.appendChild(document.createElement("nav"));
  menu.id = "card-menu";
  clip.currentTime += 5; f.tickFor(5000);
  assert.equal(f.host.classList.contains("preview-idle"), false);
  assert.equal(clip.muted, true);
});

for (const saved of [{ muted: true, volume: 0.9 }, { muted: false, volume: 0 }]) {
  test("a player mute or zero volume saved just before idle prevents sound before event delivery " + JSON.stringify(saved), async t => {
    const f = await hero(t, { ...prefs, trailerAutoplaySound: true });
    await f.open();
    const clip = f.video();
    localStorage.setItem("vortx.web.player.volume.v2", JSON.stringify(saved));
    clip.currentTime += 5; f.tickFor(5000);
    assert.equal(clip.muted, true);
    assert.deepEqual(f.starts, [true]);
  });
}

test("no progress, blocked play or browser pause during unmute never prompts a retry", async t => {
  const f = await hero(t, { ...prefs, trailerAutoplaySound: true }, player => {
    let muted = true;
    Object.defineProperty(player, "muted", { get: () => muted, set(value) {
      muted = value;
      if (!value) { player.pause(); player.dispatchEvent(new FakeEvent("pause")); }
    } });
  });
  await f.open();
  const clip = f.video();
  f.tickFor(5000);
  assert.equal(clip.muted, true);
  assert.equal(f.host.classList.contains("preview-idle"), false);
  clip.dispatchEvent(new FakeEvent("playing"));
  clip.currentTime += 5; f.tickFor(5000);
  assert.equal(f.host.classList.contains("preview-idle"), false);
  assert.equal(clip.muted, true);
  assert.deepEqual(f.starts, [true]);
});

test("a newly unreadable player mute never permits a delayed unmute", async t => {
  const f = await hero(t, { ...prefs, trailerAutoplaySound: true });
  await f.open();
  const clip = f.video();
  localStorage.fault = (op, key) => {
    if (op === "get" && key === "vortx.web.player.volume.v2") throw Error("unavailable");
  };
  clip.currentTime += 5; f.tickFor(5000);
  assert.equal(clip.muted, true);
  assert.equal(f.settings.getSettings().trailerAutoplaySound, true);
});

test("a held menu blocks a delayed preview start, with no background request", async t => {
  const f = await hero(t, { ...prefs, tmdbKey: "fixture", trailerAutoplayOrder: "oldest" });
  const calls = [];
  globalThis.fetch = async url => { calls.push(url); return Response.json({}); };
  const menu = document.body.appendChild(document.createElement("nav"));
  menu.id = "card-menu";
  await f.open();
  assert.deepEqual(calls, []);
  assert.deepEqual(f.starts, []);
});

test("a controller press with no focus movement wakes the catalogue and silences the preview", async t => {
  const f = await hero(t, { ...prefs, trailerAutoplaySound: true });
  await f.open();
  const clip = f.video();
  clip.currentTime = 6; f.tickFor(5000);
  assert.equal(f.host.classList.contains("preview-idle"), true);
  window.dispatchEvent(new Event("vortx:controller-input"));
  assert.equal(f.host.classList.contains("preview-idle"), false);
  assert.equal(clip.muted, true);
});

test("preview presentation is device-only, defaults to the existing timing and rejects malformed preferences", async t => {
  const { settings } = await hero(t, { trailerAutoplayAllowed: false, trailerAutoplaySound: false });
  const defaults = { lightweightBrowsing: false, ambientEffects: "system", trailerDelay: 0, trailerFraming: "fill", trailerFocus: "center" };
  const chosen = { lightweightBrowsing: true, ambientEffects: "off", trailerDelay: 10, trailerFraming: "fit", trailerFocus: "left" };
  const { hostSettingField } = await import("./nativeHostEdits.ts");
  const { mergeWebappSettingsIntoProfile } = await import("./syncSettings.ts");
  const next = settings.updateSettings(chosen);
  for (const [key, value] of Object.entries(defaults)) {
    assert.equal(settings.canonicalizeSettings({ ...next, [key]: undefined })[key], value);
    for (const bad of [null, {}, "true", "10", 6, -1, "<unsafe>"]) {
      assert.equal(settings.canonicalizeSettings({ ...next, [key]: bad })[key], value, key);
    }
    assert.equal(hostSettingField(key), null);
    assert.equal(JSON.stringify(mergeWebappSettingsIntoProfile({}, next)).includes(key), false);
    assert.equal(settings.applySettingsSnapshot(defaults)[key], chosen[key]);
  }
  assert.equal(next.trailerAutoplayAllowed, false);
  assert.equal(next.trailerAutoplaySound, false);
});

test("a long delay holds rotation, frames the actual video and never restarts on focus", async t => {
  const f = await hero(t, { ...prefs, trailerDelay: 10, trailerFraming: "zoom", trailerFocus: "top" });
  f.board.mountFeatured([movie, { ...movie, name: "Another", id: "tt7654321" }]);
  f.observers.at(-1)(true);
  f.tickFor(500); f.tickFor(6000); f.tickFor(280);
  await flush();
  assert.deepEqual(f.starts, []);
  assert.equal(f.host.querySelector(".featured-title").textContent, "Film");
  f.tickFor(10000);
  await flush();
  const clip = f.video();
  assert.equal(clip.getAttribute("data-framing"), "zoom");
  assert.equal(clip.style.objectPosition, "center top");
  assert.equal(clip.style.transformOrigin, "center top");
  f.host.querySelector("a").focus();
  document.dispatchEvent(new FakeEvent("focusin"));
  f.tickFor(500);
  assert.deepEqual(f.starts, [true]);
  assert.equal(document.fullscreenElement, null);
});

test("coverage, focus loss and revoked ownership cancel delayed work before a resolver or video starts", async t => {
  const f = await hero(t, { ...prefs, trailerDelay: 3, tmdbKey: "fixture", trailerAutoplayOrder: "latest" });
  const calls = [];
  globalThis.fetch = async url => { calls.push(url); return Response.json({}); };
  const detail = document.body.appendChild(document.createElement("section"));
  detail.id = "detail-host";
  for (const condition of ["covered", "background", "stale"]) {
    let current = true;
    f.board.mountFeatured([movie], () => current);
    f.observers.at(-1)(true);
    if (condition === "covered") detail.classList.add("active");
    if (condition === "background") document.hasFocus = () => false;
    if (condition === "stale") current = false;
    f.tickFor(500); f.tickFor(3000);
    await flush();
    assert.deepEqual(calls, [], condition);
    detail.classList.remove("active");
    document.hasFocus = () => true;
  }
  assert.deepEqual(f.starts, []);
});

test("Expand uses the same live source and clock, yields to remote Back and releases on profile change", async t => {
  const f = await hero(t, { ...prefs, trailerFraming: "fit", trailerFocus: "right", trailerDelay: 1 });
  await f.open([movie, { ...movie, name: "Another", id: "tt7654321" }]);
  const clip = f.video(), url = clip.src;
  clip.duration = 90;
  clip.currentTime = 19.75;
  assert.equal(clip.getAttribute("data-framing"), "fit");
  const expand = f.host.querySelector("[data-expand-trailer]");
  assert.ok(expand);
  expand.focus();
  expand.click();
  const dialog = document.getElementById("featured-expanded");
  assert.equal(dialog.getAttribute("role"), "dialog");
  assert.equal(dialog.getAttribute("aria-modal"), "true");
  assert.equal(dialog.querySelector("video"), clip);
  assert.equal(document.activeElement, dialog.querySelector("[data-trailer-back]"));
  assert.equal(clip.currentTime, 19.75);
  assert.equal(clip.src, url);
  assert.equal(clip.muted, true);
  assert.equal(f.host.classList.contains("preview-idle"), false);
  f.tickFor(5000); f.tickFor(6000); f.tickFor(280);
  assert.deepEqual(f.starts, [true]);
  assert.equal(document.fullscreenElement, null);
  assert.equal(f.video(), clip);
  dialog.querySelector("[data-trailer-pause]").click();
  assert.equal(clip.paused, true);
  f.tickFor(10000);
  assert.equal(f.video(), clip, "explicitly paused playback is not a frozen preview");
  dialog.querySelector("[data-trailer-pause]").click();
  await flush();
  assert.equal(clip.paused, false);
  dialog.querySelector("[data-trailer-back]").click();
  assert.equal(document.activeElement, expand);
  assert.equal(document.getElementById("featured-expanded"), null);
  assert.equal(f.video(), clip);
  assert.equal(clip.currentTime, 19.75);
  expand.click();
  window.dispatchEvent(new Event("vortx:profile-changed"));
  assert.equal(f.video(), null);
  assert.equal(clip.paused, true);
  assert.equal(document.getElementById("featured-expanded"), null);
  expand.click();
  assert.equal(f.video(), null);
});

test("Expand keeps temporary sound under the same permissions and never writes player volume", async t => {
  const f = await hero(t, { ...prefs, trailerAutoplaySound: true });
  const key = "vortx.web.player.volume.v2";
  localStorage.setItem(key, JSON.stringify({ muted: false, volume: 0.25 }));
  await f.open();
  const clip = f.video();
  clip.currentTime = 5;
  f.tickFor(5000);
  assert.equal(clip.muted, false);
  document.dispatchEvent(new FakeEvent("keydown", { key: "ArrowRight" }));
  assert.equal(clip.muted, true);
  f.host.querySelector("[data-expand-trailer]").click();
  assert.equal(clip.muted, true);
  const sound = f.host.querySelector("[data-trailer-sound]");
  sound.click();
  assert.equal(clip.muted, false);
  assert.equal(clip.volume, 0.25);
  f.settings.updateSettings({ trailerAutoplaySound: false });
  assert.equal(clip.muted, true);
  sound.click();
  assert.equal(clip.muted, true);
  assert.deepEqual(JSON.parse(localStorage.getItem(key)), { muted: false, volume: 0.25 });
  const back = new FakeEvent("keydown", { key: "Escape", bubbles: true });
  document.activeElement.dispatchEvent(back);
  assert.equal(back.defaultPrevented, true);
  assert.equal(document.getElementById("featured-expanded"), null);
});

test("an ended, replaced or hidden clip cannot be promoted by a stale button", async t => {
  const f = await hero(t, prefs);
  for (const reason of ["ended", "replaced", "hidden"]) {
    await f.open();
    const clip = f.video(), expand = f.host.querySelector("[data-expand-trailer]");
    assert.ok(expand);
    if (reason === "ended") clip.ended = true;
    if (reason === "replaced") clip.src = "https://fixture.invalid/other";
    if (reason === "hidden") f.host.hidden = true;
    expand.click();
    assert.equal(document.getElementById("featured-expanded"), null, reason);
    assert.equal(clip.paused, true);
  }
  assert.deepEqual(f.starts, [true, true, true]);
});

test("ambient effects follow charging without raising motion, opting into media or retaining stale listeners", async t => {
  const f = await hero(t, {});
  const battery = Object.assign(new EventTarget(), { charging: false });
  const { observeBrowsePower } = await import("./browsePresentation.ts");
  const root = document.documentElement;
  const dispose = observeBrowsePower(root, async () => battery);
  await flush();
  assert.equal(root.getAttribute("data-discharging"), "true");
  battery.charging = true;
  battery.dispatchEvent(new Event("chargingchange"));
  assert.equal(root.getAttribute("data-discharging"), null);
  dispose();
  battery.charging = false;
  battery.dispatchEvent(new Event("chargingchange"));
  assert.equal(root.getAttribute("data-discharging"), null);
  const pending = deferred();
  observeBrowsePower(root, () => pending.promise)();
  pending.resolve(battery);
  await flush();
  assert.equal(root.getAttribute("data-discharging"), null);
  const unavailable = observeBrowsePower(root, async () => { throw new Error("unsupported"); });
  await flush();
  unavailable();
  f.settings.updateSettings({ lightweightBrowsing: true, ambientEffects: "always", performance: "reduced" });
  await f.open();
  assert.deepEqual(f.starts, []);
});

test("an old inline watchdog and idle callback cannot take over the expanded trailer", async t => {
  const f = await hero(t, { ...prefs, trailerAutoplaySound: true });
  await f.open();
  const [watchdog] = f.scheduled(10000);
  const [idle] = f.scheduled(5000);
  const clip = f.video();
  f.host.querySelector("[data-expand-trailer]").click();
  clip.currentTime = 6;
  idle();
  assert.equal(clip.muted, true);
  assert.equal(f.host.classList.contains("preview-idle"), false);
  f.host.querySelector("[data-trailer-pause]").click();
  watchdog();
  watchdog();
  assert.equal(f.video(), clip);
  assert.equal(f.scheduled(10000).length, 0);
});

test("a late resume after a change of profile cannot leave a detached trailer playing", async t => {
  const pending = deferred();
  let calls = 0;
  const f = await hero(t, prefs, async () => { if (++calls === 2) await pending.promise; });
  await f.open();
  const clip = f.video();
  f.host.querySelector("[data-expand-trailer]").click();
  const pause = f.host.querySelector("[data-trailer-pause]");
  pause.click();
  pause.click();
  window.dispatchEvent(new Event("vortx:profile-changed"));
  pending.resolve();
  await flush();
  assert.equal(clip.paused, true);
  assert.equal(clip.muted, true);
  assert.equal(clip.isConnected, false);
  assert.equal(f.video(), null);
});

test("a cancelled start stays silent and paused if play resolves after a background transition", async t => {
  const pending = deferred();
  const f = await hero(t, { ...prefs, trailerAutoplaySound: true }, () => pending.promise);
  await f.open();
  const clip = f.video();
  document.hidden = true;
  document.dispatchEvent(new FakeEvent("visibilitychange"));
  pending.resolve();
  await flush();
  assert.equal(clip.paused, true);
  assert.equal(clip.muted, true);
  assert.equal(clip.isConnected, false);
  assert.equal(f.video(), null);
  assert.equal(f.scheduled(5000).length, 0);
});

test("full controls cannot expose unavailable sound or retain a replaced media source", async t => {
  const f = await hero(t, { ...prefs, trailerAutoplaySound: true }, clip => {
    clip.audioTracks = { length: 0 };
    clip.currentSrc = clip.src;
  });
  await f.open();
  const clip = f.video();
  f.host.querySelector("[data-expand-trailer]").click();
  assert.equal(f.host.querySelector("[data-trailer-sound]").hidden, true);
  clip.currentSrc = "https://fixture.invalid/third";
  clip.dispatchEvent(new FakeEvent("playing"));
  assert.equal(clip.paused, true);
  assert.equal(f.video(), null);
});

test("a failed expanded trailer returns focus with a clear message and no automatic retry", async t => {
  const f = await hero(t, prefs);
  await f.open();
  const clip = f.video();
  f.host.querySelector("[data-expand-trailer]").click();
  clip.dispatchEvent(new FakeEvent("error"));
  assert.equal(f.video(), null);
  assert.equal(document.activeElement, f.host.querySelector(".featured-actions a"));
  assert.equal(f.host.querySelector('[role="status"]')?.textContent, "Trailer unavailable.");
  assert.deepEqual(f.starts, [true]);
  assert.equal(document.documentElement.classList.contains("trailer-open"), false);
});

test("on battery and with ambient effects off, artwork changes without a blank fade", async t => {
  const f = await hero(t, { autoplayTrailers: false, ambientEffects: "off" });
  const items = [movie, { ...movie, id: "tt7654321", name: "Second" }];
  const check = async () => {
    await f.open(items);
    f.tickFor(6000);
    assert.equal(f.host.classList.contains("is-swapping"), false);
    assert.equal(f.host.querySelector(".featured-title").textContent, "Second");
  };
  await check();
  f.settings.updateSettings({ ambientEffects: "system" });
  document.documentElement.setAttribute("data-discharging", "true");
  await check();
  f.settings.updateSettings({ ambientEffects: "always" });
  await f.open(items);
  f.tickFor(6000);
  assert.equal(f.host.classList.contains("is-swapping"), true);
  assert.deepEqual(f.starts, []);
});

test("lightweight TV browsing keeps an explicit spotlight step with the same remote seat", async t => {
  const f = await hero(t, { autoplayTrailers: false, lightweightBrowsing: true });
  document.documentElement.classList.add("tv");
  await f.open([movie, { ...movie, id: "tt7654321", name: "Second" }]);
  const next = () => f.host.querySelector('[data-feature-step="1"]');
  const previous = () => f.host.querySelector('[data-feature-step="-1"]');
  const title = () => f.host.querySelector(".featured-title").textContent;
  const stale = next();
  assert.ok(stale);
  stale.focus();
  stale.click();
  assert.equal(title(), "Second");
  assert.equal(document.activeElement, next());
  stale.click();
  assert.equal(title(), "Second");
  previous().focus();
  previous().click();
  assert.equal(title(), "Film");
  assert.equal(document.activeElement, previous());
  f.tickFor(6000);
  f.tickFor(280);
  assert.equal(title(), "Film");
  assert.deepEqual(f.starts, []);
});

test("expanded playback keeps a withdrawn mute even if the browser emits an unmute event", async t => {
  const f = await hero(t, { ...prefs, trailerAutoplaySound: true });
  await f.open();
  const clip = f.video();
  f.host.querySelector("[data-expand-trailer]").click();
  const sound = f.host.querySelector("[data-trailer-sound]");
  sound.focus();
  sound.click();
  assert.equal(clip.muted, false);
  f.settings.updateSettings({ trailerAutoplaySound: false });
  assert.equal(document.activeElement, f.host.querySelector("[data-trailer-back]"));
  clip.muted = false;
  clip.dispatchEvent(new FakeEvent("volumechange"));
  assert.equal(clip.muted, true);
  assert.equal(sound.hidden, true);
  assert.deepEqual(f.starts, [true]);
});

test("a resume that settles after Back cannot pause the live inline trailer", async t => {
  const pending = deferred();
  let calls = 0;
  const f = await hero(t, prefs, async clip => {
    if (++calls === 2) { clip.paused = false; await pending.promise; }
  });
  await f.open();
  const clip = f.video();
  f.host.querySelector("[data-expand-trailer]").click();
  const pause = f.host.querySelector("[data-trailer-pause]");
  pause.click();
  pause.click();
  f.host.querySelector("[data-trailer-back]").click();
  pending.resolve();
  await flush();
  assert.equal(document.getElementById("featured-expanded"), null);
  assert.equal(f.video(), clip);
  assert.equal(clip.paused, false);
  assert.equal(clip.muted, true);
});

test("an audible preview observes this viewer’s ceiling and never raises its own level", async t => {
  const f = await hero(t, { ...prefs, trailerAutoplaySound: true });
  const query = "?auth-fixture=preview" + realm;
  localStorage.setItem("vortx.web.profiles.v1", JSON.stringify([{ id: "a", name: "A", look: {} }]));
  localStorage.setItem("vortx.web.activeProfile.v1", "a");
  (await import("./vault.ts" + query)).startSessionAuthority();
  const { viewerLocal } = await import("./viewerLocal.ts" + query);
  const { key } = viewerLocal("night-sound");
  const set = ceiling => localStorage.setItem(key, JSON.stringify({ enabled: false, start: 1320, end: 420, ceiling, codecs: 0 }));
  set(30);
  await f.open();
  const clip = f.video();
  clip.currentTime = 5;
  f.tickFor(5000);
  assert.equal(clip.muted, false);
  assert.equal(clip.volume, .3);
  for (const ceiling of [15, 95]) {
    set(ceiling);
    window.dispatchEvent(Object.assign(new Event("storage"), { key }));
    assert.equal(clip.volume, .15);
  }
});

test("a fresh browser allows mobile trailers and pauses them offline without changing Save data", async t => {
  const link = Object.assign(new EventTarget(), { type: "cellular", metered: true });
  Object.defineProperty(navigator, "connection", { configurable: true, value: link });
  t.after(() => delete navigator.connection);
  const f = await hero(t, {});
  await f.open();
  const clip = f.video();
  assert.ok(clip);
  link.type = "none";
  link.dispatchEvent(new Event("change"));
  assert.equal(clip.paused, true);
  assert.equal(f.video(), null);
  assert.equal(localStorage.getItem("vortx.network-use.v1"), null);
});

test("data saving retires a mounted preview and restores it only on the current hero", async t => {
  const link = Object.assign(new EventTarget(), { type: "wifi" });
  Object.defineProperty(navigator, "connection", { configurable: true, value: link });
  t.after(() => delete navigator.connection);
  const f = await hero(t, prefs);
  localStorage.setItem("vortx.network-use.v1", "metered");
  await f.open();
  const clip = f.video();
  assert.ok(clip);
  link.type = "cellular";
  link.dispatchEvent(new Event("change"));
  assert.equal(clip.paused, true);
  assert.equal(f.video(), null);
  const count = f.observers.length;
  document.hidden = true;
  link.type = "wifi";
  link.dispatchEvent(new Event("change"));
  assert.equal(f.observers.length, count);
  document.hidden = false;
  document.dispatchEvent(new FakeEvent("visibilitychange"));
  assert.equal(f.observers.length, count + 1);
  f.observers.at(-1)(true);
  f.tickFor(500);
  await flush();
  assert.equal(f.starts.length, 2);
  assert.notEqual(f.video(), clip);
  f.board.disposeFeatured();
  for (const type of ["cellular", "wifi"]) {
    link.type = type;
    link.dispatchEvent(new Event("change"));
  }
  f.observers.at(-1)(true);
  f.tickFor(500);
  await flush();
  assert.equal(f.starts.length, 2);
});

test("a change to a limited connection aborts an outstanding trailer request", async t => {
  const link = Object.assign(new EventTarget(), { type: "wifi", saveData: false });
  Object.defineProperty(navigator, "connection", { configurable: true, value: link });
  t.after(() => delete navigator.connection);
  const f = await hero(t, { ...prefs, trailerAutoplayOrder: "latest", tmdbKey: "fixture" });
  localStorage.setItem("vortx.network-use.v1", "metered");
  const pending = deferred();
  let signal;
  globalThis.fetch = async (_, options) => { signal = options.signal; return pending.promise; };
  await f.open();
  link.saveData = true;
  link.dispatchEvent(new Event("change"));
  assert.equal(signal?.aborted, true);
  pending.resolve(Response.json({ movie_results: [{ id: 7 }] }));
  await flush();
  assert.deepEqual(f.starts, []);
});

for (const edge of ["vortx:profile-changed", "vortx:addons-changed", "authority"]) {
  for (const started of [false, true]) {
    test(`a constrained hero cannot outlive ${edge} (started=${started})`, async t => {
      const link = Object.assign(new EventTarget(), { type: started ? "wifi" : "cellular" });
      Object.defineProperty(navigator, "connection", { configurable: true, value: link });
      t.after(() => delete navigator.connection);
      const f = await hero(t, prefs);
      const vault = await import("./vault.ts?auth-fixture=preview" + realm);
      vault.startSessionAuthority();
      localStorage.setItem("vortx.network-use.v1", "metered");
      await f.open();
      assert.equal(f.starts.length, Number(started));
      link.type = "cellular";
      link.dispatchEvent(new Event("change"));
      assert.equal(f.video(), null);
      if (edge === "authority") window.dispatchEvent(Object.assign(new Event("storage"), { key: null }));
      else window.dispatchEvent(new Event(edge));
      link.type = "wifi";
      link.dispatchEvent(new Event("change"));
      f.observers.at(-1)?.(true);
      f.tickFor(500);
      await flush();
      assert.equal(f.starts.length, Number(started));
      assert.equal(f.video(), null);
    });
  }
}
async function posterSurface(t, { tv = true, kids = false, prefs = {}, surface = "board", play } = {}) {
  const f = await hero(t, prefs, play);
  const previous = globalThis.location;
  globalThis.location = { hash: surface === "board" ? "#/" : "#/discover" };
  t.after(() => { globalThis.location = previous; });
  localStorage.setItem("vortx.web.profiles.v1", JSON.stringify([{ id: "one", name: "One", kids }, { id: "two", name: "Two" }]));
  localStorage.setItem("vortx.web.activeProfile.v1", "one");
  document.documentElement.classList.toggle("tv", tv);
  const home = document.createElement("main");
  home.className = surface;
  document.body.appendChild(home);
  home.appendChild(f.host);
  const row = document.createElement("div");
  row.innerHTML = [{ id: "tt1414141", type: "series", name: "First" }, { ...movie, id: "tt2525252" },
    { ...movie, id: "unshareable" }].map(item => f.board.posterCard(item)).join("");
  home.appendChild(row);
  const posters = row.querySelectorAll("a.poster");
  const point = (index, event = "focusin", pointerType = "mouse") => {
    if (event === "focusin") posters[index].focus();
    posters[index].dispatchEvent(new FakeEvent(event, { bubbles: true, pointerType }));
  };
  const dwell = async () => {
    f.observers.at(-1)(true);
    f.tickFor(900);
    await flush();
  };
  await f.open([movie, { ...movie, id: "tt9999999" }]);
  return { ...f, posters, point, dwell, foreground: () => document.body.querySelector(".featured-poster-preview video") };
}

test("controller input wakes a held poster at the end of a rail without moving focus", async t => {
  const f = await posterSurface(t);
  const { controllerNavigate } = await import("./tvnav.ts?auth-fixture=preview" + realm);
  f.point(0);
  await f.dwell();
  const clip = f.foreground();
  clip.currentTime = 5;
  f.tickFor(5000);
  assert.equal(clip.muted, false);
  document.querySelector = selector => document.body.querySelector(selector);
  controllerNavigate("moveLeft");
  assert.equal(clip.muted, true);
  assert.equal(document.activeElement, f.posters[0]);
});

test("the focused TV poster owns the backdrop even when the featured title is different", async t => {
  const f = await posterSurface(t);
  const initial = f.video();
  f.point(0);
  assert.equal(initial.paused, true);
  assert.equal(f.video(), null);
  await f.dwell();
  const clip = f.foreground();
  assert.match(clip.src, /\/yt\/lang\/tt1414141.*type=tv/);
  assert.equal(clip.muted, true);
  clip.currentTime = 5;
  f.tickFor(5000);
  assert.equal(clip.muted, false);
  assert.equal(document.activeElement, f.posters[0]);
  f.tickFor(6000); f.tickFor(280);
  assert.equal(f.foreground(), clip, "the carousel cannot replace a poster preview");
  const key = new FakeEvent("keydown", { key: "ArrowRight", bubbles: true });
  f.posters[0].dispatchEvent(key);
  assert.equal(key.defaultPrevented, false);
  assert.equal(clip.muted, true);
  f.point(1);
  assert.equal(clip.paused, true);
  await f.dwell();
  const replacement = f.foreground();
  assert.match(replacement.src, /\/yt\/lang\/tt2525252/);
  f.board.disposeFeatured();
  assert.equal(replacement.paused, true);
  assert.equal(f.foreground(), null);
  assert.equal(document.body.querySelector(".featured-poster-preview"), null);
});

test("rapid focus, stale viewer, unshareable IDs and menus never start an incidental lookup", async t => {
  const f = await posterSurface(t, { surface: "discover" });
  f.point(0);
  f.observers.at(-1)(true);
  const old = f.scheduled(900)[0];
  assert.ok(old);
  f.point(2);
  old();
  await f.dwell();
  assert.equal(f.foreground(), null);
  assert.equal(f.video(), null);
  f.point(1);
  const status = document.createElement("nav");
  status.id = "card-menu";
  document.body.appendChild(status);
  await f.dwell();
  status.remove();
  f.point(0);
  localStorage.setItem("vortx.web.activeProfile.v1", "two");
  await f.dwell();
  assert.deepEqual(f.starts, [true]);
});

test("a Kids poster cannot make an outside trailer request on focus", async t => {
  const f = await posterSurface(t, { kids: true });
  f.point(0);
  await f.dwell();
  assert.equal(f.foreground(), null);
  assert.equal(f.video(), null);
});

test("a mouse can linger on a poster, while touch and ordinary keyboard focus remain browsing gestures", async t => {
  const f = await posterSurface(t, { tv: false });
  f.point(0, "pointerover", "touch");
  f.point(0);
  await f.dwell();
  assert.equal(f.foreground(), null);
  f.posters[0].blur();
  f.point(1, "pointerover");
  await f.dwell();
  const clip = f.foreground();
  assert.match(clip.src, /\/yt\/lang\/tt2525252/);
  f.point(1, "pointerout");
  assert.equal(clip.paused, true);
  assert.equal(f.foreground(), null);
});

test("a repainted carousel keeps focus with the visible title and stops on a changed profile", async t => {
  const f = await posterSurface(t);
  f.point(0);
  await f.dwell();
  const old = f.foreground();
  f.board.mountFeatured([{ ...movie, id: "tt9876543" }]);
  assert.equal(old.paused, true);
  await f.dwell();
  const next = f.foreground();
  assert.match(next.src, /\/yt\/lang\/tt1414141/);
  assert.equal(f.video(), null);
  localStorage.setItem("vortx.web.activeProfile.v1", "two");
  window.dispatchEvent(Object.assign(new Event("storage"), { key: "vortx.web.activeProfile.v1" }));
  assert.equal(next.paused, true);
  assert.equal(f.foreground(), null);
});

test("a poster preview cannot play after the browser local autoplay switch is off", async t => {
  const f = await posterSurface(t, { prefs: { trailerAutoplayAllowed: false } });
  f.point(0);
  assert.equal(f.host.classList.contains("preview-on-poster"), false);
  assert.equal(f.observers.length, 0);
  assert.deepEqual(f.starts, []);
});

for (const edge of ["visibility", "blur", "cover", "permission"]) {
  test("a held poster can preview again after " + edge + " without moving the focus", async t => {
    const observers = new Set();
    const prior = globalThis.MutationObserver;
    globalThis.MutationObserver = class {
      constructor(changed) { this.changed = changed; }
      observe() { observers.add(this); }
      disconnect() { observers.delete(this); }
    };
    t.after(() => { globalThis.MutationObserver = prior; });
    const change = () => { for (const observer of [...observers]) observer.changed(); };
    const f = await posterSurface(t);
    const cover = document.createElement("section");
    cover.id = "card-menu";
    const interrupt = blocked => {
      if (edge === "visibility") {
        document.hidden = blocked;
        document.dispatchEvent(new FakeEvent("visibilitychange"));
      } else if (edge === "blur") {
        document.hasFocus = () => !blocked;
        window.dispatchEvent(new Event(blocked ? "blur" : "focus"));
      } else if (edge === "cover") {
        if (blocked) document.body.appendChild(cover);
        else cover.remove();
        change();
      } else {
        f.settings.updateSettings({ trailerAutoplayAllowed: !blocked });
      }
    };
    f.point(0);
    await f.dwell();
    const clip = f.foreground();
    const stale = f.observers.at(-1);
    interrupt(true);
    assert.equal(clip.paused, true);
    assert.equal(f.foreground(), null);
    assert.equal(f.host.classList.contains("preview-on-poster"), false);
    assert.equal(document.body.querySelector(".featured-poster-preview"), null);
    change();
    assert.equal(f.starts.length, 2);
    interrupt(false);
    window.dispatchEvent(new Event("focus"));
    document.dispatchEvent(new FakeEvent("visibilitychange"));
    change();
    await f.dwell();
    const replacement = f.foreground();
    assert.ok(replacement);
    assert.notEqual(replacement, clip);
    assert.match(replacement.src, /tt1414141/);
    assert.equal(replacement.muted, true);
    assert.equal(f.starts.length, 3);
    assert.equal(document.activeElement, f.posters[0]);
    stale(false);
    clip.dispatchEvent(new FakeEvent("ended"));
    assert.equal(f.foreground(), replacement);
    f.board.disposeFeatured();
    assert.equal(observers.size, 0);
    window.dispatchEvent(new Event("focus"));
    assert.equal(f.foreground(), null);
  });
}

test("an interrupted title can never restore into another profile, save mode or an inactive window", async t => {
  const f = await posterSurface(t);
  f.point(0);
  await f.dwell();
  window.dispatchEvent(new Event("blur"));
  document.hasFocus = () => false;
  document.dispatchEvent(new FakeEvent("visibilitychange"));
  assert.equal(document.body.querySelector(".featured-poster-preview"), null);
  localStorage.setItem("vortx.network-use.v1", "always");
  document.hasFocus = () => true;
  window.dispatchEvent(new Event("focus"));
  assert.equal(document.body.querySelector(".featured-poster-preview"), null);
  localStorage.removeItem("vortx.network-use.v1");
  localStorage.setItem("vortx.web.activeProfile.v1", "two");
  window.dispatchEvent(new Event("focus"));
  await f.dwell();
  assert.equal(f.foreground(), null);
  assert.equal(f.starts.length, 2);
});

for (const reason of ["ended", "denied"]) {
  test("returning to a held poster after " + reason + " cannot rearm the same trailer", async t => {
    const f = await posterSurface(t, { play: clip => {
      if (reason === "denied" && clip.src.includes("tt1414141")) throw new DOMException("blocked", "NotAllowedError");
    } });
    f.point(0);
    await f.dwell();
    if (reason === "ended") f.foreground().dispatchEvent(new FakeEvent("ended"));
    assert.equal(f.foreground(), null);
    window.dispatchEvent(new Event("blur"));
    window.dispatchEvent(new Event("focus"));
    document.dispatchEvent(new FakeEvent("visibilitychange"));
    f.tickFor(6000); f.tickFor(280);
    f.point(0);
    await f.dwell();
    assert.equal(f.foreground(), null);
    assert.equal(f.starts.length, 2);
    f.point(1);
    await f.dwell();
    assert.match(f.foreground().src, /tt2525252/);
  });
}

test("returning to the same hero waits for visibility and ignores a retired play promise", async t => {
  const pending = deferred();
  let first;
  const f = await hero(t, prefs, clip => {
    if (!first) { first = clip; return pending.promise; }
  });
  await f.open();
  assert.equal(f.video(), first);
  window.dispatchEvent(new Event("pagehide"));
  assert.equal(f.video(), null);
  document.hidden = true;
  window.dispatchEvent(new Event("pageshow"));
  assert.equal(f.observers.length, 1);
  document.hidden = false;
  document.dispatchEvent(new FakeEvent("visibilitychange"));
  assert.equal(f.observers.length, 2);
  f.tickFor(500);
  assert.equal(f.video(), null);
  f.observers.at(-1)(true);
  f.tickFor(500);
  await flush();
  const next = f.video();
  assert.ok(next && !next.paused);
  pending.resolve();
  await flush();
  assert.ok(first.paused);
  assert.equal(f.video(), next);
  assert.equal(f.starts.length, 2);
});

test("Details preserves a public trailer choice only while the original viewer and title are current", async t => {
  const f = await detailSurface(t, { ...movie, trailerStreams: [{ ytId: "bad/id" }, { ytId: "abcdefghijk" }] });
  await f.openDetail();
  await f.detail.handleDetailClick(f.host.querySelector('[data-action="play-trailer"]'));
  const { trailerChoice } = window.manual[0].opts;
  assert.equal(trailerChoice.id, "abcdefghijk");
  assert.equal(trailerChoice.current(), true);
  f.detail.closeDetail();
  assert.equal(trailerChoice.current(), false);
});

async function expandedTest(t, exact = true) {
  const original = globalThis.location;
  globalThis.location = { origin: "https://web.vortx.tv", hash: "#/" };
  t.after(() => { globalThis.location = original; });
  const f = await hero(t, { ...prefs, trailerAutoplaySound: true, trailerAutoplayOrder: exact ? "latest" : "any" }, clip => {
    instrumentFrames(clip);
    clip.currentSrc = clip.src;
  });
  const query = "?auth-fixture=preview" + realm;
  localStorage.setItem("vortx.web.profiles.v1", JSON.stringify([{ id: "a", name: "A", look: {} }]));
  localStorage.setItem("vortx.web.activeProfile.v1", "a");
  (await import("./vault.ts" + query)).startSessionAuthority();
  const { viewerLocal } = await import("./viewerLocal.ts" + query);
  const night = viewerLocal("night-sound").key;
  const create = document.createElement.bind(document);
  document.createElement = tag => tag === "iframe" ? Object.assign(create(tag), { sandbox: {} }) : create(tag);
  window.top = window;
  await f.open([{ ...movie, trailerStreams: [{ ytId: "abcdefghijk", title: "Official Trailer" }] }]);
  const clip = f.video();
  clip.present(54.5);
  f.tickFor(5000);
  assert.equal(clip.muted, false);
  assert.equal(clip.volume, 1);
  clip.present(59.92);
  const expand = () => {
    f.host.querySelector("[data-expand-trailer]").click();
    if (clip.muted) f.host.querySelector("[data-trailer-sound]").click();
    assert.equal(clip.muted, false);
  };
  const fail = () => { clip.error = { code: 2 }; clip.dispatchEvent(new FakeEvent("error")); };
  return { ...f, clip, expand, fail, night, frame: () => f.host.querySelector("iframe") };
}

function holdControl(button, input, pointerId = 7) {
  button.focus();
  const key = input === "Space" ? " " : input === "Enter" ? input : undefined;
  const send = (event, target = button) => target.dispatchEvent(new FakeEvent(event, {
    bubbles: true, ...(key ? { key } : { pointerId, pointerType: input }),
  }));
  send(key ? "keydown" : "pointerdown");
  return (type = key ? "keyup" : "pointerup", target = button) => send(type, target);
}

for (const [control, selector] of [
  ["Pause", "[data-trailer-pause]"], ["Back", "[data-trailer-back]"], ["Mute", "[data-trailer-sound]"],
  ["rewind", '[data-trailer-seek="-10"]'], ["forward", '[data-trailer-seek="10"]'],
]) {
  for (const input of ["touch", "mouse", "Space", "Enter"]) {
    test("a held " + input + " on " + control + " blocks audible transfer before click", async t => {
      const f = await expandedTest(t);
      f.expand();
      const button = f.host.querySelector(selector);
      const release = holdControl(button, input);
      f.clip.paused = true;
      f.fail();
      assert.equal(f.frame(), null);
      release();
      button.click();
      assert.equal(f.frame(), null);
      assert.deepEqual(f.starts, [true]);
    });
  }
}

for (const input of ["touch", "Space"]) {
  test("a released " + input + " remains protected until its Mute click", async t => {
    const f = await expandedTest(t);
    f.expand();
    const sound = f.host.querySelector("[data-trailer-sound]");
    holdControl(sound, input)();
    f.clip.paused = true;
    f.fail();
    assert.equal(f.frame(), null);
    sound.click();
    assert.equal(f.frame(), null);
  });

  test("releasing Unmute with " + input + " cannot start another player for an already failed trailer", async t => {
    const f = await expandedTest(t);
    f.expand();
    const sound = f.host.querySelector("[data-trailer-sound]");
    sound.click();
    assert.equal(f.clip.muted, true);
    const release = holdControl(sound, input);
    Object.assign(f.clip, { error: { code: 2 }, paused: true });
    release();
    sound.click();
    assert.equal(f.clip.muted, true);
    f.clip.dispatchEvent(new FakeEvent("error"));
    assert.equal(f.frame(), null);
  });

  test("an explicit " + input + " unmute allows a later genuine recovery", async t => {
    const f = await expandedTest(t);
    f.expand();
    const sound = f.host.querySelector("[data-trailer-sound]");
    for (const muted of [true, false]) {
      holdControl(sound, input)();
      sound.click();
      assert.equal(f.clip.muted, muted);
    }
    f.clip.present(65);
    f.clip.paused = true;
    f.fail();
    assert.match(f.frame()?.src, /&start=65$/);
  });
}

for (const action of ["pointercancel", "release outside", "another finger", "normal resume"]) {
  test("trailer press ownership after " + action, async t => {
    const f = await expandedTest(t);
    f.expand();
    const toggle = f.host.querySelector("[data-trailer-pause]");
    const release = holdControl(toggle, "touch");
    if (action === "pointercancel") release("pointercancel");
    if (action === "release outside") release("pointerup", document.body);
    if (action === "another finger") holdControl(f.host.querySelector("[data-trailer-sound]"), "touch", 8)("pointercancel");
    if (action === "normal resume") {
      release();
      toggle.click();
      assert.ok(f.clip.paused);
      holdControl(toggle, "touch")();
      toggle.click();
      await flush();
      assert.equal(f.clip.paused, false);
      assert.equal(f.starts.length, 2);
    }
    f.clip.paused = true;
    f.fail();
    assert.equal(!!f.frame(), action === "pointercancel" || action === "release outside");
  });
}

for (const order of ["error before pause", "pause before error"]) {
  test("a single browser pause from network failure allows exact expanded recovery, " + order, async t => {
    const f = await expandedTest(t);
    f.expand();
    Object.assign(f.clip, { paused: true, error: { code: 2 } });
    const pause = () => f.clip.dispatchEvent(new FakeEvent("pause"));
    if (order === "pause before error") pause();
    f.clip.dispatchEvent(new FakeEvent("error"));
    if (order === "error before pause") pause();
    assert.equal(f.frame()?.src, "https://www.youtube-nocookie.com/embed/abcdefghijk?autoplay=1&rel=0&start=59");
    assert.equal(f.host.querySelectorAll("iframe").length, 1);
    assert.equal(f.clip.callbacks.size, 0);
    f.host.querySelector("[data-trailer-back]").click();
    f.tickFor(8000);
    assert.equal(f.frame(), null);
  });
}

for (const action of ["system pause", "observed pause", "pause burst", "MediaPause", "MediaPlayPause",
    "Space on Pause", "external seek", "Back", "leave", "decode error"]) {
  test("the browser's paused error state cannot erase " + action, async t => {
    const f = await expandedTest(t);
    f.expand();
    const pause = () => f.clip.dispatchEvent(new FakeEvent("pause"));
    if (action === "system pause") { f.clip.pause(); pause(); }
    if (action === "observed pause") { f.clip.pause(); f.tickFor(8000); }
    if (action.startsWith("Media")) document.dispatchEvent(new FakeEvent("keydown", { key: action }));
    if (action === "Space on Pause") {
      f.host.querySelector("[data-trailer-pause]").focus();
      document.dispatchEvent(new FakeEvent("keydown", { key: " " }));
    }
    if (action === "external seek") f.clip.dispatchEvent(new FakeEvent("seeking"));
    if (action === "Back") f.host.querySelector("[data-trailer-back]").click();
    if (action === "leave") f.board.disposeFeatured();
    Object.assign(f.clip, { paused: true, error: { code: action === "decode error" ? 3 : 2 } });
    if (action === "pause burst") { pause(); f.tickFor(8000); pause(); }
    f.clip.dispatchEvent(new FakeEvent("error"));
    f.tickFor(8000);
    assert.equal(f.frame(), null);
    assert.equal(f.clip.callbacks.size, 0);
    assert.deepEqual(f.starts, [true]);
  });
}

for (const [reason, ranges] of [
  ["at the buffer edge", [[0, 60]]], ["in a gap", [[0, 59.7], [60, 104]]],
  ["with no data", []], ["without a buffer report", null],
]) {
  test("a seekable trailer avoids a correction " + reason, async t => {
    const f = await expandedTest(t);
    f.clip.present(58);
    f.expand();
    f.clip.duration = 104;
    f.clip.seekable = { length: 1, start: () => 0, end: () => 104 };
    f.clip.buffered = ranges && { length: ranges.length, start: i => ranges[i][0], end: i => ranges[i][1] };
    f.clip.present(59.79);
    f.tickFor(8000);
    f.tickFor(8000);
    assert.equal(f.clip.currentTime, 59.79);
    assert.match(f.frame()?.src, /&start=59$/);
    assert.equal(f.clip.callbacks.size, 0);
  });
}

for (const reason of ["watchdog", "another seek", "different target", "unconfirmed"]) {
  test("unfinished trailer corrections require one witnessed target (" + reason + ")", async t => {
    const f = await expandedTest(t);
    f.expand();
    f.clip.present(60.72);
    f.tickFor(8000);
    f.tickFor(8000);
    assert.ok(f.clip.currentTime > 60.72 && f.clip.currentTime < 60.82);
    f.clip.seeking = true;
    if (reason !== "unconfirmed") f.clip.dispatchEvent(new FakeEvent("seeking"));
    if (reason === "another seek") f.clip.dispatchEvent(new FakeEvent("seeking"));
    if (reason === "different target") f.clip.currentTime += 0.05;
    f.tickFor(8000);
    assert.equal(!!f.frame(), reason === "watchdog");
    assert.equal(f.clip.callbacks.size, 0);
  });
}

for (const kind of ["error", "stuck"]) {
  test("explicit expansion of the same known cut carries its position once after " + kind, async t => {
    const f = await expandedTest(t);
    f.expand();
    f.clip.present(60.72);
    if (kind === "error") f.fail();
    else {
      f.tickFor(8000); // One interval with a moving picture.
      f.tickFor(8000); // Then one stalled interval prompts the correction.
      assert.ok(f.clip.currentTime > 60.72 && f.clip.currentTime < 60.82);
      assert.equal(f.frame(), null, "first try the existing in-place recovery");
      f.clip.dispatchEvent(new FakeEvent("seeking"));
      f.clip.dispatchEvent(new FakeEvent("seeked"));
      f.tickFor(8000);
      f.tickFor(8000);
    }
    assert.equal(f.frame()?.src, "https://www.youtube-nocookie.com/embed/abcdefghijk?autoplay=1&rel=0&start=60");
    assert.equal(f.frame().getAttribute("referrerpolicy"), "strict-origin");
    assert.equal(f.frame().getAttribute("sandbox"), "allow-scripts allow-same-origin allow-presentation");
    assert.equal(f.clip.paused, true);
    assert.equal(f.clip.callbacks.size, 0);
    f.clip.dispatchEvent(new FakeEvent("ended"));
    assert.equal(f.host.querySelectorAll("iframe").length, 1, "late end on the abandoned video cannot dismiss the iframe");
    if (kind === "error") f.host.querySelector("[data-trailer-back]").click();
    else window.dispatchEvent(new Event("vortx:profile-changed"));
    assert.equal(f.frame(), null);
  });
}

test("withdrawing sound permission also stops the official embedded player", async t => {
  const f = await expandedTest(t);
  f.expand();
  f.fail();
  assert.ok(f.frame());
  f.settings.updateSettings({ trailerAutoplaySound: false });
  assert.equal(f.frame(), null);
});

for (const reason of ["ambient", "unknown cut", "pause", "seek", "muted", "limited", "hidden", "wireless", "embedded", "offline", "Back", "source", "origin"]) {
  for (const queued of [false, true]) test("a trailer failure cannot take over after " + reason + (queued ? " with error queued" : ""), async t => {
    const f = await expandedTest(t, reason !== "unknown cut");
    if (reason !== "ambient") f.expand();
    if (queued) Object.assign(f.clip, { paused: true, error: { code: 2 } });
    if (reason === "pause") {
      f.host.querySelector("[data-trailer-pause]").click();
      assert.equal(f.starts.length, 1, "a queued error must not turn the Pause click into a replay");
    }
    if (reason === "seek") f.host.querySelector("[data-trailer-seek]").click();
    if (reason === "muted") f.clip.muted = true;
    if (reason === "limited") f.clip.volume = 0.3;
    if (reason === "hidden") document.hidden = true;
    if (reason === "source") f.clip.currentSrc = "https://media.test/other-trailer.mp4";
    if (reason === "origin") location.origin = "https://other.test";
    if (reason === "wireless") f.clip.webkitCurrentPlaybackTargetIsWireless = true;
    if (reason === "embedded") window.top = {};
    if (reason === "offline") {
      const old = Object.getOwnPropertyDescriptor(globalThis, "navigator");
      Object.defineProperty(globalThis, "navigator", { configurable: true, value: { onLine: false } });
      t.after(() => Object.defineProperty(globalThis, "navigator", old));
    }
    if (reason === "Back") f.host.querySelector("[data-trailer-back]").click();
    f.fail();
    assert.equal(f.frame(), null);
  });
}

for (const reason of ["system pause and resume", "external seek", "seek after correction",
    "saved mute", "saved level", "Night Sound ceiling", "fixed volume"]) {
  test("exact trailer transfer honours " + reason + " before any queued settings update", async t => {
    const f = await expandedTest(t);
    f.expand();
    if (reason === "system pause and resume") {
      f.clip.pause();
      f.clip.dispatchEvent(new FakeEvent("pause"));
      f.clip.paused = false;
      f.clip.dispatchEvent(new FakeEvent("playing"));
    }
    if (reason === "seek after correction") {
      f.clip.present(60.72);
      f.tickFor(8000);
      f.tickFor(8000);
      assert.ok(f.clip.currentTime > 60.72 && f.clip.currentTime < 60.82);
      f.clip.dispatchEvent(new FakeEvent("seeking"));
      f.clip.dispatchEvent(new FakeEvent("seeked"));
    }
    if (reason.includes("seek")) {
      f.clip.currentTime = 42;
      f.clip.dispatchEvent(new FakeEvent("seeking"));
      f.clip.dispatchEvent(new FakeEvent("seeked"));
    }
    if (reason === "saved mute" || reason === "saved level") localStorage.setItem("vortx.web.player.volume.v2",
      JSON.stringify({ muted: reason === "saved mute", volume: reason === "saved mute" ? 1 : .25 }));
    if (reason === "Night Sound ceiling") localStorage.setItem(f.night,
      JSON.stringify({ enabled: false, start: 1320, end: 420, ceiling: 35, codecs: 0 }));
    if (reason === "fixed volume") {
      const create = document.createElement.bind(document);
      document.createElement = tag => tag === "audio" ? { get volume() { return 1; }, set volume(_) {} } : create(tag);
    }
    assert.equal(f.clip.paused, false);
    assert.equal(f.clip.muted, false);
    assert.equal(f.clip.volume, 1);
    f.fail();
    assert.equal(f.frame(), null);
  });
}
