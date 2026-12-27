import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { registerHooks } from "node:module";
import { fileURLToPath } from "node:url";
import { runInNewContext } from "node:vm";
registerHooks({ resolve(specifier, context, next) {
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
    const candidate = new URL(specifier + ".ts", context.parentURL);
    if (existsSync(fileURLToPath(candidate))) return { url: candidate.href, shortCircuit: true };
  }
  return next(specifier, context);
} });
globalThis.location = { hash: "#/", search: "" };
const { parseRoute } = await import("./router.ts");

test("malformed percent escapes fall back to Home without disabling later valid navigation", () => {
  for (const hash of ["#/search/%", "#/discover/%zz", "#/detail/movie/%E0%A4%A", "#/detail/%/tt1"]) {
    location.hash = hash;
    assert.deepEqual(parseRoute(), { name: "home" }, hash);
  }
  location.hash = "#/search/caf%C3%A9"; assert.deepEqual(parseRoute(), { name: "search", query: "café" });
  location.hash = "#/detail/movie/opaque%2Fid"; assert.deepEqual(parseRoute(), { name: "detail", type: "movie", id: "opaque/id" });
});

test("the actual splash function tolerates denied storage reads and writes before shell startup", () => {
  const source = readFileSync(new URL("../main.ts", import.meta.url), "utf8");
  const body = source.match(/function dismissSplash\(\): void \{([\s\S]*?)\n\}/)?.[1];
  assert.ok(body, "test must execute the current main.ts splash body");
  for (const deny of ["getItem", "setItem"]) {
    let removed = 0; const timers = [];
    const sessionStorage = { getItem() { if (deny === "getItem") throw new Error("denied"); return null; }, setItem() { if (deny === "setItem") throw new Error("denied"); } };
    assert.doesNotThrow(() => runInNewContext(`(function () {${body}})()`, {
      sessionStorage, document: { getElementById: () => ({ remove() { removed++; } }) },
      window: { matchMedia: () => ({ matches: false }), setTimeout(fn) { timers.push(fn); } },
    }));
    assert.equal(timers.length, 1); timers[0](); assert.equal(removed, 1);
  }
});

test("TV reseating keeps focus inside the active Detail overlay instead of the background tab", async () => {
  let focused = null, queued;
  const leaf = (name) => ({ name, hidden: false, closest: () => null, getBoundingClientRect: () => ({ width: 100, height: 40 }), focus() { focused = name; }, scrollIntoView() {} });
  const detailButton = leaf("detail"), backgroundTab = leaf("background-tab");
  const detail = {
    classList: { contains: (name) => name === "active" },
    querySelectorAll: (selector) => selector.startsWith("a[href]") ? [detailButton] : [],
    matches: () => false, contains: (node) => node === detailButton,
  };
  globalThis.document = {
    body: {}, activeElement: null,
    documentElement: { classList: { add() {} } },
    getElementById: (id) => id === "detail-host" ? detail : null,
    querySelector: (selector) => selector === ".tab.active" ? backgroundTab : null,
    addEventListener() {},
  };
  globalThis.window = new EventTarget(); window.webOS = {};
  globalThis.getComputedStyle = () => ({ visibility: "visible" });
  globalThis.requestAnimationFrame = (fn) => { queued = fn; };
  globalThis.MutationObserver = class { observe() {} };
  const { initTvPlatform } = await import("./tvnav.ts");
  initTvPlatform(); assert.equal(typeof queued, "function"); queued();
  assert.equal(focused, "detail");
});

test("a VortX watch link in the hash opens the title page with its episode, time and play request", async () => {
  const { hashFor } = await import("./router.ts");
  location.hash = "#/watch/series/tt0903747?s=2&e=3&t=90&play=1";
  assert.deepEqual(parseRoute(),
    { name: "detail", type: "series", id: "tt0903747", season: 2, episode: 3, startSeconds: 90, play: true });
  assert.equal(hashFor(parseRoute()), "#/watch/series/tt0903747?s=2&e=3&t=90&play=1");
  location.hash = "#/watch/movie/a%2Fb";
  assert.deepEqual(parseRoute(), { name: "detail", type: "movie", id: "a/b" });
  // A plain title keeps the older detail hash, and a link the parser refuses falls back to Home.
  assert.equal(hashFor({ name: "detail", type: "movie", id: "a/b" }), "#/detail/movie/a%2Fb");
  for (const hash of ["#/watch/series/tt1?t=90", "#/watch/channel/tt1", "#/watch/movie/tt1?play=yes", "#/watch/movie"]) {
    location.hash = hash;
    assert.deepEqual(parseRoute(), { name: "home" }, hash);
  }
});

test("a vortx.tv watch path is moved into the hash before the first route renders", async () => {
  const { adoptWatchPath } = await import("./router.ts");
  const calls = [];
  const history = { replaceState: (...args) => calls.push(args) };
  assert.equal(adoptWatchPath({ pathname: "/watch/series/tt1", search: "?s=1&e=2", hash: "" }, history), true);
  assert.deepEqual(calls, [[null, "", "/#/watch/series/tt1?s=1&e=2"]]);
  // Any other path, or a hash route already given, is left alone.
  assert.equal(adoptWatchPath({ pathname: "/", search: "", hash: "" }, history), false);
  assert.equal(adoptWatchPath({ pathname: "/watch/movie/tt1", search: "", hash: "#/settings" }, history), false);
  assert.equal(calls.length, 1);
  const main = readFileSync(new URL("../main.ts", import.meta.url), "utf8");
  assert.ok(main.indexOf("adoptWatchPath(location, history)") < main.indexOf("onRouteChange("));
});

test("a title route swapped in place changes the address without a new history entry", async () => {
  const { replaceRoute } = await import("./router.ts");
  const saved = globalThis.history;
  const calls = [];
  try {
    globalThis.history = { replaceState: (...args) => calls.push(args) };
    replaceRoute({ name: "detail", type: "series", id: "tt1", season: 2, episode: 3 });
    replaceRoute({ name: "detail", type: "movie", id: "a/b" });
    assert.deepEqual(calls, [[null, "", "#/watch/series/tt1?s=2&e=3"], [null, "", "#/detail/movie/a%2Fb"]]);
    // A browser that refuses the change keeps the page working.
    globalThis.history = { replaceState() { throw new Error("denied"); } };
    assert.doesNotThrow(() => replaceRoute({ name: "home" }));
  } finally {
    globalThis.history = saved;
  }
});

test("BingeCat links open a dedicated form without submitting text from shared links", async () => {
  const { hashFor } = await import("./router.ts");
  const before = location.hash;
  try {
    location.hash = "#/bingecat/untrusted%20text";
    assert.deepEqual(parseRoute(), { name: "search", query: "", bingecat: true });
    assert.equal(hashFor({ name: "search", query: "local only", bingecat: true }), "#/bingecat/");
  } finally { location.hash = before; }
});
