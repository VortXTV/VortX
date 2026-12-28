import { test } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { createFakeDom } from "./fixtures/fakeDom.mjs";

// A game controller's choose, back and move presses (controllerNavigate). Unlike the TV remote keys these work in
// the browser build too, so they never depend on the TV layer being on; only Back from Home leaves the app, and
// only on a TV. Over the player only Back is handled for now. The player, router and DOM helpers are stand-ins
// that record what was asked of them.

const state = globalThis.__tvnavController = { open: false, surface: false, bar: false, route: "home", calls: [] };
const mocks = {
  "./player": `const s = globalThis.__tvnavController;
    export const isPlayerOpen = () => s.open;
    export const dismissPlayerSurface = () => { s.calls.push("surface"); const was = s.surface; s.surface = false; return was; };
    export const close = () => { s.calls.push("close"); s.open = false; };`,
  "./playerControls": `const s = globalThis.__tvnavController;
    export const hidePlayerControls = () => { s.calls.push("bar"); const was = s.open && s.bar; s.bar = false; return was; };`,
  "./router": `const s = globalThis.__tvnavController;
    export const navigate = (route) => { s.calls.push("navigate:" + route.name); s.route = route.name; };
    export const parseRoute = () => ({ name: s.route });`,
  "./dom": "export const el = (id) => globalThis.document.getElementById(id);",
};
registerHooks({
  resolve(specifier, context, next) {
    if (mocks[specifier] && /\/tvnav\.ts(\?.*)?$/.test(context.parentURL ?? "")) {
      return { url: "data:text/javascript," + encodeURIComponent(mocks[specifier]), shortCircuit: true };
    }
    return next(specifier, context);
  },
});

globalThis.HTMLElement = class extends EventTarget {};
const dom = createFakeDom({ Base: globalThis.HTMLElement });
globalThis.document = dom.document;
dom.document.querySelector = (selector) => dom.document.documentElement.querySelector(selector);
dom.document.querySelectorAll = (selector) => dom.document.documentElement.querySelectorAll(selector);
globalThis.getComputedStyle = () => ({ visibility: "visible" });
globalThis.MutationObserver = class { observe() {} };
globalThis.requestAnimationFrame = () => 0;
const exits = [];
globalThis.window = { addEventListener() {}, close() { exits.push("close"); } };
Object.defineProperty(globalThis, "navigator", { value: { userAgent: "Mozilla/5.0 (Macintosh) desktop browser" }, configurable: true });
globalThis.location = { search: "" };
globalThis.localStorage = { getItem: () => null };

const browser = await import("./tvnav.ts");

/** Home with a row of three posters, a search field and the tab bar. */
function paint() {
  dom.document.body.innerHTML = `
    <header class="brandbar"><a class="brand" href="#/">VortX</a></header>
    <main id="main">
      <input id="search" class="search-input" type="search">
      <a id="p1" class="poster" href="#/detail/1">One</a>
      <a id="p2" class="poster" href="#/detail/2">Two</a>
      <a id="p3" class="poster" href="#/detail/3">Three</a>
    </main>
    <div id="detail-host"><button id="play" class="btn-primary">Play</button></div>
    <nav class="tabbar"><a id="tab-home" class="tab active" href="#/">Home</a></nav>`;
  const at = (id, left, top) => {
    dom.document.getElementById(id).getBoundingClientRect = () => ({ left, top, right: left + 100, bottom: top + 150, width: 100, height: 150 });
  };
  at("search", 0, 0);
  at("p1", 0, 200);
  at("p2", 120, 200);
  at("p3", 240, 200);
  at("tab-home", 0, 600);
  at("play", 0, 0);
  dom.document.activeElement = dom.document.body;
}
const reset = (next = {}) => {
  Object.assign(state, { open: false, surface: false, bar: false, route: "home", calls: [] }, next);
  exits.length = 0;
  paint();
};
const focused = () => dom.document.activeElement.id;

test("the first press seats focus on the first poster, then the D-pad walks the row", () => {
  reset();
  assert.equal(browser.controllerNavigate("moveRight"), true);
  assert.equal(focused(), "p1", "nothing was focused, so the press seats focus");
  browser.controllerNavigate("moveRight");
  assert.equal(focused(), "p2");
  browser.controllerNavigate("moveRight");
  browser.controllerNavigate("moveRight");
  assert.equal(focused(), "p3", "the end of the row stays put");
  browser.controllerNavigate("moveDown");
  assert.equal(focused(), "tab-home");
  browser.controllerNavigate("moveUp");
  assert.equal(focused(), "p1", "up from the tab lands in the same column");
  browser.controllerNavigate("moveRight");
  assert.equal(focused(), "p2");
});

test("choose activates the focused item, but the first choose only seats focus", () => {
  reset();
  const clicks = [];
  dom.document.body.addEventListener("click", (event) => clicks.push(event.target.id));
  assert.equal(browser.controllerNavigate("select"), true);
  assert.deepEqual(clicks, [], "nothing is opened by a press that only found where focus starts");
  assert.equal(focused(), "p1");
  browser.controllerNavigate("select");
  assert.deepEqual(clicks, ["p1"]);
});

test("choose never presses a poster hidden behind the title page: it seats focus on Play first", () => {
  reset();
  const clicks = [];
  dom.document.body.addEventListener("click", (event) => clicks.push(event.target.id));
  const detail = dom.document.getElementById("detail-host");
  // An open episode starts with its Episodes button, so the first thing on the page is not the one to land on.
  detail.innerHTML = `<button id="episodes" class="back" data-action="close-episode">Episodes</button>
    <button id="loading" class="btn-primary is-disabled" disabled>Finding the best source</button>
    <button id="play" class="btn-primary" data-action="play-best">Play</button>`;
  dom.document.getElementById("p1").focus();
  browser.controllerNavigate("select");
  assert.deepEqual(clicks, ["p1"], "choosing the poster opens its title page");
  detail.classList.add("active"); // the title page now covers Home, and focus is still on the poster behind it
  assert.equal(browser.controllerNavigate("select"), true);
  assert.deepEqual(clicks, ["p1"], "the hidden poster is not pressed again");
  assert.equal(focused(), "play", "focus lands on Play in the title page");
  browser.controllerNavigate("select");
  assert.deepEqual(clicks, ["p1", "play"], "the next choose plays");
});

test("choose with focus lost to a page that was torn down seats focus and presses nothing", () => {
  reset();
  const clicks = [];
  dom.document.body.addEventListener("click", (event) => clicks.push(event.target.id));
  const gone = dom.document.getElementById("p2");
  gone.focus();
  gone.remove(); // the surface repainted under the focused control
  assert.equal(browser.controllerNavigate("select"), true);
  assert.deepEqual(clicks, []);
  assert.equal(focused(), "p1");
});

test("in a text field left and right stay with the caret, up and down leave it", () => {
  reset();
  dom.document.getElementById("search").focus();
  assert.equal(browser.controllerNavigate("moveLeft"), false);
  assert.equal(browser.controllerNavigate("moveRight"), false);
  assert.equal(focused(), "search");
  assert.equal(browser.controllerNavigate("moveDown"), true);
  assert.equal(focused(), "p1");
});

test("back leaves Detail, then heads Home, and in the browser never closes the app", () => {
  reset({ route: "detail" });
  dom.document.getElementById("detail-host").classList.add("active");
  assert.equal(browser.controllerNavigate("back"), true);
  assert.deepEqual(state.calls, ["navigate:home"]);
  reset({ route: "settings" });
  assert.equal(browser.controllerNavigate("back"), true);
  assert.deepEqual(state.calls, ["navigate:home"]);
  reset();
  assert.equal(browser.controllerNavigate("back"), false, "Home has nowhere further back in a browser tab");
  assert.deepEqual(exits, []);
});

test("over the player only back is used: a menu, then the bar, then the player", () => {
  reset({ open: true, surface: true, bar: true });
  for (const action of ["select", "moveUp", "moveDown", "moveLeft", "moveRight"]) {
    assert.equal(browser.controllerNavigate(action), false, `${action} is left to the player`);
  }
  assert.equal(browser.controllerNavigate("back"), true);
  assert.equal(browser.controllerNavigate("back"), true);
  assert.equal(browser.controllerNavigate("back"), true);
  assert.deepEqual(state.calls, ["surface", "surface", "bar", "surface", "bar", "close"]);
});

test("actions the focus layer does not own are not claimed", () => {
  reset();
  for (const action of ["playPause", "seekForward", "sources", "tracks", "info", "next", "previous", "bogus"]) {
    assert.equal(browser.controllerNavigate(action), false, action);
  }
});

test("on a TV, back from Home leaves for the launcher like the remote", async () => {
  globalThis.window.webOS = { platformBack: () => exits.push("platformBack") };
  const tv = await import("./tvnav.ts?tv=1");
  tv.initTvPlatform();
  reset();
  assert.equal(tv.controllerNavigate("back"), true);
  assert.deepEqual(exits, ["platformBack"]);
  delete globalThis.window.webOS;
});

test("Home Back dismisses the open layout and folder before leaving, and the D-pad can reach paste", () => {
  reset();
  const main = document.getElementById("main");
  main.innerHTML = '<button id="edit-catalogs" aria-expanded="true">Home layout</button><textarea id="paste"></textarea><button id="home-folder-0" data-home-folder aria-expanded="true">Movies</button>';
  const editor = document.getElementById("edit-catalogs"), folder = document.getElementById("home-folder-0");
  const closed = [];
  for (const button of [editor, folder]) button.addEventListener("click", () => {
    closed.push(button.id);
    button.setAttribute("aria-expanded", "false");
  });
  document.getElementById("paste").getBoundingClientRect = () => ({ left: 0, top: 40, right: 100, bottom: 80, width: 100, height: 40 });
  editor.focus();
  browser.controllerNavigate("moveDown");
  assert.equal(focused(), "paste");
  assert.equal(browser.controllerNavigate("back"), true);
  assert.equal(browser.controllerNavigate("back"), true);
  assert.deepEqual(closed, ["edit-catalogs", "home-folder-0"]);
});


test("Home Back closes a genre chooser before leaving the layout editor", () => {
  reset();
  document.getElementById("main").innerHTML = '<button id="edit-catalogs" aria-expanded="true">Done editing</button>' +
    '<div id="catalog-dashboard"><button data-genre-cancel>Cancel</button></div>';
  const editor = document.getElementById("edit-catalogs");
  const cancel = document.getElementById("catalog-dashboard").querySelector("[data-genre-cancel]");
  const closed = [];
  cancel.addEventListener("click", () => { closed.push("chooser"); cancel.remove(); });
  editor.addEventListener("click", () => { closed.push("editor"); editor.setAttribute("aria-expanded", "false"); });
  assert.equal(browser.controllerNavigate("back"), true);
  assert.deepEqual(closed, ["chooser"]);
  assert.equal(browser.controllerNavigate("back"), true);
  assert.deepEqual(closed, ["chooser", "editor"]);
});

test("controller Back cancels badge edits and then closes preferences before leaving Settings", () => {
  reset({ route: "settings" });
  const main = document.getElementById("main");
  main.innerHTML = '<div data-badge-editor><button data-badge-op="cancel">Cancel</button><button data-badge-op="done">Done</button></div>';
  const cancel = main.querySelector('[data-badge-op="cancel"]'), done = main.querySelector('[data-badge-op="done"]');
  cancel.addEventListener("click", () => { cancel.hidden = true; });
  done.addEventListener("click", () => { main.querySelector("[data-badge-editor]").hidden = true; });
  assert.equal(browser.controllerNavigate("back"), true);
  assert.ok(cancel.hidden);
  assert.equal(browser.controllerNavigate("back"), true);
  assert.ok(main.querySelector("[data-badge-editor]").hidden);
  assert.deepEqual(state.calls, []);
  assert.equal(browser.controllerNavigate("back"), true);
  assert.deepEqual(state.calls, ["navigate:home"]);
});

test("a TV search clears before leaving Detail and a held OK cannot open the newly focused episode", async () => {
  const { keydown } = await import("./fixtures/fakeDom.mjs");
  reset({ route: "detail" });
  const detail = document.getElementById("detail-host");
  detail.classList.add("active");
  detail.innerHTML = '<div class="episodes-section"><input class="episode-query" type="text"><button class="episode-clear">Clear</button><button class="episode" data-action="open-episode">S1E9</button></div>';
  const field = detail.querySelector("input"), clear = detail.querySelector(".episode-clear");
  const row = detail.querySelector(".episode");
  row.addEventListener("click", () => state.calls.push("play"));
  clear.addEventListener("click", () => { clear.hidden = true; field.value = ""; field.focus(); });
  globalThis.window.webOS = {};
  try {
    const tv = await import("./tvnav.ts?tv=1");
    tv.initTvPlatform();
    field.value = "9";
    field.focus();
    const composing = keydown("ArrowDown", { isComposing: true });
    field.dispatchEvent(composing);
    assert.equal(composing.defaultPrevented, false);
    assert.equal(document.activeElement, field);
    row.focus();
    row.dispatchEvent(keydown("Enter", { repeat: true }));
    assert.deepEqual(state.calls, []);
    row.dispatchEvent(keydown("Unidentified", { keyCode: 461 }));
    assert.equal(document.activeElement, field);
    assert.equal(field.value, "");
    field.dispatchEvent(keydown("Unidentified", { keyCode: 461, repeat: true }));
    assert.deepEqual(state.calls, []);
    field.dispatchEvent(keydown("Unidentified", { keyCode: 10009 }));
    assert.deepEqual(state.calls, ["navigate:home"]);
  } finally { delete globalThis.window.webOS; }
});

test("controller Back closes the season chart before clearing episode search or leaving Detail", () => {
  reset({ route: "detail" });
  const detail = document.getElementById("detail-host");
  detail.classList.add("active");
  detail.innerHTML = '<button data-action="season-chart" aria-expanded="true">Episodes</button><button class="episode-clear">Clear</button>';
  const actions = [];
  detail.addEventListener("click", event => actions.push(event.target.textContent));
  assert.equal(browser.controllerNavigate("back"), true);
  assert.deepEqual(actions, ["Episodes"]);
  assert.deepEqual(state.calls, []);
});

test("controller Back above the season chart dismisses the trailer first", () => {
  reset({ route: "detail" });
  const detail = document.getElementById("detail-host");
  detail.classList.add("active");
  detail.innerHTML = '<button data-action="season-chart" aria-expanded="true">Episodes</button>' +
    '<div class="trailer-overlay"><button data-action="close-trailer">Close</button></div>';
  const actions = [];
  detail.addEventListener("click", event => actions.push(event.target.textContent));
  assert.equal(browser.controllerNavigate("back"), true);
  assert.deepEqual(actions, ["Close"]);
  assert.deepEqual(state.calls, []);
});

test("Back dismisses the playback review before leaving Settings", () => {
  reset({ route: "settings" });
  const main = document.getElementById("main");
  main.innerHTML = '<div id="playback-check"><button data-check-close>Done</button></div>';
  const review = main.querySelector("#playback-check");
  review.querySelector("button").addEventListener("click", () => { review.hidden = true; });
  assert.ok(browser.controllerNavigate("back"));
  assert.ok(review.hidden);
  assert.equal(state.route, "settings");
  assert.ok(browser.controllerNavigate("back"));
  assert.equal(state.route, "home");
});

test("controller Back clears episode search, closes label editing and cancels a pending settings reset", () => {
  reset({ route: "detail" });
  const detail = dom.document.getElementById("detail-host");
  detail.classList.add("active");
  detail.innerHTML = '<button data-action="episode-options" aria-expanded="true">Done labelling</button>' +
    '<button class="episode-clear">Clear</button>';
  const clicks = [];
  detail.addEventListener("click", event => { clicks.push(event.target.textContent); event.target.remove(); });
  browser.controllerNavigate("back");
  browser.controllerNavigate("back");
  assert.deepEqual(clicks, ["Clear", "Done labelling"]);
  assert.deepEqual(state.calls, []);
  reset({ route: "settings" });
  const main = dom.document.getElementById("main");
  main.innerHTML = '<div data-episode-reset><button data-action="cancel-episode-reset">Cancel</button></div>';
  main.addEventListener("click", event => clicks.push(event.target.textContent));
  browser.controllerNavigate("back");
  assert.equal(clicks.at(-1), "Cancel");
  assert.deepEqual(state.calls, []);
});

test("controller Back retreats from the shortcut choice before leaving Settings", () => {
  reset({ route: "settings" });
  const main = document.getElementById("main");
  main.innerHTML = '<div id="playback-shortcuts"><button data-shortcut-op="back">Back</button></div>';
  const panel = document.getElementById("playback-shortcuts");
  const button = panel.querySelector("button");
  button.addEventListener("click", () => { panel.hidden = true; });
  button.focus();
  browser.controllerNavigate("back");
  assert.equal(panel.hidden, true);
  assert.equal(state.route, "settings");
  browser.controllerNavigate("back");
  assert.equal(state.route, "home");
});

test("expanded featured trailer keeps controller focus inside its controls and owns Back", () => {
  reset();
  const layer = document.getElementById("main").appendChild(document.createElement("div"));
  layer.id = "featured-expanded";
  layer.innerHTML = '<button id="close-preview" data-trailer-back>Back</button><button id="pause-preview">Pause</button>';
  let closed = 0;
  layer.querySelector("[data-trailer-back]").addEventListener("click", () => { closed++; });
  document.getElementById("p2").focus();
  assert.equal(browser.controllerNavigate("select"), true);
  assert.equal(focused(), "close-preview");
  assert.equal(browser.controllerNavigate("back"), true);
  assert.equal(closed, 1);
  assert.deepEqual(state.calls, []);
});
