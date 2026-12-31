import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { fresh } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent } from "./fixtures/fakeDom.mjs";

const css = readFileSync(new URL("../styles/playerBrowse.css", import.meta.url), "utf8");

test("the desktop and inline launchers clear the system gesture area", () => {
  assert.match(css, /#player > \.pb-opener\s*\{[^}]*bottom: [^;]*env\(safe-area-inset-bottom/);
  assert.match(css, /\.pl-bottom > \.pb-opener\s*\{[^}]*env\(safe-area-inset-bottom/);
  assert.match(css, /\.pl-upcoming \.pb-opener\s*\{[^}]*bottom: [^;]*env\(safe-area-inset-bottom/);
});

test("wide cards have rounded artwork and reserve space for the TV lift and ring", () => {
  assert.match(css, /\.pb-art\s*\{[^}]*border-radius:\s*var\(--pb-radius\)/);
  assert.match(css, /html\.tv \.pb-titles\s*\{[^}]*--pb-radius: 26px/);
  assert.match(css, /html\.tv \.pb-titles \.pb-strip\s*\{[^}]*390px/);
  assert.match(css, /\.pb-titles \.pb-strip\s*\{[^}]*padding:[^;]*var\(--pb-gutter\)/);
  assert.match(css, /prefers-reduced-motion: no-preference[\s\S]*?\.pb-card:focus\s*\{[^}]*scale\(/);
  assert.doesNotMatch(css, /\.pb-card:hover[^{}]*\{[^}]*transform:/, "stationary cursors cannot lift a second card");
});

async function setup() {
  const { query } = await fresh();
  globalThis.HTMLElement = globalThis.HTMLButtonElement = class {};
  const { document, FakeElement } = createFakeDom({ Base: HTMLElement });
  globalThis.document = document;
  FakeElement.prototype.append = function(...nodes) { for (const node of nodes) this.appendChild(node); };
  FakeElement.prototype.replaceChildren = function(...nodes) { this.textContent = ""; this.append(...nodes); };
  const host = document.body.appendChild(document.createElement("div"));
  host.innerHTML = '<button id="pl-browse"></button>';
  const { mountPlayerBrowser } = await import("./playerBrowseView.ts" + query);
  return { host, query, mountPlayerBrowser, FakeElement };
}

test("revealed episodes use a wide series fallback, but a late image error cannot unmask a hidden card", async () => {
  const { host, mountPlayerBrowser } = await setup();
  const background = "https://art.invalid/wide", poster = "https://art.invalid/poster";
  const episodes = [
    { id: "a", season: 1, episode: 1 },
    { id: "b", season: 1, episode: 2, thumbnail: "https://art.invalid/still", rating: 7.2, title: "Hidden" },
  ];
  const drawer = mountPlayerBrowser(host, {
    item: { type: "series", id: "series", name: "Show", background, poster },
    current: () => true, metadataKey: () => "", episode: episodes[0], episodes: () => episodes,
    watched: () => new Set(), related: async () => [], play: () => assert.fail("selection must only reveal"),
  }, { allowed: () => true, seconds: () => 20, show() {} });
  try {
    assert.ok(drawer.open("titles", true));
    const [first, next] = host.querySelectorAll(".pb-episode");
    const picture = el => el.querySelector(".pb-image");
    assert.equal(picture(first)?.src, background);
    assert.equal(picture(next), null);
    assert.doesNotMatch(next.textContent, /Hidden/);
    next.onclick();
    assert.equal(picture(next).src, episodes[1].thumbnail);
    picture(next).dispatchEvent(new FakeEvent("error"));
    assert.equal(picture(next)?.src, background);
    assert.match(next.textContent, /7\.2/);
    picture(next).dispatchEvent(new FakeEvent("error"));
    const last = picture(next);
    assert.equal(last.src, poster);
    assert.ok(last.classList.contains("pb-fit"));
    next.onblur();
    last.dispatchEvent(new FakeEvent("error"));
    assert.equal(picture(next), null);
    assert.ok(next.querySelector(".pb-concealed"));
    assert.doesNotMatch(next.textContent, /Hidden/);
  } finally { drawer.dispose(); }
});

test("More like this puts a valid local score on the art, leaving unknowns blank and options clear", async () => {
  const { query, host, mountPlayerBrowser } = await setup();
  const { hiddenRecommendations } = await import("./hiddenRecommendations.ts" + query);
  localStorage.setItem("vortx.web.profiles.v1", JSON.stringify([{ id: "one", name: "One", look: {} }]));
  localStorage.setItem("vortx.web.activeProfile.v1", "one");
  let requests = 0;
  globalThis.fetch = async () => { requests++; throw Error("No rating requests"); };
  const choices = [
    { imdbRating: "8.34", rating: 5.1 }, { links: [{ category: "IMDb", name: "7.5" }] },
    { rating: 9 }, { vote_average: 6.84 }, {}, { imdbRating: "0" },
    { imdbRating: "10.9" }, { rating: "8.3 <invalid>", links: [null] },
  ].map((facts, index) => ({ type: "movie", id: "movie-" + index, name: "Film " + index, ...facts }));
  const drawer = mountPlayerBrowser(host, {
    item: { type: "movie", id: "current", name: "Movie" }, current: () => true,
    metadataKey: () => "", episodes: () => [], recommendations: hiddenRecommendations(), related: async () => choices,
  }, { allowed: () => true, seconds: () => 6, show() {} });
  try {
    drawer.open("titles", true);
    await new Promise(resolve => setImmediate(resolve));
    const scores = host.querySelectorAll(".pb-card").map(card => card.querySelector(".pb-art")?.querySelector(".pb-score")?.textContent);
    assert.deepEqual(scores, ["★ 8.3", "★ 7.5", "★ 9.0", "★ 6.8", undefined, undefined, undefined, undefined]);
    assert.match(css, /\.pb-pick \.pb-score\s*\{[^}]*inset:[^;]* auto auto /);
    assert.match(css, /\.pb-card:not\(\.pb-episode\)\s*\{[^}]*scroll-margin-block-end:[^;]*safe-area-inset-bottom/);
    assert.equal(requests, 0);
  } finally { drawer.dispose(); }
});

for (const mode of ["add-ons","same profile","selection","withdrawn","permission"]) {
  test("episode drawer checks the local viewer before discarding focus (" + mode + ")", async () => {
    const { host, mountPlayerBrowser } = await setup();
    const episodes = [1,2].map(episode => ({ id:String(episode),season:1,episode }));
    let current = true, allowed = true;
    const drawer = mountPlayerBrowser(host, {
      item: { type:"series", id:"series", name:"Show" },
      current: () => current, metadataKey: () => "", episode:episodes[0], episodes: () => episodes,
      watched: () => new Set(), related: async () => [], play: () => assert.fail("no unexpected play"),
    }, { allowed: () => allowed, seconds: () => 20, show() {} });
    try {
      assert.ok(drawer.open("titles",true));
      const opened = drawer.panel();
      const focus = document.activeElement;
      current = mode !== "withdrawn";
      allowed = mode !== "permission";
      window.dispatchEvent(mode === "add-ons" || mode === "permission" ? new Event("vortx:addons-changed") :
        new CustomEvent("vortx:profile-changed",{detail:{fromSync:mode !== "selection"}}));
      if (mode === "add-ons" || mode === "same profile") {
        assert.equal(drawer.panel(),opened);
        assert.equal(document.activeElement,focus);
      } else assert.ok(!drawer.panel());
    } finally { drawer.dispose(); }
  });
}

test("Back during entrance reverses the moving drawer rather than starting a competing exit", async () => {
  const { host, FakeElement, mountPlayerBrowser } = await setup();
  const animations = [];
  FakeElement.prototype.animate = function(frames) {
    const animation = { frames, currentTime: 70, playState: "running", reversed: false,
      reverse() { this.reversed = true; }, finished: new Promise(resolve => { this.finish = resolve; }) };
    animations.push(animation);
    return animation;
  };
  const drawer = mountPlayerBrowser(host, {
    item: { type: "movie", id: "film", name: "Film" }, current: () => true,
    metadataKey: () => "", episodes: () => [], related: async () => [],
  }, { allowed: () => true, seconds: () => 6, show() {} });
  try {
    drawer.open("titles", true);
    const panel = drawer.panel();
    assert.ok(drawer.back());
    assert.equal(animations.length, 1);
    assert.equal(animations[0].reversed, true);
    assert.equal(panel.inert, true);
    assert.equal(document.activeElement.id, "pl-browse");
    panel.querySelector(".pb-panel").finish();
    await Promise.resolve();
    assert.equal(panel.isConnected, false);
  } finally { drawer.dispose(); }
});
