import test, { afterEach } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

// Drive the actual guide, catalogue, profile grant, router and packaged TV key handler without media.
registerHooks({ resolve(specifier, context, next) {
  if (specifier === "../styles/live.css") return { url: "data:text/javascript,", shortCircuit: true };
  if (context.parentURL?.endsWith("/tvnav.ts") && ["./player", "./playerControls"].includes(specifier)) {
    const stub = "export const isPlayerOpen=()=>false, dismissPlayerSurface=()=>false, close=()=>{}, hidePlayerControls=()=>false;";
    return { url: "data:text/javascript," + encodeURIComponent(stub), shortCircuit: true };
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
const host = document.body.appendChild(document.createElement("main"));
host.id = "main";
const saved = new Map();
let quota = false, poll;
const sizeKey = "vortx.web.guide-size.v1";
const roster = "vortx.web.profiles.v1", selected = "vortx.web.activeProfile.v1";
const viewers = [{ id: "one", name: "Owner", look: {} }, { id: "two", name: "Guest", look: {} }];
saved.set(roster, JSON.stringify(viewers));
saved.set(selected, "one");
globalThis.localStorage = {
  getItem: k => saved.get(k) ?? null,
  setItem(k, v) { if (quota) throw Error("quota"); saved.set(k, v); },
  removeItem(k) { if (quota) throw Error("quota"); saved.delete(k); },
};
globalThis.sessionStorage = { getItem: () => null };
globalThis.CSS = { escape: String };
globalThis.window = Object.assign(new EventTarget(), { webOS: {}, localStorage, setTimeout: () => 1,
  clearTimeout() {}, setInterval(fn) { poll = fn; return 1; }, clearInterval() {} });
globalThis.location = { hash: "#/live", href: "https://app.invalid/" };
globalThis.requestAnimationFrame = () => 0;
globalThis.getComputedStyle = () => ({ visibility: "visible" });
globalThis.MutationObserver = class { observe() {} };
const { startSessionAuthority } = await import("./vault.ts");
startSessionAuthority();
const { initTvPlatform, controllerNavigate } = await import("./tvnav.ts");
const { renderLive, loadLive, liveChannelLookup } = await import("../views/live.ts");
initTvPlatform();
const base = Date.parse("2027-01-15T08:00:00Z");
const minute = 60_000;
let now = base;
Date.now = () => now;
const station = (id, name, extra = {}) => ({ type: "tv", id, name, ...extra });
const programme = (id, title, minutes, extra = {}) =>
  ({ id, title, released: new Date(base + minutes * minute).toISOString(), ...extra });
const stations = [
  station("one", "Arena", { genres: ["Deportes"] }),
  station("two", "Café"),
  station("three", "Regional News"),
  station("four", "Hall", { "group-title": "Live events", behaviorHints: { hasScheduledVideos: false } }),
];
const shows = {
  one: [programme("a", "Blue v Red", -5, { overview: "Cup <final> & semi-finals" }), programme("b", "Green v Gold", 40)],
  two: [programme("c", "Breakfast", -10), programme("d", "Fútbol femenino", 5), programme("e", "Encore", 40, { genres: ["Sports"] })],
  three: [programme("f", "News and sport", -5, { overview: "Live football and cricket updates." }), programme("g", "Afternoon", 30)],
};
const addon = { transportUrl: "https://station.invalid/private-fixture/manifest.json", manifest: {
  id: "live", name: "Live", resources: ["catalog", "meta"], catalogs: [{ type: "tv", id: "channels" }],
} };
const tick = () => new Promise(resolve => setImmediate(resolve));
const find = selector => host.querySelector(selector);
const action = name => '[data-action="live-' + name + '"]';
const size = name => action("size") + '[data-size="' + name + '"]';
const page = step => action("page") + '[data-step="' + step + '"]';
const key = (name, data) => {
  const event = keydown(name, data);
  document.activeElement.dispatchEvent(event);
  return event;
};
function click(selector) {
  const node = typeof selector === "string" ? find(selector) : selector;
  assert.ok(node && !node.disabled && !node.closest("[hidden]"), "visible " + selector);
  node.focus();
  node.click();
}
function search(text) {
  const input = find("#live-filter");
  assert.ok(input);
  input.focus();
  input.value = text;
  input.dispatchEvent(new FakeEvent("input", { bubbles: true }));
  assert.ok(document.activeElement === input && input.isConnected, "typing keeps the original field");
}
const reads = [];
async function open(items = stations, listings = shows, source = addon) {
  location.hash = "#/live";
  saved.set("vortx.web.addons.v1", JSON.stringify([source.transportUrl]));
  globalThis.fetch = async url => {
    const path = new URL(url).pathname;
    reads.push(path);
    if (path.includes("/catalog/")) return Response.json({ metas: items });
    const id = path.match(/\/meta\/tv\/(.*)\.json$/)?.[1];
    if (!id) return new Response("", { status: 404 });
    const videos = typeof listings === "function" ? await listings(id) : listings[id];
    return Object.defineProperty(Response.json({ meta: { type: "tv", id, ...(Array.isArray(videos) ? { videos } : videos) } }), "url", { value: new URL(url).href });
  };
  renderLive(host, [source]);
  await loadLive([source]);
  click(action("view") + '[data-view="guide"]');
  await tick();
}
afterEach(() => {
  quota = false;
  now = base;
  document.activeElement = document.body;
  saved.clear();
  saved.set(roster, JSON.stringify(viewers));
  saved.set(selected, "one");
  renderLive(host, []);
  reads.length = 0;
});

test("Sport and search use only listed channels and loaded schedules, in channel and time order", async () => {
  await open();
  assert.equal(reads.length, 4, "a channel explicitly without a schedule has no metadata read");
  click(action("sport"));
  assert.equal(find(action("sport")).getAttribute("aria-pressed"), "true");
  assert.match(find("#live-on-air").textContent, /On now.*Blue v Red/s);
  assert.match(find("#live-upcoming").textContent, /Upcoming.*Fútbol femenino.*Green v Gold.*Encore/s);
  assert.match(find("#live-matching-channels").textContent, /Hall/);
  assert.doesNotMatch(find("#live-results").textContent, /News|Breakfast|Afternoon/);
  search("futbol");
  assert.match(find("#live-results").textContent, /Fútbol femenino/);
  assert.doesNotMatch(find("#live-results").textContent, /Blue v Red|Encore|Hall/);
  search("CAFE");
  assert.match(find("#live-results").textContent, /Fútbol femenino.*Encore/s);
  assert.doesNotMatch(find("#live-results").textContent, /Breakfast/);
  click(action("sport"));
  assert.match(find("#live-results").textContent, /Breakfast/);
  search("No such match");
  assert.match(find("#live-results").textContent, /No matches/);
  assert.equal(key("Escape").defaultPrevented, true);
  assert.equal(find("#live-filter").value, "");
  assert.equal(find(".live-grid").hidden, false);
  assert.equal(reads.length, 4, "finding and clearing never warm a provider");
  assert.doesNotMatch(JSON.stringify([...saved]), /futbol|No such match|Blue v Red/);
});

test("catalogue category and station type survive an absent schedule without inventing times", async () => {
  const manifest = { ...addon.manifest, resources: ["catalog"], catalogs: [{ type: "tv", id: "matches", name: "Sport" }] };
  await open([station("a", "Arena"), station("b", "Court", { type: "event" })], {}, { ...addon, manifest });
  assert.equal(reads.length, 1, "no meta resource means no schedule requests");
  click(action("sport"));
  assert.match(find("#live-matching-channels").textContent, /Arena.*Court/s);
  assert.equal(find("#live-on-air"), null);
  assert.equal(find("#live-upcoming"), null);
  assert.doesNotMatch(find("#live-results").textContent, /Replay|Restart programme/i);
});

test("guide size changes in place, survives reopening, and Standard resets the device setting", async () => {
  saved.set(sizeKey, "bad-size");
  await open();
  assert.equal(find(".live-guide").dataset.size, "standard");
  click(page(3));
  const ruler = find(".live-ruler").textContent;
  const grid = find(".live-grid");
  grid.scrollLeft = 87;
  for (const value of ["compact", "large"]) {
    click(size(value));
    assert.equal(find(".live-guide").dataset.size, value);
    assert.equal(find(size(value)).getAttribute("aria-pressed"), "true");
    assert.ok(document.activeElement === find(size(value)));
    assert.equal(find(".live-ruler").textContent, ruler);
    assert.ok(find(".live-grid") === grid && grid.scrollLeft === 87);
    assert.equal(saved.get(sizeKey), value);
  }
  await open();
  assert.equal(find(".live-guide").dataset.size, "large");
  click(size("standard"));
  assert.equal(saved.has(sizeKey), false);
  quota = true;
  click(size("compact"));
  assert.equal(find(".live-guide").dataset.size, "compact");
  assert.match(find(".live-guide").textContent, /this visit/i);
  click(page(3));
  assert.equal(find(".live-guide").dataset.size, "compact");
  click(page(0));
  assert.ok(find(".live-now") && document.activeElement === find(page(0)));
});

test("programme details honour the exact airing, escape text and return focus with both TV remotes", async () => {
  await open();
  const slot = find('.live-cell.on-air a');
  click(slot);
  assert.match(find("#live-programme").textContent, /Blue v Red/);
  assert.match(find("#live-programme").textContent, /Cup <final> & semi-finals/);
  assert.equal(find("#live-programme final"), null);
  assert.match(find("#live-programme").textContent, /On now/);
  assert.doesNotMatch(find("#live-programme").textContent, /Replay/);
  assert.ok(document.activeElement === find(action("close")));
  assert.equal(key("Unidentified", { keyCode: 461 }).defaultPrevented, true);
  assert.ok(document.activeElement === slot);
  click(action("sport"));
  const result = find("#live-upcoming button");
  result.focus();
  key("Enter");
  assert.match(find("#live-programme").textContent, /Upcoming.*Fútbol femenino/s);
  assert.equal(find("#live-programme a"), null, "no link to a different airing before kick-off");
  click("#live-programme " + action("remind"));
  assert.equal(find("#live-programme " + action("remind")).getAttribute("aria-pressed"), "true");
  click("#live-programme " + action("remind"));
  key("Unidentified", { keyCode: 10009 });
  assert.ok(document.activeElement === find("#live-upcoming button"));
  assert.equal(controllerNavigate("back"), true);
  assert.equal(find(".live-grid").hidden, false);
  assert.equal(location.hash, "#/live");
  assert.doesNotMatch(host.innerHTML, /private-fixture/);
  assert.equal(reads.length, 4);
});

test("Now, upcoming and ended states change with the guide clock and never grant a stale programme action", async () => {
  await open();
  click(action("sport"));
  click(find("#live-upcoming button"));
  now += 6 * minute;
  poll();
  assert.match(find("#live-programme").textContent, /On now/);
  const route = find("#live-programme a").getAttribute("href");
  assert.match(route, /^#\/detail\/tv\/two\?station=station\.[a-f0-9]{64}$/);
  key("Escape");
  assert.match(find("#live-on-air").textContent, /Fútbol femenino/);
  assert.doesNotMatch(find("#live-upcoming").textContent, /Fútbol femenino/);
  click(action("clear"));
  click(find(".live-row[data-row] .live-cell.on-air a"));
  now += 35 * minute;
  poll();
  assert.equal(find("#live-programme a"), null);
  assert.doesNotMatch(find("#live-programme").textContent, /Replay/);
  key("Escape");
  click(page(0));
  await tick();
  assert.ok(find(".live-now"));
  location.hash = route;
  assert.equal(liveChannelLookup("tv", "two").programme(addon.transportUrl, now), null, "estimated end cannot grant restart");
});

test("only favourites participate when selected, and the next viewer cannot inherit a search or details", async () => {
  await open();
  click(find(".live-fav-mini"));
  click(action("favs-only"));
  click(action("sport"));
  assert.match(find("#live-results").textContent, /Blue v Red/);
  assert.doesNotMatch(find("#live-results").textContent, /Fútbol|Hall/);
  search("Blue");
  click(find("#live-on-air button"));
  const link = find("#live-programme a");
  saved.set(selected, "two");
  const event = new FakeEvent("click", { bubbles: true });
  link.dispatchEvent(event);
  assert.equal(event.defaultPrevented, true);
  window.dispatchEvent(new Event("vortx:profile-changed"));
  assert.doesNotMatch(host.textContent, /Blue v Red|Green v Gold/);
  await open();
  assert.equal(find(action("sport")).getAttribute("aria-pressed"), "false");
  assert.equal(find("#live-filter").getAttribute("value") ?? "", "");
  assert.ok(!find("#live-programme")?.textContent.trim());
});

test("the finder respects station metadata, non-Latin categories and disabled reads when the grid is hidden", async () => {
  const rows = [station("one", "Venue"), station("two", "Second", { genres: ["खेल"] }),
    station("three", "Third", { category: "スポーツ" })];
  await open(rows, id => ({ genres: id === "one" ? ["Sport"] : [],
    videos: [programme("a", "Blue v Red", 0), programme("b", "Headlines", 40)] }));
  click(action("sport"));
  assert.match(find("#live-on-air").textContent, /Venue.*Second.*Third/s);
  assert.doesNotMatch(find("#live-results").textContent, /Headlines/);
  const before = reads.length;
  now += 16 * minute;
  poll();
  await tick();
  assert.equal(reads.length, before, "no hidden schedule refreshes while finding");
  click(find("#live-on-air button"));
  assert.equal(find("#live-programme a"), null, "out-of-date slots cannot open a programme");
});

test("more results keep channel order, focus the first new match and never render the entire guide", async () => {
  await open(stations.slice(0, 1), {
    one: Array.from({ length: 1100 }, (_, i) => programme("id-" + i, "Game " + i, i + 1)),
  });
  click(action("sport"));
  const results = () => host.querySelectorAll("#live-upcoming button");
  assert.equal(results().length, 24);
  click(action("results-more"));
  assert.equal(results().length, 48);
  assert.ok(document.activeElement === results()[24]);
  assert.match(document.activeElement.textContent, /Game 24/);
  key("Enter");
  assert.match(find("#live-programme").textContent, /Game 24/);
  key("Escape");
  assert.ok(document.activeElement === results()[24]);
  assert.equal(reads.length, 2);
});

test("a finished programme explains the missing catch-up link and a stale live action fails closed", async () => {
  await open([stations[0]], { one: [programme("live", "Cup final", -5), programme("next", "Interviews", 5)] });
  click(find(".live-cell.on-air a"));
  const link = find("#live-programme a");
  assert.ok(link);
  now += 6 * minute;
  const event = new FakeEvent("click", { bubbles: true });
  link.dispatchEvent(event);
  assert.equal(event.defaultPrevented, true);
  assert.match(find("#live-programme").textContent, /Ended.*no catch-up/is);
  assert.equal(find("#live-programme a"), null);
  assert.doesNotMatch(find("#live-programme").textContent, /Restart programme|Replay/);
  assert.equal(reads.length, 2);
});

test("Now follows a new window while Earlier and Later keep a deliberate time selection", async () => {
  await open([stations[0]], { one: Array.from({ length: 16 }, (_, i) => programme("game" + i, "Game " + i, i * 30)) });
  click(page(0));
  const first = find(".live-ruler").textContent;
  now += 121 * minute;
  poll();
  await tick();
  assert.notEqual(find(".live-ruler").textContent, first);
  assert.ok(find(".live-now") && find(".live-cell.on-air").textContent.includes("Game 4"));
  assert.ok(document.activeElement === find(page(0)));
  click(page(-3));
  const earlier = find(".live-ruler").textContent;
  now += 60 * minute;
  poll();
  await tick();
  assert.equal(find(".live-ruler").textContent, earlier);
  assert.equal(find(".live-now"), null);
  click(page(0));
  assert.ok(find(".live-now") && find(".live-cell.on-air").textContent.includes("Game 6"));
});

test("station links remain distinct from programme details and a favourite removal keeps a usable focus", async () => {
  await open([stations[0]], { one: shows.one });
  const stationLink = find("a.live-chan-name");
  assert.match(stationLink?.getAttribute("href") ?? "", /^#\/detail\/tv\/one\?station=station\.[a-f0-9]{64}$/);
  assert.equal(stationLink.dataset.start, undefined);
  click(find(".live-fav-mini"));
  click(action("favs-only"));
  click(find(".live-fav-mini"));
  assert.ok(document.activeElement === find(action("favs-only")));
  assert.ok(find(".live-empty"));
  click(action("favs-only"));
});

test("untimed, rolled-over or ambiguous listings cannot offer a made-up event time or programme action", async () => {
  await open([stations[0]], { one: [
    { id: "day", title: "Date only", released: "2027-01-16" },
    { id: "roll", title: "Impossible date", released: "2027-02-29T13:35:00Z" },
    programme("tied-a", "Tied first", 5), programme("tied-b", "Tied second", 5),
  ] });
  click(action("sport"));
  assert.doesNotMatch(find("#live-results").textContent, /Date only|Impossible date/);
  const buttons = host.querySelectorAll("#live-upcoming button");
  assert.equal(buttons.length, 2);
  click(buttons[1]);
  assert.match(find("#live-programme").textContent, /Tied second/);
  assert.equal(find("#live-programme a"), null);
  assert.equal(find("#live-programme " + action("remind")), null);
  key("Unidentified", { keyCode: 461 });
  key("Unidentified", { keyCode: 461, repeat: true });
  assert.ok(document.activeElement === host.querySelectorAll("#live-upcoming button")[1]);
  assert.equal(location.hash, "#/live");
});

test("a programme tagged as news never becomes an event from another category or its station", async () => {
  const tags = [
    { genres: ["News", "Sports"] }, { genres: ["Sports", "News"] }, { categories: ["Sports", "Noticias"] },
    { type: "News", category: "Sport" }, { category: "News", genre: "Football" }, { genre: "News" },
  ];
  await open(stations.slice(0, 2), {
    one: tags.map((tag, i) => programme("bulletin-" + i, "Evening report " + i, i * 5, tag)),
    two: [programme("event", "City final", 15, { categories: ["Sports"] })],
  });
  click(action("sport"));
  assert.doesNotMatch(find("#live-results").textContent, /Evening report/);
  assert.match(find("#live-results").textContent, /City final/);
  click(action("sport"));
  search("Evening report");
  assert.equal(host.querySelectorAll("#live-results button").length, tags.length);
});

test("a provider's last start is no proof of the current programme", async () => {
  await open([stations[0]], { one: [programme("unknown", "Morning match", -5)] });
  assert.doesNotMatch(find(".live-cell a").getAttribute("aria-label"), /on now/i);
  assert.ok(find("a.live-chan-name"));
  click(action("sport"));
  assert.equal(find("#live-on-air"), null);
  click(find("#live-results button"));
  assert.match(find("#live-programme").textContent, /Started.*end time/is);
  assert.equal(find("#live-programme a"), null);
});

test("the grid and a stale reminder click both refuse tied programme starts", async () => {
  await open([stations[0]], { one: [
    programme("red", "Red match", 10), programme("blue", "Blue match", 10), programme("next", "Next match", 70),
  ] });
  const cell = find(".live-cell");
  assert.equal(cell.querySelector(action("remind")), null);
  const old = cell.querySelector("a");
  old.setAttribute("data-action", "live-remind");
  old.setAttribute("aria-pressed", "false");
  old.click();
  assert.equal(saved.has("vortx.live.reminders.one"), false);
});

test("a delayed schedule cannot move focus off Show more matches", async () => {
  const late = Promise.withResolvers();
  await open(stations.slice(0, 2), id => id === "two" ? late.promise :
    Array.from({ length: 60 }, (_, i) => programme("id-" + i, "Tennis " + i, i * 30)));
  click(action("sport"));
  find(action("results-more")).focus();
  late.resolve([programme("late", "Rugby final", 25)]);
  await tick();
  assert.match(find("#live-results").textContent, /Rugby final/);
  assert.ok(document.activeElement === find(action("results-more")));
});

test("an arriving catalogue page keeps the active search, caret and text selection", async () => {
  const catalogue = { ...addon.manifest.catalogs[0], extraSupported: ["skip"] };
  await open([stations[0]], shows, { ...addon, manifest: { ...addon.manifest, catalogs: [catalogue] } });
  const page = Promise.withResolvers(), earlier = globalThis.fetch;
  globalThis.fetch = url => String(url).includes("skip=") ? page.promise : earlier(url);
  click(action("more"));
  search("Blue");
  const field = find("#live-filter");
  field.selectionStart = 1;
  field.selectionEnd = 3;
  page.resolve(Response.json({ metas: [station("other", "Blue service")] }));
  await tick();
  assert.ok(document.activeElement === find("#live-filter"));
  assert.equal(document.activeElement.value, "Blue");
  assert.equal(document.activeElement.selectionStart, 1);
  assert.equal(document.activeElement.selectionEnd, 3);
  assert.match(find("#live-results").textContent, /Blue service/);
});

test("closing details after a change of programme immediately refreshes the grid and restores the original slot", async () => {
  await open([stations[0]], { one: [
    programme("old", "Morning fixture", -5), programme("live", "Current fixture", 5), programme("next", "Evening fixture", 40),
  ] });
  click(find(".live-cell.on-air a"));
  now += 6 * minute;
  poll();
  assert.match(find("#live-programme").textContent, /Ended/);
  key("Escape");
  assert.match(find(".live-cell.on-air a").getAttribute("aria-label"), /Current fixture.*On now/);
  assert.match(document.activeElement.getAttribute("aria-label"), /Morning fixture.*Ended/);
  assert.equal(reads.length, 2);
});

test("clearing an old search follows Now immediately while a deliberately paged window stays pinned", async () => {
  await open([stations[0]], { one: Array.from({ length: 24 }, (_, i) => programme("game" + i, "Game " + i, i * 30)) });
  search("Game");
  now += 185 * minute;
  poll();
  click(action("clear"));
  assert.match(find(".live-cell.on-air a").textContent, /Game 6/);
  assert.ok(document.activeElement === find("#live-filter"));
  assert.ok(find(".live-now"));
  click(page(3));
  await tick();
  const ruler = find(".live-ruler").textContent;
  const grid = find(".live-grid");
  grid.scrollLeft = 62;
  search("Game");
  now += 245 * minute;
  poll();
  key("Escape");
  assert.equal(find(".live-ruler").textContent, ruler);
  assert.equal(find(".live-now"), null);
  assert.ok(grid === find(".live-grid") && grid.scrollLeft === 62);
  assert.ok(document.activeElement === find("#live-filter"));
});

test("verified metadata that disables its own schedule cannot publish videos or trigger another poll", async () => {
  await open([stations[0]], () => ({ behaviorHints: { hasScheduledVideos: false }, videos: shows.one }));
  assert.ok(find("a.live-chan-name"));
  assert.equal(find(".live-cell.on-air"), null);
  click(action("sport"));
  assert.doesNotMatch(find("#live-results").textContent, /Blue v Red|Green v Gold/);
  click(action("clear"));
  now += 16 * minute;
  poll();
  await tick();
  assert.equal(reads.length, 2);
});

test("a verified schedule opt-out during a refresh clears open details and the old listing without losing the station", async () => {
  const update = Promise.withResolvers();
  let read = 0;
  await open([stations[0]], () => ++read === 1 ? shows.one : update.promise);
  now += 16 * minute;
  poll();
  click(find(".live-cell.on-air a"));
  assert.match(find("#live-programme").textContent, /Blue v Red/);
  update.resolve({ behaviorHints: { hasScheduledVideos: false }, videos: [] });
  await tick();
  assert.ok(find("#live-programme").hidden);
  assert.doesNotMatch(host.textContent, /Blue v Red|Green v Gold/);
  assert.ok(document.activeElement === find("a.live-chan-name"));
  now += minute;
  poll();
  await tick();
  assert.equal(read, 2);
  location.hash = find("a.live-chan-name").getAttribute("href");
  assert.equal(liveChannelLookup("tv", "one").programme(addon.transportUrl, now), null);
});

test("a top-level schedule opt-out also wins over contradictory nested hints for this station", async () => {
  const disabled = { hasScheduledVideos: false, behaviorHints: { hasScheduledVideos: true } };
  await open([{ ...stations[0], ...disabled }, stations[1]], id => ({ ...disabled, videos: shows[id] }));
  assert.equal(reads.length, 2, "the opted-out catalogue card is never fetched");
  assert.doesNotMatch(find(".live-grid").textContent, /Blue v Red|Fútbol femenino/);
  now += 16 * minute;
  poll();
  await tick();
  assert.equal(reads.length, 2, "the metadata opt-out is never retried");
});

test("a duplicate schedule veto wins before the first read without changing the first card or other channels", async () => {
  const denied = { ...stations[0], name: "Duplicate", behaviorHints: { hasScheduledVideos: false } };
  await open([stations[0], denied, stations[1]]);
  assert.equal(reads.length, 2);
  assert.deepEqual([...host.querySelectorAll(".live-chan-name")].map(node => node.textContent), ["Arena", "Café"]);
  assert.doesNotMatch(host.textContent, /Blue v Red|Green v Gold/);
  assert.match(host.textContent, /Breakfast/);
});

test("an exhausted page can withdraw a duplicate station's schedule during details and restore station focus", async () => {
  const catalogue = { ...addon.manifest.catalogs[0], extraSupported: ["skip"] };
  await open([stations[1], stations[0]], shows, { ...addon, manifest: { ...addon.manifest, catalogs: [catalogue] } });
  const page = Promise.withResolvers(), earlier = globalThis.fetch;
  globalThis.fetch = url => String(url).includes("skip=2") ? page.promise : earlier(url);
  click(action("more"));
  click(host.querySelectorAll(".live-cell.on-air a")[1]);
  assert.match(find("#live-programme").textContent, /Blue v Red/);
  page.resolve(Response.json({ metas: [{ ...stations[0], hasScheduledVideos: false }] }));
  await tick();
  assert.ok(find("#live-programme").hidden);
  assert.doesNotMatch(host.textContent, /Blue v Red|Green v Gold/);
  assert.match(host.textContent, /Breakfast/);
  assert.equal(find(action("more")), null);
  assert.ok(document.activeElement === host.querySelectorAll(".live-chan-name")[1]);
  click(action("sport"));
  assert.doesNotMatch(find("#live-results").textContent, /Blue v Red|Green v Gold/);
});

test("a later duplicate schedule veto blocks an in-flight response without exhausting a page with a new station", async () => {
  const catalogue = { ...addon.manifest.catalogs[0], extraSupported: ["skip"] };
  const schedule = Promise.withResolvers();
  await open([stations[0]], id => id === "one" ? schedule.promise : shows[id],
    { ...addon, manifest: { ...addon.manifest, catalogs: [catalogue] } });
  const earlier = globalThis.fetch;
  globalThis.fetch = async url => String(url).includes("skip=1")
    ? Response.json({ metas: [{ ...stations[0], behaviorHints: { hasScheduledVideos: false } }, stations[1]] }) : earlier(url);
  click(action("more"));
  await tick();
  schedule.resolve(shows.one);
  await tick();
  assert.ok(find(action("more")));
  assert.equal(host.querySelectorAll(".live-row").length, 2);
  assert.match(host.textContent, /Breakfast/);
  assert.doesNotMatch(host.textContent, /Blue v Red|Green v Gold/);
});
