import test, { beforeEach, afterEach } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

// Real Add-ons, board, Discover, search, Detail, vault, profile and provider clients. No external requests.
registerHooks({ resolve(specifier, context, next) {
  if (specifier === "../styles/live.css") return { url:"data:text/javascript,", shortCircuit:true };
  if (specifier === "../lib/player" && context.parentURL.endsWith("detail.ts")) {
    return { url: "data:text/javascript," + encodeURIComponent(`
      export const play=async(url,title,options)=>globalThis.episodePlays.push(options);
      export const currentPlayToken=()=>globalThis.episodePlays.length;
      export const isPlayerOpen=()=>false, close=()=>{}, setSkipSegments=()=>{};`), shortCircuit:true };
  }
  if (specifier === "../lib/skip" && context.parentURL.endsWith("detail.ts")) {
    return { url:"data:text/javascript,export const fetchSkipSegments=async()=>[]", shortCircuit:true };
  }
  if (specifier === "../lib/trailer" && context.parentURL.endsWith("detail.ts")) {
    return { url: "data:text/javascript,export const resolveBackendTrailer=async()=>null,userTrailerLang=()=>'en'", shortCircuit: true };
  }
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
    return { url: new URL(specifier + ".ts", context.parentURL).href, shortCircuit: true };
  }
  return next(specifier, context);
} });
globalThis.HTMLElement = class extends EventTarget {};
const dom = createFakeDom({ Base: HTMLElement });
globalThis.document = dom.document;
document.documentElement.style = { setProperty() {}, removeProperty() {} };
document.querySelectorAll = selector => document.documentElement.querySelectorAll(selector);
document.querySelector = selector => document.documentElement.querySelector(selector);
dom.FakeElement.prototype.insertAdjacentHTML = function (where, html) {
  assert.equal(where, "beforeend");
  this.innerHTML += html;
};
globalThis.location = { hash: "#/addons", href: "https://app.invalid/" };
globalThis.window = Object.assign(new EventTarget(), { setInterval:()=>1, clearInterval:()=>{}, clearTimeout:()=>{} });
globalThis.requestAnimationFrame = () => 0;
const saved = new Map();
let quota = false;
globalThis.localStorage = {
  getItem: k => saved.get(k) ?? null,
  setItem(k, v) { if (quota) throw Error("quota"); saved.set(k, v); },
  removeItem(k) { if (quota) throw Error("quota"); saved.delete(k); },
};
window.localStorage = globalThis.localStorage;
globalThis.sessionStorage = { getItem: () => null };
const rosterKey = "vortx.web.profiles.v1", selected = "vortx.web.activeProfile.v1";
const roster = [{ id: "one", name: "Owner", look: {} }, { id: "two", name: "Guest", look: {} }];
saved.set(rosterKey, JSON.stringify(roster));
const sessionKey = "vortx.session.v1";
const session = token => JSON.stringify({account:{id:"account"},token,dataKey:btoa("x".repeat(32))});
const vault = await import("./vault.ts");
vault.startSessionAuthority();
const { renderAddons, wireAddons } = await import("../views/addons.ts");
const { renderBoardShell, loadBoard, disposeFeatured } = await import("../views/board.ts");
const { disposeLibrary } = await import("../views/library.ts");
const { disposeDiscover, renderDiscoverShell, loadDiscover, loadMoreDiscover } = await import("../views/discover.ts");
const { renderSearchShell, bindSearchForm, disposeSearch, loadSearch, loadMoreSearch, updateSearchSuggestions } = await import("../views/search.ts");
const { openDetail, closeDetail, handleDetailClick, refreshDesktopSources, retainSyncedEpisode } = await import("../views/detail.ts");
const store = await import("./store.ts"), profiles = await import("./profiles.ts");
const host = document.body.appendChild(document.createElement("main"));
const tick = () => new Promise(resolve => setImmediate(resolve));
const installed = "vortx.web.addons.v1";
const make = (name, type="movie") => ({ transportUrl: "https://" + name + ".invalid/secret-" + name + "/manifest.json",
  manifest: { id: "shared", name, resources:["catalog","stream","meta"], catalogs:[{id:name, name, type, extraSupported:["search","skip"]}] } });
const A = make("Alpha"), B = make("Bravo","series"), C = make("Charlie","tv");
const base = [A, B, C];
const allow = list => saved.set(installed, JSON.stringify(list.map(a=>a.transportUrl)));
const requests = [];
let pending, missingMeta, missingEpisodes, streamReply, customMeta;
const wait = (...ids) => { for (const id of ids) pending.set(id, Promise.withResolvers()); };
async function finish(...ids) { for (const id of ids) { pending.get(id).resolve(); await tick(); } }
globalThis.fetch = async url => {
  const { hostname, pathname } = new URL(url);
  const id = hostname.split(".")[0];
  if (pathname.endsWith("/manifest.json")) return Response.json({});
  requests.push([id, pathname]);
  await pending.get(id)?.promise;
  if (pathname.includes("/meta/") && customMeta) return Response.json({meta: customMeta});
  if (pathname.includes("/stream/") && streamReply) return streamReply(id, pathname);
  if (pathname.includes("/meta/") && id === missingMeta) return Response.json({});
  if (pathname.includes("/meta/series/") && id === missingEpisodes) {
    return Response.json({meta:{id:"tt123",type:"series",name:"Series"}});
  }
  if (pathname.includes("/meta/series/")) return Response.json({meta:{id:"tt123",type:"series",name:"Series",
    videos:[1,2].map(episode=>({id:"tt123:1:"+episode,season:1,episode,title:"Part "+episode}))}});
  if (pathname.includes("/meta/")) return Response.json({ meta:{id:"tt123", type:"movie", name:"Movie"} });
  if (pathname.includes("/stream/")) return Response.json({streams:[{name:"1080p", url:"https://media.invalid/"+id}]});
  const page = pathname.includes("skip=");
  return Response.json({metas:[{id:page?id+"-more":id, name:id, type:"movie"},
    {id:"overlap", name:"same-"+id, type:"movie"}]});
};
const show = (list=base) => { renderAddons(host,list,()=>assert.fail("unexpected account mutation")); wireAddons(host); };
const find = selector => host.querySelector(selector);
const panel = () => find("#addon-order");
const names = () => panel().querySelectorAll("[data-order-name]").map(n=>n.textContent);
const pick = task => click('[data-order-task="'+task+'"]');
const move = (index,dir="up") => click('[data-order-move="'+dir+'"][data-index="'+index+'"]');
function click(selector) {
  const button = find(selector);
  assert.ok(button && !button.disabled, "enabled " + selector);
  button.focus();
  button.click();
}
const local = () => [...saved].filter(([k])=>k.startsWith("vortx.web.addon-order."));
function arrange() {
  show();
  pick("catalog"); move(2); move(1);
  pick("stream"); move(1);
  pick("search"); move(2);
}
beforeEach(() => {
  streamReply=null; customMeta=null; quota=false; missingMeta=null; missingEpisodes=null; pending=new Map(); requests.length=0;
  for (const [k] of [...local(), ...policyEntries()]) saved.delete(k);
  // A deleted and restored viewer gets a new slot. Reset the fixture with
  // that slot so a later test doesn't simulate a second profile replacement.
  roster[1].recommendationSlot = profiles.profiles().find(row => row.id === "two")?.recommendationSlot;
  saved.set(rosterKey, JSON.stringify(roster)); saved.set(selected,"one");
  allow(base);
  host.innerHTML="";
});
afterEach(() => { closeDetail(); });

// The same poster, admission and Detail code serves web, the desktop shell and packaged TVs.
async function focusedMovie(t, { enabled = true, frozen = true, tv = false } = {}) {
  const { bindFocusLookup } = await import("./focusLookup.ts");
  const { sourcePreferences, sourcePreferenceEditor } = await import("./sourcePreferences.ts");
  const { CINEMETA_URL } = await import("./addon.ts");
  const { posterCard } = await import("../views/board.ts");
  const { parseRoute } = await import("./router.ts");
  const first = { transportUrl: CINEMETA_URL, manifest: { id: "meta", name: "Movie details", resources: ["meta"] } };
  const providers = [first, A, B];
  allow(providers);
  const film = { id: "tt1234567", type: "movie", name: "Selected movie" };
  const list = document.body.appendChild(document.createElement("main"));
  list.innerHTML = '<div class="board">' + [film, { ...film, id: "tt7654321" }, { ...film, type: "series" },
    { ...film, id: "tmdb:123" }].map(item => posterCard(item)).join("") + '</div>';
  const cards = list.querySelectorAll("a.poster");
  const prior = { hash: location.hash, fetch, hidden: document.hidden, hasFocus: document.hasFocus,
    hit: document.elementFromPoint, connection: navigator.connection, getBattery: navigator.getBattery };
  document.hasFocus = () => true;
  document.hidden = false;
  const link = navigator.connection = new EventTarget();
  location.hash = "#/";
  if (tv) document.documentElement.classList.add("tv");
  if (frozen) {
    t.mock.timers.enable({ apis: ["setTimeout", "Date"], now: 100_000 });
    t.mock.method(performance, "now", () => Date.now());
  }
  const calls = [], meta = Promise.withResolvers(), slow = Promise.withResolvers();
  const toggle = () => sourcePreferenceEditor().toggle("lookUpOnFocus");
  if (!!sourcePreferences().lookUpOnFocus !== enabled) toggle();
  globalThis.episodePlays = [];
  globalThis.fetch = async (url, options) => {
    const { hostname, pathname } = new URL(url);
    calls.push({ pathname, options });
    if (pathname.includes("/meta/")) return (await meta.promise).clone();
    assert.match(pathname, /\/stream\/movie\/tt\d+\.json$/);
    if (hostname === "bravo.invalid") await slow.promise;
    return Response.json({ streams: [direct(hostname)] });
  };
  const scope = bindFocusLookup(() => providers);
  t.after(() => {
    scope.dispose();
    closeDetail();
    slow.resolve();
    meta.resolve(Response.json({ meta: film }));
    globalThis.fetch = prior.fetch;
    list.remove();
    document.hidden = prior.hidden;
    document.hasFocus = prior.hasFocus;
    document.elementFromPoint = prior.hit;
    navigator.connection = prior.connection;
    navigator.getBattery = prior.getBattery;
    location.hash = prior.hash;
    if (tv) document.documentElement.classList.remove("tv");
    for (const key of [...saved.keys()]) if (key.startsWith("vortx.source-checks.")) saved.delete(key);
  });
  function point(i = 0, type = "mouse") {
    document.elementFromPoint = () => cards[i];
    cards[i].dispatchEvent(new FakeEvent("pointermove", { bubbles: true, pointerType:type, isTrusted:true, movementX:2 }));
  }
  function focus(i = 0, key = true) {
    document.elementFromPoint = () => cards[i];
    if (key) document.dispatchEvent(keydown(tv ? "ArrowRight" : "Tab", { isTrusted: true }));
    cards[i].focus();
    cards[i].dispatchEvent(new FakeEvent("focusin", { bubbles: true, isTrusted: true }));
  }
  function open(i = 0, remote = false) {
    if (remote) cards[i].dispatchEvent(keydown("Enter", { isTrusted: true }));
    cards[i].dispatchEvent(new FakeEvent("click", { bubbles:true, isTrusted: !remote, button:0 }));
    location.hash = cards[i].getAttribute("href");
    const route = parseRoute();
    const handoff = scope.take(route);
    return openDetail(host, providers, route.type, route.id, null, undefined, handoff);
  }
  async function pass(ms) { t.mock.timers.tick(ms); await tick(); }
  return { meta, slow, cards, calls, first, link, providers, scope, toggle, pass, point, focus, open,
    ready: () => meta.resolve(Response.json({ meta: film })), paths: () => calls.map(c => c.pathname) };
}

for (const tv of [false, true]) test("focus lookup transfers one in-flight read to explicit Detail and holds rows until validated, TV " + tv, async t => {
  const f = await focusedMovie(t, { tv });
  f.focus(0, false);
  await f.pass(2000);
  assert.equal(f.calls.length, 0, "automatic focus is idle");
  if (tv) f.focus(); else f.point();
  await f.pass(799);
  assert.equal(f.calls.length, 0);
  await f.pass(1);
  assert.deepEqual(f.paths(), ["/meta/movie/tt1234567.json"]);
  const { signal, cache, credentials, redirect, referrerPolicy } = f.calls[0].options;
  assert.deepEqual([cache, credentials, redirect, referrerPolicy], ["no-store", "omit", "error", "no-referrer"]);
  const opening = f.open(0, tv);
  f.cards[0].dispatchEvent(new FakeEvent("focusout", { bubbles:true }));
  window.dispatchEvent(new Event("blur"));
  await tick();
  assert.equal(signal.aborted, false);
  assert.deepEqual(f.paths(), ["/meta/movie/tt1234567.json", "/secret-Alpha/stream/movie/tt1234567.json",
    "/secret-Bravo/stream/movie/tt1234567.json"]);
  assert.equal(find('[data-action="play-best"]'), null, "held until title admission");
  f.ready(); await opening; await tick();
  assert.ok(find('[data-action="play-best"]'), "first release survives handoff ahead of the slow peer");
  assert.match(host.textContent, /Still finding/);
  assert.equal(episodePlays.length, 0);
  f.slow.resolve(); await tick();
  await handleDetailClick(find('[data-action="toggle-sources"]'));
  assert.deepEqual(host.querySelectorAll('[data-action="play-stream"]').map(row => row.dataset.base), [A.transportUrl, B.transportUrl]);
  await handleDetailClick(find('[data-action="refresh-sources"]')); await tick();
  assert.deepEqual(f.calls.slice(3).map(c => c.options.cache), ["reload", "reload"]);
  assert.equal(episodePlays.length, 0);
});

test("focus lookup reuses a ready response once and only for the exact movie and viewer", async t => {
  const f = await focusedMovie(t);
  f.ready(); f.point();
  await f.pass(900);
  assert.equal(f.calls.length, 1);
  f.slow.resolve();
  await f.open(); await tick();
  assert.equal(f.calls.length, 3);
  assert.ok(find('[data-action="play-best"]'));
  closeDetail();
  await f.open(); await tick();
  assert.equal(f.calls.length, 6);
  assert.equal(episodePlays.length, 0);
});

test("focus lookup is idle when disabled and a normal open retains its request sequence", async t => {
  const f = await focusedMovie(t, { enabled:false });
  f.focus(); f.point(); await f.pass(1000);
  assert.equal(f.calls.length, 0);
  const opening = f.open();
  assert.deepEqual(f.paths(), ["/meta/movie/tt1234567.json"]);
  f.slow.resolve(); f.ready(); await opening; await tick();
  assert.equal(f.calls.length, 3);
  assert.ok(find('[data-action="play-best"]'));
});

for (const why of ["move", "hidden", "browser data saver", "lost viewer", "scroll", "settings", "disabled", "provider", "expired"]) {
  test("focus lookup retires a held read on " + why, async t => {
    const f = await focusedMovie(t);
    f.point(); await f.pass(800);
    assert.equal(f.calls.length, 1);
    if (why === "move") f.point(1);
    if (why === "hidden") { document.hidden = true; document.dispatchEvent(new FakeEvent("visibilitychange")); }
    if (why === "browser data saver") { f.link.saveData = true; f.link.dispatchEvent(new Event("change")); }
    if (why === "lost viewer") {
      saved.set(selected,"two"); window.dispatchEvent(new Event("vortx:profile-changed")); saved.set(selected,"one");
    }
    if (why === "scroll") document.dispatchEvent(new FakeEvent("scroll"));
    if (why === "settings") {
      const { updateSettings, getSettings } = await import("./settings.ts");
      const old = getSettings().instantOnly;
      updateSettings({ instantOnly: !old });
      t.after(() => updateSettings({ instantOnly: old }));
    }
    if (why === "disabled") f.toggle();
    if (why === "provider") window.dispatchEvent(new Event("vortx:addons-changed"));
    if (why === "expired") await f.pass(20_000);
    assert.equal(f.calls[0].options.signal.aborted, true);
    f.ready(); await tick();
    assert.equal(f.calls.length, 1);
    assert.equal(episodePlays.length, 0);
  });
}

for (const why of ["fast moves", "series", "ambiguous", "touch swipe", "offline", "save data", "battery",
  "private", "disabled stream", "kids", "different poster", "obscured", "stale grant", "scroll", "unfocused"]) {
  test("focus lookup skips " + why, async t => {
    const f = await focusedMovie(t);
    if (why === "offline") f.link.type = "none";
    if (why === "save data") f.link.saveData = true;
    if (why === "battery") navigator.getBattery = async () => ({ charging:false, level:0.05 });
    if (why === "private") f.first.transportUrl = A.transportUrl;
    if (why === "disabled stream") allow([]);
    if (why === "kids") saved.set(rosterKey, JSON.stringify([{ ...roster[0], kids:true }]));
    if (why === "unfocused") document.hasFocus = () => false;
    f.point(why === "series" ? 2 : why === "ambiguous" ? 3 : 0, why === "touch swipe" ? "touch" : "mouse");
    if (why === "obscured") document.elementFromPoint = () => host;
    if (why === "different poster") f.cards[0].setAttribute("href", "#/detail/movie/tt2222222");
    if (why === "stale grant") saved.set(selected, "two");
    if (why === "scroll") document.dispatchEvent(new FakeEvent("scroll"));
    if (why === "fast moves") { await f.pass(600); f.point(1); await f.pass(600); f.point(2); }
    await f.pass(1400);
    assert.equal(f.calls.length, 0);
  });
}

test("focus lookup closes in-flight title and sources together when leaving Detail", async t => {
  const f = await focusedMovie(t);
  f.focus(); await f.pass(810);
  const opening = f.open();
  assert.equal(f.calls.length, 3);
  closeDetail();
  assert.ok(f.calls.every(c => c.options.signal.aborted));
  f.ready(); f.slow.resolve();
  await opening; await tick();
  assert.equal(f.calls.length, 3);
  assert.equal(find('[data-action="play-best"]'), null);
});

test("a deliberate long-press menu, like a swipe, makes no request until Open", async t => {
  const f = await focusedMovie(t);
  const { initCardMenu } = await import("./cardmenu.ts");
  const prior = [window.setTimeout, window.clearTimeout, dom.FakeElement.prototype.append];
  window.setTimeout = setTimeout;
  window.clearTimeout = clearTimeout;
  dom.FakeElement.prototype.append = function (...nodes) { nodes.forEach(node => this.appendChild(node)); };
  t.after(() => {
    [window.setTimeout, window.clearTimeout, dom.FakeElement.prototype.append] = prior;
    document.querySelector(".ctx-menu")?.remove();
  });
  initCardMenu();
  const touch = (target = f.cards[0], count = 1) => target.dispatchEvent(new FakeEvent("touchstart", {
    isTrusted:true, bubbles:true, touches:Array.from({ length:count }, () => ({ clientX:20, clientY:10 })),
  }));
  document.elementFromPoint = () => document.querySelector(".ctx-menu")?.children[0] ?? f.cards[0];
  f.ready();
  const cancelled = [];
  for (const [event, delay] of [["touchmove", 90], ["touchcancel", 90], ["pointercancel", 90], ["second", 90],
    ["touchcancel", 460], ["second", 460], ["scroll", 90], ["blur", 90], ["visibilitychange", 90]]) {
    const before = f.calls.length;
    touch(); await f.pass(delay);
    if (event === "second") touch(document.querySelector(".ctx-menu")?.children[0] ?? f.cards[1], 2);
    else if (event === "blur") window.dispatchEvent(new Event("blur"));
    else f.cards[0].dispatchEvent(new FakeEvent(event, { bubbles:true }));
    await f.pass(500); await f.pass(810);
    if (f.calls.length > before) cancelled.push(event + " at " + delay);
    f.cards[0].dispatchEvent(new FakeEvent("touchend", { bubbles:true }));
    document.dispatchEvent(keydown("Escape", { isTrusted:true }));
    await f.pass(31_000);
  }
  assert.deepEqual(cancelled, [], "cancelled gestures cannot start a lookup");
  assert.equal(f.calls.length, 0);
  touch(); await f.pass(460);
  const button = document.querySelector(".ctx-menu").children[0];
  document.elementFromPoint = () => button;
  await f.pass(790);
  assert.equal(f.calls.length, 0);
  await f.pass(1500);
  assert.deepEqual(f.paths(), [], "even opted-in focus lookup must not prefetch while choosing an action");
  button.dispatchEvent(new FakeEvent("touchstart", { bubbles:true, isTrusted:true, touches:[{}] }));
  button.dispatchEvent(new FakeEvent("click", { bubbles:true, isTrusted:true }));
  location.hash = "#" + location.hash;
  document.elementFromPoint = () => f.cards[0];
  const route = { name:"detail", type:"movie", id:"tt1234567" };
  const offer = f.scope.take(route);
  assert.equal(offer, undefined);
  f.slow.resolve(); f.ready();
  await openDetail(host, f.providers, "movie", route.id, null, undefined, offer); await tick();
  assert.equal(f.calls.length, 3);
  assert.ok(find('[data-action="play-best"]'));

  closeDetail();
  location.hash = "#/";
  const click = node => node.dispatchEvent(new FakeEvent("click", { bubbles:true, isTrusted:true }));
  const menuAt = async () => {
    touch(); await f.pass(460);
    const menu = document.querySelector(".ctx-menu");
    assert.ok(menu?.isConnected);
    return menu;
  };
  const savedCard = await menuAt();
  const [open, save] = savedCard.children;
  saved.set(selected, "two");
  window.dispatchEvent(new Event("vortx:profile-changed"));
  click(save);
  click(open);
  assert.equal(store.inLibrary(route.id), false, "a held button cannot edit a successor profile");
  assert.equal(location.hash, "#/", "a detached Open action is inert");
  assert.equal(savedCard.isConnected, false);
  saved.set(selected, "one");
  window.dispatchEvent(new Event("vortx:profile-changed"));
  for (const event of ["vortx:addons-changed", "vortx:profile-changed", "hashchange", "pagehide"]) {
    const menu = await menuAt();
    const action = menu.children[1];
    window.dispatchEvent(new Event(event));
    assert.equal(menu.isConnected, false, event);
    click(action);
    assert.equal(store.inLibrary(route.id), false, event);
  }
  const stale = (await menuAt()).children[0];
  const replacement = await menuAt();
  click(stale);
  assert.equal(replacement.isConnected, true, "an obsolete click cannot close a new menu");
  assert.equal(location.hash, "#/");
  click(replacement.children[1]);
  assert.equal(store.inLibrary(route.id), true, "the current menu can still save");
  assert.ok(store.removeFromLibrary(route.id));
  const unannounced = (await menuAt()).children[0];
  saved.set(selected, "two");
  click(unannounced);
  assert.equal(location.hash, "#/", "storage may change before its event");
  saved.set(selected, "one");
  const reused = (await menuAt()).children[0];
  f.cards[0].setAttribute("href", "#/detail/movie/tt99");
  click(reused);
  assert.equal(location.hash, "#/", "the original card identity must still match");
});

for (const tv of [false, true]) test("recently watched cards stay local on dwell, TV " + tv, async t => {
  const f = await focusedMovie(t, { tv });
  const { viewingRails } = await import("../views/board.ts");
  const list = document.body.appendChild(document.createElement("main"));
  t.after(() => list.remove());
  list.innerHTML = viewingRails([], true, [{ id: "tt1234567", type: "movie", name: "Watched" }]);
  const card = list.querySelector("a.poster");
  assert.equal(card.getAttribute("href"), "#/detail/movie/tt1234567");
  document.elementFromPoint = () => card;
  if (tv) {
    document.dispatchEvent(keydown("ArrowDown", { isTrusted: true }));
    card.focus();
    card.dispatchEvent(new FakeEvent("focusin", { bubbles: true, isTrusted: true }));
  } else {
    card.dispatchEvent(new FakeEvent("pointermove", { bubbles: true, pointerType: "mouse", isTrusted: true, movementX: 2 }));
  }
  await f.pass(801);
  assert.deepEqual(f.paths(), []);
});

test("focus lookup bypasses a stale wall clock, an expired result and a changed installation", async t => {
  const f = await focusedMovie(t);
  f.ready(); f.slow.resolve(); f.focus();
  await f.pass(810);
  assert.equal(f.calls.length, 1);
  t.mock.timers.setTime(99_000);
  await f.open(); await tick();
  assert.equal(f.calls.length, 4);
  closeDetail(); location.hash = "#/";
  t.mock.timers.setTime(105_000);
  f.focus(); await f.pass(810); await f.pass(15_000);
  await f.open(); await tick();
  assert.equal(f.calls.length, 8);
  closeDetail(); location.hash = "#/";
  f.focus(); await f.pass(810);
  f.providers.splice(1, 1);
  await f.open(); await tick();
  assert.equal(f.calls.length, 11);
  assert.deepEqual(f.paths().slice(-2), ["/meta/movie/tt1234567.json", "/secret-Bravo/stream/movie/tt1234567.json"]);
});

test("focus lookup aborts pending work at a profile change after activation", async t => {
  const f = await focusedMovie(t);
  f.focus(); await f.pass(810);
  const opening = f.open();
  assert.equal(f.calls.length, 3);
  saved.set(selected,"two");
  window.dispatchEvent(new Event("vortx:profile-changed"));
  assert.ok(f.calls.every(c => c.options.signal.aborted));
  saved.set(selected,"one");
  f.ready(); f.slow.resolve();
  await opening; await tick();
  assert.equal(f.calls.length, 3);
  assert.equal(find('[data-action="play-best"]'), null);
});

test("focus lookup caps total starts and retires the previous reader before the next one", async t => {
  const f = await focusedMovie(t);
  for (let i = 0; i < 6; i++) {
    f.point(i % 2);
    await f.pass(2100);
    assert.ok(f.calls.filter(c => !c.options.signal.aborted).length <= 1);
  }
  assert.equal(f.calls.length, 4);
  f.ready(); await tick(); // The synthetic transport deliberately ignores abort until released.
  await f.pass(30_000);
  assert.equal(f.calls.length, 4, "no idle retry");
  f.point(); await f.pass(810);
  assert.equal(f.calls.length, 5);
});

for (const why of ["oversized", "declared oversized", "mismatch", "redirect", "partial", "unavailable"]) {
  test("focus lookup discards a " + why + " title response and still admits a normal open", async t => {
    const f = await focusedMovie(t);
    const real = globalThis.fetch;
    let count = 0;
    globalThis.fetch = async (url, options) => {
      if (!count++) {
        const meta = { id:"tt1234567", type:"movie", name:"Wrong title" };
        if (why === "oversized") meta.description = "x".repeat(256 * 1024);
        if (why === "mismatch") meta.id = "tt9999999";
        if (why === "unavailable") return new Response(null, { status:503 });
        const response = Response.json({ meta }, { status:why === "partial" ? 206 : 200 });
        if (why === "redirect") Object.defineProperty(response, "redirected", { value:true });
        if (why === "declared oversized") response.headers.set("content-length", "262145");
        return response;
      }
      return real(url, options);
    };
    f.focus(); await f.pass(810);
    assert.equal(count, 1);
    f.ready(); f.slow.resolve();
    await f.open(); await tick();
    assert.equal(count, 4);
    assert.doesNotMatch(host.textContent, /Wrong title/);
    assert.ok(find('[data-action="play-best"]'));
  });
}

test("focus lookup respects conditional backups and still waits for metadata to choose the primary", async t => {
  const f = await focusedMovie(t);
  const { addonOrder } = await import("./addonOrder.ts");
  assert.ok(addonOrder(f.providers, "stream").backups.save([B], 1));
  f.focus(); await f.pass(810);
  const opening = f.open();
  assert.equal(f.calls.length, 1);
  f.ready(); await opening; await tick();
  assert.deepEqual(f.paths(), ["/meta/movie/tt1234567.json", "/secret-Alpha/stream/movie/tt1234567.json"]);
  assert.ok(find('[data-action="play-best"]'));
});

test("focus lookup skips scheduled cards, a retired surface and a blocked public installation", async t => {
  const f = await focusedMovie(t);
  const { posterCard } = await import("../views/board.ts");
  f.cards[0].parentNode.innerHTML = posterCard({ type: "movie", id:"tt1234567", name:"Live", behaviorHints:{ isLive:true } });
  const card = document.querySelector("a.poster");
  document.elementFromPoint = () => card;
  card.dispatchEvent(new FakeEvent("pointermove", { bubbles:true, pointerType:"mouse", isTrusted:true }));
  await f.pass(900);
  assert.equal(f.calls.length, 0, "no live or scheduled item");
  card.parentNode.innerHTML = posterCard({ type:"movie", id:"tt1234567", name:"Movie" });
  window.dispatchEvent(new Event("vortx:profile-changed"));
  const old = document.querySelector("a.poster");
  document.elementFromPoint = () => old;
  old.dispatchEvent(new FakeEvent("pointermove", { bubbles:true, pointerType:"mouse", isTrusted:true }));
  await f.pass(900);
  assert.equal(f.calls.length, 0, "wait for the new viewer's own render");
  f.scope.take({ name:"home" });
  f.first.manifest.behaviorHints = { configurationRequired:true };
  old.dispatchEvent(new FakeEvent("pointermove", { bubbles:true, pointerType:"mouse", isTrusted:true }));
  await f.pass(900);
  assert.equal(f.calls.length, 0);
});

for (const [name, userAgent, touch, connection, allowed] of [
  ["Android tablet", "Mozilla/5.0 (Linux; Android 13; Tablet)", 5, undefined, true],
  ["iPad desktop mode", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15)", 5, undefined, true],
  ["tablet in TV layout", "Mozilla/5.0 (Linux; Android 13; Tablet)", 5, "unknown", true],
  ["Android tablet on Wi-Fi", "Mozilla/5.0 (Linux; Android 13; Tablet)", 5, "wifi", true],
  ["iPad on Ethernet", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15)", 5, "ethernet", true],
  ["Mac desktop", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15)", 0, undefined, true],
  ["Tizen TV", "Mozilla/5.0 (SMART-TV; Linux; Tizen 7.0)", 0, undefined, true],
  ["webOS TV", "Mozilla/5.0 (Web0S; Linux/SmartTV)", 0, undefined, true],
  ["tablet on mobile data", "Mozilla/5.0 (Linux; Android 13; Tablet)", 5, "cellular", true],
  ["offline TV", "Mozilla/5.0 (SMART-TV; Linux; Tizen 7.0)", 0, "none", false],
]) test("focus lookup checks the available network on " + name, async t => {
  const f = await focusedMovie(t, { tv:name.includes("TV") });
  for (const [key, value] of Object.entries({ userAgent, maxTouchPoints:touch, userAgentData:{ mobile:false } })) {
    const prior = Object.getOwnPropertyDescriptor(navigator, key);
    Object.defineProperty(navigator, key, { value, configurable:true });
    t.after(() => { if (prior) Object.defineProperty(navigator, key, prior); else delete navigator[key]; });
  }
  f.link.type = connection;
  f.focus(); await f.pass(900);
  assert.equal(f.calls.length, Number(allowed));
});

test("focus lookup permission cannot return with a deleted secondary ID", async t => {
  const { canonicalJSONHashSync } = await import("./nativeProfileEvents.ts");
  const { sourcePreferences } = await import("./sourcePreferences.ts");
  const rosterBefore = profiles.profiles().map(profile => ({ ...profile }));
  t.after(() => profiles.mergeSyncedProfiles(rosterBefore));
  saved.set(selected, "two");
  const f = await focusedMovie(t);
  assert.equal(sourcePreferences().lookUpOnFocus, true);
  const permission = (account, id, binding) => "vortx.source-checks." +
    canonicalJSONHashSync([account, id, binding], "source-checks-v1");
  const neighbours = [permission(null, "one", null), permission("different", "two", null), permission(null, "two", "other")];
  for (const key of neighbours) saved.set(key, "other profile");
  saved.set(selected, "one");
  profiles.deleteProfile("two");
  assert.equal(saved.has(permission(null, "two", null)), false);
  for (const key of neighbours) assert.equal(saved.get(key), "other profile");
  assert.ok(profiles.mergeSyncedProfiles([{ id:"one", name:"Owner", main:true }, { id:"two", name:"Restored viewer" }]));
  saved.set(selected, "two");
  f.point(); await f.pass(810);
  assert.equal(!!sourcePreferences().lookUpOnFocus, false);
  assert.deepEqual(f.calls, []);
});

test("focus lookup waits for the TV rail to finish bringing the selected poster on screen", async t => {
  const f = await focusedMovie(t, { tv:true });
  f.focus();
  document.elementFromPoint = () => host;
  document.dispatchEvent(new FakeEvent("scroll"));
  await f.pass(250);
  document.elementFromPoint = () => f.cards[0];
  document.dispatchEvent(new FakeEvent("scroll"));
  await f.pass(790);
  assert.equal(f.calls.length, 0, "wait after the last movement");
  await f.pass(10);
  assert.equal(f.calls.length, 1);
  document.elementFromPoint = () => host;
  document.dispatchEvent(new FakeEvent("scroll"));
  assert.equal(f.calls[0].options.signal.aborted, true);
});

test("focus lookup never queues behind all four occupied foreground readers", async t => {
  const f = await focusedMovie(t);
  const { fetchStreams } = await import("./addon.ts");
  const held = Promise.withResolvers();
  const reads = [];
  globalThis.fetch = async url => {
    reads.push(new URL(url).pathname);
    await held.promise;
    return Response.json({ streams: [] });
  };
  const read = fetchStreams([A,B,C,make("Fourth")], "movie", "tt999", { current:() => true, foreground:true });
  assert.equal(reads.length, 4);
  f.focus(); await f.pass(850);
  held.resolve(); await read; await tick();
  assert.equal(reads.length, 4, "a busy browse surface must not accumulate speculative work");
});

const searchToggle = (index, type) => `[data-search-type="${type}"][data-index="${index}"]`;
const policyEntries = () => [...saved].filter(([key]) => key.startsWith("vortx.web.addon-search."));
const policyEvent = key => window.dispatchEvent(Object.assign(new Event("storage"), { key }));
function setOff(list, index, type) {
  show(list);
  pick("search");
  click(searchToggle(index, type));
  assert.equal(find(searchToggle(index, type)).getAttribute("aria-pressed"), "false");
  return policyEntries()[0];
}

function restoreSearchStorage() {
  const before = new Map(saved);
  return () => {
    disposeSearch();
    const changed = before.get(sessionKey) !== saved.get(sessionKey);
    saved.clear();
    for (const [key, value] of before) saved.set(key, value);
    if (changed) policyEvent(sessionKey);
  };
}

async function deletionLeavesNoSearchData(t, mode) {
  const restore = restoreSearchStorage();
  if (mode === "account" && !saved.has(sessionKey)) {
    saved.set(sessionKey, session("test"));
    policyEvent(sessionKey);
  }
  const original = profiles.profiles().map(profile => ({ ...profile }));
  t.after(() => { profiles.mergeSyncedProfiles(original); restore(); });
  saved.set(selected, "one");
  store.addRecentSearch("Owner search");
  saved.set(selected, "two");
  store.addRecentSearch("Earlier viewer");
  assert.ok(store.recentSearches().includes("Earlier viewer"));
  const [key] = setOff(base, 0, "movie");
  saved.set(selected, "one");
  profiles.deleteProfile("two");
  assert.equal(profiles.profiles().some(profile => profile.id === "two"), false);
  assert.equal(store.recentSearches()[0], "Owner search");
  assert.ok(profiles.mergeSyncedProfiles([{ id: "one", name: "Owner", main: true }, { id: "two", name: "Restored" }]));
  saved.set(selected, "two");
  renderSearchShell(host, "");
  assert.equal(host.textContent.includes("Earlier viewer"), false);
  assert.deepEqual(store.recentSearches(), []);
  assert.equal(saved.has(key), false);
}

test("guest profile deletion clears only its Search terms and choices", t => deletionLeavesNoSearchData(t, "guest"));

for (const selector of [".recent-chip", ".suggest-recent", ".suggest-row:not(.suggest-recent)"]) {
  test("Search links stop at a viewer change: " + selector, async t => {
    const original = location.hash, restore = restoreSearchStorage();
    t.after(() => { restore(); location.hash = original; });
    location.hash = "#/search/";
    store.addRecentSearch("Earlier");
    renderSearchShell(host, "");
    bindSearchForm(() => base, () => assert.fail("unexpected submit"));
    if (selector !== ".recent-chip") await updateSearchSuggestions(base, "Ear");
    const control = find(selector);
    assert.ok(control);
    const cancelled = type => {
      const event = new FakeEvent(type, { bubbles: true, cancelable: true });
      control.dispatchEvent(event);
      return event.defaultPrevented;
    };
    assert.equal(cancelled("click"), false);
    // The storage event can arrive after the user clicks a link from the old form.
    saved.set(selected, "two");
    assert.equal(cancelled("click"), true);
    assert.equal(cancelled("auxclick"), true);
  });
}

function typeTitle(input, text) {
  input.value = text;
  input.dispatchEvent(new FakeEvent("input"));
  return find("#search-grid").querySelectorAll("a.poster").map(card => card.querySelector(".poster-name").textContent);
}

test("Live title search narrows visible saved and in-progress cards from the first letter, without waiting for a provider", async t => {
  t.after(restoreSearchStorage());
  assert.ok(store.toggleLibrary({ type:"movie", id:"ff", name:"Faces" }));
  assert.ok(store.toggleLibrary({ type:"movie", id:"é", name:"Été" }));
  assert.ok(store.toggleLibrary({ type:"movie", id:"other", name:"Love from Paris" }));
  assert.ok(store.toggleLibrary({ type:"series", id:"hi", name:"कहानी" }));
  store.recordProgress({ type:"series", id:"tt9813792", name:"From", resumeId:"tt9813792:1:1" }, 157, 2600);
  const { input, invoke, writes } = deferredSearch(t);
  assert.deepEqual(typeTitle(input, "F").sort(), ["Faces", "From"]);
  for (const next of ["Fr", "Fro", "From"]) assert.deepEqual(typeTitle(input, next), ["From"]);
  assert.deepEqual(requests, []);
  assert.deepEqual(writes, []);
  invoke(220);
  await tick();
  assert.deepEqual(writes, ["#/search/From"]);
  assert.equal(requests.length, 3);
  assert.ok(requests.every(([, path]) => path.endsWith("/search=From.json")));
  assert.match(find("#search-grid").textContent, /From/);
  assert.deepEqual(typeTitle(input, "e"), ["Été"]);
  assert.deepEqual(typeTitle(input, "क"), ["कहानी"]);
  assert.deepEqual(typeTitle(input, "कि"), []);
  assert.deepEqual(typeTitle(input, "  "), []);
  assert.equal(find("#search-suggest").hidden, true);
});

test("Live title search moves the IMDb series ahead of sixteen films in the grid, suggestions and the next keystroke", async t => {
  const original = globalThis.fetch, reply = Promise.withResolvers();
  t.after(restoreSearchStorage());
  t.after(() => { reply.resolve(); globalThis.fetch = original; });
  const name = "Demon Slayer: Kimetsu no Yaiba";
  globalThis.fetch = async url => {
    const { hostname, pathname } = new URL(url);
    requests.push([hostname, pathname]);
    if (hostname === "bravo.invalid") {
      await reply.promise;
      return Response.json({ metas:[{ type:"series", id:"tt9335498", name, behaviorHints:{ hasScheduledVideos:true } }] });
    }
    return Response.json({ metas:hostname !== "alpha.invalid" ? [] : Array.from({length:16}, (_, i) =>
      ({ type:"movie", id:"film" + i, name:name + (i ? " – Movie " + i : " Infinity Castle") })) });
  };
  const { input, invoke } = deferredSearch(t);
  typeTitle(input, "demon slayer");
  invoke(220);
  await tick();
  const grid = find("#search-grid"), first = grid.querySelector("a.poster");
  assert.equal(grid.querySelectorAll("a.poster").length, 16);
  first.focus();
  reply.resolve();
  await tick();
  assert.equal(grid.querySelector(".poster-name").textContent, name);
  assert.equal(grid.querySelectorAll("a.poster").length, 17);
  assert.equal(document.activeElement, first);
  assert.equal(find("#search-suggest").querySelector(".suggest-name").textContent, name);
  assert.equal(typeTitle(input, "demon slayer ki")[0], name);
  assert.equal(requests.length, 3);
  arrange();
  const custom = deferredSearch(t);
  typeTitle(custom.input, "demon slayer");
  custom.invoke(220);
  await tick();
  assert.equal(find("#search-grid").querySelector(".poster-name").textContent, name + " Infinity Castle");
  assert.equal(find("#search-suggest").querySelector(".suggest-name").textContent, name + " Infinity Castle");
});

test("Live title search keeps exact and prefix matches ahead of loose ones when From arrives from a later page", async t => {
  const original = globalThis.fetch;
  t.after(restoreSearchStorage());
  t.after(() => { globalThis.fetch = original; });
  const series = Promise.withResolvers();
  globalThis.fetch = async url => {
    const { hostname, pathname } = new URL(url);
    requests.push([hostname, pathname]);
    if (hostname === "bravo.invalid") {
      await series.promise;
      return Response.json({ metas:[{ type:"series", id:"from", name:"From" }] });
    }
    return Response.json({ metas:Array.from({length: 7}, (_, i) => ({
      type:"movie", id:"film" + i, name:i ? "Letter " + i + " from Albania" : "From China with Love",
    })) });
  };
  const { input, invoke } = deferredSearch(t);
  typeTitle(input, "From");
  invoke(220);
  await tick();
  assert.match(find("#search-grid").textContent, /From China/);
  series.resolve();
  await tick();
  assert.equal(find("#search-grid").querySelector(".poster-name").textContent, "From");
  assert.equal(find("#search-suggest").querySelector(".suggest-name").textContent, "From");
  assert.equal(requests.length, 3);
});

test("Live title search reveals a series behind a stalled movie lookup, refines it through typing and retires it on a viewer change", async t => {
  const original = globalThis.fetch;
  const release = Promise.withResolvers();
  t.after(restoreSearchStorage());
  t.after(() => { release.resolve(); globalThis.fetch = original; });
  globalThis.fetch = async url => {
    const { hostname, pathname } = new URL(url);
    requests.push([hostname, pathname]);
    if (hostname === "alpha.invalid") await release.promise;
    return Response.json({ metas:hostname === "bravo.invalid" ? [
      { type:"series", id:"faces", name:"Faces" }, { type:"series", id:"from", name:"From" },
    ] : [] });
  };
  const { input, invoke } = deferredSearch(t);
  typeTitle(input, "F");
  invoke(220);
  await tick();
  assert.match(find("#search-suggest").textContent, /From/);
  assert.deepEqual(typeTitle(input, "Fr"), ["From"]);
  assert.deepEqual(typeTitle(input, "Fro"), ["From"]);
  assert.equal(find("#search-suggest").hidden, true, "a suggestion for F cannot survive a narrower query");
  assert.deepEqual(typeTitle(input, "From"), ["From"]);
  saved.set(selected, "two");
  window.dispatchEvent(new Event("vortx:profile-changed"));
  invoke(220);
  const fresh = document.getElementById("search-input");
  renderSearchShell(host, "");
  bindSearchForm(() => base, () => assert.fail("unexpected submit"));
  assert.notEqual(find("#search-input"), fresh);
  assert.deepEqual(typeTitle(find("#search-input"), "Fr"), []);
  release.resolve();
  await tick();
  assert.doesNotMatch(find("#search-grid").textContent, /Faces|From/);
  assert.equal(requests.length, 3);
});

test("Live title search accepts omitted or normalized empty global grants only for installed, public title searches", async t => {
  const { acceptsSearch, catalogRefs, loadAddon } = await import("./addon.ts");
  const original = globalThis.fetch, seen = [];
  t.after(restoreSearchStorage());
  t.after(() => { globalThis.fetch = original; });
  const def = { id:"series-only", name:"Shows", type:"series", extra:[{name:"search", isRequired:true}] };
  const manifest = { id:"s", name:"Shows", catalogs:[def] };
  globalThis.fetch = async url => {
    const path = new URL(url).pathname;
    if (path.endsWith("/manifest.json")) return Response.json(manifest);
    seen.push(path);
    return Response.json({ metas:[{ id:"show", name:"From", type:"series" }] });
  };
  for (const declaration of [{}, { resources:[], types:[] }, { resources:[], types:["series"] }]) {
    Object.assign(manifest, declaration);
    const list = [await loadAddon(B.transportUrl)];
    allow(list);
    const [ref] = catalogRefs(list, "search");
    assert.ok(ref && acceptsSearch(ref, "From"));
    assert.deepEqual(catalogRefs(list, "browse"), []);
    assert.equal(acceptsSearch({ ...ref, def:{ ...def, id:"other" } }, "From"), false);
    renderSearchShell(host, "From");
    await loadSearch(list, "From", false);
    assert.equal(find("#search-grid").querySelector(".poster-name").textContent, "From");
  }
  assert.equal(seen.length, 3);
  assert.ok(seen.every(path => path.endsWith("/catalog/series/series-only/search=From.json")));
  for (const declaration of [{resources:["stream"]}, {types:["movie"]},
    {resources:[{name:"catalog", types:[]}]}, {catalogs:[{...def, type:"tv"}]}, {catalogs:[{...def, extra:[]}]},
    {catalogs:[{...def, extraRequired:["search","genre"]}]}]) {
    const addon = {transportUrl:B.transportUrl, manifest:{...manifest, ...declaration}};
    assert.deepEqual(catalogRefs([addon], "search"), []);
  }
  const privateAddon = {transportUrl:"https://bingecat.com/custom/manifest.json", manifest};
  assert.deepEqual(catalogRefs([privateAddon], "search"), []);
});

test("Live title search remembers both kinds from one installation and respects a disabled type", async t => {
  const original = globalThis.fetch;
  t.after(restoreSearchStorage());
  t.after(() => { globalThis.fetch = original; });
  const previous = window.setTimeout;
  window.setTimeout = () => 1;
  t.after(() => { window.setTimeout = previous; });
  const addon = make("Both");
  addon.manifest.catalogs.push({ ...B.manifest.catalogs[0] });
  const list = [addon];
  allow(list);
  globalThis.fetch = async url => Response.json({metas: url.includes("/movie/") ?
    [{type:"movie",id:"ff",name:"Free Fall"}] : [{type:"series",id:"from",name:"From"}]});
  const search = async () => {
    renderSearchShell(host, "F");
    bindSearchForm(() => list, () => assert.fail("unexpected submit"));
    await loadSearch(list, "F", false);
    return typeTitle(find("#search-input"), "Fr").sort();
  };
  assert.deepEqual(await search(), ["Free Fall", "From"]);
  disposeSearch();
  setOff(list, 0, "series");
  assert.ok(store.toggleLibrary({type:"series",id:"from",name:"From"}));
  assert.deepEqual(await search(), ["Free Fall"]);
});

test("Live title search replaces a provisional poster with the current provider's title and keeps one card per identity", async t => {
  t.after(restoreSearchStorage());
  const original = globalThis.fetch;
  t.after(() => { globalThis.fetch = original; });
  assert.ok(store.toggleLibrary({ type:"series", id:"from", name:"From (2022)" }));
  const { input, invoke } = deferredSearch(t);
  globalThis.fetch = async url => Response.json({ metas:url.includes("/series/") ?
    [{ type:"series", id:"from", name:"From", poster:"https://art.invalid/current.jpg" }] : [] });
  assert.deepEqual(typeTitle(input, "From"), ["From (2022)"]);
  invoke(220);
  await tick();
  const grid = find("#search-grid");
  assert.equal(grid.querySelectorAll("a.poster").length, 1);
  assert.equal(grid.querySelector(".poster-name").textContent, "From");
  assert.match(grid.innerHTML, /current\.jpg/);
});

function liveSearchFixture(t) {
  const restore = restoreSearchStorage(), original = globalThis.fetch;
  t.after(() => { globalThis.fetch = original; restore(); });
  const page = deferredSearch(t);
  const grid = find("#search-grid");
  // The suite's simple append shim reserializes all existing nodes. Real beforeend
  // insertion leaves the remote's focused anchor mounted.
  grid.insertAdjacentHTML = (position, html) => {
    assert.equal(position, "beforeend");
    const row = document.createElement("div");
    row.innerHTML = html;
    for (const child of [...row.childNodes]) grid.appendChild(child);
  };
  return { ...page, grid };
}

test("Live title search keeps a focused hit when a second provider arrives after focus moved", async t => {
  const { input, invoke, grid } = liveSearchFixture(t);
  const late = Promise.withResolvers();
  t.after(() => late.resolve());
  assert.ok(store.toggleLibrary({type:"series", id:"from", name:"From (2022)"}));
  globalThis.fetch = async url => {
    if (url.includes("/movie/")) {
      await late.promise;
      return Response.json({ metas:[{ type:"movie", id:"film", name:"From Above" }] });
    }
    return Response.json({ metas:url.includes("/series/") ?
      [{ type:"series", id:"from", name:"From", poster:"https://art.invalid/new.jpg" }] : [] });
  };
  typeTitle(input, "From");
  invoke(220);
  const card = grid.querySelector("a.poster");
  card.focus();
  await tick();
  const label = card.getAttribute("title"), art = card.innerHTML;
  assert.equal(document.activeElement, card);
  find("#search-form button").focus();
  late.resolve();
  await tick();
  assert.deepEqual(grid.querySelectorAll(".poster-name").map(node => node.textContent), ["From", "From Above"]);
  assert.equal(grid.querySelector("a.poster"), card);
  assert.equal(label, "From");
  assert.match(art, /new\.jpg/);
  assert.equal(card.hasAttribute("data-quick-hit"), false);
});

test("Live title search still dispatches after Down to an instant poster during the typing delay without reopening suggestions", async t => {
  const { input, invoke, grid } = liveSearchFixture(t);
  assert.ok(store.toggleLibrary({type:"movie", id:"ff", name:"From Above"}));
  typeTitle(input, "From");
  const card = grid.querySelector("a.poster");
  input.dispatchEvent(new FakeEvent("blur", { relatedTarget:card }));
  card.focus();
  invoke(150);
  invoke(220);
  await tick();
  assert.equal(requests.length, 3);
  assert.ok(requests.every(([, path]) => path.endsWith("/search=From.json")));
  assert.equal(document.activeElement, card);
  assert.ok(card.isConnected);
  assert.match(grid.textContent, /bravo/);
  assert.equal(find("#search-suggest").hidden, true);
});

test("Live title search drops a stale prefix after empty success and lets Load more own the current result", async t => {
  const { input, invoke, grid } = liveSearchFixture(t);
  const prior = { type:"series", id:"from", name:"From before" };
  globalThis.fetch = async url => {
    if (url.includes("/series/") && url.endsWith("search=F.json")) return Response.json({ metas:[prior] });
    if (url.includes("/movie/") && url.endsWith("search=From.json"))
      return Response.json({ metas:[{ type:"movie", id:"film", name:"From Inside" }] });
    if (url.includes("/movie/") && url.includes("skip=1"))
      return Response.json({ metas:[{ ...prior, name:"From now", poster:"https://art.invalid/current.jpg" }] });
    return Response.json({ metas:[] });
  };
  typeTitle(input, "F");
  invoke(220);
  await tick();
  assert.deepEqual(typeTitle(input, "From"), ["From before"]);
  invoke(220);
  await tick();
  const firstPage = grid.textContent;
  await loadMoreSearch();
  assert.doesNotMatch(firstPage, /From before/);
  assert.deepEqual(grid.querySelectorAll(".poster-name").map(node => node.textContent), ["From Inside", "From now"]);
  assert.match(grid.innerHTML, /current\.jpg/);
});

test("Live title search never carries private rows, withdrawn repeats or a withheld response into a narrower query", async t => {
  const { input, invoke } = liveSearchFixture(t);
  globalThis.fetch = async url => {
    if (url.includes("/series/")) return Response.json({ private:true, metas:[{type:"series", id:"from", name:"From"}] });
    if (url.includes("/movie/")) return Response.json({metas:[
      {type:"movie", id:"private", name:"From private", isPrivate:true},
      {type:"movie", id:"old", name:"From old"},
      {type:"movie", id:"old", name:"From old", hidden:true},
      {type:"movie", id:"public", name:"From public"},
    ]});
    return Response.json({metas:[]});
  };
  typeTitle(input, "F");
  invoke(220);
  await tick();
  assert.deepEqual(typeTitle(input, "From"), ["From public"]);
  disposeSearch();
  assert.doesNotMatch(find("#search-grid").textContent, /From public/);
});

test("Live title search keeps the viewer's own alias after an empty reply, then upgrades it on Load more", async t => {
  const { input, invoke, grid } = liveSearchFixture(t);
  assert.ok(store.toggleLibrary({ type:"series", id:"from", name:"From (2022)" }));
  globalThis.fetch = async url => {
    const from = { type:"series", id:"from", name:"From" };
    if (url.includes("/series/") && url.endsWith("search=F.json")) return Response.json({ metas:[from] });
    if (url.includes("/movie/") && url.endsWith("search=From.json"))
      return Response.json({ metas:[{ type:"movie", id:"other", name:"From Above" }] });
    if (url.includes("/movie/") && url.includes("skip=1")) return Response.json({ metas:[from] });
    return Response.json({ metas:[] });
  };
  typeTitle(input, "F");
  invoke(220);
  await tick();
  typeTitle(input, "From");
  invoke(220);
  await tick();
  assert.match(grid.textContent, /From \(2022\)/);
  await loadMoreSearch();
  const labels = grid.querySelectorAll(".poster-name").map(card => card.textContent);
  assert.deepEqual(labels.sort(), ["From", "From Above"]);
});

test("Live title search ignores a retired field's late blur while the next form is awaiting replies", async t => {
  const { input, mount, invoke } = liveSearchFixture(t);
  const next = mount();
  typeTitle(next, "F");
  invoke(220);
  input.dispatchEvent(new FakeEvent("blur"));
  await tick();
  assert.match(find("#search-suggest").textContent, /alpha/);
});

test("Search choices are per installation and type, keep order, and cover suggestions, paging and reload", async () => {
  const first = make("First"), second = make("Second");
  first.manifest.name = second.manifest.name = "Same";
  first.manifest.catalogs.push(make("Shows", "series").manifest.catalogs[0]);
  second.manifest.catalogs.push(make("OtherShows", "series").manifest.catalogs[0]);
  const list = [first, second, C];
  allow(list);
  const [key, raw] = setOff(list, 0, "movie");
  assert.match(panel().textContent, /search only/i);
  assert.equal(document.activeElement, find(searchToggle(0, "movie")));
  assert.equal(find(searchToggle(0, "series")).getAttribute("aria-pressed"), "true");
  assert.equal(find(searchToggle(2, "series")), null);
  assert.notEqual(find(searchToggle(0, "movie")).getAttribute("aria-label"), find(searchToggle(1, "movie")).getAttribute("aria-label"));
  assert.match(key, /^vortx\.web\.addon-search\.[0-9a-f]{64}$/);
  assert.doesNotMatch(key + raw + panel().innerHTML, /secret|invalid|https|First|Second|shared|one/);
  assert.doesNotMatch(store.exportBackup(), /addon-search/);
  assert.equal(local().length, 0);
  assert.deepEqual(requests, []);
  show(list); pick("search");
  assert.equal(find(searchToggle(0, "movie")).getAttribute("aria-pressed"), "false");
  click(searchToggle(1, "series"));
  move(1);
  assert.equal(find(searchToggle(0, "series")).getAttribute("aria-pressed"), "false");
  assert.equal(find(searchToggle(1, "movie")).getAttribute("aria-pressed"), "false");
  const prior = local();
  renderSearchShell(host, "bird");
  await updateSearchSuggestions(list, "bird");
  await loadSearch(list, "bird", false);
  await loadMoreSearch();
  const typed = requests.map(([id,path]) => id + "/" + path.split("/")[3]);
  assert.deepEqual(typed, ["second/movie","first/series","second/movie","first/series","charlie/tv",
    "second/movie","first/series","charlie/tv"]);
  assert.deepEqual(local(), prior);
  show(list); pick("search"); click("[data-order-reset]");
  assert.equal(find(searchToggle(0, "movie")).getAttribute("aria-pressed"), "false");
  pick("catalog"); assert.deepEqual(names(), ["Same","Same","Charlie"]);
  pick("stream"); assert.deepEqual(names(), ["Same","Same","Charlie"]);
  disposeSearch();
});

test("Search choices cannot promote a limited or unsupported service or fall back from explicit BingeCat", async () => {
  const b = make("Dedicated"), invalid = make("Unsupported");
  b.transportUrl = "https://bingecat.com/stremio/synthetic/manifest.json";
  b.manifest.catalogs.push(make("Shows", "series").manifest.catalogs[0]);
  invalid.manifest.resources = [{ name: "catalog", types: ["series"] }];
  const list = [A, invalid, b];
  allow(list);
  setOff(list, 0, "movie");
  assert.deepEqual(names(), ["Alpha","Dedicated"]);
  click(searchToggle(1, "series"));
  renderSearchShell(host, "quiet");
  await loadSearch(list, "quiet", false);
  await updateSearchSuggestions(list, "quiet");
  assert.deepEqual(requests, []);
  assert.match(find("#search-grid").textContent, /add-ons/i);
  renderSearchShell(host, "", true);
  bindSearchForm(() => list, () => assert.fail("wrong route"));
  find("#search-input").value = "quiet";
  find("#search-form").dispatchEvent(new FakeEvent("submit"));
  await tick();
  assert.equal(requests.length, 1);
  assert.match(requests[0][1], /catalog\/movie\//);
  assert.equal(requests[0][0], "bingecat");
  disposeSearch();
  show(list); pick("search"); click(searchToggle(1, "movie"));
  renderSearchShell(host, "", true);
  bindSearchForm(() => list, () => assert.fail("wrong route"));
  find("#search-input").value = "quiet";
  find("#search-form").dispatchEvent(new FakeEvent("submit"));
  await tick();
  assert.equal(requests.length, 1);
  disposeSearch();
});

test("Search choices protect guest switches, revoked and unfamiliar installs, quota errors and unreadable settings", async () => {
  const [key, raw] = setOff(base, 0, "movie");
  saved.set(selected, "two");
  click(searchToggle(0, "movie"));
  assert.equal(saved.get(key), raw);
  await tick();
  show(); pick("search");
  assert.equal(find(searchToggle(0, "movie")).getAttribute("aria-pressed"), "true");
  saved.set(selected, "one");
  show(); pick("search");
  quota = true;
  click(searchToggle(0, "movie"));
  assert.match(panel().querySelector('[role="status"]').textContent, /save/i);
  assert.equal(find(searchToggle(0, "movie")).getAttribute("aria-pressed"), "false");
  quota = false;
  await tick();
  allow([A]); show(); pick("search");
  assert.deepEqual(names(), ["Alpha"]);
  requests.length = 0;
  renderSearchShell(host, "sample");
  await loadSearch([...base, make("Unknown")], "sample", false);
  assert.deepEqual(requests, []);
  saved.set(key, "{broken");
  await updateSearchSuggestions([A], "sample");
  await loadSearch([A], "sample", false);
  assert.deepEqual(requests, []);
  show(); pick("search");
  assert.match(panel().textContent, /unavailable|unreadable|could not read/i);
  click("[data-search-reset]");
  assert.equal(saved.has(key), false);
  renderSearchShell(host, "sample");
  await loadSearch(base, "sample", false);
  assert.deepEqual(requests.map(([id]) => id), ["alpha"]);
  disposeSearch();
});

test("Search choices retired during a debounce, suggestion, reader wait or response never leak a query or result", async t => {
  const [key, blocked] = setOff(base, 0, "movie");
  saved.delete(key);
  const page = deferredSearch(t);
  saved.set(key, blocked);
  page.invoke(220);
  await tick();
  assert.deepEqual(page.writes, []);
  assert.deepEqual(requests, []);
  saved.delete(key);
  page.mount();
  const held = holdCatalogs(t, () => true);
  const hint = updateSearchSuggestions(base, "first");
  const initial = loadSearch(base, "first", false);
  const { catalogPages } = await import("./addon.ts");
  const cursor = catalogPages({ addon: A, def: A.manifest.catalogs[0] });
  assert.equal(held.calls.length, 4);
  const queued = loadSearch(base, "second", false);
  saved.set(key, blocked);
  policyEvent(key);
  assert.ok(held.calls.every(call => call.signal.aborted));
  held.release();
  await Promise.all([hint, initial, queued]);
  assert.equal(held.calls.length, 4);
  assert.deepEqual(requests, []);
  assert.equal(find("#search-suggest").hidden, true);
  assert.equal(find("#search-grid").querySelector("a.poster"), null);
  assert.ok((await cursor.read(() => true)).length, "a browse request remains available");
  disposeSearch();
});

test("Search choices retire a held retry and paging action, even after the setting switches back", async t => {
  const [key, blocked] = setOff(base, 0, "movie");
  saved.delete(key);
  const original = globalThis.fetch;
  const calls = [];
  t.after(() => { globalThis.fetch = original; disposeSearch(); });
  globalThis.fetch = async (url, options) => {
    calls.push(url);
    return url.includes("/movie/") ? new Response("", { status: 503 }) : original(url, options);
  };
  renderSearchShell(host, "sample");
  bindSearchForm(() => base, () => assert.fail("unexpected submit"));
  await loadSearch(base, "sample", false);
  const retry = find('[data-action="search-retry"]'), more = find('[data-action="search-more"]');
  assert.ok(retry && more && find("#search-grid").querySelector("a.poster"));
  saved.set(key, blocked);
  await loadMoreSearch(true, retry);
  await loadMoreSearch(false, more);
  assert.equal(calls.length, 3);
  policyEvent(key);
  saved.delete(key);
  policyEvent(key);
  await loadMoreSearch(true);
  await loadMoreSearch(false);
  assert.equal(calls.length, 3);
  assert.equal(find("#search-grid").querySelector("a.poster"), null);
});

test("Search choices keep a queued provider and stale manifest from being retargeted", async t => {
  const list = [make("Alpha"), make("Bravo", "series"), C, make("Delta", "channel"), make("Echo", "other")];
  allow(list);
  const held = holdCatalogs(t, () => true);
  renderSearchShell(host, "sample");
  const initial = loadSearch(list, "sample", false);
  assert.equal(held.calls.length, 4);
  list.at(-1).manifest.catalogs = [];
  held.release();
  await initial;
  assert.equal(held.calls.length, 4);
  disposeSearch();
});

test("Search choices reject cache reuse, redirects and unrecognised BingeCat configurations on every query path", async t => {
  const b = make("Private");
  b.transportUrl = "https://BINGECAT.COM./stremio/opaque/manifest.json?setting=test";
  const list = [b, A];
  allow(list);
  const calls = [], original = globalThis.fetch;
  globalThis.fetch = (url, init) => { calls.push({ url, init }); return original(url, init); };
  t.after(() => { globalThis.fetch = original; disposeSearch(); });
  renderSearchShell(host, "term");
  await updateSearchSuggestions(list, "term");
  await loadSearch(list, "term", false);
  await loadMoreSearch();
  assert.equal(calls.length, 3);
  for (const { url, init } of calls) {
    assert.equal(new URL(url).hostname, "alpha.invalid");
    assert.equal(init.cache, "no-store");
    assert.equal(init.redirect, "error");
    assert.equal(init.credentials, "omit");
    assert.equal(init.referrerPolicy, "no-referrer");
  }
});

test("Search choices refresh only matching controls across tabs and cannot overwrite changed or unavailable storage", async t => {
  const [key, blocked] = setOff(base, 0, "movie");
  const toggle = searchToggle(0, "movie");
  const old = find(toggle);
  policyEvent(key + "other");
  assert.equal(find(toggle), old);
  saved.delete(key);
  policyEvent(key);
  assert.equal(find(toggle).getAttribute("aria-pressed"), "true");
  old.click();
  assert.equal(saved.has(key), false);
  saved.set(key, blocked);
  click(toggle);
  assert.equal(saved.get(key), blocked, "a pre-event click cannot overwrite the adjacent tab");
  const get = localStorage.getItem;
  t.after(() => { localStorage.getItem = get; disposeSearch(); });
  localStorage.getItem = name => {
    if (name === key) throw Error("storage unavailable");
    return get(name);
  };
  renderSearchShell(host, "term");
  await loadSearch(base, "term", false);
  await updateSearchSuggestions(base, "term");
  assert.deepEqual(requests, []);
});

test("Search choices exclude blocked types throughout typed grid and later focused suggestions", async t => {
  setOff(base, 0, "movie");
  click(searchToggle(1, "series"));
  const page = deferredSearch(t);
  page.invoke(220);
  await tick();
  assert.deepEqual(requests.map(([id]) => id), ["charlie"]);
  assert.doesNotMatch(find("#search-suggest").textContent, /alpha|bravo/);
  assert.doesNotMatch(find("#search-grid").textContent, /alpha|bravo/);
  page.input.dispatchEvent(new FakeEvent("focus"));
  await tick();
  assert.deepEqual(requests.map(([id]) => id), ["charlie","charlie"]);
  disposeSearch();
});

test("Search choices do not send a previous query to the built-in fallback when installation storage is unreadable", async t => {
  const { CINEMETA_URL } = await import("./addon.ts");
  const builtin = { ...make("Default"), transportUrl: CINEMETA_URL };
  const get = localStorage.getItem;
  t.after(() => { localStorage.getItem = get; disposeSearch(); });
  renderSearchShell(host, "term");
  for (const raw of ["{broken", "{}", '["invalid",42]', "", undefined]) {
    localStorage.getItem = name => {
      if (name !== installed) return get(name);
      if (raw === undefined) throw Error("unavailable");
      return raw;
    };
    assert.ok(store.installedUrls().includes(CINEMETA_URL), "metadata still has the ordinary default");
    await loadSearch([builtin], "term", false);
    await updateSearchSuggestions([builtin], "term");
  }
  assert.deepEqual(requests, []);
});

test("Search choices keep reflected configuration out of control and retry labels", async t => {
  const provider = make("Alpha");
  provider.manifest.name = "Provider secret-Alpha";
  const list = [provider];
  show(list); pick("search");
  assert.doesNotMatch(panel().innerHTML, /secret-Alpha/);
  const original = globalThis.fetch;
  t.after(() => { globalThis.fetch = original; disposeSearch(); });
  globalThis.fetch = async () => new Response("", { status: 503 });
  renderSearchShell(host, "sample");
  await loadSearch(list, "sample", false);
  assert.match(find("#search-more-wrap").textContent, /Retry/);
  assert.doesNotMatch(find("#search-more-wrap").textContent, /secret-Alpha/);
});

test("Search choices do not expose the owner’s recent queries through an unavailable viewer", async t => {
  const recent = "vortx.web.recent.v1", old = saved.get(recent);
  t.after(() => { if (old === undefined) saved.delete(recent); else saved.set(recent, old); });
  saved.set(recent, JSON.stringify(["owner phrase"]));
  renderSearchShell(host, "");
  assert.match(find("#search-grid").textContent, /owner phrase/);
  saved.set(selected, "removed");
  renderSearchShell(host, "");
  await updateSearchSuggestions(base, "owner");
  assert.doesNotMatch(host.textContent, /owner phrase/);
  await loadSearch(base, "unknown viewer");
  assert.deepEqual(JSON.parse(saved.get(recent)), ["owner phrase"]);
  assert.deepEqual(requests, []);
  disposeSearch();
});

for (const change of ["profile", "install", "local reload"]) {
  test("Search privacy retires visible query, posters and actions immediately on " + change, async t => {
    const previous = { history: globalThis.history, hash: location.hash, title: document.title };
    t.after(() => { disposeSearch(); globalThis.history = previous.history; location.hash = previous.hash; document.title = previous.title; });
    location.hash = "#/search/earlier";
    document.title = "earlier · Search · VortX";
    globalThis.history = { replaceState(_state, _title, hash) { location.hash = hash; } };
    const submits = [];
    renderSearchShell(host, "earlier");
    bindSearchForm(() => base, query => submits.push(query));
    const old = find("#search-form");
    await loadSearch(base, "earlier", false);
    await updateSearchSuggestions(base, "earlier");
    assert.ok(find("#search-grid").querySelector("a.poster"));
    assert.ok(find('[data-action="search-more"]'));
    const count = requests.length;
    if (change === "profile") { saved.set(selected, "two"); policyEvent(selected); }
    else if (change === "install") { allow([B]); policyEvent(installed); }
    else disposeSearch(true);
    assert.equal(location.hash, "#/search/");
    assert.equal(document.title, "Search · VortX");
    assert.doesNotMatch(host.innerHTML, /earlier|alpha|bravo|charlie|search-more"/i);
    assert.equal(old.isConnected, false);
    old.dispatchEvent(new FakeEvent("submit"));
    await loadMoreSearch();
    assert.deepEqual(submits, []);
    assert.equal(requests.length, count);
    if (change !== "local reload") {
      find("#search-input").value = "fresh";
      find("#search-form").dispatchEvent(new FakeEvent("submit"));
      assert.deepEqual(submits, ["fresh"]);
      await loadSearch(base, "fresh", false);
      const providers = requests.slice(count).map(([name]) => name);
      assert.deepEqual(providers, change === "install" ? ["bravo"] : ["alpha","bravo","charlie"]);
    }
  });
}

test("Search privacy keeps subdomains private and removes excluded mixed titles through suggestions, retry and paging", async t => {
  const privateHost = make("Private"), both = make("Alpha");
  privateHost.transportUrl = "https://catalogue.BINGECAT.com./public/manifest.json";
  both.manifest.catalogs.push(make("Shows", "series").manifest.catalogs[0]);
  const list = [both, privateHost];
  allow(list);
  setOff(list, 0, "movie");
  const original = globalThis.fetch, paths = [];
  t.after(() => { disposeSearch(); globalThis.fetch = original; });
  globalThis.fetch = async (url) => {
    paths.push(url);
    if (paths.length === 3) return new Response("", { status: 503 });
    const more = url.includes("skip=");
    return Response.json({metas:[
      { type: "movie", id: "m" + more, name: "Excluded movie" },
      { type: "series", id: "s" + more, name: more ? "More shows" : "First show" },
    ]});
  };
  renderSearchShell(host, "sample");
  await updateSearchSuggestions(list, "sample");
  assert.match(find("#search-suggest").textContent, /First show/);
  assert.doesNotMatch(find("#search-suggest").textContent, /Excluded/);
  await loadSearch(list, "sample", false);
  await loadMoreSearch();
  const retry = find('[data-action="search-retry"]');
  assert.ok(retry);
  await loadMoreSearch(true, retry);
  assert.match(find("#search-grid").textContent, /First show.*More shows/s);
  assert.doesNotMatch(find("#search-grid").textContent, /Excluded/);
  assert.equal(paths.length, 4);
  assert.ok(paths.every(url => url.includes("Alpha.invalid/") && url.includes("/catalog/series/")));
  assert.ok(paths.slice(2).every(url => url.includes("skip=2")), "excluded entries still count toward provider offsets");
});

test("Search privacy never sends ordinary queries to a private service subdomain", async () => {
  const privateHost = make("Private");
  privateHost.transportUrl = "https://search.BINGECAT.com./stremio/synthetic/manifest.json";
  const list = [privateHost, A];
  allow(list);
  renderSearchShell(host, "sample");
  await updateSearchSuggestions(list, "sample");
  await loadSearch(list, "sample", false);
  await loadMoreSearch();
  assert.deepEqual(requests.map(([id]) => id), ["alpha","alpha","alpha"]);
  disposeSearch();
});

for (const restriction of ["manifest type", "resource type", "duplicate search", "duplicate skip"]) {
  test("Search capability excludes a conflicting " + restriction + " from controls and every query path", async t => {
    t.after(disposeSearch);
    const { catalogRefs, catalogPages, fetchSearchPage } = await import("./addon.ts");
    const row = make("Restricted"), def = row.manifest.catalogs[0];
    row.manifest.resources = [{ name: "catalog" }];
    if (restriction === "manifest type") row.manifest.types = ["series"];
    else if (restriction === "resource type") row.manifest.resources.push({ name: "catalog", types: ["series"] });
    else {
      const name = restriction.split(" ")[1];
      def.extra = [{ name }, { name, options: ["permitted"] }];
    }
    const list = [row, A];
    allow(list);
    assert.equal(catalogRefs([row]).length, 1, "ordinary browse is unchanged");
    show(list); pick("search");
    assert.deepEqual(names(), ["Alpha"]);
    renderSearchShell(host, "unavailable");
    await loadSearch(list, "unavailable", false);
    await updateSearchSuggestions(list, "unavailable");
    await loadMoreSearch();
    assert.deepEqual(requests.map(([name]) => name), ["alpha", "alpha", "alpha"]);
    assert.deepEqual(await fetchSearchPage({ addon: row, def }, "unavailable"), []);
    assert.equal(await catalogPages({ addon: row, def }, "unavailable").read(() => true), null);
    assert.equal(requests.length, 3);
  });
}

for (const dedicated of [false, true]) {
  test("Search capability honours split catalogue resource grants for " + (dedicated ? "BingeCat" : "ordinary search"), async t => {
    t.after(disposeSearch);
    const row = make("Split");
    if (dedicated) row.transportUrl = "https://bingecat.com/stremio/synthetic/manifest.json";
    row.manifest.types = ["movie", "series"];
    row.manifest.resources = [{ name: "catalog", types: ["movie"] }, { name: "catalog", types: ["series"] }];
    row.manifest.catalogs.push(make("Shows", "series").manifest.catalogs[0]);
    const list = [row, A, B];
    allow(list);
    show(list); pick("search");
    assert.deepEqual(names(), ["Split", "Alpha", "Bravo"]);
    for (const type of ["movie", "series"]) assert.equal(find(searchToggle(0, type)).getAttribute("aria-pressed"), "true");
    renderSearchShell(host, "sample", dedicated);
    if (dedicated) {
      bindSearchForm(() => list, () => assert.fail("unexpected fallback"));
      find("#search-input").value = "sample";
      find("#search-form").dispatchEvent(new FakeEvent("submit"));
      await tick();
    } else {
      await loadSearch(list, "sample", false);
    }
    assert.deepEqual(requests.map(([name]) => name), Array(2).fill(dedicated ? "bingecat" : "split"));
    assert.match(requests[0][1], /catalog\/movie\//);
    assert.match(requests[1][1], /catalog\/series\//);
  });
}

test("Search capability rechecks a held direct suggestion and cursor when an object resource loses its type", async t => {
  const { catalogPages, fetchSearchPage } = await import("./addon.ts");
  const addon = make("Held"), ref = { addon, def: addon.manifest.catalogs[0] };
  addon.manifest.resources = [{ name: "catalog", types: ["movie"] }];
  const held = holdCatalogs(t, () => true);
  const focus = fetchSearchPage(ref, "sample"), page = catalogPages(ref, "sample").read(() => true);
  assert.equal(held.calls.length, 2);
  addon.manifest.types = ["series"];
  held.release();
  assert.deepEqual(await focus, []);
  assert.equal(await page, null);
});

test("Search capability keeps explicit BingeCat within manifest, query and continuation grants", async t => {
  t.after(disposeSearch);
  const service = make("Limited"), def = service.manifest.catalogs[0];
  service.transportUrl = "https://bingecat.com/stremio/synthetic/manifest.json";
  service.manifest.resources = [{ name: "catalog" }];
  const list = [service, A];
  allow(list);
  const submit = async () => {
    renderSearchShell(host, "", true);
    bindSearchForm(() => list, () => assert.fail("a private query escaped to an ordinary provider"));
    find("#search-input").value = "sample";
    find("#search-form").dispatchEvent(new FakeEvent("submit"));
    await tick();
  };
  service.manifest.types = ["series"];
  await submit();
  assert.deepEqual(requests, []);
  service.manifest.types = ["movie"];
  def.extra = [{ name: "search" }, { name: "search", options: ["permitted"] }];
  await submit();
  assert.deepEqual(requests, []);
  def.extra = [{ name: "search", options: ["sample"] }];
  await submit();
  assert.deepEqual(requests.map(([name]) => name), ["bingecat"]);
  service.manifest.types = ["series"];
  await loadMoreSearch();
  assert.equal(requests.length, 1);
});

test("Search capability applies one switch to all type spellings and mixed replies without extra fanout", async t => {
  const row = make("Variant", "Movie");
  row.manifest.catalogs.push(make("Shows", "SERIES").manifest.catalogs[0]);
  const list = [row, A, B];
  allow(list);
  const original = globalThis.fetch;
  t.after(() => { globalThis.fetch = original; disposeSearch(); });
  globalThis.fetch = async (url, options) => {
    const body = await (await original(url, options)).json();
    return Response.json({ metas: body.metas.map(item => ({ ...item, type: "mOvIe" })) });
  };
  renderSearchShell(host, "sample");
  await loadSearch(list, "sample", false);
  assert.deepEqual(requests.map(([name]) => name), ["variant", "variant"]);
  disposeSearch();
  requests.length = 0;
  setOff(list, 0, "movie");
  assert.equal(find(searchToggle(0, "series")).getAttribute("aria-pressed"), "true");
  click(searchToggle(1, "movie"));
  renderSearchShell(host, "sample");
  await loadSearch(list, "sample", false);
  await updateSearchSuggestions(list, "sample");
  await loadMoreSearch();
  assert.equal(requests.length, 3);
  assert.ok(requests.every(([name, path]) => name === "variant" && path.includes("/SERIES/")));
  assert.equal(find("#search-grid").querySelector("a.poster"), null);
  assert.equal(find("#search-suggest").querySelector(".suggest-name"), null);
});

test("BingeCat search uses an installed search-only catalogue without forwarding to the default provider or recent history", async () => {
  const b = make("BingeCat");
  b.transportUrl = "https://bingecat.com/stremio/opaque/manifest.json";
  b.manifest.catalogs = [{ type: "movie", id: "browse" }, { type: "movie", id: "private-search", extraRequired: ["search"] }];
  const list = [A, b];
  allow(list);
  const recent = store.recentSearches();
  renderSearchShell(host, "", true);
  bindSearchForm(() => list, () => assert.fail("dedicated search escaped to the default route"));
  find("#search-input").value = "a rainy day";
  find("#search-form").dispatchEvent(new FakeEvent("submit"));
  await tick();
  assert.deepEqual(requests, [["bingecat", "/stremio/opaque/catalog/movie/private-search/search=a%20rainy%20day.json"]]);
  assert.match(find("#search-grid").textContent, /bingecat/);
  assert.deepEqual(store.recentSearches(), recent);
  disposeSearch();
  requests.length = 0;
  allow([A]);
  renderSearchShell(host, "", true);
  bindSearchForm(() => list, () => assert.fail("missing provider must not fall back"));
  find("#search-input").value = "another";
  find("#search-form").dispatchEvent(new FakeEvent("submit"));
  await tick();
  assert.deepEqual(requests, []);
  assert.match(find("#search-grid").textContent, /BingeCat/);
  disposeSearch();
  renderSearchShell(host, "normal");
  await loadSearch(list, "normal", false);
  assert.deepEqual(requests.map(([provider]) => provider), ["alpha"]);
  disposeSearch();
});

test("dedicated BingeCat search respects visibility, resource types, catalogue selection and request privacy through retry", async t => {
  const b = make("BingeCat");
  b.transportUrl = "https://bingecat.com/stremio/synthetic/manifest.json";
  b.manifest.types = ["movie"];
  b.manifest.name = "BingeCat synthetic";
  const def = (id, type = "movie") => ({ id, name: id, type, extraRequired: ["search"], extraSupported: ["skip"] });
  b.manifest.catalogs = [def("blocked"), def("unsupported", "series"), def("first"), def("second")];
  const list = [A, b];
  allow(list);
  const { catalogKey, openHomeViewer } = await import("./homeChoices.ts");
  const { blankLayout, folderID } = await import("./homeLayout.ts");
  const key = "vortx.web.catalog-layout.v1." + openHomeViewer().binding;
  const hidden = folderID(["local","hidden"]);
  const previous = saved.get(key);
  saved.set(key, JSON.stringify({ ...blankLayout(), hidden: [hidden],
    folders: [{ id: hidden, name: "Hidden", rows: [catalogKey({ addon: b, def: b.manifest.catalogs[0] })] }] }));
  const sent = [], fetch = globalThis.fetch;
  t.after(() => {
    disposeSearch();
    globalThis.fetch = fetch;
    if (previous === undefined) saved.delete(key); else saved.set(key, previous);
  });
  globalThis.fetch = async (url, options) => {
    sent.push({ url, options });
    if (sent.length === 2) return new Response("", { status: 503 });
    return Response.json({ metas: [{ type:"movie", id:"result-"+sent.length, name:"Film" }] });
  };
  renderSearchShell(host, "", true);
  bindSearchForm(() => list, () => assert.fail("dedicated route"));
  assert.doesNotMatch(find("#search-form").textContent + host.textContent, /blocked|unsupported|synthetic/);
  assert.match(host.textContent, /first.*second/);
  click('[data-binge-catalog="1"]');
  find("#search-input").value = "secret text";
  find("#search-form").dispatchEvent(new FakeEvent("submit"));
  await tick();
  await loadMoreSearch(false);
  assert.doesNotMatch(find("#search-more-wrap").textContent, /synthetic/, "retry labels omit configured values");
  await loadMoreSearch(true, find('[data-action="search-retry"]'));
  assert.equal(sent.length, 3);
  for (const { url, options } of sent) {
    assert.match(url, /catalog\/movie\/second\/search=secret%20text/);
    assert.equal(options.redirect, "error");
    assert.equal(options.credentials, "omit");
    assert.equal(options.referrerPolicy, "no-referrer");
    assert.equal(options.cache, "no-store");
  }
  saved.set(key, JSON.stringify({ ...blankLayout() }));
  await loadMoreSearch(false);
  assert.equal(sent.length, 3, "a changed visibility snapshot retires the prior cursor");
});

test("BingeCat search form retires a catalogue retargeted after its initial render", async () => {
  const b = make("BingeCat");
  b.transportUrl = "https://bingecat.com/stremio/synthetic/manifest.json";
  const list = [b];
  allow(list);
  renderSearchShell(host, "", true);
  bindSearchForm(() => list, () => assert.fail("dedicated route"));
  b.transportUrl = A.transportUrl;
  find("#search-input").value = "private";
  find("#search-form").dispatchEvent(new FakeEvent("submit"));
  await tick();
  assert.deepEqual(requests, []);
  disposeSearch();
});

// Exercise guest handover before the account cases deliberately retire guest authority.
test("Live opens the lineup for a guest created in another tab without replacing the owner", async t => {
  const selectedBefore = profiles.activeProfileId();
  let next = false;
  const page = await livePaging(t, [make("Guest", "tv")], async (_, path) =>
    path.includes("/meta/") ? Response.json({}) : Response.json({ metas: [
      { type: "tv", id: "station", name: next ? "New station" : "Old station", channelNumber: 7 },
    ] }));
  assert.equal(vault.sessionOwner().mode, "guest");
  const live = await import("../views/live.ts");
  t.after(live.observeLiveStorage(async () => {
    if (profiles.selectedStorageProfile()) await page.open();
  }));
  const previous = saved.get(rosterKey);
  const guest = { id: "third", name: "Third", avatar: "🍿", look: {} };
  t.after(() => {
    saved.set(selected, selectedBefore);
    profiles.deleteProfile(guest.id);
    saved.set(rosterKey, previous);
  });
  saved.set(selected, guest.id);
  for (const invalid of [[...roster, guest, guest], [roster[1], roster[0], guest],
    [{ ...roster[0], kids: true }, roster[1], guest], [...roster, { ...guest, restricted: true }]]) {
    saved.set(rosterKey, JSON.stringify(invalid));
    window.dispatchEvent(Object.assign(new Event("storage"), { key: rosterKey }));
    await tick();
    assert.equal(profiles.selectedStorageProfile(), null);
    assert.equal(profiles.profiles().length, 2, "ambiguous or changed ownership cannot extend the roster");
  }
  const appended = JSON.stringify([...JSON.parse(previous), guest]);
  next = true;
  saved.set(rosterKey, appended);
  saved.set(sessionKey, session("other"));
  try {
    window.dispatchEvent(Object.assign(new Event("storage"), { key: selected }));
    assert.equal(profiles.selectedStorageProfile(), null, "a pending account switch cannot extend the local roster");
  } finally { saved.delete(sessionKey); }
  window.dispatchEvent(Object.assign(new Event("storage"), { key: selected }));
  await tick(); await tick();
  assert.equal(profiles.activeProfileId(), guest.id, "a locally created viewer can take over in the receiving tab");
  assert.equal(profiles.selectedStorageProfile()?.owner, false);
  assert.equal(saved.get(rosterKey), appended, "refresh never rewrites the other tab's roster");
  assert.equal(page.cards()[0].getAttribute("title"), "New station");
  assert.equal(saved.has("vortx.live.numbers.third"), true);
});

for (const change of ["profile", "installation", "replace viewer", "duplicate", "replace source", "bad roster", "switch back"]) {
  test("a second tab can append to a roster without adopting the playing episode: " + change, async t => {
    const { addonOrder, captureMetadataScope } = await import("./addonOrder.ts");
    const { viewerLocal } = await import("./viewerLocal.ts");
    const before = new Map([installed,rosterKey,selected].map(k => [k,saved.get(k)]));
    t.after(() => {
      for (const [key,value] of before) saved.set(key,value);
      window.dispatchEvent(new Event("vortx:profile-changed"));
      window.dispatchEvent(new Event("vortx:addons-changed"));
    });
    const order = addonOrder(base,"stream");
    const held = order.retainStream(B.transportUrl);
    const metadata = captureMetadataScope([A.transportUrl,B.transportUrl]);
    const viewer = viewerLocal("up-next");
    assert.ok(held() && metadata() && viewer?.current());
    const set = (key,value) => {
      const oldValue = saved.get(key);
      saved.set(key,value);
      window.dispatchEvent(Object.assign(new Event("storage"),{key,oldValue,newValue:value}));
    };
    const add = make("New");
    const rows = JSON.parse(saved.get(rosterKey));
    if (change === "profile") set(rosterKey,JSON.stringify([...rows,{id:"three",name:"New",look:{}}]));
    if (change === "installation") set(installed,JSON.stringify([...base,add].map(a => a.transportUrl)));
    if (change === "replace viewer") set(rosterKey,JSON.stringify([{...rows[0],kids:true},rows[1]]));
    if (change === "duplicate") set(rosterKey,JSON.stringify([...rows,rows[0]]));
    if (change === "bad roster") set(rosterKey,"[]");
    if (change === "switch back") { set(selected,"two"); set(selected,"one"); }
    if (change === "replace source") {
      set(installed,JSON.stringify([A.transportUrl,C.transportUrl]));
      set(installed,before.get(installed));
    }
    const keep = change === "profile" || change === "installation";
    if (keep) {
      addonOrder(change === "profile" ? base : [...base,add],"stream");
      assert.equal(order.retainStream(add.transportUrl)(),false,"the old press cannot use the new installation");
    }
    assert.equal(held(),keep,"watched installation");
    assert.equal(metadata(),keep,"current catalogue");
    if (change !== "replace source") assert.equal(viewer.current(),keep,"active viewer");
  });
}

test("guest orders stay independent on reload with opaque installation IDs, keyboard focus and per-task reset", () => {
  const original = saved.get(installed);
  show();
  assert.equal(local().length,0);
  pick("stream");
  assert.ok(find('[data-order-move="up"][data-index="0"]').disabled);
  assert.match(find('[data-order-move="up"][data-index="1"]').getAttribute("aria-label"), /Bravo/);
  const announcement = panel().querySelector('[role="status"]');
  move(1);
  assert.ok(announcement.isConnected, "the live status node survives a move");
  assert.ok(panel().contains(document.activeElement) && !document.activeElement.disabled);
  assert.match(panel().querySelector('[role="status"]').textContent,/Bravo/);
  pick("search"); move(2);
  pick("catalog"); move(2); move(1);
  show();
  assert.deepEqual(names(),["Charlie","Alpha","Bravo"]);
  pick("search"); assert.deepEqual(names(),["Alpha","Charlie","Bravo"]);
  pick("stream"); assert.deepEqual(names(),["Bravo","Alpha","Charlie"]);
  assert.equal(local().length,3);
  assert.doesNotMatch(JSON.stringify(local()), /secret|invalid|https|Alpha|Bravo|Charlie|shared|one/);
  assert.doesNotMatch(panel().innerHTML, /secret|invalid|https/);
  click("[data-order-reset]");
  assert.deepEqual(names(),["Alpha","Bravo","Charlie"]);
  pick("search"); assert.deepEqual(names(),["Alpha","Charlie","Bravo"]);
  assert.equal(saved.get(installed),original);
});

test("reverse completion keeps Home rails, Search, typeahead and real stream groups independent", async () => {
  arrange();
  wait("alpha","bravo","charlie");
  renderBoardShell(host,base);
  let loading=loadBoard(base);
  assert.deepEqual(requests.map(r=>r[0]), ["charlie","alpha","bravo"]);
  await finish("bravo","alpha","charlie"); await loading;
  for (const [i,id] of ["charlie","alpha","bravo"].entries()) assert.match(find("#rail-body-"+i).innerHTML, new RegExp(id));
  renderDiscoverShell(host,[A,make("Charlie")],"movie");
  assert.equal(find('[data-action="discover-catalog"]').textContent.trim(),"Charlie");
  requests.length=0; wait("alpha","bravo","charlie");
  renderSearchShell(host,"sample");
  loading=loadSearch(base,"sample",false);
  await finish("bravo","charlie");
  await loadMoreSearch();
  assert.equal(requests.length,3, "a partial first page cannot be requested twice");
  await finish("alpha"); await loading;
  const results = () => find("#search-grid").querySelectorAll("a").map(a=>a.getAttribute("href").split("/").pop());
  assert.deepEqual(results(),["alpha","overlap","charlie","bravo"]);
  assert.match(find("#search-grid").innerHTML,/same-alpha/);
  await loadMoreSearch();
  assert.deepEqual(results().slice(-3),["alpha-more","charlie-more","bravo-more"]);
  requests.length=0;
  await updateSearchSuggestions(base,"sample");
  assert.deepEqual(requests.map(r=>r[0]),["alpha","charlie"]);
  requests.length=0; wait("alpha","bravo","charlie");
  loading=openDetail(host,base,"movie","tt123",null);
  await finish("alpha"); await loading;
  assert.deepEqual(requests.filter(r=>r[1].includes("/stream/")).map(r=>r[0]),["bravo","alpha","charlie"]);
  await finish("charlie","bravo");
  await handleDetailClick(find('[data-action="toggle-sources"]'));
  assert.deepEqual(host.querySelectorAll('[data-action="filter"]').slice(1).map(n=>n.dataset.base),[B,A,C].map(a=>a.transportUrl));
});

test("search changes the one provider serving a type without adding requests, defaults stay progressive", async () => {
  const list=[A,make("Bravo"),C];
  renderSearchShell(host,"q"); wait("alpha");
  const initial=loadSearch(list,"q",false);
  await tick();
  assert.match(find("#search-grid").textContent,/charlie/);
  await finish("alpha"); await initial;
  assert.deepEqual(requests.map(r=>r[0]),["alpha","charlie"]);
  show(list); pick("search"); move(1);
  requests.length=0;
  renderSearchShell(host,"q");
  await loadSearch(list,"q",false);
  assert.deepEqual(requests.map(r=>r[0]),["bravo","charlie"]);
});

test("a renamed or duplicate install keeps its place, a removal drops out and a new provider follows", () => {
  arrange();
  const renamed = {...C, manifest:{...C.manifest,name:"Station"}}, D=make("Delta");
  allow([D,renamed,A]);
  show([D,A,renamed,A,B]);
  assert.deepEqual(names(),["Station","Alpha","Delta"]);
  move(2);
  assert.deepEqual(names(),["Station","Delta","Alpha"]);
  show([renamed,A,D]);
  assert.deepEqual(names(),["Station","Delta","Alpha"]);
});

test("same-name installs can move independently and only matching resources are offered", () => {
  const other=make("Other"); other.manifest.name=A.manifest.name;
  other.manifest.resources=["stream"];
  const list=[A,other]; allow(list); show(list);
  assert.deepEqual(names(),["Alpha"]);
  pick("search"); assert.deepEqual(names(),["Alpha"]);
  pick("stream"); assert.deepEqual(names(),["Alpha","Alpha"]);
  const labels = panel().querySelectorAll('[data-order-move="up"]').map(n=>n.getAttribute("aria-label"));
  assert.notEqual(labels[0],labels[1]);
  move(1); show(list.reverse()); pick("stream");
  assert.ok(find('[data-order-move="up"][data-index="0"]').disabled);
});

test("quota failure and a competing tab leave the visible positions and saved order intact", () => {
  show(); quota=true;
  move(1);
  assert.deepEqual(names(),["Alpha","Bravo","Charlie"]);
  assert.match(panel().querySelector('[role="status"]').textContent,/could|unable|save/i);
  assert.equal(local().length,0);
  quota=false;
  show(); move(1);
  const [[key]]=local();
  saved.set(key,"bad data");
  move(2);
  assert.equal(saved.get(key),"bad data");
  show(); assert.equal(find('[data-order-move="up"]:not([disabled])'),null);
});

test("guest switching away and back, lost permissions and a same-profile Kids flip retire old controls", () => {
  show();
  window.dispatchEvent(new Event("vortx:profile-changed"));
  move(1);
  assert.equal(local().length,0);
  show();allow([B,C]);move(1);
  assert.equal(local().length,0);
  allow(base);show();
  saved.set(rosterKey,JSON.stringify([{...roster[0],kids:true},roster[1]]));
  move(1); show();
  assert.equal(local().length,0);
  assert.equal(find('[data-order-move="up"]:not([disabled])'),null);
});

test("a different profile cannot see or overwrite a saved order, including late search responses", async () => {
  arrange();
  saved.set(selected,"two");show();assert.deepEqual(names(),["Alpha","Bravo","Charlie"]);
  saved.set(selected,"one");show();assert.deepEqual(names(),["Charlie","Alpha","Bravo"]);
  renderSearchShell(host,"q");wait("alpha","bravo","charlie");
  const loading=loadSearch(base,"q",false);
  saved.set(selected,"two");
  await finish("alpha","bravo","charlie");await loading;
  assert.doesNotMatch(find("#search-grid").textContent,/alpha|bravo|charlie/);
  await loadMoreSearch();
  assert.equal(requests.length,3);
});

for (const [name, retire] of Object.entries({
  "a missing local profile": () => saved.set(selected,"removed"),
  "a restricted profile": () => saved.set(rosterKey, JSON.stringify([{...roster[0],restricted:true},roster[1]])),
  "a replacement session before its event": () => saved.set(sessionKey,session("other")),
  "a deleted roster": () => saved.delete(rosterKey),
})) {
  test(name + " cannot send a query or open a stream listing", async () => {
    arrange(); retire();
    try {
      renderSearchShell(host,"private");
      await loadSearch(base,"private",false);
      await updateSearchSuggestions(base,"private");
      assert.equal(requests.length,0);
      assert.doesNotMatch(host.textContent,/alpha|bravo|charlie/);
      const { addonOrder } = await import("./addonOrder.ts");
      const order=addonOrder(base,"stream");
      assert.equal(order.current(),false);
      assert.deepEqual(order.addons,[]);
    } finally { saved.delete(sessionKey); }
  });
}

test("a cross-tab rename keeps the episode reader until the roster actually changes", async () => {
  const { addonOrder } = await import("./addonOrder.ts");
  const { viewerStorageChanged } = await import("./viewerLocal.ts");
  const reader = addonOrder(base, "stream");
  assert.equal(reader.current(), true);
  const update = rows => {
    const oldValue = saved.get(rosterKey), newValue = JSON.stringify(rows);
    saved.set(rosterKey, newValue);
    const event = Object.assign(new Event("storage"), { key:rosterKey, oldValue, newValue });
    window.dispatchEvent(event);
    return event;
  };
  const renamed = [{ ...roster[0], name:"New name", avatar:"M" },roster[1]];
  const cosmetic = update(renamed);
  assert.equal(viewerStorageChanged(cosmetic), false);
  assert.equal(reader.current(), true);
  const retired = update([{ ...renamed[0], recommendationSlot:"retired" },renamed[1]]);
  assert.equal(viewerStorageChanged(retired), true);
  assert.equal(reader.current(), false);
  update(roster);
  assert.equal(reader.current(), false, "a later return cannot revive it");
  for (const oldValue of [null, "{", "[]", JSON.stringify(roster.toReversed())]) {
    assert.equal(viewerStorageChanged({ key:rosterKey, oldValue, newValue:saved.get(rosterKey) }), true);
  }
});

test("a retired order restores progressive default search after a complete reinstall", async () => {
  arrange();
  const fresh=[make("Delta"),make("Echo","series")];
  allow(fresh);
  renderSearchShell(host,"q");wait("delta");
  const initial=loadSearch(fresh,"q",false);
  try {
    await tick();
    assert.match(find("#search-grid").textContent,/echo/);
  } finally { await finish("delta");await initial; }
});

test("providers for types unreachable by search are not offered as search choices", () => {
  const only = make("Special","hidden-type");
  only.manifest.catalogs[0].extraRequired=["search"];
  const list=[A,B,only];
  allow(list);show(list);pick("search");
  assert.deepEqual(names(),["Alpha","Bravo"]);
});

test("Home retires visible rails while a permission refresh is still pending", async () => {
  renderBoardShell(host,base);
  await loadBoard(base);
  assert.match(find("#rail-body-0").innerHTML,/alpha/);
  allow([B,C]);
  window.dispatchEvent(new Event("vortx:addons-changed"));
  assert.equal(find("#rail-body-0"),null);
  assert.ok(find("#home-reload"));
});

test("a replacement installation between Home shell and load cannot reuse the old heading", async () => {
  const order = renderBoardShell(host,base);
  allow([B,C]);
  await loadBoard(base, order);
  assert.deepEqual(requests,[]);
  assert.equal(find("#rail-body-0"),null);
  assert.ok(find("#home-reload"));
});

test("removing a provider in another tab immediately retires visible sources", async () => {
  await openDetail(host,base,"movie","tt123",null);
  await tick();
  await handleDetailClick(find('[data-action="toggle-sources"]'));
  assert.ok(find(".stream-panel"));
  allow([B,C]);
  window.dispatchEvent(Object.assign(new Event("storage"),{key:installed}));
  assert.equal(find(".stream-panel"),null);
});

for (const revoked of [false,true]) {
  test("Find episodes " + (revoked ? "rejects a retired installation" : "uses its original installation"), async () => {
    missingEpisodes = "alpha";
    await openDetail(host,base,"series","tt123",null);
    const findEpisodes = find('[data-action="find-episodes"]');
    assert.ok(findEpisodes);
    if (revoked) window.dispatchEvent(new Event("vortx:addons-changed"));
    await handleDetailClick(findEpisodes);
    assert.deepEqual(requests.filter(([,path])=>path.includes("/meta/")).map(([name])=>name),
      revoked ? ["alpha"] : ["alpha","bravo"]);
    const first = find('.episode[data-video-id="tt123:1:1"]');
    assert.equal(!!first, !revoked);
    if (first) {
      assert.equal(first.innerHTML.includes("Part 1"), false);
      first.dispatchEvent(new FakeEvent("focus", { relatedTarget: host }));
      assert.ok(first.innerHTML.includes("Part 1"));
    }
  });
}

test("reopening the same title before it arrives reuses one read and only the latest Detail requests streams", async () => {
  wait("alpha");
  const first = openDetail(host,base,"movie","tt123",null);
  const next = openDetail(host,base,"movie","tt123",null);
  await finish("alpha");
  await Promise.all([first,next]);
  assert.equal(requests.filter(([,path])=>path.includes("/meta/")).length,1);
  assert.equal(requests.filter(([,path])=>path.includes("/stream/")).length,base.length);
  assert.match(host.innerHTML,/Movie/);
});

test("opening a Home seed transfers the pending provider read to Detail without transferring recommendations", async () => {
  assert.equal(store.toggleLibrary({id:"tt123",type:"movie",name:"Seed"}),true);
  wait("alpha");
  try {
    const permitted = [make("Alpha"),B,C];
    permitted[0].manifest.catalogs[0].extraSupported.push("genre");
    const board = loadBoard(permitted,renderBoardShell(host,permitted));
    if (find("#home-taste").getAttribute("aria-pressed") === "false") find("#home-taste").click();
    await tick();
    const metadata = () => requests.filter(([,path])=>path.includes("/meta/")).map(([name])=>name);
    assert.deepEqual(metadata(),["alpha"]);
    disposeFeatured();
    const detail = openDetail(host,base,"movie","tt123",null);
    await finish("alpha");
    await Promise.all([board,detail]);
    assert.deepEqual(metadata(),["alpha"]);
    assert.match(host.innerHTML,/Movie/);
    assert.equal(find("#top-picks"),null);
  } finally { await finish("alpha");store.removeFromLibrary("tt123"); }
});

test("Home metadata skips a revoked installation and stops before a late fallback", async () => {
  assert.equal(store.toggleLibrary({id:"tt123",type:"movie",name:"Seed"}),true);
  missingMeta="bravo";
  allow([B,C]);wait("bravo");
  try {
    const permitted = [A,make("Bravo"),C];
    permitted[1].manifest.catalogs[0].extraSupported.push("genre");
    renderBoardShell(host,permitted);const loading=loadBoard(permitted);
    if (find("#home-taste").getAttribute("aria-pressed") === "false") find("#home-taste").click();
    await tick();
    const metaHosts=()=>requests.filter(([,p])=>p.includes("/meta/")).map(([id])=>id);
    const first = metaHosts();
    saved.set(selected,"two");
    await finish("bravo");await loading;
    assert.deepEqual(first,["bravo"]);
    assert.deepEqual(metaHosts(),["bravo"]);
  } finally { await finish("bravo");saved.set(selected,"one");store.removeFromLibrary("tt123"); }
});

for (const timing of ["settled","awaiting","after settlement"]) {
  test("Next refreshes a prepared stream listing after the order changes while "+timing, async () => {
    show();pick("stream");move(1);
    const [[key]]=local();
    globalThis.episodePlays=[];
    await openDetail(host,base,"series","tt123",null);
    await handleDetailClick(find('[data-action="open-episode"]'));await tick();
    await handleDetailClick(find('[data-action="play-best"]'));await tick();
    const [play]=episodePlays;
    assert.equal(typeof play?.onPrepareNextEpisode,"function");
    requests.length=0;
    if (timing!=="settled") wait("alpha");
    play.onPrepareNextEpisode();await tick();
    const streams=()=>requests.filter(([,p])=>p.includes("/stream/")).map(([id])=>id);
    assert.deepEqual(streams(),["bravo","alpha","charlie"]);
    const getItem=localStorage.getItem;
    try {
      if (timing==="settled") saved.delete(key);
      play.onNextEpisode();
      if (timing==="awaiting") saved.delete(key);
      if (timing==="after settlement") localStorage.getItem=k=>{
        if (k===key) queueMicrotask(()=>saved.delete(key));
        return getItem(k);
      };
      if (timing!=="settled") await finish("alpha");
      await tick();await tick();
      assert.deepEqual(streams().slice(3),["alpha","bravo","charlie"]);
    } finally { localStorage.getItem=getItem; }
  });
}

test("guest retirement before a storage event, signed-in binding change and blocked vault deny stale writes", () => {
  const notify = () => window.dispatchEvent(Object.assign(new Event("storage"),{key:sessionKey}));
  show();saved.set(sessionKey,session("first"));move(1);
  assert.equal(local().length,0);
  notify();
  show();move(1);
  assert.equal(local().length,1);
  const before = JSON.stringify(local());
  saved.set(sessionKey,session("refreshed"));notify();move(1);
  assert.equal(JSON.stringify(local()),before);
  show();saved.set(sessionKey,"invalid");notify();move(1);
  assert.equal(JSON.stringify(local()),before);
  show();assert.equal(find('[data-order-move="up"]:not([disabled])'),null);
});

test("Search privacy isolates guest and account history before native projection and across account switches", async t => {
  const recent = "vortx.web.recent.v1", old = saved.get(recent);
  const change = id => {
    saved.set(sessionKey, JSON.stringify({ ...JSON.parse(session("test")), account: { id } }));
    policyEvent(sessionKey);
  };
  t.after(() => {
    disposeSearch();
    if (old === undefined) saved.delete(recent); else saved.set(recent, old);
    change("account");
  });
  saved.set(recent, JSON.stringify(["guest term"]));
  change("account-red");
  renderSearchShell(host, "");
  assert.doesNotMatch(host.textContent, /guest term/);
  assert.deepEqual(store.recentSearches(), []);
  bindSearchForm(() => base, () => assert.fail("unexpected submit"));
  await loadSearch(base, "red term");
  assert.deepEqual(store.recentSearches(), ["red term"]);
  assert.deepEqual(JSON.parse(saved.get(recent)), ["guest term"]);
  assert.doesNotMatch(store.exportBackup(), /red term|guest term/);
  change("account-blue");
  assert.doesNotMatch(host.innerHTML, /red term|guest term|a class="poster/);
  assert.deepEqual(store.recentSearches(), []);
  store.addRecentSearch("blue term");
  saved.set(selected, "two");
  assert.deepEqual(store.recentSearches(), []);
  store.addRecentSearch("second viewer");
  saved.set(selected, "one");
  assert.deepEqual(store.recentSearches(), ["blue term"]);
  change("account-red");
  assert.deepEqual(store.recentSearches(), ["red term"]);
  assert.deepEqual(JSON.parse(saved.get(recent)), ["guest term"]);
  for (const [key, raw] of saved) {
    if (/red term|blue term|second viewer/.test(raw)) assert.doesNotMatch(key, /account-red|account-blue|one|two/);
  }
});

// The account transition deliberately retires guest authority in this test process.
test("account profile deletion clears only its Search terms and choices", t => deletionLeavesNoSearchData(t, "account"));

test("native disabled providers never reach controls or search, and profile bindings stay separate", async () => {
  saved.set(sessionKey,session("native"));
  window.dispatchEvent(Object.assign(new Event("storage"),{key:sessionKey}));
  const scope="account.account";
  const entries=base.map(addon=>({identity:addon.transportUrl,addon}));
  function project(binding, extra={}) {
    const profile={...roster[0],binding,main:true,restricted:false,settings:{disabledAddons:[B.transportUrl]},...extra};
    profiles.setNativeProfiles(scope,[profile]);
    store.setNativeAccountProjection({scope,profiles:[profile],ownerAddons:entries,addonsByProfile:{one:entries},
      addonOrderByProfile:{one:entries.map(e=>e.identity)},libraryByProfile:{},watchlistByProfile:{}});
  }
  try {
    const { CINEMETA_URL } = await import("./addon.ts");
    project("binding-a", { settings:{ disabledAddons:[CINEMETA_URL] } });
    assert.ok(store.installedUrls().includes(CINEMETA_URL), "the default catalogue stays pinned");
    assert.equal(store.allowsFocusMetadata(), false, "a disabled default cannot receive optional focus reads");
    project("binding-a");show();
    assert.equal(store.allowsFocusMetadata(), true);
    assert.deepEqual(names(),["Alpha","Charlie"]);
    pick("search");move(1);
    renderSearchShell(host,"sample");await loadSearch(base,"sample",false);
    assert.deepEqual(requests.map(r=>r[0]),["charlie","alpha"]);
    show();pick("search");assert.deepEqual(names(),["Charlie","Alpha"]);
    const original=JSON.stringify(local());
    project("binding-b"); move(1);
    assert.equal(JSON.stringify(local()),original);
    show();pick("search");assert.deepEqual(names(),["Alpha","Charlie"]);
    project("binding-c", {main:false});show();
    assert.equal(find('[data-action="remove-addon"]'), null);
    assert.equal(find("#addon-form button")?.disabled, true);
    pick("search");move(1);show();pick("search");
    assert.deepEqual(names(),["Charlie","Alpha"], "shared members retain personal order controls");
    for (const extra of [{pending:true},{locked:true},{kids:true}]) {
      project("binding-a",extra);
      show();assert.equal(panel(),null);
      requests.length=0;
      renderSearchShell(host,"sample");await loadSearch(base,"sample",false);
      assert.deepEqual(requests,[],"a stale loaded array cannot overrule a blocked projection");
    }
  } finally { profiles.setNativeProfiles("",null);store.setNativeAccountProjection(null); }
});

test("Search choices honour native disabled defaults, account bindings and live withdrawals", async () => {
  const { CINEMETA_URL } = await import("./addon.ts");
  const builtin = { ...make("Default"), transportUrl: CINEMETA_URL };
  const list = [builtin, A, B];
  const entries = list.map(addon => ({ identity: addon.transportUrl, addon }));
  const scope = "account.account";
  saved.set(sessionKey,session("native"));
  policyEvent(sessionKey);
  function project(binding, disabledAddons) {
    const profile = { ...roster[0], binding, main:true, restricted:false, settings:{ disabledAddons } };
    profiles.setNativeProfiles(scope,[profile]);
    store.setNativeAccountProjection({ scope, profiles:[profile], ownerAddons:entries, addonsByProfile:{one:entries},
      addonOrderByProfile:{one:entries.map(e=>e.identity)},libraryByProfile:{},watchlistByProfile:{} });
  }
  try {
    project("first",[CINEMETA_URL]);
    const [key, raw] = setOff(list, 0, "movie");
    assert.deepEqual(names(), ["Alpha","Bravo"]);
    project("second",[CINEMETA_URL]);
    click(searchToggle(0,"movie"));
    assert.equal(saved.get(key),raw);
    show(list); pick("search");
    assert.equal(find(searchToggle(0, "movie")).getAttribute("aria-pressed"), "true");
    project("first",[CINEMETA_URL]);
    renderSearchShell(host, "bird");
    await loadSearch(list,"bird",false);
    assert.deepEqual(requests.map(([id]) => id),["bravo"]);
    const get = localStorage.getItem;
    try {
      localStorage.getItem = name => name.startsWith(installed + ".edits.") ? "{broken" : get(name);
      await updateSearchSuggestions(list, "bird");
      assert.equal(requests.length, 1, "an unreadable withdrawal must not restore the original provider");
    } finally { localStorage.getItem = get; }
    project("first",[CINEMETA_URL,B.transportUrl]);
    await loadMoreSearch();
    await updateSearchSuggestions(list,"bird");
    assert.equal(requests.length,1);
  } finally {
    disposeSearch();
    profiles.setNativeProfiles("",null);
    store.setNativeAccountProjection(null);
  }
});

test("delivered profile replacement with identical final storage retires the original controls", () => {
  show();
  for (const id of ["two","one"]) {
    saved.set(selected,id);
    window.dispatchEvent(Object.assign(new Event("storage"),{key:selected}));
  }
  move(1);
  assert.equal(local().length,0);
});

test("a removed search provider cannot return late suggestions or initiate the next lookup", async () => {
  arrange();renderSearchShell(host,"sample");
  wait("alpha");
  const lookup=updateSearchSuggestions(base,"sample");
  allow([B,C]);
  find("#search-suggest").innerHTML="New view";
  await finish("alpha");await lookup;
  assert.equal(find("#search-suggest").textContent,"New view");
  assert.deepEqual(requests.map(r=>r[0]),["alpha"]);
});

test("Discover keeps an explicit choice and never pages a no-longer-installed catalogue", async () => {
  const list = [A,make("Bravo"),make("Charlie")];
  show(list); move(2); move(1);
  renderDiscoverShell(host,list,"movie");
  await loadDiscover(list,"movie");
  const first = requests.at(-1)[0];
  assert.equal(first,"charlie");
  show(list); pick("search");move(1);
  renderDiscoverShell(host,list,"movie");
  await loadDiscover(list,"movie");
  assert.equal(requests.at(-1)[0],first);
  allow([A,B]);
  await loadMoreDiscover();
  assert.equal(requests.length,2);
});

test("Live keeps provider order when the last provider responds first and station IDs overlap", async t => {
  const original = globalThis.fetch;
  t.after(() => { globalThis.fetch = original; });
  globalThis.fetch = async url => {
    const { metas } = await (await original(url)).json();
    return Response.json({ metas: metas.map(row => ({ ...row, type: "tv" })) });
  };
  const { renderLive, loadLive } = await import("../views/live.ts");
  const list = [make("Alpha","tv"),make("Bravo","tv"),C];
  show(list); move(2); move(1);
  renderLive(host,list);
  wait("alpha","bravo","charlie");
  const loading=loadLive(list);
  await finish("bravo","alpha","charlie");await loading;
  const labels = host.querySelectorAll('[data-action="live-open"]').map(node=>node.getAttribute("title"));
  assert.deepEqual(labels,["charlie","same-charlie","alpha","same-alpha","bravo","same-bravo"]);
});

const streamHosts = () => requests.filter(([, path]) => path.includes("/stream/")).map(([id]) => id);
const backup = index => click(`[data-backup="${index}"]`);
const direct = (id,episode) => ({
  name:"1080p English H.264 AAC", url:`https://media.invalid/${id}${episode ?? ""}.mp4`,
  behaviorHints:{ bingeGroup:"same", filename:episode ? `Series.S01E0${episode}.1080p.mp4` : "Film.1080p.mp4" },
});
function useBackups(threshold = 2) {
  show(); pick("stream"); backup(1);
  if (threshold !== 2) click(`[data-needed="${threshold}"]`);
  streamReply = id => Response.json({streams:[direct(id)]});
}
async function film() {
  await openDetail(host,base,"movie","tt123",null);
  await tick();await tick();
}
const allBackups = () => find('[data-action="all-backups"]');

async function coldDesktop(t, fields = {}, episode = false, additional = []) {
  const desktop = await import("./desktop.ts");
  const location = globalThis.location, bridge = Promise.withResolvers(), commands = [];
  globalThis.location = { ...location, origin: "https://web.vortx.tv" };
  globalThis.__TAURI__ = { core: { invoke: async command => {
    commands.push(command);
    return command === "server_base_url" ? bridge.promise : null;
  } } };
  const ready = desktop.primeTorrentServer();
  globalThis.episodePlays = [];
  wait("bravo", "charlie");
  let opened;
  t.after(async () => {
    closeDetail();
    bridge.resolve(null);
    await ready;
    await finish("bravo", "charlie");
    await opened;
    delete globalThis.__TAURI__;
    globalThis.location = location;
    assert.deepEqual(commands, ["server_base_url"]);
  });
  streamReply = id => Response.json({ streams: id === "alpha"
    ? [{ name: "Movie 1080p", infoHash: "a".repeat(40), fileIdx: 0, ...fields }, ...additional] : [direct(id)] });
  if (episode) {
    await openDetail(host, base, "series", "tt123", null);
    opened = handleDetailClick(find('[data-action="open-episode"]'));
    await tick();
  } else await film();
  assert.deepEqual(streamHosts(), ["alpha", "bravo", "charlie"]);
  if (!additional.length) assert.equal(find('[data-action="play-best"]'), null);
  return async (supported = true) => {
    bridge.resolve({ contract: 1, base: "http://127.0.0.1:48223",
      methods: supported ? ["mpv_play", "mpv_stop", "mpv_set_paused", "mpv_seek_relative", "mpv_status"] : [] });
    assert.equal(await ready, supported);
    refreshDesktopSources();
    assert.deepEqual(streamHosts(), ["alpha", "bravo", "charlie"]);
    assert.equal(requests.some(([, path]) => path.endsWith("/create")), false);
    assert.equal(episodePlays.length, 0);
  };
}

for (const [reason, fields, episode] of [
  ["bad hash", { infoHash: "bad" }],
  ["negative index", { fileIdx: -1 }],
  ["out-of-range index", { fileIdx: 4096 }],
  ["movie sample", { behaviorHints: { filename: "sample.mkv" } }],
  ["missing episode index", { fileIdx: undefined }, true],
  ["wrong episode", { behaviorHints: { filename: "Show.S01E02.mkv" } }, true],
]) {
  test("desktop preview leaves the next provider eligible after " + reason, async t => {
    const wake = await coldDesktop(t, fields, episode);
    await wake();
    assert.equal(!!find('[data-action="play-best"]'), false);
    await finish("bravo");
    await handleDetailClick(find('[data-action="toggle-sources"]'));
    assert.equal(find('[data-action="play-stream"]')?.dataset.base, B.transportUrl);
    assert.match(host.textContent, /Still finding more sources/);
    assert.equal(episodePlays.length, 0);
  });
}

for (const episode of [false, true]) {
  test("desktop preview allows a checkable " + (episode ? "episode" : "unindexed movie"), async t => {
    const wake = await coldDesktop(t, episode ? { fileIdx: 1 } : { fileIdx: undefined }, episode);
    await wake();
    assert.ok(find('[data-action="play-best"]'));
    assert.match(host.textContent, /Still finding more sources/);
  });
}

test("desktop cold start exposes the waiting torrent before a slow sibling without starting it", async t => {
  const wake = await coldDesktop(t);
  await wake();
  assert.ok(find('[data-action="play-best"]'));
  assert.match(host.textContent, /Still finding more sources/);
  await handleDetailClick(find('[data-action="toggle-sources"]'));
  assert.equal(find('[data-action="play-stream"]')?.dataset.base, A.transportUrl);
  await finish("charlie", "bravo");
  assert.deepEqual(host.querySelectorAll(".stream").map(row => row.dataset.base), base.map(a => a.transportUrl));
  assert.doesNotMatch(host.textContent, /Still finding/);
  assert.equal(episodePlays.length, 0);
});

test("desktop cold start checks the chosen file only on a click and keeps conflicting quality behind confirmation", async t => {
  const wake = await coldDesktop(t);
  await wake();
  const original = globalThis.fetch, checks = [], infoHash = "a".repeat(40);
  globalThis.fetch = async (url, init) => {
    if (!url.endsWith("/create")) return original(url, init);
    checks.push([url, init.method]);
    const response = Response.json({ infoHash, files: [{ name: "Movie.720p.mp4", length: 1000000 }] });
    return Object.defineProperty(response, "url", { value: url });
  };
  t.after(() => { globalThis.fetch = original; });
  await handleDetailClick(find('[data-action="toggle-sources"]'));
  await handleDetailClick(find('[data-action="play-stream"]'));
  assert.deepEqual(checks, [[`http://127.0.0.1:48223/${infoHash}/create`, "POST"]]);
  await finish("bravo", "charlie");
  const confirm = find('[data-action="choose-movie-file"]');
  assert.ok(confirm);
  await handleDetailClick(find('[data-action="cancel-torrent-file"]'));
  assert.equal(find('[data-action="choose-movie-file"]'), null);
  await handleDetailClick(confirm);
  assert.equal(checks.length, 1);
  assert.equal(episodePlays.length, 0);
});

test("desktop preview keeps the visible direct choice when the same provider also offers a torrent", async t => {
  const { getSettings, updateSettings } = await import("./settings.ts");
  const prior = getSettings().sourceOrder;
  updateSettings({ sourceOrder: ["torrent", "debrid", "usenet", "direct"] });
  t.after(() => updateSettings({ sourceOrder: prior }));
  const directMovie = { name: "Film 720p", url: "https://media.invalid/alpha.mp4" };
  const wake = await coldDesktop(t, {}, false, [directMovie]);
  const watch = find('[data-action="play-best"]');
  assert.ok(watch);
  assert.match(watch.textContent, /720p/);
  await wake();
  assert.equal(find('[data-action="play-best"]'), watch);
  await handleDetailClick(watch);
  assert.equal(requests.some(([, path]) => path.endsWith("/create")), false);
  assert.equal(episodePlays[0]?.fallbacks[0], directMovie.url);
});

test("desktop cold start retains a direct preview selected while another provider is pending", async t => {
  const wake = await coldDesktop(t);
  await finish("bravo");
  const watch = find('[data-action="play-best"]');
  assert.ok(watch);
  await wake();
  assert.equal(find('[data-action="play-best"]'), watch);
  await handleDetailClick(watch);
  await finish("charlie");
  assert.equal(episodePlays.length, 1);
  assert.equal(episodePlays[0].fallbacks[0], direct("bravo").url);
  assert.equal(requests.some(([, path]) => path.endsWith("/create")), false);
});

for (const reason of ["Back", "profile switch", "removed add-on", "failed capability", "new filter", "protected reply"]) {
  test("desktop cold start cannot publish a waiting torrent after " + reason, async t => {
    const wake = await coldDesktop(t, reason === "protected reply" ? { drm: true } : {});
    if (reason === "Back") closeDetail();
    if (reason === "removed add-on") allow([B, C]);
    if (reason === "profile switch") {
      saved.set(selected, "two");
      window.dispatchEvent(Object.assign(new Event("storage"), { key: selected }));
    }
    if (reason === "new filter") {
      const { getSettings, updateSettings } = await import("./settings.ts");
      const prior = getSettings().directLinksOnly;
      updateSettings({ directLinksOnly: true });
      t.after(() => updateSettings({ directLinksOnly: prior }));
    }
    await wake(reason !== "failed capability");
    assert.equal(find('[data-action="play-best"]'), null);
    assert.equal(find('[data-action="toggle-sources"]'), null);
  });
}

test("the first useful stream can play before the last response and late arrivals cannot replace its listing", async () => {
  globalThis.episodePlays = [];
  wait("bravo", "charlie");
  streamReply = id => Response.json({ streams: [direct(id)] });
  try {
    await film();
    assert.deepEqual(streamHosts(), ["alpha", "bravo", "charlie"]);
    assert.match(host.textContent, /Still finding more sources/);
    await handleDetailClick(find('[data-action="toggle-sources"]'));
    const early = find('[data-action="play-stream"]');
    assert.equal(early?.dataset.base, A.transportUrl);
    await handleDetailClick(early);
    assert.equal(episodePlays.length, 1);
    assert.equal(episodePlays[0].fallbacks[0], direct("alpha").url);
    assert.equal(episodePlays[0].subtitleChoiceCurrent(), true);
  } finally { await finish("bravo", "charlie"); }
  assert.equal(episodePlays.length, 1);
  assert.equal(episodePlays[0].subtitleChoiceCurrent(), true);
  assert.doesNotMatch(host.textContent, /Still finding/);
  assert.equal(find('[data-action="refresh-sources"]').disabled, false);
});

for (const openFirst of [true, false]) {
  test("manual choices expose every ready installation when Sources opens " + (openFirst ? "before" : "after") + " another reply", async t => {
    globalThis.episodePlays = [];
    const earlier = Promise.withResolvers();
    wait("charlie");
    streamReply = async id => {
      if (id === "alpha") await earlier.promise;
      return Response.json({ streams: [id === "bravo" ? { name: "720p", url: direct(id).url } : direct(id)] });
    };
    try {
      await film();
      const first = find('[data-action="play-best"]');
      assert.match(first.textContent, /720p/);
      const focusEvents = [];
      if (openFirst) {
        document.documentElement.classList.add("tv");
        await handleDetailClick(find('[data-action="toggle-sources"]'));
        find('[data-action="play-stream"]').focus();
        const prototype = dom.FakeElement.prototype, focus = prototype.focus;
        t.after(() => { prototype.focus = focus; document.documentElement.classList.remove("tv"); });
        prototype.focus = function () {
          if (this.dataset.action === "play-stream") focusEvents.push(this.dataset.base);
          focus.call(this);
        };
      }
      earlier.resolve();
      await tick();
      if (!openFirst) {
        assert.equal(find('[data-action="play-best"]'), first, "a closed list needs no redraw");
        await handleDetailClick(find('[data-action="toggle-sources"]'));
      }
      const rows = host.querySelectorAll(".stream");
      assert.deepEqual(rows.map(row => row.dataset.base), [A.transportUrl, B.transportUrl]);
      if (openFirst) {
        assert.equal(document.activeElement, rows[1]);
        assert.deepEqual(focusEvents, [B.transportUrl], "the remote must never focus another file, even briefly");
      }
      const watch = find('[data-action="play-best"]');
      assert.match(watch.textContent, /720p/, "new manual choices cannot silently replace Watch");
      assert.match(host.textContent, /Still finding/);
      assert.equal(episodePlays.length, 0);
      await handleDetailClick(openFirst ? rows[0] : watch);
      assert.equal(episodePlays[0].fallbacks[0], direct(openFirst ? "alpha" : "bravo").url);
    } finally { earlier.resolve(); await finish("charlie"); }
    assert.deepEqual(streamHosts(), ["alpha", "bravo", "charlie"]);
    assert.equal(episodePlays.length, 1);
    assert.equal(episodePlays[0].subtitleChoiceCurrent(), true);
  });
}

for (const count of [40, 80]) {
  test("TV focus follows the exact release across " + count + " earlier rows and respects page navigation", async t => {
    globalThis.episodePlays = [];
    const earlier = Promise.withResolvers();
    wait("charlie");
    streamReply = async id => {
      if (id === "alpha") await earlier.promise;
      const streams = id === "alpha" ? Array.from({ length: count }, (_, i) => direct("alpha" + i)) :
        id === "bravo" ? [direct("first"), direct("selected")] : [direct(id)];
      return Response.json({ streams });
    };
    document.documentElement.classList.add("tv");
    t.after(() => document.documentElement.classList.remove("tv"));
    try {
      await film();
      await handleDetailClick(find('[data-action="toggle-sources"]'));
      const old = host.querySelectorAll(".stream")[1];
      old.focus();
      const draws = recordEpisodeRenders(t);
      earlier.resolve();
      await tick();
      assert.equal(draws.length, 1, "draw the correct page without first mounting the wrong rows");
      assert.match(host.textContent, /Still finding/);
      assert.equal(document.activeElement.dataset.base, B.transportUrl);
      assert.equal(document.activeElement.dataset.index, "1");
      assert.equal(host.querySelectorAll(".stream").length, 2);
      await handleDetailClick(old);
      assert.equal(episodePlays.length, 0, "a retired row is never reused");
      if (count === 40) {
        const previous = find('[data-action="source-page"][data-page="0"]');
        previous.focus();
        await handleDetailClick(previous);
        assert.equal(find(".stream").dataset.base, A.transportUrl);
        await finish("charlie");
        assert.equal(find(".stream").dataset.base, A.transportUrl, "the explicit page survives settlement");
        assert.equal(document.activeElement.dataset.action, "source-page");
      } else {
        await finish("charlie");
        assert.equal(document.activeElement.dataset.base, B.transportUrl);
        await handleDetailClick(document.activeElement);
        assert.equal(episodePlays[0].fallbacks[0], direct("selected").url);
      }
    } finally { earlier.resolve(); await finish("charlie"); }
  });
}

test("TV focus keeps the selected direct route visible when it becomes a file alternative", async t => {
  globalThis.episodePlays = [];
  const earlier = Promise.withResolvers();
  wait("charlie");
  streamReply = async id => {
    if (id === "alpha") await earlier.promise;
    return Response.json({ streams: [{ ...direct(id), name: "[RD+] 1080p English", infoHash: "a".repeat(40), fileIdx: 1 }] });
  };
  document.documentElement.classList.add("tv");
  t.after(() => document.documentElement.classList.remove("tv"));
  try {
    await film();
    await handleDetailClick(find('[data-action="toggle-sources"]'));
    const original = find(".stream");
    original.focus();
    earlier.resolve();
    await tick();
    const toggle = find('[data-action="source-alternatives"]');
    const route = find('[data-alternative="true"]');
    assert.ok(route && document.activeElement === route, "the selected route stays focused inside its new disclosure");
    assert.equal(route.dataset.base, B.transportUrl);
    assert.equal(route.disabled, false);
    assert.equal(route.closest('[role="group"]').hidden, false);
    assert.equal(toggle.getAttribute("aria-expanded"), "true");
    assert.equal(find(".stream").dataset.base, A.transportUrl, "the primary still follows installation order");
    await handleDetailClick(original);
    await handleDetailClick(toggle);
    assert.ok(route.disabled && route.closest('[role="group"]').hidden);
    await handleDetailClick(route);
    assert.equal(episodePlays.length, 0, "neither a detached route nor a closed alternative can play");
    await handleDetailClick(toggle);
    await handleDetailClick(route);
    assert.equal(episodePlays[0].fallbacks[0], direct("bravo").url);
  } finally { earlier.resolve(); await finish("charlie"); }
});

test("TV focus keeps an expanded fourth match when Top 3 moves the installation to another page", async t => {
  globalThis.episodePlays = [];
  const list = [A, ...Array.from({ length: 13 }, (_, i) => make("Other" + i)), B, C];
  allow(list);
  const earlier = Promise.withResolvers();
  wait("charlie");
  streamReply = async id => {
    if (id === "alpha") await earlier.promise;
    return Response.json({ streams: Array.from({ length: id === "bravo" ? 5 : 3 }, (_, i) => direct(id + i)) });
  };
  document.documentElement.classList.add("tv");
  t.after(() => document.documentElement.classList.remove("tv"));
  try {
    await openDetail(host, list, "movie", "tt123", null);
    await tick(); await tick();
    await handleDetailClick(find('[data-action="toggle-sources"]'));
    await handleDetailClick(find('[data-action="source-limit"]'));
    const more = host.querySelectorAll('[data-action="source-more"]').find(node => node.textContent.includes("Bravo"));
    await handleDetailClick(more);
    const selected = () => host.querySelectorAll(".stream").find(node => node.dataset.base === B.transportUrl && node.dataset.index === "3");
    selected().focus();
    const draws = recordEpisodeRenders(t);
    earlier.resolve();
    await tick();
    assert.equal(draws.length, 1, "locate the expanded match before redrawing");
    assert.match(host.textContent, /Still finding/);
    assert.ok(selected() && document.activeElement === selected(), "the expanded fourth match stays focused");
    assert.ok(find('[data-action="source-page"][data-page="0"]'));
    assert.ok(find('[data-action="source-fewer"]'));
    await finish("charlie");
    assert.ok(selected() && document.activeElement === selected(), "the expanded fourth match stays focused");
    await handleDetailClick(document.activeElement);
    assert.equal(episodePlays[0].fallbacks[0], direct("bravo3").url);
  } finally { earlier.resolve(); await finish("charlie"); }
});

test("a source search can play its first match during a slow reply without losing the query", async () => {
  globalThis.episodePlays = [];
  wait("bravo", "charlie");
  streamReply = id => Response.json({ streams: [direct(id)] });
  try {
    await film();
    await handleDetailClick(find('[data-action="toggle-sources"]'));
    const field = find(".source-query");
    field.focus();
    field.value = "Bravo";
    field.dispatchEvent(new FakeEvent("input"));
    assert.equal(find(".stream"), null);
    await finish("bravo");
    const match = find(".stream");
    assert.equal(match?.dataset.base, B.transportUrl);
    assert.equal(document.activeElement, find(".source-query"));
    assert.equal(document.activeElement.value, "Bravo");
    assert.match(host.textContent, /Still finding/);
    await handleDetailClick(match);
    assert.equal(episodePlays[0].fallbacks[0], direct("bravo").url);
  } finally { await finish("bravo", "charlie"); }
});

for (const slow of [true, false]) {
  test("simultaneous manual arrivals draw once " + (slow ? "before a slow reply" : "at completion"), async t => {
    const list = slow ? [...base, make("Delta")] : base;
    allow(list);
    wait("bravo", "charlie", "delta");
    streamReply = id => Response.json({ streams: [direct(id)] });
    try {
      await openDetail(host, list, "movie", "tt123", null);
      await tick();
      await handleDetailClick(find('[data-action="toggle-sources"]'));
      const draws = recordEpisodeRenders(t);
      pending.get("charlie").resolve();
      pending.get("bravo").resolve();
      await tick();
      assert.deepEqual(host.querySelectorAll(".stream").map(row => row.dataset.base), base.map(a => a.transportUrl));
      assert.equal(host.textContent.includes("Still finding"), slow);
      assert.equal(draws.length, 1);
    } finally { await finish("bravo", "charlie", "delta"); }
    assert.deepEqual(host.querySelectorAll(".stream").map(row => row.dataset.base), list.map(a => a.transportUrl));
  });
}

test("a protected leading row cannot block a clear Watch preview while other providers wait", async () => {
  globalThis.episodePlays = [];
  wait("bravo", "charlie");
  streamReply = id => Response.json({ streams: [{ ...direct(id), drm: true }, { name: "720p", url: direct("clear").url }] });
  try {
    await film();
    const watch = find('[data-action="play-best"]');
    assert.match(watch.textContent, /720p/);
    await handleDetailClick(watch);
    assert.deepEqual(episodePlays[0].fallbacks, [direct("clear").url]);
  } finally { await finish("bravo", "charlie"); }
});

test("a matching quality label from another provider cannot take the focused file", async t => {
  globalThis.episodePlays = [];
  const earlier = Promise.withResolvers();
  wait("charlie");
  streamReply = async id => {
    if (id === "alpha") await earlier.promise;
    return Response.json({ streams: [direct(id)] });
  };
  document.documentElement.classList.add("tv");
  t.after(() => document.documentElement.classList.remove("tv"));
  try {
    await film();
    await handleDetailClick(find('[data-action="toggle-picker"]'));
    await handleDetailClick(find('[data-action="picker-tier"]'));
    const old = find('[data-action="play-variant"]');
    old.focus();
    earlier.resolve();
    await tick();
    assert.equal(document.activeElement.dataset.action, "play-variant");
    assert.equal(host.querySelectorAll('[data-action="play-variant"]').length, 1);
    await handleDetailClick(old);
    assert.equal(episodePlays.length, 0);
    await finish("charlie");
    await handleDetailClick(document.activeElement);
    assert.equal(episodePlays[0].fallbacks[0], direct("bravo").url);
  } finally { earlier.resolve(); await finish("charlie"); }
});

test("a ready quality variant can play before the last provider without changing the focused release", async () => {
  globalThis.episodePlays = [];
  const earlier = Promise.withResolvers();
  wait("charlie");
  streamReply = async id => {
    if (id === "alpha") await earlier.promise;
    return Response.json({ streams: [id === "alpha" ? { ...direct(id), name: "1080p BluRay Remux" } : direct(id)] });
  };
  try {
    await film();
    await handleDetailClick(find('[data-action="toggle-picker"]'));
    await handleDetailClick(find('[data-action="picker-tier"]'));
    const initial = find('[data-action="play-variant"]');
    initial.focus();
    earlier.resolve();
    await tick();
    const variants = host.querySelectorAll('[data-action="play-variant"]');
    assert.equal(variants.length, 2);
    assert.equal(document.activeElement, variants[1]);
    await handleDetailClick(initial);
    assert.equal(episodePlays.length, 0, "a detached button cannot target its replacement");
    await handleDetailClick(variants[0]);
    assert.equal(episodePlays[0].fallbacks[0], direct("alpha").url);
  } finally { earlier.resolve(); await finish("charlie"); }
});

test("a late higher-priority provider restores the final order without moving focus to another file", async () => {
  globalThis.episodePlays = [];
  const delayed = Promise.withResolvers();
  let preview;
  streamReply = async id => {
    if (id === "alpha") await delayed.promise;
    return Response.json({ streams: id === "charlie" ? [] : [direct(id)] });
  };
  try {
    await film();
    preview = find('[data-action="play-best"]');
    assert.ok(preview);
    await handleDetailClick(find('[data-action="toggle-sources"]'));
    const early = find('[data-action="play-stream"]');
    assert.equal(early?.dataset.base, B.transportUrl);
    early.focus();
  } finally { delayed.resolve(); await tick(); }
  assert.deepEqual(host.querySelectorAll(".stream").map(row => row.dataset.base), [A.transportUrl, B.transportUrl]);
  assert.equal(document.activeElement.dataset.base, B.transportUrl);
  assert.match(retrySource(2).textContent, /no sources/i);
  assert.doesNotMatch(host.textContent, /Still finding/);
  await handleDetailClick(preview);
  assert.equal(episodePlays.length, 0, "a retired Watch press cannot select a different file");
  await handleDetailClick(find('[data-action="play-best"]'));
  assert.equal(episodePlays[0].fallbacks[0], direct("alpha").url);
});

test("filtered and protected-only replies cannot occupy the early playable slot", async () => {
  const { getSettings, updateSettings } = await import("./settings.ts");
  const old = getSettings().hideWords;
  wait("bravo", "charlie");
  streamReply = id => Response.json({ streams: id === "alpha" ? [
    { ...direct(id), name: "1080p avoid" }, { ...direct(id), drm: true },
  ] : [direct(id)] });
  try {
    updateSettings({ hideWords: "avoid" });
    await film();
    assert.equal(find('[data-action="toggle-sources"]'), null);
    await finish("bravo");
    await handleDetailClick(find('[data-action="toggle-sources"]'));
    assert.equal(find('[data-action="play-stream"]')?.dataset.base, B.transportUrl);
  } finally {
    await finish("bravo", "charlie");
    updateSettings({ hideWords: old });
  }
});

test("closing Detail aborts active stream reads and retires queued installations before dispatch", async t => {
  const all = [...base, make("Delta"), make("Echo"), make("Foxtrot")];
  allow(all);
  const original = globalThis.fetch, signals = [], delayed = Promise.withResolvers();
  t.after(() => { globalThis.fetch = original; });
  globalThis.fetch = async (url, init) => {
    if (new URL(url).pathname.includes("/stream/")) {
      signals.push(init.signal);
      await delayed.promise;
    }
    return original(url, init);
  };
  try {
    await openDetail(host, all, "movie", "tt123", null);
    assert.equal(signals.length, 4);
    closeDetail();
    assert.ok(signals.every(signal => signal.aborted));
  } finally { delayed.resolve(); await tick(); }
  assert.equal(signals.length, 4);
  assert.equal(find('[data-action="play-best"]'), null);
});

test("a primary result is usable while backups run, and changing viewer retires it and the pending wave", async () => {
  useBackups(3);
  wait("bravo");
  try {
    await film();
    assert.deepEqual(streamHosts(), ["alpha", "charlie", "bravo"]);
    assert.ok(find('[data-action="play-best"]'));
    saved.set(selected, "two");
    window.dispatchEvent(Object.assign(new Event("storage"), { key: selected }));
  } finally { await finish("bravo"); }
  assert.equal(find('[data-action="play-best"]'), null);
  assert.equal(find('[data-action="toggle-sources"]'), null);
});

// Reading the final DOM alone misses an intermediate page built with the last episode's rows.
function recordEpisodeRenders(t) {
  const draws = [];
  const property = Object.getOwnPropertyDescriptor(dom.FakeElement.prototype, "innerHTML");
  Object.defineProperty(host, "innerHTML", {
    configurable: true, get: property.get,
    set(html) {
      draws.push(html);
      property.set.call(this, html);
    },
  });
  t.after(() => { delete host.innerHTML; });
  return draws;
}

test("opening an episode goes straight to loading without drawing an empty result first", async t => {
  await openDetail(host, base, "series", "tt123", null);
  await tick();
  const draws = recordEpisodeRenders(t);
  wait("alpha", "bravo", "charlie");
  const opened = handleDetailClick(find('[data-action="open-episode"]'));
  try {
    assert.equal(draws.some(html => html.includes("No playable sources")), false);
    assert.equal(draws.length, 1);
    assert.match(draws[0], /Finding the best source/);
  } finally {
    await finish("alpha", "bravo", "charlie");
    await opened;
  }
  assert.ok(find('[data-action="play-best"]'));
});

for (const prepared of [false, true]) {
  test((prepared ? "pending" : "cold") + " Next never draws a new episode with the previous episode's Watch choice", async t => {
    globalThis.episodePlays = [];
    streamReply = (id, path) => Response.json({ streams: [direct(id, path.endsWith(":2.json") ? 2 : 1)] });
    await openDetail(host, base, "series", "tt123", null);
    await handleDetailClick(find('[data-action="open-episode"]'));
    await handleDetailClick(find('[data-action="play-best"]'));
    const [play] = episodePlays;
    play.continuity.measured(1920, 1080);
    requests.length = 0;
    wait("alpha", "bravo", "charlie");
    try {
      if (prepared) { play.onPrepareNextEpisode(); await tick(); }
      const draws = recordEpisodeRenders(t);
      play.onNextEpisode();
      assert.equal(draws.some(html => html.includes('data-action="play-best"')), false);
      assert.equal(draws.length, 1);
      assert.match(draws[0], /Finding the best source/);
      assert.equal(episodePlays.length, 1);
    } finally { await finish("alpha", "bravo", "charlie"); }
    assert.equal(episodePlays.length, 2);
    assert.equal(episodePlays[1].fallbacks[0], direct("alpha", 2).url);
    assert.deepEqual(streamHosts(), ["alpha", "bravo", "charlie"]);
  });
}

for (const preparing of [false, true]) {
  test((preparing ? "pending" : "cold") + " Next can use the watched installation before unrelated providers finish", async () => {
    globalThis.episodePlays = [];
    streamReply = (id, path) => Response.json({ streams: [direct(id, path.endsWith(":2.json") ? 2 : 1)] });
    await openDetail(host, base, "series", "tt123", null);
    await handleDetailClick(find('[data-action="open-episode"]'));
    await handleDetailClick(find('[data-action="play-best"]'));
    const [play] = episodePlays;
    play.continuity.measured(1920, 1080);
    requests.length = 0;
    wait("bravo", "charlie");
    try {
      if (preparing) { play.onPrepareNextEpisode(); await tick(); }
      assert.equal(episodePlays.length, 1);
      play.onNextEpisode();
      await tick();
      assert.equal(episodePlays[1]?.fallbacks[0], direct("alpha", 2).url);
    } finally { await finish("bravo", "charlie"); }
    assert.deepEqual(streamHosts(), ["alpha", "bravo", "charlie"]);
    assert.equal(episodePlays.length, 2);
    assert.equal(episodePlays[1].subtitleChoiceCurrent(), true);
  });
}

for (const preparation of ["cold", "pending", "matched", "warm"]) {
  test("Choose source keeps all installations when the next episode is " + preparation, async () => {
    const play = await watchFirstEpisode();
    assert.equal(play.upNext.read().code, "S1E2");
    wait("alpha", "bravo", "charlie");
    try {
      if (preparation !== "cold") { play.onPrepareNextEpisode(); await tick(); }
      if (preparation === "warm") await finish("alpha", "bravo", "charlie");
      if (preparation === "matched") await finish("alpha");
      play.upNext.choose();
      await tick();
    } finally { await finish("alpha", "bravo", "charlie"); }
    await tick();
    assert.equal(episodePlays.length, 1);
    assert.deepEqual(streamHosts().sort(), ["alpha", "bravo", "charlie"]);
    assert.deepEqual(host.querySelectorAll(".stream").map(row =>
      base.findIndex(el => el.transportUrl === row.dataset.base)), [0, 1, 2]);
  });
}

async function watchFirstEpisode(providers = base) {
  globalThis.episodePlays = [];
  streamReply = id => Response.json({ streams: [direct(id, 1)] });
  await openDetail(host, providers, "series", "tt123", null);
  await handleDetailClick(find('[data-action="open-episode"]'));
  await handleDetailClick(find('[data-action="play-best"]'));
  const [play] = episodePlays;
  assert.equal(play.fallbacks[0], direct("alpha", 1).url);
  play.continuity.measured(1920, 1080);
  requests.length = 0;
  streamReply = id => Response.json({ streams: [direct(id, 2)] });
  return play;
}

for (const prepared of [false, true]) {
  test("the six-minute preload uses the watched reply " +
    (prepared ? "already received while the rest load" : "as soon as it arrives"), async () => {
    const play = await watchFirstEpisode();
    wait("alpha", "bravo", "charlie");
    try {
      if (prepared) {
        play.onPrepareNextEpisode();
        await finish("alpha");
      }
      let offer;
      const reading = play.onPreloadNextEpisode().then(value => { offer = value; });
      if (!prepared) await finish("alpha");
      await tick();
      assert.equal(offer?.url, direct("alpha", 2).url);
      assert.ok(offer.current());
      assert.equal(episodePlays.length, 1);
      await reading;
      if (prepared) {
        await finish("bravo", "charlie");
        assert.ok(offer.current(), "the final ordered result retains that object");
      }
      let validAtHandoff;
      episodePlays.push = function (options) {
        validAtHandoff = offer.current();
        return Array.prototype.push.call(this, options);
      };
      play.onNextEpisode();
      await tick();
      assert.equal(episodePlays.length, 2);
      assert.ok(validAtHandoff, "the actual transfer can take the waiting video");
      assert.equal(episodePlays[1].preloadedRow, offer.row);
      assert.equal(episodePlays[1].fallbacks[0], offer.url);
      assert.equal(offer.current(), false);
      if (prepared) {
        assert.equal(episodePlays[1].onShowSources(), true);
        assert.deepEqual(host.querySelectorAll(".stream").map(row => row.dataset.base), base.map(a => a.transportUrl));
      }
    } finally { await finish("alpha", "bravo", "charlie"); }
    assert.deepEqual(streamHosts(), ["alpha", "bravo", "charlie"]);
  });
}

test("a matched preload cannot survive a profile change or a higher decoded floor", async () => {
  for (const profile of [false, true]) {
    const play = await watchFirstEpisode();
    wait("bravo", "charlie");
    try {
      let offer;
      void play.onPreloadNextEpisode().then(value => { offer = value; });
      await tick();
      assert.ok(offer?.current());
      if (profile) saved.set(selected, "two");
      else play.continuity.measured(3840, 2160);
      assert.equal(offer.current(), false);
    } finally { await finish("bravo", "charlie"); }
    assert.equal(episodePlays.length, 1);
    closeDetail();
  }
});

test("early preload waits for the exact installation and rejects changed, protected and lower releases", async () => {
  for (const mismatch of [
    { name: "720p English H.264 AAC" }, { drm: "widevine" }, { behaviorHints: { bingeGroup: "different" } },
    { url: direct("alpha", 1).url }, { behaviorHints: { bingeGroup: "same", notWebReady: true } },
  ]) {
    const play = await watchFirstEpisode();
    streamReply = id => Response.json({ streams: [{ ...direct(id, 2), ...(id === "alpha" ? mismatch : {}) }] });
    wait("alpha", "charlie");
    try {
      let offer;
      const reading = play.onPreloadNextEpisode().then(value => { offer = value; });
      await tick();
      assert.equal(offer, undefined, "bravo alone is ineligible");
      await finish("alpha");
      assert.ok(!offer);
      await finish("charlie");
      await reading;
      assert.equal(offer, null);
      assert.equal(episodePlays.length, 1);
    } finally { await finish("alpha", "charlie"); }
    closeDetail();
  }
});

for (const [reason, resource, preload] of [
  ["movie-only", { name: "stream", types: ["movie"] }, false],
  ["different ID prefix", { name: "stream", types: ["series"], idPrefixes: ["tmdb:"] }, true],
]) {
  test("Next skips the wait for unrelated providers when the configured backup cannot serve this episode: " + reason, async () => {
    useBackups(1);
    const provider = { ...B, manifest: { ...B.manifest, resources: ["meta", resource] } };
    const play = await watchFirstEpisode([A, provider, C]);
    wait("charlie");
    try {
      let offer;
      if (preload) {
        void play.onPreloadNextEpisode().then(value => { offer = value; });
        await tick();
        assert.equal(offer?.url, direct("alpha", 2).url);
        assert.ok(offer.current());
      }
      play.onNextEpisode();
      await tick();
      assert.equal(episodePlays[1]?.fallbacks[0], direct("alpha", 2).url);
      if (offer) assert.equal(episodePlays[1].preloadedRow, offer.row);
    } finally { await finish("charlie"); }
    assert.equal(episodePlays.length, 2);
    assert.deepEqual(streamHosts(), ["alpha", "charlie"]);
  });
}

test("Next retains all installations in order when the watched backup finishes last and no primary serves the episode", async () => {
  show(); pick("stream"); backup(0); backup(2);
  const play = await watchFirstEpisode([A, withPrefix(B, "tmdb:"), C]);
  wait("alpha");
  try {
    play.onNextEpisode();
    await tick();
    assert.equal(episodePlays.length, 1, "the other installation cannot stand in for the watched one");
  } finally { await finish("alpha"); }
  assert.equal(episodePlays[1]?.fallbacks[0], direct("alpha", 2).url);
  assert.equal(episodePlays[1].onShowSources(), true);
  assert.deepEqual(host.querySelectorAll(".stream").map(row => row.dataset.base), [A.transportUrl, C.transportUrl]);
});

test("an inactive backup cannot revive a watched reply for a retired viewer", async () => {
  useBackups();
  const play = await watchFirstEpisode([A, withPrefix(B, "tmdb:"), C]);
  wait("alpha", "charlie");
  try {
    const offer = play.onPreloadNextEpisode();
    await tick();
    saved.set(selected, "two");
    await finish("alpha");
    closeDetail();
    await finish("charlie");
    assert.equal(await offer, null);
    assert.equal(episodePlays.length, 1);
    assert.deepEqual(streamHosts(), ["alpha", "charlie"]);
  } finally { await finish("alpha", "charlie"); }
});

test("preload still waits for the configured primary wave with backup providers", async () => {
  useBackups(1);
  const play = await watchFirstEpisode();
  wait("charlie");
  try {
    let offer;
    const reading = play.onPreloadNextEpisode().then(value => { offer = value; });
    await tick();
    assert.equal(offer, undefined);
    await finish("charlie");
    await reading;
    assert.ok(offer?.current());
    assert.deepEqual(streamHosts(), ["alpha", "charlie"]);
  } finally { await finish("charlie"); }
});

test("leaving Detail retires pending preload and a later reply with the same URL", async () => {
  const play = await watchFirstEpisode();
  wait("alpha", "charlie");
  const reading = play.onPreloadNextEpisode();
  await tick();
  closeDetail();
  await finish("alpha", "charlie");
  assert.equal(await reading, null);
  assert.equal(episodePlays.length, 1);
});

async function occupyReaders(t, count) {
  const { catalogPages } = await import("./addon.ts");
  const original = globalThis.fetch, gates = Array.from({ length: count }, () => Promise.withResolvers());
  let dispatched = 0;
  globalThis.fetch = async (url, init) => {
    if (new URL(url).pathname.includes("/catalog/")) await gates[dispatched++].promise;
    return original(url, init);
  };
  const reads = gates.map(() => catalogPages({ addon: A, def: A.manifest.catalogs[0] }).read(() => true));
  t.after(async () => {
    for (const gate of gates) gate.resolve();
    await Promise.all(reads);
    globalThis.fetch = original;
  });
  await tick();
  assert.equal(dispatched, Math.min(count, 4));
  return gates;
}

test("Next promotes its pending preparation ahead of a queued catalogue on the first free slot", async t => {
  const play = await watchFirstEpisode();
  const gates = await occupyReaders(t, 5);
  play.onPrepareNextEpisode();
  await tick();
  assert.deepEqual(streamHosts(), []);
  play.onNextEpisode();
  await tick();
  assert.deepEqual(streamHosts(), [], "keep the four-reader cap");
  gates[0].resolve();
  await tick();
  assert.equal(episodePlays[1]?.fallbacks[0], direct("alpha", 2).url);
  assert.equal(streamHosts().filter(name => name === "alpha").length, 1);
});

test("Next gives the watched installation the only free slot even when it is third in the list", async t => {
  globalThis.episodePlays = [];
  streamReply = (id, path) => Response.json({ streams: [direct(id, path.endsWith(":2.json") ? 2 : 1)] });
  await openDetail(host, base, "series", "tt123", null);
  await handleDetailClick(find('[data-action="open-episode"]'));
  await handleDetailClick(find('[data-action="toggle-sources"]'));
  await handleDetailClick(host.querySelectorAll(".stream").find(row => row.dataset.base === C.transportUrl));
  const [play] = episodePlays;
  assert.equal(play.fallbacks[0], direct("charlie", 1).url);
  play.continuity.measured(1920, 1080);
  requests.length = 0;
  await occupyReaders(t, 3);
  wait("alpha", "bravo");
  try {
    play.onNextEpisode();
    await tick();
    assert.equal(streamHosts()[0], "charlie");
    assert.equal(episodePlays[1]?.fallbacks[0], direct("charlie", 2).url);
  } finally { await finish("alpha", "bravo"); }
  assert.equal(streamHosts().filter(name => name === "charlie").length, 1);
});

test("Next gives the watched installation a slot even behind four slow providers", async () => {
  const last = make("Echo"), list = [...base, make("Delta"), last];
  allow(list);
  globalThis.episodePlays = [];
  streamReply = (id, path) => Response.json({ streams: [direct(id, path.endsWith(":2.json") ? 2 : 1)] });
  await openDetail(host, list, "series", "tt123", null);
  await handleDetailClick(find('[data-action="open-episode"]'));
  await handleDetailClick(find('[data-action="toggle-sources"]'));
  await handleDetailClick(host.querySelectorAll(".stream").find(row => row.dataset.base === last.transportUrl));
  const [play] = episodePlays;
  assert.equal(play.fallbacks[0], direct("echo", 1).url);
  play.continuity.measured(1920, 1080);
  requests.length = 0;
  const slow = ["alpha", "bravo", "charlie", "delta"];
  wait(...slow);
  try {
    play.onNextEpisode();
    await tick();
    assert.equal(episodePlays[1]?.fallbacks[0], direct("echo", 2).url);
  } finally { await finish(...slow); }
  assert.equal(streamHosts().filter(id => id === "echo").length, 1);
  assert.equal(episodePlays.length, 2);
});

test("joined empty Next sends each installation one ordinary read and one reload", async t => {
  const play = await watchFirstEpisode();
  const starts = [], prior = globalThis.fetch;
  globalThis.fetch = async (url, init) => {
    if (url.includes("/stream/") && url.endsWith(":2.json")) starts.push([new URL(url).hostname, init.cache]);
    return prior(url, init);
  };
  t.after(() => { globalThis.fetch = prior; });
  streamReply = () => Response.json({ streams: [] });
  wait("alpha", "bravo", "charlie");
  play.onPrepareNextEpisode();
  await tick();
  play.onNextEpisode();
  await finish("bravo", "alpha", "charlie");
  await tick();
  assert.deepEqual(starts, ["default", "reload"].flatMap(mode =>
    base.map(addon => [new URL(addon.transportUrl).hostname, mode])));
  assert.equal(episodePlays.length, 1);
  assert.match(host.innerHTML, /No playable source for the next episode/);
  assert.equal(document.activeElement, find('[data-action="refresh-sources"]'));
});

for (const when of ["cold", "pending", "ready"]) {
  test(when + " Next keeps earlier manual choices in saved order while another reply is outstanding", async t => {
    document.documentElement.classList.add("tv");
    t.after(() => document.documentElement.classList.remove("tv"));
    const play = await watchFirstEpisode();
    wait("alpha", "bravo", "charlie");
    try {
      if (when !== "cold") play.onPrepareNextEpisode();
      if (when === "ready") await finish("bravo", "alpha");
      assert.equal(episodePlays.length, 1);
      play.onNextEpisode();
      if (when !== "ready") await finish("bravo", "alpha");
      await tick();
      const next = episodePlays[1];
      assert.deepEqual(next?.fallbacks, [direct("alpha", 2).url]);
      assert.equal(next.onShowSources(), true);
      const rows = host.querySelectorAll(".stream");
      assert.deepEqual(rows.map(row => row.dataset.base), [A.transportUrl, B.transportUrl]);
      await handleDetailClick(rows[1]);
      assert.equal(episodePlays[2]?.fallbacks[0], direct("bravo", 2).url);
    } finally { await finish("charlie"); }
    assert.deepEqual(streamHosts(), ["alpha", "bravo", "charlie"]);
    assert.equal(episodePlays.length, 3, "the remaining reply cannot replace a deliberate selection");
  });
}

function slowListing(t) {
  const read = globalThis.fetch, held = Promise.withResolvers(), signals = [];
  let now = 0;
  t.mock.method(performance, "now", () => now);
  t.mock.timers.enable({ apis: ["setTimeout"] });
  globalThis.fetch = async (url, options) => {
    const { hostname, pathname } = new URL(url);
    if (pathname.includes("/stream/") && hostname === "alpha.invalid") {
      const { signal } = options;
      signals.push(signal);
      await Promise.race([held.promise, new Promise((_, reject) =>
        signal.addEventListener("abort", () => reject(signal.reason), { once: true }))]);
    }
    return read(url, options);
  };
  t.after(() => { held.resolve(); globalThis.fetch = read; });
  return { signals, release: held.resolve, async advance(ms) {
    await tick();
    now += ms;
    t.mock.timers.tick(ms);
    await tick();
  } };
}

for (const type of ["movie", "series"]) {
  test("Slow listing on a first Watch keeps its sole eligible provider for 32 seconds · " + type, async t => {
    const providers = type === "series" ? [A] : [A, { ...B, manifest: { ...B.manifest, resources: ["meta"] } }];
    allow(providers);
    globalThis.episodePlays = [];
    streamReply = id => Response.json({ streams: [direct(id, type === "series" ? 1 : undefined)] });
    const slow = slowListing(t);
    const opened = openDetail(host, providers, type, "tt123", null);
    if (type === "series") await opened;
    const lookup = type === "series" ? handleDetailClick(find('[data-action="open-episode"]')) : opened;
    await slow.advance(32_000);
    assert.equal(slow.signals.length, 2);
    assert.equal(slow.signals[0].aborted, false);
    slow.release();
    await lookup; await tick();
    await handleDetailClick(find('[data-action="play-best"]'));
    assert.deepEqual(episodePlays[0]?.fallbacks, [direct("alpha", type === "series" ? 1 : undefined).url]);
    assert.equal(slow.signals.length, 2);
  });
}

for (const reason of ["manual", "eof", "choose"]) {
  test("Slow listing prepared for Next shares one 50-second window · " + reason, async t => {
    const providers = reason === "manual" ? [A] : base;
    allow(providers);
    const play = await watchFirstEpisode(providers);
    const slow = slowListing(t);
    play.onPrepareNextEpisode();
    await slow.advance(5_000);
    assert.equal(slow.signals.length, 1);
    if (reason === "choose") play.upNext.choose();
    else play.onNextEpisode(reason === "eof" ? reason : undefined);
    await slow.advance(27_000);
    assert.equal(slow.signals[0].aborted, false);
    assert.equal(episodePlays.length, 1);
    slow.release();
    await tick(); await tick();
    if (reason === "choose") {
      assert.equal(episodePlays.length, 1);
      assert.deepEqual(host.querySelectorAll(".stream").map(row => row.dataset.base), base.map(addon => addon.transportUrl));
    } else assert.equal(episodePlays[1]?.fallbacks[0], direct("alpha", 2).url);
    assert.equal(slow.signals.length, 2);
  });
}

test("Slow listing on first Watch still yields to a configured backup after 12 seconds", async t => {
  useBackups(1);
  const slow = slowListing(t);
  const opened = openDetail(host, [A, B], "movie", "tt123", null);
  await slow.advance(12_000);
  assert.equal(slow.signals[0]?.aborted, true);
  assert.deepEqual(streamHosts(), ["bravo"]);
  await opened;
  assert.ok(find('[data-action="play-best"]'));
});

for (const reason of ["manual", "eof"]) {
  test("Slow listing stops after the only provider spends its full window · " + reason, async t => {
    allow([A]);
    const play = await watchFirstEpisode([A]);
    const slow = slowListing(t), misses = [];
    play.onEpisodeListMiss(again => { misses.push(again); return reason === "manual"; });
    play.onNextEpisode(reason === "eof" ? reason : undefined);
    await slow.advance(49_999);
    assert.equal(slow.signals[0].aborted, false);
    await slow.advance(1);
    assert.equal(slow.signals[0].aborted, true);
    assert.equal(slow.signals.length, 2);
    assert.equal(slow.signals[1].aborted, true);
    assert.deepEqual(misses, [undefined]);
    assert.equal(episodePlays.length, 1);
    if (reason === "eof") assert.ok(find('[data-action="refresh-sources"]'));
  });
}

test("Next waits for the watched provider at 32 seconds without extending unrelated providers", async t => {
  globalThis.episodePlays = [];
  streamReply = (id, path) => Response.json({ streams: [direct(id, path.endsWith(":2.json") ? 2 : 1)] });
  await openDetail(host, base, "series", "tt123", null);
  await handleDetailClick(find('[data-action="open-episode"]'));
  await handleDetailClick(find('[data-action="play-best"]'));
  const [play] = episodePlays;
  play.continuity.measured(1920, 1080);
  let now = 0;
  t.mock.method(performance, "now", () => now);
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const read = globalThis.fetch, signals = new Map();
  t.after(() => { globalThis.fetch = read; });
  globalThis.fetch = (url, options) => {
    signals.set(new URL(url).hostname.split(".")[0].toLowerCase(), options.signal);
    return read(url, options);
  };
  wait("alpha", "bravo", "charlie");
  try {
    play.onNextEpisode();
    await tick();
    now = 32_000;
    t.mock.timers.tick(now);
    assert.equal(signals.get("bravo").aborted, true);
    assert.equal(signals.get("charlie").aborted, true);
    assert.equal(signals.get("alpha").aborted, false);
    await finish("alpha");
    assert.equal(episodePlays[1]?.fallbacks[0], direct("alpha", 2).url);
  } finally { await finish("alpha", "bravo", "charlie"); }
});

test("when the watched provider finishes last, Next retains the complete list in saved order", async () => {
  globalThis.episodePlays = [];
  streamReply = (id, path) => Response.json({ streams: [direct(id, path.endsWith(":2.json") ? 2 : 1)] });
  await openDetail(host, base, "series", "tt123", null);
  await handleDetailClick(find('[data-action="open-episode"]'));
  await handleDetailClick(find('[data-action="play-best"]'));
  const [play] = episodePlays;
  play.continuity.measured(1920, 1080);
  wait("alpha");
  play.onNextEpisode();
  await tick();
  await finish("alpha");
  assert.equal(episodePlays[1]?.fallbacks[0], direct("alpha", 2).url);
  assert.equal(episodePlays[1].onShowSources(), true);
  assert.deepEqual(host.querySelectorAll(".stream").map(row => row.dataset.base), base.map(addon => addon.transportUrl));
});

for (const reason of ["different release", "lower picture", "protected", "changed picture", "viewer left"]) {
  test("a pending Next cannot start early (" + reason + ")", async () => {
    globalThis.episodePlays = [];
    streamReply = (id, path) => {
      const next = path.endsWith(":2.json");
      const row = direct(id, next ? 2 : 1);
      if (next && id === "alpha") {
        if (reason === "different release") row.behaviorHints.bingeGroup = "new-edition";
        if (reason === "lower picture") row.name = row.name.replace("1080p", "720p");
        if (reason === "protected") row.drm = true;
      }
      return Response.json({ streams: [row] });
    };
    await openDetail(host, base, "series", "tt123", null);
    await handleDetailClick(find('[data-action="open-episode"]'));
    await handleDetailClick(find('[data-action="play-best"]'));
    const [play] = episodePlays;
    play.continuity.measured(1920, 1080);
    wait("bravo", "charlie");
    try {
      play.onPrepareNextEpisode();
      await tick();
      if (reason === "changed picture") play.continuity.measured(3840, 2160);
      if (reason === "viewer left") saved.set(selected, "two");
      play.onNextEpisode();
      await tick();
      assert.equal(episodePlays.length, 1);
    } finally {
      closeDetail();
      await finish("bravo", "charlie");
    }
    assert.equal(episodePlays.length, 1);
  });
}

test("backup roles belong to the exact installation, viewer and stream task alone", async () => {
  const other = make("Alpha");other.transportUrl="https://second.invalid/private/manifest.json";
  const list=[A,other,B];allow(list);show(list);
  assert.equal(find("[data-backup]"),null);
  pick("stream");
  assert.equal(find('[data-needed="2"]').getAttribute("aria-pressed"),"true");
  assert.notEqual(find('[data-backup="0"]').getAttribute("aria-label"),find('[data-backup="1"]').getAttribute("aria-label"));
  backup(1);
  assert.equal(document.activeElement,find('[data-backup="1"]'));
  move(1);
  assert.equal(find('[data-backup="0"]').getAttribute("aria-pressed"),"true");
  click('[data-needed="3"]');
  assert.doesNotMatch(JSON.stringify(local()),/secret|alpha|invalid|private|manifest|owner/i);
  assert.doesNotMatch(store.exportBackup(),/addon-order/);
  const stale=find('[data-backup="1"]');
  const before=JSON.stringify(local());
  saved.set(selected,"two"); stale.click();
  assert.equal(JSON.stringify(local()),before);
  show(list);pick("stream");
  assert.equal(find('[data-backup="1"]').getAttribute("aria-pressed"),"false");
  saved.set(selected,"one");show(list);pick("stream");
  assert.equal(find('[data-needed="3"]').getAttribute("aria-pressed"),"true");
  backup(1);
  assert.ok(find('[data-backup="2"]').disabled,"leave at least one primary");
  click("[data-backup-reset]");
  assert.equal(find('[data-backup="0"]').getAttribute("aria-pressed"),"false");
  assert.equal(find('[data-needed="2"]').getAttribute("aria-pressed"),"true");
  assert.deepEqual(names(),["Alpha","Alpha","Bravo"]);
});

test("two distinct usable HD links defer the middle installation until a deliberate Show all", async () => {
  useBackups();
  await film();
  assert.deepEqual(streamHosts(),["alpha","charlie"]);
  assert.match(allBackups().textContent,/show all/i);
  allBackups().focus();
  await handleDetailClick(find('[data-action="toggle-sources"]'));
  assert.deepEqual(streamHosts(),["alpha","charlie"]);
  assert.equal(host.querySelectorAll(".stream").length,2);
  wait("bravo");const before=allBackups();
  const loading=handleDetailClick(before);
  await handleDetailClick(before);
  assert.deepEqual(streamHosts(),["alpha","charlie","bravo"]);
  const last=host.querySelectorAll(".stream").at(-1);
  last.focus();
  await finish("bravo");await loading;
  assert.deepEqual(host.querySelectorAll(".stream").map(row=>row.dataset.base),base.map(a=>a.transportUrl));
  assert.equal(document.activeElement.dataset.base,C.transportUrl);
  assert.equal(allBackups(),null);
  await handleDetailClick(before);
  assert.equal(streamHosts().length,3);
});

test("filtered, unknown, rejected, duplicate and contradictory primary choices still ask backups", async () => {
  const {updateSettings,getSettings}=await import("./settings.ts");
  const old=getSettings().hideWords;
  useBackups();
  const a = direct("alpha");
  try {
    updateSettings({hideWords:"avoid"});
    for (const bad of [null,{...a,name:"1080p English avoid"},{...a,name:"1080p English CAM"},{...a,name:"1080p English HEVC"},
      {...a,name:"480p English",behaviorHints:{}},{...a,name:"1080p 720p English"},{...a,name:"1080p EN",behaviorHints:{notWebReady:true}},
      {name:"Unknown",url:a.url},{...a,name:"1080p EN H.264 AAC"},{...a,externalUrl:a.url},{...a,infoHash:"a".repeat(40)},
      {...a,url:"https://"}, {...a,url:direct("charlie").url+"?auth=other#t=2"},
      {...a,behaviorHints:{filename:"Film.S01E01.mkv"}},{...a,behaviorHints:{filename:"Film.Sample.mp4"}}]) {
      requests.length=0;
      streamReply=id=>id==="alpha"&&!bad ? new Response("",{status:500}) : Response.json({streams:[id==="alpha"?bad:direct(id)]});
      await film();
      assert.deepEqual(streamHosts(),["alpha","charlie","bravo"],JSON.stringify(bad));
      assert.equal(allBackups(),null);
      closeDetail();
    }
  } finally {updateSettings({hideWords:old});}
});

test("a preference read failure falls back to all eligible providers, while a retired viewer never dispatches a second wave", async () => {
  useBackups();
  const [[key,raw]]=local();
  saved.set(key,"future");
  await film();assert.deepEqual(streamHosts(),["alpha","bravo","charlie"]);
  assert.equal(saved.get(key),"future");
  closeDetail();saved.set(key,raw);requests.length=0;
  streamReply=id=>Response.json({streams:id==="alpha"?[]:[direct(id)]});
  wait("charlie");await film();
  saved.set(selected,"two");
  await finish("charlie");await tick();
  assert.deepEqual(streamHosts(),["alpha","charlie"]);
  assert.equal(find('[data-action="play-best"]'),null);
});

test("Show all cannot issue a late request for a removed installation or publish results across viewers", async () => {
  useBackups(1);await film();
  allow([A,C]);await handleDetailClick(allBackups());
  assert.deepEqual(streamHosts(),["alpha","charlie"]);
  closeDetail();allow(base);requests.length=0;
  await film();wait("bravo");
  const loading=handleDetailClick(allBackups());
  saved.set(selected,"two");await finish("bravo");await loading;
  assert.equal(find(`[data-base="${B.transportUrl}"]`),null);
  assert.equal(find('[data-action="play-best"]'),null);
});

test("live titles and marked live episodes keep the original full fan-out", async () => {
  useBackups(1);
  customMeta={id:"tt123",type:"movie",name:"Live",isLive:true};
  await film();assert.deepEqual(streamHosts(),["alpha","bravo","charlie"]);
  closeDetail();requests.length=0;
  customMeta={id:"tt123",type:"series",name:"Live",videos:[{id:"tt123:1:1",season:1,episode:1,isLive:true}]};
  streamReply=id=>Response.json({streams:[direct(id,1)]});
  await openDetail(host,base,"series","tt123",null);
  assert.equal(streamHosts().length,0);
  await handleDetailClick(find('[data-action="open-episode"]'));
  assert.deepEqual(streamHosts(),["alpha","bravo","charlie"]);
});

for (const mode of ["matching","matching query","wrong query","wrong episode","provider change","no measurement","conflicting labels"]) {
  test("prepared Next respects the watched episode and backup threshold on "+mode, async () => {
    useBackups(1);
    globalThis.episodePlays=[];
    streamReply=(id,path)=>{
      const next = path.endsWith(":2.json");
      const row=direct(id,next?2:1);
      if (next && mode==="matching query") row.url+="?s=1&e=2&exp=9999999999";
      if (next && mode==="wrong query") row.url+="?season=1&episode=3";
      if (next && mode==="wrong episode") row.behaviorHints.filename="Series.S01E03.mp4";
      if (next && mode==="conflicting labels") row.title="Series.S01E03";
      if (next && mode==="provider change") row.behaviorHints.bingeGroup="other";
      return Response.json({streams:[row]});
    };
    await openDetail(host,base,"series","tt123",null);
    await handleDetailClick(find('[data-action="open-episode"]'));
    assert.deepEqual(streamHosts(),["alpha","charlie"]);
    await handleDetailClick(find('[data-action="play-best"]'));
    const [play]=episodePlays;
    if (mode!=="no measurement") play.continuity.measured(1920,1080);
    requests.length=0;
    play.onPrepareNextEpisode();await tick();await tick();
    const matches=mode==="matching" || mode==="matching query";
    const expected=matches?["alpha","charlie"]:["alpha","charlie","bravo"];
    assert.deepEqual(streamHosts(),expected);
    play.onNextEpisode();await tick();await tick();
    const relisted = ["provider change", "wrong episode", "wrong query", "conflicting labels"].includes(mode);
    assert.deepEqual(streamHosts(), relisted ? [...expected, ...expected] : expected);
    if (relisted) assert.equal(episodePlays.length, 1, "re-finding cannot relax the episode or release requirements");
    if (matches) {
      assert.equal(episodePlays[1]?.item.resumeId,"tt123:1:2");
      assert.ok(allBackups());
    }
  });
}

test("a failed manual wave retries only backups and keeps the displayed primary results", async () => {
  useBackups();
  let attempts=0;
  streamReply=id=>id==="bravo" && ++attempts===1 ? new Response("",{status:503}) : Response.json({streams:[direct(id)]});
  await film();
  await handleDetailClick(find('[data-action="toggle-sources"]'));
  await handleDetailClick(allBackups());
  assert.equal(host.querySelectorAll(".stream").length,2);
  assert.match(allBackups().textContent,/retry/i);
  await handleDetailClick(allBackups());
  assert.equal(host.querySelectorAll(".stream").length,3);
  assert.deepEqual(streamHosts(),["alpha","charlie","bravo","bravo"]);
});

test("losing a backup preference during the first wave cannot hide enabled results", async () => {
  useBackups();wait("charlie");
  await film();assert.deepEqual(streamHosts(),["alpha","charlie"]);
  saved.delete(local()[0][0]);
  await finish("charlie");await tick();
  assert.deepEqual(streamHosts(),["alpha","charlie","bravo"]);
  await handleDetailClick(find('[data-action="toggle-sources"]'));
  assert.equal(host.querySelectorAll(".stream").length,3);
});

test("a fresh stream listing bypasses cached replies without changing the provider URL", async t => {
  const { fetchStreams } = await import("./addon.ts");
  const original = globalThis.fetch;
  const reads = [];
  t.after(() => { globalThis.fetch = original; });
  globalThis.fetch = async (url, init) => {
    reads.push([url, init.cache]);
    return Response.json({ streams: [direct("alpha")] });
  };
  for (const refind of [false, true]) {
    await fetchStreams([base[0]], "movie", "tt123", { current: () => true, refind });
  }
  assert.equal(reads.length, 2);
  assert.equal(reads[0][0], reads[1][0]);
  assert.equal(reads[0][1] ?? "default", "default");
  assert.equal(reads[1][1], "reload");
});

test("real stream parsing rejects malformed shapes, retaining mixed direct and non-URL rows and extension fields", async () => {
  const {fetchStreams}=await import("./addon.ts");
  const rows=[direct("alpha"),{infoHash:"a".repeat(40),fileIdx:0,sources:["dht:a"]},{ytId:"video"},
    {externalUrl:"https://external.invalid/"},{extension:{other:42}}];
  rows[0].future={x:1};rows[0].behaviorHints.extra="kept";
  streamReply=id=>Response.json({streams:id==="bravo" ? "bad" : id==="charlie" ? {length:1} :
    [null,23,false,"",[],{url:33},{url:"https://bad.invalid",name:{}},{behaviorHints:{filename:12}},...rows]});
  const groups=await fetchStreams(base,"movie","tt123");
  assert.deepEqual(groups.map(g=>g.streams),[rows]);
  assert.deepEqual(streamHosts(),["alpha","bravo","charlie"]);
  requests.length=0;useBackups(1);
  streamReply=id=>Response.json({streams:id==="alpha" ? [null,[],{url:11}] : id==="charlie" ? "broken" : [direct(id)]});
  await film();
  assert.deepEqual(streamHosts(),["alpha","charlie","bravo"]);
  assert.ok(find('[data-action="play-best"]'));
});

for (const change of ["fresh", "expired", "new order", "replacement player"]) {
  test("a failed watched source requests only missing providers for a prepared Next when " + change, async () => {
    useBackups(1);globalThis.episodePlays=[];
    streamReply=(id,path)=>Response.json({streams:[direct(id,path.endsWith(":2.json")?2:1)]});
    await openDetail(host,base,"series","tt123",null);
    await handleDetailClick(find('[data-action="open-episode"]'));
    await handleDetailClick(find('[data-action="play-best"]'));
    const [play]=episodePlays;
    play.continuity.measured(1920,1080);
    requests.length=0;
    play.onPrepareNextEpisode();await tick();await tick();
    assert.deepEqual(streamHosts(),["alpha","charlie"]);
    play.onSourceOutcome(direct("alpha",1).url,{kind:"failed"});
    const now = Date.now;
    try {
      if (change === "expired") Date.now = () => now() + 31 * 60_000;
      if (change === "new order") {
        const { addonOrder } = await import("./addonOrder.ts");
        assert.ok(addonOrder(base,"stream").save([C,B,A]));
      }
      wait("bravo");
      play.onNextEpisode();await tick();
      const expected = change === "expired" ? ["alpha","charlie","alpha","charlie","bravo"] :
        change === "new order" ? ["alpha","charlie","charlie","alpha","bravo"] : ["alpha","charlie","bravo"];
      assert.deepEqual(streamHosts(), expected);
      if (change === "replacement player") episodePlays.push({});
      await finish("bravo");await tick();
      assert.deepEqual(streamHosts(),expected);
      assert.equal(episodePlays.length,change === "replacement player" ? 2 : 1);
      const displayed = host.querySelectorAll(".stream").map(row=>row.dataset.base);
      const order = change === "new order" ? [C,B,A] : base;
      assert.deepEqual(displayed,change === "replacement player" ? [] : order.map(addon=>addon.transportUrl));
    } finally { Date.now=now; }
  });
}

test("a replacement player or a closed episode retires prepared backup dispatch", async () => {
  useBackups(1);
  streamReply=(id,path)=>Response.json({streams:path.endsWith(":2.json")?[]:[direct(id,1)]});
  for (const stop of ["player","episode"]) {
    globalThis.episodePlays=[];pending=new Map();
    await openDetail(host,base,"series","tt123",null);
    await handleDetailClick(find('[data-action="open-episode"]'));
    await handleDetailClick(find('[data-action="play-best"]'));
    const [play]=episodePlays;
    requests.length=0;wait("charlie");
    play.onPrepareNextEpisode();await tick();
    if (stop==="player") episodePlays.push({});
    else await handleDetailClick(find('[data-action="close-episode"]'));
    await finish("charlie");await tick();
    assert.deepEqual(streamHosts(),["alpha","charlie"],stop);
    closeDetail();
  }
});

test("contradictory labels for one signed path, ambiguous ranges and mismatched episode folders keep backups available", async () => {
  useBackups(1);
  for (const filename of ["Series.S01E01 to 03.mp4","S01E02/Series.S01E01.mp4","Series.S01E03.mp4"]) {
    requests.length=0;
    const first=direct("alpha",1);
    const conflict={...first,url:first.url+"?token=other",behaviorHints:{filename}};
    streamReply=id=>Response.json({streams:id==="alpha" ?
      (filename==="Series.S01E03.mp4" ? [first,conflict] : [conflict]) : []});
    await openDetail(host,base,"series","tt123",null);
    await handleDetailClick(find('[data-action="open-episode"]'));
    assert.deepEqual(streamHosts(),["alpha","charlie","bravo"],filename);
    closeDetail();
  }
});

test("three links really means three distinct paths and respects the viewer's earlier provider order", async () => {
  useBackups(3);move(2);move(1);
  streamReply=id=>Response.json({streams:id==="alpha" ? [direct("a"),direct("b")] : [direct(id)]});
  await film();assert.deepEqual(streamHosts(),["charlie","alpha"]);
  await handleDetailClick(allBackups());
  await handleDetailClick(find('[data-action="toggle-sources"]'));
  assert.deepEqual(host.querySelectorAll(".stream").map(r=>r.dataset.base),[C,A,A,B].map(a=>a.transportUrl));
  closeDetail();requests.length=0;
  streamReply=id=>Response.json({streams:id==="alpha" ? [direct("a"),direct("a")] : [direct(id)]});
  await film();assert.deepEqual(streamHosts(),["charlie","alpha","bravo"]);
});

test("a different viewer observed while reading the optional roles cannot start a listing", async () => {
  useBackups();
  const [[key]]=local();
  const read=localStorage.getItem;
  try {
    localStorage.getItem=k=>{
      if (k===key) saved.set(selected,"two");
      return read(k);
    };
    await film();
    assert.deepEqual(streamHosts(),[]);
  } finally { localStorage.getItem=read; }
});

test("a series subtitle choice retires on an add-on removal or a return to the same viewer", async () => {
  for (const event of ["vortx:addons-changed", "vortx:profile-changed"]) {
    globalThis.episodePlays=[];
    await openDetail(host,base,"series","tt123",null);
    await handleDetailClick(find('[data-action="open-episode"]')); await tick();
    await handleDetailClick(find('[data-action="play-best"]')); await tick();
    const [play]=episodePlays;
    assert.equal(play.seriesSubtitleCurrent(),true);
    assert.equal(play.subtitleChoiceCurrent(),true);
    if (event==="vortx:addons-changed") allow([A,B]);
    else saved.set(selected,"two");
    window.dispatchEvent(new Event(event));
    allow(base);
    saved.set(selected,"one");
    window.dispatchEvent(new Event(event));
    assert.equal(play.seriesSubtitleCurrent(),false);
    assert.equal(play.subtitleChoiceCurrent(),false);
    closeDetail();
  }
});

test("a playing channel uses its admitted guide order and opens only adjacent detail routes", async t => {
  const { renderLive, loadLive, liveChannelLookup } = await import("../views/live.ts");
  const original = globalThis.fetch;
  const originalHash = location.hash;
  const timer = window.setTimeout;
  let commitNumber;
  window.setTimeout = (fn, ms) => { if (ms === 1500) commitNumber = fn; return 1; };
  t.after(() => { window.setTimeout = timer; });
  const detail = document.body.appendChild(document.createElement("section"));
  t.after(() => { globalThis.fetch = original; location.hash = originalHash; detail.remove(); });
  globalThis.fetch = async (url, init) => {
    if (String(url).includes("/meta/tv/centre") && location.hash === "#/live") {
      const start = Math.floor(Date.now() / 1000) * 1000;
      return guideReply(url, { id:"centre", type:"tv", videos:[
        { id:"news", title:"Headlines", released:new Date(start - 60000).toISOString() },
        { id:"weather", title:"Weather", released:new Date(start + 60000).toISOString() },
      ] });
    }
    if (String(url).includes("/meta/tv/next%2Fone")) {
      requests.push(["guide", "schedule"]);
      const start = Math.floor(Date.now() / 1000) * 1000;
      return guideReply(url, { id:"next/one", type:"tv", videos:[
        { id:"noon", title:"Noon bulletin", released:new Date(start - 60000).toISOString().replace(".000Z", ".0001Z") },
        { id:"next", title:"Forecast", released:new Date(start + 60000).toISOString() },
      ] });
    }
    if (!String(url).includes("/catalog/")) return original(url, init);
    return Response.json({ metas: [
      // Keep the guide in double-digit number mode using actual channels.
      ...Array.from({ length: 7 }, (_, i) => ({ type: "tv", id: "other-" + i, name: "Other " + i })),
      { type: "movie", id: "ignore", name: "Film" },
      { type: "tv", id: "first", name: "First" },
      { type: "tv", id: "centre", name: "Current" },
      { type: "tv", id: "centre", name: "Duplicate" },
      { type: "tv", id: "next/one", name: "Next <one>" },
    ] });
  };
  location.hash = "#/live";
  renderLive(host, base);
  await loadLive(base);
  click('[data-action="live-view"][data-view="guide"]');
  await tick(); await tick();
  document.body.dispatchEvent(keydown("1"));
  assert.ok(commitNumber);
  location.hash = "#/detail/tv/centre";
  commitNumber();
  assert.equal(location.hash, "#/detail/tv/centre", "a pending number cannot change a new route");
  assert.equal(liveChannelLookup("movie","ignore"), undefined);
  assert.equal(liveChannelLookup("tv","other"), undefined);
  location.hash = "#/detail/tv/next%2Fone";
  const rounded = liveChannelLookup("tv","next/one");
  assert.equal(rounded.programme(C.transportUrl, Date.now()), null, "a sub-millisecond date cannot become a whole second");
  location.hash = "#/detail/tv/centre";
  const lookup = liveChannelLookup("tv","centre");
  assert.equal(lookup(-1)?.label, "First");
  assert.equal(lookup(1)?.label, "Next <one> · Now Noon bulletin · Next Forecast");
  assert.equal(lookup.programme(C.transportUrl, Date.now())?.id, "news");
  assert.equal(lookup.programme(A.transportUrl, Date.now()), undefined, "another installation has no grant");
  streamReply = id => Response.json({streams:id === "charlie" ? [{name:"News", url:"https://media.invalid/news.m3u8"}] : []});
  customMeta = { type:"tv", id:"centre", name:"Current" };
  globalThis.episodePlays = [];
  await openDetail(detail,base,"tv","centre",null,lookup);
  await tick(); await tick();
  await handleDetailClick(detail.querySelector('[data-action="play-best"]'));
  const channel = episodePlays[0].liveChannel;
  const programme = episodePlays[0].liveProgramme;
  assert.equal(programme("https://media.invalid/news.m3u8", Date.now())?.id, "news");
  assert.equal(programme("https://media.invalid/other.m3u8", Date.now()), undefined, "alternate URL has no authority");
  const before = requests.slice();
  assert.equal(channel(1).label,"Next <one> · Now Noon bulletin · Next Forecast");
  assert.deepEqual(requests,before,"looking at a channel makes no requests");
  const clock = Date.now;
  try {
    Date.now = () => clock() + 16 * 60_000;
    assert.equal(channel(1).label, "Next <one>", "expired schedule is omitted");
    assert.equal(programme("https://media.invalid/news.m3u8", Date.now()), null, "stale guide is display only");
    channel(1).open();
  } finally { Date.now = clock; }
  const nextAddress = location.hash;
  assert.match(nextAddress, /^#\/detail\/tv\/next%2Fone\?station=station\.[a-f0-9]{64}$/);
  assert.equal(channel(-1), undefined, "the retired route cannot dispatch again");
  assert.equal(programme("https://media.invalid/news.m3u8", Date.now()), undefined);
  assert.equal(episodePlays.length, 1, "the viewer still chooses a source");
  assert.deepEqual(requests,before);
  const last = liveChannelLookup("tv","next/one");
  assert.equal(last(1),undefined,"no wrap");
  assert.equal(last(-1)?.label,"Current · Now Headlines · Next Weather");
  const pending = last(-1);
  window.dispatchEvent(new Event("vortx:profile-changed"));
  pending.open();
  assert.equal(location.hash, nextAddress);
  assert.equal(last(-1), undefined, "even a profile round trip retires the grant");
  location.hash = "#/live";
  renderLive(host, base);
  await loadLive(base);
  click('[data-action="live-view"][data-view="channels"]');
  location.hash = "#/detail/tv/next%2Fone";
  const fresh = liveChannelLookup("tv","next/one");
  assert.equal(fresh(-1)?.label,"Current");
  allow([A, B]);
  assert.equal(fresh(-1), undefined, "uninstalling a provider immediately retires the line-up");
});

test("Search tracks progress per source and only retries the failed offset", async () => {
  arrange();
  renderSearchShell(host, "sample");
  const fetch = globalThis.fetch;
  const calls = [];
  const pages = {
    alpha: [["a", "b"], null, ["a", "c"], ["c", "a"]],
    bravo: [["a"], ["a"]],
    charlie: [[]],
  };
  globalThis.fetch = async url => {
    const key = new URL(url).hostname.split(".")[0];
    calls.push([key, new URL(url).pathname.split("/").pop()]);
    const page = pages[key].shift();
    return page ? Response.json({ metas: page.map(id => ({ id, type: "movie", name: id })) }) : new Response("", { status: 503 });
  };
  try {
    await loadSearch(base, "sample", false);
    await loadMoreSearch();
    assert.match(find("#search-more-wrap").textContent, /Retry/);
    await loadMoreSearch(true);
    await loadMoreSearch();
    await loadMoreSearch();
    assert.equal(find("#search-grid").querySelectorAll("a").length, 3);
    assert.equal(find("#search-more-wrap").textContent, "");
    assert.deepEqual(calls.filter(r => r[0] === "alpha").map(r => r[1]),
      ["search=sample.json", "search=sample&skip=2.json", "search=sample&skip=2.json", "search=sample&skip=4.json"]);
    assert.equal(calls.length, 7);
  } finally { globalThis.fetch = fetch; }
});

test("a persistently failing source cannot strand a healthy Search cursor", async () => {
  arrange();
  renderSearchShell(host, "sample");
  const fetch = globalThis.fetch;
  const calls = [];
  globalThis.fetch = async url => {
    const key = new URL(url).hostname.split(".")[0];
    calls.push([key, new URL(url).pathname.split("/").pop()]);
    if (key === "bravo") return new Response("", { status: 503 });
    const id = new URL(url).pathname.includes("skip=1") ? "second" : "first";
    return Response.json({ metas: key === "alpha" ? [{ id, type: "movie", name: id }] : [] });
  };
  try {
    await loadSearch(base, "sample", false);
    const actions = find("#search-more-wrap");
    assert.match(actions.textContent, /Retry/);
    assert.match(actions.textContent, /Load more/);
    const retry = actions.querySelector('[data-action="search-retry"]');
    retry.focus();
    await loadMoreSearch(true, retry);
    assert.equal(document.activeElement, actions.querySelector('[data-action="search-retry"]'));
    assert.deepEqual(calls.slice(3), [["bravo", "search=sample.json"]]);
    await loadMoreSearch(false, actions.querySelector('[data-action="search-more"]'));
    assert.equal(find("#search-grid").querySelectorAll("a").length, 2);
    assert.deepEqual(calls.slice(4), [["alpha", "search=sample&skip=1.json"]]);
    await loadMoreSearch(true, retry);
    assert.equal(calls.length, 5, "a retired retry control cannot send another request");
    assert.match(actions.textContent, /Retry/);
  } finally { globalThis.fetch = fetch; }
});

test("required-only Search admits only satisfiable catalogues and keeps declared paging", async () => {
  const { readFileSync } = await import("node:fs");
  const { catalogPages, searchableRefs } = await import("./addon.ts");
  const cases = JSON.parse(readFileSync(new URL("../../../tests/fixtures/catalog-required-search.json", import.meta.url), "utf8"));
  const addon = make("Alpha");
  for (const def of cases.catalogs) {
    addon.manifest.catalogs = [def];
    const [ref] = searchableRefs([addon], ["movie"], "bird");
    assert.equal(!!ref, cases.search.includes(def.id), def.id);
    if (!ref) continue;
    const cursor = catalogPages(ref, "bird");
    requests.length = 0;
    await cursor.read(() => true);
    assert.equal(cursor.done, !cases.pageable.includes(def.id));
    await cursor.read(() => true);
    const basePath = "/secret-Alpha/catalog/movie/" + def.id + "/search=bird";
    assert.deepEqual(requests.map(([, path]) => path), cases.pageable.includes(def.id)
      ? [basePath + ".json", basePath + "&skip=2.json"] : [basePath + ".json"]);
  }
});

test("required-only Search picks a provider by option value and never moves its continuation", async () => {
  const primary = make("Alpha"), fallback = make("Bravo");
  primary.manifest.catalogs[0].extra = [{ name: "search", options: ["owl"] }];
  fallback.manifest.catalogs[0].extra = [{ name: "skip", options: ["2"] }];
  const addons = [primary, fallback];
  allow(addons);
  renderSearchShell(host, "bird");
  await updateSearchSuggestions(addons, "bird");
  await loadSearch(addons, "bird", false);
  await loadMoreSearch();
  await loadMoreSearch();
  const first = ["bravo", "/secret-Bravo/catalog/movie/Bravo/search=bird.json"];
  assert.deepEqual(requests, [first, first, ["bravo", "/secret-Bravo/catalog/movie/Bravo/search=bird&skip=2.json"]]);
  assert.doesNotMatch(find("#search-more-wrap").textContent, /Load more/);
  await loadSearch(addons, "owl", false);
  assert.deepEqual(requests.at(-1), ["alpha", "/secret-Alpha/catalog/movie/Alpha/search=owl.json"]);
});

test("a query outside the installed catalogue options offers a different search", async () => {
  const provider = make("Alpha");
  provider.manifest.catalogs[0].extra = [{ name: "search", options: ["owl"] }];
  allow([provider]);
  renderSearchShell(host, "bird");
  await loadSearch([provider], "bird", false);
  assert.match(find("#search-grid").textContent, /try a different search/i);
  await loadSearch([], "bird", false);
  assert.match(find("#search-grid").textContent, /add one on the add-ons page/i);
  assert.deepEqual(requests, []);
});

test("required-only Search direct reads reject absent and disallowed values", async () => {
  const { catalogPages, fetchSearchPage } = await import("./addon.ts");
  const addon = make("Alpha");
  const ref = { addon, def: { id: "legacy", type: "movie", extraRequired: ["search"] } };
  assert.deepEqual(await fetchSearchPage(ref, "bird", 2), []);
  ref.def.extra = [{ name: "search", options: ["bird"] }, { name: "skip", options: ["2"] }];
  assert.deepEqual(await fetchSearchPage(ref, "owl"), []);
  assert.deepEqual(await fetchSearchPage(ref, "bird", 3), []);
  assert.equal(await catalogPages(ref, "owl").read(() => true), null);
  assert.deepEqual(requests, []);
  await fetchSearchPage(ref, "bird", 2);
  assert.deepEqual(requests, [["alpha", "/secret-Alpha/catalog/movie/legacy/search=bird&skip=2.json"]]);
});

test("required-only movie Search remains visible beside a browsable series feed", async () => {
  const movie = make("Alpha"), series = make("Bravo", "series");
  movie.manifest.catalogs[0] = { id: "required", type: "movie", extraRequired: ["search"] };
  delete series.manifest.catalogs[0].extraSupported;
  const addons = [movie, series];
  allow(addons);
  show(addons);
  assert.deepEqual(names(), ["Bravo"]);
  pick("search");
  assert.deepEqual(names(), ["Alpha"]);
  renderSearchShell(host, "bird");
  requests.length = 0;
  await loadSearch(addons, "  ", false);
  assert.deepEqual(requests, []);
  await loadSearch(addons, "bird", false);
  assert.deepEqual(requests, [["alpha", "/secret-Alpha/catalog/movie/required/search=bird.json"]]);
  assert.equal(find("#search-grid").querySelectorAll("a").length, 2);
  assert.doesNotMatch(find("#search-more-wrap").textContent, /Load more/);
});

test("Search will not issue a partial request to a catalogue that also requires genre", async () => {
  const { searchableRefs } = await import("./addon.ts");
  const primary = make("required");
  const fallback = make("eligible");
  const catalogue = primary.manifest.catalogs[0];
  catalogue.extraRequired = ["search", "genre"];
  assert.deepEqual(searchableRefs([primary, fallback], ["movie"]).map(ref => ref.addon), [fallback]);
  delete catalogue.extraRequired;
  catalogue.extra = [{ name: "genre", isRequired: true }];
  assert.deepEqual(searchableRefs([primary, fallback], ["movie"]).map(ref => ref.addon), [fallback]);
});

test("an explicit empty genre list blocks reads and retires held recommendations", async () => {
  const { fetchSimilar, fetchTopPicks } = await import("./addon.ts");
  const provider = make("Alpha");
  const extra = { name: "genre", options: [] };
  provider.manifest.catalogs[0].extra = [extra];
  provider.manifest.catalogs[0].extraSupported = ["genre"];
  const meta = { id: "tt123", type: "movie", name: "Film", genres: ["Drama"] };
  const read = () => fetchSimilar(meta, [provider], {
    signal: new AbortController().signal, current: () => true, owner: url => url === provider.transportUrl,
  });
  assert.deepEqual(await read(), []);
  assert.equal(requests.length, 0, "a legacy name does not override empty options");
  await fetchTopPicks([provider], [meta], new Set(), () => true, () => {}, {
    signal: new AbortController().signal, current: () => true, owner: url => url === provider.transportUrl,
  });
  assert.equal(requests.length, 0, "an ineligible seed must not start a metadata request");

  extra.options = ["Drama"];
  wait("alpha");
  const held = read();
  try {
    await tick();
    assert.equal(requests.length, 1);
    extra.options = [];
  } finally { await finish("alpha"); }
  assert.deepEqual(await held, [], "options were withdrawn while the response was pending");
  delete extra.options;
  assert.equal((await read()).length, 2, "an omitted option list still accepts the genre");
});

test("Detail recommendations require the installed genre catalogue, and retire with its grant", async () => {
  const authorised = make("Alpha");
  authorised.manifest.catalogs[0].extra = [{ name: "genre", options: ["Drama"] }];
  customMeta = { id: "tt123", type: "movie", name: "Film", genres: ["Drama"] };
  await openDetail(host, base, "movie", "tt123", null);
  await tick();
  assert.ok(!requests.some(([,path]) => path.includes("genre=")), "no undeclared catalogue fallback");
  await openDetail(host, [authorised,B,C], "movie", "tt123", null);
  await tick();
  assert.deepEqual(requests.filter(([,path]) => path.includes("genre=")), [
    ["alpha", "/secret-Alpha/catalog/movie/Alpha/genre=Drama.json"],
  ]);
  assert.ok(find("#rail-more"));
  window.dispatchEvent(new Event("vortx:addons-changed"));
  assert.equal(find("#rail-more"), null, "even a same-address replacement invalidates old recommendations");
});

test("Detail never publishes genre results held across a profile switch", async () => {
  const genre = make("Bravo");
  genre.manifest.catalogs[0].extraRequired = ["genre"];
  genre.manifest.catalogs[0].extraSupported = ["genre"];
  customMeta = { id: "tt123", type: "movie", name: "Film", genres: ["Drama"] };
  wait("bravo");
  try {
    await openDetail(host, [A,genre,C], "movie", "tt123", null);
    assert.ok(requests.some(([id,path]) => id === "bravo" && path.includes("genre=")));
    saved.set(selected, "two");
    await finish("bravo");
    assert.equal(find("#rail-more"), null);
  } finally { await finish("bravo"); }
});

test("an all-invalid catalogue page is retryable at the same offset, empty and repeated pages finish", async t => {
  const { catalogPages } = await import("./addon.ts");
  const cursor = catalogPages({ addon: A, def: A.manifest.catalogs[0] });
  const card = id => ({ id, type: "movie", name: id });
  const pages = [[card("one"), null], [null, { id: "two" }, card(" "), { ...card("two"), type: 4 }],
    [card("two"), card("one")], [card("one")], []];
  const calls = [];
  const fetch = globalThis.fetch;
  t.after(() => { globalThis.fetch = fetch; });
  globalThis.fetch = async url => {
    calls.push(new URL(url).pathname.split("/").pop());
    return Response.json({ metas: pages.shift() });
  };
  const read = async () => (await cursor.read(() => true)).map(row => row.id);
  assert.deepEqual(await read(), ["one"]);
  assert.deepEqual(await read(), []);
  assert.equal(cursor.failed, true);
  assert.equal(cursor.done, false);
  assert.match(cursor.issue, /invalid/i);
  assert.deepEqual(await read(), ["two"]);
  assert.equal(cursor.failed, false);
  assert.deepEqual(await read(), []);
  assert.equal(cursor.done, true);
  assert.deepEqual(calls, ["Alpha.json", "skip=2.json", "skip=2.json", "skip=4.json"]);
  const empty = catalogPages({ addon: A, def: A.manifest.catalogs[0] });
  assert.deepEqual(await empty.read(() => true), []);
  assert.equal(empty.done, true);
  assert.equal(empty.failed, false);
});

test("bounded provider reads reject declared and streamed overflow, partial success, bad JSON and timed out bodies", async t => {
  const { catalogPages } = await import("./addon.ts");
  const limit = 8 * 1024 * 1024;
  const fetch = globalThis.fetch;
  t.after(() => { globalThis.fetch = fetch; });
  const json = JSON.stringify({ metas: [{ id: "one", type: "movie", name: "One" }] });
  let cancels = 0;
  const large = declared => new Response(new ReadableStream({
    start(stream) {
      stream.enqueue(new TextEncoder().encode(json));
      if (!declared) stream.enqueue(new Uint8Array(limit).fill(32));
    },
    cancel() { cancels++; },
  }), { headers: { "content-length": String(declared ? limit + 1 : json.length) } });
  for (const [make, reason] of [
    [() => Response.json(JSON.parse(json), { headers: { "content-length": String(limit + 1) } }), /too large/i],
    [() => large(true), /too large/i], [() => large(false), /too large/i],
    [() => new Response(json, { status: 206 }), /partial|incomplete/i],
    [() => new Response("{"), /invalid/i],
    [() => new Response("", { status: 429 }), /429/],
    [() => { throw new DOMException("private URL", "AbortError"); }, /timed out/i],
  ]) {
    const cursor = catalogPages({ addon: A, def: A.manifest.catalogs[0] });
    globalThis.fetch = async () => make();
    assert.deepEqual(await cursor.read(() => true), []);
    assert.match(cursor.issue, reason);
    assert.equal(cursor.done, false);
    assert.doesNotMatch(cursor.issue, /invalid\/|secret|private URL/);
  }
  assert.equal(cancels, 2);
  globalThis.fetch = async () => new Response(json.padEnd(limit));
  const cursor = catalogPages({ addon: A, def: A.manifest.catalogs[0] });
  assert.equal((await cursor.read(() => true)).length, 1);
});

test("catalogue and stream readers share four slots and a retired queued owner starts no request", async t => {
  const { catalogPages, fetchStreams } = await import("./addon.ts");
  const fetch = globalThis.fetch;
  t.after(() => { globalThis.fetch = fetch; });
  const gate = Promise.withResolvers();
  let started = 0, current = true;
  globalThis.fetch = async () => {
    started++;
    await gate.promise;
    return Response.json({ streams: [direct("one")], metas: [] });
  };
  const inFlight = fetchStreams([...base, make("Delta")], "movie", "tt123");
  const queued = catalogPages({ addon: A, def: A.manifest.catalogs[0] }).read(() => current);
  const atStart = started;
  current = false;
  gate.resolve();
  assert.equal((await inFlight).length, 4);
  assert.equal(await queued, null);
  assert.equal(atStart, 4);
  assert.equal(started, 4);
});

const retrySource = index => find(`[data-action="retry-provider"][data-provider="${index}"]`);

test("leaving Home releases four blocked rails for Detail and retires the queued rail", async t => {
  const list = [...base, make("Delta"), make("Echo")];
  allow(list);
  const original = globalThis.fetch, gate = Promise.withResolvers(), signals = [];
  t.after(() => { globalThis.fetch = original; });
  globalThis.fetch = async (url, init) => {
    if (new URL(url).pathname.includes("/catalog/")) {
      const { signal } = init;
      signals.push(signal);
      await Promise.race([gate.promise, new Promise((_, reject) => {
        signal.addEventListener("abort", () => reject(signal.reason), { once: true });
      })]);
    }
    return original(url, init);
  };
  const board = loadBoard(list, renderBoardShell(host, list));
  try {
    assert.equal(signals.length, 4);
    disposeFeatured();
    await film();
    assert.ok(find('[data-action="play-best"]'), "Watch is available before any old Home reply");
    assert.ok(signals.every(signal => signal.aborted));
    assert.deepEqual(streamHosts(), ["alpha", "bravo", "charlie"]);
  } finally {
    gate.resolve();
    await board;
    await tick();
  }
  assert.equal(signals.length, 4);
  assert.ok(find('[data-action="play-best"]'));
});

test("replacing Home cancels its stalled body without cancelling another reader of the same catalogue", async t => {
  const { catalogPages } = await import("./addon.ts");
  const original = globalThis.fetch, gate = Promise.withResolvers(), signals = [];
  t.after(() => { disposeFeatured(); globalThis.fetch = original; });
  let body, cancelled = false;
  globalThis.fetch = async (url, init) => {
    if (new URL(url).pathname.includes("/catalog/")) {
      signals.push(init.signal);
      if (signals.length === 1) return new Response(new ReadableStream({
        start(controller) { body = controller; },
        cancel() { cancelled = true; },
      }));
      if (signals.length === 2) await gate.promise;
    }
    return original(url, init);
  };
  const first = loadBoard([A], renderBoardShell(host, [A]));
  const other = catalogPages({ addon: A, def: A.manifest.catalogs[0] }).read(() => true);
  try {
    await tick();
    await loadBoard([A], renderBoardShell(host, [A]));
    assert.equal(cancelled, true);
    assert.deepEqual(signals.map(signal => signal.aborted), [true, false, false]);
  } finally {
    if (!cancelled) body.close();
    gate.resolve();
    await first;
  }
  assert.equal((await other).length, 2);
  assert.match(find("#rail-body-0").innerHTML, /alpha/);
});

test("an aborted catalogue read leaves the same page available for retry", async () => {
  const { catalogPages } = await import("./addon.ts");
  const cursor = catalogPages({ addon: A, def: A.manifest.catalogs[0] });
  const controller = new AbortController();
  const read = cursor.read(() => true, controller.signal);
  controller.abort();
  assert.equal(await read, null);
  assert.equal(cursor.failed, false);
  assert.equal((await cursor.read(() => true)).length, 2);
  assert.equal(requests.length, 2);
  assert.deepEqual(requests[1], requests[0]);
});

test("a foreground listing takes the next free reader ahead of a waiting catalogue without increasing the cap", async t => {
  const { catalogPages } = await import("./addon.ts");
  const original = globalThis.fetch;
  t.after(() => { globalThis.fetch = original; });
  const events = [], gates = Array.from({ length: 5 }, () => Promise.withResolvers());
  let i = 0;
  globalThis.fetch = async (url, init) => {
    const kind = new URL(url).pathname.match(/\/(catalog|stream)\//)?.[1];
    if (kind) events.push(kind);
    if (kind === "catalog") await gates[i++].promise;
    return original(url, init);
  };
  const reads = gates.map(() => catalogPages({ addon: A, def: A.manifest.catalogs[0] }).read(() => true));
  try {
    await film();
    assert.deepEqual(events, Array(4).fill("catalog"));
    gates[0].resolve();
    await tick();
    assert.equal(events[4], "stream");
    assert.ok(find('[data-action="play-best"]'));
  } finally {
    for (const gate of gates) gate.resolve();
    await Promise.all(reads);
  }
});

test("Detail distinguishes a failed provider from no results and retries only that installation", async t => {
  const original = globalThis.fetch, reads = [];
  t.after(() => { globalThis.fetch = original; });
  globalThis.fetch = (url, init) => {
    if (String(url).includes("/stream/")) reads.push(init?.cache);
    return original(url, init);
  };
  globalThis.episodePlays = [];
  streamReply = id => id === "alpha" ? new Response("", { status: 503 }) :
    Response.json({ streams: id === "bravo" ? [] : [direct(id)] });
  await film();
  assert.match(retrySource(0)?.textContent ?? "", /Alpha.*503.*Retry/i);
  assert.match(retrySource(1)?.textContent ?? "", /Bravo.*No sources.*Retry/i);
  assert.equal(retrySource(2), null);
  assert.doesNotMatch(retrySource(0).outerHTML ?? "", /secret-|https?:/);
  await handleDetailClick(find('[data-action="toggle-sources"]'));
  const prior = find('[data-action="play-stream"]');
  assert.equal(prior.dataset.base, C.transportUrl);
  streamReply = id => Response.json({ streams: [direct(id)] });
  wait("alpha");
  const stale = retrySource(0);
  const check = handleDetailClick(stale);
  await handleDetailClick(stale);
  prior.focus();
  const prototype = Object.getPrototypeOf(prior);
  const scroll = prototype.scrollIntoView;
  let visible;
  prototype.scrollIntoView = function () { visible = this; };
  try {
    await finish("alpha");
    await check;
  } finally { prototype.scrollIntoView = scroll; }
  assert.deepEqual(streamHosts(), ["alpha", "bravo", "charlie", "alpha"]);
  assert.equal(document.activeElement.dataset.base, C.transportUrl);
  assert.ok(visible === document.activeElement);
  assert.ok(host.contains(document.activeElement));
  assert.equal(host.querySelectorAll(".stream").length, 2);
  assert.equal(retrySource(0), null);
  assert.ok(retrySource(1));
  await handleDetailClick(stale);
  assert.equal(streamHosts().length, 4);
  assert.deepEqual(reads, ["default", "default", "default", "reload"]);
});

test("a retry cannot outlive its profile or dispatch for a removed installation", async () => {
  globalThis.episodePlays = [];
  streamReply = id => Response.json({ streams: id === "alpha" ? [null] : [direct(id)] });
  await film();
  assert.match(retrySource(0)?.textContent ?? "", /invalid/i);
  const old = retrySource(0);
  allow([B, C]);
  await handleDetailClick(old);
  assert.equal(streamHosts().length, 3);
  closeDetail();
  allow(base);
  await film();
  wait("alpha");
  streamReply = id => Response.json({ streams: [direct(id)] });
  const check = handleDetailClick(retrySource(0));
  saved.set(selected, "two");
  await finish("alpha");
  await check;
  assert.equal(streamHosts().length, 7);
  assert.equal(find(`[data-base="${A.transportUrl}"]`), null);
  assert.equal(retrySource(0), null);
});

test("an individual retry survives a later manual backup wave without re-reading the recovered primary", async () => {
  globalThis.episodePlays = [];
  useBackups(1);
  streamReply = id => id === "alpha" ? new Response("", { status: 502 }) : Response.json({ streams: [direct(id)] });
  await film();
  assert.ok(retrySource(0));
  assert.ok(allBackups());
  streamReply = id => Response.json({ streams: [direct(id)] });
  await handleDetailClick(retrySource(0));
  await handleDetailClick(allBackups());
  await handleDetailClick(find('[data-action="toggle-sources"]'));
  assert.deepEqual(streamHosts(), ["alpha", "charlie", "alpha", "bravo"]);
  assert.equal(host.querySelectorAll(".stream").length, 3);
  assert.equal(retrySource(0), null);
});

test("Search retries one unavailable catalogue and keeps the focus on the other selection", async t => {
  renderSearchShell(host, "sample");
  const fetch = globalThis.fetch;
  const calls = [];
  t.after(() => { globalThis.fetch = fetch; });
  globalThis.fetch = async url => {
    const id = new URL(url).hostname.split(".")[0];
    calls.push(id);
    return id === "alpha" || calls.length > 3 ? Response.json({ metas: [{ id, type: "movie", name: id }] }) :
      new Response("", { status: 503 });
  };
  await loadSearch(base, "sample", false);
  const buttons = () => host.querySelectorAll('[data-action="search-retry"]');
  assert.equal(buttons().length, 2);
  assert.match(buttons()[0].textContent, /Bravo.*503/i);
  const [first, second] = buttons();
  second.focus();
  await loadMoreSearch(true, first);
  assert.deepEqual(calls, ["alpha", "bravo", "charlie", "bravo"]);
  assert.equal(find("#search-grid").querySelectorAll("a").length, 2);
  assert.equal(document.activeElement, buttons()[0]);
  assert.match(buttons()[0].textContent, /Charlie/i);
});

test("a queued Live catalogue cannot start under a replacement profile", async () => {
  const { renderLive, loadLive } = await import("../views/live.ts");
  const list = ["Alpha", "Bravo", "Charlie", "Delta", "Echo"].map(name => make(name, "tv"));
  allow(list);
  renderLive(host, list);
  wait("alpha", "bravo", "charlie", "delta");
  const done = loadLive(list);
  assert.equal(requests.length, 4);
  saved.set(selected, "two");
  await finish("alpha", "bravo", "charlie", "delta");
  await done;
  assert.equal(requests.length, 4);
  assert.equal(find('[data-action="live-open"]'), null);
});

test("a pending backup wave keeps focus on the same failed provider when ordinals move", async () => {
  globalThis.episodePlays = [];
  useBackups(1);
  streamReply = id => id === "alpha" ? Response.json({ streams: [direct(id)] }) : new Response("", { status: 503 });
  await film();
  const retry = () => host.querySelectorAll('[data-action="retry-provider"]').find(button => /Charlie/.test(button.textContent));
  wait("bravo");
  const check = handleDetailClick(allBackups());
  retry().focus();
  await finish("bravo");
  await check;
  assert.ok(host.contains(document.activeElement));
  assert.match(document.activeElement.textContent, /Charlie/);
  streamReply = id => Response.json({ streams: [direct(id)] });
  await handleDetailClick(document.activeElement);
  assert.deepEqual(streamHosts(), ["alpha", "charlie", "bravo", "charlie"]);
  assert.equal(retry(), undefined);
  assert.ok(retrySource(1));
});

test("a listing redraw retains retry ownership, and a closed episode rejects its late result", async () => {
  globalThis.episodePlays = [];
  streamReply = id => id === "alpha" ? new Response("", { status: 503 }) : Response.json({ streams: [direct(id, 1)] });
  await openDetail(host, base, "series", "tt123", null);
  await handleDetailClick(find('[data-action="open-episode"]'));
  wait("alpha");
  const check = handleDetailClick(retrySource(0));
  await handleDetailClick(find('[data-action="toggle-sources"]'));
  assert.match(retrySource(0).textContent, /Checking Alpha/);
  await handleDetailClick(retrySource(0));
  assert.equal(streamHosts().length, 4);
  await handleDetailClick(find('[data-action="close-episode"]'));
  await finish("alpha");
  await check;
  assert.equal(retrySource(0), null);
  assert.equal(find('[data-action="play-stream"]'), null);
});

test("per-installation retry is limited to its original grant and keeps raw error details out of the DOM", async () => {
  globalThis.episodePlays = [];
  const duplicate = { ...B, manifest: { ...B.manifest, name: "Alpha" } };
  streamReply = id => {
    if (id === "charlie") return Response.json({ streams: [direct(id)] });
    throw new Error("private transport " + A.transportUrl);
  };
  await openDetail(host, [A, A, duplicate, C], "movie", "tt123", null);
  await tick();
  const failures = find("[data-provider-issues]");
  assert.ok(failures);
  assert.equal(failures.querySelectorAll("button").length, 2);
  assert.doesNotMatch(failures.innerHTML, /secret-|private transport|https?:/i);
  const [first, second] = failures.querySelectorAll("button");
  assert.notEqual(first.textContent, second.textContent);
  assert.deepEqual(streamHosts(), ["alpha", "bravo", "charlie"]);
  await handleDetailClick(second);
  assert.deepEqual(streamHosts(), ["alpha", "bravo", "charlie", "bravo"]);
});

test("an expired queue slot does not dispatch or consume a second budget", async t => {
  const { catalogPages, fetchStreams } = await import("./addon.ts");
  const fetch = globalThis.fetch;
  t.after(() => { globalThis.fetch = fetch; });
  t.mock.timers.enable({ apis: ["setTimeout"] });
  let calls = 0;
  globalThis.fetch = async (_, { signal }) => {
    calls++;
    return new Response(new ReadableStream({ start(controller) {
      signal.addEventListener("abort", () => controller.error(signal.reason), { once: true });
    } }));
  };
  const active = fetchStreams([...base, make("Delta"), make("Echo")], "movie", "tt123", { current: () => true });
  const cursor = catalogPages({ addon: A, def: A.manifest.catalogs[0] });
  const queued = cursor.read(() => true);
  await tick();
  t.mock.timers.tick(12000);
  const groups = await active;
  assert.deepEqual(groups.slice(0, 4).map(g => g.issue), Array(4).fill("Request timed out"));
  assert.equal(groups[4].issue, "VortX was busy. Try again to send this request.");
  assert.deepEqual(await queued, []);
  assert.equal(cursor.issue, groups[4].issue);
  assert.equal(calls, 4);
  globalThis.fetch = fetch;
  assert.equal((await cursor.read(() => true)).length, 2);
  assert.equal(cursor.failed, false);
});

test("Home and Discover recover malformed pages without hiding the rail or advancing the skip", async t => {
  const fetch = globalThis.fetch;
  t.after(() => { globalThis.fetch = fetch; });
  const calls = [];
  globalThis.fetch = async url => {
    calls.push(new URL(url).pathname.split("/").pop());
    return Response.json({ metas: calls.length % 2 ? [{ id: "one", type: "movie", name: [] }] :
      [{ id: "one", type: "movie", name: "First" }] });
  };
  allow([A]);
  renderBoardShell(host, [A]);
  await loadBoard([A]);
  const rail = find("#rail-body-0");
  assert.match(rail.textContent, /Invalid.*Retry/);
  const retry = rail.querySelector("button");
  retry.focus();
  retry.click();
  await tick();
  assert.ok(rail.querySelector("a.poster"));
  renderDiscoverShell(host, [A], "movie");
  await loadDiscover([A], "movie");
  const action = find('[data-action="discover-more"]');
  assert.match(action.textContent, /Invalid.*Retry/);
  await loadMoreDiscover(action);
  assert.ok(find("#discover-grid").querySelector("a.poster"));
  assert.deepEqual(calls, Array(4).fill("Alpha.json"));
});

test("hiding suggestions retires a queued typeahead request, and malformed siblings never hide valid titles", async t => {
  const { hideSuggestions } = await import("../views/search.ts");
  const { fetchStreams } = await import("./addon.ts");
  renderSearchShell(host, "");
  wait("alpha", "bravo", "charlie", "delta");
  const first = fetchStreams([...base, make("Delta")], "movie", "tt123");
  const stale = updateSearchSuggestions(base, "sample");
  hideSuggestions();
  await finish("alpha", "bravo", "charlie", "delta");
  await first;
  await stale;
  assert.equal(requests.length, 4);
  const fetch = globalThis.fetch;
  t.after(() => { globalThis.fetch = fetch; });
  globalThis.fetch = async () => Response.json({ metas: [
    { id: "same", type: "movie", name: {} }, { id: "same", type: "movie", name: "Chosen" },
  ] });
  await updateSearchSuggestions(base, "new");
  assert.match(find("#search-suggest").textContent, /Chosen/);
});

test("separate retries can settle out of order without losing either result or changing the original order", async () => {
  globalThis.episodePlays = [];
  streamReply = id => id === "alpha" ? Response.json({ streams: [direct(id)] }) : new Response("", { status: 503 });
  await film();
  await handleDetailClick(find('[data-action="toggle-sources"]'));
  wait("bravo", "charlie");
  streamReply = id => Response.json({ streams: [direct(id)] });
  const first = handleDetailClick(retrySource(1)), second = handleDetailClick(retrySource(2));
  await finish("charlie");
  await second;
  assert.match(retrySource(1).textContent, /Checking/);
  await finish("bravo");
  await first;
  assert.deepEqual(streamHosts(), ["alpha", "bravo", "charlie", "bravo", "charlie"]);
  assert.deepEqual(host.querySelectorAll('[data-action="filter"]').slice(1).map(n => n.dataset.base), base.map(a => a.transportUrl));
  assert.equal(find("[data-provider-issues]"), null);
});

test("a retry behind a trailer leaves the trailer open and shows recovered rows on return", async () => {
  globalThis.episodePlays = [];
  customMeta = { id: "tt123", type: "movie", name: "Movie", trailerStreams: [{ ytId: "abcde123456" }] };
  streamReply = id => id === "alpha" ? new Response("", { status: 503 }) : Response.json({ streams: [direct(id)] });
  await film();
  await handleDetailClick(find('[data-action="toggle-sources"]'));
  wait("alpha");
  streamReply = id => Response.json({ streams: [direct(id)] });
  const check = handleDetailClick(retrySource(0));
  await handleDetailClick(find('[data-action="play-trailer"]'));
  const frame = find(".trailer-overlay");
  assert.ok(frame);
  await finish("alpha");
  await check;
  assert.equal(find(".trailer-overlay"), frame);
  await handleDetailClick(find('[data-action="close-trailer"]'));
  assert.equal(find(".trailer-overlay"), null);
  assert.equal(retrySource(0), null);
  assert.equal(host.querySelectorAll(".stream").length, 3);
  assert.equal(streamHosts().length, 4);
});

test("an overdue reader cannot start between timer tasks or accept a body ahead of its own overdue timer", async t => {
  const { catalogPages, fetchStreams } = await import("./addon.ts");
  const fetch = globalThis.fetch;
  t.after(() => { globalThis.fetch = fetch; });
  t.mock.timers.enable({ apis: ["setTimeout"] });
  let now = 0, calls = 0;
  t.mock.method(performance, "now", () => now);
  globalThis.fetch = async (_, { signal }) => {
    if (++calls > 4) return Response.json({ metas: [] });
    return new Response(new ReadableStream({ start(controller) {
      signal.addEventListener("abort", () => controller.error(signal.reason), { once: true });
    } }));
  };
  const active = fetchStreams([...base, make("Delta")], "movie", "tt123");
  await tick();
  now = 100;
  t.mock.timers.tick(100);
  const cursor = catalogPages({ addon: A, def: A.manifest.catalogs[0] });
  const queued = cursor.read(() => true);
  // A slow event loop wakes after both deadlines. Only the older timers have run.
  now = 13000;
  t.mock.timers.tick(11900);
  await active;
  await tick();
  assert.equal(calls, 4);
  assert.deepEqual(await queued, []);
  assert.equal(cursor.issue, "VortX was busy. Try again to send this request.");
  globalThis.fetch = async () => new Response(new ReadableStream({
    pull(controller) {
      now += 12001;
      controller.enqueue(new TextEncoder().encode('{"metas":[]}'));
      controller.close();
    },
  }));
  assert.deepEqual(await cursor.read(() => true), []);
  assert.equal(cursor.issue, "Request timed out");
  assert.equal(cursor.done, false);
});

function deferredSearch(t) {
  const timers = new Map(), writes = [], submitted = [];
  const saved = {hash:location.hash, history:globalThis.history, set:window.setTimeout};
  t.after(() => {
    location.hash = saved.hash;
    window.setTimeout = saved.set;
    globalThis.history = saved.history;
  });
  location.hash = "#/search/";
  globalThis.history = {replaceState(_state,_title,url) { writes.push(url); location.hash = url; }};
  // Callbacks may already be queued for dispatch when clearTimeout is called.
  window.setTimeout = (callback,delay) => { timers.set(delay,callback); return delay; };
  let installed = base;
  const mount = () => {
    renderSearchShell(host, "");
    bindSearchForm(() => installed, q => submitted.push(q));
    find("#search-input").focus();
    return find("#search-input");
  };
  const input = mount();
  input.value = "first";
  input.dispatchEvent(new FakeEvent("input"));
  return {input, writes, submitted, mount, replace:()=>{ installed = [C]; }, invoke:delay=>timers.get(delay)()};
}

for (const retire of ["remount", "profile", "installations", "route", "escape", "navigation after blur", "submit"]) {
  test("a held search debounce cannot publish after " + retire, async t => {
    const page = deferredSearch(t);
    switch (retire) {
      case "remount": page.mount(); break;
      case "profile": window.dispatchEvent(new Event("vortx:profile-changed")); break;
      case "installations": page.replace(); break;
      case "route": location.hash = "#/settings"; break;
      case "escape": page.input.dispatchEvent(keydown("Escape")); break;
      case "navigation after blur":
        page.input.dispatchEvent(new FakeEvent("blur"));
        location.hash = "#/settings"; page.invoke(150); break;
      case "submit": find("#search-form").dispatchEvent(new FakeEvent("submit")); break;
    }
    page.invoke(220);
    await tick();
    assert.deepEqual(page.writes, []);
    assert.deepEqual(requests, []);
  });
}

test("an old search blur cannot close newer suggestions, and the current form still searches", async t => {
  const page = deferredSearch(t);
  page.input.dispatchEvent(new FakeEvent("blur"));
  const input = page.mount();
  input.value = "second";
  input.dispatchEvent(new FakeEvent("input"));
  page.invoke(220);
  await tick();
  const panel = find("#search-suggest");
  assert.ok(panel.textContent);
  page.invoke(150);
  assert.ok(panel.textContent);
  assert.deepEqual(page.writes, ["#/search/second"]);
  assert.ok(requests.length);
  find("#search-form").dispatchEvent(new FakeEvent("submit"));
  assert.deepEqual(page.submitted, ["second"]);
});

test("route-invalid catalogue entries never advance a cursor or bury a valid sibling", async t => {
  const { catalogPages, fetchCatalog } = await import("./addon.ts");
  const fetch = globalThis.fetch, reads = [];
  t.after(() => { globalThis.fetch = fetch; });
  const metas = [
    {id:"orphan\uD800", type:"movie", name:"bad id"},
    {id:"title", type:"\uDFFF", name:"bad type"},
    {id:"title", type:"movie", name:"\uDC00"},
  ];
  globalThis.fetch = async url => { reads.push(url); return Response.json({ metas }); };
  const ref = {addon:A, def:A.manifest.catalogs[0]};
  const cursor = catalogPages(ref);
  assert.deepEqual(await cursor.read(()=>true), []);
  assert.equal(cursor.failed, true);
  metas.push({id:"title", type:"movie", name:"Chosen 🎞"});
  assert.deepEqual((await cursor.read(()=>true)).map(m=>m.name), ["Chosen 🎞"]);
  assert.equal(reads[0], reads[1]);
  assert.deepEqual((await fetchCatalog(ref)).map(m=>m.name), ["Chosen 🎞"]);
  renderSearchShell(host, "sample");
  await updateSearchSuggestions(base, "sample");
  assert.match(find("#search-suggest").textContent, /Chosen/);
});

test("a permitted search page can exceed the argument limit of Array.push", async t => {
  const fetch = globalThis.fetch;
  const hook = registerHooks({resolve(specifier, context, next) {
    if (specifier === "./board" && context.parentURL?.endsWith("/views/search.ts?batch")) {
      // Count the real search merge without constructing a hundred thousand fake poster elements.
      return {url:"data:text/javascript,export const posterCard=()=>'x',updatePageAction=()=>{}", shortCircuit:true};
    }
    return next(specifier, context);
  }});
  t.after(() => { globalThis.fetch = fetch; hook.deregister(); });
  const search = await import(new URL("../views/search.ts?batch", import.meta.url).href);
  const count = 140000;
  globalThis.fetch = async () => Response.json({metas:Array.from({length:count}, (_,i)=>({id:String(i),type:"movie",name:"a"}))});
  search.renderSearchShell(host, "query");
  let painted = 0;
  find("#search-grid").insertAdjacentHTML = (_, html) => { painted += html.length; };
  await search.loadSearch([A], "query", false);
  assert.equal(painted, count);
});

test("overlapping Live listings keep the chosen provider, guide times and neighbour route", async t => {
  const { renderLive, loadLive, liveChannelLookup } = await import("../views/live.ts");
  const { parseRoute } = await import("./router.ts");
  const original = globalThis.fetch, oldHash = location.hash, timer = window.setTimeout;
  window.setTimeout = (fn, ms) => 1;
  t.after(() => { globalThis.fetch = original; location.hash = oldHash; window.setTimeout = timer; });
  const detail = document.body.appendChild(document.createElement("section"));
  const requested = [];
  globalThis.episodePlays = [];
  t.after(() => { closeDetail(); detail.remove(); });
  const other = make("Delta", "tv");
  const providers = [C, other];
  allow(providers);
  const start = Math.floor(Date.now() / 1000) * 1000;
  globalThis.fetch = async url => {
    const second = String(url).toLowerCase().includes("delta");
    if (String(url).includes("/catalog/")) return Response.json({ metas:[
      { type:"tv", id:"same", name:second ? "East" : "West" },
      { type:"tv", id:"same", name:"repeat within provider" },
    ] });
    if (String(url).includes("/stream/tv/same")) {
      requested.push(second ? "stream-east" : "stream-west");
      return Response.json({streams:[{ name:second ? "East" : "West", url:second ? "https://east.invalid/watch.m3u8" : "https://west.invalid/watch.m3u8" }]});
    }
    assert.match(String(url), /\/meta\/tv\/same/);
    if (location.hash !== "#/live") requested.push(second ? "meta-east" : "meta-west");
    return guideReply(url, { id:"same", type:"tv", name:second ? "East" : "West", videos:[
      { id:second ? "east" : "west", title:"Today", released:new Date(start-60000).toISOString() },
      { id:"next", title:"Tomorrow", released:new Date(start+60000).toISOString() },
    ] });
  };
  location.hash = "#/live";
  renderLive(host, providers);
  await loadLive(providers);
  click('[data-action="live-view"][data-view="channels"]');
  const links = host.querySelectorAll('[data-action="live-open"]');
  const hrefs = links.map(link => link.getAttribute("href"));
  assert.equal(links.length, 2);
  assert.equal(new Set(hrefs).size, 2);
  assert.doesNotMatch(host.innerHTML, /secret-(Charlie|Delta)/);
  click('[data-action="live-view"][data-view="guide"]');
  await tick(); await tick();
  location.hash = hrefs[1];
  assert.equal(parseRoute().id, "same");
  const selected = liveChannelLookup("tv","same");
  assert.equal(selected.programme(C.transportUrl, Date.now()), undefined);
  assert.equal(selected.programme(other.transportUrl, Date.now())?.id, "east");
  await openDetail(detail, providers, "tv", "same", null, selected);
  await tick(); await tick();
  assert.deepEqual(requested, ["meta-east", "stream-east"], "only the selected provider may supply this page");
  assert.equal(episodePlays.length, 0, "choosing the station never plays automatically");
  assert.match(detail.innerHTML, /East/);
  assert.doesNotMatch(detail.innerHTML, /West/);
  await handleDetailClick(detail.querySelector('[data-action="play-best"]'));
  assert.equal(episodePlays[0]?.liveProgramme("https://east.invalid/watch.m3u8", Date.now())?.id, "east");
  const back = selected(-1);
  assert.match(back.label, /West/);
  back.open();
  assert.equal(location.hash, hrefs[0]);
  assert.equal(selected.programme(other.transportUrl, Date.now()), undefined);
  assert.equal(liveChannelLookup("tv","same").programme(C.transportUrl, Date.now())?.id, "west");
  requested.length = 0;
  await openDetail(detail, providers, "tv", "same", null, selected);
  assert.deepEqual(requested, [], "a retired selection cannot silently become a mixed detail");
  await openDetail(detail, providers, "tv", "same", null, undefined);
  assert.deepEqual(requested, [], "a qualified route cannot fall back to a generic lookup after reload");
  location.hash = "#/detail/tv/same";
  assert.equal(liveChannelLookup("tv","same"), undefined, "a bare ID cannot pick the first provider");
  await openDetail(detail, providers, "tv", "same", null);
  await tick(); await tick();
  assert.deepEqual(requested, ["meta-west", "stream-west", "stream-east"], "a generic lookup still sees both providers");
  location.hash = hrefs[0].replace("/tv/", "/movie/");
  assert.equal(parseRoute().station, undefined, "only a Live route can select a station");
  location.hash = "#/live";
  const retained = host.querySelector('[data-action="live-open"]');
  const favourite = host.querySelector('[data-action="live-fav"]');
  window.dispatchEvent(new Event("vortx:profile-changed"));
  assert.equal(retained.isConnected, false, "the private listing was removed");
  assert.equal(retained.getAttribute("href"), null, "a retired link cannot be followed outside the guide");
  assert.equal(retained.dispatchEvent(new FakeEvent("click", {bubbles:true})), false, "old href was cancelled");
  const previous = [...saved];
  favourite.click();
  assert.deepEqual([...saved], previous, "the previous owner cannot edit the new favourite list");
});

test("a sole catalogue station can still use independent metadata and streams until its board changes", async t => {
  const { renderLive, loadLive, liveChannelLookup } = await import("../views/live.ts");
  const { parseRoute } = await import("./router.ts");
  const original = globalThis.fetch, oldHash = location.hash, timer = window.setTimeout;
  window.setTimeout = () => 1;
  const detail = document.body.appendChild(document.createElement("section"));
  t.after(() => { closeDetail(); detail.remove(); globalThis.fetch = original; location.hash = oldHash; window.setTimeout = timer; });
  const list = make("List", "tv");
  list.manifest.resources = ["catalog"];
  const source = make("Station", "tv");
  source.manifest.resources = ["meta", "stream"];
  source.manifest.catalogs = [];
  const providers = [list,source], requests = [];
  allow(providers);
  globalThis.fetch = async url => {
    const {hostname, pathname} = new URL(url);
    if (pathname.includes("/catalog/")) return Response.json({metas:[{type:"tv",id:"only",name:"Station"}]});
    if (location.hash !== "#/live") requests.push(hostname);
    if (pathname.includes("/meta/")) return Response.json({meta:{id:"only",type:"tv",name:"Station"}});
    return Response.json({streams:[{name:"Shared",url:"https://media.invalid/watch.m3u8"}]});
  };
  location.hash = "#/live";
  renderLive(host, providers);
  await loadLive(providers);
  click('[data-action="live-view"][data-view="channels"]');
  location.hash = host.querySelector('[data-action="live-open"]').getAttribute("href");
  const route = parseRoute();
  const selected = liveChannelLookup(route.type, route.id);
  await openDetail(detail, providers, route.type, route.id, null, selected);
  await tick(); await tick();
  assert.deepEqual(requests, ["station.invalid", "station.invalid"]);
  const oldChoice = detail.querySelector('[data-action="play-best"]');
  assert.ok(oldChoice, "a valid shared source can be chosen");
  const before = globalThis.episodePlays?.length ?? 0;
  allow([source]);
  await handleDetailClick(oldChoice);
  assert.equal(globalThis.episodePlays?.length ?? 0, before, "no stale shared source can play after the listing leaves");
});

function guideReply(url, meta, redirected = false) {
  return Object.defineProperties(Response.json({ meta }), {
    url: { value: url ? new URL(url).href : "" }, redirected: { value: redirected },
  });
}

async function openRetryGuide(t, fetchGuide, providers = [C]) {
  const { renderLive, loadLive, liveChannelLookup } = await import("../views/live.ts");
  const original = { fetch: globalThis.fetch, hash: location.hash, interval: window.setInterval,
    timeout: window.setTimeout, clock: Date.now };
  let now = 1_800_000_000_000, poll;
  Date.now = () => now;
  globalThis.fetch = fetchGuide;
  window.setTimeout = () => 1;
  window.setInterval = fn => { poll = fn; return 1; };
  t.after(() => {
    renderLive(host, []);
    globalThis.fetch = original.fetch;
    location.hash = original.hash;
    window.setInterval = original.interval;
    window.setTimeout = original.timeout;
    Date.now = original.clock;
  });
  const open = async () => {
    allow(providers);
    location.hash = "#/live";
    renderLive(host, providers);
    await loadLive(providers);
    click('[data-action="live-view"][data-view="guide"]');
    await tick();
  };
  await open();
  return {
    after(ms) { now += ms; poll(); },
    async revisit() { for (let i = 0; i < 8; i++) click('[data-action="live-page"][data-step="0"]'); await tick(); },
    open, liveChannelLookup,
  };
}

for (const issue of ["missing id", "missing type", "no URL", "other provider", "redirect"]) {
  test("Live guide display rows cannot grant reminders or restart with " + issue, async t => {
    const guide = await openRetryGuide(t, async url => {
      if (String(url).includes("/catalog/")) return Response.json({ metas: [{ type: "tv", id: "one", name: "Station" }] });
      const meta = { type: "tv", id: "one", videos: [
        { id: "morning", title: "Morning", released: "2027-01-15T08:00:00Z" },
        { id: "next", title: "Weather", released: "2027-01-15T08:30:00Z" },
      ] };
      if (issue === "missing id") delete meta.id;
      if (issue === "missing type") delete meta.type;
      return guideReply(issue === "no URL" ? "" : issue === "other provider" ? "https://other.invalid/meta/tv/one.json" : url,
        meta, issue === "redirect");
    });
    assert.match(find(".live-track").textContent, /Weather/);
    assert.equal(find('[data-action="live-remind"]'), null);
    // Even a stale button arriving through the delegated click handler must fail closed.
    const cell = host.querySelectorAll('[data-action="live-open"]').find(node => Number(node.dataset.start) > Date.now());
    const before = saved.get("vortx.live.reminders.one");
    cell.setAttribute("data-action", "live-remind");
    cell.setAttribute("aria-pressed", "false");
    cell.click();
    assert.equal(saved.get("vortx.live.reminders.one"), before);
    location.hash = "#/detail/tv/one";
    assert.equal(guide.liveChannelLookup("tv", "one").programme(C.transportUrl, Date.now()), null);
  });
}

test("Live guide allows a verified manual slot without inventing an event ID", async t => {
  const css = globalThis.CSS;
  globalThis.CSS = { escape: value => String(value) };
  t.after(() => { if (css) globalThis.CSS = css; else delete globalThis.CSS; });
  await openRetryGuide(t, async url => {
    if (String(url).includes("/catalog/")) return Response.json({ metas: [{ type: "tv", id: "one", name: "Station" }] });
    return guideReply(url, { type: "tv", id: "one", videos: [
      { title: "Weather", released: "2027-01-15T08:30:00Z" },
      { id: "repeat", title: "News", released: "2027-01-15T09:00:00Z" },
      { id: "repeat", title: "News", released: "2027-01-15T09:30:00Z" },
    ] });
  });
  const buttons = '[data-action="live-remind"]';
  assert.equal(host.querySelectorAll(buttons).length, 3);
  for (const index of [0, 1]) {
    host.querySelectorAll(buttons)[index].click();
    const [slot] = JSON.parse(saved.get("vortx.live.reminders.one"));
    assert.equal(slot.event, undefined);
    assert.equal(host.querySelectorAll(buttons)[index].getAttribute("aria-pressed"), "true");
    host.querySelectorAll(buttons)[index].click();
    assert.equal(saved.has("vortx.live.reminders.one"), false);
  }
});

test("a partial Live schedule is retried without caching or displaying its rows", async t => {
  let reads = 0;
  const guide = await openRetryGuide(t, async url => {
    if (String(url).includes("/catalog/")) return Response.json({ metas: [{ type: "tv", id: "one", name: "Station" }] });
    const partial = ++reads === 1;
    return Response.json({ meta: { type: "tv", id: "one", videos: [
      { id: "show", title: partial ? "Partial row" : "Fresh row", released: "2027-01-15T08:00:00Z" },
    ] } }, { status: partial ? 206 : 200 });
  });
  assert.doesNotMatch(find(".live-track").textContent, /Partial row/);
  guide.after(30_000);
  await tick();
  assert.equal(reads, 2);
  assert.match(find(".live-track").textContent, /Fresh row/);
});

test("Live guide retries a failed visible station from completion without disturbing a duplicate provider", async t => {
  const reads = [], slow = Promise.withResolvers();
  t.after(async () => { slow.resolve(); await tick(); });
  const guide = await openRetryGuide(t, async url => {
    const { hostname, pathname } = new URL(url);
    if (pathname.includes("/catalog/")) return Response.json({ metas: [{ type: "tv", id: "same", name: hostname }] });
    reads.push(hostname);
    if (hostname === "charlie.invalid" && reads.length === 1) { await slow.promise; return new Response("", { status: 503 }); }
    return Response.json({ meta: { type: "tv", id: "same", videos: [
      { id: "show", title: "Today on " + hostname, released: "2027-01-15T08:00:00Z" },
    ] } });
  }, [C, make("Delta", "tv")]);
  guide.after(25_000);
  slow.resolve();
  await tick();
  guide.after(29_999);
  await guide.revisit();
  assert.deepEqual(reads, ["charlie.invalid", "delta.invalid"]);
  guide.after(1);
  await tick();
  assert.deepEqual(reads, ["charlie.invalid", "delta.invalid", "charlie.invalid"]);
  await guide.revisit();
  assert.equal(reads.length, 3);
  const tracks = host.querySelectorAll(".live-track");
  assert.match(tracks[0].textContent, /Today on charlie/);
  assert.match(tracks[1].textContent, /Today on delta/);
});

test("Live guide refresh retains only unexpired rows on timeouts, mismatches and old catalogues", async t => {
  let reads = 0;
  const held = Promise.withResolvers();
  t.after(async () => { held.resolve(); await tick(); });
  const guide = await openRetryGuide(t, async url => {
    if (String(url).includes("/catalog/")) return Response.json({ metas: [{ type: "tv", id: "one", name: "News" }] });
    reads++;
    if (reads === 2) { await held.promise; throw Error("timeout"); }
    if (reads === 5) return new Response("", { status: 503 });
    return Response.json({ meta: { type: "tv", id: reads === 3 ? "elsewhere" : "one", videos: [
      { id: "early", title: "Earlier", released: "2027-01-15T08:00:00Z" },
      { id: "news", title: reads === 1 ? "Current" : "Unrelated", released: "2027-01-15T08:10:00Z" },
    ].map(row => reads === 4 ? { ...row, released: row.released.replace("2027-", "2026-") } : row) } });
  });
  guide.after(15 * 60_000);
  await guide.revisit();
  assert.equal(reads, 2);
  assert.match(find(".live-track").textContent, /Current/, "a late response cannot flash a blank row");
  held.resolve();
  await tick();
  for (let i = 2; i <= 4; i++) {
    if (i > 2) { guide.after(30_000); await guide.revisit(); }
    assert.equal(reads, i);
    assert.match(find(".live-track").textContent, /Current/);
    assert.doesNotMatch(find(".live-track").textContent, /Earlier|Unrelated/);
    location.hash = "#/detail/tv/one";
    assert.equal(guide.liveChannelLookup("tv", "one").programme(C.transportUrl, Date.now()), null);
    location.hash = "#/live";
  }
  guide.after(54 * 60_000);
  await guide.revisit();
  assert.equal(reads, 5);
  assert.doesNotMatch(find(".live-track").textContent, /Current/);
});

test("Live guide turns over four held requests and never publishes or drains retired provider URLs", async t => {
  const pending = Promise.withResolvers();
  t.after(async () => { pending.resolve(); await tick(); });
  let reads = 0;
  const guide = await openRetryGuide(t, async url => {
    if (String(url).includes("/catalog/")) return Response.json({ metas:
      Array.from({ length: 6 }, (_, i) => ({ type: "tv", id: String(i), name: "Station " + i })) });
    const stale = ++reads <= 4;
    if (stale) await pending.promise;
    return Response.json({ meta: { videos: [
      { id: "live", title: stale ? "Old viewer" : "New viewer", released: "2027-01-15T08:00:00Z" },
    ] } });
  });
  assert.equal(reads, 4);
  window.dispatchEvent(new Event("vortx:profile-changed"));
  pending.resolve();
  await tick();
  guide.after(60_000);
  assert.equal(reads, 4);
  assert.doesNotMatch(find("#live-body").textContent, /Old viewer/);
  await guide.open();
  assert.equal(reads, 10);
  assert.match(find("#live-body").textContent, /New viewer/);
  assert.doesNotMatch(find("#live-body").textContent, /Old viewer/);
});

test("Live guide only polls intersecting rows and preserves keyboard focus through recovery", async t => {
  const old = globalThis.IntersectionObserver, prior = window.IntersectionObserver;
  let observer;
  globalThis.IntersectionObserver = window.IntersectionObserver = class {
    rows = [];
    constructor(callback) { observer = this; this.callback = callback; }
    observe(node) { this.rows.push(node); }
    disconnect() {}
    shown(index, isIntersecting) { this.callback([{ target: this.rows[index], isIntersecting }]); }
  };
  t.after(() => {
    if (old) globalThis.IntersectionObserver = old; else delete globalThis.IntersectionObserver;
    if (prior) window.IntersectionObserver = prior; else delete window.IntersectionObserver;
  });
  let reads = 0;
  const guide = await openRetryGuide(t, async url => {
    if (String(url).includes("/catalog/")) return Response.json({ metas:
      ["one", "two"].map(id => ({ type: "tv", id, name: id })) });
    if (++reads === 1) return new Response("", { status: 503 });
    return Response.json({ meta: { id: "one", type: "tv", videos: [
      { id: "live", title: "Recovered", released: "2027-01-15T08:00:00Z" },
    ] } });
  });
  observer.shown(0, true);
  await tick();
  assert.equal(reads, 1);
  observer.shown(0, false);
  guide.after(30_000);
  await tick();
  assert.equal(reads, 1);
  find(".live-track").querySelector("a").focus();
  observer.shown(0, true);
  await tick();
  assert.equal(reads, 2);
  assert.match(find(".live-track").textContent, /Recovered/);
  assert.equal(document.activeElement === find(".live-track").querySelector("a"), true);
  assert.doesNotMatch(host.innerHTML, /secret-Charlie/);
});

test("Live guide refreshes an exhausted success and rolls the on-air marker without reloading a healthy listing", async t => {
  const reads = [];
  const guide = await openRetryGuide(t, async url => {
    if (String(url).includes("/catalog/")) return Response.json({ metas:
      ["one", "two"].map(id => ({ type: "tv", id, name: id })) });
    const id = String(url).includes("one.json") ? "one" : "two";
    reads.push(id);
    return Response.json({ meta: { id, type: "tv", videos: id === "one"
      ? [{ id: "a", title: "Ends soon", released: "2027-01-15T07:02:00Z" }]
      : [{ id: "b", title: "Morning", released: "2027-01-15T08:00:00Z" },
         { id: "c", title: "Later", released: "2027-01-15T08:02:00Z" }] } });
  });
  guide.after(120_000);
  await tick();
  const tracks = host.querySelectorAll(".live-track");
  assert.doesNotMatch(tracks[0].textContent, /Ends soon/);
  assert.match(tracks[1].querySelector(".on-air").textContent, /Later/);
  guide.after(29_999);
  await tick();
  assert.deepEqual(reads, ["one", "two", "one"]);
});

async function livePaging(t, providers, reply) {
  const api = await import("../views/live.ts");
  const initial = { fetch: globalThis.fetch, hash: location.hash, timer: window.setTimeout };
  const reads = [];
  window.setTimeout = () => 1;
  globalThis.fetch = async url => {
    const { hostname, pathname } = new URL(url);
    if (pathname.includes("/catalog/")) reads.push([hostname, pathname]);
    return reply(hostname, pathname);
  };
  t.after(() => {
    api.renderLive(host, []);
    location.hash = initial.hash;
    globalThis.fetch = initial.fetch;
    window.setTimeout = initial.timer;
  });
  const open = async () => {
    allow(providers);
    location.hash = "#/live";
    api.renderLive(host, providers);
    await api.loadLive(providers);
    click('[data-action="live-view"][data-view="channels"]');
    await tick();
  };
  await open();
  return { open, reads, lookup: api.liveChannelLookup, buttons: () => find("#live-more-wrap")?.querySelectorAll("button") ?? [],
    cards: () => find("#live-all")?.closest("section")?.querySelectorAll("a") ?? [] };
}

test("Live removes the old guide and pending digits before binding a replacement viewer", async t => {
  const holding = Promise.withResolvers();
  const selectedBefore = profiles.activeProfileId();
  let next = false;
  const page = await livePaging(t, [make("Switch", "tv")], async (_, path) => {
    if (path.includes("/meta/")) return Response.json({});
    if (path.includes("skip=")) {
      await holding.promise;
      return Response.json({ metas: [{ type: "tv", id: "late", name: "Late station" }] });
    }
    return Response.json({ metas: [
      { type: "tv", id: "short", name: next ? "New station" : "Old station", channelNumber: 7 },
      { type: "tv", id: "long", name: "Other", channelNumber: 701 },
    ] });
  });
  t.after(async () => { holding.resolve(); await tick(); profiles.setActiveProfile(selectedBefore); });
  click('[data-action="live-view"][data-view="guide"]');
  await tick();
  assert.match(find("#live-body").textContent, /Old station/);
  document.body.dispatchEvent(keydown("7"));
  assert.match(find("#live-number").textContent, /Old station/);
  page.buttons()[0].click();
  const before = saved.get("vortx.live.numbers.two");
  profiles.setActiveProfile("two");
  assert.equal(profiles.activeProfileId(), "two");
  assert.doesNotMatch(find("#live-body").textContent, /Old station/);
  assert.equal(find("#live-number").textContent, "");
  assert.equal(page.buttons().length, 0);
  holding.resolve();
  await tick();
  assert.doesNotMatch(find("#live-body").textContent, /Old station|Late station/);
  assert.equal(saved.get("vortx.live.numbers.two"), before, "the old lineup made no reservations for viewer two");
  next = true;
  await page.open();
  assert.equal(page.cards()[0].getAttribute("title"), "New station");
  click('[data-action="live-view"][data-view="guide"]');
  document.body.dispatchEvent(keydown("7"));
  assert.match(find("#live-number").textContent, /New station/, "the new remote still works");
  const live = await import("../views/live.ts");
  const ready = Promise.withResolvers();
  let reloads = 0;
  const stop = live.observeLiveStorage(async () => {
    reloads++;
    await ready.promise;
    await page.open();
  });
  t.after(stop);
  window.dispatchEvent(Object.assign(new Event("storage"), { key: "unrelated" }));
  assert.equal(reloads, 0);
  next = false;
  saved.set(selected, selectedBefore);
  window.dispatchEvent(Object.assign(new Event("storage"), { key: selected }));
  assert.doesNotMatch(find("#live-body").textContent, /New station/);
  assert.equal(find("#live-number").textContent, "");
  assert.equal(reloads, 1);
  ready.resolve();
  await tick(); await tick();
  assert.equal(page.cards()[0].getAttribute("title"), "Old station", "the receiving tab reloads its own guide");
  click('[data-action="live-view"][data-view="guide"]');
  document.body.dispatchEvent(keydown("7"));
  assert.match(find("#live-number").textContent, /Old station/, "remote input works after the handover");
  location.hash = "#/library";
  window.dispatchEvent(Object.assign(new Event("storage"), { key: selected }));
  assert.equal(reloads, 1, "a stale Live shell cannot reopen after navigation");
});

test("Live paging uses raw offsets once per chosen catalogue without moving stations or borrowing metadata", async t => {
  const first = make("West", "tv"), second = make("East", "tv");
  const held = Promise.withResolvers();
  t.after(async () => { held.resolve(); await tick(); });
  const page = await livePaging(t, [first, second], async (host, path) => {
    const west = host === "west.invalid";
    if (path.includes("/meta/")) return Response.json({ meta: {
      type: "tv", id: path.includes("other") ? "other" : "same", videos: [
        { id: "one", title: west ? "West show" : "East show", released: new Date(Math.floor(Date.now()/1000)*1000).toISOString() },
      ],
    } });
    if (path.endsWith("/skip=1.json")) {
      await held.promise;
      return Response.json({ metas: [{ type: "tv", id: "same", name: "East duplicate" }] });
    }
    if (path.includes("skip=")) return Response.json({ metas: [{ type: "tv", id: "same", name: "Repeat" }] });
    return Response.json({ metas: west ? [
      { type: "tv", id: "same", name: "West one" },
      { type: "tv", id: "same", name: "Ignored" },
      { type: "tv", name: "No ID" },
    ] : [{ type: "tv", id: "other", name: "East one" }] });
  });
  assert.equal(page.reads.length, 2, "page zero only until a deliberate request");
  assert.equal(page.buttons().length, 2);
  location.hash = "#/detail/tv/same";
  const earlier = page.lookup("tv", "same");
  assert.equal(earlier.allowsSharedSources, true);
  location.hash = "#/live";
  const action = page.buttons()[1];
  action.focus();
  action.click(); action.click();
  page.buttons()[0].click();
  assert.match(action.textContent, /Loading/);
  assert.ok(page.buttons().every(button => button.getAttribute("aria-disabled") === "true"));
  assert.deepEqual(page.reads.slice(2), [["east.invalid", "/secret-East/catalog/tv/East/skip=1.json"]]);
  held.resolve();
  await tick();
  assert.deepEqual(page.cards().map(link => link.getAttribute("title")), ["West one", "East one", "East duplicate"]);
  assert.equal(document.activeElement === page.cards()[2], true, "focus advances to the new channel");
  location.hash = "#/detail/tv/same";
  assert.equal(earlier(1), undefined, "the old shared metadata grant was retired by a changed line-up");
  assert.equal(page.lookup("tv", "same"), undefined, "two installations make the old bare alias ambiguous");
  location.hash = "#/live";
  page.buttons()[0].click();
  await tick();
  assert.deepEqual(page.reads.at(-1), ["west.invalid", "/secret-West/catalog/tv/West/skip=3.json"]);
  assert.equal(page.buttons().length, 1, "a repeated page ends only its own source");
  click('[data-action="live-view"][data-view="guide"]');
  await tick();
  const tracks = host.querySelectorAll(".live-track");
  assert.match(tracks[0].textContent, /West show/);
  assert.match(tracks[2].textContent, /East show/);
  assert.doesNotMatch(host.innerHTML, /secret-(West|East)/);
});

test("Live paging retries a failed first page, hides unsupported offsets and leaves working rows intact", async t => {
  const sources = [make("First", "tv"), make("Plain", "tv")];
  sources[1].manifest.catalogs[0].extraSupported = [];
  let attempt = 0;
  const page = await livePaging(t, sources, async (host, path) => {
    if (path.includes("/meta/")) return Response.json({});
    if (host === "first.invalid" && ++attempt % 2 === 1) return new Response("", {status:503});
    return Response.json({metas: [{type:"tv",id:path.includes("skip=") ? "extra" : host,name:host}]});
  });
  assert.equal(page.cards().length, 1);
  assert.equal(page.buttons().length, 1);
  assert.match(page.buttons()[0].textContent, /Retry/i);
  page.buttons()[0].click();
  await tick();
  assert.equal(page.cards().length, 2);
  page.buttons()[0].click();
  await tick();
  assert.equal(page.cards().length, 2);
  assert.match(page.buttons()[0].textContent, /Retry/i);
  page.buttons()[0].click();
  await tick();
  assert.equal(page.cards().length, 3);
  assert.equal(page.reads.filter(([host]) => host === "plain.invalid").length, 1);
  assert.deepEqual(page.reads.filter(([host]) => host === "first.invalid").map(([, path]) => path),
    ["/secret-First/catalog/tv/First.json", "/secret-First/catalog/tv/First.json",
      "/secret-First/catalog/tv/First/skip=1.json", "/secret-First/catalog/tv/First/skip=1.json"]);
});

test("Live paging rejects old actions, hidden detail results, owner turnover and replacement roots", async t => {
  let block = Promise.withResolvers();
  t.after(async () => { block.resolve(); await tick(); });
  const page = await livePaging(t, [C], async (_, path) => {
    if (path.includes("/meta/")) return Response.json({});
    const later = path.includes("skip=");
    if (later) await block.promise;
    const name = later ? "Retired" : "Kept";
    return Response.json({metas: [{type:"tv", id:name, name}]});
  });
  for (const kind of ["detail", "viewer", "root"]) {
    const action = page.buttons()[0];
    assert.ok(action);
    action.click();
    if (kind === "detail") location.hash = "#/detail/tv/Kept";
    if (kind === "viewer") window.dispatchEvent(new Event("vortx:profile-changed"));
    if (kind === "root") await page.open();
    block.resolve();
    await tick();
    const count = page.reads.length;
    action.click();
    await tick();
    assert.equal(page.reads.length, count);
    assert.doesNotMatch(host.innerHTML, /Retired/);
    block = Promise.withResolvers();
    await page.open();
  }
});

for (const move of [true, false]) test("Live paging keeps All channels focus when a favourite duplicates " +
  (move ? "the viewer's new focus" : "the additional channel"), async t => {
  const css = globalThis.CSS;
  globalThis.CSS = { escape: value => String(value) };
  const held = Promise.withResolvers();
  t.after(async () => { if (css) globalThis.CSS = css; else delete globalThis.CSS; held.resolve(); await tick(); });
  let first = !move;
  const page = await livePaging(t, [make(move ? "Keyboard" : "Remote", "tv")], async (_, path) => {
    if (path.includes("/meta/")) return Response.json({});
    const later = path.includes("skip=");
    if (later) await held.promise;
    const name = first || later ? "New station" : "Existing station";
    return Response.json({metas: [{ type: "tv", id: name, name }]});
  });
  click('[aria-labelledby="live-all"] [data-action="live-fav"]');
  if (!move) { first = false; await page.open(); }
  const action = page.buttons()[0];
  action.focus();
  action.click();
  if (move) page.cards()[0].focus();
  held.resolve();
  await tick();
  const selected = page.cards()[move ? 0 : 1];
  assert.equal(find('[aria-labelledby="live-favourites"] a').dataset.key, selected.dataset.key);
  assert.equal(document.activeElement === selected, true, "the original rail owns keyboard focus");
  click('[aria-labelledby="live-favourites"] [data-action="live-fav"]');
});

test("Live recents follow the first confirmed station output, never a tap, failure or retired player", async t => {
  const { renderLive, loadLive, liveChannelLookup } = await import("../views/live.ts");
  const { parseRoute } = await import("./router.ts");
  const { LIVE_RECENTS_KEY, LivePrefs } = await import("./liveGuide.ts");
  const original = globalThis.fetch, oldHash = location.hash, timer = window.setTimeout;
  const list = [make("Local", "tv")];
  const detail = document.body.appendChild(document.createElement("section"));
  const queued = [];
  window.setTimeout = (fn, ms) => { if (!ms) queued.push(fn); return 1; };
  t.after(() => {
    closeDetail(); detail.remove(); globalThis.fetch = original; location.hash = oldHash; window.setTimeout = timer;
    saved.delete(LIVE_RECENTS_KEY + ".one");
  });
  allow(list);
  globalThis.episodePlays = [];
  globalThis.fetch = async url => {
    const { pathname } = new URL(url);
    if (pathname.includes("/catalog/")) return Response.json({metas:[
      {id:"one",type:"tv",name:"First"}, {id:"two",type:"tv",name:"Second"},
      {id:"cup",type:"sport",name:"Cup"},
    ]});
    if (pathname.includes("/meta/")) {
      const [, type, id] = /\/meta\/(\w+)\/(\w+)/.exec(pathname);
      return Response.json({meta:{id,type,name:id}});
    }
    return Response.json({streams:[{name:"Station",url:"https://media.invalid/watch.m3u8"}]});
  };
  const read = () => new LivePrefs(localStorage, "one").recents;
  location.hash = "#/live";
  renderLive(host, list);
  await loadLive(list);
  click('[data-action="live-view"][data-view="channels"]');
  const routes = host.querySelectorAll('[data-action="live-open"]').map(link => link.getAttribute("href"));
  const launch = async index => {
    closeDetail();
    location.hash = routes[index];
    const route = parseRoute();
    await openDetail(detail,list,route.type,route.id,null,liveChannelLookup(route.type,route.id));
    await tick(); await tick();
    await handleDetailClick(detail.querySelector('[data-action="play-best"]'));
    return episodePlays.at(-1);
  };
  const frame = (options, url = "https://media.invalid/watch.m3u8") =>
    options.onSourceOutcome(url, {kind:"played", width:1280, height:720});
  click('[data-action="live-open"]');
  for (const fn of queued.splice(0)) fn();
  assert.deepEqual(read(), [], "cancelling the detail page is not playback");
  const failed = await launch(0);
  failed.onSourceOutcome("https://media.invalid/watch.m3u8", {kind:"failed",code:4});
  assert.deepEqual(read(), [], "a decoder failure leaves no recent");
  const first = await launch(0);
  frame(first, "https://media.invalid/another");
  assert.deepEqual(read(), [], "a different source cannot claim the selection");
  frame(first); frame(first);
  const one = parseRoute().station;
  assert.match(one, /^station\.[0-9a-f]{64}$/);
  assert.deepEqual(read(), [one], "only the opaque guide identity survives reload");
  first.liveChannel(1).open();
  assert.deepEqual(read(), [one], "changing channel begins another unconfirmed detail visit");
  const second = await launch(1);
  const two = parseRoute().station;
  frame(second); frame(first);
  assert.deepEqual(read(), [two,one]);
  assert.equal(new LivePrefs(localStorage,"one").previousKey, one);
  frame(await launch(0));
  assert.deepEqual(read(), [one,two]);
  frame(await launch(2));
  assert.deepEqual(read(), [one,two], "events are not linear stations");
  const retired = await launch(1);
  window.dispatchEvent(new Event("vortx:profile-changed"));
  frame(retired);
  assert.deepEqual(read(), [one,two], "even a round trip to this viewer retires the previous player");
  assert.deepEqual(new LivePrefs(localStorage,"two").recents, []);
});

test("archive descriptors retain ordinal and member facts without exposing a second route", async () => {
  const {fetchStreams} = await import("./addon.ts");
  const left = direct("alpha"), right = direct("charlie");
  const parts = [["opaque-first", 31], ["opaque-second"], ["opaque-last", null]];
  const rows = [left, null, {rarUrls:parts,fileIdx:0,fileMustInclude:[]},
    {zipUrls:parts}, {"7zipUrls":parts,fileIdx:65535}, {tarUrls:parts,fileIdx:65536},
    {tgzUrls:parts,fileMustInclude:["[private-expression"]},
    ...["rarUrls","zipUrls","7zipUrls","tgzUrls","tarUrls"].map(key =>
      ({[key]:null,url:"https://private.invalid/",infoHash:"d".repeat(40),ytId:"private",nzbUrl:"private",
        externalUrl:"private",behaviorHints:{filename:"private",proxyHeaders:{}},title:"private",subtitles:["private"]})),
    {rarUrls:parts, url:{}, behaviorHints:"bad"}, {rarUrls:parts,zipUrls:null}, {rarUrls:parts,behaviorHints:{vortx:{fileIdx:4}}},
    ...[null,[],[["opaque",0]],[["opaque","1"]],[["opaque",3,1]],[["opaque"],["opaque"]],[[" opaque"]],
      [["a".repeat(8193)]],Array.from({length:129},(_,i)=>[String(i)]),
      Array.from({length:9},(_,i)=>[String(i)+"a".repeat(8191)])].map(rarUrls=>({rarUrls})), right];
  streamReply = () => Response.json({streams:rows});
  const groups = await fetchStreams([A,B],"movie","tt123");
  assert.equal(groups.length,2);
  for (const {streams} of groups) {
    assert.equal(streams.length,rows.length-1);
    assert.deepEqual(streams[0],left);
    assert.deepEqual(streams.at(-1),right);
    const denied = streams.slice(1,-1);
    for (const item of denied) {
      assert.match(item.name,/archive/i);
      assert.match(item.description,/unavailable/i);
      assert.doesNotMatch(JSON.stringify(item),/private|opaque|https:|behaviorHints|subtitles|infoHash/);
    }
    const {archiveNotice} = await import("./archiveSource.ts");
    const notes = denied.map(row=>archiveNotice(row));
    assert.deepEqual(notes.map(n=>n.ordinal),denied.map((_,i)=>i+2));
    assert.deepEqual(notes[0].lengths,[31,null,null]);
    assert.equal(notes[0].member,0);
    assert.equal(notes[1].member,undefined);
    assert.equal(notes[2].member,65535);
    assert.match(denied[0].description,/cannot open/i);
    assert.match(denied[1].description,/format/i);
    for(const row of denied.slice(3,5)) assert.match(row.description,/filter or file/i);
    for(const row of denied.slice(5,13)) assert.match(row.description,/conflict/i);
    for(const row of denied.slice(13)) assert.match(row.description,/invalid/i);
  }
});

test("aborting a stalled catalogue or community body releases even an uncooperative reader", async t => {
  const { communityListings, fetchStreams, catalogPages } = await import("./addon.ts");
  // Adding and subtracting this fractional instant rounds the deadline past 12 s.
  t.mock.method(performance, "now", () => 4385.0005);
  const original = globalThis.fetch;
  const held = new Set();
  t.after(() => {
    globalThis.fetch = original;
    for (const item of held) { try { item.close(); } catch {} }
  });
  t.mock.timers.enable({ apis: ["setTimeout"] });
  let stopped = 0;
  globalThis.fetch = async () => new Response(new ReadableStream({
    start(controller) { held.add(controller); },
    cancel() { stopped++; },
  }));
  const current = new AbortController();
  const browse = communityListings(current.signal).catch(() => null);
  const active = fetchStreams([...base, make("Delta")], "movie", "tt123");
  await tick();
  assert.equal(held.size, 5);
  current.abort();
  t.mock.timers.tick(12000);
  await tick();
  assert.equal(stopped, 5);
  assert.equal(await browse, null);
  assert.ok((await active).every(g => g.issue === "Request timed out"));
  globalThis.fetch = original;
  assert.equal((await catalogPages({ addon: A, def: A.manifest.catalogs[0] }).read(() => true)).length, 2);
});

test("a streamed byte limit also bounds retained fragments and never falls back to a whole read", async () => {
  const { readCappedBytes } = await import("./responseBytes.ts");
  let i = 0;
  const shared = new Uint8Array(1);
  const body = new ReadableStream({
    pull(controller) {
      if (i === 8200) return controller.close();
      shared[0] = i++ % 127;
      controller.enqueue(shared);
    },
  }, { highWaterMark: 0 });
  const bytes = await readCappedBytes(new Response(body), 8201);
  assert.deepEqual(bytes, Uint8Array.from({ length: 8200 }, (_, index) => index % 127));
  assert.equal(bytes.buffer.byteLength, 8200);
  let whole = 0;
  assert.equal(await readCappedBytes({
    headers: new Headers(), body: null, arrayBuffer: async () => { whole++; return new ArrayBuffer(0); },
  }, 1024), null);
  assert.equal(whole, 0);
});

const aliasMovie = (id = "tmdb:123", hint = "tt700001") =>
  ({ type:"movie", id, name:"Movie", behaviorHints:{ defaultVideoId:hint } });
const withPrefix = (addon, prefix) => ({ ...addon, manifest:{ ...addon.manifest,
  resources:["meta", {name:"stream", types:["movie"], idPrefixes:[prefix]}] } });
const movieReads = () => requests.filter(([,path]) => path.includes("/stream/"))
  .map(([name, path]) => [name, decodeURIComponent(path.split("/").at(-1).slice(0, -5))]);

test("Movie stream ID uses provider prefixes on open, retry and refresh without moving progress", async () => {
  globalThis.episodePlays = [];
  customMeta = aliasMovie();
  const providers = [A, withPrefix(B, "tt"), withPrefix(C, "tmdb:")];
  let failed = true;
  streamReply = id => failed && id === "bravo" ? new Response("", {status:503}) :
    Response.json({streams:[direct(id)]});
  await openDetail(host, providers, "movie", customMeta.id, null);
  await tick(); await tick();
  const first = [["alpha","tt700001"],["bravo","tt700001"],["charlie","tmdb:123"]];
  assert.deepEqual(movieReads(), first);
  failed = false;
  await handleDetailClick(retrySource(1));
  assert.deepEqual(movieReads(), [...first, first[1]]);
  await handleDetailClick(find('[data-action="refresh-sources"]'));
  await tick();
  assert.deepEqual(movieReads(), [...first, first[1], ...first]);
  await handleDetailClick(find('[data-action="play-best"]'));
  assert.equal(episodePlays[0]?.item.id, "tmdb:123");
  assert.equal(episodePlays[0]?.item.resumeId, "tmdb:123");
});

test("Movie stream ID keeps a configured IMDb backup deferred and requests it on demand", async () => {
  useBackups(1);
  customMeta = aliasMovie("tmdb:movie:123");
  await openDetail(host, [A, withPrefix(B,"tt"), C], "movie", customMeta.id, null);
  await tick(); await tick();
  assert.deepEqual(movieReads(), [["alpha","tt700001"],["charlie","tt700001"]]);
  assert.ok(allBackups());
  await handleDetailClick(allBackups());
  assert.deepEqual(movieReads().at(-1), ["bravo","tt700001"]);
});

test("Movie stream ID leaves an explicit IMDb title, live schedule, episode inventory and malformed hints alone", async () => {
  for (const data of [
    aliasMovie("tt99881"), aliasMovie("tmdb:tv:123"), aliasMovie("tmdb:123:1:1"), aliasMovie("custom:123"),
    { ...aliasMovie(), live:true }, { ...aliasMovie(), behaviorHints:{defaultVideoId:"tt512",hasScheduledVideos:true} },
    { ...aliasMovie(), videos:[{id:"tt512:1:1",season:1,episode:1}] },
    ...["", "tt12:1:2", "tt0", "tt12345678901", "tt123\n", "https://other.invalid", 123, ["tt123"]]
      .map(value => aliasMovie("tmdb:123", value)),
  ]) {
    customMeta = data;
    requests.length = 0;
    await openDetail(host, [A], "movie", data.id, null);
    await tick(); await tick();
    assert.deepEqual(movieReads(), [["alpha",data.id]]);
    closeDetail();
  }
});

test("Movie stream ID selects only a single matching, unscheduled movie video and valid catalog namespaces", async () => {
  const { movieVideoID } = await import("./series.ts");
  const { streamRequestID } = await import("./addon.ts");
  const id = "tmdb:123", hint = "tt0012345", plain = aliasMovie(id, hint);
  const target = (videos, meta = plain) => movieVideoID("movie",id,{...meta,videos},null,false);
  assert.equal(target([{id:hint}]), hint);
  assert.equal(streamRequestID(withPrefix(A, "tt"), "movie", id, hint), hint);
  assert.equal(streamRequestID(withPrefix(A, "tmdb:"), "movie", id, hint), id);
  assert.equal(streamRequestID(withPrefix(A, "xyz:"), "movie", id, hint), undefined);
  for (const videos of [[{id:"other"}], [{id:hint},{id:hint}], [{id:hint, episode:1}],
    [{id:hint,season:1}], [{id:hint,isLive:true}], [null], {}]) assert.equal(target(videos), undefined);
  assert.equal(target([], { ...plain, id:"tmdb:999" }), undefined);
  assert.equal(movieVideoID("movie",id,plain,null,true), undefined);
  assert.equal(movieVideoID("series",id,{ ...plain, type:"series" },{id:"tt998:1:2"},false), undefined);
  for (const title of ["tmdb:movie:123","kitsu:45","mal:12","anilist:11","anidb:15"]) {
    assert.equal(movieVideoID("movie",title,aliasMovie(title,hint),null,false),hint);
  }
});

test("An empty movie reply can recover on the same provider's catalog ID exactly once", async () => {
  const {fetchStreams} = await import("./addon.ts");
  const events = [];
  const listing = {current: () => true, movieVideoID:"tt700001", onGroup: (g, n) => events.push([g.addonName, n])};
  streamReply = (provider, path) => Response.json({
    streams: provider === "alpha" && decodeURIComponent(path).endsWith("/tmdb:123.json") ? [direct(provider)] : [],
  });
  const groups = await fetchStreams([A, withPrefix(B, "tt"), C], "movie", "tmdb:123", listing);
  assert.deepEqual(movieReads().filter(([id]) => id === "alpha"), [["alpha","tt700001"],["alpha","tmdb:123"]]);
  assert.deepEqual(movieReads().filter(([id]) => id === "bravo"), [["bravo","tt700001"]]);
  assert.deepEqual(movieReads().filter(([id]) => id === "charlie"), [["charlie","tt700001"],["charlie","tmdb:123"]]);
  assert.deepEqual(groups.map(g => g.streams.length), [1,0,0]);
  assert.equal(groups[0].transportUrl, A.transportUrl);
  assert.deepEqual(events.map(([name]) => name), ["Alpha"]);
});

test("Movie fallback shares the initial deadline and cannot revive obsolete or malformed results", async t => {
  const {fetchStreams} = await import("./addon.ts");
  let current = true;
  const read = () => fetchStreams([A], "movie", "tmdb:123", {current: () => current, movieVideoID:"tt700001"});
  streamReply = () => Response.json({streams:"broken"});
  assert.equal((await read())[0].issue, "Invalid response");
  assert.deepEqual(movieReads(), [["alpha","tt700001"]]);
  requests.length = 0;
  streamReply = () => { current = false; return Response.json({streams:[]}); };
  assert.deepEqual(await read(), []);
  assert.deepEqual(movieReads(), [["alpha","tt700001"]]);

  current = true;
  const priorFetch = globalThis.fetch;
  t.after(() => { globalThis.fetch = priorFetch; });
  let now = 0, calls = 0;
  t.mock.method(performance, "now", () => now);
  globalThis.fetch = async () => {
    now = ++calls === 1 ? 11_900 : 12_001;
    return Response.json({streams:calls === 1 ? [] : [direct("alpha")]});
  };
  const [late] = await read();
  assert.equal(calls, 2);
  assert.equal(late.issue, "Request timed out");
  assert.deepEqual(late.streams, []);
});

// Run the real reload, route paint and initial router subscription with out-of-order manifest replies.
async function openingAtBoot(t, route) {
  const { stripTypeScriptTypes } = await import("node:module");
  const { readFileSync } = await import("node:fs");
  const source = readFileSync(new URL("../main.ts", import.meta.url), "utf8");
  const part = (start, end) => {
    const from = source.indexOf(start), to = source.indexOf(end, from);
    assert.ok(from >= 0 && to > from);
    return source.slice(from, to);
  };
  const declarations = part("let addons: Addon[]", "const APP_SHELL =") +
    part("  focusLookup = bindFocusLookup(", "  initCardMenu(") +
    part("function setDetailVisible(", "/** Wire the search box:");
  const endOfStart = part("  const generation = ++addonReloadGeneration;\n  const initialAddons", "\n}\n\nvoid start();");
  const noop = () => {}, loads = [], renders = [];
  let notify, playing = false;
  const { bindFocusLookup } = await import("./focusLookup.ts");
  const env = {
    bindFocusLookup(read) { const lookup = bindFocusLookup(read); t.after(lookup.dispose); return lookup; },
    installMiniPlayerNavigation: noop, keepMiniPlayer: () => false,
    hashFor: (await import("./router.ts")).hashFor,
    el: () => host, closeDetail, retainSyncedEpisode,
    disposeLogin: noop, disposeApprove: noop, disposeSettingsHistory: noop,
    markActiveNav: noop, disposeFeatured: noop, disposeSearch, disposeDiscover, disposeLibrary, liveChannelLookup: noop,
    isPlayerOpen: () => playing, closePlayer: () => assert.fail("boot closed playback"),
    parseRoute: () => ({ ...route }),
    onRouteChange: fn => { assert.equal(notify, undefined, "only one router subscription"); notify = fn; fn({ ...route }); },
    loadInstalledAddons: () => { const gate = Promise.withResolvers(); loads.push(gate); return gate.promise; },
    mainHost: () => host, renderLogin: () => renders.push("login"), renderApprove: () => renders.push("approve"),
    openDetail: (...args) => { renders.push(args[3]); return openDetail(...args); },
  };
  const code = stripTypeScriptTypes(declarations + "\nasync function boot() {\n" + endOfStart + "\n}");
  const app = Function(...Object.keys(env), code + "\nreturn { reloadAddonsAndRender, boot };")(...Object.values(env));
  const boot = app.boot();
  t.after(() => { for (const gate of loads) gate.resolve([]); });
  return {
    renders, reload: () => app.reloadAddonsAndRender(true),
    async finish(index, providers = [A]) { loads[index].resolve(providers); await tick(); await tick(); },
    notify: () => notify?.({ ...route }), play: () => { playing = true; }, boot,
  };
}

test("Detail startup accepts navigation and Back while the obsolete manifest load is still pending", async t => {
  const route = { name: "detail", type: "movie", id: "tt123" };
  const app = await openingAtBoot(t, route);
  const sync = app.reload();
  await app.finish(1);
  await sync;
  route.id = "tt456";
  customMeta = { id: route.id, type: "movie", name: "Second" };
  app.notify();
  await tick();
  assert.deepEqual(app.renders, ["tt123", "tt456"]);
  assert.ok(requests.some(([, path]) => path.endsWith("/stream/movie/tt456.json")));
  route.id = "tt123";
  customMeta = null;
  app.notify();
  await tick();
  assert.deepEqual(app.renders, ["tt123", "tt456", "tt123"]);
  await app.finish(0, [B]);
  await app.boot;
  assert.deepEqual(app.renders, ["tt123", "tt456", "tt123"]);
  assert.deepEqual(streamHosts(), ["alpha", "alpha", "alpha"]);
});

test("Detail startup keeps the sync render when the older boot read finishes last", async t => {
  const route = { name: "detail", type: "movie", id: "tt123" };
  const app = await openingAtBoot(t, route);
  const sync = app.reload();
  await app.finish(1);
  await sync;
  const reads = () => requests.filter(([,path]) => /\/(meta|stream)\//.test(path)).map(([id,path]) => [id, path.split("/")[2]]);
  assert.deepEqual(reads(), [["alpha","meta"], ["alpha","stream"]]);
  await app.finish(0, [B]);
  await app.boot;
  assert.deepEqual(reads(), [["alpha","meta"], ["alpha","stream"]]);
  assert.ok(find('[data-action="play-best"]'));
  app.notify();
  await tick();
  assert.equal(app.renders.length, 2, "a later route notification remains effective");
});

for (const change of ["link", "profile", "generation", "playback", "no reload"]) {
  test("Detail startup respects " + change + " when the boot load finishes", async t => {
    const route = { name: "detail", type: "movie", id: "tt123" };
    const app = await openingAtBoot(t, route);
    if (change !== "no reload") {
      const sync = app.reload();
      await app.finish(1);
      await sync;
    }
    // Navigation and profile events are now delivered before the obsolete boot reply.
    if (change === "link") { route.startSeconds = 42; app.notify(); await tick(); }
    if (change === "profile") {
      saved.set(selected, "two");
      const fresh = app.reload();
      await app.finish(2, [B]);
      await fresh;
    }
    const pending = change === "generation" ? app.reload() : null;
    if (change === "playback") app.play();
    await app.finish(0, [C]);
    await app.boot;
    if (pending) {
      assert.deepEqual(app.renders, ["tt123"], "a stale load cannot paint while a newer generation is pending");
      await app.finish(2, [B]);
      await pending;
    }
    assert.equal(app.renders.length, change === "playback" || change === "no reload" ? 1 : 2);
    if (change === "profile" || pending) assert.deepEqual(streamHosts(), ["alpha", "bravo"]);
  });
}

test("an obsolete boot reply cannot start routing before the current profile's manifests resolve", async t => {
  const route = { name: "detail", type: "movie", id: "tt123" };
  const app = await openingAtBoot(t, route);
  const sync = app.reload();
  await app.finish(0);
  await app.boot;
  app.notify();
  assert.deepEqual(requests, []);
  assert.deepEqual(app.renders, []);
  await app.finish(1, [B]);
  await sync;
  assert.deepEqual(app.renders, ["tt123"]);
  assert.deepEqual(streamHosts(), ["bravo"]);
});

for (const name of ["login", "approve"]) {
  test("startup sync opens " + name + " once and leaves its active form alone", async t => {
    const app = await openingAtBoot(t, { name });
    const sync = app.reload();
    await app.finish(1);
    await sync;
    assert.deepEqual(app.renders, [name]);
    const later = app.reload();
    await app.finish(2);
    await later;
    await app.finish(0);
    await app.boot;
    assert.deepEqual(app.renders, [name]);
    assert.deepEqual(requests, []);
  });
}

function holdManualReads(t, providerRetries = 0) {
  const original = globalThis.fetch, gate = Promise.withResolvers(), held = [], reloads = [];
  t.after(() => { gate.resolve(); globalThis.fetch = original; });
  globalThis.fetch = async (url, init) => {
    if (!new URL(url).pathname.includes("/stream/")) return original(url, init);
    // A provider Retry and a full Refresh both bypass cache. Hold the first
    // wave of individual retries until Refresh cancels their signals.
    if (held.length < providerRetries) assert.equal(init.cache, "reload");
    else if (init.cache === "reload") {
      reloads.push(init.signal);
      return original(url, init);
    }
    const { signal } = init;
    held.push(signal);
    await Promise.race([gate.promise, new Promise((_, reject) => {
      signal.addEventListener("abort", () => reject(signal.reason), { once: true });
    })]);
    return Response.json({ streams: [direct("stale")] });
  };
  return { held, reloads, release: gate.resolve };
}

test("Detail Refresh releases all four manual retry slots before a stalled provider replies", async t => {
  const list = [...base, make("Delta")];
  allow(list);
  streamReply = () => new Response("", { status: 503 });
  await openDetail(host, list, "movie", "tt123", null);
  await tick();
  const { held, reloads, release } = holdManualReads(t, list.length);
  const retries = list.map((_, index) => handleDetailClick(retrySource(index)));
  await tick();
  assert.equal(held.length, 4);
  streamReply = id => Response.json({ streams: [direct(id)] });
  const refresh = handleDetailClick(find('[data-action="refresh-sources"]'));
  try {
    await tick();
    assert.equal(reloads.length, 4, "every fresh request started while the retired requests were blocked");
    assert.ok(held.every(signal => signal.aborted));
    assert.ok(reloads.every(signal => !signal.aborted));
  } finally {
    release();
    await Promise.all([...retries, refresh]);
  }
  assert.ok(find('[data-action="play-best"]'));
  assert.equal(retrySource(0), null);
});

for (const retire of ["Refresh", "close", "Watch"]) {
  test("Detail " + retire + " cancels the active manual backup read", async t => {
    globalThis.episodePlays = [];
    useBackups();
    await film();
    const { held, reloads, release } = holdManualReads(t);
    const pendingRead = handleDetailClick(allBackups());
    try {
      await tick();
      assert.equal(held.length, 1);
      if (retire === "close") closeDetail();
      else if (retire === "Refresh") await handleDetailClick(find('[data-action="refresh-sources"]'));
      else await handleDetailClick(find('[data-action="play-best"]'));
      assert.ok(held[0].aborted);
      assert.equal(reloads.length, retire === "Refresh" ? 2 : 0);
      assert.equal(episodePlays.length, retire === "Watch" ? 1 : 0);
    } finally {
      release();
      await pendingRead;
    }
  });
}

test("Detail close cancels the backup read after a prepared Next becomes current", async t => {
  useBackups(1);
  globalThis.episodePlays = [];
  streamReply = (id, path) => Response.json({ streams: [direct(id, path.endsWith(":2.json") ? 2 : 1)] });
  await openDetail(host, base, "series", "tt123", null);
  await handleDetailClick(find('[data-action="open-episode"]'));
  await handleDetailClick(find('[data-action="play-best"]'));
  const [play] = episodePlays;
  play.continuity.measured(1920, 1080);
  requests.length = 0;
  play.onPrepareNextEpisode();
  await tick();
  await tick();
  assert.deepEqual(streamHosts(), ["alpha", "charlie"]);
  play.onSourceOutcome(direct("alpha", 1).url, { kind: "failed" });
  const { held, release } = holdManualReads(t);
  try {
    play.onNextEpisode();
    await tick();
    assert.equal(held.length, 1);
    assert.equal(held[0].aborted, false);
    closeDetail();
    assert.ok(held[0].aborted);
  } finally {
    release();
    await tick();
  }
  assert.equal(episodePlays.length, 1);
});

test("Detail starts admitted movie requests before its single loading draw", async t => {
  const draws = recordEpisodeRenders(t);
  const read = globalThis.fetch, release = Promise.withResolvers(), starts = [];
  t.after(() => { release.resolve(); globalThis.fetch = read; });
  globalThis.fetch = async (url, init) => {
    if (new URL(url).pathname.includes("/stream/")) {
      starts.push(draws.length);
      await release.promise;
    }
    return read(url, init);
  };
  await openDetail(host, base, "movie", "tt123", null);
  assert.match(draws[0], /Loading/);
  assert.deepEqual(starts, [1, 1, 1]);
  assert.equal(draws.length, 2);
  assert.match(draws[1], /Finding the best source/);
  assert.equal(find('[data-action="play-best"]'), null);
  release.resolve();
  await tick();
  assert.ok(find('[data-action="play-best"]'));
  assert.equal(starts.length, 3);
});

for (const outcome of ["missing", "replaced"]) {
  test("Detail waits for movie metadata approval when the title is " + outcome, async () => {
    wait("alpha");
    if (outcome === "missing") customMeta = { type: "movie", id: "tt999", name: "Other" };
    const opened = openDetail(host, base, "movie", "tt123", null);
    await tick();
    assert.deepEqual(streamHosts(), []);
    if (outcome === "replaced") closeDetail();
    await finish("alpha");
    await opened;
    await tick();
    assert.deepEqual(streamHosts(), []);
    assert.equal(find('[data-action="play-best"]'), null);
  });
}

function holdCatalogs(t, shouldHold) {
  const original = globalThis.fetch, release = Promise.withResolvers(), calls = [];
  t.after(async () => {
    release.resolve();
    globalThis.fetch = original;
    await tick();
  });
  globalThis.fetch = async (url, init) => {
    const { hostname, pathname } = new URL(url);
    if (pathname.includes("/catalog/") && shouldHold(pathname)) {
      const { signal } = init;
      calls.push({ hostname, pathname, signal });
      await Promise.race([release.promise, new Promise((_, reject) => {
        signal.addEventListener("abort", () => reject(signal.reason), { once: true });
      })]);
    }
    return original(url, init);
  };
  return { calls, release: release.resolve };
}

test("Search readers retire the old grid and let a new result reach Watch before stalled replies", async t => {
  const page = deferredSearch(t);
  const held = holdCatalogs(t, path => path.includes("search=first") || !path.includes("/movie/"));
  page.invoke(220);
  await tick();
  const first = held.calls.slice();
  page.input.value = "second";
  page.input.dispatchEvent(new FakeEvent("input"));
  page.invoke(220);
  await tick();
  assert.ok(find("#search-grid").querySelector("a.poster"));
  assert.ok(first.length > 0 && first.every(x => x.signal.aborted));
  assert.ok(held.calls.some(x => x.pathname.includes("search=second") && !x.signal.aborted));
  const app = await openingAtBoot(t, { name: "detail", type: "movie", id: "tt123" });
  await app.finish(0, base);
  await app.boot;
  assert.ok(find('[data-action="play-best"]'));
  assert.ok(held.calls.every(x => x.signal.aborted));
  assert.deepEqual(streamHosts(), ["alpha", "bravo", "charlie"]);
  held.release();
  await tick();
  assert.ok(find('[data-action="play-best"]'));
});

test("Search readers share typed pages, preserve catalogue order and keep the grid after blur", async t => {
  const page = deferredSearch(t);
  const held = holdCatalogs(t, () => true);
  page.invoke(220);
  await tick();
  assert.deepEqual(held.calls.map(x => x.hostname), ["alpha.invalid", "bravo.invalid", "charlie.invalid"]);
  page.input.dispatchEvent(new FakeEvent("blur"));
  page.invoke(150);
  assert.ok(held.calls.every(x => !x.signal.aborted));
  held.release();
  await tick();
  assert.equal(find("#search-suggest").hidden, true);
  assert.equal(find("#search-grid").querySelectorAll("a.poster").length, 4);
  assert.equal(held.calls.length, 3);
});

test("Search readers do not ask providers twice for typeahead and the same grid", async t => {
  const page = deferredSearch(t);
  page.invoke(220);
  await tick();
  assert.deepEqual(requests.map(([name]) => name), ["alpha", "bravo", "charlie"]);
  assert.match(find("#search-suggest").textContent, /alpha.*bravo/s);
  assert.doesNotMatch(find("#search-suggest").textContent, /charlie/);
  assert.match(find("#search-grid").textContent, /charlie/);
  await loadMoreSearch();
  assert.ok(requests.slice(3).every(([, path]) => path.endsWith("&skip=2.json")));
  assert.equal(requests.length, 6);
});

test("Search readers cancel focused suggestions separately from active grid or paging reads", async t => {
  const { hideSuggestions } = await import("../views/search.ts");
  renderSearchShell(host, "sample");
  await loadSearch(base, "sample");
  const held = holdCatalogs(t, () => true);
  const next = loadMoreSearch();
  const hint = updateSearchSuggestions(base, "example");
  assert.equal(held.calls.length, 4);
  hideSuggestions();
  assert.deepEqual(held.calls.map(x => x.signal.aborted), [false, false, false, true]);
  const replacement = loadSearch(base, "second", false);
  assert.ok(held.calls.every(x => x.signal.aborted));
  held.release();
  await Promise.all([next, hint, replacement]);
  assert.doesNotMatch(find("#search-grid").innerHTML, /alpha-more/);
  assert.equal(find("#search-suggest").hidden, true);
  assert.equal(held.calls.filter(x => x.pathname.includes("search=example")).length, 1);
});

test("Search readers cancel a cleared typed query with no stale cards or paging actions", async t => {
  const page = deferredSearch(t);
  const held = holdCatalogs(t, () => true);
  page.invoke(220);
  page.input.value = " ";
  page.input.dispatchEvent(new FakeEvent("input"));
  page.invoke(220);
  assert.ok(held.calls.length > 0 && held.calls.every(x => x.signal.aborted));
  held.release();
  await tick();
  assert.doesNotMatch(find("#search-grid").innerHTML, /Searching for|a class="poster/);
  assert.equal(find("#search-more-wrap").textContent, "");
});

test("Search readers ignore pending timers and input from a retained form below Detail", async t => {
  const page = deferredSearch(t);
  const { disposeSearch } = await import("../views/search.ts");
  disposeSearch?.();
  page.invoke(220);
  location.hash = "#/detail/movie/tt123";
  page.input.dispatchEvent(new FakeEvent("focus"));
  page.input.dispatchEvent(new FakeEvent("input"));
  page.invoke(220);
  await tick();
  assert.deepEqual(page.writes, []);
  assert.deepEqual(requests, []);
  assert.equal(location.hash, "#/detail/movie/tt123");
});

async function guardedPreview(t) {
  const { sourcePreferenceEditor, sourcePreferences } = await import("./sourcePreferences.ts");
  assert.equal(sourcePreferences().guardAutoQuality, false);
  sourcePreferenceEditor().toggle("guardAutoQuality");
  assert.ok(sourcePreferences().guardAutoQuality);
  globalThis.episodePlays = [];
  t.after(() => {
    if (sourcePreferences().guardAutoQuality) sourcePreferenceEditor().toggle("guardAutoQuality");
  });
}

const manualMovie = id => ({ ...direct(id), name: "Movie 480p", behaviorHints: { filename: "Movie.480p.mp4" } });

for (const delayed of ["alpha", "bravo"]) {
  test("Guarded preview keeps manual rows and offers Watch before the slowest catalogue with " + delayed + " delayed", async t => {
    await guardedPreview(t);
    const early = delayed === "alpha" ? B : A;
    const later = Promise.withResolvers(), last = Promise.withResolvers();
    streamReply = async id => {
      if (id === delayed) await later.promise;
      if (id === "charlie") await last.promise;
      return Response.json({ streams: [id === delayed ? direct(id) : manualMovie(id)] });
    };
    try {
      await film();
      assert.equal(find('[data-action="play-best"]'), null);
      await handleDetailClick(find('[data-action="toggle-sources"]'));
      const manual = find('[data-action="play-stream"]');
      assert.equal(manual.dataset.base, early.transportUrl);
      manual.focus();
      later.resolve();
      await tick();
      assert.deepEqual(host.querySelectorAll(".stream").map(row => row.dataset.base), [A.transportUrl, B.transportUrl]);
      assert.equal(document.activeElement.dataset.base, early.transportUrl);
      const watch = find('[data-action="play-best"]');
      assert.ok(watch);
      assert.match(host.textContent, /Still finding/);
      assert.deepEqual(episodePlays, []);
      await handleDetailClick(watch);
      assert.equal(episodePlays.length, 1);
      assert.equal(episodePlays[0].fallbacks[0], direct(delayed).url);
    } finally { later.resolve(); last.resolve(); await tick(); }
    assert.equal(episodePlays.length, 1);
  });
}

for (const rejected of ["protected", "manual", "filtered"]) {
  test("Guarded preview ignores an extra " + rejected + " result until an eligible one arrives", async t => {
    await guardedPreview(t);
    const { updateSettings, getSettings } = await import("./settings.ts");
    const old = getSettings().hideWords;
    if (rejected === "filtered") updateSettings({ hideWords: "skipthis" });
    streamReply = id => Response.json({ streams: id === "alpha" ? [manualMovie(id)] : id === "charlie" ? [direct(id)] :
      rejected === "protected" ? [{ ...direct(id), drm: true }, manualMovie(id)] :
      rejected === "filtered" ? [{ ...direct(id), name: "1080p skipthis" }] : [manualMovie(id)] });
    wait("bravo", "charlie");
    try {
      await film();
      const choice = find('[data-action="toggle-sources"]');
      await finish("bravo");
      assert.ok(choice && choice === find('[data-action="toggle-sources"]'));
      assert.equal(find('[data-action="play-best"]'), null);
      assert.deepEqual(episodePlays, []);
    } finally {
      await finish("bravo", "charlie");
      if (rejected === "filtered") updateSettings({ hideWords: old });
    }
  });
}

test("Guarded preview leaves a usable Watch stable while higher-ranked results are pending", async t => {
  await guardedPreview(t);
  const later = Promise.withResolvers(), last = Promise.withResolvers();
  streamReply = async id => {
    if (id === "alpha") await later.promise;
    if (id === "charlie") await last.promise;
    return Response.json({ streams: [direct(id)] });
  };
  try {
    await film();
    const watch = find('[data-action="play-best"]');
    later.resolve();
    await tick();
    assert.ok(watch && watch === find('[data-action="play-best"]'));
    await handleDetailClick(watch);
    assert.equal(episodePlays[0].fallbacks[0], direct("bravo").url);
  } finally { later.resolve(); last.resolve(); await tick(); }
});

for (const scenario of ["torrent then direct", "same provider", "two torrents"]) {
  test("Guarded preview keeps the desktop Watch candidate alongside manual choices, " + scenario, async t => {
    await guardedPreview(t);
    const fields = scenario === "two torrents" ? { name: "Film 480p" } : {};
    const wake = await coldDesktop(t, fields, false, scenario === "same provider" ? [manualMovie("alpha")] : []);
    if (scenario !== "same provider") {
      streamReply = id => Response.json({ streams: scenario === "two torrents"
        ? [{ name: "Movie 1080p", infoHash: "b".repeat(40), fileIdx: 1 }] : [manualMovie(id)] });
      await finish("bravo");
    }
    assert.equal(find('[data-action="play-best"]'), null);
    await wake();
    assert.match(find('[data-action="play-best"]')?.textContent ?? "", /1080p/);
    assert.match(host.textContent, /Still finding/);
    await handleDetailClick(find('[data-action="toggle-sources"]'));
    assert.equal(host.querySelectorAll(".stream").length, 2);
    assert.equal(episodePlays.length, 0);
  });
}

test("Discover readers release superseded catalogues and let Detail reach Watch", async t => {
  const { selectDiscoverCatalog } = await import("../views/discover.ts");
  const list = ["First", "Second", "Third", "Fourth"].map(name => make(name));
  allow(list);
  renderDiscoverShell(host, list, "movie");
  const held = holdCatalogs(t, () => true);
  const reads = [loadDiscover(list, "movie")];
  await tick();
  for (const addon of list.slice(1)) {
    reads.push(selectDiscoverCatalog(addon.transportUrl + "|movie|" + addon.manifest.name));
    await tick();
  }
  assert.equal(held.calls.length, 4);
  assert.deepEqual(held.calls.map(x => x.signal.aborted), [true, true, true, false]);
  const app = await openingAtBoot(t, { name: "detail", type: "movie", id: "tt123" });
  await app.finish(0, list);
  await app.boot;
  assert.ok(held.calls.every(x => x.signal.aborted));
  assert.ok(find('[data-action="play-best"]'));
  await Promise.all(reads);
  held.release();
  await tick();
  assert.ok(find('[data-action="play-best"]'));
});

test("Discover readers retire a pending Load more when the grid is replaced", async t => {
  show([A]);
  renderDiscoverShell(host, [A], "movie");
  await loadDiscover([A], "movie");
  const held = holdCatalogs(t, path => path.includes("skip="));
  const old = find('[data-action="discover-more"]');
  const page = loadMoreDiscover(old);
  await tick();
  assert.equal(held.calls.length, 1);
  assert.equal(held.calls[0].signal.aborted, false);
  renderDiscoverShell(host, [A], "movie");
  assert.ok(held.calls[0].signal.aborted);
  await page;
  await loadDiscover([A], "movie");
  await loadMoreDiscover(old);
  assert.equal(held.calls.length, 1);
  assert.ok(find("#discover-grid").querySelector("a.poster"));
  assert.doesNotMatch(find("#discover-grid").innerHTML, /alpha-more/);
  held.release();
  await loadMoreDiscover(find('[data-action="discover-more"]'));
  assert.match(find("#discover-grid").innerHTML, /alpha-more/);
});

test("Discover readers ignore old catalogue chips below Detail without changing Back", async t => {
  const { selectDiscoverCatalog } = await import("../views/discover.ts");
  const list = [make("Rails"), make("Shorts")];
  allow(list);
  renderDiscoverShell(host, list, "movie");
  await loadDiscover(list, "movie");
  const key = list[1].transportUrl + "|movie|Shorts";
  const app = await openingAtBoot(t, { name: "detail", type: "movie", id: "tt123" });
  await app.finish(0, list);
  await app.boot;
  const reads = () => requests.filter(([, path]) => path.includes("/catalog/")).map(([id]) => id);
  assert.deepEqual(reads(), ["rails"]);
  await selectDiscoverCatalog(key);
  assert.deepEqual(reads(), ["rails"]);
  closeDetail();
  renderDiscoverShell(host, list, "movie");
  await loadDiscover(list, "movie");
  assert.deepEqual(reads(), ["rails", "rails"]);
  await selectDiscoverCatalog(key);
  assert.deepEqual(reads(), ["rails", "rails", "shorts"]);
});

test("late provider results keep the selected film poster in the TV rail", async t => {
  document.documentElement.classList.add("tv");
  t.after(() => document.documentElement.classList.remove("tv"));
  wait("charlie");
  try {
    customMeta = { id: "tt0371746", type: "movie", name: "Iron Man" };
    streamReply = id => Response.json({ streams: [direct(id)] });
    await openDetail(host, base, "movie", customMeta.id, null);
    await tick();
    const target = find(".film-order").querySelectorAll(".poster")[18];
    target.focus();
    const href = target.getAttribute("href");
    assert.ok(href);
    assert.equal(document.activeElement, target);
    await finish("charlie");
    assert.ok(host.contains(document.activeElement));
    assert.equal(document.activeElement.getAttribute("href"), href);
  } finally { await finish("charlie"); }
});

test("film recommendations exclude guide films and collapse provider aliases", async t => {
  const baseFetch = globalThis.fetch;
  const film = (id, name) => ({ id, name, type: "movie" });
  let calls = 0;
  globalThis.fetch = async (url, ...args) => {
    if (!new URL(url).pathname.includes("genre=")) return baseFetch(url, ...args);
    calls++;
    return Response.json({ metas: [
      film("tmdb:1726", "Here"), film("tmdb:movie:1771", "In this order"),
      film("tt2911666", "Elsewhere"), film("tmdb:245891", "Duplicate"),
    ] });
  };
  t.after(() => { globalThis.fetch = baseFetch; });
  const provider = make("Alpha");
  provider.manifest.catalogs[0].extra = [{ name: "genre", options: ["Drama"] }];
  customMeta = { ...film("tt0371746", "Iron Man"), genres: ["Drama"] };
  await openDetail(host, [provider, B, C], "movie", customMeta.id, null);
  await tick();
  assert.equal(calls, 1);
  const rail = find("#rail-more").closest(".detail-rail");
  assert.deepEqual(rail.querySelectorAll(".poster").map(node => node.getAttribute("title")), ["Elsewhere"]);
});

test("an outgoing Continue Watching card stays private before the profile notification arrives", async t => {
  const f = await focusedMovie(t, { enabled: false });
  const { openHomeChoices } = await import("./homeChoices.ts");
  const { sourcePreferenceEditor, sourcePreferences } = await import("./sourcePreferences.ts");
  const { viewingRails } = await import("../views/board.ts");
  const { bindHomeWatch } = await import("../views/homeWatch.ts");
  saved.set(selected, "two");
  sourcePreferenceEditor().toggle("lookUpOnFocus");
  assert.ok(sourcePreferences().lookUpOnFocus);
  saved.set(selected, "one");
  const view = openHomeChoices();
  assert.ok(view);
  saved.set("vortx.web.cw.v1", JSON.stringify([{
    id: "tt1234567", name: "A", type: "movie", resumeId: "tt1234567", updatedAt: 1, position: 45, duration: 90,
  }]));
  saved.set(installed + ".two", saved.get(installed));
  host.innerHTML = '<div id="home-viewing"></div>';
  const watch = bindHomeWatch(view, () => true, viewingRails, () => {});
  t.after(() => {
    watch.dispose();
    saved.delete("vortx.web.cw.v1");
    saved.delete(installed + ".two");
    saved.set(selected, "one");
  });
  const card = host.querySelector("a.poster");
  assert.equal(card.getAttribute("href"), "#/detail/movie/tt1234567");
  assert.ok(!sourcePreferences().lookUpOnFocus);
  saved.set(selected, "two");
  assert.ok(sourcePreferences().lookUpOnFocus);
  assert.ok(!view.current());
  document.elementFromPoint = () => card;
  card.dispatchEvent(new FakeEvent("pointermove", { bubbles: true, pointerType: "mouse", isTrusted: true, movementX: 2 }));
  await f.pass(810);
  assert.deepEqual(f.paths(), []);
});

let menuRegistered = false;

async function mountCardMenu(t) {
  const proto = dom.FakeElement.prototype;
  const append = proto.append;
  proto.append = function (...nodes) { nodes.forEach(node => this.appendChild(node)); };
  t.after(() => {
    proto.append = append;
    saved.set(selected, "one");
    saved.delete("vortx.web.library.v1");
    saved.delete("vortx.web.library.v1.two");
  });
  if (!menuRegistered) {
    const { initCardMenu } = await import("./cardmenu.ts");
    initCardMenu();
    menuRegistered = true;
  }
}

function menuSave(card) {
  card.dispatchEvent(new FakeEvent("contextmenu", { bubbles: true, isTrusted: true, clientX: 5, clientY: 5 }));
  const menu = document.querySelector(".ctx-menu");
  menu?.children[1].dispatchEvent(new FakeEvent("click", { bubbles: true, isTrusted: true }));
}

for (const surface of ["library", "discover", "search"]) {
  test("an outgoing " + surface + " card cannot leak a movie through hover, click or menu", async t => {
    const f = await focusedMovie(t, { enabled: false });
    const { sourcePreferenceEditor, sourcePreferences } = await import("./sourcePreferences.ts");
    const { renderLibrary } = await import("../views/library.ts");
    await mountCardMenu(t);
    t.after(() => { disposeDiscover(); disposeSearch(); });
    saved.set(selected, "two");
    sourcePreferenceEditor().toggle("lookUpOnFocus");
    assert.ok(sourcePreferences().lookUpOnFocus);
    saved.set(selected, "one");
    assert.ok(!sourcePreferences().lookUpOnFocus);
    const film = { type: "movie", id: "tt1234567", name: "Previous viewer" };
    const previousFetch = globalThis.fetch;
    globalThis.fetch = async (url, opt) => new URL(url).pathname.includes("/catalog/")
      ? Response.json({ metas: [film] }) : previousFetch(url, opt);
    if (surface === "library") {
      location.hash = "#/library";
      assert.equal(store.toggleLibrary(film), true);
      renderLibrary(host);
    } else if (surface === "discover") {
      location.hash = "#/discover/movie";
      renderDiscoverShell(host, f.providers, "movie");
      await loadDiscover(f.providers, "movie");
    } else {
      location.hash = "#/search/probe";
      renderSearchShell(host, "probe");
      await loadSearch(f.providers, "probe", false);
    }
    const card = host.querySelector("a.poster");
    assert.equal(card?.getAttribute("href"), "#/detail/movie/tt1234567");
    assert.deepEqual(f.paths(), []);
    saved.set(selected, "two");
    assert.ok(sourcePreferences().lookUpOnFocus);
    assert.equal(store.inLibrary(film.id), false);
    document.elementFromPoint = () => card;
    card.dispatchEvent(new FakeEvent("pointermove", { bubbles: true, pointerType: "mouse", isTrusted: true, movementX: 2 }));
    await f.pass(810);
    menuSave(card);
    const click = new FakeEvent("click", { bubbles: true, isTrusted: true });
    card.dispatchEvent(click);
    assert.deepEqual({ added: store.inLibrary(film.id), reads: f.paths().length, blocked: click.defaultPrevented },
      { added: false, reads: 0, blocked: true });
  });
}

test("an outgoing Library remove cannot erase another viewer's copy of a shared title", async t => {
  const { renderLibrary } = await import("../views/library.ts");
  const film = { type: "movie", id: "tt1234567", name: "Shared" };
  const prior = location.hash;
  t.after(() => {
    location.hash = prior;
    saved.set(selected, "one");
    saved.delete("vortx.web.library.v1");
    saved.delete("vortx.web.library.v1.two");
  });
  location.hash = "#/library";
  saved.set(selected, "two");
  assert.ok(store.toggleLibrary(film));
  saved.set(selected, "one");
  assert.ok(store.toggleLibrary(film));
  renderLibrary(host);
  const remove = host.querySelector(".card-remove");
  assert.ok(remove);
  saved.set(selected, "two");
  const click = new FakeEvent("click", { bubbles: true });
  remove.dispatchEvent(click);
  assert.ok(click.defaultPrevented && click.propagationStopped);
  assert.ok(store.inLibrary(film.id));
});

for (const stale of [true, false]) {
  test("film guide menu checks the " + (stale ? "outgoing" : "current") + " Detail viewer", async t => {
    await mountCardMenu(t);
    const prior = location.hash;
    t.after(() => { location.hash = prior; });
    customMeta = { id: "tt0371746", type: "movie", name: "Fixture" };
    location.hash = "#/detail/movie/" + customMeta.id;
    await openDetail(host, base, "movie", customMeta.id, null);
    await tick();
    const card = host.querySelector(".film-order a.poster");
    assert.ok(card);
    const id = card.getAttribute("href").split("/").pop();
    if (stale) saved.set(selected, "two");
    assert.equal(store.inLibrary(id), false);
    menuSave(card);
    assert.equal(store.inLibrary(id), !stale);
  });
}

for (const phase of ["before lookup", "before Detail", "during metadata", "queued stream", "invalid data", "unlinked"])
test("Live alternatives fence cross-tab provider sharing · " + phase, async t => {
  const providers = [make("Local", "tv"), ...["a", "b", "c", "d"].map(name => make(name)), make("Relay", "tv")];
  const detail = document.body.appendChild(document.createElement("section"));
  const calls = [];
  let update;
  const page = await livePaging(t, providers, (host, path) => {
    if (path.includes("/catalog/")) return Response.json({ metas: [
      { id: host === "local.invalid" ? "main" : "backup", type: "tv", name: "News", hasScheduledVideos: false },
    ] });
    calls.push([host, path]);
    if (path.includes("/meta/")) {
      if (phase === "during metadata") update();
      return Response.json({ meta: { id: "main", type: "tv", name: "News" } });
    }
    // The first four streams take the reader slots. Retire the grant while Relay is queued.
    if (phase === "queued stream" && host === "local.invalid") queueMicrotask(update);
    return Response.json({ streams: [] });
  });
  click('[data-action="live-alternatives"]');
  click('[data-action="live-alt-edit"][data-index="0"]');
  click('[data-action="live-alt-toggle"][data-index="1"]');
  click('[data-action="live-alt-save"]');
  const key = [...saved.keys()].find(key => key.includes(".alternatives."));
  const pair = saved.get(key);
  assert.ok(pair);
  t.after(() => { detail.remove(); saved.delete(key); });
  update = () => saved.set(key, pair);
  if (phase === "invalid data") saved.set(key, "{");
  else saved.delete(key);
  await page.open();
  location.hash = page.cards()[0].getAttribute("href");
  if (phase === "before lookup") update();
  const lookup = page.lookup("tv", "main");
  if (phase === "before Detail") update();
  await openDetail(detail, providers, "tv", "main", null, lookup);
  await tick(); await tick();
  assert.equal(calls.some(([host]) => host === "relay.invalid"), phase === "unlinked");
  if (phase === "queued stream") assert.ok(calls.some(([, path]) => path.includes("/stream/")));
  if (phase === "during metadata") assert.deepEqual(calls.map(([host]) => host), ["local.invalid"]);
  if (phase === "invalid data") assert.ok(calls.every(([host]) => host === "local.invalid"));
});

test("Live alternatives keep Detail, failed playback and metadata recovery on the chosen installation", async t => {
  const { renderLive, loadLive, liveChannelLookup } = await import("../views/live.ts");
  const { parseRoute } = await import("./router.ts");
  const original = globalThis.fetch, oldHash = location.hash;
  const list = [make("Local", "tv"), make("Relay", "tv")];
  const detail = document.body.appendChild(document.createElement("section"));
  t.after(() => {
    detail.remove(); globalThis.fetch = original; location.hash = oldHash;
    for (const key of saved.keys()) if (key.includes(".alternatives.")) saved.delete(key);
  });
  allow(list);
  globalThis.episodePlays = [];
  const calls = [];
  let failed = false;
  globalThis.fetch = async url => {
    const { hostname, pathname } = new URL(url);
    calls.push([hostname, pathname]);
    if (pathname.includes("/catalog/")) return Response.json({ metas: [
      { id: hostname.startsWith("relay") ? "backup" : "main", type: "tv", name: "News" },
    ] });
    if (pathname.includes("/meta/")) return failed ? new Response("", {status:503}) :
      Response.json({ meta: { id: pathname.includes("backup") ? "backup" : "main", type: "tv", name: "News" } });
    return Response.json({streams:[{ name:"Station", url:"https://media.invalid/news.m3u8" }]});
  };
  location.hash = "#/live";
  renderLive(host, list);
  await loadLive(list);
  click('[data-action="live-view"][data-view="channels"]');
  click('[data-action="live-alternatives"]');
  click('[data-action="live-alt-edit"][data-index="0"]');
  click('[data-action="live-alt-toggle"][data-index="1"]');
  click('[data-action="live-alt-save"]');
  const routes = host.querySelectorAll('[aria-labelledby="live-all"] a').map(link => link.getAttribute("href"));
  const open = async () => {
    const route = parseRoute();
    const lookup = liveChannelLookup(route.type,route.id);
    await openDetail(detail, list, route.type, route.id, null, lookup);
    await tick(); await tick();
  };
  const alternative = () => detail.querySelector('[data-action="live-alternative"]');
  location.hash = routes[0];
  await open();
  assert.match(alternative().textContent, /Backup.*Source 2/s);
  assert.ok(calls.filter(([, path]) => !path.includes("/catalog/")).every(([host]) => host === "local.invalid"),
    "loading the primary cannot ask the linked backup for sources");
  await handleDetailClick(detail.querySelector('[data-action="play-best"]'));
  const player = episodePlays[0], count = calls.length;
  const offered = player.liveAlternatives()[0];
  assert.equal(offered.primary, false);
  player.continuity.choose();
  assert.equal(document.activeElement === alternative(), true, "recovery focuses a deliberate backup, without opening it");
  assert.equal(calls.length, count);
  const old = alternative();
  const repeat = keydown("Enter", {repeat: true});
  old.dispatchEvent(repeat);
  assert.equal(repeat.defaultPrevented, true, "holding Play cannot follow the replacement recovery control");
  episodePlays.push({});
  assert.equal(offered.open(), false, "a replaced player cannot dispatch its earlier choice");
  episodePlays.pop();
  await handleDetailClick(old);
  assert.equal(location.hash, routes[1]);
  assert.equal(episodePlays.length, 1, "a station switch opens sources without automatic Play");
  failed = true;
  await open();
  assert.ok(calls.slice(count).length > 0 && calls.slice(count).every(([host]) => host === "relay.invalid"));
  assert.match(alternative().textContent, /Return to primary.*Source 1/s);
  assert.equal(document.activeElement === alternative(), true);
  const held = keydown("Enter", {repeat: true});
  alternative().dispatchEvent(held);
  assert.equal(held.defaultPrevented, true, "metadata failure cannot follow the same held key back to primary");
  await handleDetailClick(old);
  assert.equal(location.hash, routes[1]);
  await handleDetailClick(alternative());
  assert.equal(location.hash, routes[0]);
  assert.equal(episodePlays.length, 1);
});

const shortlistButton = (task, value) => find('[data-action="source-shortlist"][data-task="'+task+'"]' +
  (value === undefined ? "" : '[data-value="'+value+'"]'));
async function shortlistPress(task,value) {
  const node = shortlistButton(task,value);
  assert.ok(node && !node.disabled, "shortlist control " + task + " " + (value ?? ""));
  node.focus();
  await handleDetailClick(node);
}
async function shortlistFilm(t) {
  globalThis.episodePlays = [];
  document.documentElement.classList.add("tv");
  t.after(() => {
    document.documentElement.classList.remove("tv");
    for (const key of saved.keys()) if (key.startsWith("vortx.web.source-shortlist.")) saved.delete(key);
  });
  customMeta = { id:"tt123", type:"movie", name:"Film", runtime:"120 min" };
  streamReply = id => Response.json({ streams: [
    { ...direct(id), behaviorHints:{filename:"Film.1080p.mp4", videoSize:(id==="bravo"?2:6)*1e9} },
    { ...direct("bad"), name:"Film 4K English H264 AAC", behaviorHints:{filename:"Film.4K.mp4"}, drm:true },
  ] });
  await film();
  await handleDetailClick(find('[data-action="toggle-sources"]'));
}

test("shortlist controls keep manual rows and only Play dispatches the exact reviewed file", async t => {
  await shortlistFilm(t);
  const before = requests.length, manual = host.querySelectorAll(".stream").map(b=>b.dataset.base);
  assert.equal(shortlistButton("review"),null);
  await shortlistPress("open");
  assert.ok(shortlistButton("quality","1080p"));
  assert.equal(shortlistButton("quality","4K"),null);
  await shortlistPress("quality","1080p");
  await shortlistPress("add");
  assert.equal(shortlistButton("add")?.disabled,true);
  await shortlistPress("cost");
  assert.match(find(".stream").textContent,/3 GB\/h/);
  await shortlistPress("layout","compact");
  assert.match(find("[data-shortlist-preview]").textContent,/Compact/);
  assert.ok(find(".stream").classList.contains("stream-compact"));
  await shortlistPress("cheaper");
  assert.match(find("[data-shortlist-offer]").textContent,/Bravo/);
  assert.doesNotMatch(find("[data-shortlist-offer]").textContent,/secret-|media\.invalid/);
  assert.deepEqual(host.querySelectorAll(".stream").map(b=>b.dataset.base),manual);
  assert.equal(requests.length,before);
  await shortlistPress("review");
  assert.equal(document.activeElement.dataset.task,"cancel");
  const stale = shortlistButton("play");
  await shortlistPress("cancel");
  await handleDetailClick(stale);
  assert.equal(episodePlays.length,0);
  await shortlistPress("review");
  await shortlistPress("play");
  assert.equal(episodePlays.length,1);
  assert.equal(episodePlays[0].fallbacks[0],direct("bravo").url);
  assert.equal(episodePlays[0].viewerSelectedSource,true);
  assert.ok(![...saved.entries()].filter(([k])=>k.startsWith("vortx.web.source-shortlist."))
    .some(([,v])=>/Alpha|Bravo|tt123|secret-|\.invalid/.test(v)));
});

test("shortlist falls back only by choice after five seconds and never retargets a pending Play", async t => {
  t.mock.timers.enable({apis:["setTimeout","Date"],now:100000});
  const {shortlistEditor,sourceTier}=await import("./sourceShortlist.ts");
  const editor=shortlistEditor({id:"one"});
  assert.ok(editor.save({...editor.value,enabled:true,tiers:[sourceTier("4K"),sourceTier("1080p")]}));
  wait("bravo","charlie");
  try {
    await shortlistFilm(t);
    assert.ok(find(".stream"),"first result is usable immediately");
    assert.match(host.textContent,/Still finding/);
    const row = find(".stream");
    row.focus();
    t.mock.timers.tick(4999);
    assert.equal(shortlistButton("fallback"),null);
    t.mock.timers.tick(1);
    assert.equal(document.activeElement,row);
    assert.equal(find(".stream"),row,"deadline leaves manual rows mounted");
    assert.equal(shortlistButton("play"),null);
    await shortlistPress("fallback");
    assert.match(find("[data-shortlist-offer]").textContent,/Tier 2/i);
    const old=shortlistButton("play");
    assert.ok(old);
    await finish("bravo");
    await handleDetailClick(old);
    assert.equal(episodePlays.length,0);
    assert.equal(find(".stream").dataset.base,A.transportUrl);
    await finish("charlie");
    assert.equal(episodePlays.length,0);
  } finally { await finish("bravo","charlie"); }
});

for (const reason of ["profile","private","saved filter","installation","another tab","new search","new page"]) {
  test("shortlist acceptance retires after "+reason,async t=>{
    await shortlistFilm(t);
    await shortlistPress("open");
    await shortlistPress("quality","1080p");
    await shortlistPress("add");
    await shortlistPress("review");
    const old=shortlistButton("play");
    if (reason==="profile") saved.set(selected,"two");
    if (reason==="private") await handleDetailClick(find('[data-action="private-playback"]'));
    if (reason==="installation") allow([B,C]);
    if (reason==="another tab") {
      const key=[...saved.keys()].find(k=>k.startsWith("vortx.web.source-shortlist."));
      saved.set(key,"{}");
    }
    if (reason==="saved filter") {
      const {getSettings,updateSettings}=await import("./settings.ts");
      const prior=getSettings().hideWords;
      updateSettings({hideWords:"1080p"});
      t.after(()=>updateSettings({hideWords:prior}));
    }
    if (reason==="new search") {
      const field=find(".source-query");
      field.value="no such release"; field.dispatchEvent(new FakeEvent("input"));
    }
    if (reason==="new page") await film();
    await handleDetailClick(old);
    assert.equal(episodePlays.length,0);
  });
}

test("shortlist editing moves distinct rules, handles storage failure, and survives a new title visit",async t=>{
  await shortlistFilm(t);
  await shortlistPress("open");
  quota=true;
  await shortlistPress("add");
  assert.match(find("[data-shortlist]").textContent,/Could not save/);
  assert.equal(shortlistButton("review"),null);
  quota=false;
  await shortlistPress("add");
  await shortlistPress("codec","H.264");
  await shortlistPress("add");
  await shortlistPress("up","1");
  const key=[...saved.keys()].find(k=>k.startsWith("vortx.web.source-shortlist."));
  assert.deepEqual(JSON.parse(saved.get(key)).preferences.tiers.map(t=>t.codec),["H.264",""]);
  await shortlistPress("remove","1");
  await shortlistPress("enabled");
  assert.equal(shortlistButton("review"),null);
  await shortlistPress("enabled");
  await film();
  await handleDetailClick(find('[data-action="toggle-sources"]'));
  assert.ok(shortlistButton("review"));
  assert.equal(shortlistButton("play"),null);
  assert.equal(episodePlays.length,0);
});

test("shortlist shows only measured embedded languages for this file and handles a new review after playback",async t=>{
  await shortlistFilm(t);
  await shortlistPress("open");
  await shortlistPress("tracks");
  await shortlistPress("add");
  await shortlistPress("review");
  const old=shortlistButton("play");
  await handleDetailClick(old);
  assert.equal(episodePlays.length,1);
  const play=episodePlays[0],url=play.fallbacks[0];
  play.onSourceMedia(url,{seconds:7100,audio:["en"],captions:["fr","ja"],width:1920,height:1080});
  await handleDetailClick(old);
  assert.equal(episodePlays.length,1,"the acceptance is single use");
  await handleDetailClick(find('[data-action="source-sort"][data-sort="size"]'));
  assert.ok(shortlistButton("language","FR"));
  assert.equal(host.querySelectorAll(".stream").filter(n=>/Embedded subtitles FR, JA/.test(n.textContent)).length,1);
  await shortlistPress("language","FR");
  assert.equal(shortlistButton("add").disabled,false);
  await shortlistPress("add");
  await shortlistPress("up","1");
  assert.match(find("[data-shortlist-offer]").textContent,/Embedded subtitles FR, JA/);
  await handleDetailClick(find('[data-action="private-playback"]'));
  assert.equal(find("[data-shortlist]"),null);
  assert.doesNotMatch(host.textContent,/Embedded subtitles FR, JA/);
});

test("shortlist changes only its preview when a release lacks safe assistance metadata",async t=>{
  await shortlistFilm(t);
  streamReply=id=>Response.json({streams:[{...direct(id),name:"1080p H.264 AAC",title:"opaque provider string"}]});
  await film();
  await handleDetailClick(find('[data-action="toggle-sources"]'));
  await shortlistPress("open");
  assert.equal(shortlistButton("quality","1080p"),null);
  assert.match(find("[data-shortlist-preview]").textContent,/1080p/);
  assert.doesNotMatch(find("[data-shortlist-preview]").textContent,/opaque provider string/);
  await shortlistPress("layout","full");
  assert.ok(find(".stream-name"));
  assert.equal(episodePlays.length,0);
});

test("shortlist has no stale controls when a provider is still loading and the viewer leaves",async t=>{
  t.mock.timers.enable({apis:["setTimeout","Date"],now:100000});
  const {shortlistEditor,sourceTier}=await import("./sourceShortlist.ts");
  const editor=shortlistEditor({id:"one"});
  assert.ok(editor.save({...editor.value,enabled:true,tiers:[sourceTier("4K")]}));
  wait("bravo","charlie");
  try {
    await shortlistFilm(t);
    assert.match(host.textContent,/up to 5 seconds/);
    closeDetail();
    t.mock.timers.tick(5001);
    assert.equal(shortlistButton("fallback"),null);
    assert.equal(episodePlays.length,0);
  } finally {await finish("bravo","charlie");}
});

test("shortlist only accepts the reviewed URL, addon, index and file evidence",async t=>{
  await shortlistFilm(t);
  const {sourceShortlist}=await import("../views/sourceShortlist.ts");
  const {sourceMeasurements}=await import("./sourceShortlist.ts");
  const {getSettings}=await import("./settings.ts");
  for (const key of ["url","base","name","index","filename","bytes"]) {
    const stream={...direct("alpha"),behaviorHints:{filename:"Film.mp4",videoSize:2e9}};
    const group={base:"alpha",addon:"Test",streams:[stream]};
    const editor=sourceShortlist({id:"one"},sourceMeasurements());
    try {
      const view=editor.project({groups:[group],watch:stream,episode:null,loading:false,settings:getSettings(),
        allowed:()=>true,current:()=>true,host:()=>host});
      host.innerHTML=view.html;
      const press = task=>view.press(shortlistButton(task));
      press("open");
      if(!shortlistButton("review")) press("add");
      press("review");
      if(key==="url")stream.url=direct("bravo").url;
      if(key==="base")group.base="new";
      if(key==="name")stream.name+=" New";
      if(key==="index")group.streams.unshift(direct("bravo"));
      if(key==="filename")stream.behaviorHints.filename="another.mp4";
      if(key==="bytes")stream.behaviorHints.videoSize=3e9;
      assert.equal(press("play")==="redraw",true,key);
    } finally {editor.retire();}
  }
});

test("shortlist removes a row's estimate description when entering private playback",async t=>{
  await shortlistFilm(t);
  await shortlistPress("open");
  await shortlistPress("cost");
  const row=find(".stream");
  assert.match(row.getAttribute("aria-describedby"),/source-estimate/);
  await handleDetailClick(find('[data-action="private-playback"]'));
  assert.equal(row.querySelector("[data-shortlist-extra]"),null);
  assert.doesNotMatch(row.getAttribute("aria-describedby")??"",/source-estimate/);
});

test("Station controls use confirmed visible recents, fresh programmes and a single current installation", async t => {
  const { renderLive, loadLive, liveChannelLookup } = await import("../views/live.ts");
  const { parseRoute } = await import("./router.ts");
  const { LIVE_RECENTS_KEY } = await import("./liveGuide.ts");
  const old = { fetch, hash: location.hash, now: Date.now, timer: window.setTimeout };
  const detail = document.body.appendChild(document.createElement("section"));
  const stations = [make("East", "tv"), make("West", "tv")];
  const recent = LIVE_RECENTS_KEY + ".one";
  saved.delete(recent);
  t.after(() => {
    closeDetail(); detail.remove(); globalThis.fetch = old.fetch; location.hash = old.hash;
    Date.now = old.now; window.setTimeout = old.timer;
    for (const key of saved.keys()) if (key.endsWith(".stations") || key === recent) saved.delete(key);
  });
  window.setTimeout = () => 1;
  allow(stations);
  const start = Math.floor(old.now() / 1000) * 1000, calls = [];
  let now = start, title = "East station", number = 42, logo = "https://images.invalid/first";
  let rights = {}, programmeRights = {}, streamHeaders = {}, currentTitle = "Midday";
  Date.now = () => now;
  globalThis.episodePlays = [];
  globalThis.fetch = async url => {
    const { hostname, pathname } = new URL(url);
    const east = hostname.startsWith("east"), name = east ? title : "West station";
    const id = east ? "east" : "west", type = "tv";
    calls.push([hostname, pathname]);
    if (pathname.includes("/catalog/")) return Response.json({metas:[{id,type,name,rights,...(east && {channelNumber:number,logo})}]});
    if (pathname.includes("/meta/")) return guideReply(url, {id,type,name,rights,videos:[
      {id:"one",title:currentTitle,rights:programmeRights,released:new Date(start - 60000).toISOString()},
      {id:"two",title:"Weather",released:new Date(start + 60000).toISOString()},
      {id:"three",title:"Reports",released:new Date(start + 120000).toISOString()},
    ]});
    return Response.json({streams:[{name:"Station",rights,url:"https://media.invalid/" + id + ".m3u8"}]}, {headers:streamHeaders});
  };
  const guide = async (open = true) => {
    closeDetail();
    location.hash = "#/live";
    renderLive(host, stations); await loadLive(stations);
    click('[data-action="live-view"][data-view="channels"]');
    const routes = host.querySelectorAll('[aria-labelledby="live-all"] a').map(node => node.getAttribute("href"));
    if (!open) return routes;
    click('[data-action="live-view"][data-view="guide"]');
    await tick(); await tick();
    return routes;
  };
  const launch = async (address, id) => {
    closeDetail();
    location.hash = address;
    const route = parseRoute();
    const lookup = liveChannelLookup(route.type,route.id);
    await openDetail(detail, stations,route.type,route.id,null,lookup);
    await tick(); await tick();
    const row = detail.querySelectorAll('[data-action="play-stream"]').find(button =>
      button.dataset.url?.includes(id)) ?? detail.querySelector('[data-action="play-best"]');
    await handleDetailClick(row);
    const player = episodePlays.at(-1), url = "https://media.invalid/" + id + ".m3u8";
    player.onSourceOutcome(url, {kind:"played",width:1280,height:720});
    assert.equal(typeof player.livePanel, "function");
    assert.equal(player.livePanel(url + "?different"), undefined);
    return player.livePanel(url);
  };
  // Restrict stream replies to their own station, even though each installation accepts both IDs.
  const reply = fetch;
  let crossProvider = false;
  globalThis.fetch = async url => {
    const { hostname, pathname } = new URL(url);
    if (pathname.includes("/stream/") && (crossProvider ? hostname.startsWith("east") :
        !pathname.includes("/" + hostname.split(".")[0] + ".json"))) {
      calls.push([hostname, pathname]); return Response.json({ streams: [] });
    }
    return reply(url);
  };
  const [east, west] = await guide();
  const first = await launch(east,"east");
  assert.deepEqual(first.guide().recent, []);
  assert.equal(first.save({ language:"es", fit:"cover", delay:150 }), true);
  const snapshot = [...saved].filter(([k]) => k.endsWith(".stations"));
  assert.equal(snapshot.length, 1);
  assert.doesNotMatch(JSON.stringify(snapshot), /station\s|East|Midday|Weather|https|secret|media\.invalid|manifest|\bone\b/i);
  const second = await launch(west,"west");
  assert.deepEqual(second.read(), {});
  assert.equal(first.save({fit:"fill"}), false, "a retired player cannot change settings");
  const before = calls.length;
  const info = second.guide();
  assert.equal(info.label, "West station");
  assert.equal(info.now, "Midday");
  assert.equal(info.next, "Weather");
  assert.deepEqual(info.recent.map(row => row.label), ["East station"]);
  now += 61000;
  assert.equal(info.recent[0].open(), false, "programme changed while the button was visible");
  assert.equal(location.hash, west);
  assert.equal(second.guide().now, "Weather");
  assert.equal(second.guide().next, "Reports");
  now += 16 * 60000;
  assert.equal(second.guide().now, undefined);
  assert.equal(second.guide().next, undefined);
  const valid = second.guide().recent[0];
  assert.equal(valid.open(), true);
  assert.equal(valid.open(), false);
  assert.equal(location.hash, east);
  assert.equal(episodePlays.length, 2, "only a new explicit play can start a source");
  assert.equal(calls.length, before, "browsing and switching do not fetch or connect");
  const restored = await launch(east,"east");
  assert.deepEqual(restored.read(), { language:"es", fit:"cover", delay:150 });
  assert.ok(calls.slice(before).every(([host]) => host === "east.invalid"), "a switch cannot probe another provider");
  const stale = restored.guide().recent[0];
  allow([stations[0]]);
  assert.equal(stale.open(), false);
  assert.equal(restored.read(), undefined);
  allow(stations);
  title = "Replacement";
  const [replacement] = await guide();
  const changed = await launch(replacement, "east");
  assert.deepEqual(changed.read(), {}, "a recycled channel ID cannot inherit choices");
  const retired = changed.guide().recent[0];
  window.dispatchEvent(new Event("vortx:profile-changed"));
  assert.equal(retired.open(), false);
  assert.equal(changed.save({fit:"fill"}), false);
  const [fresh, follow] = await guide();
  const toggle = '[data-action="live-history"]';
  assert.equal(find(toggle)?.getAttribute("aria-pressed"), "true");
  click(toggle);
  assert.equal(find(toggle)?.getAttribute("aria-pressed"), "false");
  assert.equal(saved.has(recent), false, "switching off clears existing Live history");
  const disabled = await launch(fresh, "east");
  assert.equal(disabled.guide().enabled, false);
  assert.deepEqual(disabled.guide().recent, []);
  assert.equal(disabled.save({fit:"cover"}), false);
  assert.equal(saved.has(recent), false);
  assert.equal(disabled.history(true), true);
  assert.equal(saved.has(recent), false, "enabling does not backfill playback");
  const enabled = await launch(follow, "west");
  assert.equal(enabled.guide().enabled, true);
  assert.equal(JSON.parse(saved.get(recent)).length, 1);
  assert.equal(enabled.save({fit:"fill"}), true);
  assert.equal(enabled.history(true), true, "clear keeps the preference enabled");
  assert.deepEqual(enabled.read(), {});
  assert.equal(saved.has(recent), false);
  assert.equal(enabled.guide().enabled, true);
  const initial = await launch(fresh,"east");
  assert.deepEqual(initial.read(), {}, "all stations' old choices were purged");
  assert.equal(initial.save({fit:"fill"}),true);
  number++;
  const renumbered = await launch((await guide())[0],"east");
  assert.deepEqual(renumbered.read(),{}, "same-label station with a different number cannot inherit choices");
  assert.equal(renumbered.save({language:"es"}),true);
  logo = "https://images.invalid/replacement";
  const relabelled = await launch((await guide())[0],"east");
  assert.deepEqual(relabelled.read(),{}, "same-label station with a different logo cannot inherit choices");
  assert.doesNotMatch(JSON.stringify([...saved].filter(([k]) => k.endsWith(".stations"))), /images\.invalid|replacement/i);
  now = start;
  closeDetail();
  location.hash = "#/live";
  click('[data-action="live-view"][data-view="channels"]');
  const known = await launch((await guide(false))[0],"east");
  assert.equal(known.guide().now, "Midday", "ordinary channel launch can use exact detail programmes without showing the guide");
  assert.equal(known.guide().next, "Weather");
  assert.ok(known.history(true));
  crossProvider = true;
  const plays = episodePlays.length;
  const wrongProvider = await launch(east,"west");
  assert.equal(episodePlays.length, plays + 1);
  assert.equal(wrongProvider, undefined);
  assert.equal(saved.has(recent), false, "another provider cannot confirm this channel");
  crossProvider = false;
  rights = programmeRights = {allowRecording:false,multiview:false,allowPlayback:true};
  streamHeaders = {"X-No-Recording":"true","X-No-Multiview":"true"};
  const ordinary = await launch((await guide(false))[0],"east");
  assert.equal(ordinary?.guide()?.now, "Midday", "single-view programme labels do not require recording or multiview");
  programmeRights = {hidden:true};
  const censored = await launch((await guide())[0],"east");
  assert.equal(censored.guide().now, undefined);
  assert.equal(censored.guide().next, "Weather");
  streamHeaders = {"X-Private":"true"};
  assert.equal(await launch((await guide())[0],"east"),undefined);
  streamHeaders = {};
  rights = {hidden:true};
  assert.equal(await launch((await guide())[0],"east"),undefined);
  rights = programmeRights = {};
  currentTitle = "https://media.invalid/private";
  assert.equal((await launch((await guide())[0],"east")).guide().now,undefined);
  logo = "\ud800";
  assert.equal(await launch((await guide())[0],"east"),undefined, "invalid provider text must not break playback");
});

test("installed cards and ordering screen encoded credentials before adding direction markers", () => {
  const addon = make("Alpha");
  addon.manifest.name = "token&amp;#61;synthetic";
  allow([addon]);
  show([addon]);
  assert.doesNotMatch(host.textContent, /synthetic/);
  assert.doesNotMatch(find('[data-action="remove-addon"]').getAttribute("aria-label"), /synthetic/);
  for (const task of ["catalog", "stream", "search"]) {
    pick(task);
    assert.deepEqual(names(), ["Add-on"]);
  }
});

test("source list retry stays local while offline and never repeats a held remote press", async t => {
  const previous = navigator.onLine;
  t.after(() => { if (previous === undefined) delete navigator.onLine; else navigator.onLine = previous; });
  globalThis.episodePlays = [];
  streamReply = id => id === "alpha" ? new Response("private", { status: 429 }) : Response.json({ streams: [direct(id)] });
  await film();
  await handleDetailClick(find('[data-action="toggle-sources"]'));
  const issues = find(".stream-panel [data-provider-issues]");
  assert.ok(issues);
  assert.equal(host.querySelectorAll("[data-provider-issues]").length, 1);
  assert.match(issues.textContent, /rate limit.*wait/i);
  assert.doesNotMatch(issues.innerHTML, /private|secret-|https?:/i);
  const button = retrySource(0);
  const repeat = keydown("Enter", { repeat: true });
  button.dispatchEvent(repeat);
  assert.ok(repeat.defaultPrevented);
  navigator.onLine = false;
  button.focus();
  await handleDetailClick(button);
  assert.equal(document.activeElement, button);
  assert.match(issues.textContent, /offline/i);
  assert.deepEqual(streamHosts(), ["alpha", "bravo", "charlie"]);
  assert.equal(host.querySelectorAll(".stream").length, 2);
  navigator.onLine = true;
  window.dispatchEvent(new Event("online"));
  await tick();
  assert.equal(streamHosts().length, 3);
  streamReply = id => Response.json({ streams: [direct(id)] });
  await handleDetailClick(retrySource(0));
  assert.deepEqual(streamHosts(), ["alpha", "bravo", "charlie", "alpha"]);
  assert.equal(host.querySelectorAll(".stream").length, 3);
  assert.equal(find("[data-provider-issues]"), null);
});

test("an offline event cancels a provider retry and late success cannot consume a newer retry", async t => {
  globalThis.episodePlays = [];
  const original = globalThis.fetch, old = Promise.withResolvers(), latest = Promise.withResolvers();
  t.after(() => { globalThis.fetch = original; old.resolve(); latest.resolve(); });
  streamReply = id => id === "alpha" ? new Response("", { status: 503 }) : Response.json({ streams: [direct(id)] });
  await film();
  await handleDetailClick(find('[data-action="toggle-sources"]'));
  let signal, calls = 0;
  globalThis.fetch = async (url, init) => {
    if (!String(url).includes("/stream/")) return original(url, init);
    const first = ++calls === 1;
    if (first) signal = init.signal;
    await (first ? old : latest).promise;
    return Response.json({ streams: [{ ...direct("alpha"), name: first ? "STALE" : "Recovered" }] });
  };
  const prior = handleDetailClick(retrySource(0));
  assert.equal(calls, 1);
  window.dispatchEvent(new Event("offline"));
  assert.ok(signal.aborted);
  assert.match(retrySource(0).textContent, /Retry/);
  assert.equal(host.querySelectorAll(".stream").length, 2);
  window.dispatchEvent(new Event("online"));
  const next = handleDetailClick(retrySource(0));
  assert.equal(calls, 2);
  old.resolve();
  await prior;
  assert.match(retrySource(0).textContent, /Checking/);
  assert.doesNotMatch(host.textContent, /STALE/);
  await handleDetailClick(retrySource(0));
  assert.equal(calls, 2);
  latest.resolve();
  await next;
  assert.equal(retrySource(0), null);
  assert.match(host.textContent, /Recovered/);
  assert.deepEqual(host.querySelectorAll(".stream").map(row => row.dataset.base), base.map(addon => addon.transportUrl));
});

test("a provider retry cannot change episodes when metadata is updated in place", async () => {
  globalThis.episodePlays = [];
  streamReply = id => id === "alpha" ? new Response("", { status: 503 }) : Response.json({ streams: [direct(id, 1)] });
  await openDetail(host, base, "series", "tt123", null);
  await handleDetailClick(find('[data-action="open-episode"]'));
  await handleDetailClick(find('[data-action="play-best"]'));
  const current = episodePlays[0].browse.episode;
  assert.equal(current.id, "tt123:1:1");
  await handleDetailClick(find('[data-action="toggle-sources"]'));
  wait("alpha");
  streamReply = () => Response.json({ streams: [{ ...direct("stale", 1), name: "Stale episode" }] });
  const pendingRead = handleDetailClick(retrySource(0));
  assert.equal(streamHosts().length, 4);
  current.id = "tt123:1:2";
  await finish("alpha");
  await pendingRead;
  assert.doesNotMatch(host.textContent, /Stale episode/);
  assert.equal(episodePlays.length, 1);
});

for (const listing of ["opened", "preparing", "prepared"]) {
  for (const field of ["id", "season", "episode"]) {
    test("provider retry binds the " + listing + " episode's original " + field + " before the press", async () => {
      const failed = id => id === "alpha" ? new Response("", { status: 503 }) :
        Response.json({ streams: [direct(id, listing === "opened" ? 1 : 2)] });
      let target;
      if (listing === "opened") {
        globalThis.episodePlays = [];
        streamReply = failed;
        await openDetail(host, base, "series", "tt123", null);
        await handleDetailClick(find('[data-action="open-episode"]'));
        await handleDetailClick(find('[data-action="play-best"]'));
        target = episodePlays[0].browse.episode;
        await handleDetailClick(find('[data-action="toggle-sources"]'));
      } else {
        const play = await watchFirstEpisode();
        target = play.browse.item.videos[1];
        streamReply = failed;
        if (listing === "preparing") wait("alpha");
        play.onPrepareNextEpisode();
        await tick(); await tick();
        play.upNext.choose();
        if (listing === "preparing") await finish("alpha");
        await tick(); await tick();
      }
      const button = retrySource(0);
      assert.ok(button);
      const before = movieReads();
      assert.equal(before.length, 3);
      assert.ok(before.every(([, id]) => id === target.id));
      target[field] = field === "id" ? "tt123:1:3" : 3;
      streamReply = () => Response.json({ streams: [{ ...direct("wrong"), name: "Wrong episode" }] });
      await handleDetailClick(button);
      assert.deepEqual(movieReads(), before);
      assert.doesNotMatch(host.textContent, /Wrong episode/);
      assert.equal(episodePlays.length, 1);
    });
  }
}

test("provider retry binds the original movie video ID before the press", async () => {
  globalThis.episodePlays = [];
  customMeta = aliasMovie();
  streamReply = id => id === "alpha" ? new Response("", { status: 503 }) : Response.json({ streams: [direct(id)] });
  await openDetail(host, base, "movie", customMeta.id, null);
  await tick(); await tick();
  await handleDetailClick(find('[data-action="play-best"]'));
  const button = retrySource(0), before = movieReads();
  assert.equal(before.length, 3);
  assert.ok(button);
  episodePlays[0].browse.item.behaviorHints.defaultVideoId = "tt700002";
  await handleDetailClick(button);
  assert.deepEqual(movieReads(), before);
});

test("sign-out retires a pending provider retry and prevents a press on the old listing", async t => {
  const restore = restoreSearchStorage();
  t.after(async () => {
    restore();
    // A missing token after a storage event leaves the synthetic vault blocked.
    if (!saved.has(sessionKey)) await vault.clearSession();
  });
  saved.set(sessionKey, session("synthetic"));
  policyEvent(sessionKey);
  globalThis.episodePlays = [];
  streamReply = id => id === "alpha" ? new Response("", { status: 503 }) : Response.json({ streams: [direct(id)] });
  await film();
  await handleDetailClick(find('[data-action="toggle-sources"]'));
  const old = retrySource(0);
  assert.ok(old);
  wait("alpha");
  streamReply = () => Response.json({ streams: [{ ...direct("late"), name: "Prior session" }] });
  const pendingRead = handleDetailClick(old);
  assert.equal(streamHosts().length, 4);
  saved.delete(sessionKey);
  policyEvent(sessionKey);
  await finish("alpha");
  await pendingRead;
  await handleDetailClick(old);
  assert.doesNotMatch(host.textContent, /Prior session/);
  assert.equal(streamHosts().length, 4);
  assert.equal(episodePlays.length, 0);
});

test("Save data and mobile allow only the authorised focus metadata request", async t => {
  const f = await focusedMovie(t);
  try {
    f.point();
    await f.pass(800);
    assert.equal(f.calls.length, 1);
    localStorage.setItem("vortx.network-use.v1", "always");
    window.dispatchEvent(new Event("vortx:network-use"));
    f.link.type = "cellular";
    f.link.metered = true;
    f.link.dispatchEvent(new Event("change"));
    assert.equal(f.calls[0].options.signal.aborted, false);
    await f.pass(2100);
    f.point(1);
    await f.pass(800);
    assert.equal(f.calls.length, 2);
    assert.ok(f.calls.every(call => call.pathname.startsWith("/meta/movie/")));
  } finally { localStorage.removeItem("vortx.network-use.v1"); f.ready(); }
});

for (const mode of ["usual", "always"]) test(`focus lookup adopted by Detail survives a cross-tab network change to ${mode}`, async t => {
  const f = await focusedMovie(t);
  const key = "vortx.network-use.v1";
  t.after(() => saved.delete(key));
  f.focus();
  await f.pass(810);
  const opening = f.open();
  await tick();
  assert.equal(f.calls.length, 3);
  const signal = f.calls[0].options.signal;
  saved.set(key, mode);
  window.dispatchEvent(Object.assign(new Event("storage"), { key, newValue: mode, storageArea: localStorage }));
  await tick();
  const aborted = signal.aborted;
  f.ready();
  f.slow.resolve();
  await opening;
  await tick();
  assert.equal(aborted, false);
  assert.ok(find('[data-action="play-best"]'));
  assert.equal(f.calls.length, 3);
});

test("an incomplete series listing cannot hide a conflicting raw member from automatic Next", async () => {
  const { fetchStreams } = await import("./addon.ts");
  const first = direct("alpha", 1);
  for (const extra of [[], [{ ...first, name: {} }], [{ ...first, rarUrls: [] }]]) {
    streamReply = () => Response.json({ streams: [first, ...extra] });
    const [group] = await fetchStreams([A], "series", "tt123:1:1");
    assert.deepEqual(group.streams[0], first);
    assert.equal(!!group.incompleteIdentity, !!extra.length);
    if (extra.length) assert.equal(group.streams.filter(row => row.url).length, 1);
  }
});

test("desktop EOF consumes the fresh direct episode without opening the native torrent player", async t => {
  const location = globalThis.location, commands = [];
  globalThis.location = { ...location, origin: "https://web.vortx.tv" };
  globalThis.__TAURI__ = { core: { invoke: async command => commands.push(command) } };
  t.after(() => { delete globalThis.__TAURI__; globalThis.location = location; });
  const desktop = await import("./desktop.ts");
  assert.ok(desktop.isDesktop());
  globalThis.episodePlays = [];
  let reads = 0;
  const source = direct("alpha", 1);
  source.behaviorHints.bingeGroup = "torrentio|" + "a".repeat(40);
  source.url = "https://media.invalid/1001.mp4";
  streamReply = (id, path) => {
    if (id !== "alpha") return Response.json({ streams: [] });
    if (path.endsWith(":1.json")) return Response.json({ streams: [source] });
    const row = direct(++reads === 1 ? "old" : "new", 2);
    row.url = `https://media.invalid/${1001 + reads}.mp4`;
    row.name = row.name.replace("English ", "");
    row.behaviorHints.bingeGroup = "torrentio|" + "b".repeat(40);
    return Response.json({ streams: [row, { infoHash: "c".repeat(40), fileIdx: 0 }] });
  };
  await openDetail(host, base, "series", "tt123", null);
  await handleDetailClick(find('[data-action="open-episode"]'));
  await handleDetailClick(find('[data-action="play-best"]'));
  const [play] = episodePlays;
  play.onSourceOutcome(source.url, { kind: "played", width: 1920, height: 1080 });
  play.onMainEnglish?.(source.url, { width: 1920, height: 1080, current: () => true });
  play.onSourceMedia(source.url, { width: 1920, height: 1080, audio: ["en"], captions: [], seconds: 1200 });
  play.onNextEpisode("eof");
  await tick(); await tick();
  assert.equal(reads, 2);
  assert.deepEqual(episodePlays[1]?.fallbacks, ["https://media.invalid/1003.mp4"]);
  assert.deepEqual(commands, []);
});
