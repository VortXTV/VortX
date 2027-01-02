import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { stripTypeScriptTypes } from "node:module";
import { createFakeDom } from "./fixtures/fakeDom.mjs";

// Execute the actual entry-point state, reload helper and receiving listeners. Transport, route
// rendering and browser startup are injected boundaries; no account or network is used here.
const source = readFileSync(new URL("../main.ts", import.meta.url), "utf8");
function sourcePart(start, end) {
  const offset = source.indexOf(start);
  const limit = source.indexOf(end, offset);
  assert.ok(offset >= 0 && limit > offset, "production extraction markers remain exact");
  assert.equal(source.indexOf(start, offset + start.length), -1, "production start marker remains unique");
  return source.slice(offset, limit);
}
const production = stripTypeScriptTypes([
  sourcePart("let addons: Addon[] = [];", "const APP_SHELL ="),
  sourcePart("function mainHost(): HTMLElement", "/** Update the shell background"),
  sourcePart("async function reloadAddonsAndRender(", "/** Wire the search box:"),
  sourcePart('  window.addEventListener("vortx:addons-changed",', "  // Validate the token"),
].join("\n"), { mode: "strip" });

class ProfileSyncEvent extends Event {
  constructor(fromSync) {
    super("vortx:profile-changed");
    this.detail = { fromSync };
  }
}

function environment() {
  let profile = "A", playerOpen = false, parseCalls = 0, application, accountChanged;
  let route = "home", closedPlayer = 0, clearedDetail = 0;
  let owner = { revision: 0, session: null, mode: "guest" };
  const requests = [], renders = [], listeners = new Map(), releaseAccounts = [], replaced = [], searchDisposals = [];
  const window = { addEventListener(type, listener) {
    assert.equal(listeners.has(type), false, `duplicate receiver: ${type}`);
    listeners.set(type, listener);
  } };
  function loadInstalledAddons() {
    let resolve;
    const promise = new Promise((done) => { resolve = done; });
    requests.push({ profile, promise, resolve });
    return promise;
  }
  const player = {}, observers = new Set();
  const main = createFakeDom().document.createElement("main");
  const bindings = {
    window, CustomEvent: ProfileSyncEvent, loadInstalledAddons,
    el: id => { if (id === "main") return main; assert.equal(id, "player"); return player; },
    MutationObserver: class {
      constructor(onChange) { this.callback = onChange; }
      observe(element, options) {
        assert.equal(element, player);
        assert.deepEqual(options.attributeFilter, ["aria-hidden"]);
        observers.add(this.callback);
      }
      disconnect() { observers.delete(this.callback); }
    },
    isPlayerOpen: () => playerOpen,
    disposeSearch: clearVisible => searchDisposals.push(clearVisible),
    parseRoute: () => { parseCalls++; return typeof route === "string" ? { name: route } : route; },
    replaceRoute: route => replaced.push(route),
    sessionOwner: () => owner,
    setReleaseAccount: (id) => releaseAccounts.push(id),
    subscribe: (listener) => { accountChanged = listener; listener(owner.session); },
    closePlayer: () => { closedPlayer++; playerOpen = false; },
    setDetailVisible: (visible) => { assert.equal(visible, false); clearedDetail++; },
    renderRoute: async (route) => { renders.push({ route, addons: application.readAddons() }); },
    renderLibrary: () => assert.fail("unrelated watchlist receiver must not run"),
  };
  application = Function(...Object.keys(bindings), production +
    "\nreturn { readAddons: () => addons, generation: () => addonReloadGeneration };"
  )(...Object.values(bindings));
  function dispatch(event) {
    const listener = listeners.get(event.type);
    assert.equal(typeof listener, "function", `production receiver is registered: ${event.type}`);
    listener(event);
  }
  return {
    requests, renders, application, releaseAccounts, replaced, searchDisposals, main,
    setProfile: (value) => { profile = value; },
    setPlayerOpen: (value) => { playerOpen = value; },
    flushPlayerChanges: () => { for (const callback of [...observers]) callback(); },
    setRoute: (value) => { route = value; },
    setAccount: (session, mode = "persisted") => {
      owner = { revision: owner.revision + 1, session, mode };
      accountChanged(session);
    },
    closedPlayer: () => closedPlayer,
    clearedDetail: () => clearedDetail,
    parseCalls: () => parseCalls,
    profileChanged: (fromSync) => dispatch(typeof fromSync === "boolean"
      ? new ProfileSyncEvent(fromSync) : new Event("vortx:profile-changed")),
    addonsChanged: () => dispatch(new Event("vortx:addons-changed")),
    async finishLoad(index, addons) {
      const request = requests[index];
      assert.ok(request, `requested load ${index} exists`);
      request.resolve(addons);
      await request.promise;
      await Promise.resolve(); // let the real helper publish and complete its awaited render
    },
  };
}
const catalog = (id) => [{ transportUrl: `https://${id}.example.invalid/manifest.json`, manifest: { id } }];

test("a local profile change reloads that profile's add-ons before rendering", async () => {
  const env = environment(), a = catalog("a"), b = catalog("b");
  env.addonsChanged();
  await env.finishLoad(0, a);
  assert.equal(env.renders[0].addons, a);
  env.setProfile("B");
  env.profileChanged(); // setActiveProfile emits a plain Event, not a fromSync CustomEvent
  assert.equal(env.requests.length, 2, "profile selection requests fresh installed add-ons");
  assert.equal(env.requests[1].profile, "B");
  assert.equal(env.renders.length, 1, "old profile catalogs are not re-rendered while B loads");
  assert.equal(env.application.readAddons(), a);
  await env.finishLoad(1, b);
  assert.equal(env.application.readAddons(), b);
  assert.deepEqual(env.renders, [
    { route: { name: "home" }, addons: a },
    { route: { name: "home" }, addons: b },
  ]);
});

test("a slow A reload cannot overwrite or render after a newer B profile reload", async () => {
  const env = environment(), a = catalog("a"), b = catalog("b");
  env.profileChanged();
  env.setProfile("B");
  env.profileChanged();
  assert.deepEqual(env.requests.map((request) => request.profile), ["A", "B"]);
  assert.equal(env.application.generation(), 2);
  await env.finishLoad(1, b);
  assert.deepEqual(env.renders, [{ route: { name: "home" }, addons: b }]);
  await env.finishLoad(0, a);
  assert.equal(env.application.readAddons(), b);
  assert.deepEqual(env.renders, [{ route: { name: "home" }, addons: b }]);
});

test("only a live-sync profile notification during playback takes the early return", async () => {
  const env = environment(), b = catalog("b"), c = catalog("c");
  env.setPlayerOpen(true);
  env.profileChanged(true);
  assert.equal(env.requests.length, 0);
  assert.equal(env.application.generation(), 0);
  assert.equal(env.parseCalls(), 0);
  assert.equal(env.renders.length, 0);
  env.setProfile("B");
  env.profileChanged();
  assert.equal(env.requests.length, 1, "a local notification is not swallowed during playback");
  await env.finishLoad(0, b);
  assert.equal(env.renders[0].addons, b);
  env.setPlayerOpen(false);
  env.setProfile("C");
  env.profileChanged(true);
  assert.equal(env.requests.length, 2, "idle sync notifications still reload the new profile");
  await env.finishLoad(1, c);
  assert.equal(env.renders[1].addons, c);
});

test("multiple same-viewer syncs redraw once after the player closes, never during a handoff", async () => {
  const env = environment(), list = catalog("after");
  env.setPlayerOpen(true);
  env.profileChanged(true);
  env.profileChanged(true);
  env.setPlayerOpen(false);
  env.setPlayerOpen(true);
  env.flushPlayerChanges();
  assert.equal(env.requests.length, 0);
  env.setPlayerOpen(false);
  env.flushPlayerChanges();
  env.flushPlayerChanges();
  assert.equal(env.requests.length, 1);
  await env.finishLoad(0, list);
  assert.deepEqual(env.renders, [{ route: { name:"home" }, addons:list }]);
});

test("add-ons notifications refresh the cache but preserve an open player", async () => {
  const env = environment(), a = catalog("a"), b = catalog("b");
  env.setPlayerOpen(true);
  env.addonsChanged();
  assert.equal(env.requests.length, 1);
  await env.finishLoad(0, a);
  assert.equal(env.application.readAddons(), a, "background sync still refreshes installed add-ons");
  assert.equal(env.parseCalls(), 0);
  assert.equal(env.renders.length, 0, "preservePlayback=true prevents the route from closing playback");
  env.setPlayerOpen(false);
  env.addonsChanged();
  await env.finishLoad(1, b);
  assert.equal(env.application.readAddons(), b);
  assert.deepEqual(env.renders, [{ route: { name: "home" }, addons: b }]);
});

test("an add-ons reload checks playback when it completes, not when it starts", async () => {
  const env = environment(), a = catalog("a");
  env.setPlayerOpen(true);
  env.addonsChanged();
  assert.equal(env.requests.length, 1);
  assert.equal(env.renders.length, 0);
  env.setPlayerOpen(false);
  await env.finishLoad(0, a);
  assert.deepEqual(env.renders, [{ route: { name: "home" }, addons: a }]);
});

test("overlapping Home syncs keep space for the withdrawn posters until the current reload finishes", async () => {
  const env = environment(), host = env.main, layout = new Map();
  host.innerHTML = '<div class="board"><div id="featured"></div><div id="home-viewing"><a class="poster"></a></div></div>';
  host.querySelector(".board").offsetHeight = 640;
  host.style.setProperty = (name, value) => layout.set(name, value);
  host.style.removeProperty = name => layout.delete(name);
  env.addonsChanged();
  assert.equal(host.classList.contains("home-refresh"), true);
  assert.equal(layout.get("--previous-board-height"), "640px");
  host.querySelector(".board").offsetHeight = 300;
  env.profileChanged(true);
  await env.finishLoad(0, catalog("stale"));
  assert.equal(env.renders.length, 0);
  assert.equal(host.classList.contains("home-refresh"), true);
  assert.equal(layout.get("--previous-board-height"), "640px");
  await env.finishLoad(1, catalog("current"));
  assert.equal(env.renders.length, 1);
  assert.equal(host.classList.contains("home-refresh"), false);
  assert.equal(layout.size, 0);
});


test("retiring an account clears displayed add-ons and fences its outstanding load", async () => {
  const env = environment(), a = catalog("old"), b = catalog("new");
  env.setAccount({ account: { id: "a" }, dataKey: new Uint8Array(32).fill(1) });
  await env.finishLoad(0, a);
  env.addonsChanged(); // An old update is still pending.
  env.setPlayerOpen(true);
  env.setAccount({ account: { id: "b" }, dataKey: new Uint8Array(32).fill(2) });
  assert.deepEqual(env.application.readAddons(), []);
  assert.equal(env.closedPlayer(), 1);
  assert.equal(env.clearedDetail(), 2);
  await env.finishLoad(1, a);
  assert.deepEqual(env.application.readAddons(), []);
  await env.finishLoad(2, b);
  assert.equal(env.application.readAddons(), b);
  assert.deepEqual(env.releaseAccounts, ["a", "b"], "the release memory follows every account change");
});

test("sync notifications cannot recreate a pending sign-in or approval surface", async () => {
  const env = environment(), a = catalog("sync");
  env.setRoute("login");
  env.profileChanged(true);
  await env.finishLoad(0, a);
  env.setRoute("approve");
  env.addonsChanged();
  await env.finishLoad(1, a);
  assert.equal(env.application.readAddons(), a);
  assert.deepEqual(env.renders, []);
});

test("Search choices never replay a previous viewer's query on an account or installation reload", async () => {
  const env = environment();
  env.setRoute({ name: "search", query: "earlier" });
  env.profileChanged();
  assert.deepEqual(env.searchDisposals, [true], "clear before the first manifest returns");
  await env.finishLoad(0, catalog("profile"));
  env.addonsChanged();
  await env.finishLoad(1, catalog("new-install"));
  const blank = { name: "search", query: "" };
  assert.deepEqual(env.replaced, [blank, blank]);
  assert.deepEqual(env.renders.map(render => render.route), [blank, blank]);
});
