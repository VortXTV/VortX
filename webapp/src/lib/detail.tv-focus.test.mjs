import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { existsSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { createFakeDom } from "./fixtures/fakeDom.mjs";

// The TV remote's place on the Detail overlay (LG and Samsung TV builds). Every press rebuilds the overlay's
// markup, so the focused button is replaced; the overlay puts focus back on the same control, or on the one the
// press opened, instead of leaving tvnav to seat it on the overlay's first button. The real Detail view renders
// into a small DOM; only transport, storage and the player are fixtures, as in detail.sources.test.mjs.
const mocks = {
  "../lib/addon": `export const fetchMeta=(a,t,id)=>globalThis.tvFocusFixture.meta(id);
    export const fetchStreams=(a,t,id)=>globalThis.tvFocusFixture.streams(id);
    export const fetchSimilar=async()=>[]; export const fetchSubtitles=async()=>[];`,
  "../lib/player": `export const play=async()=>{}; export const currentPlayToken=()=>1; export const setSkipSegments=()=>{};
    export const close=()=>{}; export const isPlayerOpen=()=>false;`,
  "../lib/desktop": `export const isDesktop=()=>false; export const nativePlaybackOwned=()=>false;`,
  "../lib/nativePlayer": `export const playNative=async()=>{}; export const releaseNative=()=>{};`,
  "../lib/store": `export const installedUrls=()=>[];
    export const captureProgressAdmission=()=>()=>true;
    export const cwPosition=()=>0; export const cwProgress=()=>0; export const cwResumeId=()=>null;
    export const inLibrary=()=>false; export const toggleLibrary=()=>{};
    export const hasNativeAccountProjection=()=>false; export const canEditAccountWatchlist=()=>false;
    export const inAccountWatchlist=()=>false; export const setAccountWatchlist=()=>false;`,
  "../lib/settings": `const base={useAddonOrder:true,hideWords:"",requireWords:"",safetyFilter:"off",audioLang:"en"};
    export const getSettings=()=>({...base,...(globalThis.tvFocusSettings??{})});
    export const updateSettings=(patch)=>{globalThis.tvFocusSettings={...(globalThis.tvFocusSettings??{}),...patch};};`,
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
const { openDetail, closeDetail, handleDetailClick } = await import("../views/detail.ts");
const flush = () => new Promise((resolve) => setImmediate(resolve));

const titled = (base, titles) => ({ transportUrl: base, addonName: base,
  streams: titles.map((name, i) => ({ url: `https://media.invalid/${base}/${i}`, name })) });
const movie = (id) => ({ id, type: "movie", name: id });
const SOURCES = [titled("a", ["Film 2160p DV HEVC", "Film 1080p HDR10 x264"]), titled("b", ["Film 1080p x265", "Film 720p"])];

/** A Detail overlay in the document, with the TV layer on or off. */
async function overlay({ tv = true, streams = async () => SOURCES } = {}) {
  globalThis.tvFocusFixture = { meta: async (id) => movie(id), streams };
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
