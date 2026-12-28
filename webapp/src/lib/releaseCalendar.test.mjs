import assert from "node:assert/strict";
import { setMaxListeners } from "node:events";
import { registerHooks } from "node:module";
import test from "node:test";
import { fresh } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, keydown } from "./fixtures/fakeDom.mjs";

const playback = {
  "../lib/player": "export const play=async(url,title,options)=>globalThis.sink.push({url,options}), currentPlayToken=()=>1, isPlayerOpen=()=>false, close=()=>{}, setSkipSegments=()=>{};",
  "../lib/nativePlayer": "export const playNative=async()=>{}, releaseNative=()=>{};",
  "../lib/trailer": "export const resolveBackendTrailer=async()=>null, userTrailerLang=()=>'en';",
  "../lib/skip": "export const fetchSkipSegments=async()=>[];",
};
registerHooks({ resolve(specifier, context, next) {
  if (context.parentURL?.includes("/views/detail.ts?") && playback[specifier])
    return { url: "data:text/javascript," + encodeURIComponent(playback[specifier]), shortCircuit: true };
  if (specifier.endsWith(".css")) return { url: "data:text/javascript,", shortCircuit: true };
  if (context.parentURL?.includes("/tvnav.ts?") && ["./player", "./playerControls"].includes(specifier)) {
    const api = "export const isPlayerOpen=()=>false, dismissPlayerSurface=()=>false, close=()=>{}, hidePlayerControls=()=>false;";
    return { url: "data:text/javascript," + encodeURIComponent(api), shortCircuit: true };
  }
  return next(specifier, context);
} });

const base = Date.parse("2027-03-14T15:00:00Z");
const minute = 60_000;
const at = n => new Date(base + n * minute).toISOString();
const movie = (id = "tt110", extra = {}) => ({ id, type: "movie", name: "Shared name", released: "2027-03-14", ...extra });
const series = { id: "tt120", name: "Shared name", type: "series", videos: [
  { id: "tt120:2:3", season: 2, episode: 3, released: at(5), title: "The return", overview: "A <bright> day.", releaseRegion: "GB" },
  { id: "tt120:2:4", season: 2, episode: 4, released: "2027-03-15" },
  { id: "tt120:2:5", season: 2, episode: 5, released: at(4), isLive: true },
] };
const provider = (n = 1) => ({ transportUrl: "https://catalogue.invalid/private-" + n + "/manifest.json", manifest: {
  id: "same", name: "Cinema", resources: ["catalog", "meta", "stream"], types: ["tv", "movie", "series"],
  catalogs: [{ type: "tv", id: "stations" }, { type: "movie", id: "movies" }],
} });
const selected = "vortx.web.activeProfile.v1";
const find = selector => document.querySelector(selector);
const control = name => find('[data-cal="' + name + '"]');
const cal = () => find("#release-calendar");
const press = button => {
  if (typeof button === "string") button = control(button);
  assert.ok(button && !button.closest("[hidden]") && !button.disabled, "visible control");
  button.focus(); button.click();
};
const flush = () => new Promise(resolve => setImmediate(resolve));
const dispatchStorage = key => window.dispatchEvent(Object.assign(new Event("storage"), { key }));
async function fixture(t, { tv = false, now = base } = {}) {
  const old = process.env.TZ;
  process.env.TZ = "America/Los_Angeles";
  t.after(() => { if (old === undefined) delete process.env.TZ; else process.env.TZ = old; });
  t.mock.timers.enable({ apis: ["Date", "setTimeout"], now });
  const { local, vault, query } = await fresh();
  const addons = [provider(1), provider(2)];
  local.values.set("vortx.web.addons.v1", JSON.stringify(addons.map(a => a.transportUrl)));
  local.values.set("vortx.web.profiles.v1", JSON.stringify([
    { id: "one", name: "Owner", look: {} }, { id: "two", name: "Other", look: {} }, { id: "kid", name: "Kids", kids: true },
  ]));
  local.values.set(selected, "one");
  setMaxListeners(60, window);
  globalThis.HTMLElement = class extends EventTarget {};
  globalThis.document = createFakeDom({ Base: HTMLElement }).document;
  document.querySelector = selector => document.documentElement.querySelector(selector);
  document.querySelectorAll = selector => document.documentElement.querySelectorAll(selector);
  document.documentElement.style = { setProperty() {}, removeProperty() {} };
  document.visibilityState = "visible";
  globalThis.CSS = { escape: String };
  globalThis.location = { hash: "#/library", href: "https://app.invalid/", search: "" };
  globalThis.requestAnimationFrame = () => 0;
  globalThis.getComputedStyle = () => ({ visibility: "visible" });
  globalThis.MutationObserver = class { observe() {} };
  const requests = [], notifications = [];
  globalThis.Notification = window.Notification = class {
    static permission = "granted";
    static requestPermission() { notifications.push("asked"); }
    constructor() { notifications.push("sent"); }
  };
  Object.assign(window, { localStorage, webOS: tv ? {} : undefined, setInterval: () => 1, clearInterval() {} });
  globalThis.fetch = async url => { requests.push(url); throw Error("unexpected request"); };
  vault.startSessionAuthority();
  const host = document.body.appendChild(document.createElement("main"));
  host.id = "main";
  const store = await import("./store.ts" + query);
  const library = await import("../views/library.ts" + query);
  const alerts = await import("./episodeAlerts.ts" + query);
  const notice = document.body.appendChild(document.createElement("div"));
  if (tv) (await import("./tvnav.ts" + query)).initTvPlatform();
  const show = () => { location.hash = "#/library"; library.renderLibrary(host, addons); };
  const open = () => { show(); press(find("[data-calendar-open]")); };
  const tick = async n => { t.mock.timers.tick(n); await flush(); };
  t.after(() => library.disposeLibrary());
  return { addons, host, store, local, requests, notifications, show, open, tick, alerts, notice, query,
    api: () => import("./releaseCalendar.ts" + query), save: (...items) => items.forEach(item => assert.ok(store.toggleLibrary(item))) };
}

test("Library has a separate Upcoming calendar, accessible week and month views, real Home dates and no additional reads", async t => {
  const f = await fixture(t, { tv: true });
  const board = await import("../views/board.ts" + f.query);
  f.save(movie());
  const requests = [];
  globalThis.fetch = async url => {
    requests.push(url);
    return Response.json({ metas: [movie(undefined, { description: "A <bright> day.", releaseRegion: "GB" }), movie("tt610", { name: "Not saved" })] });
  };
  location.hash = "#/home";
  board.initSavedPosters();
  await board.loadBoard(f.addons, board.renderBoardShell(f.host, f.addons));
  board.disposeFeatured();
  const count = requests.length;
  f.open();
  assert.match(cal().textContent, /Shared name/);
  assert.match(cal().textContent, /A <bright> day/);
  assert.doesNotMatch(cal().textContent, /Not saved|private-|https:|available now/i);
  assert.equal(cal().querySelectorAll("[data-cal=day]").length, 7);
  press("month");
  assert.equal(cal().querySelectorAll("[data-cal=day]").length, 31);
  assert.equal(document.activeElement, control("month"));
  press("next");
  assert.equal(cal().querySelectorAll("[data-cal=day]").length, 30);
  assert.doesNotMatch(cal().textContent, /Shared name/);
  press("prev"); press("week"); press("today");
  assert.match(cal().textContent, /Shared name/);
  assert.ok(control("quality"));
  document.activeElement.dispatchEvent(keydown("GoBack", { keyCode: 461 }));
  assert.ok(cal().hidden);
  assert.equal(document.activeElement, find("[data-calendar-open]"));
  assert.equal(location.hash, "#/library");
  assert.equal(requests.length, count);
});

test("Calendar uses only saved exact identities, verified release fields and local civil dates, with distinct providers and filters", async t => {
  const f = await fixture(t);
  const { rememberReleases, calendarRows } = await f.api();
  const film = movie("tt110", { released: "2027-03-15T01:00:00Z", digitalReleaseDate: "2027-03-18", releaseRegion: "us" });
  const malformed = [
    movie("bad", { released: "2027-02-29" }), movie("plain", { released: "2027-03-14T09:30:00" }),
    movie("fake", { released: undefined, addedAt: base, releaseInfo: "2027" }),
    movie("bad2", { releaseDate: "2027-03-16" }), movie("tv", { isLive: true }),
    movie("datezone", { released: "2027-03-14T07:20:00+14:01" }),
  ];
  f.save(film, series, ...malformed);
  rememberReleases(f.addons[0], [film, series, ...malformed, movie("tt111", { name: "Same-name impostor" })], true);
  rememberReleases(f.addons[1], [movie("tt110", { country: "US", releaseCountry: "IE" })]);
  const rows = calendarRows(f.addons);
  assert.equal(rows.length, 5);
  assert.equal(rows.filter(r => r.day === "2027-03-14").length, 3);
  assert.equal(rows.find(r => r.kind === "Digital").day, "2027-03-18");
  assert.equal(rows.filter(r => r.region === "GB").length, 1, "episode territory cannot leak to a sibling");
  assert.equal(new Set(rows.filter(r => r.type === "movie").map(r => r.provider)).size, 2);
  f.open();
  assert.match(cal().textContent, /All day/);
  assert.match(cal().textContent, /S2 E3/);
  assert.doesNotMatch(cal().textContent, /S2 E5|impostor|private-/);
  const filter = (name, label) => [...cal().querySelectorAll('[data-cal="' + name + '"]')].find(b => b.textContent.includes(label));
  press(filter("region", "GB"));
  press("reveal");
  assert.match(cal().textContent, /The return/);
  assert.equal(cal().querySelectorAll("[data-release-row]").length, 1);
  press("reset"); press(filter("kind", "Digital")); press("next");
  assert.equal(cal().querySelectorAll("[data-release-row]").length, 1);
  press("reset"); press("today");
  const providers = cal().querySelectorAll("[data-cal=provider]");
  assert.equal(providers.length, 3);
  press(providers[2]);
  assert.equal(cal().querySelectorAll("[data-release-row]").length, 1);
  assert.deepEqual(f.requests, []);
  f.store.toggleLibrary(film);
  assert.doesNotMatch(cal().textContent, /Digital|IE/);
});

test("viewer and installation generation retire old rows and stale focus, including a round trip and kids", async t => {
  const f = await fixture(t);
  const { rememberReleases, calendarRows } = await f.api();
  f.save(movie());
  rememberReleases(f.addons[0], [movie()]);
  f.open();
  const old = control("detail");
  f.local.values.set(selected, "kid");
  old.click();
  assert.equal(location.hash, "#/library");
  assert.doesNotMatch(f.host.textContent, /Release dates supplied/);
  f.show();
  assert.ok(!find("[data-calendar-open]") || find("[data-calendar-open]").closest("[hidden]"));
  f.local.values.set(selected, "one");
  dispatchStorage(selected);
  assert.equal(calendarRows(f.addons).length, 0);
  rememberReleases(f.addons[0], [movie()]);
  assert.equal(calendarRows(f.addons).length, 1);
  f.local.values.set("vortx.web.addons.v1", "[]");
  assert.equal(calendarRows(f.addons).length, 0);
  f.local.values.set("vortx.web.addons.v1", JSON.stringify(f.addons.map(a => a.transportUrl)));
  assert.equal(calendarRows(f.addons).length, 0);
});

test("calendar reminders use the existing opt-in, in-app clock, private cap, quiet hours and retire on disable", async t => {
  const f = await fixture(t);
  const { rememberReleases } = await f.api();
  const films = [1, 2, 3].map(i => movie("tt30" + i, { released: at(i) }));
  f.save(...films); rememberReleases(f.addons[0], films);
  f.alerts.startEpisodeAlerts(f.notice);
  f.open();
  assert.ok(!control("remind"));
  assert.equal(f.local.writes.filter(([, key]) => key.includes("episode-alerts")).length, 0);
  const edit = (action, choice) => assert.ok(f.alerts.episodeAlertSettings().edit(action, choice));
  edit("toggle-alerts"); edit("alert-cap", "1"); f.open();
  press("remind");
  assert.equal(control("remind").getAttribute("aria-pressed"), "true");
  press("remind");
  assert.equal(control("remind").getAttribute("aria-pressed"), "false");
  for (let i = 0; i < 3; i++) press(cal().querySelectorAll("[data-cal=remind]")[i]);
  const key = [...f.local.values.keys()].find(k => k.includes("episode-alerts"));
  assert.doesNotMatch(f.local.getItem(key), /Shared name|tt30|private-|https:|Cinema/);
  await f.tick(minute);
  assert.match(f.notice.textContent, /release/i);
  assert.doesNotMatch(f.notice.textContent, /available|Shared name/);
  await f.tick(minute);
  assert.equal(f.notice.textContent, "");
  edit("toggle-alerts"); edit("toggle-alerts"); await f.tick(minute);
  assert.equal(f.notice.textContent, "");
  const late = movie("tt401", { released: "2027-03-14T22:00:00-07:00" });
  edit("alert-quiet"); f.save(late); rememberReleases(f.addons[0], [late]); f.open();
  press("remind");
  await f.tick(Date.parse(late.released) - Date.now());
  assert.equal(f.notice.textContent, "");
  assert.deepEqual(f.notifications, []);
  assert.deepEqual(f.requests, []);
});

test("all-day reminders keep the release day and use a labelled local reminder time across a DST change", async t => {
  const f = await fixture(t, { now: Date.parse("2027-03-14T06:30:00Z") });
  const { rememberReleases } = await f.api();
  f.save(movie()); rememberReleases(f.addons[0], [movie()]);
  f.alerts.startEpisodeAlerts(f.notice);
  assert.ok(f.alerts.episodeAlertSettings().edit("toggle-alerts"));
  f.open();
  assert.match(cal().textContent, /09:00/);
  press("remind");
  await f.tick(Date.parse("2027-03-14T16:00:00Z") - Date.now() - 1);
  assert.equal(f.notice.textContent, "");
  await f.tick(1);
  assert.match(f.notice.textContent, /release/i);
  assert.deepEqual(f.notifications, []);
});

test("measured successful playback only, scoped to exact title, video, consent generation and installation", async t => {
  const f = await fixture(t);
  const { rememberReleases, captureReleaseQuality } = await f.api();
  f.save(movie(), series); rememberReleases(f.addons[0], [movie(), series], true); f.open();
  const capture = () => captureReleaseQuality(f.addons[0], series, series.videos[0]);
  assert.equal(capture(), undefined);
  press("quality");
  const proof = capture();
  const played = { kind: "played", width: 1920, height: 1080 };
  proof(f.addons[1].transportUrl, { kind: "failed", width: 3840, height: 2160 });
  proof(f.addons[1].transportUrl, { kind: "played" });
  proof("https://unknown.invalid", played);
  f.open();
  assert.doesNotMatch(cal().textContent, /First verified/);
  proof(f.addons[1].transportUrl, played);
  f.open();
  const found = () => [...cal().querySelectorAll("[data-release-row]")].filter(row => row.textContent.includes("First verified"));
  assert.equal(found().length, 1);
  assert.match(found()[0].textContent, /S2 E3.*First verified HD/s);
  proof(f.addons[1].transportUrl, { ...played, width: 3840, height: 2160 }); f.open();
  assert.match(found()[0].textContent, /First verified 4K/);
  press("quality"); press("quality"); proof(f.addons[1].transportUrl, played); f.open();
  assert.equal(found().length, 0);
  capture()(f.addons[1].transportUrl, played); f.open();
  assert.equal(found().length, 1);
  await f.tick(15 * minute);
  assert.equal(found().length, 0);
  assert.deepEqual(f.notifications, []);
  assert.deepEqual(f.requests, []);
});

test("guide matches exact eligible occurrences only and rechecks watch, remember, reminder and expiration on TV", async t => {
  const f = await fixture(t, { tv: true });
  const { rememberReleases } = await f.api();
  const live = await import("../views/live.ts" + f.query);
  f.save(movie(), series); rememberReleases(f.addons[0], [movie(), series], true);
  const listings = {
    known: [{ id: "tt110", title: "Film", released: at(-5) }, { id: "event2", title: "New episode", seriesId: "tt120", episodeId: "tt120:2:3", released: at(5) },
      { id: "end", title: "Next", released: at(40) }],
    similar: [{ id: "other", title: "Shared name", released: at(-10) }],
    conflict: [{ id: "tt110", movieId: "tt999", title: "Shared name", released: at(-9) }, { id: "next", title: "Next", released: at(20) }],
    conflictingRefs: [{ id: "episode", movieId: "tt110", imdbId: "tt999", title: "Film", released: at(-6) }, { id: "next", title: "Next", released: at(21) }],
    wrongSeason: [{ id: "episode", seriesId: "tt120", episodeId: "tt120:2:3", season: 4, episode: 3, title: "Bad", released: at(6) },
      { id: "next", title: "Next", released: at(20) }],
    estimated: [{ id: "tt110", title: "Shared name", released: at(-10) }],
    withdrawn: [{ id: "tt110", title: "Off air", released: at(-10), withdrawn: true }, { id: "next", title: "Next", released: at(20) }],
    cancelled: [{ id: "tt110", title: "Off air", released: at(-10), behaviorHints: { status: "Cancelled" } }, { id: "next", title: "Next", released: at(20) }],
    restricted: [{ id: "tt110", title: "Shared name", released: at(-10), blocked: true }, { id: "next", title: "Next", released: at(20) }],
  };
  const reads = [];
  globalThis.fetch = async url => {
    reads.push(url);
    if (url.includes("/catalog/")) return Response.json({ metas: Object.keys(listings).map(id => ({ type: "tv", id, name: "Station " + id })) });
    const id = url.split("/").at(-1).split(".")[0];
    return Object.defineProperty(Response.json({ meta: { id, type: "tv", videos: listings[id] } }), "url", { value: url });
  };
  location.hash = "#/live";
  live.renderLive(f.host, [f.addons[0]]);
  await live.loadLive([f.addons[0]]);
  press(find('[data-view="guide"]')); await flush(); await flush();
  const count = reads.length;
  press(find('[data-action="live-calendar"]'));
  assert.match(cal().textContent, /Station known/);
  assert.doesNotMatch(cal().textContent, /Station (?:similar|conflict|wrongSeason|estimated|restricted|withdrawn|cancelled)/);
  assert.equal(cal().querySelectorAll("[data-cal=watch]").length, 1);
  assert.equal(cal().querySelectorAll("[data-cal=programme]").length, 1);
  press("programme");
  assert.equal(control("programme").getAttribute("aria-pressed"), "true");
  press("programme");
  press("channel");
  assert.equal(control("channel").getAttribute("aria-pressed"), "true");
  press("close");
  press(find('[data-action="live-calendar"]'));
  assert.equal(control("channel").getAttribute("aria-pressed"), "true");
  const watch = control("watch");
  press(watch);
  assert.match(location.hash, /^#\/detail\/tv\/known\?station=station\.[a-f0-9]{64}$/);
  const target = live.liveChannelLookup("tv", "known");
  assert.equal(target?.allowsSharedSources, false, "calendar watch must pin the confirmed installation");
  location.hash = "#/live";
  await f.tick(15 * minute);
  watch.click();
  assert.equal(location.hash, "#/live");
  assert.equal(control("watch"), null);
  assert.equal(reads.length, count);
});

test("real Detail uses the original provider and a confirmed playback outcome, including focused movie handoff", async t => {
  const f = await fixture(t);
  f.save(movie()); f.open(); press("quality");
  const { openDetail, closeDetail, handleDetailClick } = await import("../views/detail.ts" + f.query);
  const { calendarRows } = await f.api();
  const detail = document.body.appendChild(document.createElement("div"));
  const url = "https://media.invalid/feature.mp4";
  globalThis.sink = [];
  globalThis.fetch = async path => {
    f.requests.push(path);
    if (path.includes("/meta/")) return Response.json({ meta: movie() });
    return Response.json({ streams: path.includes("private-1") ? [{ url, name: "Filmed in 4K" }] : [] });
  };
  location.hash = "#/detail/movie/tt110";
  await openDetail(detail, f.addons, "movie", "tt110"); await flush();
  assert.equal(calendarRows(f.addons)[0].providerName, "Cinema · 1");
  await handleDetailClick(detail.querySelector('[data-action="play-best"]')); await flush();
  assert.equal(sink.length, 1);
  const outcome = sink[0].options.onSourceOutcome;
  outcome(url, { kind: "played" });
  assert.equal(calendarRows(f.addons)[0].proof, undefined, "4K labels are not measurements");
  outcome(url, { kind: "played", width: 1280, height: 720 });
  assert.equal(calendarRows(f.addons)[0].proof.tier, "HD");
  outcome(url, { kind: "failed", code: 3 });
  assert.equal(calendarRows(f.addons)[0].proof, undefined);
  closeDetail();
  outcome(url, { kind: "played", width: 3840, height: 2160 });
  assert.equal(calendarRows(f.addons)[0].proof, undefined, "closed playback cannot claim a later success");
  const focus = { id: "tt110", installed: f.addons, provider: f.addons[0], signal: new AbortController().signal,
    current: () => true, cancel() {}, order: { backups: { selected: new Set(["deferred"]) } },
    title: Promise.resolve(movie("tt110", { releaseRegion: "IT" })) };
  await openDetail(detail, f.addons, "movie", "tt110", null, undefined, focus); await flush();
  assert.equal(calendarRows(f.addons)[0].region, "IT", "the accepted focus response replaces prior metadata");
  closeDetail();
});

test("reminders retire with withdrawn dates, membership and provider changes, and never outlive the old viewer", async t => {
  const f = await fixture(t);
  const { rememberReleases } = await f.api();
  const film = movie("tt30", { released: at(1) });
  f.save(film);
  f.alerts.startEpisodeAlerts(f.notice);
  assert.ok(f.alerts.episodeAlertSettings().edit("toggle-alerts"));
  rememberReleases(f.addons[0], [film], true);
  f.open(); press("remind");
  rememberReleases(f.addons[0], [{ ...film, released: at(2) }], true);
  await f.tick(minute);
  assert.equal(f.notice.textContent, "");
  rememberReleases(f.addons[0], [{ ...film, released: undefined }], true);
  await f.tick(minute);
  assert.equal(f.notice.textContent, "");
  rememberReleases(f.addons[0], [{ ...film, released: at(3) }], true);
  f.open(); press("remind");
  f.store.toggleLibrary(film);
  await f.tick(minute);
  assert.equal(f.notice.textContent, "");
  f.save(film);
  rememberReleases(f.addons[0], [{ ...film, released: at(4) }], true);
  f.open(); press("remind");
  f.local.values.set("vortx.web.addons.v1", "[]");
  dispatchStorage("vortx.web.addons.v1");
  await f.tick(minute);
  assert.equal(f.notice.textContent, "");
  assert.deepEqual(f.notifications, []);
});

test("all-day navigation handles civil midnight, leap months, keyboard and filter focus after clock changes", async t => {
  const f = await fixture(t, { now: Date.parse("2028-02-29T07:59:59Z") });
  const { rememberReleases } = await f.api();
  const film = movie("tt90", { released: "2028-02-29" });
  f.save(film); rememberReleases(f.addons[0], [film]);
  f.open(); press("month");
  const days = () => cal().querySelectorAll('[data-cal="day"]');
  assert.equal(days().length, 29);
  days()[27].focus(); days()[27].dispatchEvent(keydown("ArrowRight"));
  assert.equal(document.activeElement, days()[28]);
  await f.tick(1000);
  assert.equal(document.activeElement, days()[28]);
  assert.equal(days()[28].getAttribute("aria-current"), "date");
  press(days()[28]); assert.equal(cal().querySelectorAll("[data-release-row]").length, 1);
  document.hidden = true;
  document.dispatchEvent({ type: "visibilitychange" });
  assert.equal(cal().textContent, "");
  document.hidden = false;
  document.dispatchEvent({ type: "visibilitychange" });
  assert.match(cal().textContent, /Shared name/);
  control("month").dispatchEvent(keydown("Escape"));
  assert.ok(cal().hidden);
});

test("Quality opt-out retires immediately on a refused write, and the old play cannot reinstate evidence", async t => {
  const f = await fixture(t);
  const { rememberReleases, captureReleaseQuality, calendarRows } = await f.api();
  f.save(movie()); rememberReleases(f.addons[0], [movie()], true);
  f.open(); press("quality");
  const play = captureReleaseQuality(f.addons[0], movie());
  const confirm = () => play(f.addons[1].transportUrl, { kind: "played", width: 1920, height: 1080 });
  confirm();
  assert.equal(calendarRows(f.addons)[0].proof.tier, "HD");
  f.local.fault = (op, key) => { if (op === "before-set" && key.includes("episode-alerts")) throw Error("quota"); };
  press("quality"); confirm();
  assert.equal(calendarRows(f.addons)[0].proof, undefined);
  assert.match(cal().textContent, /could not save/i);
  assert.equal(control("quality").getAttribute("aria-pressed"), "false");
});

test("a reused opaque episode id cannot transfer consent, reminder or measured quality to different coordinates", async t => {
  const f = await fixture(t);
  const { rememberReleases, captureReleaseQuality, calendarRows } = await f.api();
  const make = episode => ({ ...series, videos: [{ id: "same", season: 1, episode, released: at(10) }] });
  const original = make(1);
  f.save(original); rememberReleases(f.addons[0], [original], true);
  assert.ok(f.alerts.episodeAlertSettings().edit("toggle-alerts"));
  f.open(); press("remind"); press("quality");
  const proof = captureReleaseQuality(f.addons[0], original, original.videos[0]);
  proof(f.addons[0].transportUrl, { kind: "played", width: 3840, height: 2160 });
  const prior = calendarRows(f.addons)[0];
  assert.equal(prior.proof.tier, "4K");
  rememberReleases(f.addons[0], [make(2)], true);
  const changed = calendarRows(f.addons)[0];
  assert.notEqual(changed.slot.key, prior.slot.key);
  assert.equal(changed.proof, undefined);
  assert.equal(f.alerts.calendarPreferences().selected(changed.slot.key), false);
  assert.equal(f.alerts.calendarPreferences().selected(prior.slot.key), false);
  rememberReleases(f.addons[0], [original], true);
  assert.equal(calendarRows(f.addons)[0].proof, undefined, "a removed proof cannot return on a later refresh");
});

test("spoiler-safe Calendar conceals episode copy and only reveals the requested programme", async t => {
  const f = await fixture(t);
  const { rememberReleases } = await f.api();
  f.save(series); rememberReleases(f.addons[0], [series], true);
  f.open();
  assert.match(cal().textContent, /S2 E3/);
  assert.doesNotMatch(cal().innerHTML, /The return|bright/);
  press("reveal");
  assert.match(cal().textContent, /The return.*A <bright> day/s);
  press("reveal"); assert.doesNotMatch(cal().innerHTML, /The return|bright/);
  press("reveal"); press("next"); press("prev");
  assert.doesNotMatch(cal().innerHTML, /The return|bright/);
});

test("calendar rejects contradictory and private inventory without treating a pending release as availability", async t => {
  const f = await fixture(t);
  const { rememberReleases, calendarRows } = await f.api();
  const bad = [movie("tmdb:series:8"), movie("tt0000"), movie("opaque", { withdrawn: true }), movie("tt402", { private: true }),
    movie("tt403", { videos: [{ id: "slot", scheduled: true }] }),
    movie("tt404", { videos: [{ id: "slot", behaviorHints: { isLive: true } }] })];
  const episodes = { ...series, videos: [
    { ...series.videos[0], parentId: "tt555" }, { ...series.videos[1], behaviorHints: { private: true } },
    { id: "tt120:3:1", season: 3, episode: 1, released: at(7), available: false },
  ] };
  f.save(...bad, episodes);
  rememberReleases(f.addons[0], [...bad, episodes], true);
  assert.deepEqual(calendarRows(f.addons).map(r => r.video?.id), ["tt120:3:1"]);
});

test("a corrected Home date moves an armed reminder without clearing a separate Detail-only release", async t => {
  const f = await fixture(t);
  const { rememberReleases, calendarRows } = await f.api();
  const film = movie("tt30", { released: at(1) });
  f.save(film);
  f.alerts.startEpisodeAlerts(f.notice);
  assert.ok(f.alerts.episodeAlertSettings().edit("toggle-alerts"));
  const provider = f.addons[0];
  rememberReleases(provider, [{ ...film, digitalReleaseDate: at(4) }], true);
  for (const row of calendarRows(f.addons)) assert.ok(f.alerts.calendarPreferences().toggle(row.slot));
  assert.equal(f.alerts.episodeAlertSettings().value.calendar.length, 2);
  // A new metadata generation has only a sparse Home card. The stored
  // reminder for the separate digital edition still belongs to this viewer.
  dispatchStorage("vortx.web.addons.v1");
  rememberReleases(provider, [film]);
  rememberReleases(provider, [{ ...film, released: at(2) }]);
  const slots = f.alerts.episodeAlertSettings().value.calendar;
  assert.deepEqual(slots.map(row => row.when), [base + 2 * minute, base + 4 * minute]);
  await f.tick(minute);
  assert.equal(f.notice.textContent, "");
  await f.tick(minute);
  assert.match(f.notice.textContent, /release/i);
});

test("when a provider withdraws a title in Home only its own original listings and armed reminders retire", async t => {
  const f = await fixture(t);
  const { rememberReleases, calendarRows } = await f.api();
  const item = { ...series, videos: series.videos.slice(0, 1) };
  f.save(item);
  for (const addon of f.addons) rememberReleases(addon, [item], true);
  assert.ok(f.alerts.episodeAlertSettings().edit("toggle-alerts"));
  const [first, second] = calendarRows(f.addons);
  for (const row of [first, second]) assert.ok(f.alerts.calendarPreferences().toggle(row.slot));
  const sparse = { type: item.type, id: item.id, name: item.name };
  rememberReleases(f.addons[0], [sparse]);
  assert.equal(calendarRows(f.addons).length, 2);
  assert.ok(f.alerts.calendarPreferences().selected(first.slot.key));
  rememberReleases(f.addons[0], [{ ...sparse, withdrawn: true }]);
  assert.deepEqual(calendarRows(f.addons).map(row => row.slot.key), [second.slot.key]);
  assert.equal(f.alerts.calendarPreferences().selected(first.slot.key), false);
  assert.ok(f.alerts.calendarPreferences().selected(second.slot.key));
  dispatchStorage("vortx.web.addons.v1");
  rememberReleases(f.addons[1], [{ ...sparse, rights: { is_withdrawn: true } }]);
  assert.equal(f.alerts.calendarPreferences().selected(second.slot.key), false, "withdrawal retires persisted slots after restart");
});

test("live response, metadata, catalogue and header vetoes suppress every calendar station action", async t => {
  const f = await fixture(t, { tv: true });
  const { rememberReleases } = await f.api();
  const live = await import("../views/live.ts" + f.query);
  f.save(movie(), series);
  rememberReleases(f.addons[0], [movie(), series], true);
  const ids = ["ok", "response", "metadata", "header", "catalogue", "nested"];
  const reads = [];
  globalThis.fetch = async url => {
    reads.push(url);
    if (url.includes("/catalog/")) return Response.json({ metas: ids.map(id =>
      ({ type: "tv", id, name: "Station " + id, withdrawn: id === "catalogue" })) });
    const id = url.split("/").at(-1).split(".")[0];
    const videos = [{ id: "tt110", title: "Film", released: at(-5) },
      { id: "episode", seriesId: "tt120", episodeId: "tt120:2:3", title: "Next", released: at(5) },
      { id: "end", title: "Later", released: at(20) }];
    const data = { withdrawn: id === "response", meta: { id, type: "tv", videos, withdrawn: id === "metadata",
      behaviorHints: { rights: { status: id === "nested" ? "Cancelled" : "Scheduled" } } } };
    return Object.defineProperty(Response.json(data, { headers: { "X-Withdrawn": String(id === "header") } }), "url", { value: url });
  };
  location.hash = "#/live";
  live.renderLive(f.host, [f.addons[0]]);
  await live.loadLive([f.addons[0]]);
  press(find('[data-view="guide"]')); await flush(); await flush();
  for (const id of ids) assert.ok(reads.some(url => url.endsWith("/" + id + ".json")));
  press(find('[data-action="live-calendar"]'));
  assert.match(cal().textContent, /Station ok/);
  assert.doesNotMatch(cal().textContent, /Station (response|metadata|header|catalogue|nested)/);
  assert.equal(cal().querySelectorAll("[data-cal=watch]").length, 1);
  assert.equal(cal().querySelectorAll("[data-cal=programme]").length, 1);
  assert.equal(cal().querySelectorAll("[data-cal=channel]").length, 2);
});

test("withdrawals on Home and Detail envelopes cannot publish otherwise valid releases", async t => {
  const f = await fixture(t);
  const { rememberReleases, calendarRows } = await f.api();
  const { catalogPages, fetchMeta } = await import("./addon.ts" + f.query);
  const addon = f.addons[0], def = addon.manifest.catalogs[1];
  const film = movie("tt900", { released: at(1) });
  f.save(film);
  for (const detail of [false, true]) {
    globalThis.fetch = async () => Response.json({ withdrawn: true, ...(detail ? { meta: film } : { metas: [film] }) });
    const item = detail ? await fetchMeta([addon], film.type, film.id, { current: () => true })
      : (await catalogPages({ addon, def }).read(() => true))[0];
    assert.equal(item.id, film.id);
    rememberReleases(addon, [item], detail);
    assert.deepEqual(calendarRows(f.addons), [], detail ? "Detail" : "Home");
  }
});

test("calendar cleans public copy without editing opaque identifiers or exposing an encoded provider token", async t => {
  const f = await fixture(t);
  const { rememberReleases } = await f.api();
  const item = { ...series, name: "Sea &amp; Sky", videos: [
    { ...series.videos[0], title: "Day &amp; Night", overview: "Dusk &amp; dawn" },
  ] };
  f.addons[0].manifest.name = "token&#61;hidden";
  f.save(item); rememberReleases(f.addons[0], [item], true);
  f.open();
  assert.match(cal().textContent, /Sea & Sky/);
  assert.doesNotMatch(cal().textContent, /token|hidden|Dusk/);
  press("reveal");
  assert.match(cal().textContent, /Day & Night.*Dusk & dawn/s);
  assert.equal(item.name, "Sea &amp; Sky");
  assert.equal(item.videos[0].id, "tt120:2:3");
});

for (const veto of ["same-page", "second-page", "second-envelope", "sparse"]) test("withdrawal " + veto, async t => {
  const f = await fixture(t);
  const { calendarRows } = await f.api();
  const board = await import("../views/board.ts" + f.query);
  const addons = f.addons.slice(0, 1);
  addons[0].manifest.catalogs = [{type: "movie", id: "movies", extraSupported: ["skip"]}];
  const film = movie("tt911", {released: at(10)});
  const dropped = {...film, withdrawn: true};
  if (veto  ===  'sparse') delete dropped.name;
  f.save(film);
  let reads = 0;
  globalThis.fetch = async () => {
    reads++;
    if (reads  ===  1) return Response.json({ metas: veto  ===  "same-page" ? [film, dropped] : [film] });
    return Response.json(veto  ===  "second-envelope" ? { withdrawn: true, metas: [film] } : { metas: [dropped] });
  };
  location.hash = "#/home";
  board.initSavedPosters();
  await board.loadBoard(addons, board.renderBoardShell(f.host, addons));
  t.after(() => board.disposeFeatured());
  if (veto  ===  "same-page") {
    assert.equal(calendarRows(addons).length, 0, 'same-page withdrawal overrides original');
    return;
  }
  const [first] = calendarRows(addons);
  assert.ok(first);
  assert.ok(f.alerts.episodeAlertSettings().edit("toggle-alerts"));
  assert.ok(f.alerts.calendarPreferences().toggle(first.slot));
  const more = find(".catalog-more");
  assert.ok(more); more.click(); await flush(); await flush();
  assert.equal(reads, 2);
  assert.deepEqual([calendarRows(addons).length, f.alerts.calendarPreferences().selected(first.slot.key)], [0, false], "later withdrawal retires both date and reminder");
});

test("upcoming calendar mirrors RTL horizontal keys only", async t => {
  const f = await fixture(t);
  const { rememberReleases } = await f.api();
  f.save(movie()); rememberReleases(f.addons[0], [movie()]);
  globalThis.getComputedStyle = () => ({visibility: "visible", direction: "rtl"});
  f.open(); press("month");
  const days = cal().querySelectorAll('[data-cal="day"]');
  days[9].focus();
  const step = key=> {document.activeElement.dispatchEvent(keydown(key));return days.indexOf(document.activeElement);};
  assert.deepEqual([step("ArrowLeft"), step("ArrowDown"), step("ArrowRight"), step("ArrowUp")], [10, 17, 16, 9]);
});

test("withdrawal survives refused device edits", async t => {
  const f = await fixture(t);
  const { rememberReleases, calendarRows } = await f.api();
  const item = movie("tt77", { released: at(1) });
  f.save(item); rememberReleases(f.addons[0], [item]);
  f.alerts.startEpisodeAlerts(f.notice);
  assert.ok(f.alerts.episodeAlertSettings().edit("toggle-alerts"));
  assert.ok(f.alerts.calendarPreferences().toggle(calendarRows(f.addons)[0].slot));
  f.local.fault = (op, key)=> {if (op === "before-set" && key.includes("episode-alerts")) throw Error("full");};
  rememberReleases(f.addons[0], [{...item, withdrawn: true}]);
  assert.equal(calendarRows(f.addons).length, 0);
  f.local.fault = undefined;
  rememberReleases(f.addons[0], [item]);
  const slot = calendarRows(f.addons)[0].slot;
  assert.equal(f.alerts.calendarPreferences().selected(slot.key), false);
  assert.ok(f.alerts.calendarPreferences().toggle(slot), "viewer can explicitly choose a newly observed release");
  assert.ok(f.alerts.calendarPreferences().toggle(slot));
  await f.tick(60000);
  assert.equal(f.notice.textContent, "");
});

test("Calendar retires when local maturity options change before notification", async t => {
  const f = await fixture(t);
  const { rememberReleases, calendarRows } = await f.api();
  const m = movie("tt911", {released: at(2), certification: "18"});
  f.save(m); rememberReleases(f.addons[0], [m], true);
  f.open(); const detail = control("detail");
  assert.ok(detail);
  const roster = JSON.parse(f.local.values.get("vortx.web.profiles.v1"));
  roster[0].maturityCeiling = 12;
  f.local.values.set("vortx.web.profiles.v1", JSON.stringify(roster));
  detail.click();
  assert.deepEqual([location.hash, calendarRows(f.addons).length], ["#/library", 0]);
});

test("every separately hidden title or country spelling preserves public search and cast", async t => {
  const f = await fixture(t);
  const {searchFacts} = await import("./searchIntent.ts" + f.query);
  const {detailMeta} = await import("./addon.ts" + f.query);
  const denied = [];
  for (const category of ["alternateName", "alternateNames", "alternateTitle", "alternateTitles", "alternativeTitles",
  "originalTitle", "originalName", "alias", "aliases", "aka", "akas", "transliteration", "transliterations",
  "romanizedTitle", "romaji", "localizedTitle", "translatedTitle", "otherTitles", "region", "regions", "country", "countries", "originCountry", "productionCountries", "countryOfOrigin"]) {
    const raw = movie("tt619", {released: "2020-04-24", cast: ["Public Name"], links: [{category, name: "Hidden", hidden: true}, {category: "alias", name: "Independent"}]});
    const normalized = detailMeta(raw, "movie", raw.id, f.addons[0]);
    const facts = searchFacts(normalized, () => true);
    if (!facts || facts.people[0] !== "Public Name" || facts.aliases[0] !== "Independent" || facts.aliases.includes("Hidden") || facts.region.includes("Hidden")) denied.push(category);
  }
  assert.deepEqual(denied, []);
});
