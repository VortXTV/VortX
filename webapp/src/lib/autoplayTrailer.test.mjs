import test from "node:test";
import assert from "node:assert/strict";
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
  return { open, board, starts, settings, observers, host, tickFor, video: () => host.querySelector("video") };
}

test("fresh installs and disabled autoplay create no media and make no preview requests", async t => {
  const f = await hero(t, {});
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
  document.getElementById("featured").querySelector(".featured-actions button").click();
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
  const muteButton = () => document.getElementById("featured").querySelector(".featured-actions button");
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
    { type: "movie", isLive: true }, { type: "series", behaviorHints: { hasScheduledVideos: true } },
    { type: "movie", behaviorHints: { isLive: true } },
  ]) {
    const item = { ...movie, trailerStreams: [{ ytId: first.key, title: "Official Trailer" }], ...overrides };
    for (const settings of [prefs, { ...prefs, tmdbKey: "fixture", trailerAutoplayOrder: "latest" }]) {
      assert.equal(await autoplayTrailerUrl(item, settings, new AbortController().signal), null, JSON.stringify(overrides));
    }
  }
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
