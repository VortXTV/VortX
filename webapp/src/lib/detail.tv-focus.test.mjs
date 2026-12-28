import { Storage } from "./auth-adoption.fixtures.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { existsSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

// The TV remote's place on the Detail overlay (LG and Samsung TV builds). Every press rebuilds the overlay's
// markup, so the focused button is replaced; the overlay puts focus back on the same control, or on the one the
// press opened, instead of leaving tvnav to seat it on the overlay's first button. The real Detail view renders
// into a small DOM; only transport, storage and the player are fixtures, as in detail.sources.test.mjs.
const mocks = {
  "../lib/addon": `export const fetchMeta=(a,t,id)=>globalThis.tvFocusFixture.meta(id);
    export const fetchStreams=(a,t,id)=>globalThis.tvFocusFixture.streams(id);
    export async function fetchSimilar(_title, _addons, request) {
      const items = await (globalThis.tvFocusFixture.similar ?? []);
      request?.admitted?.({ current: () => true, aliases: id => [id] });
      return items;
    } export const fetchSubtitles=async()=>[];`,
  "../lib/player": `export const play=async(url)=>{globalThis.tvFocusFixture.played.push(url);}; export const currentPlayToken=()=>1; export const setSkipSegments=()=>{};
    export const close=()=>{}; export const isPlayerOpen=()=>false;`,
  "../lib/desktop": `export const isDesktop=()=>false; export const nativePlaybackOwned=()=>false;`,
  "../lib/nativePlayer": `export const playNative=async()=>{}; export const releaseNative=()=>{};`,
  "../lib/store": `export const installedUrls=()=>globalThis.tvFocusFixture.allowed??[];
    export const captureProgressAdmission=()=>{
      const owner=globalThis.tvFocusFixture.account;
      return ()=>owner===globalThis.tvFocusFixture.account;
    };
    export const cwPosition=()=>0; export const completedMovieIds=()=>null; export const completedEpisodeIds=(series,ids)=>new Set(ids.filter(id=>globalThis.tvFocusFixture.finished?.[series]?.includes(id)));
    export const cwProgressForEpisodes=ids=>ids.map(id=>globalThis.tvFocusFixture.progress?.[id]??0); export const cwResumeId=()=>globalThis.tvFocusFixture.resume??null;
    export const inLibrary=()=>false; export const toggleLibrary=()=>{};
    export const hasNativeAccountProjection=()=>false; export const canEditAccountWatchlist=()=>false;
    export const inAccountWatchlist=()=>false; export const setAccountWatchlist=()=>false;`,
  "../lib/settings": `const base={useAddonOrder:true,hideWords:"",requireWords:"",safetyFilter:"off",audioLang:"en"};
    export const getSettings=()=>({...base,...(globalThis.tvFocusSettings??{})});
    export const updateSettings=(patch)=>{globalThis.tvFocusSettings={...(globalThis.tvFocusSettings??{}),...patch};};`,
  "../lib/trailer": `export const resolveBackendTrailer=async()=>globalThis.tvFocusFixture.trailer ?? null; export const userTrailerLang=()=>"en";`,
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
const { openDetail, closeDetail, handleDetailClick } = await import("../views/detail.ts");
const { activeProfile } = await import("./profiles.ts");
const flush = () => new Promise((resolve) => setImmediate(resolve));

const titled = (base, titles) => ({ transportUrl: base, addonName: base,
  streams: titles.map((name, i) => ({ url: `https://media.invalid/${base}/${i}`, name })) });
const movie = (id) => ({ id, type: "movie", name: id });
const SOURCES = [titled("a", ["Film 2160p DV HEVC", "Film 1080p HDR10 x264"]), titled("b", ["Film 1080p x265", "Film 720p"])];

/** A Detail overlay in the document, with the TV layer on or off. */
async function overlay({ tv = true, streams = async () => SOURCES } = {}) {
  globalThis.tvFocusFixture = { meta: async (id) => movie(id), streams, played: [] };
  globalThis.tvFocusSettings = {};
  dom.document.documentElement.classList.toggle("tv", tv);
  const host = dom.document.createElement("div");
  dom.document.body.appendChild(host);
  return host;
}

/** Focus the control `selector` names, as the remote's arrows would, and press OK on it. */
async function press(host, selector) {
  const control = host.querySelector(selector);
  assert.ok(control, `${selector} is on screen`);
  control.focus();
  await handleDetailClick(control);
  await flush();
}

/** The focused control's data, or null when focus is not on a control in the overlay. */
function focused(host) {
  const active = dom.document.activeElement;
  return active && host.contains(active) ? active.dataset : null;
}

function cleanUp(host) {
  closeDetail();
  host.remove();
  dom.document.activeElement = dom.document.body;
}

test("a TV keeps focus across separate order controls and expansion", async () => {
  const host = await overlay({ streams: async () => [
    titled("a", ["1080p", "720p", "480p", "360p", "1080p uncached"]),
    titled("b", ["720p"]),
  ] });
  try {
    await openDetail(host, [], "movie", "tt1"); await flush();
    await press(host, '[data-action="toggle-sources"]');
    await press(host, '[data-action="source-separate"]');
    assert.deepEqual(focused(host), { action: "source-separate" });
    await press(host, '[data-action="source-other-sort"][data-sort="size"]');
    assert.deepEqual(focused(host), { action: "source-other-sort", sort: "size" });
    for (let i = 0; i < 2; i++) {
      await press(host, '[data-action="source-limit"]');
      assert.deepEqual(focused(host), { action: "source-limit" });
    }
  } finally { cleanUp(host); }
});

test("on a TV each source list press keeps the remote on that control, or on what it opened", async () => {
  const host = await overlay();
  try {
    await openDetail(host, [], "movie", "tt1"); await flush();
    await press(host, '[data-action="toggle-sources"]');
    assert.deepEqual(focused(host), { action: "toggle-sources" }, "the Sources button keeps focus as it opens the list");

    await press(host, '[data-action="source-sort"][data-sort="size"]');
    assert.deepEqual(focused(host), { action: "source-sort", sort: "size" });

    await press(host, '[data-action="quick-menu"][data-menu="range"]');
    assert.deepEqual(focused(host), { action: "quick-pick", menu: "range", facet: "" },
      "opening Range lands on its chosen choice, All ranges");
    await press(host, '[data-action="quick-pick"][data-menu="range"][data-facet="dv"]');
    assert.deepEqual(focused(host), { action: "quick-menu", menu: "range" }, "a pick returns to the Range chip");

    await press(host, '[data-action="quick-menu"][data-menu="range"]');
    assert.deepEqual(focused(host), { action: "quick-pick", menu: "range", facet: "dv" }, "and reopening it lands on Dolby Vision");
    await press(host, '[data-action="quick-menu"][data-menu="codec"]');
    assert.deepEqual(focused(host), { action: "quick-pick", menu: "codec", facet: "" });
    await press(host, '[data-action="quick-menu"][data-menu="codec"]');
    assert.deepEqual(focused(host), { action: "quick-menu", menu: "codec" }, "closing the choices keeps the chip");

    await press(host, '[data-action="quick-reset"]');
    assert.deepEqual(focused(host), { action: "quick-menu", menu: "range" }, "Reset goes away, so focus moves to Range");

    await press(host, '[data-action="filter"][data-base="b"]');
    assert.deepEqual(focused(host), { action: "filter", base: "b" });
  } finally {
    cleanUp(host);
  }
});

test("on a TV the page buttons keep their place, and a disabled one hands focus to its neighbour", async () => {
  const many = titled("a", Array.from({ length: 90 }, (_, i) => `Film ${i} 1080p`));
  const host = await overlay({ streams: async () => [many] });
  try {
    await openDetail(host, [], "movie", "tt1"); await flush();
    await press(host, '[data-action="toggle-sources"]');
    await press(host, '[data-action="source-page"][data-page="1"]');
    assert.match(host.innerHTML, /Sources 41\u201380 of 90/);
    assert.deepEqual(focused(host), { action: "source-page", page: "2" }, "Next stays focused for the next press");
    await press(host, '[data-action="source-page"][data-page="2"]');
    assert.match(host.innerHTML, /Sources 81\u201390 of 90/);
    assert.deepEqual(focused(host), { action: "source-page", page: "1" }, "the last page disables Next, so Previous takes focus");
  } finally {
    cleanUp(host);
  }
});

test("on a TV the Quality picker lands on the first release of a flavour and goes back to that flavour", async () => {
  const host = await overlay();
  try {
    await openDetail(host, [], "movie", "tt1"); await flush();
    await press(host, '[data-action="toggle-picker"]');
    assert.deepEqual(focused(host), { action: "toggle-picker" });
    await press(host, '[data-action="picker-tier"][data-tier="1080p"]');
    assert.equal(focused(host)?.action, "play-variant", "the flavour's releases take focus");
    await press(host, '[data-action="picker-back"]');
    assert.deepEqual(focused(host), { action: "picker-tier", tier: "1080p" });
  } finally {
    cleanUp(host);
  }
});

test("on a TV sources arriving later keep the remote where it is", async () => {
  let arrive;
  const host = await overlay({ streams: () => new Promise((resolve) => { arrive = resolve; }) });
  try {
    await openDetail(host, [], "movie", "tt1"); await flush();
    assert.match(host.innerHTML, /Finding the best source/);
    const share = host.querySelector('[data-action="share"]');
    assert.ok(share, "Share shows while sources load");
    share.focus();
    arrive(SOURCES); await flush();
    assert.match(host.innerHTML, /data-action="play-best"/, "the sources arrived and the overlay drew again");
    assert.deepEqual(focused(host), { action: "share" });
  } finally {
    cleanUp(host);
  }
});

test("off the TV the overlay never moves focus itself", async () => {
  const host = await overlay({ tv: false });
  try {
    await openDetail(host, [], "movie", "tt1"); await flush();
    await press(host, '[data-action="toggle-sources"]');
    await press(host, '[data-action="quick-menu"][data-menu="range"]');
    assert.equal(focused(host), null, "the browser build is unchanged");
  } finally {
    cleanUp(host);
  }
});

function search(host, text) {
  const field = host.querySelector('input.source-query');
  assert.ok(field, "search is reachable in the source list");
  assert.equal(field.getAttribute("aria-label"), "Search sources");
  field.focus();
  field.value = text;
  field.dispatchEvent(new FakeEvent("input", { bubbles: true }));
  assert.equal(document.activeElement, field);
  assert.equal(host.querySelector('input.source-query'), field, "typing keeps the editing node");
  return field;
}

for (const tv of [true, false]) {
  test(`source query keeps editing focus and exact explicit playback on ${tv ? "TV" : "web"}`, async () => {
    let calls = 0;
    const host = await overlay({ tv, streams: async () => { calls++; return SOURCES; } });
    globalThis.tvFocusSettings.showSourceExplanations = true;
    try {
      await openDetail(host, [], "movie", "tt1"); await flush();
      await press(host, '[data-action="toggle-sources"]');
      const stale = host.querySelector(".stream");
      const field = search(host, "a 1080p");
      assert.match(host.querySelector("#source-search-help").textContent, /a… and 1080p…/);
      assert.match(host.textContent, /Every word must match/);
      assert.equal(host.querySelector(".source-count").textContent, "1 of 4 sources");
      assert.equal(host.querySelectorAll(".stream").length, 1);
      assert.match(host.querySelector(".stream").textContent, /1080p HDR10/);
      assert.equal(calls, 1);
      assert.deepEqual(globalThis.tvFocusFixture.played, []);
      await handleDetailClick(stale);
      assert.deepEqual(globalThis.tvFocusFixture.played, [], "a detached row cannot play a different result");
      const escape = keydown("Escape");
      field.dispatchEvent(escape);
      assert.ok(escape.propagationStopped, "clearing the query does not close Detail");
      assert.equal(field.value, "");
      assert.equal(host.querySelectorAll(".stream").length, 4);
      search(host, "dolby vision 4k");
      await press(host, '[data-action="quick-menu"][data-menu="codec"]');
      assert.ok(host.querySelector("#source-search-help").textContent.includes("(dv or dovi or dolbyvision) and (4k or 2160 or 2160p)"));
      assert.equal(host.querySelector('input.source-query').value, "dolby vision 4k");
      assert.match(host.textContent, /HEVC \/ H.265 \(1\)/);
      await press(host, '[data-action="quick-pick"][data-facet="hevc"]');
      search(host, "nobody");
      assert.equal(host.querySelector(".source-count").textContent, "0 of 4 sources");
      assert.match(host.textContent, /No sources match/);
      await press(host, '[data-action="clear-source-search"]');
      assert.equal(document.activeElement, host.querySelector('input.source-query'));
      assert.equal(host.querySelectorAll(".stream").length, 2, "Clear keeps the codec");
      search(host, "1080p");
      await press(host, '[data-action="quick-reset"]');
      assert.equal(host.querySelectorAll(".stream").length, 4, "Reset clears the query and codec");
      search(host, "a 1080p");
      await press(host, ".stream");
      assert.deepEqual(globalThis.tvFocusFixture.played, ["https://media.invalid/a/1"]);
    } finally {
      cleanUp(host);
    }
  });
}

test("all search terms narrow the list after saved Any and Hide, with independent counts even in Show them", async () => {
  const host = await overlay({ tv: false });
  globalThis.tvFocusSettings = { requireWords: "2160p, 1080p", hideWords: "HDR10", showSourceExplanations: true };
  try {
    await openDetail(host, [], "movie", "tt1"); await flush();
    await press(host, '[data-action="toggle-sources"]');
    assert.match(host.textContent, /2 of 4 sources pass your saved filters/);
    assert.match(host.textContent, /any required term/i);
    assert.match(host.textContent, /Hide takes priority/);
    assert.equal(host.querySelectorAll(".stream").length, 2);
    search(host, "a 1080p");
    assert.equal(host.querySelector(".source-count").textContent, "0 of 2 sources");
    await press(host, '[data-action="show-filtered"]');
    assert.equal(host.querySelector(".source-count").textContent, "1 of 4 sources");
    assert.match(host.textContent, /2 of 4 sources pass your saved filters/);
    assert.ok(host.querySelector(".stream .qtag-filtered"));
    await press(host, '[data-action="play-best"]');
    assert.deepEqual(globalThis.tvFocusFixture.played, ["https://media.invalid/a/0"]);
    globalThis.tvFocusSettings = { requireWords: "[", hideWords: "2160p|720p", keywordsAreRegex: true, showSourceExplanations: true };
    await openDetail(host, [], "movie", "tt2"); await flush();
    await press(host, '[data-action="toggle-sources"]');
    assert.match(host.textContent, /Invalid patterns are ignored/);
    assert.doesNotMatch(host.textContent, /any required term/i);
    assert.equal(host.querySelector(".source-count").textContent, "2 of 2 sources");
  } finally {
    cleanUp(host);
  }
});

test("a query resets paging, survives a refresh and cannot reach a replacement episode", async () => {
  const many = titled("a", Array.from({ length: 92 }, (_, i) => i < 55 ? "Film 1080p" : "Film 720p"));
  const host = await overlay({ streams: async () => [many] });
  globalThis.tvFocusFixture.meta = async id => ({ id, type: "series", name: "Show", videos: [1, 2].map(episode =>
    ({ id: id + ":1:" + episode, season: 1, episode, title: "Episode " + episode })) });
  try {
    await openDetail(host, [], "series", "tt1"); await flush();
    await press(host, '[data-action="open-episode"][data-video-id="tt1:1:1"]');
    await press(host, '[data-action="toggle-sources"]');
    await press(host, '[data-action="source-page"][data-page="1"]');
    search(host, "1080p");
    assert.match(host.textContent, /Sources 1–40 of 55/);
    await press(host, '[data-action="refresh-sources"]');
    const staleField = host.querySelector('input.source-query');
    assert.equal(staleField.value, "1080p");
    await press(host, '[data-action="close-episode"]');
    await press(host, '[data-action="open-episode"][data-video-id="tt1:1:2"]');
    await press(host, '[data-action="toggle-sources"]');
    staleField.value = "720p";
    staleField.dispatchEvent(new FakeEvent("input", { bubbles: true }));
    assert.equal(host.querySelector('input.source-query').value, "");
    assert.equal(host.querySelector(".source-count").textContent, "92 of 92 sources");
    assert.deepEqual(globalThis.tvFocusFixture.played, []);
  } finally {
    cleanUp(host);
  }
});

for (const tv of [true, false]) {
  test(`late series results leave episode sources and focus in place (tv=${tv})`, async () => {
    const many = titled("a", Array.from({ length: 817 }, (_, i) => `Episode ${i} 1080p`));
    const host = await overlay({ tv, streams: async () => [many] });
    const fixture = globalThis.tvFocusFixture;
    fixture.meta = async id => ({ id, type: "series", name: "Show", videos: [
      { id: id + ":1:1", season: 1, episode: 1, title: "Episode 1" },
    ] });
    let trailer, similar;
    fixture.trailer = new Promise(resolve => { trailer = resolve; });
    fixture.similar = new Promise(resolve => { similar = resolve; });
    try {
      await openDetail(host, [], "series", "tt1"); await flush();
      await press(host, '[data-action="open-episode"][data-video-id="tt1:1:1"]');
      await press(host, '[data-action="toggle-sources"]');
      const field = search(host, "1080p");
      const stream = host.querySelector(".stream");
      assert.ok(stream);
      if (tv) stream.focus();
      for (const arrive of [() => trailer("https://media.invalid/trailer.mp4"), () => similar([movie("tt2")])]) {
        arrive(); await flush();
        assert.ok(host.querySelector(".stream") === stream, "the episode list was not replaced");
        assert.ok(host.querySelector("input.source-query") === field);
        assert.equal(field.value, "1080p");
        assert.ok(document.activeElement === (tv ? stream : field));
        assert.equal(host.querySelector(".trailer-chip"), null);
        assert.equal(host.querySelector(".detail-rail"), null);
      }
      await press(host, '[data-action="close-episode"]');
      assert.ok(host.querySelector(".trailer-chip"));
      assert.ok(host.querySelector(".detail-rail"));
      assert.deepEqual(fixture.played, []);
    } finally {
      cleanUp(host);
    }
  });
}

test("a late metadata repaint restores the field and selection without applying a detached edit", async () => {
  const host = await overlay({ tv: false });
  let finish;
  globalThis.tvFocusFixture.similar = new Promise(resolve => { finish = resolve; });
  dom.FakeElement.prototype.setSelectionRange = function (start, end) {
    this.selectionStart = start;
    this.selectionEnd = end;
  };
  try {
    await openDetail(host, [], "movie", "tt1"); await flush();
    await press(host, '[data-action="toggle-sources"]');
    const previous = search(host, "1080p");
    previous.selectionStart = 1;
    previous.selectionEnd = 3;
    finish([movie("tt2")]); await flush();
    const field = host.querySelector(".source-query");
    assert.notEqual(field, previous);
    assert.equal(document.activeElement, field);
    assert.deepEqual([field.value, field.selectionStart, field.selectionEnd], ["1080p", 1, 3]);
    previous.value = "720p";
    previous.dispatchEvent(new FakeEvent("input"));
    assert.equal(host.querySelector(".source-count").textContent, "2 of 4 sources");
    assert.deepEqual(globalThis.tvFocusFixture.played, []);
  } finally {
    delete dom.FakeElement.prototype.setSelectionRange;
    cleanUp(host);
  }
});

test("a changed saved filter cannot redirect a visible search result to another file", async () => {
  const host = await overlay();
  try {
    await openDetail(host, [], "movie", "tt1"); await flush();
    await press(host, '[data-action="toggle-sources"]');
    search(host, "film");
    assert.match(host.querySelector(".stream").textContent, /2160p/);
    globalThis.tvFocusSettings = { hideWords: "2160p" };
    await press(host, ".stream");
    assert.deepEqual(globalThis.tvFocusFixture.played, []);
  } finally {
    cleanUp(host);
  }
});

test("two groups with the same base and index keep the second result's exact file", async () => {
  const groups = ["first", "second"].map(name => ({
    ...titled(name, ["Film 1080p"]), transportUrl: "same-base",
  }));
  const host = await overlay({ streams: async () => groups });
  try {
    await openDetail(host, [], "movie", "tt1"); await flush();
    await press(host, '[data-action="toggle-sources"]');
    search(host, "film");
    const rows = host.querySelectorAll(".stream");
    assert.equal(rows.length, 2);
    assert.equal(rows[0].dataset.base, rows[1].dataset.base);
    assert.equal(rows[0].dataset.index, rows[1].dataset.index);
    await handleDetailClick(rows[1]);
    assert.deepEqual(globalThis.tvFocusFixture.played, ["https://media.invalid/second/0"]);
    search(host, "second");
    assert.equal(host.querySelectorAll(".stream").length, 1);
    await handleDetailClick(rows[1]);
    assert.equal(globalThis.tvFocusFixture.played.length, 1, "the old second row has been detached");
    await press(host, ".stream");
    assert.equal(globalThis.tvFocusFixture.played[1], "https://media.invalid/second/0");
  } finally {
    cleanUp(host);
  }
});

test("typing after a saved-filter change refreshes counts and hidden labels in the selected add-on", async () => {
  const host = await overlay();
  try {
    await openDetail(host, [], "movie", "tt1"); await flush();
    await press(host, '[data-action="toggle-sources"]');
    await press(host, '[data-action="filter"][data-base="a"]');
    const field = search(host, "1080p");
    globalThis.tvFocusSettings = { hideWords: "2160p" };
    field.value = "2160p";
    field.dispatchEvent(new FakeEvent("input"));
    assert.equal(host.querySelector(".source-count").textContent, "0 of 3 sources");
    assert.equal(host.querySelector(".stream"), null);
    assert.match(host.textContent, /3 of 4 sources pass/);
    await press(host, '[data-action="show-filtered"]');
    assert.ok(host.querySelector(".stream .qtag-filtered"));
    assert.equal(host.querySelector(".source-count").textContent, "1 of 4 sources");
    globalThis.tvFocusSettings = { hideWords: "1080p" };
    const next = host.querySelector(".source-query");
    next.value = "film";
    next.dispatchEvent(new FakeEvent("input"));
    assert.equal(host.querySelectorAll(".stream").length, 2);
    assert.equal(host.querySelectorAll(".stream .qtag-filtered").length, 1);
    assert.match(host.querySelector(".stream .qtag-filtered").closest(".stream").textContent, /1080p/);
    assert.deepEqual(globalThis.tvFocusFixture.played, []);
  } finally {
    cleanUp(host);
  }
});

test("a connected old host and a retired account cannot operate on a replacement list", async () => {
  const previous = await overlay();
  await openDetail(previous, [], "movie", "tt1"); await flush();
  await press(previous, '[data-action="toggle-sources"]');
  const stale = previous.querySelector(".stream");
  const host = await overlay();
  try {
    await openDetail(host, [], "movie", "tt2"); await flush();
    await press(host, '[data-action="toggle-sources"]');
    assert.equal(stale.isConnected, true);
    await handleDetailClick(stale);
    assert.deepEqual(globalThis.tvFocusFixture.played, []);
    const field = search(host, "1080p");
    const row = host.querySelector(".stream");
    globalThis.tvFocusFixture.account = "replacement";
    field.value = "2160p";
    field.dispatchEvent(new FakeEvent("input"));
    assert.equal(host.querySelector(".stream"), null);
    await handleDetailClick(row);
    assert.deepEqual(globalThis.tvFocusFixture.played, []);
  } finally {
    previous.remove();
    cleanUp(host);
  }
});

for (const [reason, retire] of Object.entries({
  profile: () => { activeProfile().id = "next"; },
  binding: () => { activeProfile().nativeBinding = "changed"; },
  owner: () => { activeProfile().badgeAccount = "changed"; },
  kids: () => { activeProfile().kids = true; },
  restricted: () => { activeProfile().restricted = true; },
  removal: () => { globalThis.tvFocusFixture.allowed = []; },
})) {
  test(`episode list drops retired ${reason} on edit or direct row click`, async () => {
    const host = await overlay();
    const profile = activeProfile();
    const saved = { ...profile };
    globalThis.tvFocusFixture.allowed = ["fixture"];
    globalThis.tvFocusFixture.meta = async id => ({ id, type: "series", name: "Show", videos: [
      { id: id + ":1:1", season: 1, episode: 1, title: "Episode 1" },
    ] });
    try {
      await openDetail(host, [{transportUrl:"fixture"}], "series", "tt1"); await flush();
      await press(host, '[data-action="open-episode"][data-video-id="tt1:1:1"]');
      await press(host, '[data-action="toggle-sources"]');
      const field = search(host, "1080p");
      const row = host.querySelector(".stream");
      retire();
      if (["kids", "binding", "profile"].includes(reason)) {
        field.value = "2160p";
        field.dispatchEvent(new FakeEvent("input"));
      }
      await handleDetailClick(row);
      assert.deepEqual(globalThis.tvFocusFixture.played, []);
      assert.equal(host.querySelector(".stream"), null);
    } finally {
      for (const key of ["nativeBinding", "kids", "badgeAccount", "restricted"]) delete profile[key];
      Object.assign(profile, saved);
      cleanUp(host);
    }
  });
}

for (const tv of [false, true]) {
  test(`112 sources expand in place and return to the source controls on ${tv ? "TV" : "web"}`, async () => {
    let calls = 0;
    const source = titled("a", Array.from({ length: 112 }, (_, i) => `Film ${i} 1080p`));
    source.addonName = "Cinema";
    const host = await overlay({ tv, streams: async () => { calls++; return [source]; } });
    try {
      await openDetail(host, [], "movie", "tt1"); await flush();
      await press(host, '[data-action="toggle-sources"]');
      search(host, "1080p");
      const more = '[data-action="source-more"]';
      const stale = host.querySelector(more);
      assert.ok(stale);
      assert.match(stale.textContent, /Show more from Cinema/);
      assert.match(host.textContent, /40 of 112 shown/);
      await press(host, more);
      assert.equal(host.querySelectorAll(".stream").length, 80);
      assert.equal(focused(host).index, "40");
      assert.match(host.textContent, /80 of 112 shown/);
      assert.ok(host.querySelector('[data-action="source-page"][data-page="1"]'));
      await handleDetailClick(stale);
      assert.equal(host.querySelectorAll(".stream").length, 80);
      await press(host, more);
      assert.equal(focused(host).index, "80");
      assert.equal(host.querySelectorAll(".stream").length, 112);
      assert.equal(host.querySelector(more), null);
      assert.match(host.querySelector(".source-return").textContent, /112 of 112 shown/);
      assert.equal(host.querySelector(".source-pagination"), null, "all matches are already on screen");
      const controls = host.querySelector(".source-search");
      let scrolled = false;
      controls.scrollIntoView = options => { scrolled = options.block === "start"; };
      await press(host, '[data-action="source-top"]');
      assert.ok(scrolled);
      assert.equal(focused(host).action, "source-sort");
      assert.equal(host.querySelector(".source-query").value, "1080p");
      assert.equal(host.querySelectorAll(".stream").length, 112);
      assert.equal(calls, 1);
      assert.deepEqual(globalThis.tvFocusFixture.played, []);
      await press(host, '.stream[data-index="111"]');
      assert.deepEqual(globalThis.tvFocusFixture.played, [source.streams[111].url]);
      await press(host, '[data-action="source-fewer"]');
      assert.equal(host.querySelectorAll(".stream").length, 40);
      await press(host, '[data-action="source-page"][data-page="1"]');
      assert.match(host.textContent, /Sources 41–80 of 112/);
      assert.equal(host.querySelectorAll(".stream").length, 40);
      search(host, "noresults");
      assert.equal(host.querySelector(more), null);
      assert.equal(host.querySelector('[data-action="source-top"]'), null);
      search(host, "1080p");
      assert.equal(host.querySelectorAll(".stream").length, 40);
    } finally { cleanUp(host); }
  });
}

test("top three keeps duplicate installations and split sections independent, including the exact click", async () => {
  const titles = Array.from({ length: 12 }, (_, i) => `${i < 6 ? "Direct" : "Uncached"} 1080p ${i + 1} GB`);
  const a = titled("first", titles), b = titled("second", titles);
  for (const group of [a, b]) {
    group.transportUrl = "https://private.invalid/secret";
    group.addonName = group === a ? "Studio & Co" : "Studio &amp; Co";
  }
  const host = await overlay({ streams: async () => [a, b] });
  try {
    await openDetail(host, [], "movie", "tt1"); await flush();
    await press(host, '[data-action="toggle-sources"]');
    await press(host, '[data-action="source-separate"]');
    await press(host, '[data-action="source-sort"][data-sort="size"]');
    await press(host, '[data-action="source-limit"]');
    const more = '[data-action="source-more"]';
    const targets = host.querySelectorAll(more);
    assert.equal(targets.length, 4);
    for (const target of targets) {
      assert.doesNotMatch(target.closest(".source-addon-page").innerHTML, /private\.invalid|secret|media\.invalid/);
      assert.match(target.textContent, /Studio & Co/);
    }
    assert.match(targets[1].textContent, /Studio & Co \(2\)/);
    await handleDetailClick(targets[1]); await flush();
    const ids = () => host.querySelectorAll(".stream").map(n => n.dataset.group + "/" + n.dataset.index);
    assert.deepEqual(ids().slice(0, 9), ["0/5","1/5","0/4","1/4","0/3","1/3","1/2","1/1","1/0"]);
    assert.equal(ids().length, 15);
    assert.equal(host.querySelectorAll(more).length, 3);
    assert.equal(focused(host).group, "1");
    assert.equal(focused(host).index, "2");
    await press(host, '.stream[data-group="1"][data-index="0"]');
    assert.equal(globalThis.tvFocusFixture.played.at(-1), b.streams[0].url);
    await press(host, '[data-action="source-fewer"]');
    assert.equal(ids().length, 12);
    await press(host, more);
    await press(host, '[data-action="source-sort"][data-sort="best"]');
    assert.equal(ids().length, 12, "a new sort resets individual windows, not the top-three setting");
  } finally { cleanUp(host); }
});

test("one disclosure reaches other source pages without extra requests, stale playback or bypassing limits", async () => {
  const group = titled("cinema", Array(87).fill("[RD+] WEB-DL"));
  group.streams.forEach(stream => Object.assign(stream, {
    fileIdx: 3, infoHash: "ab".repeat(20), title: "Film 1080p",
  }));
  let calls = 0;
  const host = await overlay({ streams: async () => { calls++; return [group]; } });
  try {
    await openDetail(host, [], "movie", "tt1"); await flush();
    await press(host, '[data-action="toggle-sources"]');
    const toggle = '[data-action="source-alternatives"]';
    assert.equal(host.querySelector(toggle).textContent, "Show 86 alternatives for this file");
    assert.equal(host.querySelectorAll(".stream").length, 40, "distant rows render only on request");
    await press(host, toggle);
    assert.ok(host.querySelectorAll(".stream").length <= 80);
    const old = host.querySelector('.stream[data-index="40"]');
    assert.equal(old.disabled, false);
    await press(host, '[data-action="source-route-page"][data-page="1"]');
    assert.equal(focused(host).index, "80");
    await handleDetailClick(old);
    assert.deepEqual(globalThis.tvFocusFixture.played, []);
    await press(host, '.stream[data-index="86"]');
    assert.deepEqual(globalThis.tvFocusFixture.played, [group.streams[86].url]);
    await press(host, toggle);
    assert.equal(host.querySelectorAll(".stream").length, 40);
    await press(host, '[data-action="source-page"][data-page="1"]');
    await press(host, '[data-action="source-page"][data-page="2"]');
    await press(host, toggle);
    await press(host, '.stream[data-index="0"]');
    assert.equal(globalThis.tvFocusFixture.played.at(-1), group.streams[0].url);
    await press(host, '[data-action="source-limit"]');
    assert.equal(host.querySelector(toggle).textContent, "Show 2 alternatives for this file");
    assert.equal(calls, 1);
  } finally { cleanUp(host); }
});

test("opening a second file retires the first remote window and leaves its original rows closed", async () => {
  const group = titled("cinema", Array(160).fill("[RD+] WEB-DL"));
  group.streams.forEach((stream, i) => Object.assign(stream, { fileIdx: i % 2, infoHash: "ad".repeat(20) }));
  const host = await overlay({ streams: async () => [group] });
  try {
    await openDetail(host, [], "movie", "tt1"); await flush();
    await press(host, '[data-action="toggle-sources"]');
    const [first, second] = host.querySelectorAll('[data-action="source-alternatives"]');
    await handleDetailClick(first);
    const distant = host.querySelector('.stream[data-index="40"]');
    assert.ok(distant);
    await handleDetailClick(second);
    assert.equal(first.getAttribute("aria-expanded"), "false");
    assert.equal(host.querySelectorAll(".stream").length, 80);
    assert.equal(host.querySelector('.stream[data-index="2"]').disabled, true);
    await handleDetailClick(distant);
    assert.deepEqual(globalThis.tvFocusFixture.played, []);
  } finally { cleanUp(host); }
});

test("identical files on separate pages retain each add-on and the original choice", async () => {
  const a = titled("cinema", Array(40).fill("[RD+] 1080p")), b = titled("mirror", ["[RD+] 1080p"]);
  for (const stream of [a.streams[0], b.streams[0]]) Object.assign(stream, { infoHash: "6a".repeat(20), fileIdx: 0 });
  const host = await overlay({ streams: async () => [a, b] });
  try {
    await openDetail(host, [], "movie", "tt1"); await flush();
    await press(host, '[data-action="toggle-sources"]');
    await press(host, '[data-action="source-alternatives"]');
    const alternate = host.querySelector('.stream[data-group="1"][data-index="0"]');
    assert.match(alternate.getAttribute("aria-label"), /mirror/i);
    await handleDetailClick(alternate);
    assert.deepEqual(globalThis.tvFocusFixture.played, [b.streams[0].url]);
    await press(host, '[data-action="filter"][data-base="cinema"]');
    assert.equal(host.querySelector('[data-action="source-alternatives"]'), null);
    await handleDetailClick(alternate);
    assert.equal(globalThis.tvFocusFixture.played.length, 1);
  } finally { cleanUp(host); }
});

test("expanding an exact file leaves its alternatives closed, focusable and playable by the original index", async () => {
  const source = titled("cinema", Array(42).fill("[RD+] WEB-DL"));
  source.addonName = "https://private.invalid/secret";
  source.streams.forEach((stream, i) => Object.assign(stream, {
    url: "https://media.invalid/" + i + ".mp4", fileIdx: 0,
    infoHash: "0123456789abcdef0123456789abcdef01234567", title: "Film 1080p",
  }));
  const host = await overlay({ streams: async () => [source] });
  try {
    await openDetail(host, [], "movie", "tt1"); await flush();
    await press(host, '[data-action="toggle-sources"]');
    const footer = host.querySelector(".source-addon-page");
    assert.doesNotMatch(footer.innerHTML, /private\.invalid|secret|media\.invalid|012345/);
    assert.equal(footer.closest('[role="group"]'), null);
    await press(host, '[data-action="source-more"]');
    assert.equal(focused(host).action, "source-alternatives");
    assert.equal(host.querySelectorAll('[data-action="source-alternatives"]').length, 1);
    assert.equal(host.querySelector('.stream[data-index="41"]').disabled, true);
    assert.deepEqual(globalThis.tvFocusFixture.played, []);
    await press(host, '[data-action="source-alternatives"]');
    await press(host, '.stream[data-index="41"]');
    assert.deepEqual(globalThis.tvFocusFixture.played, [source.streams[41].url]);
  } finally { cleanUp(host); }
});

test("top three counts a group crossing the 40-row boundary once, with the other groups unchanged", async () => {
  const groups = Array.from({ length: 14 }, (_, i) => titled("studio" + i, Array(i === 13 ? 6 : 3).fill("1080p")));
  const host = await overlay({ streams: async () => groups });
  try {
    await openDetail(host, [], "movie", "tt1"); await flush();
    await press(host, '[data-action="toggle-sources"]');
    await press(host, '[data-action="source-limit"]');
    assert.equal(host.querySelector(".source-count").textContent, "42 of 45 sources");
    await press(host, '[data-action="source-more"]');
    assert.equal(host.querySelector(".source-count").textContent, "45 of 45 sources");
    assert.equal(host.querySelectorAll(".stream").length, 45);
    assert.equal(host.querySelectorAll('.stream[data-group="13"]').length, 6);
    await press(host, '[data-action="source-fewer"]');
    assert.equal(host.querySelectorAll(".stream").length, 40);
    await press(host, '[data-action="source-page"][data-page="1"]');
    assert.deepEqual(host.querySelectorAll(".stream").map(n => n.dataset.index), ["1", "2"]);
    await press(host, '[data-action="source-more"]');
    assert.deepEqual(host.querySelectorAll(".stream").map(n => n.dataset.index), ["1", "2", "3", "4", "5"]);
  } finally { cleanUp(host); }
});

test("112 matches can be read and collapsed from top three without leaving the selected add-on filter", async () => {
  const a = titled("cinema", Array(112).fill("Movie 1080p")), b = titled("other", ["Movie 720p"]);
  const host = await overlay({ streams: async () => [a, b] });
  try {
    await openDetail(host, [], "movie", "tt1"); await flush();
    await press(host, '[data-action="toggle-sources"]');
    await press(host, '[data-action="source-limit"]');
    for (const n of [3, 43, 83, 112]) {
      if (n > 3) await press(host, '[data-action="source-more"]');
      assert.equal(host.querySelectorAll('.stream[data-group="0"]').length, n);
      assert.equal(host.querySelectorAll('.stream[data-group="1"]').length, 1);
      assert.match(host.textContent, new RegExp(n + " of 112 shown"));
    }
    await press(host, '[data-action="source-fewer"]');
    assert.equal(host.querySelectorAll(".stream").length, 4);
    await press(host, '[data-action="filter"][data-base="cinema"]');
    await press(host, '[data-action="source-more"]');
    await press(host, '[data-action="source-top"]');
    assert.equal(focused(host).base, "cinema");
    assert.equal(host.querySelectorAll(".stream").length, 80);
    assert.equal(host.querySelector('.stream[data-group="1"]'), null);
  } finally { cleanUp(host); }
});

async function desktopStartup(t) {
  const location = globalThis.location;
  globalThis.location = { origin: "https://web.vortx.tv" };
  globalThis.__TAURI__ = { core: { invoke: async () => "http://127.0.0.1:48223" } };
  t.after(() => { delete globalThis.__TAURI__; globalThis.location = location; });
  const desktop = await import("./desktop.ts");
  const { refreshDesktopSources } = await import("../views/detail.ts");
  return { desktop, refreshDesktopSources };
}

test("desktop startup reuses the open episode and restores the source search and caret", async t => {
  const { desktop, refreshDesktopSources } = await desktopStartup(t);
  const requests = [];
  const host = await overlay({ tv: false, streams: async id => {
    requests.push(id);
    return [...SOURCES, { transportUrl: "c", addonName: "C",
      streams: [{ infoHash: "a".repeat(40), fileIdx: 2, name: "Episode 1080p" }] }];
  } });
  globalThis.tvFocusFixture.meta = async id => ({ id, type: "series", name: "Show", videos: [1, 2].map(episode =>
    ({ id: id + ":1:" + episode, season: 1, episode, title: "Episode " + episode })) });
  dom.FakeElement.prototype.setSelectionRange = function (start, end) {
    this.selectionStart = start;
    this.selectionEnd = end;
  };
  try {
    await openDetail(host, [], "series", "tt1"); await flush();
    await press(host, '[data-action="open-episode"][data-video-id="tt1:1:2"]');
    await press(host, '[data-action="toggle-sources"]');
    const input = search(host, "1080p");
    input.selectionStart = 1;
    input.selectionEnd = 3;
    assert.equal(host.querySelector(".source-count").textContent, "2 of 4 sources");
    assert.equal(await desktop.primeTorrentServer(), true);
    refreshDesktopSources();
    const field = host.querySelector(".source-query");
    assert.equal(document.activeElement, field);
    assert.deepEqual([field.value, field.selectionStart, field.selectionEnd], ["1080p", 1, 3]);
    assert.equal(host.querySelector(".source-count").textContent, "3 of 5 sources");
    assert.match(host.textContent, /Episode 2/);
    assert.deepEqual(requests, ["tt1:1:2"]);
    assert.deepEqual(globalThis.tvFocusFixture.played, []);
  } finally {
    delete dom.FakeElement.prototype.setSelectionRange;
    cleanUp(host);
  }
});

test("desktop startup cannot republish a listing after its viewer was retired", async t => {
  const host = await overlay({ streams: async () => [{ transportUrl: "c", addonName: "C",
    streams: [{ infoHash: "b".repeat(40), name: "Film 1080p" }] }] });
  const { desktop, refreshDesktopSources } = await desktopStartup(t);
  try {
    await openDetail(host, [], "movie", "tt1"); await flush();
    assert.equal(host.querySelector('[data-action="play-best"]'), null);
    globalThis.tvFocusFixture.account = "replacement";
    assert.equal(await desktop.primeTorrentServer(), true);
    refreshDesktopSources();
    assert.equal(host.querySelector('[data-action="play-best"]'), null);
    assert.deepEqual(globalThis.tvFocusFixture.played, []);
  } finally {
    cleanUp(host);
  }
});

test("desktop readiness keeps the focused direct file when a torrent is inserted before it", async t => {
  const host = await overlay({ tv: false, streams: async () => [{ transportUrl: "a", addonName: "A", streams: [
    { infoHash: "c".repeat(40), name: "Film 2160p" }, { url: "https://media.invalid/direct", name: "Film 1080p" },
  ] }] });
  const { desktop, refreshDesktopSources } = await desktopStartup(t);
  try {
    await openDetail(host, [], "movie", "tt1"); await flush();
    await press(host, '[data-action="toggle-sources"]');
    const direct = host.querySelector('[data-action="play-stream"]');
    direct.focus();
    const scroll = dom.FakeElement.prototype.scrollIntoView;
    let revealed;
    dom.FakeElement.prototype.scrollIntoView = function (options) {
      if (options?.block === "nearest" && options.inline === "nearest") revealed = this;
    };
    t.after(() => { dom.FakeElement.prototype.scrollIntoView = scroll; });
    assert.match(direct.textContent, /1080p/);
    assert.equal(await desktop.primeTorrentServer(), true);
    refreshDesktopSources();
    const active = document.activeElement;
    assert.ok(host.contains(active), "keyboard focus stays within the listing");
    assert.ok(revealed === active, "the same file must remain visible when earlier rows arrive");
    assert.match(active.textContent, /1080p/);
    assert.equal(active.dataset.index, "1");
    assert.deepEqual(globalThis.tvFocusFixture.played, []);
    await handleDetailClick(active);
    assert.deepEqual(globalThis.tvFocusFixture.played, ["https://media.invalid/direct"]);
  } finally {
    cleanUp(host);
  }
});

test("a late desktop result leaves a trailer playing, then offers the retained files when closed", async t => {
  const host = await overlay({ streams: async () => [{ transportUrl: "c", addonName: "C",
    streams: [{ infoHash: "d".repeat(40), name: "Film 1080p" }] }] });
  const { desktop, refreshDesktopSources } = await desktopStartup(t);
  try {
    await openDetail(host, [], "movie", "tt1"); await flush();
    const overlay = dom.document.createElement("div");
    overlay.classList.add("trailer-overlay");
    overlay.innerHTML = '<button data-action="close-trailer">Close</button>';
    host.appendChild(overlay);
    assert.equal(await desktop.primeTorrentServer(), true);
    refreshDesktopSources();
    assert.ok(host.contains(overlay), "do not replace the trailer");
    await press(host, '[data-action="close-trailer"]');
    assert.ok(host.querySelector('[data-action="play-best"]'));
    assert.deepEqual(globalThis.tvFocusFixture.played, []);
  } finally {
    cleanUp(host);
  }
});

async function spoilerList(tv, preferences = {}) {
  const requests = [];
  const host = await overlay({ tv, streams: async id => { requests.push(id); return SOURCES; } });
  globalThis.tvFocusSettings = preferences;
  Object.assign(globalThis.tvFocusFixture, {
    finished: { tt1111111: ["tt1111111:1:2"], tt2222222: ["tt1111111:1:1"] },
    progress: { "tt1111111:1:1": .75 },
    meta: async id => ({ id, type: "series", name: "Show", videos: [1, 2, 3].map(episode => ({
      id: id + ":1:" + episode, season: 1, episode, title: "Twist " + episode, overview: "Revelation " + episode,
      released: "2024-05-08", thumbnail: "https://art.invalid/twist-" + episode + ".jpg",
    })) }),
  });
  await openDetail(host, [], "series", "tt1111111"); await flush();
  const [first, finished, last] = host.querySelectorAll(".episode");
  return { host, first, finished, last, requests };
}

for (const tv of [true, false]) {
  test("only completed episodes expose spoilers before deliberate focus on " + (tv ? "TV" : "web"), async () => {
    const { host, first, finished, last, requests } = await spoilerList(tv);
    try {
      const hidden = /Twist 1|Revelation 1|twist-1.jpg/;
      assert.doesNotMatch(first.innerHTML, hidden);
      assert.match(first.textContent, /S1E1.*2024-05-08/s);
      assert.match(first.textContent, /reveal/i);
      assert.match(first.innerHTML, /width:75%/);
      assert.match(finished.innerHTML, /Twist 2/);
      assert.match(finished.innerHTML, /twist-2.jpg/);
      assert.match(finished.innerHTML, /Revelation 2/);
      first.focus();
      first.dispatchEvent(new FakeEvent("focus", { relatedTarget: null }));
      assert.doesNotMatch(first.innerHTML, hidden, "initial seating must not reveal");
      const hero = host.querySelector(".btn-primary");
      hero.focus();
      hero.dispatchEvent(keydown(tv ? "ArrowDown" : "Tab"));
      first.focus();
      first.dispatchEvent(new FakeEvent("focus", { relatedTarget: hero }));
      assert.match(first.innerHTML, /twist-1.jpg/);
      assert.match(first.textContent, /Twist 1/);
      assert.match(first.textContent, /Revelation 1/);
      assert.doesNotMatch(last.textContent, /Twist 3/);
      first.dispatchEvent(new FakeEvent("blur"));
      assert.doesNotMatch(first.innerHTML, hidden);
      first.dispatchEvent(new FakeEvent("pointermove", { pointerType: "mouse" }));
      assert.match(first.textContent, /Revelation 1/);
      first.dispatchEvent(new FakeEvent("pointerleave", { pointerType: "mouse" }));
      assert.doesNotMatch(first.innerHTML, hidden);
      assert.deepEqual(requests, []);
      assert.deepEqual(globalThis.tvFocusFixture.played, []);
    } finally { cleanUp(host); }
  });
}

test("a touch press reveals one episode, the next opens sources, and neither starts the video", async () => {
  const { host, first, last, requests } = await spoilerList(false);
  const click = event => void handleDetailClick(event.target);
  host.addEventListener("click", click);
  const tap = async card => {
    card.dispatchEvent(new FakeEvent("pointerdown", { pointerType: "touch" }));
    const prior = document.activeElement;
    card.focus();
    card.dispatchEvent(new FakeEvent("focus", { relatedTarget: prior }));
    card.dispatchEvent(new FakeEvent("click", { bubbles: true, detail: 1, pointerType: "touch" }));
    await flush();
  };
  try {
    await tap(first);
    assert.deepEqual(requests, []);
    assert.match(first.textContent, /Twist 1/);
    await tap(last);
    assert.deepEqual(requests, []);
    assert.doesNotMatch(first.innerHTML, /Twist 1|twist-1.jpg/);
    assert.match(last.innerHTML, /twist-3.jpg/);
    await tap(last);
    assert.deepEqual(requests, ["tt1111111:1:3"]);
    assert.deepEqual(globalThis.tvFocusFixture.played, []);
  } finally { cleanUp(host); }
});

test("turning spoiler-safe mode off shows episode details and keeps the same source action", async () => {
  const { host, first, requests } = await spoilerList(false, { spoilerSafe: false });
  try {
    assert.match(first.innerHTML, /twist-1.jpg/);
    assert.match(first.textContent, /Revelation 1/);
    await handleDetailClick(first);
    assert.deepEqual(requests, ["tt1111111:1:1"]);
  } finally { cleanUp(host); }
});

const navigationEpisodes = () => [
  { id: "special", season: 0, episode: 14, title: "The special" },
  ...Array.from({ length: 1243 }, (_, i) => ({
    id: "provider-" + (i+1), season: 1, episode: i+1,
    title: i === 13 ? "Café de la gare" : i === 113 ? "L’Île" : "Volume " + (i+1),
    description: i === 13 ? "L'été à Lisbonne" : "A secret ending",
    rating: i === 13 ? 8.4 : i === 113 ? 9.8 : 6,
  })),
  { id: "provider-special-key", season: 2, episode: 14, title: "The finale", released: "2999-12-01" },
];
function filterEpisodes(field, text) {
  field.focus();
  field.value = text;
  field.dispatchEvent(new FakeEvent("input", { bubbles: true }));
}

test("episode navigation pages a long season, sorts only the projection and keeps the exact source key", async () => {
  const requests = [];
  const host = await overlay({ streams: async id => { requests.push(id); return SOURCES; } });
  globalThis.tvFocusSettings = { spoilerSafe: false };
  const videos = navigationEpisodes();
  Object.assign(globalThis.tvFocusFixture, {
    progress: { "provider-14": .66 },
    meta: async id => ({ id, type: "series", name: "Show", videos }),
  });
  try {
    await openDetail(host, [], "series", "tt1111111"); await flush();
    const cards = () => host.querySelectorAll(".episode");
    const first = () => cards()[0].dataset.videoId;
    const field = host.querySelector(".episode-query");
    assert.equal(cards().length, 100);
    assert.equal(first(), "provider-1");
    assert.match(field.getAttribute("aria-label"), /episode/i);
    const page = host.querySelector('[data-episode-page="10"]');
    assert.match(page.textContent, /1001.+1100/);
    page.focus(); page.click();
    assert.equal(first(), "provider-1001");
    assert.equal(document.activeElement.dataset.episodePage, "10");
    host.querySelector('[data-episode-order="descending"]').click();
    assert.equal(first(), "provider-1243");
    host.querySelector('[data-episode-order="rating"]').click();
    assert.equal(first(), "provider-114");
    assert.match(cards()[0].textContent, /9\.8/);
    assert.match(cards()[1].innerHTML, /width:66%/);
    assert.equal(host.querySelector(".btn-primary").dataset.videoId, "provider-1");
    assert.deepEqual(videos.slice(0, 3).map(v => v.id), ["special", "provider-1", "provider-2"]);
    filterEpisodes(field, "14");
    assert.equal(first(), "provider-14", "an exact jump outranks a higher-rated substring");
    assert.ok(cards().some(card => card.dataset.videoId === "provider-114"));
    for (const text of ["#14", "CAFE DE", "ÉTÉ À LIS", "s01e014", "1x14"]) {
      filterEpisodes(field, text);
      assert.equal(first(), "provider-14", text);
      assert.equal(document.activeElement, field);
      assert.match(cards()[0].innerHTML, /width:66%/);
    }
    filterEpisodes(field, "S0E14");
    assert.equal(first(), "special");
    filterEpisodes(field, "s02E999");
    assert.equal(cards().length, 0);
    assert.match(host.querySelector(".episode-status").textContent, /no matching episodes/i);
    host.querySelector(".episode-clear").click();
    assert.equal(field.value, "");
    assert.equal(first(), "provider-114");
    host.querySelector('[data-episode-order="episode"]').click();
    assert.equal(first(), "provider-1");
    filterEpisodes(field, "S02E014");
    assert.equal(first(), "provider-special-key");
    assert.equal(cards().length, 1);
    field.dispatchEvent(keydown("Enter"));
    assert.equal(document.activeElement, cards()[0]);
    assert.deepEqual(requests, []);
    await handleDetailClick(cards()[0]); await flush();
    assert.deepEqual(requests, ["provider-special-key"]);
    assert.deepEqual(globalThis.tvFocusFixture.played, []);
    await press(host, '[data-action="close-episode"]');
    assert.equal(host.querySelector(".episode-query").value, "");
    assert.equal(first(), "provider-special-key");
    filterEpisodes(field, "S1E14");
    assert.equal(first(), "provider-special-key");
  } finally { cleanUp(host); }
});

test("covered metadata cannot influence episode search or order, and stale navigation cannot follow a viewer or season", async () => {
  const requests = [];
  const host = await overlay({ streams: async id => { requests.push(id); return SOURCES; } });
  const videos = navigationEpisodes();
  const f = globalThis.tvFocusFixture;
  Object.assign(f, {
    finished: { tt1111111: ["provider-14"] },
    meta: async id => ({ id, type: "series", name: "Show", videos }),
  });
  try {
    await openDetail(host, [], "series", "tt1111111"); await flush();
    const field = host.querySelector(".episode-query");
    assert.ok(field);
    const retired = host.querySelector(".episode");
    for (const text of ["ile", "SECRET ENDING", "finale"]) {
      filterEpisodes(field, text);
      assert.equal(host.querySelector(".episode"), null);
    }
    filterEpisodes(field, "café");
    assert.equal(host.querySelector(".episode").dataset.videoId, "provider-14");
    field.dispatchEvent(keydown("Escape"));
    assert.equal(field.value, "");
    host.querySelector('[data-episode-order="rating"]').click();
    assert.equal(host.querySelector(".episode").dataset.videoId, "provider-14");
    assert.doesNotMatch(host.innerHTML, /L’Île|9\.8|secret ending/i);
    await handleDetailClick(retired);
    assert.deepEqual(requests, []);
    filterEpisodes(field, "14");
    await press(host, '[data-action="select-season"][data-season="2"]');
    assert.equal(host.querySelector(".episode-query").value, "");
    assert.equal(host.querySelector('[data-episode-order="rating"]'), null);
    filterEpisodes(field, "nothing left");
    assert.equal(host.querySelector(".episode").dataset.videoId, "provider-special-key");
    const old = host.querySelector(".episode-query"), oldRow = host.querySelector(".episode");
    await openDetail(host, [], "series", "tt2222222"); await flush();
    filterEpisodes(old, "S1E14");
    await handleDetailClick(oldRow);
    assert.equal(host.querySelector(".episode-query").value, "");
    assert.equal(host.querySelector('[data-episode-order="rating"]'), null);
    assert.doesNotMatch(host.innerHTML, /Café|Lisbonne/);
    const current = host.querySelector(".episode-query");
    f.account = 2;
    filterEpisodes(current, "S1E14");
    assert.equal(host.querySelector(".episodes-section"), null);
    assert.deepEqual(requests, []);
  } finally { cleanUp(host); }
});

test("episode touch scrolling consumes the synthetic click even on visible cards", async () => {
  const { host, first, requests } = await spoilerList(false, { spoilerSafe: false });
  host.addEventListener("click", event => void handleDetailClick(event.target));
  try {
    const touch = (type, clientY) => first.dispatchEvent(new FakeEvent(type, {
      pointerType: "touch", pointerId: 7, clientX: 14, clientY, bubbles: true, detail: 1,
    }));
    touch("pointerdown", 200); touch("pointermove", 60); touch("pointerup", 60); touch("click", 60);
    await flush();
    assert.deepEqual(requests, []);
    touch("pointerdown", 80); touch("pointercancel", 80); touch("click", 80);
    await flush();
    assert.deepEqual(requests, []);
    touch("pointerdown", 70); touch("pointerup", 70); touch("click", 70);
    await flush();
    assert.deepEqual(requests, ["tt1111111:1:1"]);
  } finally { cleanUp(host); }
});

test("late title updates preserve the episode controls, search and caret without exposing the wrong card", async () => {
  const host = await overlay();
  const trailer = Promise.withResolvers(), similar = Promise.withResolvers();
  Object.assign(globalThis.tvFocusFixture, {
    trailer: trailer.promise, similar: similar.promise,
    meta: async id => ({ id, type: "series", name: "Show", videos: navigationEpisodes() }),
  });
  try {
    await openDetail(host, [], "series", "tt1111111"); await flush();
    const order = host.querySelector('[data-episode-order="descending"]');
    order.focus(); order.click();
    trailer.resolve("https://video.invalid/trailer"); await flush();
    const restored = host.querySelector('[data-episode-order="descending"]');
    assert.ok(document.activeElement === restored, "the remote stays on Descending");
    assert.equal(restored.getAttribute("aria-pressed"), "true");
    const field = host.querySelector(".episode-query");
    filterEpisodes(field, "S1E14");
    field.selectionStart = 2; field.selectionEnd = 4;
    const prototype = Object.getPrototypeOf(field);
    prototype.setSelectionRange = function (start, end) { this.selectionStart = start; this.selectionEnd = end; };
    try {
      similar.resolve([{ id: "another", type: "series", name: "Another" }]); await flush();
      const nextField = host.querySelector(".episode-query");
      assert.ok(document.activeElement === nextField);
      assert.equal(nextField.value, "S1E14");
      assert.equal(nextField.selectionStart, 2);
      assert.equal(nextField.selectionEnd, 4);
      assert.equal(host.querySelector(".episode").dataset.videoId, "provider-14");
      assert.doesNotMatch(host.innerHTML, /Café|Lisbonne/);
    } finally { delete prototype.setSelectionRange; }
  } finally { cleanUp(host); }
});

test("Escape clears a filtered Detail from any episode control and a held key stays in Detail", async () => {
  const host = await overlay({ tv: false });
  globalThis.tvFocusFixture.meta = async id => ({ id, type: "series", name: "Show", videos: navigationEpisodes() });
  try {
    await openDetail(host, [], "series", "tt1111111"); await flush();
    const field = host.querySelector(".episode-query");
    for (const selector of ["[data-episode-page]", "[data-episode-order]", ".episode-clear", ".episode", ".episode-query"]) {
      filterEpisodes(field, "1");
      const node = host.querySelector(selector);
      node.focus();
      const escape = keydown("Escape");
      node.dispatchEvent(escape);
      assert.equal(escape.defaultPrevented, true, selector);
      assert.equal(field.value, "");
      assert.ok(document.activeElement === field);
      const held = keydown("Escape", { repeat: true });
      field.dispatchEvent(held);
      assert.equal(held.defaultPrevented, true);
      const back = keydown("Escape");
      field.dispatchEvent(back);
      assert.equal(back.defaultPrevented, false, "a fresh press reaches Detail's Back action");
    }
  } finally { cleanUp(host); }
});

test("episode search leaves composing Escape to the IME and an ordinary Escape on the grid clears the filter", async () => {
  const { host } = await spoilerList(false);
  try {
    const field = host.querySelector(".episode-query");
    filterEpisodes(field, "#3");
    const composing = keydown("Escape", { isComposing: true });
    field.dispatchEvent(composing);
    assert.equal(composing.propagationStopped, true);
    assert.equal(composing.defaultPrevented, false);
    const space = keydown(" ", { repeat: true });
    field.dispatchEvent(space);
    assert.equal(space.defaultPrevented, false, "held text input is not a button activation");
    assert.equal(field.value, "#3");
    const result = host.querySelector(".episode");
    result.focus();
    const escape = keydown("Escape");
    result.dispatchEvent(escape);
    assert.equal(escape.defaultPrevented, true);
    assert.equal(field.value, "");
    assert.equal(document.activeElement, field);
    assert.equal(host.querySelectorAll(".episode").length, 3);
  } finally { cleanUp(host); }
});

const chartToggle = '[data-action="season-chart"]';
const chartCell = (season, episode) => `[data-action="chart-jump"][data-season="${season}"][data-episode="${episode}"]`;

async function chartFixture(videos, tv = false, extra = {}) {
  const requests = [];
  const host = await overlay({ tv, streams: async id => { requests.push(id); return SOURCES; } });
  const f = globalThis.tvFocusFixture;
  Object.assign(f, { meta: async id => ({ id, type: "series", name: "Show", videos }), ...extra });
  host.addEventListener("click", event => void handleDetailClick(event.target));
  await openDetail(host, [], "series", "tt1111111"); await flush();
  return { host, f, requests };
}

test("season chart counts only listed completions, withholds private scores and excludes ambiguous identities", async () => {
  const videos = [
    { id: "s", season: 0, episode: 3, rating: 8.8 },
    { id: "done", season: 1, episode: 4, imdbRating: "8.43" },
    { id: "new", season: 1, episode: 8, title: "Plot twist", thumbnail: "https://art.invalid/spoiler", rating: 9.7 },
    { id: "blank", season: 1, episode: 41, rating: 11 },
    { id: "later", season: 1, episode: 42, rating: 8.1, released: "2999-01-01" },
    { id: "bad", season: 1, episode: 43, rating: 8.2, released: "2024-02-31" },
    { id: "live", season: 1, episode: 44, rating: 8.5, live: true },
    { id: "partial", episode: 45 }, { id: "partial2", season: 4 },
    { id: "dup", season: 1, episode: 46 }, { id: "dup", season: 2, episode: 47 },
    { id: "dupa", season: 1, episode: 48 }, { id: "dupb", season: 1, episode: 48 },
  ];
  const { host, requests } = await chartFixture(videos, false, {
    progress: { new: 1 }, finished: { tt1111111: ["done", "blank", "later", "bad"], other: ["new"] },
  });
  try {
    assert.equal(host.querySelector(".episode-chart"), null);
    await press(host, chartToggle);
    const chart = host.querySelector(".episode-chart");
    assert.equal(chart.querySelectorAll(".chart-season").length, 2);
    assert.equal(chart.querySelectorAll("[data-action=chart-jump]").length, 6);
    assert.match(chart.textContent, /Specials\s*0 of 1 watched/);
    assert.match(chart.textContent, /Season 1\s*2 of 3 watched/);
    assert.match(chart.textContent, /listed episodes/i);
    assert.match(chart.querySelector(chartCell(1, 4)).getAttribute("aria-label"), /watched.*8\.4 out of 10/);
    assert.match(chart.querySelector(chartCell(1, 8)).textContent, /Hidden/);
    assert.match(chart.querySelector(chartCell(1, 41)).textContent, /Unrated/);
    for (const [episode, status] of [[42, "Unaired"], [43, "Unknown"]]) {
      const cell = chart.querySelector(chartCell(1, episode));
      assert.equal(cell.disabled, true);
      assert.ok(cell.textContent.includes(status));
      await handleDetailClick(cell);
      assert.ok(host.contains(chart));
    }
    assert.doesNotMatch(chart.innerHTML, /9\.7|8\.8|8\.1|8\.2|Plot twist|art\.invalid|data-video-id|<img/);
    assert.deepEqual(requests, []);
    assert.deepEqual(globalThis.tvFocusFixture.played, []);
  } finally { cleanUp(host); }
});

for (const tv of [false, true]) {
  test(`season chart keeps search separate, restores Back and jumps to the exact distant episode without fetching (tv=${tv})`, async () => {
    const trailer = Promise.withResolvers();
    const { host, f, requests } = await chartFixture(navigationEpisodes(), tv, { trailer: trailer.promise });
    try {
      host.querySelector('[data-episode-order="descending"]').click();
      filterEpisodes(host.querySelector(".episode-query"), "S0E14");
      await press(host, chartToggle);
      assert.equal(document.activeElement, host.querySelector(chartToggle));
      assert.equal(host.querySelectorAll(".chart-season").length, 3);
      assert.ok(host.querySelectorAll("[data-action=chart-jump]").length < 30);
      assert.equal(host.querySelector(".episode-query"), null);
      const escape = keydown("Escape");
      host.querySelector(chartCell(0, 14)).dispatchEvent(escape);
      assert.equal(escape.defaultPrevented, true);
      assert.equal(document.activeElement, host.querySelector(chartToggle));
      assert.equal(host.querySelector(".episode-query").value, "S0E14");
      assert.equal(host.querySelector('[data-episode-order="descending"]').getAttribute("aria-pressed"), "true");
      await press(host, chartToggle);
      const pages = host.querySelectorAll('[data-action="chart-page"][data-season="1"]');
      assert.ok(pages.length > 2 && pages.length <= 7);
      const stale = host.querySelector(chartCell(1, 1));
      pages.at(-1).click();
      assert.equal(document.activeElement.getAttribute("aria-pressed"), "true");
      assert.ok(host.querySelector(chartCell(1, 1243)));
      await handleDetailClick(stale);
      const last = host.querySelector(chartCell(1, 1243));
      last.focus();
      trailer.resolve("https://video.invalid/trailer"); await flush();
      assert.equal(document.activeElement, host.querySelector(chartCell(1, 1243)));
      const next = document.activeElement;
      const touch = (type, clientY) => next.dispatchEvent(new FakeEvent(type, {
        pointerType: "touch", pointerId: 7, clientX: 14, clientY, bubbles: true, detail: 1,
      }));
      touch("pointerdown", 200); touch("pointermove", 60); touch("pointerup", 60); touch("click", 60);
      assert.ok(host.contains(next));
      next.click();
      assert.equal(host.querySelector(".episode-chart"), null);
      assert.equal(host.querySelector(".episode-query").value, "");
      assert.equal(document.activeElement.dataset.videoId, "provider-1243");
      assert.ok(document.activeElement.classList.contains("episode"));
      assert.doesNotMatch(document.activeElement.innerHTML, /Volume|secret ending/);
      assert.equal(host.querySelector('[data-episode-page="12"]').getAttribute("aria-pressed"), "true");
      assert.deepEqual(requests, []);
      assert.deepEqual(f.played, []);
      await press(host, chartToggle);
      await press(host, chartCell(0, 14));
      assert.equal(document.activeElement.dataset.videoId, "special");
      assert.ok(host.querySelector('[data-action="select-season"][data-season="0"]').classList.contains("selected"));
      assert.deepEqual(requests, []);
    } finally { cleanUp(host); }
  });
}

test("season chart pages many seasons, rechecks spoiler policy and retires with its viewer", async () => {
  const videos = Array.from({ length: 321 }, (_, i) => ({ id: "v" + i, season: i + 1, episode: 2, vote_average: 9.6 }));
  const { host, f, requests } = await chartFixture(videos, true);
  try {
    globalThis.tvFocusSettings = { spoilerSafe: false };
    await press(host, chartToggle);
    assert.ok(host.querySelectorAll(".chart-season").length <= 10);
    assert.match(host.querySelector(chartCell(1, 2)).textContent, /9\.6/);
    const pages = host.querySelectorAll('[data-action="chart-page"]:not([data-season])');
    assert.ok(pages.length > 2 && pages.length <= 7);
    globalThis.tvFocusSettings = { spoilerSafe: true };
    pages.at(-1).click();
    const last = host.querySelector(chartCell(321, 2));
    assert.match(last.textContent, /Hidden/);
    assert.doesNotMatch(host.querySelector(".episode-chart").innerHTML, /9\.6/);
    f.account = 9;
    last.click();
    assert.equal(host.querySelector(".episodes-section"), null);
    assert.deepEqual(requests, []);
    assert.deepEqual(f.played, []);
  } finally { cleanUp(host); }
});

test("season chart stays off schedules and listings without unambiguous numbered episodes", async () => {
  for (const row of [{ season: 1 }, { episode: 1 }, { season: 1, episode: 1, isLive: true }]) {
    const { host } = await chartFixture([{ id: "unknown", ...row }]);
    try { assert.equal(host.querySelector(chartToggle), null); }
    finally { cleanUp(host); }
  }
});

test("season chart keeps the exact sparse card marked through a delayed repaint and clears it on a new sort", async () => {
  const trailer = Promise.withResolvers();
  const videos = [
    { id: "partial", season: 1 },
    ...Array.from({ length: 99 }, (_, i) => ({ id: "row-" + i, season: 1, episode: i + 1 })),
    { id: "distant", season: 1, episode: 99999, rating: 8.3, title: "Keep private" },
    { id: "later", season: 2, episode: 1, released: "2999-01-01", rating: 8.2 },
  ];
  const { host, requests } = await chartFixture(videos, false, { trailer: trailer.promise });
  try {
    await press(host, chartToggle);
    assert.match(host.querySelector(".episode-chart").textContent, /0 watched · No available episodes/);
    host.querySelectorAll('[data-action="chart-page"][data-season="1"]').at(-1).click();
    assert.match(host.querySelector(chartCell(1, 99999)).getAttribute("aria-label"), /unwatched, score hidden/i);
    await press(host, chartCell(1, 99999));
    const marked = () => host.querySelector('.episode[aria-current="true"]');
    assert.equal(marked()?.dataset.videoId, "distant");
    assert.equal(host.querySelectorAll(".episode").length, 1, "the incomplete neighbour still occupies a list slot");
    trailer.resolve("https://video.invalid/trailer"); await flush();
    assert.equal(marked()?.dataset.videoId, "distant");
    assert.equal(document.activeElement, marked());
    assert.doesNotMatch(marked().innerHTML, /Keep private|8\.3/);
    host.querySelector('[data-episode-order="descending"]').click();
    assert.equal(marked(), null);
    assert.deepEqual(requests, []);
  } finally { cleanUp(host); }
});

test("season chart Escape dismisses an overlaid trailer first and a held key stays in Detail", async () => {
  const { host } = await chartFixture([{ id: "first", season: 1, episode: 1 }]);
  try {
    await press(host, chartToggle);
    const trailer = document.createElement("div");
    trailer.className = "trailer-overlay";
    trailer.innerHTML = '<button data-action="close-trailer">Close</button>';
    host.querySelector(".detail").appendChild(trailer);
    trailer.querySelector("button").dispatchEvent(keydown("Escape"));
    assert.equal(host.querySelector(".trailer-overlay"), null);
    const back = host.querySelector(chartToggle);
    assert.equal(back.getAttribute("aria-expanded"), "true");
    back.dispatchEvent(keydown("Escape", { repeat: true }));
    assert.ok(host.contains(back));
  } finally { cleanUp(host); }
});

test("season chart repaints with current finish markers and no score geometry for a newly covered episode", async () => {
  const trailer = Promise.withResolvers();
  const { host, f, requests } = await chartFixture([
    { id: "first", season: 1, episode: 1, rating: 8.4 },
    { id: "second", season: 1, episode: 2, rating: 7.6 },
  ], false, { trailer: trailer.promise, finished: { tt1111111: ["first"] } });
  try {
    await press(host, chartToggle);
    const first = () => host.querySelector(chartCell(1, 1));
    const second = () => host.querySelector(chartCell(1, 2));
    assert.match(first().textContent, /8\.4/);
    assert.match(second().textContent, /Hidden/);
    first().focus();
    f.finished.tt1111111 = ["second"];
    trailer.resolve("https://video.invalid/trailer"); await flush();
    assert.equal(document.activeElement, first());
    assert.match(first().textContent, /Hidden/);
    assert.doesNotMatch(first().innerHTML, /8\.4|84%/);
    assert.match(second().textContent, /7\.6/);
    assert.match(second().innerHTML, /76%/);
    assert.deepEqual(requests, []);
  } finally { cleanUp(host); }
});

test("season chart retains a non-playing remote stop per unavailable row and no extra stop on playable rows", async () => {
  const videos = Array.from({ length: 6 }, (_, i) => ({
    id: "later-" + i, season: i + 1, episode: 4, released: i === 5 ? undefined : i % 2 ? "2024-02-31" : "2999-01-01",
    rating: 9.2, title: "A revelation",
  }));
  const { host, requests, f } = await chartFixture(videos, true);
  try {
    await press(host, chartToggle);
    const rows = host.querySelectorAll(".chart-season");
    assert.equal(rows.length, 6);
    for (const [i, row] of rows.entries()) {
      const stop = row.querySelector('[tabindex="0"]');
      if (i === 5) { assert.equal(stop, null); continue; }
      assert.ok(stop);
      assert.match(stop.getAttribute("aria-label"), /episode 4, (Unknown|Unaired)/);
      assert.doesNotMatch(stop.getAttribute("aria-label"), /9\.2|revelation/);
      assert.equal(row.querySelector(".chart-cell").disabled, true);
      stop.focus();
      stop.click();
      assert.equal(document.activeElement, stop);
      assert.ok(host.contains(row));
    }
    assert.deepEqual(requests, []);
    assert.deepEqual(f.played, []);
  } finally { cleanUp(host); }
});

for (const tv of [true, false]) {
  test(`source guidance retains keyboard focus, rejects detached toggles and restores every format on ${tv ? "TV" : "web"}`, async () => {
    const group = titled("a", ["Movie H264 AAC", "Movie", "Movie HEVC"]);
    group.streams[0].url += ".mp4";
    const host = await overlay({tv, streams:async()=>[group]});
    try {
      await openDetail(host, [], "movie", "tt54"); await flush();
      await press(host, '[data-action="toggle-sources"]');
      const selector = '[data-action="source-compatible"]';
      const previous = host.querySelector(selector);
      await press(host, selector);
      assert.equal(document.activeElement,host.querySelector(selector));
      assert.equal(host.querySelectorAll(".stream").length,1);
      await handleDetailClick(previous);
      assert.equal(host.querySelectorAll(".stream").length,1,"a replaced control had no effect");
      await press(host,selector);
      assert.equal(host.querySelectorAll(".stream").length,3);
      assert.equal(document.activeElement,host.querySelector(selector));
      assert.deepEqual(tvFocusFixture.played,[]);
    } finally { cleanUp(host); }
  });
}

for (const tv of [true, false]) {
  test("episode finder and series shuffle respect viewer status and source intent (TV " + tv + ")", async () => {
    const videos = [
      { id: "special", season: 0, episode: 1 },
      { id: "done", season: 1, episode: 1, released: "2024-06-02" },
      { id: "opaque", season: 1, episode: 2, released: "2024-06-01", title: "Hidden twist" },
      { id: "upcoming", season: 1, episode: 3, released: "2999-01-01" },
      { id: "live", season: 1, episode: 4, live: true },
      { id: "ambiguous", season: 1, episode: 5, parentId: "other" },
      { id: "never", season: 1, episode: 6, isReleased: false },
      { id: "other-season", season: 2, episode: 1 },
    ];
    const { host, f, requests } = await chartFixture(videos, tv, {
      finished: { tt1111111: ["done"] }, progress: { opaque: .8 },
    });
    const find = key => host.querySelector('[data-shuffle="' + key + '"]');
    const order = which => host.querySelector('[data-episode-order="' + which + '"]');
    try {
      assert.ok(order("unwatched"));
      order("unwatched").click();
      assert.equal(host.querySelector(".episode").dataset.videoId, "opaque");
      assert.equal(host.querySelectorAll(".episode").at(-1).dataset.videoId, "done");
      order("newest").click();
      assert.equal(host.querySelector(".episode").dataset.videoId, "upcoming");
      order("oldest").click();
      assert.equal(host.querySelector(".episode").dataset.videoId, "opaque");
      assert.equal(host.querySelector(".btn-primary").dataset.videoId, "done");
      assert.doesNotMatch(host.textContent, /Hidden twist/);
      find("toggle").click();
      assert.equal(find("toggle").getAttribute("aria-expanded"), "true");
      assert.equal(find("avoid").getAttribute("aria-pressed"), "true");
      assert.match(find("open").textContent, /S1 E2/);
      assert.ok(find("again").hidden, "do not offer a guaranteed repeat");
      find("scope").click();
      assert.equal(find("again").hidden, false);
      assert.match(find("scope").textContent, /Whole series/);
      assert.match(find("open").textContent, /S2 E1/);
      find("again").click();
      assert.match(find("open").textContent, /S1 E2/);
      find("private").click();
      assert.doesNotMatch(host.textContent, /Hidden twist/);
      assert.deepEqual(requests, []);
      const old = find("open");
      old.click(); old.click(); await flush();
      assert.deepEqual(requests, ["opaque"]);
      assert.deepEqual(f.played, []);
      assert.equal(host.querySelector('[data-action="private-playback"]').getAttribute("aria-pressed"), "true");
      await press(host, '[data-action="close-episode"]');
      find("toggle").click();
      assert.equal(find("private").getAttribute("aria-pressed"), "false");
      f.account = "replacement";
      find("open").click();
      assert.deepEqual(requests, ["opaque"]);
    } finally { cleanUp(host); }
  });
}

test("a pending private shuffle cannot request sources after navigation to another title", async t => {
  const before = globalThis.location;
  t.after(() => { globalThis.location = before; });
  globalThis.location = { hash: "#/detail/series/tt1111111" };
  const episodes = [1, 2].map(episode => ({ id: "opaque-" + episode, season: 1, episode }));
  const { host, f, requests } = await chartFixture(episodes, true, { finished: { tt1111111: ["opaque-1"] } });
  const find = key => host.querySelector('[data-shuffle="' + key + '"]');
  try {
    find("toggle").click();
    find("private").click();
    const confirmation = find("open");
    assert.match(confirmation.textContent, /S1 E2/);
    location.hash = "#/detail/series/tt2222222";
    confirmation.click();
    await flush();
    assert.deepEqual(requests, []);
    assert.deepEqual(f.played, []);
  } finally { cleanUp(host); }
});

test("series shuffle rechecks manual watch status before opening and cancels without a listing", async () => {
  const videos = [1, 2].map(episode => ({ id: "opaque-" + episode, season: 1, episode }));
  const { host, f, requests } = await chartFixture(videos, true, { finished: { tt1111111: ["opaque-1"] } });
  const find = key => host.querySelector('[data-shuffle="' + key + '"]');
  try {
    assert.ok(find("toggle"));
    find("toggle").click();
    assert.match(find("open").textContent, /S1 E2/);
    f.finished.tt1111111.push("opaque-2");
    find("open").click();
    assert.deepEqual(requests, []);
    assert.ok(find("open").hidden);
    assert.match(host.querySelector(".shuffle-note").textContent, /no unwatched/i);
    find("avoid").click();
    assert.equal(find("open").hidden, false);
    find("again").focus();
    find("again").dispatchEvent(keydown("Escape"));
    assert.equal(find("toggle").getAttribute("aria-expanded"), "false");
    assert.equal(document.activeElement, find("toggle"));
    assert.deepEqual(requests, []);
  } finally { cleanUp(host); }
});

test("episode finder restores the exact sorted page and covered return seat without changing Resume", async () => {
  const videos = Array.from({ length: 215 }, (_, i) => ({
    id: "number-" + i, season: 1, episode: i + 1, title: "Hidden title " + i,
    released: new Date(Date.UTC(2020, 0, 1 + i)).toISOString(),
  }));
  const { host, requests } = await chartFixture(videos, true, { resume: videos[12].id });
  const find = css => host.querySelector(css);
  try {
    const latest = '[data-episode-order="newest"]';
    find(latest).click();
    assert.equal(find(".btn-primary").dataset.videoId, videos[12].id);
    find('[data-episode-page="2"]').click();
    const target = find('.episode[data-video-id="number-12"]');
    await handleDetailClick(target); await flush();
    await press(host, '[data-action="close-episode"]');
    assert.equal(find(latest).getAttribute("aria-pressed"), "true");
    assert.equal(document.activeElement.dataset.videoId, videos[12].id);
    assert.ok(document.activeElement.classList.contains("episode"));
    assert.ok(document.activeElement.querySelector(".pb-concealed"));
    assert.equal(find('[data-episode-page="2"]').getAttribute("aria-pressed"), "true");
    assert.deepEqual(requests, [videos[12].id]);
  } finally { cleanUp(host); }
});

test("series shuffle rejects raw episode vetoes without losing the provider's manual route", async () => {
  const flags = [
    { behaviorHints: { isReleased: false } }, { behaviorHints: { isSpecial: true } },
    { behaviorHints: { parentId: "other" } }, { behaviorHints: { isTrailer: true } },
    { behaviorHints: { scheduled: true } }, { seriesID: "other" }, { partNumber: 2 },
    { behaviorHints: { videoId: "wrong" } }, { behaviorHints: { metaID: "other" } },
    { behaviorHints: { partNumber: 1 } }, { behaviorHints: { type: "movie" } },
    { parentID: "other" }, { videoID: "wrong" },
    { seriesID: "tt1111111", behaviorHints: { parentId: "tt1111111", isReleased: true, isSpecial: false } },
  ];
  const videos = flags.map((flag, i) => ({ id: "opaque-pick-" + (i + 1), season: 1, episode: i + 1, ...flag }));
  const { host, requests, f } = await chartFixture(videos, true);
  try {
    host.querySelector('[data-shuffle="toggle"]').click();
    assert.ok(host.querySelector('[data-shuffle="again"]').hidden, "only the complete episode can be proposed");
    assert.equal(host.querySelector('[data-shuffle="open"]').textContent, "Open S1 E" + videos.length);
    assert.deepEqual(requests, []);
    assert.equal(host.querySelectorAll(".episode").length, videos.length);
    await press(host, '.episode[data-video-id="opaque-pick-3"]');
    assert.deepEqual(requests, ["opaque-pick-3"]);
    assert.deepEqual(f.played, []);
  } finally { cleanUp(host); }
});

test("Detail headings, source badges and speech agree without changing the selected stream", async () => {
  const stream = { url: "https://media.invalid/one?x=1&amp;y=2", name: "Night &amp;amp; Day 1080p",
    description: "Caf&eacute;&#10;A &lt;button&gt; \u202eB" };
  const host = await overlay({ streams: async () => [{ transportUrl: "one", addonName: "Rock &amp; Roll", streams: [stream] }] });
  globalThis.tvFocusFixture.meta = async id => ({ ...movie(id), name: "Wind &amp; Rain",
    logo: "https://image.invalid/logo.png", description: "Snow &amp; Sun", genres: ["Rock &amp; Roll"] });
  try {
    await openDetail(host, [], "movie", "tt1"); await flush();
    assert.equal(host.querySelector("h1 img")?.getAttribute("alt"), "Wind & Rain");
    assert.equal(document.title, "Wind & Rain · VortX");
    assert.equal(host.querySelector(".desc").textContent, "Snow & Sun");
    assert.match(host.querySelector(".meta-facts").textContent, /Rock & Roll/);
    await press(host, '[data-action="toggle-sources"]');
    assert.deepEqual(focused(host), { action: "toggle-sources" });
    const row = host.querySelector('[data-action="play-stream"]');
    assert.equal(row.querySelector(".badge").textContent, "ROCK & ROLL");
    assert.equal(row.querySelector(".stream-name").textContent, "Night & Day 1080p");
    assert.equal(row.querySelector(".stream-desc").textContent, "Café\nA <button> B");
    assert.equal(row.querySelector("button"), null);
    assert.match(row.getAttribute("aria-label"), /Rock & Roll.*Night & Day 1080p.*Café A <button> B/);
    await press(host, '[data-action="play-stream"]');
    assert.deepEqual(globalThis.tvFocusFixture.played, [stream.url]);
    assert.equal(stream.name, "Night &amp;amp; Day 1080p");
  } finally { cleanUp(host); }
});

test("mixed-direction source speech omits unsupported claims before isolating numbers", async () => {
  const stream = { url: "https://media.invalid/one", name: "Night 1080p", description: "العربية seeders&#58; 12" };
  const host = await overlay({ streams: async () => [{ transportUrl: "one", addonName: "Local", streams: [stream] }] });
  try {
    await openDetail(host, [], "movie", "tt1"); await flush();
    await press(host, '[data-action="toggle-sources"]');
    const row = host.querySelector('[data-action="play-stream"]');
    assert.match(row.querySelector(".stream-desc").textContent, /12/);
    assert.match(row.getAttribute("aria-label"), /العربية/);
    assert.doesNotMatch(row.getAttribute("aria-label"), /seeders|12/i);
  } finally { cleanUp(host); }
});

test("source pagination rejects unsafe names before and after decoding", async () => {
  const source = titled("one", Array.from({ length: 45 }, (_, i) => "Film " + i + " 1080p"));
  source.addonName = "token&equals;synthetic";
  const host = await overlay({ streams: async () => [source] });
  try {
    await openDetail(host, [], "movie", "tt1"); await flush();
    await press(host, '[data-action="toggle-sources"]');
    assert.equal(host.querySelector('[data-action="source-more"]').textContent, "Show more from this add-on");
    assert.doesNotMatch(host.querySelector(".stream").getAttribute("aria-label"), /synthetic/);
  } finally { cleanUp(host); }
});

for (const tv of [false, true]) test((tv ? "TV" : "browser") + " Usenet order is stable, manual and keeps the selected file", async () => {
  const { webReleaseMemory } = await import("./usenetReleaseMemory.ts");
  const groups = [
    titled("a", ["Usenet 1080p 1 GB", "Direct 1080p 5 GB", "Usenet ⚡ 1080p 800 MB", "NZB 1080p"]),
    titled("b", ["Usenet 1080p 1 GB", "Usenet ⚡ 1080p 4 GB", "Direct 720p"]),
  ];
  const before = JSON.stringify(groups);
  let lookups = 0;
  const host = await overlay({ tv, streams: async () => { lookups++; return groups; } });
  const rows = () => host.querySelectorAll(".stream").map(row => row.dataset.base + row.dataset.index);
  const sort = async value => {
    await press(host, '[data-action="usenet-sort"][data-sort="' + value + '"]');
    assert.deepEqual(focused(host), { action: "usenet-sort", sort: value });
    assert.equal(document.activeElement.getAttribute("aria-pressed"), "true");
  };
  webReleaseMemory.recordPlayed(groups[1].streams[0]);
  webReleaseMemory.recordDead(groups[1].streams[1]);
  try {
    await openDetail(host, [], "movie", "tt1"); await flush();
    const watch = host.querySelector('[data-action="play-best"]').textContent;
    await press(host, '[data-action="toggle-sources"]');
    const original = ["a0", "a1", "a2", "a3", "b0", "b1", "b2"];
    assert.deepEqual(rows(), original);
    assert.equal(host.querySelectorAll('[data-action="usenet-sort"]').length, 5);
    await sort("largest");
    assert.deepEqual(rows(), ["b2", "a1", "a0", "b0", "a2", "b1", "a3"]);
    await sort("smallest");
    assert.deepEqual(rows(), ["a2", "a1", "a0", "b0", "b2", "b1", "a3"]);
    await sort("availability");
    assert.deepEqual(rows(), ["a2", "a1", "a0", "a3", "b0", "b1", "b2"]);
    await sort("status");
    assert.deepEqual(rows(), ["b0", "a1", "a0", "a2", "a3", "b1", "b2"]);
    assert.equal(host.querySelector('[data-action="play-best"]').textContent, watch);
    await sort("original");
    assert.deepEqual(rows(), original);
    await sort("smallest");
    assert.equal(lookups, 1);
    assert.deepEqual(tvFocusFixture.played, []);
    assert.equal(JSON.stringify(groups), before);
    await press(host, '[data-action="play-stream"]');
    assert.deepEqual(tvFocusFixture.played, [groups[0].streams[2].url]);
    await openDetail(host, [], "movie", "tt2"); await flush();
    await press(host, '[data-action="toggle-sources"]');
    assert.deepEqual(rows(), original);
  } finally { webReleaseMemory.forgetAll(); cleanUp(host); }
});

test("Usenet order ignores raw NZBs, ordinary links and private playback history", async () => {
  const { webReleaseMemory } = await import("./usenetReleaseMemory.ts");
  const links = titled("a", ["Usenet 1080p", "Usenet 720p"]);
  const host = await overlay({ streams: async id => id === "tt1" ? [links] : [
    { ...links, streams: [{ name: "NZB", url: "https://media.invalid/show.nzb?token=private" },
      { name: "Usenet", url: "https://media.invalid/news", nzbUrl: "https://media.invalid/raw" }] }, ...SOURCES,
  ] });
  webReleaseMemory.recordPlayed(links.streams[1]);
  try {
    await openDetail(host, [], "movie", "tt1"); await flush();
    await press(host, '[data-action="toggle-sources"]');
    await press(host, '[data-action="private-playback"]');
    await press(host, '[data-action="usenet-sort"][data-sort="status"]');
    assert.deepEqual(host.querySelectorAll(".stream").map(row => row.dataset.index), ["0", "1"]);
    assert.doesNotMatch(host.textContent, /Played fine/);
    await openDetail(host, [], "movie", "tt2"); await flush();
    await press(host, '[data-action="toggle-sources"]');
    assert.equal(host.querySelector('[data-action="usenet-sort"]'), null);
  } finally { webReleaseMemory.forgetAll(); cleanUp(host); }
});
