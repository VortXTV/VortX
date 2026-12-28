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
afterEach(async () => {
  quota = false;
  now = base;
  document.activeElement = document.body;
  (await import("./liveGuide.ts")).purgeAllLiveMemory();
  saved.clear();
  saved.set(roster, JSON.stringify(viewers));
  saved.set(selected, "one");
  renderLive(host, []);
  reads.length = 0;
});

// Run before installing the packaged TV key handler, which also cancels repeated OK.
await test("browser button default activation cannot follow held Enter onto another Live control", async () => {
  await open();
  const enter = repeat => {
    const button = document.activeElement;
    const event = key("Enter", { repeat });
    if (!event.defaultPrevented && button.tagName === "BUTTON") button.click();
  };
  find(action("organise")).focus();
  enter(false);
  enter(true);
  assert.equal(find(action("list-new")).getAttribute("aria-pressed"), "false");
  find(action("list-up") + '[data-index="1"]').focus();
  enter(false);
  enter(true);
  assert.match(find(action("list-toggle")).getAttribute("aria-label"), /^Hide /);
});
initTvPlatform();

test("changing viewers revokes the on-air detail link even after it leaves the guide", async () => {
  await open();
  click(find(".live-cell.on-air a"));
  const link = find("#live-programme " + action("channel"));
  assert.ok(link.isConnected && link.getAttribute("href"));
  window.dispatchEvent(new Event("vortx:profile-changed"));
  assert.equal(link.isConnected, false);
  assert.equal(link.getAttribute("href"), null);
  assert.equal(link.dispatchEvent(new FakeEvent("click", { bubbles: true })), false);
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

const editGuide = action("guide-edit");
const correct = name => action("correct-" + name);
const chooseCorrection = (name, index) => click(correct(name) + '[data-index="' + index + '"]');
const linkedGroups = [
  station("one", "Alpha", { "group-title": "First", channelNumber: 8 }),
  station("two", "Second", { "group-title": "Next", channelNumber: 7 }),
];

function linkOtherGuide(stationIndex) {
  click(editGuide);
  chooseCorrection("station", stationIndex);
  click(correct("listing"));
  click(correct("pick"));
  click(correct("save"));
}

test("a match across groups keeps the original station rights and loses its donor when hidden", async () => {
  await open(linkedGroups);
  linkOtherGuide(0);
  click(action("groups"));
  click(action("group-choose") + '[data-index="0"]');
  assert.equal(host.querySelectorAll(".live-row").length, 1);
  assert.match(find(".live-row").textContent, /Breakfast/);
  assert.equal(find(".live-row .live-remind"), null);
  const route = find(".live-chan-name").getAttribute("href");
  key("8");
  assert.equal(location.hash, route);
  assert.equal(liveChannelLookup("tv", "one").programme(addon.transportUrl, now).title, "Blue v Red");
  location.hash = "#/live";
  click(action("organise"));
  click(edit("toggle", 1));
  click(action("apply-list"));
  assert.doesNotMatch(host.textContent, /Breakfast/);
  assert.match(find(".live-row").textContent, /Blue v Red/);
});

test("opening on favourites declines a channel number outside that guide", async () => {
  await open(linkedGroups);
  click(".live-fav-mini");
  click(editGuide);
  click(correct("favourites"));
  click(correct("save"));
  await open(linkedGroups);
  assert.equal(host.querySelectorAll(".live-row").length, 1);
  key("7");
  assert.equal(location.hash, "#/live");
  assert.match(find("#live-number").textContent, /No channel 7/);
  key("8");
  assert.ok(liveChannelLookup("tv", "one"));
});

test("an ordinary guide match cannot reveal the original sports score in a channel preview", async () => {
  await open(linkedGroups, { ...shows, two: { genres: ["Sports"],
    videos: [programme("x", "Blue won 3–0", -10), programme("y", "Later", 20)] } });
  const route = find(".live-chan-name").getAttribute("href");
  location.hash = route;
  assert.doesNotMatch(liveChannelLookup("tv", "one")(1).label, /Blue won|3–0/);
  location.hash = "#/live";
  linkOtherGuide(1);
  location.hash = route;
  assert.doesNotMatch(liveChannelLookup("tv", "one")(1).label, /Blue won|3–0/);
});

test("a reminder outside favourites opens only the exact station from that group", async () => {
  await open(linkedGroups);
  click(".live-fav-mini");
  click(host.querySelectorAll(".live-row")[1].querySelector(".live-remind"));
  assert.ok(saved.has("vortx.live.reminders.one"));
  click(editGuide);
  click(correct("favourites"));
  click(correct("save"));
  await open(linkedGroups);
  now += 4 * minute;
  poll();
  click(action("watch"));
  const target = liveChannelLookup("tv", "two");
  assert.ok(target);
  assert.equal(target(1), undefined);
  assert.equal(target(-1), undefined);
});

test("Previous opens the precise admitted channel even when it is outside favourites", async () => {
  await open(linkedGroups);
  const links = [...host.querySelectorAll(".live-chan-name")].map(node => node.getAttribute("href"));
  for (const [i, id] of [[1, "two"], [0, "one"]]) {
    location.hash = links[i];
    liveChannelLookup("tv", id).confirmPlayback();
    location.hash = "#/live";
  }
  click(".live-fav-mini");
  click(editGuide);
  click(correct("favourites"));
  click(correct("save"));
  await open(linkedGroups);
  location.hash = find("#live-bar a").getAttribute("href");
  assert.ok(liveChannelLookup("tv", "two"));
});

function enterCorrection(selector, value) {
  const input = find(selector);
  assert.ok(input, selector);
  input.focus();
  input.value = value;
  input.dispatchEvent(new FakeEvent("input", { bubbles: true }));
}
const guideKey = () => [...saved.keys()].find(k => k.startsWith("vortx.live.") && k.endsWith(".guide"));
const testGuide = `<tv><channel id="opaque.one"><display-name>Other listings</display-name>
  <icon src="https://unused.invalid/private.jpg"/></channel>
  <programme channel="opaque.one" start="20270115075500 +0000" stop="20270115090000 +0000">
    <title lang="en">At home</title><title lang="fr">Chez moi</title><desc lang="fr">Une &amp; deux</desc></programme>
  </tv>`;
async function attachFile(file) {
  const input = find("#live-guide-file");
  assert.ok(input);
  input.files = [file];
  input.dispatchEvent(new FakeEvent("change", { bubbles: true }));
  await tick();
}

test("guide editing previews both shifts, survives a return and never moves the provider's actual DVR or reminder", async () => {
  await open();
  const raw = find(".live-cell.on-air a").getAttribute("data-start");
  const route = find("a.live-chan-name").getAttribute("href");
  click(editGuide);
  chooseCorrection("station", 0);
  enterCorrection("#live-shift-source", "+30");
  enterCorrection("#live-shift-station", "-10");
  assert.match(find("#live-correction-preview").textContent, /\+20 min/);
  click(correct("save"));
  assert.ok(document.activeElement === find(editGuide));
  assert.equal(Number(find(".live-cell a").dataset.start), Number(raw) + 20 * minute);
  assert.equal(find(".live-row .live-remind"), null);
  assert.equal(Number(host.querySelectorAll(".live-row")[1].querySelector(".live-cell a").dataset.start), base + 20 * minute);
  assert.equal(find("a.live-chan-name").getAttribute("href"), route);
  assert.doesNotMatch(saved.get(guideKey()), /Arena|Café|private-fixture|Blue|one|https:/);
  location.hash = route;
  assert.equal(liveChannelLookup("tv", "one").programme(addon.transportUrl, now).start, Number(raw));
  await open();
  assert.equal(Number(find(".live-cell a").dataset.start), Number(raw) + 20 * minute);
  click(editGuide);
  chooseCorrection("station", 0);
  click(correct("reset-source"));
  click(correct("reset-station"));
  click(correct("save"));
  assert.equal(find(".live-cell a").dataset.start, raw);
  assert.equal(guideKey(), undefined);
});

test("TV can explicitly choose another visible listing and logo without changing the clicked station or loading another source", async () => {
  const rows = [stations[0], { ...stations[1], logo: "https://allowed.invalid/icon.png" }, stations[3]];
  await open(rows);
  const route = find("a.live-chan-name").getAttribute("href"), baseline = reads.length;
  click(editGuide);
  chooseCorrection("station", 0);
  click(correct("listing"));
  click(correct("pick"));
  click(correct("art"));
  click(correct("pick"));
  click(correct("save"));
  const first = find(".live-row");
  assert.match(first.textContent, /Breakfast/);
  assert.equal(first.querySelector("img").getAttribute("src"), rows[1].logo);
  assert.equal(first.querySelector("a.live-chan-name").getAttribute("href"), route);
  assert.equal(first.querySelector(".live-remind"), null);
  click(first.querySelector(".live-cell a"));
  assert.match(find("#live-programme").textContent, /Breakfast/);
  assert.equal(find("#live-programme a"), null);
  assert.equal(key("Unidentified", { keyCode: 461 }).defaultPrevented, true);
  assert.ok(document.activeElement === first.querySelector(".live-cell a"));
  assert.equal(reads.length, baseline);
  assert.doesNotMatch(saved.get(guideKey()), /icon\.png|Café|Breakfast|private-fixture/);
  await open([rows[0], rows[2]]);
  assert.doesNotMatch(host.textContent, /Breakfast|Café/);
  assert.equal(find(".live-row img"), null);
  assert.match(find(".live-row").textContent, /Blue v Red/);
});

test("local XMLTV maps to an unscheduled channel, honours language and never imports a logo, provider call or action", async () => {
  await open([stations[3]]);
  assert.equal(reads.length, 1);
  click(editGuide);
  await attachFile(new File([testGuide], "guide.xml"));
  enterCorrection("#live-guide-language", "fr-FR");
  chooseCorrection("station", 0);
  click(correct("listing"));
  assert.match(host.textContent, /Other listings/);
  click(correct("pick"));
  assert.match(find("#live-correction-preview").textContent, /Chez moi/);
  click(correct("save"));
  assert.match(find(".live-row").textContent, /Chez moi/);
  assert.equal(find(".live-row img"), null);
  assert.doesNotMatch(saved.get(guideKey()), /opaque\.one|unused\.invalid|private\.jpg|guide\.xml/);
  await open([stations[3]]);
  search("chez");
  click("#live-on-air button");
  assert.match(find("#live-programme").textContent, /Une & deux/);
  assert.equal(find("#live-programme a"), null);
  assert.equal(find("#live-programme " + action("remind")), null);
  assert.equal(reads.length, 2);
  key("Escape");
  key("Escape");
  click(editGuide);
  click(correct("remove-file"));
  click(correct("save"));
  assert.doesNotMatch(host.textContent, /Chez moi/);
  assert.doesNotMatch(saved.get(guideKey()) ?? "", /Chez moi/);
});

test("XMLTV sports categories and station names keep results masked on a general channel after reopening", async () => {
  for (const [category, name] of [
    ["<category>Sports</category>", "Other listings"],
    ['<category lang="es">Deportes</category>', "Other listings"],
    ["", "Venue Sports"],
  ]) {
    await open([stations[1]]);
    click(editGuide);
    const file = testGuide.replace("Other listings", name).replace("At home", "Blue won 3-0")
      .replace("Une &amp; deux", "Victory by 3-0").replace("</programme>", category + "</programme>");
    await attachFile(new File([file], "guide.xml"));
    chooseCorrection("station", 0);
    click(correct("listing"));
    click(correct("pick"));
    assert.doesNotMatch(find("#live-correction-preview").textContent, /Blue won|3-0/);
    click(correct("save"));
    await open([stations[1]]);
    const cell = find(".live-cell.on-air a");
    assert.match(cell.textContent, /Event details hidden/);
    assert.doesNotMatch(cell.getAttribute("aria-label"), /Blue won|3-0/);
    click(cell);
    assert.doesNotMatch(find("#live-programme").innerHTML, /Blue won|3-0|Victory/);
    assert.equal(find("#live-programme a"), null);
    key("Escape");
    click(action("sport"));
    assert.match(find("#live-on-air").textContent, /Event details hidden/);
    assert.doesNotMatch(find("#live-results").innerHTML, /Blue won|3-0|Victory/);
    search("Blue won");
    assert.match(find("#live-results").textContent, /No matches/);
  }
});


test("guide editor handles oversized and cancelled reads, invalid shifts, storage conflicts and immediate retirement", async () => {
  await open();
  click(editGuide);
  await attachFile({ size: 1048577, arrayBuffer() { throw Error("must not read"); } });
  assert.match(find("#live-list-note").textContent, /1 MB/);
  const read = Promise.withResolvers();
  await attachFile({ size: testGuide.length, arrayBuffer: () => read.promise });
  key("Unidentified", { keyCode: 10009 });
  assert.ok(document.activeElement === find(editGuide));
  read.resolve(new TextEncoder().encode(testGuide).buffer);
  await tick();
  assert.doesNotMatch(host.textContent, /Other listings/);
  assert.equal(guideKey(), undefined);
  click(editGuide);
  chooseCorrection("station", 0);
  enterCorrection("#live-shift-source", "721");
  click(correct("save"));
  assert.match(find("#live-list-note").textContent, /720/);
  assert.equal(guideKey(), undefined);
  enterCorrection("#live-shift-source", "15");
  quota = true;
  click(correct("save"));
  assert.match(find("#live-list-note").textContent, /save/i);
  assert.equal(find("#live-shift-source").value, "15");
  quota = false;
  click(correct("save"));
  const slot = guideKey(), previous = saved.get(slot);
  click(editGuide);
  chooseCorrection("station", 0);
  enterCorrection("#live-shift-source", "30");
  saved.delete(slot);
  click(correct("save"));
  assert.equal(saved.has(slot), false);
  assert.ok(find(editGuide));
  saved.set(slot, previous);
  await open();
  click(editGuide);
  chooseCorrection("station", 0);
  const stale = find(correct("save"));
  saved.set(roster, JSON.stringify([{ ...viewers[0], maturityCeiling: 12 }, viewers[1]]));
  window.dispatchEvent(Object.assign(new Event("storage"), { key: roster }));
  stale.click();
  assert.equal(saved.get(slot), previous);
  assert.equal(find("#live-shift-source"), null);
  await open();
  assert.equal(find(editGuide), null);
  assert.equal(Number(find(".live-cell a").dataset.start), base - 5 * minute);
});

test("populated-only uses loaded guide rows, exact copy collapse preserves ties, and past-only schedules remain browsable", async () => {
  const a = programme("first", "First", 5);
  await open(stations, { one: [a, { ...a }, { ...a, id: "other" }, { ...a, overview: "Alternate" }, programme("last", "Last", 50)],
    two: [programme("ended", "Past bulletin", -80)] });
  click(action("populated"));
  assert.equal(host.querySelectorAll(".live-row").length, 2);
  search("First");
  assert.equal(host.querySelectorAll("#live-upcoming button").length, 3);
  click(host.querySelectorAll("#live-upcoming button")[2]);
  assert.match(find("#live-programme").textContent, /Alternate/);
  assert.equal(find("#live-programme " + action("remind")), null);
  key("Escape");
  assert.ok(document.activeElement === host.querySelectorAll("#live-upcoming button")[2]);
  key("Escape");
  click(page(-3));
  const past = host.querySelectorAll(".live-row")[1].querySelector(".live-cell a");
  assert.match(past.textContent, /Past bulletin/);
  click(past);
  assert.match(find("#live-programme").textContent, /Ended|Earlier/);
  assert.equal(find("#live-programme a"), null);
  assert.equal(find("#live-programme " + action("remind")), null);
  key("Escape");
  assert.ok(document.activeElement === past);
  click(action("populated"));
  assert.equal(host.querySelectorAll(".live-row").length, 4);
});

test("settings route opens the real guide editor, the opening favourites choice is profile-local", async () => {
  await open();
  click(find(".live-fav-mini"));
  location.hash = "#/live?edit=guide";
  renderLive(host, [addon]);
  await loadLive([addon]);
  assert.ok(find("#live-guide-language"));
  click(correct("favourites"));
  click(correct("save"));
  await open();
  assert.equal(host.querySelectorAll(".live-row").length, 1);
  saved.set(selected, "two");
  await open();
  assert.equal(host.querySelectorAll(".live-row").length, 4);
});

test("tied grid slots keep every distinct listing available with exact focus and no playback grant", async () => {
  const first = programme("original", "Early show", -10);
  await open([stations[1]], { two: [first, { ...first }, programme("distinct", "Other show", -10), programme("later", "Following", 45)] });
  const anchor = find(".live-cell a");
  click(anchor);
  assert.match(find("#live-programme").textContent, /1 of 2/);
  click(action("slot-next"));
  assert.match(find("#live-programme").textContent, /Other show/);
  assert.equal(find("#live-programme a"), null);
  assert.equal(find("#live-programme " + action("remind")), null);
  key("Unidentified", { keyCode: 10009 });
  assert.ok(document.activeElement === anchor);
});

test("past programme search stays local and selecting a finished result leaves the station route untouched", async () => {
  await open([stations[1]], { two: [programme("old", "Morning bulletin", -140),
    programme("older", "Earlier bulletin", -200), programme("last", "Unconfirmed", -80)] });
  search("bulletin");
  assert.match(find("#live-results").textContent, /Earlier.*Morning bulletin.*Earlier bulletin/s);
  click("#live-earlier button");
  assert.match(find("#live-programme").textContent, /Ended.*no catch-up/is);
  assert.equal(find("#live-programme a"), null);
  assert.equal(find("#live-programme " + action("remind")), null);
  assert.equal(reads.length, 2);
});

test("the active XMLTV detail is removed when a different tab clears this viewer’s guide", async () => {
  await open([stations[3]]);
  click(editGuide);
  await attachFile(new File([testGuide], "guide.xml"));
  chooseCorrection("station", 0);
  click(correct("listing"));
  click(correct("pick"));
  click(correct("save"));
  click(".live-cell a");
  assert.match(find("#live-programme").textContent, /At home/i);
  const key = guideKey();
  saved.delete(key);
  window.dispatchEvent(Object.assign(new Event("storage"), { key }));
  assert.doesNotMatch(host.textContent, /At home/i);
  assert.ok(find("#live-programme").hidden);
});

test("guide settings refuse oversized, corrupt and unreadable stored imports and never apply edits to a replacement playlist", async () => {
  const source = { ...addon, manifest: { ...addon.manifest } };
  await open(stations, shows, source);
  click(editGuide);
  chooseCorrection("station", 0);
  click(correct("plus-station"));
  click(correct("save"));
  const key = guideKey(), value = saved.get(key);
  assert.equal(Number(find(".live-cell a").dataset.start), base + 10 * minute);
  source.manifest.id = "replacement";
  await open(stations, shows, source);
  assert.equal(Number(find(".live-cell a").dataset.start), base - 5 * minute);
  for (const raw of ["{", value.replace('"minutes":15', '"minutes":7200'), " ".repeat(1500001)]) {
    saved.set(key, raw);
    await open();
    assert.equal(find(editGuide), null);
    assert.match(host.textContent, /settings could not be read/);
    assert.equal(Number(find(".live-cell a").dataset.start), base - 5 * minute);
    assert.equal(saved.get(key), raw);
  }
});

test("guide file and station corrections follow Live profile deletion and sign-out", async () => {
  const { forgetLiveProfile, purgeAllLiveMemory } = await import("./liveGuide.ts");
  const length = Object.getOwnPropertyDescriptor(localStorage, "length");
  Object.defineProperty(localStorage, "length", { get: () => saved.size, configurable: true });
  localStorage.key = index => [...saved.keys()][index];
  try {
    await open();
    click(editGuide);
    await attachFile(new File([testGuide], "guide.xml"));
    click(correct("save"));
    const original = guideKey();
    assert.match(saved.get(original), /At home/);
    saved.set(selected, "two");
    await open();
    click(editGuide);
    assert.match(host.textContent, /No file selected/);
    chooseCorrection("station", 0);
    click(correct("plus-station"));
    click(correct("save"));
    forgetLiveProfile("one");
    assert.ok(!saved.has(original));
    assert.ok(guideKey());
    purgeAllLiveMemory();
    assert.equal(guideKey(), undefined);
    assert.doesNotMatch(host.textContent, /At home|Blue v Red/);
  } finally {
    delete localStorage.key;
    if (length) Object.defineProperty(localStorage, "length", length);
    else delete localStorage.length;
  }
});


test("an explicit favourite loads only its own listing and its visible donor, never the donor’s own edit", async () => {
  await open();
  click(".live-fav-mini");
  click(editGuide);
  click(correct("favourites"));
  chooseCorrection("station", 0);
  click(correct("listing"));
  click(correct("pick"));
  key("Escape");
  chooseCorrection("station", 1);
  click(correct("listing"));
  chooseCorrection("pick", 1);
  click(correct("save"));
  const read = reads.length;
  await open();
  assert.equal(host.querySelectorAll(".live-row").length, 1);
  assert.match(find(".live-row").textContent, /Breakfast/);
  assert.doesNotMatch(find(".live-row").textContent, /Blue v Red|News and sport/);
  assert.deepEqual(reads.slice(read).map(path => path.split("/").at(-1)).sort(), ["channels.json", "one.json", "two.json"]);
  await open([stations[0], stations[2], stations[3]]);
  assert.match(find(".live-row").textContent, /Blue v Red/);
});

test("an XMLTV-only row moves on with the guide clock without scheduling provider reads", async () => {
  await open([stations[3]]);
  click(editGuide);
  const next = testGuide.replace("</tv>", `<programme channel="opaque.one" start="20270115090000 +0000"
    stop="20270115093000 +0000"><title>Follow-up</title></programme></tv>`);
  await attachFile(new File([next], "guide.xml"));
  chooseCorrection("station", 0);
  click(correct("listing"));
  click(correct("pick"));
  click(correct("save"));
  assert.match(find(".live-cell.on-air").textContent, /At home/);
  now += 61 * minute;
  poll();
  assert.match(find(".live-cell.on-air").textContent, /Follow-up/);
  assert.equal(reads.length, 1);
});

test("Back on a TV returns to the same filtered station and discards a cancelled multi-channel draft", async () => {
  const list = Array.from({ length: 58 }, (_, i) => station("s" + i, "Venue " + i,
    { behaviorHints: { hasScheduledVideos: false } }));
  await open(list);
  click(editGuide);
  enterCorrection("#live-list-filter", "venue");
  click(correct("next"));
  assert.equal(host.querySelectorAll(correct("station")).length, 24);
  chooseCorrection("station", 32);
  click(correct("plus-station"));
  click(correct("listing"));
  assert.equal(controllerNavigate("back"), true);
  assert.ok(document.activeElement === find(correct("listing")));
  key("Unidentified", { keyCode: 461 });
  assert.ok(document.activeElement === find(correct("station") + '[data-index="32"]'));
  key("Escape");
  assert.ok(document.activeElement === find(editGuide));
  assert.equal(guideKey(), undefined);
});


test("Listed only updates when a pending station arrives and keeps the current control focused", async () => {
  const late = Promise.withResolvers();
  await open([stations[0], stations[1]], id => id === "two" ? late.promise : shows.one);
  click(action("populated"));
  assert.equal(host.querySelectorAll(".live-row").length, 1);
  late.resolve(shows.two);
  await tick();
  assert.equal(host.querySelectorAll(".live-row").length, 2);
  assert.ok(document.activeElement === find(action("populated")));
});

test("withdrawing a linked listing clears open details even if the target has its own channel shift", async () => {
  const answer = Promise.withResolvers();
  let count = 0;
  await open([stations[0], stations[1]], id => id === "one" ? shows.one : ++count === 1 ? shows.two : answer.promise);
  click(editGuide);
  chooseCorrection("station", 0);
  click(correct("listing"));
  click(correct("pick"));
  click(correct("plus-station"));
  click(correct("save"));
  now += 16 * minute;
  poll();
  await tick();
  click(".live-row .live-cell a");
  assert.match(find("#live-programme").textContent, /Breakfast/);
  answer.resolve({ behaviorHints: { hasScheduledVideos: false }, videos: [] });
  await tick();
  assert.ok(find("#live-programme").hidden);
  assert.doesNotMatch(host.textContent, /Breakfast/);
  assert.match(find(".live-row").textContent, /Blue v Red/);
});


test("a mapped sports programme keeps result masking in search, details, the timeline and its accessible name", async () => {
  await open([stations[1], stations[0]], { ...shows, one: [
    programme("first", "Blue won 3–0", -4, { overview: "3–0 at full time" }), programme("second", "Highlights", 30)] });
  click(editGuide);
  chooseCorrection("station", 0);
  click(correct("listing"));
  click(correct("pick"));
  click(correct("save"));
  assert.doesNotMatch(find(".live-row").innerHTML, /3–0|Blue won/);
  click(".live-row .live-cell a");
  assert.doesNotMatch(find("#live-programme").innerHTML, /3–0|Blue won/);
  key("Escape");
  click(action("sport"));
  assert.doesNotMatch(find("#live-results").innerHTML, /3–0|Blue won/);
});

test("a loaded catalogue page can revoke a mapped listing while its detail is open", async () => {
  const catalogue = { ...addon.manifest.catalogs[0], extraSupported: ["skip"] };
  await open([stations[1], stations[0]], shows, { ...addon, manifest: { ...addon.manifest, catalogs: [catalogue] } });
  click(editGuide);
  chooseCorrection("station", 0);
  click(correct("listing"));
  click(correct("pick"));
  click(correct("save"));
  const later = Promise.withResolvers(), read = globalThis.fetch;
  globalThis.fetch = url => String(url).includes("skip=2") ? later.promise : read(url);
  click(action("more"));
  click(".live-row .live-cell a");
  assert.match(find("#live-programme").textContent, /Blue v Red/);
  later.resolve(Response.json({ metas: [{ ...stations[0], hasScheduledVideos: false }] }));
  await tick();
  assert.ok(find("#live-programme").hidden);
  assert.doesNotMatch(host.textContent, /Blue v Red/);
  assert.ok(find(".live-row").contains(document.activeElement));
});


test("a historical guide response cannot erase a future reminder when the provider reuses its event ID and title", async () => {
  const row = stations[1];
  await open([row], { two: [programme("daily", "Daily briefing", 15), programme("next", "Evening", 45)] });
  click(".live-row .live-remind");
  const key = "vortx.live.reminders.one";
  const original = saved.get(key);
  assert.match(original, /"event":/);
  await open([row], { two: [programme("daily", "Daily briefing", -150), programme("old", "Earlier news", -120)] });
  assert.equal(saved.get(key), original);
  search("briefing");
  click("#live-earlier button");
  assert.equal(find("#live-programme " + action("remind")), null);
  assert.equal(find("#live-programme a"), null);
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

const manage = () => click(action("organise"));
const saveList = () => click(action("apply-list"));
const edit = (op, index) => action("list-" + op) + '[data-index="' + index + '"]';
const lineupKeys = () => [...saved.keys()].filter(k => k.startsWith("vortx.live.lineup."));
const titles = () => [...host.querySelectorAll(".live-chan-name")].map(row => row.textContent.trim());
const grouped = [
  station("one", "Arena", { "group-title": "Match day", channelNumber: 8 }),
  station("two", "Café", { "group-title": "Match day", channelNumber: 7 }),
  station("three", "Regional News", { "group-title": "Local" }),
  station("two", "Duplicate", { "group-title": "Local" }),
];

test("Manage channels keeps shared stations in visible groups, hides stations everywhere, and restores an empty guide", async () => {
  await open(grouped);
  assert.deepEqual(titles(), ["Arena", "Café", "Regional News"]);
  const readsBefore = reads.length;
  manage();
  assert.match(find("#live-editor").textContent, /Match day.*Local/s);
  click(edit("toggle", 0));
  assert.match(find(edit("toggle", 0)).getAttribute("aria-label"), /Show Match day/);
  assert.ok(document.activeElement === find(edit("toggle", 0)));
  click(edit("channels", 1));
  assert.match(find("#live-editor").textContent, /Duplicate/);
  key("Unidentified", { keyCode: 461 });
  assert.ok(document.activeElement === find(edit("channels", 1)));
  saveList();
  assert.deepEqual(titles(), ["Duplicate", "Regional News"]);
  assert.ok(document.activeElement === find(action("organise")));
  manage();
  click(edit("toggle", 0));
  click(edit("channels", 0));
  click(edit("toggle", 1));
  saveList();
  assert.deepEqual(titles(), ["Arena", "Regional News"], "a station hide applies in every group");
  const raw = lineupKeys().map(key => [key, saved.get(key)]);
  assert.equal(raw.length, 1);
  assert.doesNotMatch(JSON.stringify(raw), /private-fixture|station\.invalid|Match day|Local|Café|two|Arena|one|Regional/);
  manage();
  click(edit("toggle", 0));
  click(edit("toggle", 1));
  saveList();
  assert.match(find("#live-body").textContent, /all channels are hidden/i);
  assert.equal(reads.length, readsBefore);
  await open(grouped);
  assert.equal(reads.length, readsBefore + 1, "hidden channels never request metadata on reload");
  manage();
  click(action("list-reset"));
  assert.equal(controllerNavigate("back"), true);
  assert.ok(document.activeElement === find(action("organise")));
  assert.deepEqual(titles(), [], "Back cancels the draft reset");
  manage();
  click(action("list-reset"));
  saveList();
  assert.deepEqual(titles(), ["Arena", "Café", "Regional News"]);
  assert.deepEqual(lineupKeys(), []);
});

test("hidden Live choices leave no reminders, favourite, history, keyword, keypad or neighbour targets", async () => {
  await open(grouped);
  click(".live-fav-mini");
  click(".live-row .live-remind");
  const links = host.querySelectorAll(".live-chan-name").map(n => n.getAttribute("href"));
  for (const [index, id] of [[0, "one"], [1, "two"]]) {
    location.hash = links[index];
    liveChannelLookup("tv", id).confirmPlayback();
    location.hash = "#/live";
  }
  manage();
  click(edit("channels", 0));
  click(edit("toggle", 0));
  saveList();
  now += 39 * minute;
  poll();
  assert.doesNotMatch(find("#live-banner").textContent, /Arena|Green v Gold/);
  search("Arena");
  assert.match(find("#live-results").textContent, /No matches/);
  click(action("clear"));
  key("8");
  assert.equal(location.hash, "#/live");
  assert.doesNotMatch(find("#live-number").textContent, /Arena/);
  click(action("view") + '[data-view="channels"]');
  assert.doesNotMatch(host.textContent, /Previous|Arena/);
  location.hash = links[1];
  const lookup = liveChannelLookup("tv", "two");
  assert.equal(lookup(-1), undefined);
  assert.match(lookup(1).label, /Regional News/);
  location.hash = links[0];
  assert.equal(liveChannelLookup("tv", "one"), undefined);
  location.hash = "#/live";
  manage();
  click(action("list-reset"));
  saveList();
  assert.match(host.textContent, /Previous.*Arena/s);
  assert.match(find("#live-banner").textContent, /Green v Gold/);
});

test("group and channel moves persist, keep stable shortcuts, and hide-new preserves old visibility", async () => {
  const initial = grouped.slice(0, 3);
  await open(initial);
  manage();
  click(edit("up", 1));
  assert.match(find("#live-editor").textContent, /Local.*Match day/s);
  click(edit("channels", 1));
  click(edit("up", 1));
  key("Escape");
  click(action("list-new"));
  saveList();
  assert.deepEqual(titles(), ["Regional News", "Café", "Arena"]);
  const more = [...initial, station("four", "Hall", { "group-title": "Festival" }), station("five", "Studio", { "group-title": "Local" })];
  await open(more);
  assert.deepEqual(titles(), ["Regional News", "Studio", "Café", "Arena"]);
  key("7");
  assert.match(location.hash, /^#\/detail\/tv\/two/);
  location.hash = "#/live";
  manage();
  assert.match(find(edit("toggle", 2)).getAttribute("aria-label"), /Show Festival/);
  click(edit("toggle", 2));
  saveList();
  await open(more);
  assert.deepEqual(titles(), ["Regional News", "Studio", "Café", "Arena", "Hall"]);
  manage();
  click(edit("toggle", 2));
  key("Unidentified", { keyCode: 10009 });
  assert.equal(titles().length, 5, "remote Back discards changes");
  assert.equal(location.hash, "#/live");
});

test("organiser rejects stale viewer, source and tab edits, and reports a failed save without losing the draft", async () => {
  await open(grouped);
  manage();
  click(edit("toggle", 0));
  quota = true;
  saveList();
  assert.match(find("#live-editor").textContent, /could not save/i);
  assert.equal(lineupKeys().length, 0);
  quota = false;
  saveList();
  const [key] = lineupKeys(), old = saved.get(key);
  manage();
  click(edit("toggle", 1));
  saved.delete(key);
  saveList();
  assert.equal(saved.has(key), false, "a newer tab reset wins");
  assert.deepEqual(titles(), ["Arena", "Café", "Regional News"]);
  saved.set(key, old);
  await open(grouped);
  manage();
  click(edit("toggle", 1));
  saved.set(selected, "two");
  saveList();
  assert.equal(saved.get(key), old);
  window.dispatchEvent(new Event("vortx:profile-changed"));
  assert.doesNotMatch(host.textContent, /Match day|Café/);
  await open(grouped);
  assert.equal(titles().length, 3);
  const other = { ...addon, transportUrl: "https://station.invalid/other/manifest.json" };
  saved.set(selected, "one");
  await open(grouped, shows, other);
  assert.equal(titles().length, 3);
  manage();
  click(edit("toggle", 0));
  other.transportUrl = addon.transportUrl;
  saveList();
  assert.deepEqual(lineupKeys(), [key]);
  assert.equal(saved.get(key), old);
});

test("organiser pages and searches a large group locally, including escaped labels and accessible focus", async () => {
  const list = Array.from({ length: 151 }, (_, n) => station("s" + n, "Name " + n,
    { "group-title": "<Local & music>", behaviorHints: { hasScheduledVideos: false } }));
  await open(list);
  manage();
  assert.equal(find("#live-editor local"), null);
  assert.match(find("#live-editor").textContent, /<Local & music>/);
  click(edit("channels", 0));
  assert.ok(host.querySelectorAll(action("list-toggle")).length <= 30);
  click(action("list-next"));
  assert.ok(document.activeElement === find(edit("toggle", 24)));
  const field = find("#live-list-filter");
  field.focus();
  field.value = "Name 150";
  field.dispatchEvent(new FakeEvent("input", { bubbles: true }));
  assert.ok(document.activeElement === field && field.isConnected);
  assert.equal(host.querySelectorAll(action("list-toggle")).length, 1);
  click(edit("toggle", 150));
  saveList();
  assert.equal(titles().length, 150);
  assert.equal(titles().includes("Name 150"), false);
  assert.equal(reads.length, 1);
});

test("large Live lists bound both grids while search, station shortcuts and neighbours span every page", async t => {
  const list = Array.from({ length: 10000 }, (_, n) => station("s" + n, "Station " + n,
    { "group-title": "Group " + (n % 100), channelNumber: n + 1, behaviorHints: { hasScheduledVideos: false } }));
  const start = performance.now();
  await open(list);
  const count = titles().length;
  assert.ok(count <= 250 && count > 0);
  const loaded = performance.now();
  manage();
  click(edit("channels", 0));
  assert.equal(host.querySelectorAll(action("list-toggle")).length, 24);
  click(edit("toggle", 0));
  const edited = performance.now();
  saveList();
  assert.equal(titles()[0], "Station 1");
  t.diagnostic("10k station simulated DOM, listing and guide " + (loaded - start).toFixed(1) +
    " ms, opening and editing " + (edited - loaded).toFixed(1) + " ms, applying and redrawing " +
    (performance.now() - edited).toFixed(1) + " ms");
  manage();
  click(action("list-reset"));
  saveList();
  assert.ok(find(action("range-next")));
  const route = host.querySelectorAll(".live-chan-name").at(-1).getAttribute("href");
  location.hash = route;
  assert.match(liveChannelLookup("tv", "s" + (count - 1))(1).label, new RegExp("Station " + count));
  location.hash = "#/live";
  click(action("range-next"));
  assert.equal(titles()[0], "Station " + count);
  assert.ok(document.activeElement === find(".live-chan-name"));
  click(action("range-prev"));
  search("Station 9998");
  assert.match(find("#live-results").textContent, /Station 9998/);
  assert.equal(find(action("range-next")).closest("[hidden]") !== null, true);
  click(action("clear"));
  find(".live-chan-name").focus();
  key("9"); key("9"); key("9"); key("9");
  assert.match(location.hash, /^#\/detail\/tv\/s9998/);
  location.hash = "#/live";
  click(action("view") + '[data-view="channels"]');
  assert.equal(host.querySelectorAll(".live-card").length, count);
  click(action("range-next"));
  assert.equal(find(".live-card a").getAttribute("title"), "Station " + count);
  assert.ok(document.activeElement === find(".live-card a"));
  assert.equal(reads.length, 1);
});

test("a playlist selection isolates overlapping providers, honours late duplicates and retires stale neighbour actions", async () => {
  const other = { ...addon, transportUrl: "https://second.invalid/private-b/manifest.json" };
  const providers = [addon, other].map(a => ({ ...a, manifest: { ...a.manifest, resources: ["catalog"],
    catalogs: [{ type: "tv", id: "channels", extraSupported: ["skip"] }] } }));
  saved.set("vortx.web.addons.v1", JSON.stringify(providers.map(p => p.transportUrl)));
  location.hash = "#/live";
  globalThis.fetch = async url => {
    const { hostname, pathname } = new URL(url);
    if (pathname.includes("skip=")) return Response.json({ metas: [
      station("same", "Old name", { "group-title": "Visible" }),
      station("new", "Late arrival", { "group-title": "New group" }),
    ] });
    return Response.json({ metas: [station("same", hostname === "second.invalid" ? "Overseas" : "Domestic",
      { "group-title": "Shared" }), station("local", "Local " + hostname[0], { "group-title": "Visible" })] });
  };
  renderLive(host, providers);
  await loadLive(providers);
  click(action("view") + '[data-view="guide"]');
  manage();
  assert.doesNotMatch(host.innerHTML, /private-b|private-fixture/);
  click(edit("source", 0));
  click(edit("toggle", 0));
  click(action("list-new"));
  saveList();
  assert.deepEqual(titles(), ["Local s", "Overseas", "Local s"]);
  location.hash = "#/detail/tv/same";
  assert.equal(liveChannelLookup("tv", "same"), undefined, "hiding a duplicate does not make the bare station unambiguous");
  location.hash = "#/live";
  click(action("more"));
  await tick();
  assert.deepEqual(titles(), ["Old name", "Local s", "Overseas", "Local s"]);
  const route = find(".live-chan-name").getAttribute("href");
  location.hash = route;
  const lookup = liveChannelLookup("tv", "same");
  const next = lookup(1);
  const [key] = lineupKeys();
  saved.delete(key);
  next.open();
  assert.equal(location.hash, route);
  assert.equal(lookup(1), undefined, "without waiting for a storage event");
  location.hash = "#/live";
  window.dispatchEvent(Object.assign(new Event("storage"), { key }));
  assert.deepEqual(titles(), ["Domestic", "Local s", "Overseas", "Local s", "Late arrival"]);
});

test("a replacement playlist under the same transport cannot inherit the prior manifest's settings or draft", async () => {
  const source = { ...addon, manifest: { ...addon.manifest } };
  await open(grouped, shows, source);
  manage();
  click(edit("toggle", 0));
  saveList();
  const before = lineupKeys().map(k => [k, saved.get(k)]);
  manage();
  click(edit("toggle", 1));
  source.manifest.id = "replacement";
  saveList();
  assert.deepEqual(lineupKeys().map(k => [k, saved.get(k)]), before);
  await open(grouped, shows, source);
  assert.deepEqual(titles(), ["Arena", "Café", "Regional News"]);
});

test("a TV Back reported as Escape closes one editor level and restores the filtered page's focus", async () => {
  const list = Array.from({ length: 55 }, (_, i) => station("s" + i, "Station " + i, {
    "group-title": (i % 2 ? "Day " : "Night ") + i, behaviorHints: { hasScheduledVideos: false },
  }));
  await open(list);
  manage();
  const field = find("#live-list-filter");
  field.value = "night";
  field.dispatchEvent(new FakeEvent("input", { bubbles: true }));
  click(action("list-next"));
  click(edit("channels", 48));
  click(edit("toggle", 0));
  key("Escape", { keyCode: 461 });
  assert.ok(find("#live-editor"));
  assert.ok(document.activeElement === find(edit("channels", 48)));
  assert.equal(lineupKeys().length, 0);
  saveList();
  assert.equal(titles().includes("Station 48"), false);
});

test("a changed add-on immediately retires the open editor without applying its draft", async () => {
  await open(grouped);
  manage();
  click(edit("toggle", 0));
  const old = find(action("apply-list"));
  window.dispatchEvent(new Event("vortx:addons-changed"));
  assert.equal(find("#live-editor"), null);
  old.click();
  assert.deepEqual(lineupKeys(), []);
  assert.doesNotMatch(host.textContent, /Arena|Café|Match day/);
});

test("an installed but empty or failed catalogue keeps its hidden reminders private", async () => {
  await open(grouped);
  click(".live-row .live-remind");
  manage();
  click(edit("channels", 0));
  click(edit("toggle", 0));
  saveList();
  now += 39 * minute;
  for (const items of [[], null, grouped]) {
    await open(items);
    poll();
    assert.doesNotMatch(find("#live-banner").textContent, /Arena|Green v Gold/);
  }
  manage();
  click(action("list-reset"));
  saveList();
  assert.match(find("#live-banner").textContent, /Green v Gold.*Arena/s);
});

test("the visible membership supplies the editor, guide, keypad, reminders, search and neighbour labels", async () => {
  const list = [
    station("one", "Hidden alias", { "group-title": "First", logo: "https://art.invalid/hidden", channelNumber: 8 }),
    station("one", "Visible alias", { "group-title": "Second", logo: "https://art.invalid/visible" }),
    station("two", "Next station", { "group-title": "Second", channelNumber: 80 }),
  ];
  await open(list);
  click(".live-row .live-remind");
  click(".live-cell.on-air a");
  assert.match(find("#live-programme").textContent, /Hidden alias/);
  manage();
  click(edit("toggle", 0));
  click(edit("channels", 1));
  assert.match(find("#live-editor").textContent, /Visible alias/);
  assert.doesNotMatch(find("#live-editor").textContent, /Hidden alias/);
  saveList();
  assert.deepEqual(titles(), ["Visible alias", "Next station"]);
  assert.match(find(".live-logo").getAttribute("src"), /visible/);
  assert.doesNotMatch(host.innerHTML, /Hidden alias|art.invalid\/hidden/);
  assert.match(find("#live-programme").textContent, /Visible alias/);
  click(action("close"));
  key("8");
  assert.match(find("#live-number").textContent, /Visible alias/);
  key("Escape");
  search("Hidden alias");
  assert.match(find("#live-results").textContent, /No matches/);
  click(action("clear"));
  const [first, second] = host.querySelectorAll(".live-chan-name").map(n => n.getAttribute("href"));
  location.hash = second;
  assert.match(liveChannelLookup("tv", "two")(-1).label, /^Visible alias/);
  location.hash = "#/live";
  now += 39 * minute;
  poll();
  assert.match(find("#live-banner").textContent, /Green v Gold.*Visible alias/s);
  assert.doesNotMatch(find("#live-banner").textContent, /Hidden alias/);
  click(action("watch"));
  assert.equal(location.hash, first);
  location.hash = "#/live";
  manage();
  click(action("list-reset"));
  saveList();
  assert.equal(titles()[0], "Hidden alias");
  assert.match(find(".live-logo").getAttribute("src"), /hidden/);
});

test("held Enter cannot change visibility after focus moves, and held Escape preserves the underlying search", async () => {
  await open(grouped);
  search("Arena");
  const enter = repeat => {
    const button = document.activeElement;
    const event = key("Enter", { repeat });
    if (!event.defaultPrevented && button.tagName === "BUTTON") button.click();
  };
  find(action("organise")).focus();
  enter(false);
  enter(true);
  assert.equal(find(action("list-new")).getAttribute("aria-pressed"), "false");
  find(edit("up", 1)).focus();
  enter(false);
  enter(true);
  assert.match(find(edit("toggle", 0)).getAttribute("aria-label"), /Hide Local/);
  key("Escape");
  key("Escape", { repeat: true });
  assert.equal(find(".live-grid").hidden, true);
  assert.match(find("#live-results").textContent, /Arena/);
  assert.deepEqual(lineupKeys(), []);
});

test("a hidden sports membership supplies neither the remaining station's tag nor its artwork", async () => {
  const list = [
    station("one", "Sport venue", { "group-title": "Sports", poster: "https://art.invalid/sports", hasScheduledVideos: false }),
    station("one", "General", { "group-title": "Local" }),
  ];
  await open(list);
  click(action("sport"));
  assert.match(find("#live-results").textContent, /Sport venue/);
  manage();
  click(edit("toggle", 0));
  saveList();
  assert.match(find("#live-results").textContent, /No matches/);
  click(action("sport"));
  assert.deepEqual(titles(), ["General"]);
  assert.equal(find(".live-logo"), null);
  assert.equal(reads.length, 1, "a hidden membership's schedule veto remains effective");
});

const alternativeKey = () => [...saved.keys()].find(k => k.includes(".alternatives."));
const stationAction = (op, index) => action("alt-" + op) + '[data-index="' + index + '"]';
const backupProviders = ["east", "west"].map(name => ({
  transportUrl: "https://" + name + ".invalid/private-token-" + name + "/manifest.json",
  manifest: { id: "shared", name: "Station list", resources: ["catalog", "meta", "stream"], catalogs: [{ type: "tv", id: name }] },
}));
async function backupGuide(providers = backupProviders, items = () => [station("same", "Café <img>")]) {
  location.hash = "#/live";
  saved.set("vortx.web.addons.v1", JSON.stringify(providers.map(p => p.transportUrl)));
  globalThis.fetch = async url => {
    const target = new URL(url);
    reads.push(target.pathname);
    return Response.json({ metas: items(target.hostname) });
  };
  renderLive(host, providers);
  await loadLive(providers);
  click(action("view") + '[data-view="channels"]');
  return host.querySelectorAll('[aria-labelledby="live-all"] a').map(a => a.getAttribute("href"));
}
function linkBackup() {
  click(action("alternatives"));
  click(stationAction("edit", 0));
  click(stationAction("toggle", 1));
  click(action("alt-save"));
  assert.match(find("#live-lineup-note").textContent, /Channel backups saved/);
}

test("Live alternatives link only explicit stations, cancel with both remotes and return to the exact primary", async () => {
  const [east, west] = await backupGuide();
  const initialReads = reads.length;
  assert.notEqual(east, west);
  location.hash = east;
  assert.deepEqual(liveChannelLookup("tv", "same").alternatives(), [], "names never link by themselves");
  location.hash = "#/live";
  click(action("alternatives"));
  assert.match(find("#live-editor").textContent, /Source 1.*Source 2/s);
  assert.equal(find("#live-editor img"), null);
  click(stationAction("edit", 0));
  const toggle = stationAction("toggle", 1);
  click(toggle);
  assert.equal(find(toggle).getAttribute("aria-pressed"), "true");
  assert.equal(document.activeElement === find(toggle), true);
  key("Unidentified", { keyCode: 461 });
  assert.equal(document.activeElement === find(stationAction("edit", 0)), true);
  key("Unidentified", { keyCode: 10009 });
  assert.equal(document.activeElement === find(action("alternatives")), true);
  assert.equal(alternativeKey(), undefined);
  linkBackup();
  const k = alternativeKey();
  assert.ok(k);
  assert.doesNotMatch(k + saved.get(k), /private|token|east|west|one|same|shared|Café|Station list|https/i);
  assert.equal(reads.length, initialReads, "editing and viewing alternatives cannot warm a provider");
  location.hash = east;
  const primary = liveChannelLookup("tv", "same");
  const [linked] = primary.alternatives();
  assert.equal(linked.primary, false);
  assert.match(linked.detail, /Source 2.*Programme unavailable/);
  assert.equal(linked.open(), true);
  assert.equal(location.hash, west);
  const backup = liveChannelLookup("tv", "same");
  assert.equal(backup.allowsSharedSources, false);
  assert.equal(backup.alternatives()[0].primary, true);
  assert.equal(backup.alternatives()[0].open(), true);
  assert.equal(location.hash, east);
  assert.equal(linked.open(), false, "the original activation cannot be reused after a round trip");
  assert.equal(reads.length, initialReads);
  location.hash = "#/live";
  linkBackup();
  assert.equal(alternativeKey(), undefined, "unlink removes the final pair");
});

test("Live alternatives respect visible groups and exact playlist reconnect, including unavailable or ambiguous sources", async () => {
  await backupGuide();
  linkBackup();
  const [east, west] = backupProviders;
  const changed = { ...west, manifest: { ...west.manifest, id: "replaced" } };
  const options = async (...args) => {
    const [primary] = await backupGuide(...args);
    location.hash = primary;
    return liveChannelLookup("tv", "same").alternatives();
  };
  for (const list of [[east], [east, changed], [east, { ...west, transportUrl: west.transportUrl + "?new" }],
    [east, west, { ...west }], [east, { ...west, manifest: { ...west.manifest, resources: ["catalog", "meta"] } }]]) {
    assert.deepEqual(await options(list), [], "an absent, replaced, duplicated or disabled provider has no authority");
  }
  assert.deepEqual(await options(backupProviders, host => [station("same", "News"),
    ...(host.startsWith("west") ? [station("same", "Conflicting title")] : [])]), []);
  assert.equal((await options()).length, 1, "the exact installation reconnects");
  location.hash = "#/live";
  manage();
  click(edit("source", 1));
  click(edit("toggle", 0));
  saveList();
  assert.deepEqual(await options(), [], "a hidden group cannot supply a station");
  location.hash = "#/live";
  manage();
  click(edit("source", 1));
  click(action("list-reset"));
  saveList();
  const [target] = await options();
  assert.ok(target);
  const before = location.hash;
  saved.set("vortx.web.addons.v1", JSON.stringify([east.transportUrl]));
  assert.equal(target.open(), false, "recheck before dispatch, even before the storage event");
  assert.equal(location.hash, before);
  saved.set(selected, "two");
  assert.deepEqual(await options(), []);
  saved.set(selected, "one");
  const [old] = await options();
  const retired = location.hash;
  saved.set(selected, "two");
  assert.equal(old.open(), false);
  assert.equal(location.hash, retired);
});

test("Live alternatives keep local search and edits bounded, preserve settings on cancel, quota and another tab", async t => {
  const entries = Array.from({ length: 10000 }, (_, i) => station("s" + i, "Café " + i));
  entries.push(station("event", "Festival", { type: "event" }), station("  ", "Blank"),
    station("https://invalid.example/?token=secret", "An address is not a station ID"), station("hidden", ""));
  await backupGuide([backupProviders[0]], () => entries);
  const start = performance.now();
  click(action("alternatives"));
  assert.equal(host.querySelectorAll(action("alt-edit")).length, 24);
  assert.match(find("#live-editor").textContent, /of 10000/);
  click(action("alt-next"));
  assert.equal(document.activeElement === find(stationAction("edit", 24)), true);
  click(stationAction("edit", 24));
  const field = find("#live-list-filter");
  field.focus();
  field.value = "cafe 9999";
  field.dispatchEvent(new FakeEvent("input", { bubbles: true }));
  assert.equal(document.activeElement === field, true);
  assert.equal(host.querySelectorAll(action("alt-toggle")).length, 1);
  const old = find(stationAction("toggle", 9999));
  click(old);
  old.click();
  assert.equal(find(stationAction("toggle", 9999)).getAttribute("aria-pressed"), "true");
  t.diagnostic("10k stations, local alternatives index + navigation + search + draft in " +
    (performance.now() - start).toFixed(1) + " ms");
  quota = true;
  click(action("alt-save"));
  assert.match(find("#live-list-note").textContent, /could not save/i);
  assert.equal(alternativeKey(), undefined);
  quota = false;
  click(action("alt-save"));
  const key = alternativeKey(), content = saved.get(key);
  assert.ok(key && content.length < 400);
  click(action("alternatives"));
  click(stationAction("edit", 0));
  click(stationAction("toggle", 1));
  saved.delete(key);
  click(action("alt-save"));
  assert.equal(saved.has(key), false, "do not resurrect another tab's removal");
  assert.equal(reads.length, 1, "local paging and search only");
});

test("Live alternatives recheck restrictions, dormant links and stale dispatch before any request", async () => {
  const items = host => [station(host.startsWith("east") ? "main" : "backup", "News")];
  const [address] = await backupGuide(backupProviders, items);
  linkBackup();
  const key = alternativeKey(), value = saved.get(key);
  const [primary] = await backupGuide([backupProviders[0]], items);
  location.hash = primary;
  assert.equal(liveChannelLookup("tv", "main").allowsSharedSources, false, "a dormant link cannot turn into a shared-source request");
  await backupGuide(backupProviders, items);
  location.hash = address;
  const options = liveChannelLookup("tv", "main").alternatives();
  assert.equal(options.length, 1);
  assert.equal(options[0].open(), true);
  saved.delete(key);
  assert.equal(liveChannelLookup("tv", "backup"), undefined, "unlinking during route transfer withdraws the grant");
  saved.set(key, value);
  await backupGuide(backupProviders, items);
  location.hash = address;
  const selected = liveChannelLookup("tv", "main").alternatives()[0];
  saved.set(roster, JSON.stringify([{ ...viewers[0], kids: true }, viewers[1]]));
  assert.equal(selected.open(), false);
  assert.equal(location.hash, address);
  assert.equal(saved.get(key), value);
  location.hash = "#/live";
  renderLive(host, backupProviders);
  assert.equal(find(action("alternatives")), null);
});

const agendaAction = op => action("agenda-" + op);
const agendaSource = { ...addon, manifest: { ...addon.manifest, resources: ["catalog", "meta", "stream"] } };
const agendaRows = [
  station("one", "Arena", { genres: ["Sports"] }), station("two", "Court", { genres: ["Sports"] }),
  station("three", "Stadium", { genres: ["Sports"] }), station("other", "Local"),
];
const agendaNoon = new Date(2027, 0, 15, 12).getTime();
const fixture = (id, name, m, fields) => programme(id, name, (agendaNoon - base) / minute + m, fields);
const agendaShows = {
  one: [fixture("earlier", "Lions v Owls", -30), fixture("final", "Blue 3–0 Red", -5,
    { teams: ["Blue", "Red"], league: "Spring Cup", overview: "Blue won 3-0" }), fixture("tail", "News", 35)],
  two: [fixture("other-final", "Blue 3–0 Red", -5,
    { homeTeam: "Blue", awayTeam: "Red", competition: "Spring Cup" }), fixture("next", "News", 40)],
  three: [fixture("other", "Blue v Red", -4, { league: "Winter Cup" }), fixture("end", "News", 40)],
};
function openAgendaGuide() {
  now = agendaNoon;
  return open(agendaRows, agendaShows, agendaSource);
}
const agendaKey = () => [...saved.keys()].find(k => k.includes(".agenda."));
const agendaCards = () => host.querySelectorAll(agendaAction("event"));
function agendaSearch(id, name) {
  const input = find("#agenda-" + id);
  input.focus();
  input.value = name;
  input.dispatchEvent(new FakeEvent("input", { bubbles: true }));
  assert.ok(input.isConnected && document.activeElement === input);
}

test("sports agenda keeps scores out of text and accessibility, groups exact broadcasts and restores the sport search", async () => {
  await openAgendaGuide();
  assert.doesNotMatch(host.innerHTML, /3–0|3-0|Blue won/);
  click(action("sport"));
  assert.doesNotMatch(host.innerHTML, /3–0|3-0|Blue won/);
  const before = reads.length;
  click("#live-body " + action("agenda"));
  assert.equal(agendaCards().length, 3);
  assert.match(agendaCards()[1].textContent, /2 channels/);
  assert.doesNotMatch(host.innerHTML, /3–0|3-0|Blue won|private-fixture/);
  click(agendaCards()[1]);
  assert.equal(host.querySelectorAll(agendaAction("open")).length, 2);
  assert.doesNotMatch(host.innerHTML, /3–0|3-0|Blue won|private-fixture/);
  key("Unidentified", { keyCode: 10009 });
  assert.ok(document.activeElement === agendaCards()[1]);
  key("Unidentified", { keyCode: 461 });
  assert.ok(document.activeElement === find("#live-body " + action("agenda")));
  assert.equal(find(action("sport")).getAttribute("aria-pressed"), "true");
  assert.equal(reads.length, before);
});

test("sports agenda filters, follows, pins and unfollows locally without leaking across profiles or overwriting concurrent edits", async () => {
  await openAgendaGuide();
  click(action("agenda"));
  agendaSearch("team", "blue");
  assert.equal(agendaCards().length, 2);
  agendaSearch("league", "spring");
  assert.equal(agendaCards().length, 1);
  click(agendaCards()[0]);
  quota = true;
  click(agendaAction("follow"));
  assert.match(find("#agenda-note").textContent, /could not save/i);
  assert.equal(agendaKey(), undefined);
  quota = false;
  click(agendaAction("follow"));
  const k = agendaKey();
  assert.ok(k);
  assert.doesNotMatch(k + saved.get(k), /Blue|Red|Spring|one|http|private|final|3–0/);
  assert.match(find(agendaAction("follow")).textContent, /Unfollow Blue/);
  key("Escape");
  click(agendaAction("reset"));
  assert.match(agendaCards()[0].textContent, /Pinned/);
  click(agendaAction("following"));
  assert.equal(agendaCards().length, 2);
  await openAgendaGuide();
  click(action("agenda"));
  assert.match(agendaCards()[0].textContent, /Pinned/);
  click(agendaCards()[0]);
  const undo = find(agendaAction("follow"));
  saved.delete(k);
  click(undo);
  assert.equal(agendaKey(), undefined);
  assert.match(find("#agenda-note").textContent, /changed/i);
  click(agendaAction("follow"));
  click(agendaAction("follow"));
  assert.equal(agendaKey(), undefined);
  click(host.querySelectorAll(agendaAction("follow")).at(-1));
  key("Escape");
  click(agendaAction("following"));
  assert.equal(agendaCards().length, 1, "a league follow is distinct from a team follow");
  saved.set(selected, "two");
  window.dispatchEvent(new Event("vortx:profile-changed"));
  assert.doesNotMatch(host.textContent, /Pinned|Spring Cup|Unfollow/);
  await openAgendaGuide();
  click(action("agenda"));
  assert.doesNotMatch(host.textContent, /Pinned|Unfollow/);
});

test("sports agenda saves a manual channel, clears it and opens only an explicit verified choice with normal backups", async () => {
  await openAgendaGuide();
  linkBackup();
  const readsBefore = reads.length;
  click(action("agenda"));
  click(agendaCards()[1]);
  click(agendaAction("correct"));
  agendaSearch("channel", "Local");
  assert.equal(host.querySelectorAll(agendaAction("choose")).length, 1);
  click(agendaAction("choose"));
  assert.match(find(agendaAction("open")).textContent, /Local/);
  assert.doesNotMatch(saved.get(agendaKey()), /Local|other|station|Arena|private/);
  assert.equal(location.hash, "#/live");
  assert.equal(reads.length, readsBefore);
  key("Escape");
  click(agendaCards()[1]);
  click(agendaAction("remove"));
  assert.equal(agendaKey(), undefined);
  assert.equal(location.hash, "#/live");
  click(agendaAction("open"));
  assert.match(location.hash, /^#\/detail\/tv\/one\?station=station\.[0-9a-f]{64}$/);
  assert.equal(liveChannelLookup("tv", "one").alternatives().length, 1);
  assert.equal(reads.length, readsBefore);
});

test("sports agenda excludes hidden stations and stale or withdrawn programme grants", async () => {
  await openAgendaGuide();
  manage();
  click(edit("channels", 0));
  click(edit("toggle", 1));
  saveList();
  click(action("agenda"));
  assert.doesNotMatch(host.innerHTML, /Court/);
  click(agendaCards()[1]);
  click(agendaAction("correct"));
  assert.doesNotMatch(host.innerHTML, /Court/);
  assert.equal(controllerNavigate("back"), true);
  const route = find(agendaAction("open"));
  now += 16 * minute;
  click(route);
  assert.equal(location.hash, "#/live");
  assert.equal(find(agendaAction("open")), null);
  assert.match(host.textContent, /check the TV guide/i);
  const stale = find(agendaAction("follow"));
  saved.set(roster, JSON.stringify([{ ...viewers[0], kids: true }, viewers[1]]));
  click(stale);
  assert.equal(agendaKey(), undefined);
  assert.doesNotMatch(host.textContent, /Spring Cup|Court/);
});

test("sports agenda respects local midnight, explicit dates, unknown ends, missing schedules and delayed reads", async () => {
  const late = Promise.withResolvers();
  const midnight = new Date(base);
  midnight.setHours(24, 0, 0, 0);
  now = +midnight - 2 * minute;
  const at = (id, name, m) => programme(id, name, (+midnight - base) / minute + m);
  await open(agendaRows.slice(0, 2), id => id === "two" ? late.promise :
    [at("cross", "Night v Owl", -5), at("next", "Day v Dawn", 10)], agendaSource);
  click(action("agenda"));
  const count = reads.length;
  assert.equal(agendaCards().length, 1);
  const firstDay = find("#agenda-date").textContent;
  now += 2 * minute;
  poll();
  assert.notEqual(find("#agenda-date").textContent, firstDay);
  assert.equal(agendaCards().length, 2);
  click(agendaAction("prev-day"));
  assert.equal(find("#agenda-date").textContent, firstDay);
  click(agendaAction("today"));
  agendaSearch("team", "Dawn");
  const input = document.activeElement;
  late.resolve([at("second", "Dawn vs Moon", 20)]);
  await tick();
  assert.equal(agendaCards().length, 2);
  assert.ok(document.activeElement === input && input.isConnected);
  click(agendaCards()[0]);
  assert.equal(find(agendaAction("open")), null);
  key("Escape");
  click(agendaAction("next-day"));
  assert.match(host.textContent, /No events/i);
  assert.equal(reads.length, count);
  await open([agendaRows[3]], {}, agendaSource);
  click(action("agenda"));
  assert.match(host.textContent, /No events/i);
  assert.match(host.textContent, /TV guide/);
});

test("sports agenda pages competing broadcasts, protects station names and exposes no stale live status", async () => {
  const many = Array.from({ length: 51 }, (_, i) => station("arena" + i, i ? "Arena " + i : "Blue 2–1 Red", { genres: ["Sports"] }));
  await open(many, id => [programme(id, "Blue v Red", -1), programme("news", "News", 50)], agendaSource);
  click(action("sport"));
  assert.doesNotMatch(host.innerHTML, /Blue 2–1 Red/);
  click(action("agenda"));
  assert.equal(agendaCards().length, 1);
  assert.match(agendaCards()[0].textContent, /51 channels/);
  click(agendaCards()[0]);
  const choices = () => host.querySelectorAll(agendaAction("open"));
  assert.equal(choices().length, 20);
  click(agendaAction("next"));
  assert.ok(document.activeElement === choices()[0]);
  assert.match(choices()[0].textContent, /Arena 20/);
  click(agendaAction("next"));
  assert.equal(choices().length, 11);
  key("Escape");
  now += 16 * minute;
  poll();
  assert.doesNotMatch(agendaCards()[0].textContent, /On now/i);
  assert.match(agendaCards()[0].textContent, /check the TV guide/i);
});

test("sports agenda scopes a correction to the displayed airing even if its title is hidden", async () => {
  const list = id => key => key === "one" ? [programme(id, "Match result 2–1", -1), programme("news", "News", 30)] : [];
  const rows = [agendaRows[0], agendaRows[3]];
  await open(rows, list("first"), agendaSource);
  click(action("agenda"));
  click(agendaCards()[0]);
  click(agendaAction("correct"));
  click(host.querySelectorAll(agendaAction("choose"))[1]);
  assert.match(find(agendaAction("open")).textContent, /Local/);
  const key = agendaKey(), original = saved.get(key);
  await open(rows, list("changed"), agendaSource);
  click(action("agenda"));
  click(agendaCards()[0]);
  assert.doesNotMatch(host.textContent, /Your choice|Local|Match result/);
  await open(rows, list("first"), agendaSource);
  click(action("agenda"));
  click(agendaCards()[0]);
  assert.match(find(agendaAction("open")).textContent, /Local/);
  click(agendaAction("open"));
  assert.match(location.hash, /^#\/detail\/tv\/other\?station=station\.[0-9a-f]{64}$/);
  assert.equal(saved.get(key), original);
  assert.ok(liveChannelLookup("tv", "other").accepts(new URLSearchParams(location.hash.split("?")[1]).get("station"), agendaSource.transportUrl));
});

test("sports agenda never opens a withdrawn channel, including a late schedule opt-out while the picker is open", async () => {
  const late = Promise.withResolvers();
  const disabled = station("off", "Explicit opt-out", { behaviorHints: { hasScheduledVideos: false } });
  await open([agendaRows[0], agendaRows[3], disabled], id => id === "other" ? late.promise :
    [programme("first", "Falcons v Owls", -1), programme("next", "News", 20)], agendaSource);
  click(action("agenda"));
  click(agendaCards()[0]);
  click(agendaAction("correct"));
  assert.doesNotMatch(host.textContent, /Explicit opt-out/);
  click(host.querySelectorAll(agendaAction("choose"))[1]);
  assert.match(find(agendaAction("open")).textContent, /Local/);
  const old = find(agendaAction("open"));
  late.resolve({ behaviorHints: { hasScheduledVideos: false }, videos: [] });
  await tick();
  old.click();
  assert.equal(location.hash, "#/live");
  assert.match(host.textContent, /Saved channel unavailable/);
  assert.doesNotMatch(host.textContent, /Local/);
  click(agendaAction("correct"));
  assert.doesNotMatch(host.textContent, /Explicit opt-out|Local/);
  key("Escape");
  click(agendaAction("remove"));
  assert.equal(agendaKey(), undefined);
});

test("sports agenda checks a saved broadcaster's own end time at render and at activation", async () => {
  const schedules = id => [programme("kickoff", "Green v Gold", -1), programme("news", "News", id === "one" ? 5 : 30)];
  await open(agendaRows.slice(0, 2), schedules, agendaSource);
  click(action("agenda"));
  click(agendaCards()[0]);
  click(agendaAction("correct"));
  click(agendaAction("choose"));
  const early = find(agendaAction("open"));
  assert.match(early.textContent, /Arena/);
  now += 6 * minute;
  click(early);
  assert.equal(location.hash, "#/live");
  const active = host.querySelectorAll(agendaAction("open"));
  assert.equal(active.length, 1);
  assert.match(active[0].textContent, /Court/);
  assert.match(host.textContent, /Ended/);
});

test("sports agenda withdraws saved choices and editing as soon as the viewer becomes restricted", async () => {
  await openAgendaGuide();
  click(action("agenda"));
  click(agendaCards()[1]);
  click(agendaAction("follow"));
  click(agendaAction("correct"));
  click(agendaAction("choose"));
  assert.match(host.textContent, /Your choice/);
  const stale = find(agendaAction("follow")), slot = agendaKey(), snapshot = saved.get(slot);
  saved.set(roster, JSON.stringify([{ ...viewers[0], maturityCeiling: 12 }, viewers[1]]));
  window.dispatchEvent(Object.assign(new Event("storage"), { key: roster }));
  stale.click();
  assert.equal(saved.get(slot), snapshot);
  assert.doesNotMatch(host.textContent, /Pinned|Your choice|Unfollow/);
  await openAgendaGuide();
  click(action("agenda"));
  assert.ok(!agendaCards().some(row => row.textContent.includes("Pinned")));
  click(agendaCards()[1]);
  assert.ok(find(agendaAction("follow")).disabled);
  assert.ok(!find(agendaAction("correct")));
  assert.doesNotMatch(host.textContent, /Your choice|Unfollow/);
});

function fieldValue(id, text) {
  const field = find("#" + id);
  assert.ok(field, id);
  field.focus();
  field.value = text;
  field.dispatchEvent(new FakeEvent("input", { bubbles: true }));
}
test("station editor previews a prefix, renames a group, checks numbers, undoes batches and restores provider defaults", async () => {
  const list = grouped.map(row => ({ ...row, name: "GB • " + row.name }));
  await open(list);
  const route = find(".live-chan-name").getAttribute("href");
  manage();
  click(action("list-prefix"));
  fieldValue("live-list-name", "gb •");
  click(action("list-preview"));
  assert.match(find("#live-list-note").textContent, /GB • Arena.*Arena/s);
  click(action("list-accept"));
  click(edit("edit", 0));
  fieldValue("live-list-name", "Stadiums");
  click(action("list-accept"));
  click(edit("channels", 0));
  click(edit("select", 0));
  click(edit("select", 1));
  click(action("list-hide-selected"));
  assert.match(find(edit("toggle", 0)).textContent, /Show/);
  click(action("list-undo"));
  assert.match(find(edit("toggle", 1)).textContent, /Hide/);
  click(edit("edit", 0));
  fieldValue("live-list-name", "London <Cup>");
  fieldValue("live-list-number", "7");
  click(action("list-accept"));
  assert.match(find("#live-list-note").textContent, /already|used/i);
  fieldValue("live-list-number", "97");
  click(action("list-accept"));
  saveList();
  assert.deepEqual(titles(), ["London <Cup>", "Café", "Regional News"]);
  assert.equal(find(".live-chan-name").getAttribute("href"), route);
  assert.equal(find(".live-num").textContent, "97");
  search("London");
  assert.match(find("#live-results").textContent, /London <Cup>/);
  click(action("clear"));
  find(".live-chan-name").focus();
  key("9"); key("7");
  assert.equal(location.hash, route);
  liveChannelLookup("tv", "one").confirmPlayback();
  location.hash = "#/live";
  click(action("view") + '[data-view="channels"]');
  assert.match(find('[aria-labelledby="live-recents"]').textContent, /London <Cup>/);
  click(action("groups"));
  assert.match(find("#live-editor").textContent, /Stadiums/);
  key("Unidentified", { keyCode: 10009 });
  assert.equal(document.activeElement, find(action("groups")));
  manage();
  click(action("list-reset"));
  saveList();
  click(action("view") + '[data-view="guide"]');
  assert.deepEqual(titles(), ["GB • Arena", "GB • Café", "GB • Regional News"]);
  assert.equal(find(".live-num").textContent, "8");
});

test("group selection, hand-picked membership, favourite order and Home opt-in work from the packaged remote", async () => {
  (await import("./liveGuide.ts")).purgeAllLiveMemory();
  await open(grouped);
  click(host.querySelectorAll(".live-fav-mini")[0]);
  click(host.querySelectorAll(".live-fav-mini")[1]);
  manage();
  click(action("list-create"));
  fieldValue("live-list-name", "My channels");
  click(edit("pick", 2));
  click(edit("pick", 0));
  click(action("list-accept"));
  click(edit("follow", 0));
  fieldValue("live-list-name", "Live matches");
  click(action("list-accept"));
  saveList();
  click(action("groups"));
  click(action("group-favourites"));
  click(action("group-down"));
  click(action("group-save"));
  click(action("group-pin"));
  assert.equal(find(action("group-pin")).getAttribute("aria-pressed"), "true");
  find(action("group-choose")).focus();
  key("Enter");
  assert.deepEqual(titles(), ["Regional News", "Arena"]);
  await open(grouped);
  assert.deepEqual(titles(), ["Regional News", "Arena"], "reopen the last eligible group");
  click(action("groups"));
  click(action("group-all"));
  click(action("favs-only"));
  assert.deepEqual(titles(), ["Café", "Arena"]);
  location.hash = find(".live-chan-name").getAttribute("href");
  assert.match(liveChannelLookup("tv", "two")(1)?.label ?? "", /Arena/, "neighbours follow the ordered favourite guide");
  location.hash = "#/live";
  click(action("favs-only"));
  click(action("view") + '[data-view="channels"]');
  assert.deepEqual(host.querySelectorAll('[aria-labelledby="live-favourites"] .poster-name').map(n => n.textContent), ["Café", "Arena"]);
  manage();
  click(edit("channels", 0));
  click(edit("toggle", 0));
  saveList();
  click(action("groups"));
  click(action("group-choose"));
  assert.doesNotMatch(host.textContent, /Arena/);
});

test("corrupt private edits preserve valid hidden rows in the mounted Live guide, keypad and search", async () => {
  await open(grouped);
  manage();
  click(edit("channels", 0));
  click(edit("toggle", 0));
  click(edit("edit", 1));
  fieldValue("live-list-name", "Early");
  fieldValue("live-list-number", "21");
  click(action("list-accept"));
  saveList();
  const [keyName] = lineupKeys(), raw = JSON.parse(saved.get(keyName));
  raw.edits.numbers[0][1] = 10000;
  saved.set(keyName, JSON.stringify(raw));
  await open(grouped);
  assert.deepEqual(titles(), ["Café", "Regional News"]);
  assert.equal(find(action("organise")), null);
  find(".live-chan-name").focus();
  key("8");
  assert.equal(location.hash, "#/live");
  search("Arena");
  assert.match(find("#live-results").textContent, /No matches/);
});

test("remembered groups fall back to eligible channels if a follow is hidden or a hand-picked group is removed", async () => {
  await open(grouped);
  manage();
  click(edit("follow", 0));
  fieldValue("live-list-name", "Matches today");
  click(action("list-accept"));
  saveList();
  click(action("groups"));
  click(action("group-choose"));
  assert.deepEqual(titles(), ["Arena", "Café"]);
  manage();
  click(edit("toggle", 0));
  saveList();
  await open(grouped);
  assert.deepEqual(titles(), ["Duplicate", "Regional News"]);
  assert.match(find(action("groups")).textContent, /All channels/);
  manage();
  click(action("list-create"));
  fieldValue("live-list-name", "Weekly");
  click(edit("pick", 0));
  click(action("list-accept"));
  saveList();
  click(action("groups"));
  click(action("group-choose"));
  assert.deepEqual(titles(), ["Duplicate"]);
  manage();
  click(edit("remove", 1));
  saveList();
  await open(grouped);
  assert.deepEqual(titles(), ["Duplicate", "Regional News"]);
  assert.match(find(action("groups")).textContent, /All channels/);
});

test("a Home press resolves only a fresh visible station under the original source, including a change while loading", async t => {
  const { setMaxListeners } = await import("node:events");
  setMaxListeners(24, window);
  window.matchMedia = () => ({ matches: true });
  const board = await import("../views/board.ts");
  t.after(() => { board.disposeFeatured(); setMaxListeners(10, window); });
  const provider = { ...addon, manifest: { ...addon.manifest, resources: ["catalog", "meta", "stream"] } };
  await open(grouped, shows, provider);
  click(action("groups"));
  click(action("group-pin"));
  click(action("group-back"));
  const openCard = async () => {
    location.hash = "#/";
    await board.loadBoard([provider], board.renderBoardShell(host, [provider]));
    const card = find('#home-stations .poster[data-station="0"]');
    assert.ok(card);
    click(card);
    assert.equal(location.hash, "#/live");
    board.disposeFeatured();
    renderLive(host, [provider]);
    await loadLive([provider]);
  };
  await openCard();
  assert.match(location.hash, /^#\/detail\/tv\/one\?station=station\.[a-f0-9]{64}$/);
  assert.ok(liveChannelLookup("tv", "one"));
  const old = globalThis.fetch;
  let sent = 0;
  globalThis.fetch = async url => {
    if (String(url).includes("/catalog/") && ++sent === 2) return Response.json({ metas: grouped.slice(1) });
    return old(url);
  };
  await openCard();
  assert.equal(location.hash, "#/live", "a removed channel cannot turn into the next card");
  assert.match(find("#live-lineup-note").textContent, /unavailable/);
});

test("editing favourite order with a hidden station preserves its previous slot, then resetting uses order added", async () => {
  (await import("./liveGuide.ts")).purgeAllLiveMemory();
  await open(grouped);
  for (let i = 0; i < 3; i++) click(host.querySelectorAll(".live-fav-mini")[i]);
  const arrange = () => { click(action("groups")); click(action("group-favourites")); };
  const move = index => click(action("group-down") + '[data-index="' + index + '"]');
  const save = () => { click(action("group-save")); click(action("group-back")); };
  arrange();
  move(0);
  save();
  const toggle = () => { manage(); click(edit("channels", 0)); click(edit("toggle", 0)); saveList(); };
  toggle();
  arrange();
  move(0);
  save();
  toggle();
  click(action("favs-only"));
  assert.deepEqual(titles(), ["Regional News", "Arena", "Café"]);
  arrange();
  click(action("group-reset"));
  click(action("group-favourites"));
  assert.match(find("#live-list-rows").textContent, /Arena.*Café.*Regional News/s);
  click(action("group-back"));
  click(action("group-back"));
  assert.deepEqual(titles(), ["Arena", "Café", "Regional News"]);
  click(action("favs-only"));
});

test("switching groups respects an active sports filter and local query, including empty results", async () => {
  await open(grouped);
  click(action("sport"));
  search("Arena");
  click(action("groups"));
  click(action("group-choose") + '[data-index="1"]');
  assert.equal(find(action("sport")).getAttribute("aria-pressed"), "true");
  assert.equal(find("#live-filter").getAttribute("value"), "Arena");
  assert.match(find("#live-results").textContent, /No matches/);
});

test("legacy remote digit codes reach a local number from Channels and Guide without escaping text input", async () => {
  await open(grouped);
  manage();
  click(edit("channels", 0));
  click(edit("edit", 0));
  fieldValue("live-list-number", "694");
  click(action("list-accept"));
  saveList();
  const route = find(".live-chan-name").getAttribute("href");
  find("#live-filter").focus();
  key("Unidentified", { keyCode: 54 });
  assert.equal(find("#live-number").hidden, true);
  for (const view of ["channels", "guide"]) {
    click(action("view") + '[data-view="' + view + '"]');
    key("Unidentified", { keyCode: 54 });
    key("Unidentified", { keyCode: 54, repeat: true });
    key("Unidentified", { keyCode: 105 });
    key("Unidentified", { keyCode: 52 });
    assert.equal(location.hash, route);
    location.hash = "#/live";
  }
});

test("guide labels and episode details decode safely without exposing encoded sports results or changing searches", async () => {
  await open([station("one", "Film &amp;amp; Drama"), station("two", "Sport", { genres: ["Sports"] })], {
    one: [programme("a", "Caf&eacute; &amp; News", -5, { overview: "One&lt;br&gt;Two &lt;img&gt;" }),
      programme("b", "Tomorrow", 35)],
    two: [programme("a", "Blue w&#111;n", -5), programme("b", "Later", 40)],
  });
  const link = find(".live-chan-name");
  assert.equal(link.textContent, "Film & Drama");
  assert.match(link.getAttribute("aria-label"), /Film & Drama/);
  const slot = find(".live-cell.on-air a");
  assert.match(slot.textContent, /Café & News/);
  assert.match(host.textContent, /Event details hidden/);
  assert.doesNotMatch(host.textContent, /Blue won|Blue w&#111;n/);
  click(slot);
  assert.match(find("#live-programme").textContent, /One\nTwo <img>/);
  assert.equal(find("#live-programme img"), null);
  key("Unidentified", { keyCode: 10009 });
  assert.ok(document.activeElement === slot);
  const before = reads.length;
  for (const term of ["Caf&eacute;", "Café"]) {
    search(term);
    assert.match(find("#live-results").textContent, /Café & News/);
  }
  assert.equal(reads.length, before);
});
