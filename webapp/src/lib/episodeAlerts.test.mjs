import { fresh, seedOwned, session } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent } from "./fixtures/fakeDom.mjs";
import { setMaxListeners } from "node:events";
import { registerHooks } from "node:module";
import test from "node:test";
import assert from "node:assert/strict";

// Use the production viewer, Settings, episode projection, Details controls, clock and local storage.
// Only the transport, OS and playback entry points are fixtures.
process.env.TZ = "America/Los_Angeles";
const mocks = {
  "settings.ts": {
    "../lib/account": "export const currentSession=()=>null, accountSyncStatus=()=>({}), retryAccountSync=()=>{}, signOut=()=>{};",
    "../lib/controllerInput": "export const connectedControllerFamily=()=>null;",
  },
  "detail.ts": {
    "../lib/addon": "export const fetchMeta=async()=>globalThis.listing,fetchSimilar=async()=>[],fetchStreams=()=>{throw Error('unexpected streams')},fetchSubtitles=async()=>[];",
    "../lib/player": "export const play=()=>{},currentPlayToken=()=>1,setSkipSegments=()=>{},close=()=>{},isPlayerOpen=()=>false;",
    "../lib/nativePlayer": "export const playNative=()=>{},releaseNative=()=>{};",
    "../lib/trailer": 'export const resolveBackendTrailer=async()=>null,userTrailerLang=()=>"en";',
    "../lib/skip": "export const fetchSkipSegments=async()=>[];",
    "./board": 'export const posterCard=()=>"";',
  },
};
registerHooks({ resolve(specifier, context, next) {
  const view = context.parentURL?.match(/\/views\/(\w+\.ts)\?auth-fixture=/)?.[1];
  const stub = mocks[view]?.[specifier];
  if (stub) return { url: "data:text/javascript," + encodeURIComponent(stub), shortCircuit: true };
  return next(specifier, context);
} });

const min = 60_000;
const localTime = (day, hour, minute = 0) => new Date(2026, 11, day, hour, minute).getTime();
const episode = (n, at) => ({ season: 1, episode: n, id: "tt99:1:" + n, title: "Private twist", released: new Date(at).toISOString() });
const match = key => key.startsWith("vortx.web.episode-alerts.");
async function fixture(t, { now = localTime(28, 12), tv = false, desktop = false, signedIn = false } = {}) {
  t.mock.timers.enable({ apis: ["setTimeout", "Date"], now });
  const { local, vault, query } = await fresh();
  setMaxListeners(30, window);
  if (signedIn) seedOwned(session("unshared"));
  vault.startSessionAuthority();
  globalThis.HTMLElement = class extends EventTarget {};
  const { document } = createFakeDom({ Base: HTMLElement });
  globalThis.document = document;
  document.documentElement.style = { setProperty() {}, removeProperty() {} };
  document.documentElement.classList.toggle("tv", tv);
  document.visibilityState = "visible";
  globalThis.location = { hash: "#/watch/series/tt99", origin: "https://web.vortx.tv", href: "https://web.vortx.tv/" };
  if (desktop) globalThis.__TAURI__ = { core: { invoke: () => assert.fail("unexpected native call") } };
  else delete globalThis.__TAURI__;
  const sends = [], requests = [];
  globalThis.Notification = window.Notification = class {
    static permission = "default";
    static requestPermission() { requests.push("asked"); return Promise.resolve("default"); }
    constructor(title, options) { sends.push({ title, options, closed: false }); this.item = sends.at(-1); }
    close() { this.item.closed = true; }
  };
  const profiles = await import("./profiles.ts" + query);
  const owner = profiles.activeProfile();
  const { openDetail, handleDetailClick } = await import("../views/detail.ts" + query);
  const { renderSettings, handleSettingsClick } = await import("../views/settings.ts" + query);
  const element = () => document.body.appendChild(document.createElement("div"));
  const notice = element(), page = element(), detail = element();
  const settings = () => renderSettings(page);
  const control = (name, extra = "") => page.querySelector('[data-action="' + name + '"]' + extra);
  const press = (name, extra) => {
    const button = control(name, extra);
    assert.ok(button && !button.disabled, name + " is available");
    button.focus();
    assert.equal(handleSettingsClick(button), true);
  };
  const open = async (videos, extra = {}) => {
    globalThis.listing = { id: "tt99", type: "series", name: "Private title", videos, ...extra };
    await openDetail(detail, [], "series", "tt99");
    return detail.querySelector('[data-action="series-alerts"]');
  };
  const follow = async videos => {
    const button = await open(videos);
    assert.equal(button?.getAttribute("aria-pressed"), "false");
    button.focus();
    assert.equal(await handleDetailClick(button), true);
    const current = detail.querySelector('[data-action="series-alerts"]');
    assert.equal(current?.getAttribute("aria-pressed"), "true");
    if (tv) assert.equal(document.activeElement, current);
  };
  const boot = async () => {
    const { startEpisodeAlerts } = await import("./episodeAlerts.ts" + query);
    startEpisodeAlerts(notice);
  };
  const tick = async n => { t.mock.timers.tick(n); await new Promise(resolve => setImmediate(resolve)); };
  const refresh = () => window.dispatchEvent(new Event("pageshow"));
  const key = () => [...local.values.keys()].find(match);
  settings();
  return { notice, page, detail, owner, profiles, handleDetailClick, handleSettingsClick, window, settings, boot, tick,
    press, open, follow, control, sends, requests, local, key, refresh, vault };
}

test("Settings uses an explicit profile opt-in. TV steppers and toggles retain focus and never prompt", async t => {
  const f = await fixture(t, { tv: true });
  assert.equal(f.control("toggle-alerts").getAttribute("aria-checked"), "false");
  assert.equal(await f.open([episode(1, Date.now() + min)]), null);
  assert.equal(f.key(), undefined);
  f.press("toggle-alerts");
  assert.equal(f.control("toggle-alerts").getAttribute("aria-checked"), "true");
  assert.equal(document.activeElement, f.control("toggle-alerts"));
  assert.match(f.page.textContent, /in VortX/i);
  assert.equal(f.control("alert-cap", '[data-cap="0"]').getAttribute("aria-pressed"), "true");
  for (const n of [1, 3, 5, 0]) {
    const extra = '[data-cap="' + n + '"]';
    f.press("alert-cap", extra);
    assert.equal(f.control("alert-cap", extra).getAttribute("aria-pressed"), "true");
    assert.equal(document.activeElement, f.control("alert-cap", extra));
  }
  f.press("alert-quiet");
  f.press("alert-from", '[data-dir="1"]');
  assert.match(f.page.textContent, /23:00/);
  f.press("alert-from", '[data-dir="1"]');
  assert.match(f.page.textContent, /00:00/);
  f.press("alert-until", '[data-dir="-1"]');
  assert.match(f.page.textContent, /06:00/);
  assert.deepEqual(f.requests, []);
  await f.boot();
  await f.follow([episode(1, Date.now() + min)]);
  await f.tick(min);
  assert.match(f.notice.textContent, /episode/i);
  assert.deepEqual(f.sends, []);
  assert.doesNotMatch(f.notice.textContent + f.key() + f.local.getItem(f.key()), /Private|tt99/);
  await f.tick(min);
  assert.equal(f.notice.textContent, "");
});

test("one browser ask per explicit enable, real local date cap, repeated wakes, no availability claim or replay", async t => {
  const f = await fixture(t, { now: localTime(28, 23, 55) });
  await f.boot();
  assert.deepEqual(f.requests, []);
  f.press("toggle-alerts");
  assert.deepEqual(f.requests, ["asked"]);
  window.Notification.permission = "granted";
  f.press("alert-cap", '[data-cap="1"]');
  const rows = [1, 2, 5, 6].map((d, i) => episode(i + 1, Date.now() + d * min));
  await f.follow(rows);
  await f.tick(min - 1);
  assert.equal(f.sends.length, 0);
  await f.tick(1);
  assert.equal(f.sends.length, 1);
  assert.doesNotMatch(JSON.stringify(f.sends), /Private|tt99|available|watch now/i);
  for (let i = 0; i < 3; i++) { await f.open(rows); f.refresh(); }
  await f.tick(3 * min);
  assert.equal(f.sends.length, 1);
  await f.tick(min);
  assert.equal(f.sends.length, 2, "midnight local time resets the cap");
  await f.tick(2 * min);
  assert.equal(f.sends.length, 2);
  f.settings();
  f.press("alert-cap", '[data-cap="5"]');
  await f.open(rows);
  f.refresh();
  await f.tick(1);
  assert.equal(f.sends.length, 2);
  assert.deepEqual(f.requests, ["asked"]);
});

test("quiet hours use [start, end) locally, suppress on resume and never catch up the previous day", async t => {
  const f = await fixture(t, { now: localTime(28, 21, 58), desktop: true });
  window.Notification.permission = "granted";
  f.press("toggle-alerts");
  f.press("alert-quiet");
  await f.follow([localTime(28,21,59), localTime(28,22), localTime(28,23,59), localTime(29,6,59), localTime(29,7)]
    .map((at, i) => episode(i + 1, at)));
  await f.boot();
  await f.tick(min);
  assert.match(f.notice.textContent, /episode/i);
  await f.tick(min);
  assert.equal(f.notice.textContent, "");
  document.visibilityState = "hidden";
  document.dispatchEvent(new FakeEvent("visibilitychange"));
  await f.tick(539 * min);
  assert.equal(f.notice.textContent, "");
  document.visibilityState = "visible";
  document.dispatchEvent(new FakeEvent("visibilitychange"));
  assert.equal(f.notice.textContent, "");
  await f.tick(min);
  assert.match(f.notice.textContent, /episode/i);
  assert.equal(f.sends.length, 0);
  assert.equal(f.requests.length, 0);
});

test("only precise future original episodes are queued. Stale, changed, live, ambiguous and invalid dates never announce", async t => {
  const f = await fixture(t);
  f.press("toggle-alerts");
  const at = Date.now() + min;
  const rows = [episode(1, at), { ...episode(2, at), released: "2026-12-29" },
    { ...episode(3, at), released: "2026-12-28T12:01:00" }, { ...episode(4, at), released: "2027-02-30T12:01:00Z" },
    { ...episode(5, at), isLive: true }, episode(6, at), episode(6, at), episode(7, Date.now() - 1)];
  await f.follow(rows);
  await f.open(rows.slice(1));
  await f.boot();
  await f.tick(min);
  assert.equal(f.notice.textContent, "");
  assert.equal(await f.open(rows, { behaviorHints: { hasScheduledVideos: true } }), null);
  await f.open([episode(8, Date.now() + min)]);
  window.dispatchEvent(new Event("pagehide"));
  await f.tick(30 * min);
  f.refresh();
  await f.tick(1);
  assert.equal(f.notice.textContent, "");
  assert.deepEqual(f.sends, []);
});

test("a launch coalesces a recent batch once. A denied browser or failed constructor uses the in-app region", async t => {
  const f = await fixture(t);
  window.Notification.permission = "denied";
  f.press("toggle-alerts");
  assert.deepEqual(f.requests, []);
  await f.follow([episode(1, Date.now() + min), episode(2, Date.now() + min), episode(3, Date.now() + 4 * min)]);
  await f.tick(2 * min);
  await f.boot();
  await f.tick(1);
  assert.match(f.notice.textContent, /episode/i);
  await f.tick(min);
  f.refresh();
  assert.equal(f.notice.textContent, "");
  window.Notification = class { static permission = "granted"; constructor() { throw Error("unsupported"); } };
  await f.tick(min);
  assert.match(f.notice.textContent, /episode/i);
  assert.deepEqual(f.sends, []);
});

test("stale profile controls, Kids, opt-out, disabled master, invalid records and denied writes fail closed", async t => {
  const f = await fixture(t, { tv: true });
  await f.boot();
  f.press("toggle-alerts");
  const rows = [episode(1, Date.now() + min)];
  await f.follow(rows);
  const first = f.key(), before = f.local.getItem(first);
  const stale = f.detail.querySelector('[data-action="series-alerts"]');
  const second = f.profiles.addProfile("Other", "B");
  f.settings();
  assert.equal(f.control("toggle-alerts").getAttribute("aria-checked"), "false");
  await f.handleDetailClick(stale);
  assert.equal(f.local.getItem(first), before);
  await f.tick(min);
  assert.equal(f.notice.textContent, "");
  f.profiles.setActiveProfile(f.owner.id);
  f.settings();
  await f.tick(1);
  assert.equal(f.notice.textContent, "");
  f.profiles.deleteProfile(second.id);
  f.owner.kids = true;
  f.settings();
  assert.ok(!f.control("toggle-alerts") || f.control("toggle-alerts").disabled);
  delete f.owner.kids;
  const follow = [episode(2, Date.now() + min)];
  await f.handleDetailClick(await f.open(follow));
  await f.tick(min);
  assert.equal(f.notice.textContent, "");
  await f.follow([episode(3, Date.now() + min)]);
  f.settings();
  f.press("toggle-alerts");
  await f.tick(min);
  assert.equal(f.notice.textContent, "");
  f.press("toggle-alerts");
  await f.follow([episode(4, Date.now() + min)]);
  f.local.setItem(first, "{broken");
  await f.tick(min);
  assert.equal(f.notice.textContent, "");
  f.settings();
  f.local.fault = (op, key) => { if (op === "before-set" && match(key)) throw Error("quota"); };
  f.press("toggle-alerts");
  assert.match(f.page.textContent, /could not save/i);
  assert.equal(f.control("toggle-alerts").getAttribute("aria-checked"), "false");
});

test("sign-out immediately closes a private browser alert and retires this account's remaining queue", async t => {
  const f = await fixture(t, { signedIn: true });
  await f.boot();
  window.Notification.permission = "granted";
  f.press("toggle-alerts");
  await f.follow([episode(1, Date.now() + min), episode(2, Date.now() + 2 * min)]);
  await f.tick(min);
  assert.equal(f.sends.length, 1);
  void f.vault.clearSession();
  assert.equal(f.sends[0].closed, true);
  assert.equal(f.key(), undefined);
  await f.tick(min);
  assert.equal(f.sends.length, 1);
});

test("a pending cross-tab claim is cancelled on disable and stale controls cannot opt back in after a fresh grant", async t => {
  const f = await fixture(t);
  await f.boot();
  window.Notification.permission = "granted";
  f.press("toggle-alerts");
  await f.follow([episode(1, Date.now() + min)]);
  const old = await f.open([episode(2, Date.now() + min)], { id: "tt99" });
  await f.handleDetailClick(old);
  const stale = await f.open([episode(3, Date.now() + min)]);
  f.settings();
  f.press("toggle-alerts");
  f.press("toggle-alerts");
  const before = f.local.getItem(f.key());
  await f.handleDetailClick(stale);
  assert.equal(f.local.getItem(f.key()), before, "a new grant invalidates older series controls");
  await f.follow([episode(4, Date.now() + min)]);
  navigator.locks.held = true;
  await f.tick(min);
  assert.equal(navigator.locks.queue.length, 1);
  f.settings();
  f.press("toggle-alerts");
  assert.equal(navigator.locks.queue.length, 0);
  navigator.locks.grant();
  await f.tick(1);
  assert.equal(f.sends.length, 0);
});

test("a non-wrapping quiet window drops the missed start after resume and admits exactly its end", async t => {
  const f = await fixture(t, { now: localTime(28, 5, 58) });
  delete window.Notification;
  f.press("toggle-alerts");
  f.press("alert-quiet");
  for (let i = 0; i < 8; i++) f.press("alert-from", '[data-dir="1"]');
  assert.match(f.page.textContent, /06:00/);
  await f.follow([localTime(28, 6), localTime(28, 6, 59), localTime(28, 7, 2)].map((at, i) => episode(i + 1, at)));
  await f.boot();
  await f.tick(2 * min);
  assert.equal(f.notice.textContent, "");
  window.dispatchEvent(new Event("pagehide"));
  await f.tick(61 * min);
  f.refresh();
  await f.tick(1);
  assert.equal(f.notice.textContent, "");
  await f.tick(min);
  assert.match(f.notice.textContent, /episode/i);
  assert.deepEqual(f.requests, []);
});

test("opt-in is not inherited from an unscoped backup, invalid switches and stale storage fail closed", async t => {
  const f = await fixture(t);
  f.local.setItem("vortx.web.settings.v1", JSON.stringify({ episodeAlerts: true }));
  f.settings();
  assert.equal(f.control("toggle-alerts").getAttribute("aria-checked"), "false");
  await f.boot();
  f.press("toggle-alerts");
  const rows = [episode(1, Date.now() + min), episode(2, Date.now() + 2 * min)];
  await f.follow(rows);
  f.settings();
  const original = JSON.parse(f.local.getItem(f.key()));
  f.local.setItem(f.key(), JSON.stringify({ ...original, cap: 1 }));
  f.press("alert-quiet");
  assert.equal(f.control("alert-quiet").getAttribute("aria-checked"), "false");
  assert.match(f.page.textContent, /could not save/i);
  f.local.setItem(f.key(), JSON.stringify({ ...original, cap: "no" }));
  await f.tick(min);
  assert.equal(f.notice.textContent, "");
  f.local.setItem(f.key(), JSON.stringify({ ...original, quiet: true, from: 7, until: 7 }));
  f.refresh();
  await f.tick(min);
  assert.equal(f.notice.textContent, "");
});

test("a deleted viewer loses their alert queue and a spent episode cannot be revived by a schedule change", async t => {
  const f = await fixture(t);
  await f.boot();
  const other = f.profiles.addProfile("Local", "B");
  f.settings();
  window.Notification.permission = "granted";
  f.press("toggle-alerts");
  await f.follow([episode(1, Date.now() + min)]);
  await f.tick(min);
  assert.equal(f.sends.length, 1);
  await f.open([episode(1, Date.now() + min), episode(2, Date.now() + 2 * min)]);
  await f.tick(min);
  assert.equal(f.sends.length, 1);
  f.profiles.setActiveProfile(f.owner.id);
  f.profiles.deleteProfile(other.id);
  assert.equal(f.key(), undefined);
  await f.tick(min);
  assert.equal(f.sends.length, 1);
});

test("a blocked lock API in a TV shell still delivers one local alert, without a network or permission call", async t => {
  const f = await fixture(t, { tv: true });
  navigator.locks.request = () => Promise.reject(new DOMException("unavailable", "SecurityError"));
  await f.boot();
  f.press("toggle-alerts");
  await f.follow([episode(1, Date.now() + min)]);
  await f.tick(min);
  assert.match(f.notice.textContent, /episode/i);
  assert.deepEqual(f.requests, []);
  assert.deepEqual(f.sends, []);
});

test("a queue awaiting another tab cannot replay a quiet slot after preferences change", async t => {
  const f = await fixture(t, { now: localTime(28, 22), tv: true });
  await f.boot();
  f.press("toggle-alerts");
  f.press("alert-quiet");
  await f.follow([episode(1, Date.now() + min), episode(2, Date.now() + 2 * min)]);
  navigator.locks.held = true;
  await f.tick(min);
  f.settings();
  f.press("alert-quiet");
  navigator.locks.held = false;
  navigator.locks.grant();
  await f.tick(1);
  assert.equal(f.notice.textContent, "");
  await f.tick(min);
  assert.match(f.notice.textContent, /episode/i);
});

test("a refused storage read leaves a labelled unavailable control for an otherwise active profile", async t => {
  const f = await fixture(t);
  f.local.fault = (op, key) => { if (op === "get" && match(key)) throw Error("denied"); };
  f.settings();
  assert.ok(f.control("toggle-alerts")?.disabled);
  assert.match(f.page.textContent, /local storage/i);
  assert.deepEqual(f.requests, []);
});

test("a refreshed token preserves the schedule but a new account data key retires every remaining slot", async t => {
  const f = await fixture(t, { signedIn: true });
  await f.boot();
  window.Notification.permission = "granted";
  f.press("toggle-alerts");
  await f.follow([episode(1, Date.now() + min), episode(2, Date.now() + 2 * min)]);
  const key = f.key();
  const change = value => {
    seedOwned(value);
    window.dispatchEvent(Object.assign(new Event("storage"), { key: "vortx.session.v1" }));
  };
  change({ ...session("unshared"), token: "fresh-token" });
  await f.tick(min);
  assert.equal(f.sends.length, 1);
  change(session("unshared", 4));
  assert.equal(f.sends[0].closed, true);
  assert.equal(f.local.getItem(key), null);
  f.settings();
  assert.equal(f.control("toggle-alerts").getAttribute("aria-checked"), "false");
  await f.tick(min);
  assert.equal(f.sends.length, 1);
});

test("a cold start after an account reset cannot adopt the old key's local alerts", async t => {
  const f = await fixture(t, { signedIn: true });
  f.press("toggle-alerts");
  await f.follow([episode(1, Date.now() + min)]);
  await f.tick(min);
  const { local, vault, query } = await fresh();
  local.values = new Map(f.local.values);
  seedOwned(session("unshared", 8));
  vault.startSessionAuthority();
  const { startEpisodeAlerts, episodeAlertSettings } = await import("./episodeAlerts.ts" + query);
  const notice = { textContent: "" };
  startEpisodeAlerts(notice);
  assert.equal(episodeAlertSettings()?.value.enabled, false);
  assert.equal(notice.textContent, "");
});

test("a series reclassified as a live schedule withdraws its previously listed airtime", async t => {
  const f = await fixture(t, { tv: true });
  await f.boot();
  f.press("toggle-alerts");
  const rows = [episode(1, Date.now() + min)];
  await f.follow(rows);
  assert.equal(await f.open(rows, { behaviorHints: { hasScheduledVideos: true } }), null);
  await f.tick(min);
  assert.equal(f.notice.textContent, "");
});

test("a corrected listing cannot replay even the earliest episode in a large spent batch", async t => {
  const f = await fixture(t, { tv: true });
  await f.boot();
  f.press("toggle-alerts");
  await f.follow(Array.from({ length: 160 }, (_, i) => episode(i + 1, Date.now() + min)));
  await f.tick(min);
  assert.match(f.notice.textContent, /episode/i);
  await f.tick(min);
  await f.open([episode(1, Date.now() + min), episode(161, Date.now() + min * 2)]);
  await f.tick(min);
  assert.equal(f.notice.textContent, "");
  await f.tick(min);
  assert.match(f.notice.textContent, /episode/i);
});

for (const blockedBy of ["lock", "hidden page"]) {
  test("refresh cannot move a due quiet slot past quiet hours while blocked by a " + blockedBy, async t => {
    const f = await fixture(t, { now: localTime(28, 6, 58) });
    await f.boot();
    window.Notification.permission = "granted";
    f.press("toggle-alerts");
    f.press("alert-quiet");
    f.press("alert-cap", '[data-cap="1"]');
    await f.follow([episode(1, localTime(28, 6, 59)), episode(2, localTime(28, 7, 10))]);
    if (blockedBy === "lock") navigator.locks.held = true;
    else {
      document.visibilityState = "hidden";
      document.dispatchEvent(new FakeEvent("visibilitychange"));
    }
    await f.tick(min);
    if (blockedBy === "lock") assert.equal(navigator.locks.queue.length, 1);
    const corrected = [episode(1, localTime(28, 7, 1)), episode(2, localTime(28, 7, 2))];
    await f.open(corrected);
    await f.open(corrected);
    navigator.locks.held = false;
    navigator.locks.grant();
    document.visibilityState = "visible";
    document.dispatchEvent(new FakeEvent("visibilitychange"));
    await f.tick(2 * min);
    assert.equal(f.sends.length, 0, "the 06:59 slot stays spent after its time is corrected to 07:01");
    await f.tick(min);
    assert.equal(f.sends.length, 1, "the undelivered future episode still uses its revised 07:02 airtime");
  });
}
