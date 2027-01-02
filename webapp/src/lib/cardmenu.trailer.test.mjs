import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { fresh, deferred } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

// Real title cards, profile admission, TV key handling and trailer probe. Replace only the player and transport.
registerHooks({ resolve(spec, context, next) {
  if (/\/(cardmenu|tvnav)\.ts/.test(context.parentURL ?? "")) {
    const mock = {
      "./player": `export const play=async (...args)=>globalThis.trailerPlays.push(args),
        isPlayerOpen=()=>false, currentPlayToken=()=>0, close=()=>{}, dismissPlayerSurface=()=>false;`,
      "./playerControls": "export const hidePlayerControls=()=>false;",
    }[spec];
    if (mock) return { url: "data:text/javascript," + encodeURIComponent(mock), shortCircuit: true };
  }
  return next(spec, context);
} });

const movie = { id: "tt1234567", name: "Film & More", type: "movie" };
const series = { id: "tmdb:tv:42", name: "Show", type: "series" };
const tick = () => new Promise(resolve => setImmediate(resolve));
const chosen = "vortx.web.activeProfile.v1";
const dispatch = (node, type, extra) => {
  const event = new FakeEvent(type, { bubbles: true, isTrusted: true, ...extra });
  node.dispatchEvent(event);
  return event;
};

async function setup(t, { tv, kids, reply } = {}) {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const f = await fresh();
  const dom = createFakeDom();
  globalThis.document = dom.document;
  globalThis.HTMLElement = dom.FakeElement;
  dom.FakeElement.prototype.append = function (...nodes) { nodes.forEach(node => this.appendChild(node)); };
  document.querySelector = selector => document.body.querySelector(selector);
  document.documentElement.style = { setProperty() {}, removeProperty() {} };
  document.body.innerHTML = '<main id="main"></main><div id="detail-host"></div><div id="player" aria-hidden="true" class="hidden"></div>';
  globalThis.MutationObserver = class { observe() {} disconnect() {} };
  globalThis.requestAnimationFrame = () => 0;
  globalThis.getComputedStyle = () => ({ visibility: "visible" });
  Object.assign(window, { innerHeight: 800, innerWidth: 1200, setTimeout, clearTimeout });
  location.hash = "#/";
  location.search = tv ? "?tv=1" : "";
  f.local.setItem("vortx.web.profiles.v1", JSON.stringify([{ id: "one", name: "First", kids }, { id: "two", name: "Other" }]));
  f.local.setItem(chosen, "one");
  f.vault.startSessionAuthority();
  const board = await import("../views/board.ts" + f.query);
  const { updateSettings } = await import("./settings.ts" + f.query);
  updateSettings({ trailerLanguage: "fr", audioLang: "en", autoplayTrailers: false, trailerAutoplayTeasersOnly: true });
  const { initCardMenu } = await import("./cardmenu.ts" + f.query);
  initCardMenu();
  const nav = await import("./tvnav.ts" + f.query);
  if (tv) nav.initTvPlatform();
  const calls = [], plays = globalThis.trailerPlays = [];
  globalThis.fetch = async (url, options) => {
    calls.push({ url, options });
    return reply ?? new Response(null, { status: 302 });
  };
  const host = document.getElementById("main");
  const render = (item = movie, kind) => {
    host.innerHTML = kind ? board.removableCard(item, kind, "Remove", 0.25) : board.posterCard(item);
    return host.querySelector("a.poster");
  };
  const menu = () => document.querySelector(".ctx-menu");
  const trailer = () => menu()?.children.find(button => button.textContent.trim() === "Play Trailer");
  const open = card => dispatch(card, "contextmenu", { clientX: 10, clientY: 24 });
  const advance = async ms => { t.mock.timers.tick(ms); await tick(); };
  return { ...f, render, open, menu, trailer, calls, plays, advance, nav, board, host };
}

for (const [label, kind, item] of [["catalogue", undefined, movie], ["Continue Watching", "cw", series],
  ["Library", "lib", movie], ["Watchlist", "watchlist", series]]) {
  test(label + " resolves the full trailer only after selection, without details or progress", async t => {
    const f = await setup(t);
    const card = f.render(item, kind);
    const writes = f.local.writes.length;
    assert.equal(f.open(card).defaultPrevented, true);
    assert.ok(f.trailer());
    await f.advance(1500);
    assert.deepEqual([f.calls.length, f.plays.length], [0, 0]);
    f.trailer().click();
    await tick();
    assert.equal(f.calls.length, 1);
    const url = "https://trailer.vortx.tv/yt/lang/" + encodeURIComponent(item.id) + "?lang=fr&type=" + (item.type === "movie" ? "movie" : "tv");
    assert.equal(f.calls[0].url, url);
    assert.equal(f.calls[0].options.referrerPolicy, "no-referrer");
    assert.equal(f.calls[0].options.credentials, "omit");
    assert.deepEqual(f.plays, [[url, item.name + " · Trailer", { trailer: true }]]);
    assert.equal(f.menu(), null);
    assert.equal(location.hash, "#/");
    assert.equal(document.activeElement, card);
    assert.equal(f.local.writes.length, writes);
  });
}

test("touch hold consumes the release click and never treats a swipe as a hold", async t => {
  const f = await setup(t);
  const card = f.render();
  const down = () => dispatch(card, "touchstart", { touches: [{ clientX: 5, clientY: 5 }] });
  down(); dispatch(card, "touchmove"); await f.advance(500);
  assert.equal(f.menu(), null);
  down(); await f.advance(450); dispatch(card, "touchend");
  assert.equal(dispatch(card, "click", { detail: 1 }).defaultPrevented, true);
  assert.ok(f.trailer());
  f.trailer().click();
  await tick();
  assert.equal(f.plays.length, 1);
});

test("TV OK distinguishes a tap from a hold, scopes arrows and Back, and ignores held repeats", async t => {
  const f = await setup(t, { tv: true });
  const card = f.render();
  let taps = 0;
  card.addEventListener("click", () => taps++);
  card.focus();
  const key = (name, repeat = false) => document.activeElement.dispatchEvent(keydown(name, { repeat, isTrusted: true }));
  const up = () => dispatch(document.activeElement, "keyup", { key: "Enter" });
  key("Enter"); await f.advance(200); up();
  assert.equal(taps, 1);
  key("Enter"); await f.advance(450); key("Enter", true); up();
  assert.equal(taps, 1);
  assert.ok(f.trailer());
  assert.equal(document.activeElement, f.menu().children[0]);
  key("ArrowDown"); assert.equal(document.activeElement, f.menu().children[1]);
  key("GoBack");
  assert.equal(f.menu(), null);
  assert.equal(document.activeElement, card);
  key("ContextMenu");
  assert.ok(f.trailer());
  key("ArrowUp");
  assert.equal(document.activeElement, f.trailer());
  key("Enter");
  await tick();
  assert.deepEqual([taps, f.plays.length, location.hash], [1, 1, "#/"]);
});

test("keyboard and controller return focus without leaving the catalogue", async t => {
  const f = await setup(t);
  const card = f.render();
  card.focus();
  card.dispatchEvent(keydown("F10", { shiftKey: true }));
  assert.ok(f.trailer());
  assert.ok(f.nav.controllerNavigate("back"));
  assert.equal(document.activeElement, card);
  assert.equal(f.menu(), null);
  assert.equal(location.hash, "#/");
});

test("live, scheduled, malformed and private identifiers cannot be sent to the trailer service", async t => {
  const f = await setup(t);
  for (const extra of [{ type: "tv" }, { type: "series", behaviorHints: { isLive: true } }, { isScheduled: true },
    { id: "tt0000000" }, { id: "tmdb:tv:7" }, { id: "provider:private" }, { id: "tt1234567:1:3" }, { id: "tt1234567?token=x" }]) {
    f.open(f.render({ ...movie, ...extra }));
    assert.equal(f.trailer(), undefined, JSON.stringify(extra));
  }
  assert.deepEqual(f.calls, []);
});

test("Kids retain local menu actions without an external trailer action", async t => {
  const f = await setup(t, { kids: true });
  f.open(f.render());
  assert.ok(f.menu());
  assert.equal(f.trailer(), undefined);
  assert.deepEqual(f.calls, []);
});

test("private Detail and covered, detached or replaced posters cannot start a request", async t => {
  const f = await setup(t);
  const card = f.render();
  f.open(card);
  assert.ok(f.trailer());
  const detail = document.getElementById("detail-host");
  detail.classList.add("active");
  detail.innerHTML = '<button data-action="private-playback" aria-pressed="true"></button>';
  f.trailer().click();
  detail.appendChild(card);
  f.open(card);
  assert.equal(f.trailer(), undefined);
  detail.classList.remove("active");
  f.open(f.render());
  const action = f.trailer();
  f.render(series);
  action.click();
  assert.deepEqual(f.calls, []);
});

for (const reason of ["profile", "route", "Back", "replacement", "player", "hidden", "timeout"]) {
  test("a late trailer probe cannot play after " + reason, async t => {
    const pending = deferred();
    const f = await setup(t, { reply: pending.promise });
    const card = f.render();
    f.open(card);
    assert.ok(f.trailer());
    f.trailer().click();
    await tick();
    assert.equal(f.calls.length, 1);
    if (reason === "profile") f.local.setItem(chosen, "two"); // Before storage delivery.
    if (reason === "route") location.hash = "#/library";
    if (reason === "Back") card.dispatchEvent(keydown("Escape"));
    if (reason === "replacement") f.open(f.render(series));
    if (reason === "player") document.getElementById("player").setAttribute("aria-hidden", "false");
    if (reason === "hidden") { document.hidden = true; document.dispatchEvent(new FakeEvent("visibilitychange")); }
    if (reason === "timeout") await f.advance(16000);
    if (["Back", "replacement", "hidden", "timeout"].includes(reason)) assert.ok(f.calls[0].options.signal.aborted);
    pending.resolve(new Response(null, { status: 302 }));
    await tick();
    assert.deepEqual(f.plays, []);
  });
}

test("missing trailers leave the title available and give an accessible explanation", async t => {
  const f = await setup(t, { reply: new Response(null, { status: 404 }) });
  const card = f.render();
  f.open(card);
  assert.ok(f.trailer());
  f.trailer().click();
  await tick();
  assert.deepEqual(f.plays, []);
  assert.equal(location.hash, "#/");
  assert.match(document.querySelector('[role="status"]')?.textContent ?? "", /trailer.*unavailable/i);
});

test("a primary mouse hold opens the menu without navigating, while a drag or short click stays ordinary", async t => {
  const f = await setup(t);
  const card = f.render();
  const down = () => dispatch(card, "pointerdown", { pointerType: "mouse", pointerId: 1, button: 0, clientX: 10, clientY: 10 });
  const up = () => dispatch(card, "pointerup", { pointerType: "mouse", pointerId: 1, button: 0 });
  down(); await f.advance(100); up(); await f.advance(500);
  assert.equal(dispatch(card, "click", { detail: 1 }).defaultPrevented, false);
  down(); dispatch(card, "pointermove", { pointerId: 1, clientX: 80, clientY: 10 }); await f.advance(500); up();
  assert.equal(f.menu(), null);
  down(); await f.advance(450); up();
  assert.equal(dispatch(card, "click", { detail: 1 }).defaultPrevented, true);
  assert.ok(f.trailer());
  assert.deepEqual(f.calls, []);
});

test("a native context event during touch does not leak a synthetic click to the poster", async t => {
  const f = await setup(t);
  const card = f.render();
  dispatch(card, "touchstart", { touches: [{ clientX: 10, clientY: 25 }] });
  await f.advance(350);
  f.open(card);
  const menu = f.menu();
  assert.ok(menu);
  assert.equal(dispatch(card, "touchend").defaultPrevented, true);
  assert.equal(dispatch(card, "click", { detail: 1 }).defaultPrevented, true);
  assert.equal(f.menu(), menu);
  assert.equal(f.calls.length, 0);
});

test("a featured Play link retains the viewer and catalogue that painted it", async t => {
  const f = await setup(t);
  f.host.innerHTML = '<section id="featured" class="featured"></section>';
  let current = true;
  f.board.mountFeatured([movie], () => current, () => true);
  t.after(() => f.board.disposeFeatured());
  const hero = f.host.querySelector(".featured-actions a");
  f.open(hero);
  assert.ok(f.trailer());
  current = false;
  f.trailer().click();
  await tick();
  assert.deepEqual(f.calls, []);
  f.open(hero);
  assert.equal(f.menu(), null);
});

test("while a trailer is resolving, moving to another card cancels before the player opens", async t => {
  const pending = deferred();
  const f = await setup(t, { reply: pending.promise });
  f.host.innerHTML = f.board.posterCard(movie) + f.board.posterCard(series);
  const [first, second] = f.host.querySelectorAll("a.poster");
  f.open(first);
  f.trailer().click();
  await tick();
  second.focus(); dispatch(second, "focusin");
  assert.equal(f.calls[0].options.signal.aborted, true);
  pending.resolve(new Response(null, { status: 302 }));
  await tick();
  assert.deepEqual(f.plays, []);
});

test("TV smooth scrolling cannot consume an OK tap or the following hold", async t => {
  const f = await setup(t, { tv: true });
  const card = f.render();
  let taps = 0;
  card.addEventListener("click", () => taps++);
  card.focus();
  for (const delay of [100, 500]) {
    card.dispatchEvent(keydown("Enter"));
    dispatch(f.host, "scroll");
    await f.advance(delay);
    dispatch(document.activeElement, "keyup", { key: "Enter" });
    assert.equal(taps, 1);
  }
  window.dispatchEvent(new Event("scroll"));
  assert.ok(f.trailer());
  assert.deepEqual(f.calls, []);
});

test("a controller direction at the end of a rail still reports viewer activity", async t => {
  const f = await setup(t);
  f.host.innerHTML = '<section id="featured" class="featured preview-playing"></section>' + f.board.posterCard(movie);
  const card = f.host.querySelector("a.poster");
  card.focus();
  let activity = 0;
  window.addEventListener("vortx:controller-input", () => activity++);
  assert.equal(f.nav.controllerNavigate("moveRight"), true);
  assert.equal(document.activeElement, card);
  assert.equal(activity, 1);
});

test("saving before a lightweight poster loads keeps its existing artwork without a request", async t => {
  const f = await setup(t);
  const { browserLibraryItems } = await import("./store.ts" + f.query);
  const poster = "https://art.invalid/film.jpg";
  f.host.innerHTML = f.board.posterCard({ ...movie, poster }, undefined, false, false, false, true);
  const card = f.host.querySelector("a.poster");
  assert.equal(card.querySelector("img").hasAttribute("src"), false);
  f.open(card);
  f.menu().children.find(button => button.textContent.trim() === "Add to Library").click();
  assert.equal(browserLibraryItems()[0].poster, poster);
  assert.deepEqual(f.calls, []);
});

for (const stage of ["ordinary", "queued", "loaded"]) {
  test("a saved " + stage + " small-screen poster restores its original artwork on a larger display", async t => {
    const f = await setup(t);
    const { browserLibraryItems } = await import("./store.ts" + f.query);
    const { updateSettings } = await import("./settings.ts" + f.query);
    const { catalogueArtwork } = await import("./browsePresentation.ts" + f.query);
    const poster = "https://image.tmdb.org/t/p/original/cover.jpg";
    const deferred = stage !== "ordinary";
    updateSettings({ lightweightBrowsing: deferred });
    f.host.innerHTML = f.board.posterCard({ ...movie, poster }, undefined, false, false, false, deferred);
    const card = f.host.querySelector("a.poster");
    if (stage === "loaded") {
      const previous = globalThis.IntersectionObserver;
      globalThis.IntersectionObserver = class {
        constructor(run) { this.run = run; }
        observe(target) { this.run([{ target, isIntersecting: true }]); }
        unobserve() {}
        disconnect() {}
      };
      const queue = catalogueArtwork(() => true);
      t.after(() => { queue.dispose(); globalThis.IntersectionObserver = previous; });
      queue.track(card);
      await f.advance(120);
    }
    const image = card.querySelector("img");
    assert.equal(image.getAttribute(stage === "queued" ? "data-poster-src" : "src"), "https://image.tmdb.org/t/p/w185/cover.jpg");
    f.open(card);
    f.menu().children.find(button => button.textContent.trim() === "Add to Library").click();
    const saved = browserLibraryItems()[0];
    assert.equal(saved.poster, poster);
    Object.assign(window, { innerWidth: 2560, innerHeight: 1440 });
    updateSettings({ lightweightBrowsing: false });
    assert.equal(f.render(saved).querySelector("img").getAttribute("src"), poster);
    assert.deepEqual(f.calls, []);
  });
}

test("readable poster and menu labels never replace the original Library title", async t => {
  const f = await setup(t);
  const { browserLibraryItems } = await import("./store.ts" + f.query);
  const item = { ...movie, name: 'Movie &#38;amp; &quot;Sequel&quot; &#60;button&#62;' };
  const card = f.render(item);
  assert.equal(card.getAttribute("title"), 'Movie & "Sequel" <button>');
  f.open(card);
  assert.equal(f.menu().getAttribute("aria-label"), 'Movie & "Sequel" <button>');
  f.menu().children.find(button => button.textContent.trim() === "Add to Library").click();
  assert.equal(browserLibraryItems()[0].name, item.name);
  assert.deepEqual(f.calls, []);
});

test("a manual card retains only the validated trailer key and cannot hand off after a card or profile swap", async t => {
  const f = await setup(t);
  const card = f.render({ ...movie, trailerStreams: [{ ytId: "bad&url=bad" }, { ytId: "abcdefghijk" }] });
  assert.equal(card.getAttribute("data-trailer-title"), "abcdefghijk");
  f.open(card);
  f.trailer().click();
  await tick();
  const { trailerChoice } = f.plays[0][2];
  document.getElementById("player").setAttribute("aria-hidden", "false");
  assert.equal(trailerChoice.id, "abcdefghijk");
  assert.equal(trailerChoice.current(), true);
  card.setAttribute("data-trailer-title", "otherTrailer");
  assert.equal(trailerChoice.current(), false);
  card.setAttribute("data-trailer-title", "abcdefghijk");
  f.local.setItem(chosen, "two");
  assert.equal(trailerChoice.current(), false);
});
