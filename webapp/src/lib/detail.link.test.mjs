import { Storage } from "./auth-adoption.fixtures.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { existsSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

// A VortX link on the title page: the watch route's episode, time and play request reach the real Detail view.
// The page opens that episode, lands on Play once it can play, never starts playback by itself, and starts at the
// link's time when the viewer presses Play. Only transport, storage and the player are fixtures, as in
// detail.sources.test.mjs; the router and the link parser are the real ones.
const mocks = {
  "../lib/addon": `export const fetchMeta=(a,t,id)=>globalThis.linkFixture.meta(t,id);
    export const fetchStreams=(a,t,id)=>globalThis.linkFixture.streams(id);
    export const fetchSimilar=async()=>[]; export const fetchSubtitles=async()=>[];`,
  "../lib/player": `export const play=async(url,title,options)=>{globalThis.linkFixture.played.push({url,title,options});};
    export const currentPlayToken=()=>1; export const setSkipSegments=()=>{};
    export const close=()=>{}; export const isPlayerOpen=()=>globalThis.linkFixture.playerOpen===true;`,
  "../lib/desktop": `export const isDesktop=()=>false; export const nativePlaybackOwned=()=>false;`,
  "../lib/nativePlayer": `export const playNative=async()=>{}; export const releaseNative=()=>{};`,
  "../lib/store": `export const installedUrls=()=>[];
    export const captureProgressAdmission=()=>()=>true;
    export const cwPosition=(id)=>globalThis.linkFixture.saved[id]??0; export const completedMovieIds=()=>null; export const completedEpisodeIds=()=>new Set(); export const cwProgressForEpisodes=ids=>ids.map(()=>0);
    export const cwResumeId=()=>null; export const inLibrary=()=>false; export const toggleLibrary=()=>{};
    export const hasNativeAccountProjection=()=>false; export const canEditAccountWatchlist=()=>false;
    export const inAccountWatchlist=()=>false; export const setAccountWatchlist=()=>false;`,
  "../lib/sourcePreferences": "export const sourcePreferences=()=>globalThis.linkFixture.checks??{}; export const captureSourceChecks=()=>()=>true;",
  "../lib/settings": `const base={useAddonOrder:true,hideWords:"",requireWords:"",safetyFilter:"off",audioLang:"en"};
    export const getSettings=()=>({...base}); export const updateSettings=()=>{};`,
  "../lib/trailer": `export const resolveBackendTrailer=async()=>null; export const userTrailerLang=()=>"en";`,
  "../lib/skip": `export const fetchSkipSegments=async()=>[];`,
  "./board": `export const posterCard=()=>"";`,
};
registerHooks({ resolve(specifier, context, next) {
  if (context.parentURL?.endsWith("/views/detail.ts") && mocks[specifier]) {
    return { url: `data:text/javascript,${encodeURIComponent(mocks[specifier])}`, shortCircuit: true };
  }
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
    const url = new URL(specifier + ".ts", context.parentURL);
    if (existsSync(fileURLToPath(url))) return { url: url.href, shortCircuit: true };
  }
  return next(specifier, context);
} });

globalThis.HTMLElement = class extends EventTarget {};
const dom = createFakeDom({ Base: globalThis.HTMLElement });
globalThis.document = dom.document;
// Real provider-order admission needs an empty browser tab, distinct from inaccessible storage.
globalThis.sessionStorage = new Storage();
globalThis.localStorage = new Storage();
// The address bar: the router reads the hash, and a used link's time leaves it through replaceState.
const addressChanges = [];
globalThis.location = { hash: "#/", href: "https://web.vortx.test/" };
globalThis.history = { replaceState(_state, _title, url) { addressChanges.push(url); location.hash = url; } };
const { openDetail, closeDetail, handleDetailClick } = await import("../views/detail.ts");
const { detailLinkOf } = await import("../views/detailLink.ts");
const flush = () => new Promise((resolve) => setImmediate(resolve));
const deferred = () => { let resolve; const promise = new Promise((done) => { resolve = done; }); return { promise, resolve }; };

const sourcesFor = (id) => [{ transportUrl: "a", addonName: "a", streams: [{ url: `https://media.invalid/${id}`, name: "Film 1080p English", behaviorHints: { bingeGroup: "edition" } }] }];
const SHOW = { id: "tt9", type: "series", name: "Show", videos: [[1, 1], [1, 2], [2, 1], [2, 2], [2, 3], [2, 4]]
  .map(([season, episode]) => ({ id: `tt9:${season}:${episode}`, season, episode, title: `Episode ${season}.${episode}` })) };
const film = (id) => ({ id, type: "movie", name: `Film ${id}` });

/** Transport and storage for one test: titles by type, sources by id (each request recorded), saved positions. */
function fixture({ streams = async (id) => sourcesFor(id), saved = {} } = {}) {
  const requested = [];
  globalThis.linkFixture = {
    meta: async (type, id) => (type === "series" ? SHOW : film(id)),
    streams: (id) => { requested.push(id); return streams(id); },
    played: [], saved, requested, playerOpen: false,
  };
  addressChanges.length = 0;
  return globalThis.linkFixture;
}

/** A Detail overlay in the document, on the TV layer or not, with the address set to `hash`. */
function overlay(hash, { tv = false } = {}) {
  location.hash = hash;
  dom.document.documentElement.classList.toggle("tv", tv);
  dom.document.activeElement = dom.document.body;
  const host = dom.document.createElement("div");
  dom.document.body.appendChild(host);
  return host;
}

function cleanUp(host) {
  closeDetail();
  host.remove();
  dom.document.activeElement = dom.document.body;
}

/** Press the control `selector` names, as a click or OK on it would. */
async function press(host, selector) {
  const control = host.querySelector(selector);
  assert.ok(control, `${selector} is on screen`);
  await handleDetailClick(control);
  await flush();
}

const playButton = (host) => host.querySelector('[data-action="play-best"]');
const focusedIn = (host) => (host.contains(dom.document.activeElement) ? dom.document.activeElement : null);

test("a link for a title reads only its own route, and only when the route carries something", () => {
  assert.equal(detailLinkOf({ name: "detail", type: "movie", id: "tt5" }, "movie", "tt5"), null, "a plain open is not a link");
  assert.equal(detailLinkOf({ name: "detail", type: "movie", id: "tt5", startSeconds: 90 }, "movie", "tt6"), null);
  assert.equal(detailLinkOf({ name: "home" }, "movie", "tt5"), null);
  assert.deepEqual(detailLinkOf({ name: "detail", type: "movie", id: "tt5", play: true }, "movie", "tt5"),
    { season: null, episode: null, startSeconds: null, play: true });
  assert.deepEqual(detailLinkOf({ name: "detail", type: "series", id: "tt9", season: 2, episode: 3, startSeconds: 90 }, "series", "tt9"),
    { season: 2, episode: 3, startSeconds: 90, play: false });
});

test("a series link opens its episode, lands on Play once it can play, and never starts playback", async () => {
  const arrive = deferred();
  const f = fixture({ streams: () => arrive.promise });
  const host = overlay("#/watch/series/tt9?s=2&e=3&t=90&play=1");
  try {
    await openDetail(host, [], "series", "tt9"); await flush();
    assert.deepEqual(f.requested, ["tt9:2:3"], "only the linked episode's sources are asked for");
    assert.match(host.innerHTML, /Episode 2\.3/);
    assert.match(host.innerHTML, /data-action="close-episode"/, "the episode opens on its own page");
    assert.equal(focusedIn(host), null, "nothing to land on while Play is still finding a source");

    arrive.resolve(sourcesFor("tt9:2:3")); await flush();
    const play = playButton(host);
    assert.ok(play, "Play is ready");
    assert.equal(dom.document.activeElement, play, "the page lands on Play");
    assert.match(play.textContent, /Play from 1:30/);
    assert.equal(play.getAttribute("aria-label"), "Play from 1 minute 30 seconds");
    assert.equal(f.played.length, 0, "a link never starts playback by itself");
  } finally {
    cleanUp(host);
  }
});

test("pressing Play starts at the link's time once, and the address forgets the time", async () => {
  const f = fixture({ saved: { "tt9:2:3": 600 } });
  const host = overlay("#/watch/series/tt9?s=2&e=3&t=90&play=1");
  try {
    await openDetail(host, [], "series", "tt9"); await flush();
    assert.match(playButton(host).textContent, /Play from 1:30/, "the link's time wins over a saved place");

    await press(host, '[data-action="play-best"]');
    assert.equal(f.played.length, 1);
    assert.equal(f.played[0].url, "https://media.invalid/tt9:2:3");
    assert.equal(f.played[0].options.startSeconds, 90);
    assert.deepEqual(addressChanges, ["#/watch/series/tt9?s=2&e=3"], "a refresh opens the episode without the used time");

    const play = playButton(host);
    assert.doesNotMatch(play.textContent, /Play from/, "the button no longer offers the used time");
    assert.match(play.textContent, /Resume · 10:00/);
    assert.equal(play.getAttribute("aria-label"), null);

    await press(host, '[data-action="play-best"]');
    assert.equal(f.played[1].options.startSeconds, undefined, "the next press resumes as usual");

    // The page is drawn again from the address, as an add-on reload does: same episode, no used time.
    await openDetail(host, [], "series", "tt9"); await flush();
    assert.match(host.innerHTML, /Episode 2\.3/);
    assert.doesNotMatch(playButton(host).textContent, /Play from/);
  } finally {
    cleanUp(host);
  }
});

test("the link's time belongs to its episode, and the series page keeps offering it until it is used", async () => {
  const f = fixture();
  const host = overlay("#/watch/series/tt9?s=2&e=3&t=90");
  try {
    await openDetail(host, [], "series", "tt9"); await flush();
    await press(host, '[data-action="close-episode"]');
    const hero = host.querySelector(".btn-primary");
    assert.equal(hero.dataset.videoId, "tt9:2:3", "the series page's Play goes to the linked episode");
    assert.match(hero.textContent, /Play S2E3 from 1:30/);

    await press(host, '[data-action="open-episode"][data-video-id="tt9:2:4"]');
    assert.doesNotMatch(playButton(host).textContent, /Play from/, "another episode has no link time");
    await press(host, '[data-action="play-best"]');
    assert.equal(f.played[0].options.startSeconds, undefined);
    assert.deepEqual(addressChanges, []);

    await press(host, '[data-action="close-episode"]');
    await press(host, '.btn-primary[data-action="open-episode"]');
    assert.match(playButton(host).textContent, /Play from 1:30/);
    await press(host, '[data-action="play-best"]');
    assert.equal(f.played[1].url, "https://media.invalid/tt9:2:3");
    assert.equal(f.played[1].options.startSeconds, 90);

    await press(host, '[data-action="close-episode"]');
    assert.doesNotMatch(host.querySelector(".btn-primary").textContent, /from 1:30/, "once used, the series page is as usual");
  } finally {
    cleanUp(host);
  }
});

test("a source row or a quality pick from the linked episode also starts at the link's time", async () => {
  const routes = [
    ['[data-action="toggle-sources"]', '[data-action="play-stream"]'],
    ['[data-action="toggle-picker"]', '[data-action="picker-tier"]', '[data-action="play-variant"]'],
  ];
  for (const presses of routes) {
    const f = fixture();
    const host = overlay("#/watch/series/tt9?s=2&e=3&t=90");
    try {
      await openDetail(host, [], "series", "tt9"); await flush();
      for (const selector of presses) await press(host, selector);
      assert.equal(f.played.length, 1, presses.at(-1));
      assert.equal(f.played[0].options.startSeconds, 90, presses.at(-1));
      assert.deepEqual(addressChanges, ["#/watch/series/tt9?s=2&e=3"]);
    } finally {
      cleanUp(host);
    }
  }
});

test("rolling on into the linked episode from the one before is not a press of Play, so it starts as usual", async () => {
  const f = fixture();
  const host = overlay("#/watch/series/tt9?s=2&e=3&t=90");
  try {
    await openDetail(host, [], "series", "tt9"); await flush();
    await press(host, '[data-action="close-episode"]');
    await press(host, '[data-action="open-episode"][data-video-id="tt9:2:2"]');
    await press(host, '[data-action="play-best"]');
    assert.equal(f.played[0].options.startSeconds, undefined);
    f.played[0].options.onSourceOutcome(f.played[0].url, { kind: "played", width: 1920, height: 1080 });
    f.played[0].options.onNextEpisode();
    await flush();
    assert.equal(f.played[1].url, "https://media.invalid/tt9:2:3");
    assert.equal(f.played[1].options.startSeconds, undefined, "the next episode starts from its own place, not mid-scene");
    assert.deepEqual(addressChanges, ["#/watch/series/tt9?s=2&e=3"], "and the link's time is spent");
    assert.doesNotMatch(playButton(host).textContent, /Play from/);
  } finally {
    cleanUp(host);
  }
});

test("a link to an episode the title does not list opens the series page as usual, without the time", async () => {
  const f = fixture();
  const host = overlay("#/watch/series/tt9?s=7&e=1&t=90&play=1");
  try {
    await openDetail(host, [], "series", "tt9"); await flush();
    assert.deepEqual(f.requested, [], "no episode is opened");
    assert.doesNotMatch(host.innerHTML, /data-action="close-episode"/);
    const hero = host.querySelector(".btn-primary");
    assert.match(hero.textContent, /Play S1E1/);
    assert.doesNotMatch(host.innerHTML, /from 1:30/);
    assert.equal(dom.document.activeElement, hero, "the page still lands on its Play");
    assert.equal(f.played.length, 0);
  } finally {
    cleanUp(host);
  }
});

test("a film link offers its time on Play and passes it to the player", async () => {
  const f = fixture();
  const host = overlay("#/watch/movie/tt5?t=3725");
  try {
    await openDetail(host, [], "movie", "tt5"); await flush();
    const play = playButton(host);
    assert.equal(dom.document.activeElement, play);
    assert.match(play.textContent, /Play from 1:02:05/);
    assert.equal(play.getAttribute("aria-label"), "Play from 1 hour 2 minutes");
    await press(host, '[data-action="play-best"]');
    assert.equal(f.played[0].options.startSeconds, 3725);
    assert.deepEqual(addressChanges, ["#/detail/movie/tt5"]);
  } finally {
    cleanUp(host);
  }
});

test("a plain open is unchanged: no time, no address change, and off the TV focus stays put", async () => {
  const f = fixture({ saved: { tt5: 75 } });
  const host = overlay("#/detail/movie/tt5");
  try {
    await openDetail(host, [], "movie", "tt5"); await flush();
    assert.equal(focusedIn(host), null);
    assert.match(playButton(host).textContent, /Resume · 1:15/);
    await press(host, '[data-action="play-best"]');
    assert.equal(f.played[0].options.startSeconds, undefined);
    assert.deepEqual(addressChanges, []);
  } finally {
    cleanUp(host);
  }
});

test("a link for another title is ignored", async () => {
  const f = fixture();
  const host = overlay("#/watch/movie/tt5?t=90");
  try {
    await openDetail(host, [], "movie", "tt6"); await flush();
    assert.doesNotMatch(host.innerHTML, /Play from/);
    await press(host, '[data-action="play-best"]');
    assert.equal(f.played[0].options.startSeconds, undefined);
  } finally {
    cleanUp(host);
  }
});

test("the viewer's own key press, tap or controller choice while sources load keeps their place", async () => {
  const acts = {
    "a key press": () => dom.document.dispatchEvent(keydown("ArrowDown")),
    "a tap": () => dom.document.dispatchEvent(new FakeEvent("pointerdown", { bubbles: true })),
    // A game controller's choose clicks the focused control without a key or pointer event.
    "a controller choice": (share) => handleDetailClick(share),
  };
  for (const [name, act] of Object.entries(acts)) {
    const arrive = deferred();
    fixture({ streams: () => arrive.promise });
    const host = overlay("#/watch/movie/tt5?t=90&play=1");
    try {
      await openDetail(host, [], "movie", "tt5"); await flush();
      const share = host.querySelector('[data-action="share"]');
      share.focus();
      await act(share);
      arrive.resolve(sourcesFor("tt5")); await flush();
      assert.equal(dom.document.activeElement, share, `${name}: focus stays where the viewer put it`);
      assert.match(playButton(host).textContent, /Play from 1:30/, "the time is still offered");
    } finally {
      cleanUp(host);
    }
  }
});

/** Move focus to `node` from `from` (null: from nothing) as a browser does, with its focusin event. */
function focusFrom(node, from) {
  node.focus();
  node.dispatchEvent(new FakeEvent("focusin", { bubbles: true, relatedTarget: from }));
}

test("a game controller's move while sources load keeps the viewer's place", async () => {
  for (const tv of [false, true]) {
    const arrive = deferred();
    fixture({ streams: () => arrive.promise });
    const host = overlay("#/watch/movie/tt5?t=90&play=1", { tv });
    try {
      await openDetail(host, [], "movie", "tt5"); await flush();
      // The first press finds nothing focused and only seats focus; the next moves it. The Gamepad API sends no
      // key or pointer event, so the focus change is all the page sees.
      const share = host.querySelector('[data-action="share"]');
      const library = host.querySelector('[data-action="toggle-library"]');
      focusFrom(share, null);
      focusFrom(library, share);
      arrive.resolve(sourcesFor("tt5")); await flush();
      // On the TV the redraw puts the remote back on the same control, a new button for the same action.
      assert.equal(dom.document.activeElement.dataset.action, "toggle-library", `${tv ? "TV" : "browser"}: focus stays where the viewer moved it`);
      assert.match(playButton(host).textContent, /Play from 1:30/, "the time is still offered");
    } finally {
      cleanUp(host);
    }
  }
});

test("on a TV the remote lands on Play once it can play, even after the remote layer seated focus elsewhere", async () => {
  const arrive = deferred();
  const f = fixture({ streams: () => arrive.promise });
  const host = overlay("#/watch/series/tt9?s=2&e=3&play=1", { tv: true });
  try {
    await openDetail(host, [], "series", "tt9"); await flush();
    // The remote layer seats focus on the first control it finds (here Episodes) without a key press: from nothing,
    // or from the wordmark it held while the app first painted.
    const brand = dom.document.createElement("a");
    brand.setAttribute("class", "brand");
    dom.document.body.appendChild(brand);
    focusFrom(brand, null);
    focusFrom(host.querySelector('[data-action="close-episode"]'), brand);
    brand.remove();
    arrive.resolve(sourcesFor("tt9:2:3")); await flush();
    assert.equal(dom.document.activeElement, playButton(host));
    assert.match(playButton(host).textContent, /Watch/, "no time, so the usual words");
    assert.equal(f.played.length, 0);
  } finally {
    cleanUp(host);
  }
});

test("Play is not focused under an open player", async () => {
  const arrive = deferred();
  const f = fixture({ streams: () => arrive.promise });
  const host = overlay("#/watch/movie/tt5?play=1");
  try {
    await openDetail(host, [], "movie", "tt5"); await flush();
    f.playerOpen = true;
    arrive.resolve(sourcesFor("tt5")); await flush();
    assert.equal(focusedIn(host), null);
  } finally {
    cleanUp(host);
  }
});

test("a link opens through the same title page path as any other open, for the active profile", async () => {
  const { readFileSync } = await import("node:fs");
  const main = readFileSync(new URL("../main.ts", import.meta.url), "utf8");
  const opens = main.match(/openDetail\(/g) ?? [];
  assert.equal(opens.length, 1, "one way onto the title page");
  const start = main.indexOf('case "detail": {');
  const end = main.indexOf("\n    }", start);
  assert.ok(start >= 0 && end > start, "Detail route is present");
  assert.match(main.slice(start, end), /await openDetail\(host, addons, route\.type, route\.id, undefined, liveChannelLookup\(route\.type, route\.id\), focused, mix, resume, search, queue\);/);
});

test("a guarded link lands on the manual chooser and retains its time until a viewer picks a source", async () => {
  const f = fixture({ streams: async id => [{ ...sourcesFor(id)[0], streams: [{ url: "https://media.invalid/sd", name: "480p" }] }] });
  f.checks = { guardAutoQuality: true };
  const host = overlay("#/watch/movie/tt5?t=95&play=1", { tv: true });
  try {
    await openDetail(host, [], "movie", "tt5"); await flush();
    assert.equal(playButton(host), null);
    assert.equal(focusedIn(host), host.querySelector('[data-action="toggle-sources"]'));
    await press(host, '[data-action="toggle-sources"]');
    assert.deepEqual(addressChanges, []);
    assert.equal(f.played.length, 0);
    await press(host, '[data-action="play-stream"]');
    assert.equal(f.played[0].options.startSeconds, 95);
    assert.equal(addressChanges.length, 1);
  } finally { cleanUp(host); }
});
