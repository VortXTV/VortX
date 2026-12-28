import { test } from "node:test";
import assert from "node:assert/strict";
import { stripTypeScriptTypes } from "node:module";
import { readFileSync } from "node:fs";
import { Storage } from "./auth-adoption.fixtures.mjs";
import { createFakeDom } from "./fixtures/fakeDom.mjs";

test("a direct Offline launch needs no manifests, account sync or desktop requests", async () => {
  const source = readFileSync(new URL("../main.ts", import.meta.url), "utf8");
  const boot = stripTypeScriptTypes(source.slice(source.indexOf("let addons: Addon[]"), source.indexOf("const APP_SHELL =")) +
    source.slice(source.indexOf("async function start()"), source.lastIndexOf("void start();")));
  const window = new EventTarget(), noop = () => {}, rendered = [], requested = [];
  const deps = {
    window, location: { hash:"#/offline" }, history:{}, APP_SHELL:"<main>", el:() => ({}),
    startServiceHealth:noop, startSessionAuthority:noop, sessionOwner:() => ({session:null,revision:0,mode:"guest"}),
    subscribe:noop, onSessionAuthority:noop, activeScope:() => "", setReleaseScope:noop, setReleaseAccount:noop,
    normalizeApproveEntry:noop, adoptWatchPath:noop, initLocalTheme:noop, initViewLayout:noop, dismissSplash:noop, wireGlobalClicks:noop,
    initSavedPosters:noop, bindFocusLookup:() => ({}), initCardMenu:noop, initTvPlatform:noop, startEpisodeAlerts:noop,
    initControllerInput:noop, ensureValidSession:async () => requested.push("session"), startAccountSync:() => requested.push("sync"),
    observeLiveStorage:noop, isDesktop:() => true, torrentsAvailable:() => false,
    primeTorrentServer:async () => { requested.push("desktop"); return false; },
    loadInstalledAddons:async () => { requested.push("addons"); return []; }, isPlayerOpen:() => false,
    parseRoute:() => ({name:deps.location.hash.slice(2)}), onRouteChange:fn => fn(deps.parseRoute()),
    renderRoute:route => rendered.push(route.name),
  };
  await Function(...Object.keys(deps), boot + "\nreturn start();")(...Object.values(deps));
  assert.deepEqual(rendered, ["offline"]);
  assert.deepEqual(requested, []);
  deps.location.hash = "#/library";
  window.dispatchEvent(new Event("hashchange"));
  await new Promise(resolve => setImmediate(resolve));
  assert.deepEqual(rendered, ["offline","library"]);
  assert.deepEqual(requested.sort(), ["addons","desktop","session","sync"]);
});

test("Library and Settings link to Offline only for supported media hosts", async () => {
  globalThis.HTMLElement = class {};
  globalThis.document = createFakeDom({ Base: HTMLElement }).document;
  document.documentElement.style = {setProperty(){},removeProperty(){}};
  document.querySelector = selector => document.documentElement.querySelector(selector);
  globalThis.window = new EventTarget();
  globalThis.isSecureContext = true;
  globalThis.location = {hash:"#/library", origin:"https://web.vortx.tv",search:""};
  globalThis.localStorage = new Storage();
  globalThis.sessionStorage = new Storage();
  globalThis.indexedDB = {open() { throw Error("unexpected access"); }};
  globalThis.fetch = () => assert.fail("unexpected request");
  (await import("./vault.ts")).startSessionAuthority();
  (await import("./profiles.ts")).profiles();
  const {renderLibrary,disposeLibrary} = await import("../views/library.ts");
  const {renderSettings,disposeSettingsHistory} = await import("../views/settings.ts");
  const host = document.body.appendChild(document.createElement("main"));
  for (const desktop of [false,true]) {
    if (desktop) globalThis.__TAURI__ = {core:{invoke:() => assert.fail("no shell required")}};
    renderLibrary(host);
    assert.ok(host.querySelector('a[href="#/offline"]'));
    disposeLibrary();
    renderSettings(host);
    assert.ok(host.querySelector('a[href="#/offline"]'));
    disposeSettingsHistory();
  }
  document.documentElement.classList.add("tv");
  renderSettings(host);
  assert.equal(host.querySelector('a[href="#/offline"]'),null);
  assert.match(host.querySelector("[data-offline-status]").textContent,/TV/);
  disposeSettingsHistory();
});
