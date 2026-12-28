import assert from "node:assert/strict";
import { test } from "node:test";
import { registerHooks } from "node:module";
import { setMaxListeners } from "node:events";
import { deferred, fresh, seedOwned, session, storageEvent } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

// Exercise the shared browser, desktop and packaged TV client without a provider or native player.
registerHooks({ resolve(specifier, context, next) {
  let stub;
  if (context.parentURL?.includes("/views/settings.ts")) {
    if (specifier === "../lib/account") stub = "export const currentSession=()=>null, accountSyncStatus=()=>({}), signOut=()=>{}, retryAccountSync=()=>{};";
    if (specifier === "../lib/controllerInput") stub = "export const connectedControllerFamily=()=>null;";
  }
  if (context.parentURL?.includes("/views/mdblistLists.ts") && specifier === "./board") {
    stub = "export const posterCard=()=>'';";
  }
  if (context.parentURL?.includes("/lib/tvnav.ts") && ["./player", "./playerControls"].includes(specifier)) {
    stub = "export const isPlayerOpen=()=>false, dismissPlayerSurface=()=>false, close=()=>{}, hidePlayerControls=()=>false;";
  }
  if (stub) return { url: "data:text/javascript," + encodeURIComponent(stub), shortCircuit: true };
  return next(specifier, context);
} });

const roster = "vortx.web.profiles.v1", selected = "vortx.web.activeProfile.v1";
const origin = "https://private.invalid/secret-token/manifest.json";
const manifest = { id: "sensitive", name: "Private supplier", resources: ["stream"] };
const addon = { transportUrl: origin, manifest };
const flush = () => new Promise(resolve => setImmediate(resolve));
const storage = key => window.dispatchEvent(Object.assign(new Event("storage"), { key }));

async function screen(t, options = {}) {
  t.mock.timers.enable({ apis: ["Date", "setTimeout"], now: 1800000000000 });
  const f = await fresh();
  setMaxListeners(50, window);
  globalThis.HTMLElement = class {};
  globalThis.document = createFakeDom({ Base: HTMLElement }).document;
  document.documentElement.style = { setProperty() {}, removeProperty() {} };
  document.documentElement.classList.toggle("tv", !!options.tv);
  location.hash = "#/settings";
  f.local.values.set(roster, JSON.stringify([
    { id: "one", name: "Owner", avatar: "A", look: {}, ...options.profile },
    { id: "two", name: "Other", avatar: "B", look: {} },
  ]));
  f.local.values.set(selected, "one");
  f.local.values.set("vortx.web.addons.v1", JSON.stringify([origin]));
  f.local.values.set("vortx.web.settings.v1", JSON.stringify({ mdblistKey: "private-key" }));
  if (options.signedIn) seedOwned(session("private-owner"));
  f.vault.startSessionAuthority();
  const profiles = await import("./profiles.ts" + f.query);
  const store = await import("./store.ts" + f.query);
  const addons = await import("./addon.ts" + f.query);
  const mdb = await import("./mdblist.ts" + f.query);
  const { renderSettings, disposeSettingsHistory } = await import("../views/settings.ts" + f.query);
  const host = document.body.appendChild(document.createElement("main"));
  host.id = "main";
  const get = selector => host.querySelector(selector);
  const render = () => renderSettings(host);
  const open = () => { get("[data-health-open]").click(); return get("#service-health"); };
  const read = service => get('[data-health-value="' + service + '"]')?.textContent;
  let calls = 0;
  const respond = reply => { globalThis.fetch = (...args) => { calls++; return reply(...args); }; };
  respond(async () => { throw Error("unexpected transport"); });
  const { startServiceHealth } = await import("../views/serviceHealth.ts" + f.query);
  startServiceHealth();
  t.after(disposeSettingsHistory);
  return { ...f, get, render, open, read, host, store, addons, profiles, mdb, respond, calls: () => calls };
}

test("Settings displays only aggregate validated readiness and measured responses, without issuing a check", async t => {
  const f = await screen(t);
  f.respond(async url => Response.json(url === origin ? manifest : { name: "Missing id" }));
  assert.equal((await f.store.loadInstalledAddons()).length, 1);
  assert.equal(f.calls(), 2);
  const writes = f.local.writes.length;
  f.render();
  const search = f.get("#settings-search");
  search.value = "debrid health";
  search.dispatchEvent(new FakeEvent("input"));
  assert.equal(f.get('[data-section="service-health"]').hidden, false);
  const panel = f.open();
  assert.equal(panel.hidden, false);
  assert.equal(document.activeElement, f.get("[data-health-close]"));
  assert.match(f.read("readiness"), /1 of 2 ready.*\d+ ms/);
  assert.match(f.read("addons"), /Responded/);
  assert.match(f.read("mdblist"), /Unknown/);
  assert.match(f.read("account"), /Signed out/);
  assert.match(f.read("trackers"), /Unsupported/);
  assert.match(f.read("debrid"), /Unsupported/);
  assert.doesNotMatch(panel.innerHTML, /private\.invalid|secret-token|Private supplier|private-key|sensitive|Missing id/);
  navigator.onLine = false;
  window.dispatchEvent(new Event("offline"));
  assert.match(panel.textContent, /No network connection/);
  assert.match(f.read("readiness"), /1 of 2 ready/);
  navigator.onLine = true;
  window.dispatchEvent(new Event("online"));
  assert.doesNotMatch(panel.textContent, /No network connection/);
  t.mock.timers.tick(15 * 60_000);
  assert.match(f.read("readiness"), /History expired/);
  assert.doesNotMatch(f.read("readiness"), /1 of 2|ms/);
  assert.equal(f.calls(), 2);
  assert.equal(f.local.writes.length, writes);
});

test("Live add-on and MDBList results distinguish rejection, quota and timed out requests without guessing outages", async t => {
  const f = await screen(t);
  f.render();
  const panel = f.open();
  for (const [status, text] of [[401, "Authentication required"], [403, "Blocked"], [408, "Timed out"],
    [429, "Rate limited"], [503, "Service error"], [504, "Timed out"], [404, "Request failed"]]) {
    f.respond(async () => new Response("private-key", { status }));
    await f.addons.fetchStreams([addon], "movie", "secret-title");
    assert.match(f.read("addons"), new RegExp(text));
    assert.doesNotMatch(panel.textContent, /secret-title|private-key|outage|credentials expired/i);
  }
  f.respond(async () => Response.json({ error: "daily limit" }, { status: 429 }));
  await f.mdb.fetchMyLists("private-key");
  assert.match(f.read("mdblist"), /Daily quota used/);
  f.respond(async () => Response.json({}, { status: 429 }));
  await f.mdb.fetchMyLists("private-key");
  assert.match(f.read("mdblist"), /Rate limited/);
  f.respond(async () => Response.json({ ratings: [] }));
  await f.mdb.fetchRatings("tt100", "movie", "private-key");
  assert.match(f.read("mdblist"), /Responded/);
  f.respond(() => new Promise(() => {}));
  const pending = f.mdb.fetchMyLists("private-key");
  t.mock.timers.tick(f.mdb.MDBLIST_REQUEST_TIMEOUT_MS);
  await pending;
  assert.match(f.read("mdblist"), /Timed out/);
  f.respond(async () => { throw new TypeError("private-key"); });
  await f.addons.fetchStreams([addon], "movie", "secret-title");
  assert.match(f.read("addons"), /No response/);
  assert.doesNotMatch(panel.textContent, /private-key/);
  assert.equal(f.calls(), 12);
});

test("Cancelled requests, older completions, cleared history and retired owners cannot repaint a live panel", async t => {
  const f = await screen(t);
  f.render();
  const panel = f.open();
  const pending = deferred();
  f.respond(() => pending.promise);
  const first = f.addons.fetchStreams([addon], "movie", "older");
  f.respond(async () => new Response("", { status: 403 }));
  await f.addons.fetchStreams([addon], "movie", "latest");
  pending.resolve(Response.json({ streams: [] }));
  await first;
  assert.match(f.read("addons"), /Blocked/);
  const abort = new AbortController();
  f.respond((_, { signal }) => new Promise((_, reject) => signal.addEventListener("abort", () => reject(signal.reason))));
  const cancelled = f.addons.fetchStreams([addon], "movie", "cancel", { current: () => true, signal: abort.signal });
  abort.abort();
  await cancelled;
  assert.match(f.read("addons"), /Blocked/);
  const later = deferred();
  f.respond(() => later.promise);
  const inflight = f.store.loadInstalledAddons();
  const clear = f.get("[data-health-clear]");
  clear.focus();
  clear.click();
  assert.equal(document.activeElement, clear);
  later.resolve(new Response("", { status: 401 }));
  await inflight;
  assert.match(f.read("addons"), /Unknown/);
  assert.match(f.read("readiness"), /Unknown/);
  assert.match(panel.textContent, /cleared/);
  const old = deferred();
  f.respond(() => old.promise);
  const request = f.mdb.fetchMyLists("private-key");
  f.profiles.setActiveProfile("two");
  f.profiles.setActiveProfile("one");
  old.resolve(Response.json([], { status: 200 }));
  await request;
  assert.equal(panel.hidden, true);
  f.render();
  f.open();
  assert.match(f.read("mdblist"), /Unknown/);
  f.respond(async () => Response.json([], { status: 200 }));
  await f.mdb.fetchMyLists("private-key");
  clear.click();
  assert.match(f.read("mdblist"), /Responded/);
  f.local.values.set(selected, "two");
  storage(selected);
  assert.equal(f.get("#service-health").hidden, true);
  f.render();
  f.open();
  assert.match(f.read("mdblist"), /Unknown/);
});

test("Changing the MDBList key retires outstanding results without affecting add-on evidence", async t => {
  const f = await screen(t);
  f.render();
  f.open();
  f.respond(async () => Response.json({ streams: [] }));
  await f.addons.fetchStreams([addon], "movie", "other");
  const pending = deferred();
  f.respond(() => pending.promise);
  const request = f.mdb.fetchMyLists("private-key");
  const settings = await import("./settings.ts" + f.query);
  settings.updateSettings({ mdblistKey: "replacement" });
  pending.resolve(new Response("", { status: 401 }));
  await request;
  assert.match(f.read("mdblist"), /Unknown/);
  assert.match(f.read("addons"), /Responded/);
});

test("Signed-in authority loss removes evidence immediately and protected profiles expose no controls", async t => {
  const f = await screen(t, { signedIn: true });
  f.render();
  const panel = f.open();
  assert.match(f.read("account"), /Signed in/);
  f.respond(async () => Response.json([]));
  await f.mdb.fetchMyLists("private-key");
  assert.match(f.read("mdblist"), /Responded/);
  seedOwned(session("different"));
  storageEvent();
  assert.equal(panel.hidden, true);
  assert.doesNotMatch(panel.textContent, /Responded|Signed in/);
  await flush();
});

for (const profile of [{ kids: true }, { restricted: true }]) test("No service history for " + Object.keys(profile)[0], async t => {
  const f = await screen(t, { profile });
  f.render();
  assert.equal(f.get("[data-health-open]"), null);
  assert.equal(f.get('[data-section="integrations"]'), null);
});

test("TV Back and Escape close details before leaving Settings and disposal detaches live updates", async t => {
  const f = await screen(t, { tv: true });
  const { controllerNavigate } = await import("./tvnav.ts" + f.query);
  const { disposeSettingsHistory } = await import("../views/settings.ts" + f.query);
  f.render();
  const panel = f.open();
  assert.equal(controllerNavigate("back"), true);
  assert.equal(panel.hidden, true);
  assert.equal(document.activeElement, f.get("[data-health-open]"));
  f.open();
  const escape = keydown("Escape");
  f.get("[data-health-close]").dispatchEvent(escape);
  assert.equal(escape.defaultPrevented, true);
  assert.equal(panel.hidden, true);
  assert.equal(document.activeElement, f.get("[data-health-open]"));
  f.open();
  disposeSettingsHistory();
  assert.equal(panel.hidden, true);
  navigator.onLine = false;
  window.dispatchEvent(new Event("offline"));
  assert.doesNotMatch(panel.textContent, /No network connection/);
  assert.equal(f.calls(), 0);
});

test("A blocked profile or an unannounced owner change cannot leave the previous results exposed", async t => {
  const f = await screen(t, { signedIn: true });
  f.render();
  const panel = f.open();
  f.respond(async () => Response.json([]));
  await f.mdb.fetchMyLists("private-key");
  assert.match(panel.textContent, /Responded/);
  f.store.blockNativeAccountProjection("account.private-owner");
  assert.equal(panel.hidden, true);
  assert.doesNotMatch(panel.textContent, /Responded/);
  f.store.setNativeAccountProjection(null);
  f.render();
  f.open();
  assert.match(f.read("mdblist"), /Unknown/);
  await f.mdb.fetchMyLists("private-key");
  f.local.values.set(selected, "two");
  f.get("[data-health-clear]").click();
  assert.equal(f.get("#service-health").hidden, true);
  assert.doesNotMatch(f.get("#service-health").textContent, /Responded/);
});

test("Restoring this page starts clean, without leaving a dead Settings button or issuing a check", async t => {
  const f = await screen(t);
  f.render();
  const panel = f.open();
  f.respond(async () => Response.json([]));
  await f.mdb.fetchMyLists("private-key");
  assert.match(f.read("mdblist"), /Responded/);
  window.dispatchEvent(Object.assign(new Event("pagehide"), { persisted: true }));
  assert.equal(panel.hidden, true);
  window.dispatchEvent(Object.assign(new Event("pageshow"), { persisted: true }));
  assert.equal(f.get("[data-health-open]").disabled, false);
  f.open();
  assert.match(f.read("mdblist"), /Unknown/);
  assert.equal(f.calls(), 1);
});

test("A failed installation stays explained when a different manifest answers successfully", async t => {
  const f = await screen(t);
  f.respond(async url => url === origin ? Response.json(manifest) : new Response("", { status: 403 }));
  await f.store.loadInstalledAddons();
  f.render();
  f.open();
  assert.match(f.read("readiness"), /1 of 2 ready.*Blocked/);
  assert.match(f.read("addons"), /Responded/);
  assert.equal(f.calls(), 2);
});

test("An explicit exhausted daily allowance distinguishes a ratings limit from a temporary refusal", async t => {
  const f = await screen(t);
  f.render();
  f.open();
  f.respond(async () => new Response("", { status: 429, headers: { "X-RateLimit-Remaining": "0" } }));
  await f.mdb.fetchRatings("tt101", "movie", "private-key");
  assert.match(f.read("mdblist"), /Daily quota used/);
  f.respond(async () => new Response("", { status: 429 }));
  await f.mdb.fetchRatings("tt101", "movie", "private-key");
  assert.match(f.read("mdblist"), /Rate limited/);
  assert.equal(f.calls(), 2);
});

test("A successful last MDBList request consumes the daily quota, without masking higher-priority failures", async t => {
  const f = await screen(t);
  f.render();
  f.open();
  const headers = { "X-RateLimit-Remaining": "0" };
  f.respond(async () => Response.json({ ratings: [{ source: "imdb", value: 8 }] }, { headers }));
  assert.deepEqual(await f.mdb.fetchRatings("tt111", "movie", "private-key"), { imdb: 8 });
  assert.match(f.read("mdblist"), /Daily quota used/);
  for (const [status, message] of [[401, /Authentication required/], [403, /Blocked/], [503, /Service error/]]) {
    f.respond(async () => new Response("", { status, headers }));
    await f.mdb.fetchMyLists("private-key");
    assert.match(f.read("mdblist"), message);
  }
  f.respond(async () => Response.json([], { headers }));
  const lists = await f.mdb.fetchMyLists("private-key");
  assert.equal(lists.value.quota.remaining, 0);
  assert.match(f.read("mdblist"), /Daily quota used/);
  f.respond(async () => Response.json([], { headers: { "X-RateLimit-Remaining": "0.5" } }));
  await f.mdb.fetchMyLists("private-key");
  assert.match(f.read("mdblist"), /Responded/);
  assert.equal(f.calls(), 6);
});

test("Only status changes are announced live, and the clear confirmation retires when a reply arrives", async t => {
  const f = await screen(t);
  f.render();
  f.open();
  f.get("[data-health-clear]").click();
  let now = 100;
  t.mock.method(performance, "now", () => now);
  f.respond(async () => { now += 126; return Response.json([]); });
  await f.mdb.fetchMyLists("private-key");
  assert.match(f.read("mdblist"), /Responded · 126 ms · Just now/);
  const live = f.get('[data-health-value="mdblist"] [aria-live="polite"]');
  assert.ok(live);
  assert.equal(live.textContent, "Responded");
  assert.equal(f.get("[data-health-status]").textContent, "");
  t.mock.timers.tick(60_000);
  assert.match(f.read("mdblist"), /1 minute ago/);
  assert.equal(live.textContent, "Responded");
  t.mock.timers.tick(14 * 60_000);
  assert.equal(live.textContent, "History expired");
});

test("Both packaged TV remote Back codes return to the health button", async t => {
  const f = await screen(t, { tv: true });
  window.webOS = {};
  globalThis.MutationObserver = class { observe() {} };
  globalThis.requestAnimationFrame = () => 1;
  const { initTvPlatform } = await import("./tvnav.ts" + f.query);
  f.render();
  initTvPlatform();
  const toggle = f.get("[data-health-open]");
  for (const keyCode of [461, 10009]) {
    toggle.focus();
    toggle.dispatchEvent(keydown("Enter"));
    assert.equal(document.activeElement, f.get("[data-health-close]"));
    const held = keydown("Unidentified", { keyCode, repeat: true });
    document.activeElement.dispatchEvent(held);
    assert.equal(f.get("#service-health").hidden, false);
    const back = keydown("Unidentified", { keyCode });
    document.activeElement.dispatchEvent(back);
    assert.equal(back.defaultPrevented, true);
    assert.equal(f.get("#service-health").hidden, true);
    assert.equal(document.activeElement, toggle);
  }
  assert.equal(f.calls(), 0);
});

test("Retired add-on listings cannot report late failures without an abort signal", async t => {
  const f = await screen(t);
  f.render();
  f.open();
  const pending = deferred();
  let current = true;
  f.respond(() => pending.promise);
  const request = f.addons.fetchStreams([addon], "movie", "retired", { current: () => current });
  current = false;
  pending.reject(new TypeError("private reason"));
  assert.deepEqual(await request, []);
  assert.equal(f.read("addons"), "Unknown");
});

test("Stale list pages cannot replace a newer viewer decision with a late status", async t => {
  const f = await screen(t);
  f.render();
  f.open();
  const pending = deferred();
  let current = true;
  const request = f.mdb.fetchListItems(1, "private-key", 10, () => pending.promise, () => current);
  current = false;
  pending.resolve(new Response("", { status: 403 }));
  assert.equal((await request).failure, "forbidden");
  assert.equal(f.read("mdblist"), "Unknown");
});

test("The desktop shell presents the same local evidence without invoking the bridge", async t => {
  const f = await screen(t);
  let calls = 0;
  location.origin = "https://web.vortx.tv";
  globalThis.__TAURI__ = { core: { invoke: () => { calls++; throw Error("unexpected native request"); } } };
  t.after(() => { delete globalThis.__TAURI__; });
  assert.equal((await import("./desktop.ts" + f.query)).isDesktop(), true);
  f.render();
  const before = calls;
  f.open();
  assert.match(f.read("trackers"), /Unsupported/);
  assert.match(f.read("debrid"), /Unsupported/);
  f.get("[data-health-clear]").click();
  f.get("[data-health-close]").click();
  assert.equal(calls, before);
  assert.equal(f.calls(), 0);
});

for (const kind of ["list pages", "stream fallback", "metadata fallback"]) {
  test("Clearing during " + kind + " retires the entire read without cancelling normal results", async t => {
    const f = await screen(t);
    f.render();
    f.open();
    const first = deferred();
    const meta = { type: "movie", id: "opaque", name: "Sample" };
    const sources = [addon, { transportUrl: "https://second.invalid/manifest.json" }].map(source =>
      ({ ...source, manifest: { ...manifest, resources: ["meta"] } }));
    let calls = 0;
    f.respond(async () => {
      if (++calls === 1) return first.promise;
      return Response.json({ items: [], meta, streams: [] });
    });
    const request = kind === "list pages" ? f.mdb.fetchListItems(1, "private-key", 10) :
      kind === "stream fallback" ? f.addons.fetchStreams([addon], "movie", "opaque", { movieVideoID: "alternate", current: () => true }) :
      f.addons.fetchMeta(sources, "movie", "opaque");
    f.get("[data-health-clear]").click();
    first.resolve(Response.json({ items: [], next_cursor: "next", streams: [] }));
    const result = await request;
    assert.equal(calls, 2);
    if (kind === "list pages") assert.equal(result.ok, true);
    if (kind === "metadata fallback") assert.deepEqual(result, meta);
    assert.equal(f.read("mdblist"), "Unknown");
    assert.equal(f.read("addons"), "Unknown");
  });
}

for (const pause of ["index", "first row"]) {
  test("Clear during the Library " + pause + " covers every selected list and page, but allows a new refresh", async t => {
    const f = await screen(t);
    const view = await import("../views/mdblistLists.ts" + f.query);
    f.local.values.set(f.mdb.MDBLIST_SHOWN_LISTS_KEY, "[1,2]");
    const library = document.body.appendChild(document.createElement("div"));
    library.innerHTML = view.mdblistSectionHtml();
    const pending = deferred();
    const index = [{ id: 1, name: "First" }, { id: 2, name: "Second" }];
    const paths = [];
    f.respond(async url => {
      const { pathname, searchParams } = new URL(url);
      paths.push(pathname);
      if (paths.length === (pause === "index" ? 1 : 2)) await pending.promise;
      if (pathname === "/lists/user") return Response.json(index);
      return Response.json(searchParams.has("cursor") ? { items: [] } : { items: [], next_cursor: "next" });
    });
    view.mountMdblistLists(library);
    await flush();
    assert.equal(paths.length, pause === "index" ? 1 : 2);
    f.render();
    f.open();
    f.get("[data-health-clear]").click();
    pending.resolve();
    await flush();
    const requests = ["/lists/user", "/lists/1/items", "/lists/1/items", "/lists/2/items", "/lists/2/items"];
    assert.deepEqual(paths, requests);
    assert.match(library.textContent, /Second/);
    assert.equal(f.read("mdblist"), "Unknown");
    library.querySelector("[data-mdblist-refresh]").click();
    await flush();
    assert.deepEqual(paths, [...requests, ...requests]);
    assert.match(f.read("mdblist"), /Responded/);
  });
}

test("A Library index that lost its owner before the storage event cannot publish a refusal", async t => {
  const f = await screen(t);
  const view = await import("../views/mdblistLists.ts" + f.query);
  const library = document.body.appendChild(document.createElement("div"));
  library.innerHTML = view.mdblistSectionHtml();
  const pending = deferred();
  f.respond(() => pending.promise);
  view.mountMdblistLists(library);
  f.local.values.set(selected, "two");
  pending.resolve(new Response("", { status: 403 }));
  await flush();
  f.local.values.set(selected, "one");
  f.render();
  f.open();
  assert.equal(f.read("mdblist"), "Unknown");
  assert.equal(f.calls(), 1);
});

test("a locked legacy owner cannot see newly captured service data",async t=>{
  const f=await screen(t,{signedIn:true});
  const account=await import("./account.ts"+f.query);
  account.currentSession();
  const doc=locked=>({vortx:{profiles:[{id:"synthetic-main",main:true,name:"Synthetic",locked,pinHash:"",settings:{isKids:false}}]}});
  assert.ok(account.applySyncDoc(doc(false)));
  f.render();
  assert.ok(!f.get("[data-health-open]").disabled);
  assert.ok(!f.get('[data-action="playback-shortcuts"]').disabled);
  assert.ok(account.applySyncDoc(doc(true)));
  f.respond(async () => new Response("",{status:403}));
  await f.addons.fetchStreams([addon],"movie","synthetic");
  f.render();
  const toggle=f.get("[data-health-open]");
  const enabled=!!toggle&&!toggle.disabled;
  if (enabled) f.open();
  assert.ok(!enabled);
});
test("service evidence is unavailable when shared parent loses adult eligibility",async t=>{
  const f=await screen(t,{signedIn:true});
  const scope="account.private-owner";
  const parent={id:"one",name:"Synthetic",binding:"original",main:true};
  const shared={id:"two",name:"Other",binding:JSON.stringify({account:{kind:"shared",value:"one"}})};
  const apply=rows=>{
    f.store.setNativeAccountProjection({scope,profiles:rows});
    f.profiles.setNativeProfiles(scope,rows.map(row=>({...row,look:{},restricted:!!row.locked})));
    f.local.values.set(selected+"."+scope,"two");
    window.dispatchEvent(new Event("vortx:profile-changed"));
  };
  apply([parent,shared]);
  f.render();
  assert.ok(!f.get("[data-health-open]").disabled);
  apply([{...parent,locked:true},shared]);
  f.render();
  const toggle=f.get("[data-health-open]");
  assert.ok(!toggle || toggle.disabled);
});

test("Back must close focused Stats while service health remains open",async t=>{
  const f=await screen(t,{tv:true});
  const {controllerNavigate}=await import("./tvnav.ts"+f.query);
  f.render();
  const health=f.open();
  assert.ok(!health.hidden);
  const toggle=f.get("[data-stats-open]");
  toggle.focus(); toggle.click();
  const body=f.get("[data-stats-body]");
  assert.ok(!body.hidden && body.contains(document.activeElement));
  assert.ok(controllerNavigate("back"));
  assert.equal(body.hidden,true,"focused Stats must be closed first");
  assert.equal(health.hidden,false);
  assert.equal(document.activeElement,toggle);
});
test("Back should close unfocused shortcut editor before routing to Home",async t=>{
  const f=await screen(t,{tv:true});
  const {controllerNavigate}=await import("./tvnav.ts"+f.query);
  f.render();
  const opener=f.get('[data-action="playback-shortcuts"]');
  opener.focus(); opener.click();
  const panel=f.get("#playback-shortcuts");
  assert.equal(panel.hidden,false);
  opener.focus(); // D-pad out of the expanded editor
  assert.ok(controllerNavigate("back"));
  assert.equal(location.hash,"#/settings","stay in Settings for the expanded editor");
  assert.equal(panel.hidden,true);
});

for (const type of ["failed","successful"]) test("a "+type+" metadata reply after its grant is revoked cannot publish to Health",async t=>{
 const f=await screen(t);
 f.render(); f.open();
 const request=deferred();
 let allowed=true;
 const source={...addon,manifest:{...manifest,resources:["meta"]}};
 f.respond(()=>request.promise);
 const started=f.addons.fetchMeta([source],"movie","synthetic",{current:()=>true,owner:()=>allowed,signal:new AbortController().signal});
 assert.equal(f.calls(),1);
 allowed=false;
 request.resolve(type==="failed"?new Response("",{status:403}):Response.json({meta:{type:"movie",id:"synthetic",name:"Synthetic"}}));
 assert.equal(await started,null);
 await flush();
 assert.equal(f.read("addons"),"Unknown");
});
test("metadata for a removed installation cannot publish a refusal",async t=>{
 const f=await screen(t);
 const {captureMetadataScope}=await import("./addonOrder.ts"+f.query);
 f.render(); f.open();
 const request=deferred();
 const source={...addon,manifest:{...manifest,resources:["meta"]}};
 f.respond(()=>request.promise);
 const owner=captureMetadataScope();
 assert.ok(owner(origin));
 const started=f.addons.fetchMeta([source],"movie","synthetic",{current:()=>true,owner,signal:new AbortController().signal});
 assert.equal(f.calls(),1);
 f.local.values.set("vortx.web.addons.v1","[]");
 request.resolve(new Response("",{status:403}));
 assert.equal(await started,null);
 assert.equal(owner(origin),false);
 await flush();
 assert.equal(f.read("addons"),"Unknown");
});

for(const scenario of ["active","retired","cleared","shared"]) test(""+scenario+" metadata timeout reports only to an active grant",async t=>{
 const f=await screen(t);
 f.render(); f.open();
 const source={...addon,manifest:{...manifest,resources:["meta"]}};
 f.respond((_url,{signal})=>new Promise((_,reject)=>signal.addEventListener("abort",()=>reject(signal.reason))));
 let current=true;
 const owner=()=>true;
 const a=f.addons.fetchMeta([source],"movie","synthetic",{current:()=>current,owner,signal:new AbortController().signal});
 const b=scenario==="shared" ? f.addons.fetchMeta([source],"movie","synthetic",{current:()=>true,owner,signal:new AbortController().signal}) : undefined;
 if(scenario==="retired" || scenario==="shared") current=false;
 if(scenario==="cleared") f.get("[data-health-clear]").click();
 assert.equal(f.calls(),1);
 t.mock.timers.tick(12000);
 assert.equal(await a,null);
 if(b) assert.equal(await b,null);
 await flush();
 assert.match(f.read("addons"),scenario==="active"||scenario==="shared"?/Timed out/:/^Unknown$/);
});

// Only the public comments reader has a transport here. A public client ID never links a tracker.
async function comments(f, id = "tt1234567") {
  const { traktReader } = await import("../views/traktReader.ts" + f.query);
  const host = document.body.appendChild(document.createElement("div"));
  const owner = { id, type: "movie", meta: { id, type: "movie", name: "Private title" }, liveEpisodes: new WeakSet() };
  const reader = traktReader(owner, host, () => true);
  if (!reader) { host.remove(); return; }
  host.innerHTML = reader.button();
  reader.open(host.querySelector("button"));
  const modal = document.getElementById("trakt-reader");
  return {
    async submit(value = "b".repeat(64)) {
      modal.querySelector("input").value = value;
      modal.querySelector("[data-trakt-load]").click();
      await flush();
    },
    modal,
    close: () => { reader.close(); host.remove(); },
  };
}

test("Tracker status is searchable offline and distinguishes public reads from local tracker writes", async t => {
  const f = await screen(t, { tv: true });
  navigator.onLine = false;
  f.render();
  const search = f.get("#settings-search");
  const integrations = f.get('[data-section="integrations"]');
  for (const query of ["simkl scrobble", "episode rating", "drop series"]) {
    search.value = query;
    search.dispatchEvent(new FakeEvent("input"));
    assert.equal(integrations.hidden, false, query);
  }
  assert.match(integrations.textContent, /read.only.*comments/i);
  assert.match(integrations.textContent, /scrobbl/i);
  assert.match(integrations.textContent, /ratings.*drop/i);
  assert.equal(integrations.querySelector("button:not([data-settings-return]), input"), null);
  search.value = "tracking offline";
  search.dispatchEvent(new FakeEvent("input"));
  assert.equal(f.get('[data-section="service-health"]').hidden, false);
  const panel = f.open();
  assert.match(f.read("trackers"), /Unsupported.*0 pending.*0 uncertain/i);
  assert.match(f.read("comments"), /No public client ID/i);
  assert.match(panel.textContent, /No network connection/);
  assert.equal(f.get("[data-health-forget]"), null);
  navigator.onLine = true;
  window.dispatchEvent(new Event("online"));
  assert.equal(f.calls(), 0);
});

test("Service health reports only an admitted comments read and can forget its public ID without contacting Trakt", async t => {
  const f = await screen(t, { tv: true });
  const { controllerNavigate } = await import("./tvnav.ts" + f.query);
  assert.equal(await comments(f, "trakt:1234567"), undefined);
  const reader = await comments(f);
  f.respond(async (url, options) => {
    assert.match(url, /movies\/tt1234567\/comments\//);
    assert.equal(options.method, "GET");
    assert.equal(options.credentials, "omit");
    return Response.json([{ id: 1, comment: "Private comment", user: { username: "Private author" } }]);
  });
  await reader.submit("invalid");
  assert.equal(f.calls(), 0);
  await reader.submit();
  reader.close();
  f.render();
  const writes = f.local.writes.length;
  const panel = f.open();
  assert.match(f.read("comments"), /read.only.*Responded.*ms/i);
  assert.doesNotMatch(panel.innerHTML, /Private (comment|author|title)|tt1234567|b{64}/);
  const forget = () => f.get("[data-health-forget]");
  forget().click();
  assert.equal(document.activeElement, f.get("[data-health-keep]"));
  assert.equal(controllerNavigate("back"), true);
  assert.equal(panel.hidden, false);
  assert.equal(document.activeElement, forget());
  assert.match(f.read("comments"), /Responded/);
  f.get("[data-health-clear]").click();
  assert.match(f.read("comments"), /Unknown/);
  forget().click();
  const confirm = f.get("[data-health-confirm]");
  const repeat = keydown("Enter", { repeat: true });
  confirm.dispatchEvent(repeat);
  assert.equal(repeat.defaultPrevented, true);
  confirm.click();
  confirm.click();
  assert.match(f.read("comments"), /No public client ID/i);
  assert.equal(forget(), null);
  assert.equal(document.activeElement, f.get("[data-health-close]"));
  const next = await comments(f);
  assert.ok(next.modal.querySelector("input"));
  next.close();
  assert.equal(f.calls(), 1);
  assert.equal(f.local.writes.length, writes);
});

test("A stale confirmation cannot clear a replacement viewer's ID or retain their predecessor's result", async t => {
  const f = await screen(t);
  f.respond(async () => new Response("hidden", { status: 403 }));
  const reader = await comments(f);
  await reader.submit();
  reader.close();
  f.render();
  const panel = f.open();
  assert.match(f.read("comments"), /Check public client ID/i);
  f.get("[data-health-forget]").click();
  const stale = f.get("[data-health-confirm]");
  f.profiles.setActiveProfile("two");
  assert.equal(panel.hidden, true);
  assert.doesNotMatch(panel.textContent, /client ID/);
  const other = await comments(f);
  assert.ok(other.modal.querySelector("input"));
  f.respond(async () => Response.json([]));
  await other.submit();
  other.close();
  f.render();
  f.open();
  stale.click();
  assert.match(f.read("comments"), /Responded/);
  assert.doesNotMatch(f.read("comments"), /Check public client ID/i);
  assert.equal(f.calls(), 2);
});

test("A lost account session or cleared reader retires the pending observation with no automatic retry", async t => {
  const f = await screen(t, { signedIn: true });
  for (const action of ["clear", "account"]) {
    const stalled = deferred();
    f.respond(() => stalled.promise);
    const reader = await comments(f);
    await reader.submit();
    if (action === "clear") reader.modal.querySelector("[data-trakt-clear]").click();
    else { seedOwned(session("new-owner")); storageEvent(); }
    stalled.resolve(Response.json([]));
    await flush();
    reader.close();
    f.render();
    f.open();
    assert.match(f.read("comments"), /No public client ID/i);
    assert.doesNotMatch(f.read("comments"), /Responded/);
    window.dispatchEvent(new Event("online"));
  }
  assert.equal(f.calls(), 2);
});

test("Clearing the comments ID keeps feedback visible alongside earlier add-on results and clears no other history", async t => {
  const f = await screen(t);
  f.respond(async () => Response.json({ streams: [] }));
  await f.addons.fetchStreams([addon], "movie", "synthetic");
  f.respond(async () => Response.json([]));
  const reader = await comments(f);
  await reader.submit();
  reader.close();
  f.render();
  const panel = f.open();
  f.get("[data-health-forget]").click();
  f.get("[data-health-confirm]").click();
  await flush();
  assert.match(panel.textContent, /public Trakt client ID cleared/i);
  assert.match(f.read("addons"), /Responded/);
  assert.equal(f.calls(), 2);
});
