import test, { beforeEach } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

registerHooks({ resolve(specifier, context, next) {
  if (specifier === "../styles/live.css") return { url: "data:text/javascript,", shortCircuit: true };
  if (specifier === "../lib/player" && context.parentURL.endsWith("detail.ts")) {
    return { url: "data:text/javascript," + encodeURIComponent(`
      export const play=()=>{throw Error("unexpected playback")}, currentPlayToken=()=>0;
      export const isPlayerOpen=()=>false, close=()=>{}, setSkipSegments=()=>{};`), shortCircuit: true };
  }
  if (context.parentURL?.endsWith("/tvnav.ts") && ["./player", "./playerControls"].includes(specifier)) {
    return { url: "data:text/javascript,export const isPlayerOpen=()=>false, dismissPlayerSurface=()=>false, close=()=>{}, hidePlayerControls=()=>false;", shortCircuit: true };
  }
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL)
    return { url: new URL(specifier + ".ts", context.parentURL).href, shortCircuit: true };
  return next(specifier, context);
} });
globalThis.HTMLElement = class extends EventTarget {};
const dom = createFakeDom({ Base: HTMLElement });
globalThis.document = dom.document;
document.querySelector = selector => document.documentElement.querySelector(selector);
document.querySelectorAll = selector => document.documentElement.querySelectorAll(selector);
document.documentElement.style = { setProperty() {}, removeProperty() {} };
globalThis.location = { hash: "#/live", href: "https://app.invalid/" };
globalThis.CSS = { escape: String };
globalThis.MutationObserver = class { observe() {} };
globalThis.requestAnimationFrame = () => 0;
globalThis.getComputedStyle = () => ({ visibility: "visible" });
const host = document.body.appendChild(document.createElement("main"));
host.id = "main";
const detail = document.body.appendChild(document.createElement("div"));
const saved = new Map();
let quota, unreadable;
globalThis.localStorage = {
  getItem(k) { if (unreadable) throw Error("unreadable"); return saved.get(k) ?? null; },
  setItem(k, v) { if (quota) throw Error("quota"); saved.set(k, v); },
  removeItem(k) { if (quota) throw Error("quota"); saved.delete(k); },
  get length() { return saved.size; }, key: i => [...saved.keys()][i],
};
globalThis.sessionStorage = { getItem: () => null };
globalThis.window = Object.assign(new EventTarget(), { webOS: {}, localStorage,
  clearTimeout() {}, setTimeout: () => 1, setInterval: () => 1, clearInterval() {} });
const auth = "vortx.session.v1", scope = "account.synthetic-owner", selection = "vortx.web.activeProfile.v1." + scope;
const session = n => JSON.stringify({ token: "test-" + n, account: { id: "synthetic-owner" }, dataKey: btoa(n.repeat(32)) });
saved.set(auth, session("a"));
const { startSessionAuthority } = await import("./vault.ts");
startSessionAuthority();
const { initTvPlatform } = await import("./tvnav.ts");
initTvPlatform();
const profiles = await import("./profiles.ts");
const store = await import("./store.ts");
const { channelsFrom, LivePrefs } = await import("./liveGuide.ts");
const { renderLive, loadLive, liveChannelLookup } = await import("../views/live.ts");
const { openDetail, closeDetail } = await import("../views/detail.ts");
const { renderAddons, wireAddons } = await import("../views/addons.ts");
const { catalogRefs, catalogPages } = await import("./addon.ts");
const url = "https://provider.invalid/private-path/manifest.json";
const addon = { transportUrl: url, manifest: { id: "synthetic-playlist", name: "Example", resources: ["catalog", "meta", "stream"],
  behaviorHints: { configurable: true }, catalogs: [{ id: "lineup", type: "tv", name: "TV" }] } };
const cards = [
  { id: "secret-id", type: "tv", name: "Secret Station", groups: ["Private Group", "Shared"], logo: "https://art.invalid/private" },
  { id: "other", type: "tv", name: "Public Station", groups: ["Shared"] },
  { id: "third", type: "tv", name: "Third Station", groups: ["Shared"] },
];
const rows = channelsFrom([{ addonBase: url, items: cards }]);
const base = Date.parse("2027-02-01T12:00:00Z");
let now;
Date.now = () => now;
const requests = [];
const tick = () => new Promise(resolve => setImmediate(resolve));
const find = selector => host.querySelector(selector);
const action = (name, i) => '[data-action="live-' + name + '"]' + (i == null ? "" : '[data-index="' + i + '"]');
const press = (name, i) => {
  const node = find(action(name, i));
  assert.ok(node && !node.disabled && !node.closest("[hidden]"), "available " + name);
  node.focus();
  node.click();
};
const storageEvent = key => window.dispatchEvent(Object.assign(new Event("storage"), { key }));
function project(changes = {}) {
  const owner = { id: "main", name: "Main", binding: "binding-one", main: true, kids: false, restricted: false,
    pending: false, locked: false, settings: { disabledAddons: [] }, look: {}, ...changes };
  const roster = [owner, { ...owner, id: "other", name: "Other", main: false, binding: "binding-two" }];
  const entries = [{ identity: "example", addon }];
  profiles.setNativeProfiles(scope, roster);
  store.setNativeAccountProjection({ scope, profiles: roster, ownerAddons: entries, addonsByProfile: { main: entries, other: entries },
    addonOrderByProfile: { main: ["example"], other: ["example"] }, continueByProfile: { main: cards }, libraryByProfile: { main: cards }, watchlistByProfile: { main: cards } });
}
async function show() {
  location.hash = "#/live";
  renderLive(host, [addon]);
  await loadLive([addon]);
  await tick();
}
beforeEach(() => {
  closeDetail();
  detail.innerHTML = "";
  host.innerHTML = "";
  document.hidden = false;
  now = base;
  quota = unreadable = false;
  saved.clear();
  saved.set(auth, session("a"));
  storageEvent(auth);
  saved.set(selection, "main");
  project();
  requests.length = 0;
  globalThis.fetch = async raw => {
    const path = new URL(raw).pathname;
    requests.push(path);
    if (path.includes("/catalog/")) return Response.json({ metas: cards });
    if (path.includes("/stream/")) return Response.json({ streams: [] });
    const id = path.match(/\/meta\/tv\/(.*)\.json$/)?.[1];
    if (!id) return new Response("", { status: 404 });
    const item = cards.find(row => row.id === id);
    return Object.defineProperty(Response.json({ meta: { ...item, videos: [
      { id: id + "-game", title: id === "secret-id" ? "Secret Match" : "Open Match", released: new Date(base - 60000).toISOString() },
    ] } }), "url", { value: new URL(raw).href });
  };
});

test("a group lock covers every alias, guide, TV navigation, reminders, recent rows and backups", async () => {
  const memory = new LivePrefs(localStorage, "main");
  memory.recordOpened(rows[0].stationKey);
  memory.recordOpened(rows[1].stationKey);
  memory.toggleFavourite(rows[0].stationKey);
  memory.toggleReminder({ channelKey: rows[0].stationKey, title: "Secret Reminder", channelName: "Secret Station", start: base + 60000, end: base + 1800000 });
  await show();
  assert.match(host.textContent, /Secret Station/);
  press("locks");
  press("list-lock", 0);
  press("apply-list");
  assert.ok(document.activeElement === find(action("list-back")), "review defaults to cancel");
  press("list-confirm");
  assert.ok(document.activeElement === find(action("locks")));
  assert.doesNotMatch(host.innerHTML, /Secret|Private Group|art\.invalid|secret-id/);
  assert.match(host.textContent, /Public Station/);
  requests.length = 0;
  find(action("view") + '[data-view="guide"]').click();
  await tick();
  assert.ok(requests.some(p => p.includes("/other.json")));
  assert.ok(requests.every(p => !p.includes("secret-id")), "no locked guide lookup");
  assert.doesNotMatch(host.innerHTML, /Secret|Private Group|art\.invalid/);
  press("agenda");
  assert.doesNotMatch(host.innerHTML, /Secret|Private Group|art\.invalid/);
  document.activeElement.dispatchEvent(keydown("Escape"));
  press("locks");
  assert.doesNotMatch(host.innerHTML, /Secret|Private Group|art\.invalid/);
  assert.match(host.textContent, /Locked group 1/);
  press("list-back");
  location.hash = "#/detail/tv/secret-id?station=" + rows[0].stationKey;
  assert.equal(liveChannelLookup("tv", "secret-id"), undefined);
  const { LIVE_LOCKS_KEY } = await import("./liveLocks.ts");
  assert.doesNotMatch(saved.get(LIVE_LOCKS_KEY), /Secret|secret|Shared|Private|binding|synthetic|art\.invalid|manifest|provider/);
});

test("unverified cards and direct routes cannot recover a locked channel by changing type or omitting the station", async () => {
  await show();
  press("locks");
  press("list-channels", 0);
  press("list-lock", 0);
  press("apply-list");
  press("list-confirm");
  assert.equal(catalogRefs([addon]).length, 0);
  assert.deepEqual(store.nativeLibraryItems(), []);
  assert.deepEqual(store.nativeWatchlistItems(), []);
  const mixed = { addon, def: { id: "mixed", type: "movie" } };
  assert.deepEqual(await catalogPages(mixed).read(() => true), []);
  requests.length = 0;
  for (const type of ["tv", "TV", "movie"]) {
    location.hash = "#/detail/" + type + "/secret-id";
    await openDetail(detail, [addon], type, "secret-id");
    assert.doesNotMatch(detail.innerHTML, /Secret|art\.invalid/);
    assert.ok(detail.querySelector('a[href="#/live"]'));
  }
  assert.equal(requests.length, 0);
  saved.set(selection, "other");
  storageEvent(selection);
  await show();
  assert.equal(find(action("locks")), null);
  assert.doesNotMatch(host.innerHTML, /Secret|art\.invalid/);
  press("organise");
  assert.doesNotMatch(host.innerHTML, /Secret|art\.invalid/);
});

test("an expired, hidden, stale or failed confirmation never removes a lock", async () => {
  await show();
  press("locks"); press("list-lock", 0); press("apply-list"); press("list-confirm");
  const { LIVE_LOCKS_KEY } = await import("./liveLocks.ts");
  const locked = saved.get(LIVE_LOCKS_KEY);
  for (const change of ["expired", "hidden", "route", "profile", "quota", "revision"]) {
    now = base;
    quota = document.hidden = false;
    saved.set(selection, "main");
    await show();
    press("locks"); press("list-remove", 0); press("apply-list");
    if (change === "expired") now += 61000;
    if (change === "hidden") document.hidden = true;
    if (change === "route") location.hash = "#/settings";
    if (change === "profile") saved.set(selection, "other");
    if (change === "quota") quota = true;
    if (change === "revision") {
      const outstanding = find(action("list-confirm"));
      assert.ok(outstanding && !outstanding.disabled);
      storageEvent(auth);
      assert.equal(find(action("list-confirm")), null, "retire the outstanding confirmation on authority loss");
      outstanding.click();
    } else press("list-confirm");
    assert.equal(saved.get(LIVE_LOCKS_KEY), locked, change);
    assert.doesNotMatch(host.innerHTML, /Secret|Private Group/);
  }
  await show();
  press("locks"); press("list-remove", 0); press("apply-list"); press("list-confirm");
  assert.equal(saved.get(LIVE_LOCKS_KEY), undefined);
  assert.match(host.textContent, /Secret Station/);
});

test("a source edit lock covers installed links, Configure, backup import and lineup edits without hiding the guide", async () => {
  await show();
  press("locks"); press("list-protect"); press("apply-list"); press("list-confirm");
  assert.match(host.textContent, /Public Station/);
  assert.equal(find(action("organise")), null);
  assert.equal(find(action("alternatives")), null);
  location.hash = "#/addons";
  renderAddons(host, [addon], () => assert.fail("unexpected change"));
  wireAddons(host);
  assert.equal(find("#addon-form button").disabled, true);
  assert.equal(find('[data-action="remove-addon"]'), null);
  assert.equal(find('a[target="_blank"]'), null);
  requests.length = 0;
  assert.equal(store.removeAddon(url), false);
  await assert.rejects(store.addAddon(url), /Live/);
  assert.equal(requests.length, 0);
  const key = "vortx.web.addons.v1";
  saved.set(key, JSON.stringify([url]));
  assert.equal(store.importBackup(JSON.stringify({ data: { [key]: [] } })), false);
  assert.doesNotMatch(store.exportBackup(), /private-path/);
  await show();
  press("locks"); press("list-protect"); press("apply-list"); press("list-confirm");
  assert.equal(store.addonMembershipNotice(), null);
});

test("a different owner generation and a reused profile ID cannot remove another owner's device restrictions", async () => {
  await show();
  press("locks"); press("list-lock", 0); press("apply-list"); press("list-confirm");
  project({ binding: "rebound" });
  await show();
  assert.equal(find(action("locks")), null);
  assert.doesNotMatch(host.innerHTML, /Secret|art\.invalid/);
  project();
  saved.set(auth, session("b"));
  storageEvent(auth);
  await show();
  assert.equal(find(action("locks")), null);
  assert.doesNotMatch(host.innerHTML, /Secret|art\.invalid/);
});

test("locked groups cover late members, duplicate memberships and damaged storage without crossing playlists", async () => {
  await show();
  press("locks"); press("list-lock", 0); press("apply-list"); press("list-confirm");
  const { liveLocks, LIVE_LOCKS_KEY } = await import("./liveLocks.ts");
  const current = liveLocks();
  const later = channelsFrom([{ addonBase: url, items: [
    { ...cards[0], groups: ["Shared"] }, { ...cards[1], groups: ["Private Group"] },
  ] }, { addonBase: "https://separate.invalid/manifest.json", items: [cards[0]] }]);
  assert.deepEqual(current.visible(later), [later[2]]);
  assert.equal(current.allowsTitle({ id: "movie", type: "movie" }), true);
  saved.set(LIVE_LOCKS_KEY, "{damaged");
  assert.equal(current.current(), false);
  assert.deepEqual(current.visible(rows), []);
  assert.deepEqual(liveLocks().visible(rows), []);
  assert.equal(liveLocks().protectedSettings, true);
  unreadable = true;
  assert.deepEqual(liveLocks().visible(rows), []);
  assert.equal(liveLocks().allowsTitle(cards[0]), false);
});

test("a visible channel still opens only its own station, then an incoming lock retires the whole Detail overlay", async () => {
  const { LIVE_LOCKS_KEY } = await import("./liveLocks.ts");
  await show();
  press("locks"); press("list-lock", 0); press("apply-list"); press("list-confirm");
  const first = saved.get(LIVE_LOCKS_KEY);
  press("locks"); press("list-channels", 0); press("list-lock", 0); press("apply-list"); press("list-confirm");
  const second = saved.get(LIVE_LOCKS_KEY);
  saved.set(LIVE_LOCKS_KEY, first);
  storageEvent(LIVE_LOCKS_KEY);
  await show();
  requests.length = 0;
  location.hash = "#/detail/tv/other?station=" + rows[1].stationKey;
  const lookup = liveChannelLookup("tv", "other");
  assert.ok(lookup?.accepts?.(rows[1].stationKey, url));
  assert.equal(lookup.allowsSharedSources, false);
  await openDetail(detail, [addon], "tv", "other", null, lookup);
  assert.match(detail.textContent, /Public Station/);
  assert.ok(requests.every(path => !path.includes("secret-id")));
  saved.set(LIVE_LOCKS_KEY, second);
  assert.equal(lookup.accepts(rows[1].stationKey, url), false, "withdrawal precedes the delayed storage event");
  storageEvent(LIVE_LOCKS_KEY);
  assert.doesNotMatch(detail.innerHTML, /Public Station|Open Match|art\.invalid/);
  assert.doesNotMatch(host.innerHTML, /Public Station|Open Match|art\.invalid/);
});

test("putting a review in the background and returning cannot resume a previous approval", async () => {
  const { LIVE_LOCKS_KEY } = await import("./liveLocks.ts");
  await show();
  press("locks"); press("list-lock", 0); press("apply-list");
  const confirm = find(action("list-confirm"));
  document.hidden = true;
  document.dispatchEvent(new FakeEvent("visibilitychange"));
  document.hidden = false;
  document.dispatchEvent(new FakeEvent("visibilitychange"));
  confirm.click();
  assert.equal(saved.has(LIVE_LOCKS_KEY), false);
  assert.equal(find(action("list-confirm")), null);
});

test("a missing explicit profile selection, non-main profile and incomplete adult proof never expose lock edits", async () => {
  saved.delete(selection);
  await show();
  assert.equal(find(action("locks")), null);
  saved.set(selection, "main");
  for (const change of [{ main: false }, { pending: true }, { locked: true }, { kids: true }, { restricted: true }]) {
    project(change);
    await show();
    assert.equal(find(action("locks")), null);
  }
});

test("a channel lock admits only the bare IMDb series calendar and still blocks explicit schedules", async () => {
  await show();
  press("locks"); press("list-lock", 0); press("apply-list"); press("list-confirm");
  const schedule = { hasScheduledVideos: true };
  const series = { id:"tt9335498", type:"series", name:"Demon Slayer", behaviorHints:schedule };
  const blocked = [
    ...["tt12345", "tt12345678901", "tt1234567:1:2", "tmdb:1234567", "tt12345x"].map(id => ({ id })),
    ...["movie", "tv", "channel"].map(type => ({ type })),
    ...["defaultVideoId", "featuredVideoId"].map(key => ({ behaviorHints:{ ...schedule, [key]:"special" } })),
    ...["isLive", "live", "scheduled", "isScheduled", "is_live", "is_scheduled", "has_scheduled_videos"].flatMap(key =>
      [{ [key]:true }, { behaviorHints:{ ...schedule, [key]:true } }]),
    { hasScheduledVideos:true }, { behaviorHints:{ hasScheduledVideos:"yes" } },
  ];
  const metas = [series, ...blocked.map((flags, i) => ({ ...series, name:"Blocked " + i, ...flags }))];
  globalThis.fetch = async () => Response.json({ metas });
  const results = await catalogPages({ addon, def:{ id:"mixed", type:"series" } }).read(() => true);
  assert.deepEqual(results.map(c => c.name), [series.name]);
  const { isSchedule } = await import("./series.ts");
  for (const item of metas) assert.equal(isSchedule(item), item !== series, item.name);
});

test("an unverified schedule arriving as a movie cannot leak via a poster, preview or direct playback", async () => {
  await show();
  press("locks"); press("list-lock", 0); press("apply-list"); press("list-confirm");
  const mixed = { addon, def: { id: "mixed", type: "movie" } };
  const fakeMovie = { id: "late", type: "movie", name: "Secret Show", behaviorHints: { hasScheduledVideos: true } };
  const movie = { id: "other-film", type: "movie", name: "Open Film" };
  const reads = [];
  globalThis.fetch = async link => {
    reads.push(link);
    if (link.includes("/catalog/")) return Response.json({ metas: [fakeMovie, movie] });
    if (link.includes("/meta/")) return Response.json({ meta: fakeMovie });
    throw Error("unexpected read");
  };
  const results = await catalogPages(mixed).read(() => true);
  assert.deepEqual(results.map(c => c.name), ["Open Film"]);
  location.hash = "#/detail/movie/late";
  await openDetail(detail, [addon], "movie", "late");
  assert.doesNotMatch(detail.innerHTML, /Secret Show/);
  assert.equal(reads.some(link => link.includes("/stream/")), false);
});

test("stale Configure and install controls are retired when another tab adds a source lock", async () => {
  const { LIVE_LOCKS_KEY } = await import("./liveLocks.ts");
  await show();
  press("locks"); press("list-protect"); press("apply-list"); press("list-confirm");
  const second = saved.get(LIVE_LOCKS_KEY);
  saved.delete(LIVE_LOCKS_KEY);
  storageEvent(LIVE_LOCKS_KEY);
  location.hash = "#/addons";
  renderAddons(host, [addon], () => assert.fail("unexpected change"));
  wireAddons(host);
  const link = find('a[target="_blank"]');
  assert.ok(link);
  saved.set(LIVE_LOCKS_KEY, second);
  const event = new FakeEvent("click", { bubbles: true, cancelable: true });
  link.dispatchEvent(event);
  assert.equal(event.defaultPrevented, true);
  storageEvent(LIVE_LOCKS_KEY);
  assert.equal(find('a[target="_blank"]'), null);
  assert.equal(find("#addon-form button")?.disabled, true);
});

test("Discover cannot reopen an old preview during a lock change, and withdraws mounted artwork", async () => {
  const { LIVE_LOCKS_KEY } = await import("./liveLocks.ts");
  const { renderDiscoverShell, loadDiscover, disposeDiscover } = await import("../views/discover.ts");
  await show();
  press("locks"); press("list-lock", 0); press("apply-list"); press("list-confirm");
  const locked = saved.get(LIVE_LOCKS_KEY);
  saved.delete(LIVE_LOCKS_KEY);
  storageEvent(LIVE_LOCKS_KEY);
  location.hash = "#/discover/tv";
  renderDiscoverShell(host, [addon], "tv");
  await loadDiscover([addon], "tv");
  assert.match(host.textContent, /Secret Station/);
  const trigger = find(".discover-guide-trigger");
  assert.ok(trigger);
  requests.length = 0;
  saved.set(LIVE_LOCKS_KEY, locked);
  trigger.click();
  assert.equal(requests.length, 0);
  assert.equal(find("#discover-preview"), null);
  storageEvent(LIVE_LOCKS_KEY);
  assert.doesNotMatch(host.innerHTML, /Secret Station|art\.invalid/);
  disposeDiscover();
});

test("source settings protected in a different playlist cannot disable unrelated lineup controls", async () => {
  const { LIVE_LOCKS_KEY } = await import("./liveLocks.ts");
  await show();
  press("locks"); press("list-protect"); press("apply-list"); press("list-confirm");
  const raw = JSON.parse(saved.get(LIVE_LOCKS_KEY));
  raw[0][0] = "a".repeat(64);
  saved.set(LIVE_LOCKS_KEY, JSON.stringify(raw));
  storageEvent(LIVE_LOCKS_KEY);
  await show();
  assert.ok(find(action("organise")));
  assert.ok(find(action("alternatives")));
  assert.equal(store.addonMembershipNotice(), null);
});

test("when locks exist, a weak legacy key cannot display a different playlist’s reminder", async () => {
  saved.set(selection, "other");
  await show();
  saved.set(selection, "main");
  const memory = new LivePrefs(localStorage, "main");
  memory.toggleReminder({ channelKey: "tv|other", title: "Unbound Reminder", channelName: "Other source", start: base + 60000, end: base + 1800000 });
  await show();
  assert.match(host.textContent, /Unbound Reminder/);
  press("locks"); press("list-lock", 0); press("apply-list"); press("list-confirm");
  assert.doesNotMatch(host.innerHTML, /Unbound Reminder|Other source/);
});

test("a lock change retires mounted Library rows, Search and Home grants without replaying a query", async () => {
  const { LIVE_LOCKS_KEY } = await import("./liveLocks.ts");
  const { addonOrder } = await import("./addonOrder.ts");
  const { renderLibrary, disposeLibrary } = await import("../views/library.ts");
  await show();
  press("locks"); press("list-lock", 0); press("apply-list"); press("list-confirm");
  const locked = saved.get(LIVE_LOCKS_KEY);
  saved.delete(LIVE_LOCKS_KEY);
  storageEvent(LIVE_LOCKS_KEY);
  location.hash = "#/library";
  const home = addonOrder([addon], "catalog", "home");
  const search = addonOrder([addon], "search");
  renderLibrary(host, [addon]);
  assert.match(host.textContent, /Secret Station/);
  requests.length = 0;
  saved.set(LIVE_LOCKS_KEY, locked);
  storageEvent(LIVE_LOCKS_KEY);
  assert.equal(home.current(), false);
  assert.equal(search.current(), false);
  assert.doesNotMatch(host.innerHTML, /Secret Station|art\.invalid/);
  assert.equal(requests.length, 0);
  disposeLibrary();
});

test("the same configured provider cannot evade a lock by spelling its host differently", async () => {
  await show();
  press("locks"); press("list-lock", 0); press("list-protect"); press("apply-list"); press("list-confirm");
  const { liveLocks } = await import("./liveLocks.ts");
  const locks = liveLocks();
  for (const equivalent of [url.replace("provider.invalid", "PROVIDER.invalid:443"), url + "#fragment",
    url.replace("https://", "stremio://")]) {
    assert.equal(locks.protects(equivalent), true);
    assert.equal(locks.visible([{ ...rows[0], addonBase: equivalent }]).length, 0);
  }
  assert.equal(locks.protects(url.replace("private-path", "another-path")), false);
});

test("a new member of a locked group vetoes aliases across types without crossing providers", async () => {
  await show();
  press("locks"); press("list-lock", 0); press("apply-list"); press("list-confirm");
  const { liveLocks } = await import("./liveLocks.ts");
  const locks = liveLocks();
  const alias = { id: "future", type: "channel", groups: ["Shared"], name: "A member" };
  const late = { ...alias, type: "tv", groups: ["Private Group"] };
  const next = channelsFrom([{ addonBase: url, items: [alias, late] }, { addonBase: url + "?other", items: [alias] }]);
  assert.deepEqual(locks.visible(next), [next[2]]);
  assert.equal(locks.allowsTitle({ id: "future", type: " TV " }), false);
});

test("unreadable device restrictions give an accessible error instead of exposing channels or hanging", async () => {
  const { LIVE_LOCKS_KEY } = await import("./liveLocks.ts");
  saved.set(LIVE_LOCKS_KEY, "broken");
  await show();
  assert.doesNotMatch(host.innerHTML, /Secret|art\.invalid|Public Station/);
  assert.match(find('[role="alert"]').textContent, /locks.*storage/i);
  assert.equal(requests.length, 0);
});

test("lock review returns TV focus and announces the saved change without naming hidden channels", async () => {
  await show();
  press("locks"); press("list-lock", 0); press("apply-list"); press("list-confirm");
  assert.equal(document.activeElement, find(action("locks")));
  assert.match(find("#live-lineup-note").textContent, /locks saved/i);
  assert.doesNotMatch(host.innerHTML, /Secret|art\.invalid/);
});

test("native and browser saves and progress reject unverified schedule flags before conversion", async () => {
  await show();
  press("locks"); press("list-lock", 0); press("apply-list"); press("list-confirm");
  const late = { id: "late", type: "movie", name: "Secret Show", behaviorHints: { hasScheduledVideos: true },
    t: 100000, d: 1000000, updatedAt: 10000 };
  const key = "vortx.web.library.v1." + scope + ".main.binding-one";
  saved.set(key, JSON.stringify([late]));
  cards.push(late);
  try {
    assert.deepEqual(store.nativeLibraryItems(), []);
    assert.deepEqual(store.nativeWatchlistItems(), []);
    assert.deepEqual(store.browserLibraryItems(), []);
    assert.deepEqual(store.continueWatching(), []);
    assert.equal(saved.get(key), JSON.stringify([late]));
  } finally {
    cards.pop();
  }
});

test("unbound metadata and stream reads cannot target locked titles, default video IDs or episodic aliases", async () => {
  const { fetchMeta, fetchStreams } = await import("./addon.ts");
  await show();
  press("locks"); press("list-lock", 0); press("apply-list"); press("list-confirm");
  requests.length = 0;
  await fetchMeta([addon], "movie", "secret-id");
  await fetchStreams([addon], "movie", "ordinary", { current: () => true, movieVideoID: "secret-id" });
  await fetchStreams([addon], "series", "secret-id");
  assert.ok(requests.every(path => !path.includes("secret-id")));
});

test("an ordinary movie admits no unverified scheduled source or early play action", async () => {
  await show();
  press("locks"); press("list-lock", 0); press("apply-list"); press("list-confirm");
  globalThis.fetch = async raw => {
    if (raw.includes("/meta/")) return Response.json({ meta: { type: "movie", id: "ordinary", name: "Ordinary film" } });
    if (raw.includes("/stream/")) return Response.json({ streams: [
      { url: "https://media.invalid/live", name: "Secret Station", isLive: true },
      { url: "https://media.invalid/show", name: "Secret Schedule", behaviorHints: { hasScheduledVideos: true } },
    ] });
    throw Error("unexpected read");
  };
  location.hash = "#/detail/movie/ordinary";
  await openDetail(detail, [addon], "movie", "ordinary");
  await tick();
  assert.match(detail.textContent, /Ordinary film/);
  assert.equal(!!detail.querySelector('[data-action="play-best"]'), false);
  assert.doesNotMatch(detail.innerHTML, /Secret Station|Secret Schedule/);
});

test("mixed series withhold both scheduled episodes and a known station alias while leaving other episodes", async () => {
  await show();
  press("locks"); press("list-lock", 0); press("apply-list"); press("list-confirm");
  globalThis.fetch = async raw => {
    if (raw.includes("/meta/")) return Response.json({ meta: { type: "series", id: "sample", name: "Example series", videos: [
      { id: "programme", title: "Secret Programme", season: 1, episode: 1, isScheduled: true },
      { id: "secret-id", title: "Secret Station", season: 1, episode: 2, thumbnail: "https://art.invalid/private" },
      { id: "episode", title: "Ordinary episode", season: 1, episode: 3 },
    ] } });
    throw Error("unexpected read");
  };
  location.hash = "#/detail/series/sample";
  await openDetail(detail, [addon], "series", "sample");
  await tick();
  assert.match(detail.textContent, /S1E3/);
  assert.doesNotMatch(detail.innerHTML, /S1E1|S1E2|Secret Programme|Secret Station|art\.invalid/);
});

test("a current, visible station keeps its own scheduled sources with other channels locked", async () => {
  await show();
  press("locks"); press("list-lock", 0); press("apply-list"); press("list-confirm");
  const prior = globalThis.fetch;
  globalThis.fetch = async raw => raw.includes("/stream/") ? Response.json({ streams: [
    { url: "https://media.invalid/open", name: "Open stream", isLive: true },
  ] }) : prior(raw);
  location.hash = "#/detail/tv/other?station=" + rows[1].stationKey;
  const lookup = liveChannelLookup("tv", "other");
  await openDetail(detail, [addon], "tv", "other", null, lookup);
  await tick();
  assert.match(detail.textContent, /Public Station/);
  assert.ok(detail.querySelector('[data-action="play-best"]'));
});

test("a scheduled source that arrived before another tab locked a group loses its play action", async () => {
  const { LIVE_LOCKS_KEY } = await import("./liveLocks.ts");
  await show();
  press("locks"); press("list-lock", 0); press("apply-list"); press("list-confirm");
  const locked = saved.get(LIVE_LOCKS_KEY);
  saved.delete(LIVE_LOCKS_KEY);
  storageEvent(LIVE_LOCKS_KEY);
  globalThis.fetch = async raw => {
    if (raw.includes("/meta/")) return Response.json({ meta: { type: "movie", id: "ordinary", name: "Ordinary film" } });
    if (raw.includes("/stream/")) return Response.json({ streams: [
      { url: "https://media.invalid/live", name: "Secret Station", isLive: true },
    ] });
    throw Error("unexpected read");
  };
  location.hash = "#/detail/movie/ordinary";
  await openDetail(detail, [addon], "movie", "ordinary");
  await tick();
  assert.ok(detail.querySelector('[data-action="play-best"]'));
  saved.set(LIVE_LOCKS_KEY, locked);
  storageEvent(LIVE_LOCKS_KEY);
  assert.equal(!!detail.querySelector('[data-action="play-best"]'), false);
  assert.doesNotMatch(detail.innerHTML, /Secret Station/);
});

test("history stats omit locked aliases without editing saved history and retire an open panel on change", async () => {
  const { LIVE_LOCKS_KEY } = await import("./liveLocks.ts");
  const { mountHistoryStats, statsMount } = await import("../views/historyStats.ts");
  await show();
  press("locks"); press("list-lock", 0); press("apply-list"); press("list-confirm");
  const row = { type: "movie", metaId: "ordinary", videoId: "ordinary", title: "Ordinary film", watched: true,
    watchedAt: "2026-10-10T17:00:00Z", durationMs: 1800000, offsetMs: 0, timesWatched: 1 };
  const entries = [row, { ...row, metaId: "secret-id", title: "Secret Station" },
    { ...row, type: "series", videoId: "secret-id", title: "Secret episode" }];
  const archive = { openStats: () => ({ current: () => true, read: () => ({ entries, skipped: 0 }), liveTime: () => null }) };
  location.hash = "#/settings";
  host.innerHTML = statsMount;
  const lifetime = new AbortController();
  mountHistoryStats(host, archive, lifetime.signal);
  find("[data-stats-open]").click();
  assert.match(host.textContent, /Ordinary film/);
  assert.doesNotMatch(host.innerHTML, /Secret Station|Secret episode/);
  assert.equal(entries.length, 3);
  storageEvent(LIVE_LOCKS_KEY);
  assert.doesNotMatch(host.innerHTML, /Ordinary film/);
  lifetime.abort();
});

test("a locked group withholds partial or failed catalogues until duplicate memberships are known", async () => {
  await show();
  press("locks"); press("list-lock", 0); press("apply-list"); press("list-confirm");
  const definition = addon.manifest.catalogs[0];
  definition.extraSupported = ["skip"];
  const candidate = { ...cards[1], id: "late", name: "Late secret", logo: "https://art.invalid/late" };
  const reads = [];
  let retry = false;
  globalThis.fetch = async url => {
    reads.push(url);
    if (!url.includes("/catalog/")) throw Error("unverified schedule");
    if (!url.includes("skip=")) return Response.json({ metas: [candidate, cards[1]] });
    if (!retry) return new Response("", { status: 503 });
    return Response.json({ metas: [{ ...candidate, groups: ["Private Group"] }] });
  };
  try {
    await show();
    assert.doesNotMatch(host.innerHTML, /Late secret|art\.invalid/);
    assert.match(host.textContent, /locked groups/i);
    assert.equal(reads.length, 1);
    press("more");
    await tick();
    assert.match(host.textContent, /Retry channels/);
    assert.doesNotMatch(host.innerHTML, /Late secret|art\.invalid/);
    retry = true;
    press("more");
    await tick();
    assert.equal(reads.filter(url => url.includes("/catalog/")).length, 3);
    assert.ok(reads.every(url => !url.includes("/late.json")));
    assert.equal(find(action("more")), null);
    assert.doesNotMatch(host.innerHTML, /Late secret|art\.invalid/);
    assert.match(host.textContent, /Public Station/);
    globalThis.fetch = async url => Response.json({ metas: url.includes("skip=") ? [] : [cards[1]] });
    await show();
    assert.doesNotMatch(host.innerHTML, /Public Station/);
    press("more");
    await tick();
    assert.match(host.textContent, /Public Station/);
  } finally {
    delete definition.extraSupported;
  }
});

async function lockPrivateGroup() {
  await show();
  press("locks"); press("list-lock", 0); press("apply-list"); press("list-confirm");
}

test("new and reclassified locked members veto movie aliases across search, details, streams and saved rows", async () => {
  const { fetchMeta, fetchStreams, fetchSearchPage, fetchCatalog } = await import("./addon.ts");
  await lockPrivateGroup();
  const station = { id: "future", type: "tv", name: "Late Station", groups: ["Private Group"],
    videos: [{ id: "programme" }], behaviorHints: { defaultVideoId: "default" } };
  const movie = { type: "movie", id: "future", name: "Late Station", poster: "https://images.invalid/late" };
  const ordinary = { type: "movie", id: "ordinary", name: "Ordinary" };
  const ref = { addon, def: { id: "movies", type: "movie", extraSupported: ["search"] } };
  const movies = [movie, ...["other", "programme", "default"].map(id => ({ ...movie, id })),
    { ...movie, id: "hint", behaviorHints: { defaultVideoId: station.id } },
    { ...movie, id: "video", videos: [{ id: station.id }] }, ordinary];
  const reads = [];
  const key = "vortx.web.library.v1." + scope + ".main.binding-one";
  const stored = JSON.stringify(movies);
  saved.set(key, stored);
  globalThis.fetch = async raw => {
    const path = new URL(raw).pathname;
    if (path.includes("/catalog/tv/")) return Response.json({ metas: [...cards, station, { ...cards[1], groups: ["Private Group"] }] });
    if (path.includes("/catalog/movie/")) return Response.json({ metas: movies });
    if (path.includes("/meta/tv/")) return Response.json({ meta: cards[2] });
    reads.push(path);
    if (path.includes("/meta/movie/")) return Response.json({ meta: movie });
    return Response.json({ streams: [{ url: "https://media.invalid/future.m3u8" }] });
  };
  await show();
  assert.doesNotMatch(host.innerHTML, /Late Station|Public Station/);
  const listed = await catalogPages(ref, "Late").read(() => true);
  const search = await fetchSearchPage(ref, "Late");
  const home = await fetchCatalog(ref);
  const meta = await fetchMeta([addon], "movie", movie.id);
  const streams = await fetchStreams([addon], "movie", movie.id);
  await fetchStreams([addon], "movie", ordinary.id, { current: () => true, movieVideoID: "programme" });
  await fetchStreams([addon], "series", "default");
  location.hash = "#/detail/movie/future";
  await openDetail(detail, [addon], "movie", "future");
  await tick();
  assert.deepEqual(reads, []);
  assert.equal(meta, null);
  assert.deepEqual(streams, []);
  assert.doesNotMatch(detail.innerHTML, /Late Station|images\.invalid|play-best/);
  for (const items of [listed, search, home, store.browserLibraryItems()]) {
    assert.deepEqual(items.map(row => row.id), [ordinary.id]);
  }
  assert.equal(saved.get(key), stored);
});

test("raw duplicates without display metadata still veto station aliases across Live catalogues", async () => {
  await lockPrivateGroup();
  const second = { id: "alternate", type: "channel", name: "Extra" };
  addon.manifest.catalogs.push(second);
  const display = { ...cards[1], id: "late", name: "Late Station" };
  try {
    globalThis.fetch = async raw => Response.json({ metas: raw.includes("/catalog/channel/") ?
      [cards[2], { type: "tv", id: display.id, groups: ["Private Group"] }] : [...cards, display] });
    await show();
    assert.doesNotMatch(host.innerHTML, /Late Station/);
    assert.match(host.textContent, /Public Station/);
    location.hash = "#/detail/tv/late";
    assert.equal(liveChannelLookup("tv", "late"), undefined);
  } finally { addon.manifest.catalogs.pop(); }
});

test("a failed, partial, ambiguous or superseded locked listing cannot authorise its own VOD requests", async () => {
  const { fetchMeta, fetchStreams, fetchSearchPage } = await import("./addon.ts");
  await lockPrivateGroup();
  const def = addon.manifest.catalogs[0];
  const film = { type: "movie", id: "future", name: "Future film" };
  const query = { id: "library", type: "movie", extraSupported: ["search"] };
  const peer = { ...addon, transportUrl: "https://unrelated.invalid/manifest.json" };
  let catalogue = () => Response.json({ metas: cards });
  let reads = [];
  globalThis.fetch = async raw => {
    if (raw.includes("/catalog/tv/")) return catalogue(raw);
    if (raw.includes("/catalog/movie/")) return Response.json({ metas: [film] });
    reads.push(new URL(raw).hostname);
    return Response.json(raw.includes("/meta/") ? { meta: film } : { streams: [{ url: "https://media.invalid/film" }] });
  };
  const check = async (permitted, reason) => {
    reads = [];
    const sources = permitted ? [addon, peer] : [peer];
    assert.equal((await fetchSearchPage({ addon, def: query }, "future")).length, Number(permitted), reason);
    assert.equal((await fetchSearchPage({ addon: peer, def: query }, "future")).length, 1, reason);
    assert.equal((await fetchMeta([addon, peer], "movie", film.id))?.name, film.name, reason);
    assert.deepEqual((await fetchStreams([addon, peer], "movie", film.id)).map(group => group.transportUrl),
      sources.map(source => source.transportUrl), reason);
    assert.deepEqual(reads, [sources[0], ...sources].map(source => new URL(source.transportUrl).hostname), reason);
  };
  await check(true, "complete");
  def.extraSupported = ["skip"];
  try {
    catalogue = raw => raw.includes("skip=") ? new Response("", { status: 503 }) : Response.json({ metas: cards });
    await show();
    await check(false, "partial");
    press("more"); await tick();
    await check(false, "failed");
    catalogue = () => Response.json({ metas: [] });
    press("more"); await tick();
    await check(true, "complete after retry");
  } finally { delete def.extraSupported; }
  catalogue = () => Response.json({ metas: [cards[1]] });
  await show();
  await check(false, "locked group unavailable");
  catalogue = () => new Response('{"metas":[],"metas":' + JSON.stringify(cards) + '}');
  await show();
  await check(false, "ambiguous envelope");
  catalogue = () => Response.json({ metas: cards });
  await show();
  await check(true, "fresh listing");
  project({ binding: "replacement" });
  await check(false, "replaced viewer");
  project();
  await check(false, "viewer cannot revive the previous listing");
  await show();
  addon.manifest.version = "replacement";
  try { await check(false, "revised installation"); }
  finally { delete addon.manifest.version; }
});

test("an unrelated installation may serve matching movie IDs, but never the locked provider's streams", async () => {
  const { fetchMeta, fetchStreams, fetchSearchPage } = await import("./addon.ts");
  await lockPrivateGroup();
  const peer = { ...addon, transportUrl: "https://other.invalid/manifest.json" };
  const item = { id: "secret-id", type: "movie", name: "Another movie" };
  const seen = [];
  globalThis.fetch = async raw => {
    seen.push(new URL(raw).hostname);
    return Response.json({ meta: item, metas: [item], streams: [{ url: "https://media.invalid/other" }] });
  };
  const ref = { addon: peer, def: { id: "films", type: "movie", extraSupported: ["search"] } };
  assert.equal((await fetchSearchPage(ref, "Another")).length, 1);
  assert.equal((await fetchMeta([addon, peer], item.type, item.id))?.name, item.name);
  assert.deepEqual((await fetchStreams([addon, peer], item.type, item.id)).map(group => group.transportUrl), [peer.transportUrl]);
  assert.deepEqual(seen, Array(3).fill("other.invalid"));
});

test("reclassification during a metadata and stream read withdraws both pending answers", async () => {
  const { fetchMeta, fetchStreams } = await import("./addon.ts");
  await lockPrivateGroup();
  const film = { type: "movie", id: "future", name: "Future film" };
  const releases = [];
  globalThis.fetch = raw => raw.includes("/catalog/") ?
    Response.json({ metas: [...cards, { ...cards[0], id: film.id }] }) :
    new Promise(resolve => releases.push(() => resolve(Response.json({ meta: film,
      streams: [{ url: "https://media.invalid/future" }] }))));
  const received = [];
  const meta = fetchMeta([addon], film.type, film.id);
  const streams = fetchStreams([addon], film.type, film.id, { current: () => true, onGroup: row => received.push(row) });
  await tick();
  assert.equal(releases.length, 2);
  await show();
  for (const release of releases) release();
  assert.equal(await meta, null);
  assert.deepEqual(await streams, []);
  assert.deepEqual(received, []);
});

test("resume and default video aliases cannot surface in bookmarks, progress or portable backups", async () => {
  await lockPrivateGroup();
  const movie = { type: "movie", name: "Sample", t: 100000, d: 1000000, updatedAt: 10000 };
  const movies = [{ ...movie, id: "resume", resumeId: "secret-id" },
    { ...movie, id: "hint", behaviorHints: { defaultVideoId: "secret-id" } },
    { ...movie, id: "safe", resumeId: "open" }];
  for (const key of ["vortx.web.library.v1." + scope + ".main.binding-one", "vortx.web.library.v1", "vortx.web.cw.v1"])
    saved.set(key, JSON.stringify(movies));
  cards.push(...movies);
  try {
    for (const items of [store.nativeLibraryItems(), store.nativeWatchlistItems(), store.browserLibraryItems(), store.continueWatching()])
      assert.deepEqual(items.map(row => row.id), ["safe"]);
    assert.doesNotMatch(store.exportBackup(), /secret-id/);
  } finally { cards.splice(-movies.length); }
});

test("an exposed recording grant is bound to the same permitted station and retires when the listing is replaced", async t => {
  globalThis.indexedDB = {};
  t.after(() => { delete globalThis.indexedDB; });
  await lockPrivateGroup();
  location.hash = "#/detail/tv/other?station=" + rows[1].stationKey;
  const lookup = liveChannelLookup("tv", "other");
  assert.equal(lookup.recording?.("https://other.invalid/manifest.json"), undefined);
  const grant = lookup.recording?.(url);
  assert.ok(grant?.current());
  globalThis.fetch = async () => Response.json({ metas: [...cards, { ...cards[1], groups: ["Private Group"] }] });
  await show();
  location.hash = "#/detail/tv/other?station=" + rows[1].stationKey;
  assert.equal(grant.current(), false);
  assert.equal(liveChannelLookup("tv", "other"), undefined);
});

test("Detail can play an unrelated provider’s matching film without contacting the locked installation", async () => {
  const peer = { transportUrl: "https://movies.invalid/manifest.json", manifest: {
    id: "movies", name: "Movies", resources: ["meta", "stream"], types: ["movie"] } };
  const owner = { id: "main", binding: "binding-one", main: true, settings: { disabledAddons: [] } };
  const entries = [{ identity: "example", addon }, { identity: "movie", addon: peer }];
  store.setNativeAccountProjection({ scope, profiles: [owner], ownerAddons: entries, addonsByProfile: { main: entries },
    addonOrderByProfile: { main: ["example", "movie"] }, libraryByProfile: {}, watchlistByProfile: {}, continueByProfile: {} });
  await lockPrivateGroup();
  const film = { id: "secret-id", type: "movie", name: "A different film" };
  const providers = [];
  globalThis.fetch = async raw => {
    providers.push(new URL(raw).hostname);
    return Response.json(raw.includes("/meta/") ? { meta: film } : { streams: [{ url: "https://media.invalid/movie" }] });
  };
  location.hash = "#/detail/movie/secret-id";
  await openDetail(detail, [addon, peer], film.type, film.id);
  await tick();
  assert.match(detail.textContent, /A different film/);
  assert.ok(detail.querySelector('[data-action="play-best"]'));
  assert.deepEqual(providers, ["movies.invalid", "movies.invalid"]);
});

test("a changed lock document cannot reuse the previous group proof before its storage event", async () => {
  const { fetchMeta } = await import("./addon.ts");
  const { LIVE_LOCKS_KEY } = await import("./liveLocks.ts");
  await lockPrivateGroup();
  const raw = saved.get(LIVE_LOCKS_KEY);
  const replacement = JSON.parse(raw);
  replacement[0][3][0][0] = "1".repeat(64);
  saved.set(LIVE_LOCKS_KEY, JSON.stringify(replacement));
  requests.length = 0;
  assert.equal(await fetchMeta([addon], "movie", "ordinary"), null);
  assert.equal(requests.length, 0);
  saved.set(LIVE_LOCKS_KEY, raw);
  assert.equal(await fetchMeta([addon], "movie", "ordinary"), null);
  assert.equal(requests.length, 0, "restoring old bytes cannot re-authorise an observed obsolete proof");
});

test("late members can be removed on a complete replacement, while the saved station remains locked", async () => {
  const { fetchMeta } = await import("./addon.ts");
  await lockPrivateGroup();
  const late = { ...cards[0], id: "future" };
  let group = [cards[0], late];
  const seen = [];
  globalThis.fetch = async raw => {
    if (raw.includes("/catalog/")) return Response.json({ metas: group });
    seen.push(raw);
    return Response.json({ meta: { id: "future", type: "movie", name: "New movie" } });
  };
  await show();
  assert.equal(await fetchMeta([addon], "movie", "future"), null);
  group = [cards[0]];
  await show();
  assert.equal((await fetchMeta([addon], "movie", "future"))?.name, "New movie");
  assert.equal(await fetchMeta([addon], "movie", "secret-id"), null);
  assert.equal(seen.length, 1);
});

test("incomplete membership withholds affected aliases without hiding unrelated providerless saves", async () => {
  await lockPrivateGroup();
  const def = addon.manifest.catalogs[0];
  const key = "vortx.web.library.v1." + scope + ".main.binding-one";
  const movies = ["secret-id", "late", "independent"].map(id => ({ id, type: "movie", name: "Saved " + id }));
  saved.set(key, JSON.stringify(movies));
  def.extraSupported = ["skip"];
  try {
    globalThis.fetch = async () => Response.json({ metas: [{ ...cards[0], id: "late" }] });
    await show();
    assert.deepEqual(store.browserLibraryItems().map(row => row.id), ["independent"]);
    assert.equal(saved.get(key), JSON.stringify(movies));
  } finally { delete def.extraSupported; }
});

test("damaged or unreadable locks cannot disclose a movie alias through a catalogue, metadata or streams", async () => {
  const { LIVE_LOCKS_KEY } = await import("./liveLocks.ts");
  const { fetchMeta, fetchStreams, fetchSearchPage } = await import("./addon.ts");
  await lockPrivateGroup();
  const film = { type: "movie", id: "secret-id", name: "Secret Station" };
  const ref = { addon, def: { type: "movie", id: "films", extraSupported: ["search"] } };
  globalThis.fetch = async raw => {
    requests.push(raw);
    return Response.json({ metas: [film], meta: film, streams: [{ url: "https://media.invalid/secret" }] });
  };
  saved.set(LIVE_LOCKS_KEY, "invalid");
  storageEvent(LIVE_LOCKS_KEY);
  requests.length = 0;
  for (const broken of [false, true]) {
    unreadable = broken;
    assert.deepEqual(await fetchSearchPage(ref, "secret"), []);
    assert.equal(await fetchMeta([addon], film.type, film.id), null);
    assert.deepEqual(await fetchStreams([addon], film.type, film.id), []);
    location.hash = "#/detail/movie/secret-id";
    await openDetail(detail, [addon], film.type, film.id);
    assert.doesNotMatch(detail.innerHTML, /Secret Station|play-best/);
  }
  assert.deepEqual(requests, []);
});

test("a raw group veto remains effective when an earlier field supplies a harmless display label", async () => {
  await lockPrivateGroup();
  const row = { ...cards[1], id: "future", name: "Future Station", group: "Shared", groups: ["Private Group"] };
  globalThis.fetch = async () => Response.json({ metas: [...cards, row] });
  await show();
  assert.doesNotMatch(host.textContent, /Future Station/);
  assert.match(host.textContent, /Public Station/);
});

test("an unknown or incomplete installation cannot receive a search query for a potential alias", async () => {
  const { fetchSearchPage, fetchCatalog } = await import("./addon.ts");
  await lockPrivateGroup();
  globalThis.fetch = async raw => {
    requests.push(raw);
    return Response.json({ metas: [cards[1]] });
  };
  await show();
  requests.length = 0;
  const ref = { addon, def: { type: "movie", id: "films", extraSupported: ["search"] } };
  assert.deepEqual(await fetchSearchPage(ref, "secret"), []);
  assert.deepEqual(await fetchCatalog(ref), []);
  assert.deepEqual(await catalogPages(ref, "secret").read(() => true), []);
  assert.deepEqual(requests, []);
});

test("subtitle reads and episode requests cannot borrow a locked title from another installation", async () => {
  const { fetchStreams, fetchSubtitles } = await import("./addon.ts");
  await lockPrivateGroup();
  const peer = { transportUrl: "https://films.invalid/manifest.json", manifest: {
    id: "films", name: "Films", resources: ["subtitles", "stream"] } };
  const calls = [];
  addon.manifest.resources.push("subtitles");
  try {
    globalThis.fetch = async raw => {
      const { hostname } = new URL(raw);
      calls.push(hostname);
      return Response.json({ subtitles: [{ lang: "en", url: "https://" + hostname + "/english.vtt" }],
        streams: [{ url: "https://" + hostname + "/episode.mp4" }] });
    };
    const films = await fetchSubtitles([addon, peer], "movie", "secret-id");
    assert.deepEqual(films.map(track => new URL(track.url).hostname), ["films.invalid"]);
    const listing = { current: () => true, titleId: "secret-id" };
    const episodes = await fetchStreams([addon, peer], "series", "episode", listing);
    const captions = await fetchSubtitles([addon, peer], "series", "episode", listing);
    assert.deepEqual(episodes.map(group => group.transportUrl), [peer.transportUrl]);
    assert.deepEqual(captions.map(track => new URL(track.url).hostname), ["films.invalid"]);
    assert.deepEqual(calls, Array(3).fill("films.invalid"));
    location.hash = "#/detail/tv/other?station=" + rows[1].stationKey;
    const station = liveChannelLookup("tv", "other");
    const visible = await fetchSubtitles([addon, peer], "tv", "other",
      { acceptsStation: transport => station.accepts(rows[1].stationKey, transport) });
    assert.deepEqual(visible.map(track => new URL(track.url).hostname), ["provider.invalid"]);
    assert.equal(calls.length, 4);
  } finally { addon.manifest.resources.pop(); }
});

test("caption files carrying locked identities and late responses after reclassification stay withheld", async () => {
  const { fetchSubtitles } = await import("./addon.ts");
  await lockPrivateGroup();
  addon.manifest.resources.push("subtitles");
  try {
    const files = [{ lang: "en", id: "captions", url: "https://media.invalid/safe.vtt" },
      { lang: "fr", id: "secret-id", url: "https://media.invalid/private.vtt" }];
    globalThis.fetch = async () => Response.json({ subtitles: files });
    assert.deepEqual((await fetchSubtitles([addon], "movie", "future")).map(file => file.id), ["captions"]);
    let resolve;
    globalThis.fetch = raw => raw.includes("/subtitles/") ? new Promise(release => { resolve = release; })
      : raw.includes("/catalog/") ? Response.json({ metas: [...cards, { ...cards[0], id: "future" }] })
      : Response.json({ meta: cards[1] });
    const pending = fetchSubtitles([addon], "movie", "future");
    await tick();
    await show();
    resolve(Response.json({ subtitles: files }));
    assert.deepEqual(await pending, []);
  } finally { addon.manifest.resources.pop(); }
});

test("a mounted movie loses its artwork and play controls when the station joins a locked group", async () => {
  await lockPrivateGroup();
  const film = { id: "future", type: "movie", name: "Future Station", poster: "https://art.invalid/future" };
  globalThis.fetch = async raw => {
    if (raw.includes("/catalog/")) return Response.json({ metas: [...cards, { ...cards[0], id: film.id }] });
    if (raw.includes("/stream/")) return Response.json({ streams: [{ url: "https://media.invalid/future" }] });
    return Response.json({ meta: film });
  };
  location.hash = "#/detail/movie/future";
  await openDetail(detail, [addon], film.type, film.id);
  await tick();
  assert.match(detail.textContent, /Future Station/);
  assert.ok(detail.querySelector('[data-action="play-best"]'));
  await show();
  assert.doesNotMatch(detail.innerHTML, /Future Station|art\.invalid|play-best/);
});

test("a failed refresh cannot release a known late member in unbound saved titles", async () => {
  await lockPrivateGroup();
  const key = "vortx.web.library.v1." + scope + ".main.binding-one";
  const movies = ["future", "independent"].map(id => ({ id, type: "movie", name: "Saved " + id }));
  saved.set(key, JSON.stringify(movies));
  const visible = () => store.browserLibraryItems().map(item => item.id);
  globalThis.fetch = async () => Response.json({ metas: [...cards, { ...cards[0], id: "future" }] });
  await show();
  assert.deepEqual(visible(), ["independent"]);
  globalThis.fetch = async () => new Response("", { status: 503 });
  await show();
  assert.deepEqual(visible(), ["independent"]);
  globalThis.fetch = async () => Response.json({ metas: cards });
  press("more"); await tick();
  assert.deepEqual(visible(), ["future", "independent"]);
});

test("a previously visible station loses its authority if the installed live rail changes", async () => {
  const { fetchMeta } = await import("./addon.ts");
  await lockPrivateGroup();
  location.hash = "#/detail/tv/other?station=" + rows[1].stationKey;
  const current = liveChannelLookup("tv", "other");
  assert.ok(current?.accepts(rows[1].stationKey, url));
  addon.manifest.catalogs.push({ id: "another", type: "channel" });
  try {
    assert.equal(current.accepts(rows[1].stationKey, url), false);
    requests.length = 0;
    assert.equal(await fetchMeta([addon], "movie", "future"), null);
    assert.deepEqual(requests, []);
  } finally { addon.manifest.catalogs.pop(); }
  assert.equal(current.accepts(rows[1].stationKey, url), false);
});

test("withdrawing catalogue access while keeping the URL invalidates the group proof", async () => {
  const { fetchMeta } = await import("./addon.ts");
  await lockPrivateGroup();
  const resources = addon.manifest.resources;
  addon.manifest.resources = ["stream", "meta"];
  try {
    requests.length = 0;
    assert.equal(await fetchMeta([addon], "movie", "future"), null);
    assert.deepEqual(requests, []);
  } finally { addon.manifest.resources = resources; }
});

test("a movie response containing a locked default video does not prevent an independent metadata match", async () => {
  const { fetchMeta } = await import("./addon.ts");
  await lockPrivateGroup();
  const peer = { ...addon, transportUrl: "https://films.invalid/manifest.json" };
  const movie = { id: "ordinary", type: "movie", name: "Independent film" };
  const seen = [];
  globalThis.fetch = async raw => {
    const { hostname } = new URL(raw);
    seen.push(hostname);
    return Response.json({ meta: hostname === "films.invalid" ? movie :
      { ...movie, name: "Protected", behaviorHints: { defaultVideoId: "secret-id" } } });
  };
  assert.deepEqual(await fetchMeta([addon, peer], movie.type, movie.id), movie);
  assert.deepEqual(seen, ["provider.invalid", "films.invalid"]);
});

test("two installed forms of the same playlist cannot certify separate locked memberships", async () => {
  const { liveLocks } = await import("./liveLocks.ts");
  await lockPrivateGroup();
  const second = { ...addon, manifest: { ...addon.manifest }, transportUrl: url.replace("https:", "stremio:") };
  const peer = { ...addon, transportUrl: "https://different.invalid/manifest.json" };
  const sources = [addon, second, peer].map(addon => ({ addon, current: () => true }));
  const locks = liveLocks();
  const visible = locks.visible(rows, [], sources);
  const movie = { id: "unknown", type: "movie" };
  assert.equal(locks.forSource(second)(movie), false);
  assert.equal(locks.forSource(addon)(movie), false);
  assert.equal(locks.forSource(peer)(movie), true);
  assert.equal(visible.length, 0);
});

test("a viewer round trip retires Live grants while retaining late denials until a fresh listing", async () => {
  await lockPrivateGroup();
  const key = "vortx.web.library.v1." + scope + ".main.binding-one";
  const films = ["future", "safe"].map(id => ({ id, name: id, type: "movie" }));
  saved.set(key, JSON.stringify(films));
  const visible = () => store.browserLibraryItems().map(item => item.id);
  globalThis.fetch = async () => Response.json({ metas: [...cards, { ...cards[0], id: "future" }] });
  await show();
  assert.deepEqual(visible(), ["safe"]);
  for (const viewer of ["other", "main"]) {
    saved.set(selection, viewer);
    storageEvent(selection);
  }
  globalThis.fetch = async () => new Response("", { status: 503 });
  await show();
  assert.deepEqual(visible(), ["safe"]);
  globalThis.fetch = async () => Response.json({ metas: cards });
  await show();
  assert.deepEqual(visible(), ["future", "safe"]);
});

test("explicit group restrictions in new metadata also apply to already admitted stations", async () => {
  const { fetchStreams, fetchMeta } = await import("./addon.ts");
  await lockPrivateGroup();
  location.hash = "#/detail/tv/other?station=" + rows[1].stationKey;
  const station = liveChannelLookup("tv", "other");
  const grant = { current: () => true, acceptsStation: transport => station.accepts(rows[1].stationKey, transport) };
  const film = { id: "other", name: "Updated", type: "movie", "group-title": "Private Group" };
  const stream = group => ({ name: group, url: "https://media.invalid/" + group, isLive: true, "group-title": group });
  globalThis.fetch = async raw => new URL(raw).pathname.includes("/meta/")
    ? Response.json({ meta: film }) : Response.json({ streams: [stream("Shared"), stream("Private Group")] });
  assert.equal(await fetchMeta([addon], "movie", film.id), null);
  const sources = await fetchStreams([addon], "tv", "other", grant);
  assert.deepEqual(sources.flatMap(group => group.streams.map(item => item.name)), ["Shared"]);
});

test("a listed station stays playable after a former group disappears without opening the whole provider", async () => {
  const { fetchMeta, fetchStreams } = await import("./addon.ts");
  await lockPrivateGroup();
  const prior = globalThis.fetch;
  globalThis.fetch = async raw => {
    const path = new URL(raw).pathname;
    if (path.includes("/catalog/tv/")) return Response.json({ metas: cards.slice(1) });
    if (path.includes("/stream/tv/other")) return Response.json({ streams: [
      { name: "Public", url: "https://media.invalid/public", isLive: true },
      { name: "Hidden", url: "https://media.invalid/hidden", isLive: true, groups: ["Private Group"] },
    ] });
    if (path.includes("/meta/movie/")) return Response.json({ meta: { type: "movie", id: "future", name: "Unverified" } });
    return prior(raw);
  };
  await show();
  location.hash = "#/detail/tv/other?station=" + rows[1].stationKey;
  const station = liveChannelLookup("tv", "other");
  const grant = { current: () => true, acceptsStation: transport => station.accepts(rows[1].stationKey, transport) };
  assert.ok(await fetchMeta([addon], "tv", "other", grant));
  const sources = await fetchStreams([addon], "tv", "other", grant);
  assert.deepEqual(sources.flatMap(group => group.streams.map(item => item.name)), ["Public"]);
  assert.equal(await fetchMeta([addon], "movie", "future"), null);
});
