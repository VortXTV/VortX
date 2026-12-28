import test, { beforeEach, afterEach } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { Storage, session, seedOwned, storageEvent } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, keydown, FakeEvent } from "./fixtures/fakeDom.mjs";

// Run Detail with the actual profile, keyboard and TV layers. The only inventory is this in-memory reply.
const mocks = {
  "../lib/addon": `export const fetchMeta=async(list,type,id,request)=>{
      request.received(list[0],false);return globalThis.reply;
    },fetchStreams=async(a,t,id)=>{globalThis.lookups.push(id);return []},fetchSimilar=async()=>[],fetchSubtitles=async()=>[];`,
  "../lib/player": `export const isPlayerOpen=()=>globalThis.playerOpen,close=()=>{},setSkipSegments=()=>{},currentPlayToken=()=>1,
    play=()=>{throw Error("unexpected play")};`,
  "../lib/nativePlayer": 'export const playNative=()=>{throw Error("unexpected play")},releaseNative=()=>{};',
  "../lib/trailer": 'export const resolveBackendTrailer=async()=>null,userTrailerLang=()=>"en";',
  "./board": 'export const posterCard=()=>"";',
};
registerHooks({ resolve(specifier, context, next) {
  if (context.parentURL?.endsWith("/views/detail.ts") && mocks[specifier]) {
    return { url: "data:text/javascript," + encodeURIComponent(mocks[specifier]), shortCircuit: true };
  }
  return next(specifier, context);
} });

const local = globalThis.localStorage = new Storage();
globalThis.sessionStorage = new Storage();
globalThis.HTMLElement = class extends EventTarget {};
globalThis.document = createFakeDom({ Base: HTMLElement }).document;
document.documentElement.style = { setProperty() {}, removeProperty() {} };
globalThis.window = Object.assign(new EventTarget(), { webOS: {} });
globalThis.location = { hash: "#/detail/series/tt9", search: "", href: "https://example.invalid/", origin: "https://example.invalid" };
globalThis.requestAnimationFrame = () => 0;
globalThis.MutationObserver = class { observe() {} };
globalThis.matchMedia = () => ({ matches: false });
globalThis.fetch = () => assert.fail("no network");
const active = "vortx.web.activeProfile.v1", people = "vortx.web.profiles.v1";
const roster = [{ id: "one", name: "First" }, { id: "two", name: "Second" }, { id: "kid", name: "Child", kids: true }];
local.setItem(people, JSON.stringify(roster));
const host = document.createElement("div");
host.id = "detail-host";
host.className = "active";
document.body.appendChild(host);
const { openDetail, closeDetail, handleDetailClick } = await import("../views/detail.ts");
const store = await import("./store.ts");
const profiles = await import("./profiles.ts");
const { initTvPlatform } = await import("./tvnav.ts");
const nextTick = () => new Promise(resolve => setImmediate(resolve));
const rows = (count, season = 1, prefix = "tt9:" + season + ":") => Array.from({ length: count }, (_, i) =>
  ({ id: prefix + (i + 1), season, episode: i + 1, released: "2020-01-01", title: "Secret plot", overview: "Major spoiler" }));
const fixture = () => ({ type: "series", id: "tt9", name: "Show", videos: rows(4),
  episodeOrders: [{ seriesId: "tt9", order: "dvd", videos: rows(4, 3, "disc-") }] });
const addon = () => ({ transportUrl: "https://example.invalid/very-private/manifest.json",
  manifest: { id: "metadata", name: "Test listings", resources: ["meta"] } });
const find = selector => host.querySelector(selector);
const control = name => find('[data-numbering="' + name + '"]');
const panel = () => find(".numbering-review");
const click = name => {
  const button = control(name);
  assert.ok(button, "Missing " + name);
  assert.equal(button.hasAttribute("disabled"), false, "Disabled " + name);
  button.focus();
  button.click();
};
const saved = () => [...local.values.entries()].filter(([key]) => key.startsWith("vortx.web.episode-links."));
let epoch, pushes;
async function show(meta = fixture(), list = [addon()]) {
  globalThis.reply = meta;
  local.setItem("vortx.web.addons.v1", JSON.stringify(list.map(a => a.transportUrl)));
  await openDetail(host, list, "series", "tt9", null);
  await nextTick();
}
function link(left = [0], right = [1]) {
  for (const n of left) click("provider-" + n);
  for (const n of right) click("other-" + n);
  click("save");
}
beforeEach(() => {
  epoch = pushes = 0;
  globalThis.lookups = [];
  globalThis.playerOpen = false;
  location.hash = "#/detail/series/tt9";
  store.registerCwSyncPusher(() => pushes++, () => { const before = epoch; return () => before === epoch; });
  local.setItem(active, "one");
  local.setItem(people, JSON.stringify(roster));
});
afterEach(() => {
  local.fault = undefined;
  closeDetail();
  for (const [key] of saved()) local.removeItem(key);
  delete globalThis.__TAURI__;
  document.activeElement = document.body;
});

for (const desktop of [false, true]) test("manual links preserve the provider cards and only locate the user's exact earlier or later choice " +
    (desktop ? "in desktop" : "in a browser"), async () => {
  if (desktop) globalThis.__TAURI__ = { core: { invoke: () => assert.fail("no native calls") } };
  await show();
  const originals = () => Array.from(host.querySelectorAll(".episode"), b => b.dataset.videoId);
  const before = originals();
  const records = [...local.values];
  click("toggle");
  assert.match(panel().textContent, /Test listings/);
  assert.match(panel().textContent, /DVD/);
  assert.doesNotMatch(panel().innerHTML, /Secret plot|Major spoiler|very-private|disc-/);
  assert.ok(control("save").hasAttribute("disabled"));
  assert.deepEqual([...local.values], records);
  link([2], [1]);
  click("clear");
  link([0], [2]);
  assert.deepEqual(originals(), before);
  assert.match(find(".episode").textContent, /S1E1.*DVD S3E3/s);
  click("clear");
  click("other-1");
  assert.ok(control("find-2"));
  click("later");
  assert.ok(control("find-0"));
  click("earlier");
  click("find-2");
  assert.equal(document.activeElement.dataset.videoId, "tt9:1:3");
  assert.equal(location.hash, "#/detail/series/tt9");
  assert.deepEqual(lookups, []);
  assert.equal(pushes, 0);
  assert.deepEqual(store.continueWatching(), []);
  assert.deepEqual(store.webProgressTombstones(), []);
  assert.equal(saved().length, 1);
  assert.doesNotMatch(JSON.stringify(saved()), /tt9|very-private|disc-|Secret plot|Test listings|Major spoiler|https:/);
  assert.doesNotMatch(store.exportBackup(), /episode-links|disc-/);
  await handleDetailClick(document.activeElement);
  await nextTick();
  assert.deepEqual(lookups, ["tt9:1:3"]);
});

test("split and combined episodes have a reversible, exclusive owner per order", async () => {
  await show();
  click("toggle");
  link([0], [0, 1]);
  assert.match(panel().textContent, /split/i);
  click("clear");
  link([1, 2], [3]);
  assert.match(panel().textContent, /combined/i);
  click("clear");
  click("other-3");
  assert.ok(control("find-1") && control("find-2"));
  assert.ok(control("save").hasAttribute("disabled"));
  click("remove");
  click("cancel");
  assert.ok(control("find-2"));
  click("remove");
  click("confirm");
  assert.doesNotMatch(host.querySelectorAll(".episode")[1].textContent, /DVD/);
  assert.match(find(".episode").textContent, /DVD S3E1.*S3E2/);
  click("reset");
  click("confirm");
  assert.equal(saved().length, 0);
  assert.doesNotMatch(find(".episode").textContent, /DVD/);
  assert.deepEqual(lookups, []);
});

test("explicit per-row evidence is never auto-applied or substituted by matching text", async () => {
  const meta = fixture();
  delete meta.episodeOrders;
  meta.videos[0].airedSeason = 2;
  meta.videos[0].airedEpisodeNumber = 11;
  Object.assign(meta.videos[1], { aired_season: 2, aired_episode: 12, absoluteNumber: 17 });
  Object.assign(meta.videos[2], { dvdSeason: 3, dvdEpisode: 4 });
  await show(meta);
  click("toggle");
  click("order-aired");
  assert.equal(saved().length, 0);
  click("provider-0");
  click("other-1");
  assert.ok(control("save").hasAttribute("disabled"));
  assert.match(panel().textContent, /identity|different record/i);
  click("clear");
  link([0], [0]);
  click("order-absolute");
  link([1], [0]);
  click("order-dvd");
  link([2], [0]);
  const cards = host.querySelectorAll(".episode");
  assert.match(cards[0].textContent, /Aired S2E11/);
  assert.match(cards[1].textContent, /Absolute 17/);
  assert.match(cards[2].textContent, /DVD S3E4/);
  assert.doesNotMatch(cards[3].textContent, /DVD|Absolute|Aired/);
});

test("no corroborated alternate inventory leaves labels unchanged with no write action", async () => {
  const meta = fixture();
  delete meta.episodeOrders;
  await show(meta);
  click("toggle");
  assert.match(panel().textContent, /no verified|unavailable/i);
  assert.equal(control("save"), null);
  assert.match(find(".episode").textContent, /S1E1/);
  assert.equal(saved().length, 0);
});

for (const [reason, change] of [
  ["same manifest but another installation", m => m.episodeOrders[0].installationId = "another"],
  ["another transport on the series", m => m.transportUrl = "https://other.invalid/manifest.json"],
  ["another installation on the provider row", m => m.videos[0].installation_id = "removed"],
  ["another transport on the order", m => m.episodeOrders[0].transport_url = "https://different.invalid"],
  ["another installation in order hints", m => m.episodeOrders[0].behaviorHints = { installationId: "removed" }],
  ["another installation on the recording", m => m.episodeOrders[0].videos[0].installationId = "old"],
  ["another transport in alternate hints", m => m.episodeOrders[0].videos[0].behavior_hints = {
    providerId: "metadata", transportUrl: "https://example.invalid/other/manifest.json",
  }],
  ["foreign addon base on the series", m => m.addonBaseUrl = "https://other.invalid/manifest.json"],
  ["foreign addon base on a provider row", m => m.videos[0].addon_base = "https://other.invalid/manifest.json"],
  ["foreign addon base in order hints", m => m.episodeOrders[0].behavior_hints = { addonBase: "https://other.invalid/manifest.json" }],
  ["foreign addon base on a recording", m => m.episodeOrders[0].videos[0].addonBase = "https://other.invalid/manifest.json"],
  ["foreign addon base in recording hints", m => m.episodeOrders[0].videos[0].behaviorHints = {
    transportUrl: addon().transportUrl, addonBase: "https://example.invalid/other/manifest.json",
  }],
  ["hidden series", m => m.isHidden = true],
  ["hidden episode", m => m.episodeOrders[0].videos[0].hidden = true],
  ["unlisted provider row", m => m.videos[0].visible = false],
  ["order flagged hidden in hints", m => m.episodeOrders[0].behaviorHints = { hidden: true }],
  ["row flagged hidden in hints", m => m.episodeOrders[0].videos[0].behaviorHints = { hidden: true }],
  ["row flagged hidden in snake case", m => m.episodeOrders[0].videos[0].behavior_hints = { is_hidden: true }],
  ["nested visibility conflict", m => m.episodeOrders[0].videos[0].behavior_hints = { is_visible: false }],
  ["withdrawn primary series", m => m.blocked = true],
  ["archived provider row", m => m.videos[1].deleted = true],
  ["withdrawn order", m => m.episodeOrders[0].isBlocked = true],
  ["blocked alternate record", m => m.episodeOrders[0].videos[0].blocked = true],
  ["deleted alternate record", m => m.episodeOrders[0].videos[0].deleted = true],
  ["nested blocked alternate record", m => m.episodeOrders[0].videos[0].behaviorHints = { isBlocked: true }],
  ["nested deleted alternate record", m => m.episodeOrders[0].videos[0].behavior_hints = { is_deleted: true }],
  ["withdrawn alias in a second hint object", m => {
    const row = m.episodeOrders[0].videos[0];
    row.behaviorHints = { isBlocked: false };
    row.behavior_hints = { is_blocked: true };
  }],
  ["special flag outside season zero", m => m.videos[0].isSpecial = true],
  ["alternate order contradicts envelope", m => m.episodeOrders[0].videos[0].order = "aired"],
  ["alternate coordinate contradicts envelope", m => m.episodeOrders[0].videos[0].dvdEpisode = 77],
  ["contradictory order hint", m => m.episodeOrders[0].videos[1].behaviorHints = { episodeOrder: "aired" }],
  ["conflicting issuer", m => m.episodeOrders[0].source = "somewhere-else"],
  ["nested conflicting issuer", m => m.episodeOrders[0].videos[0].provider = "another"],
  ["mixed order declarations on an alternate record", m => m.episodeOrders[0].videos[0].absoluteNumber = 4],
  ["explicitly restricted episode", m => m.episodeOrders[0].videos[1].restricted = true],
  ["other media type", m => m.episodeOrders[0].videos[1].mediaType = "movie"],
  ["foreign hidden alternate", m => m.episodeOrders[0].videos[1].behaviorHints = { private: true }],
  ["conflicting owner in alternate field", m => m.episodeOrders[0].videos[0].seriesID = "different"],
  ["another title", m => m.episodeOrders[0].seriesId = "tt88"],
  ["conflicting parent", m => m.episodeOrders[0].videos[2].showId = "tt88"],
  ["ID belonging to another title", m => m.episodeOrders[0].videos[2].id = "tt88:3:3"],
  ["alias conflict", m => Object.assign(m.videos[0], { dvdSeason: 4, dvdEpisode: 1, dvd_episode: 2 })],
  ["conflicting order inventories", m => Object.assign(m.videos[0], { dvdSeason: 4, dvdEpisode: 2 })],
  ["ambiguous order", m => m.episodeOrders.push(structuredClone(m.episodeOrders[0]))],
  ["duplicate coordinate", m => m.episodeOrders[0].videos[2].episode = 1],
  ["duplicate ID", m => m.episodeOrders[0].videos[2].id = "disc-1"],
  ["duplicate provider row", m => m.videos.push(m.videos[0])],
  ["alternate live episode", m => m.episodeOrders[0].videos[1].isLive = true],
  ["fractional number", m => m.episodeOrders[0].videos[1].episode = 2.5],
  ["private inventory", m => m.episodeOrders[0].isPrivate = true],
  ["provider conflict", m => m.episodeOrders[0].providerId = "unrelated"],
  ["conflicting source hints", m => m.videos[0].behaviorHints = { seriesId: "tt88" }],
  ["multipart inventory", m => m.episodeOrders[0].videos[0].isPart = true],
  ["invalid absolute coordinates", m => Object.assign(m.episodeOrders[0], { order: "absolute" })],
]) test(reason + " cannot authorize a link", async () => {
  const meta = fixture();
  change(meta);
  await show(meta);
  control("toggle")?.click();
  assert.equal(control("provider-0"), null);
  assert.equal(saved().length, 0);
  assert.deepEqual(lookups, []);
});

test("recheck the live provider, alternate inventory, profile, route and account before a write", async () => {
  for (const change of [
    () => reply.videos[0].id = "different",
    () => reply.episodeOrders[0].videos[1].episode = 77,
    () => reply.episodeOrders[0].videos[1].id = "different",
    () => reply.episodeOrders[0].videos.push(reply.episodeOrders[0].videos[1]),
    () => reply.episodeOrders[0].videos[0].withdrawn = true,
    a => a.manifest.id = "replaced",
    a => a.transportUrl = "https://other.invalid/manifest.json",
    () => local.setItem(active, "two"),
    () => local.setItem(people, JSON.stringify([...roster, roster[0]])),
    () => location.hash = "#/detail/series/tt8",
    () => ++epoch,
    () => globalThis.playerOpen = true,
    () => profiles.activeProfile().kids = true,
    () => profiles.activeProfile().restricted = true,
  ]) {
    const a = addon();
    await show(fixture(), [a]);
    click("toggle");
    click("provider-0");
    click("other-0");
    change(a);
    control("save").click();
    assert.equal(saved().length, 0, String(change));
    local.setItem(active, "one");
    local.setItem(people, JSON.stringify(roster));
    location.hash = "#/detail/series/tt9";
    delete profiles.activeProfile().kids;
    delete profiles.activeProfile().restricted;
    globalThis.playerOpen = false;
  }
});

test("a changed catalogue cannot reinterpret saved slots or locate a replacement", async () => {
  await show();
  click("toggle");
  link();
  const old = control("find-0");
  reply.episodeOrders[0].videos[1].id = "different";
  old.click();
  assert.notEqual(document.activeElement.dataset.videoId, "tt9:1:1");
  await show(reply);
  assert.doesNotMatch(find(".episode").textContent, /DVD/);
  click("toggle");
  assert.match(panel().textContent, /changed/i);
  assert.equal(control("find-0"), null);
  assert.equal(control("save"), null);
  click("reset");
  click("confirm");
  assert.equal(saved().length, 0);
});

test("selections stay profile local and cannot be inherited by a restricted viewer", async () => {
  await show();
  click("toggle");
  link();
  local.setItem(active, "two");
  await show();
  assert.doesNotMatch(find(".episode").textContent, /DVD/);
  local.setItem(active, "kid");
  await show();
  assert.equal(control("toggle"), null);
  local.setItem(active, "one");
  await show();
  assert.match(find(".episode").textContent, /DVD S3E2/);
  await handleDetailClick(find(".episode"));
  await nextTick();
  assert.equal(control("toggle"), null);
  assert.equal(find(".numbering-review"), null);
});

test("a denied save or concurrent edit leaves the prior record intact", async () => {
  await show();
  click("toggle");
  click("provider-0");
  click("other-0");
  local.fault = (op, key) => { if (op === "before-set" && key.includes("episode-links")) throw Error("quota"); };
  click("save");
  assert.equal(saved().length, 0);
  assert.match(panel().textContent, /could not save|storage/i);
  local.fault = undefined;
  await show();
  click("toggle");
  link();
  const [[key, raw]] = saved();
  click("remove");
  local.setItem(key, "replaced");
  control("confirm").click();
  assert.equal(local.getItem(key), "replaced");
  local.setItem(key, raw);
  await show();
  assert.match(find(".episode").textContent, /DVD S3E2/);
});

test("multiple episode owners and many-to-many selections never become reviewable mappings", async () => {
  await show();
  click("toggle");
  click("provider-0");
  click("provider-1");
  click("other-0");
  click("other-1");
  assert.ok(control("save").hasAttribute("disabled"));
  assert.match(panel().textContent, /one side/i);
  click("clear");
  link();
  const [[key, raw]] = saved();
  const records = JSON.parse(raw);
  const doc = Object.values(records)[0];
  doc.links.push(doc.links[0]);
  local.setItem(key, JSON.stringify(records));
  await show();
  assert.doesNotMatch(find(".episode").textContent, /DVD/);
  click("toggle");
  assert.equal(control("save"), null);
  assert.equal(control("find-0"), null);
});

test("held presses, scroll, Escape and both TV Back keys cancel without writing", async () => {
  await show();
  click("toggle");
  click("provider-0");
  const alt = control("other-0");
  const pointer = (type, dx) => alt.dispatchEvent(new FakeEvent(type,
    { pointerId: 1, clientX: dx, clientY: 3, bubbles: true, detail: 1 }));
  pointer("pointerdown", 0);
  pointer("pointermove", 40);
  pointer("pointerup", 40);
  pointer("click", 40);
  assert.ok(control("save").hasAttribute("disabled"));
  alt.dispatchEvent(keydown("Escape"));
  assert.equal(document.activeElement, control("toggle"));
  assert.equal(control("toggle").getAttribute("aria-expanded"), "false");
  initTvPlatform();
  for (const keyCode of [461, 10009]) {
    control("toggle").focus();
    document.activeElement.dispatchEvent(keydown("Enter"));
    assert.equal(control("toggle").getAttribute("aria-expanded"), "true");
    document.activeElement.dispatchEvent(keydown("Enter", { repeat: true }));
    assert.equal(control("toggle").getAttribute("aria-expanded"), "true");
    document.activeElement.dispatchEvent(keydown("Unidentified", { keyCode }));
    assert.equal(document.activeElement, control("toggle"));
    assert.equal(control("toggle").getAttribute("aria-expanded"), "false");
  }
  assert.equal(saved().length, 0);
});

test("restoring the keyboard seat must never reveal a covered episode", async () => {
  // The browser fires focus synchronously with a relatedTarget. The lightweight DOM
  // normally moves only activeElement, so reproduce the native dispatch for this jump.
  const el = Object.getPrototypeOf(host);
  const original = el.focus;
  el.focus = function () {
    const before = document.activeElement;
    original.call(this);
    if (before !== this) this.dispatchEvent(new FakeEvent("focus", { relatedTarget: before }));
  };
  try {
    await show();
    click("toggle");
    link();
    click("find-0");
    assert.equal(document.activeElement.dataset.videoId, "tt9:1:1");
    assert.doesNotMatch(document.activeElement.textContent, /Secret plot|Major spoiler/);
    document.activeElement.click();
    assert.match(document.activeElement.textContent, /Secret plot/);
    assert.deepEqual(lookups, []);
  } finally { el.focus = original; }
});

test("an exact jump traverses long unordered seasons and lands on a covered episode without a lookup", async () => {
  const meta = fixture();
  meta.videos = [...rows(2), ...rows(124, 2).reverse()];
  await show(meta);
  click("toggle");
  click("provider-last");
  link([125], [0]);
  click("find-125");
  assert.equal(document.activeElement.dataset.videoId, "tt9:2:124");
  assert.match(document.activeElement.textContent, /S2E124/);
  assert.doesNotMatch(document.activeElement.textContent, /Secret plot|Major spoiler/);
  assert.deepEqual(lookups, []);
});

test("a filtering redraw rechecks both endpoints and removes obsolete labels before display", async () => {
  await show();
  click("toggle");
  link();
  assert.match(find(".episode").textContent, /DVD S3E2/);
  reply.episodeOrders[0].videos[1].id = "different-disc";
  const field = find(".episode-query");
  field.value = "S1E1";
  field.dispatchEvent(new FakeEvent("input", { bubbles: true }));
  assert.doesNotMatch(find(".episode").textContent, /DVD/);
  assert.equal(control("find-0"), null);
  assert.equal(find(".episode-query"), field);
  assert.deepEqual(lookups, []);
});

test("shared provider identities cannot be moved to other episodes or given multiple legs", async () => {
  const meta = fixture();
  const group = meta.episodeOrders[0];
  group.videos[2].id = meta.videos[1].id;
  await show(meta);
  click("toggle");
  click("provider-1");
  click("other-0");
  assert.ok(control("save").disabled || control("save").hasAttribute("disabled"));
  click("clear");
  click("provider-1");
  click("other-2");
  click("other-3");
  assert.ok(control("save").hasAttribute("disabled"));
  click("other-3");
  click("save");
  assert.match(host.querySelectorAll(".episode")[1].textContent, /DVD S3E3/);
});

test("explicit absolute records survive reordering, stay tied to the same installation and reject withheld rows", async () => {
  const meta = fixture();
  meta.episodeOrders = [{ seriesId: meta.id, order: "absolute", videos: [
    { id: "abs-82", absoluteNumber: 82 }, { id: "abs-81", absoluteNumber: 81 },
  ] }];
  await show(meta);
  click("toggle");
  link([2], [0,1]);
  meta.videos.reverse();
  meta.episodeOrders[0].videos.reverse();
  await show(meta);
  assert.match(host.querySelectorAll(".episode")[2].textContent, /Absolute 81, 82/);
  const other = addon();
  other.transportUrl = "https://example.invalid/another/manifest.json";
  await show(meta, [other]);
  assert.doesNotMatch(host.querySelectorAll(".episode")[2].textContent, /Absolute/);
  click("toggle");
  assert.equal(control("find-2"), null);
  const same = addon();
  await show(meta, [same, { ...same }]);
  control("toggle")?.click();
  assert.equal(control("save"), null);
  meta.episodeOrders[0].videos[1].released = "2999-01-01";
  await show(meta);
  control("toggle")?.click();
  assert.equal(control("save"), null);
  assert.doesNotMatch(host.querySelectorAll(".episode")[2].textContent, /Absolute/);
  assert.deepEqual(lookups, []);
});

test("a number declared on an unavailable provider episode cannot be adopted by an independent record", async () => {
  const meta = fixture();
  meta.videos[0].released = "2999-05-01";
  meta.episodeOrders[0].videos[0].id = meta.videos[0].id;
  meta.episodeOrders[0].videos[0].season = 1;
  await show(meta);
  control("toggle")?.click();
  assert.equal(control("save"), null);
  assert.equal(saved().length, 0);
});

test("an exact transport can corroborate the installed source without disclosing its path", async () => {
  const source = addon();
  const meta = fixture();
  meta.episodeOrders[0].addonBase = source.transportUrl;
  meta.episodeOrders[0].videos[0].behaviorHints = { providerId: source.manifest.id, transportUrl: source.transportUrl };
  await show(meta,[source]);
  click("toggle");
  link([0],[0]);
  assert.match(find(".episode").textContent,/DVD S3E1/);
  assert.doesNotMatch(host.innerHTML, /very-private/);
  assert.doesNotMatch(JSON.stringify(saved()), /very-private/);
});

test("the installed source name cannot expose credentials or provider actions", async () => {
  const source = addon();
  source.manifest.name = "https://example.invalid/user:private-secret";
  const meta = fixture();
  meta.episodeOrders[0].videos[0].title = "<img src=x onerror=attack()>";
  await show(meta, [source]);
  click("toggle");
  assert.match(panel().textContent, /Add-on 1/);
  assert.doesNotMatch(panel().innerHTML, /private-secret|onerror|img|https:|test\/manifest/);
});

test("restriction or replacement retires a link before an old control can be reused", async () => {
  await show();
  click("toggle");
  link();
  const [[key]] = saved();
  const button = control("find-0");
  local.removeItem(key);
  window.dispatchEvent(Object.assign(new Event("storage"), { key }));
  assert.equal(control("find-0"), null);
  assert.doesNotMatch(find(".episode").textContent, /DVD/);
  button.click();
  assert.notEqual(document.activeElement.dataset.videoId, "tt9:1:1");
});

for (const hints of [
  { dvd_episode: 3 }, { dvdSeason: 3 }, { dvd_episode_number: "2" },
  { airedSeason: 4 }, { aired_episode: 1 }, { absolute_number: 28 }, { absoluteNumber: null },
  { isDeleted: true }, { is_blocked: true }, { retired: true },
]) test("a conflicting inline hint refuses the whole comparison " + JSON.stringify(hints), async () => {
  const meta = fixture();
  delete meta.episodeOrders;
  Object.assign(meta.videos[0], { dvdSeason: 1, dvdEpisode: 2, airedSeason: 3, airedEpisode: 2, absoluteNumber: 27,
    behaviorHints: hints });
  await show(meta);
  control("toggle")?.click();
  assert.ok(!control("save"));
  assert.equal(saved().length, 0);
});

test("confirmed inline aliases may agree through either spelling without changing identity", async () => {
  const meta = fixture();
  delete meta.episodeOrders;
  Object.assign(meta.videos[0], { dvdSeason: 1, dvdEpisode: 2, behaviorHints: { dvd_episode_number: 2 },
    behavior_hints: { dvd_season: 1 } });
  await show(meta);
  click("toggle");
  link([0], [0]);
  assert.match(find(".episode").textContent,/DVD S1E2/);
});

test("a provider-declared special in season zero remains reviewable without changing watch eligibility", async () => {
  const meta = fixture();
  meta.videos.push({ ...rows(1,0)[0], isSpecial: true });
  meta.episodeOrders[0].videos = [{ ...rows(1,0,"special-")[0], is_special: true }];
  await show(meta);
  click("toggle");
  assert.match(control("provider-0")?.textContent ?? "", /S0E1/);
  link([0],[0]);
  click("find-0");
  assert.equal(document.activeElement.dataset.videoId, "tt9:0:1");
  assert.equal(find('[data-action="mark-through"][data-video-id="tt9:0:1"]'),null);
  assert.deepEqual(lookups, []);
});

test("a listed special stays distinct from the same ordinal in absolute order", async () => {
  const meta = fixture();
  meta.videos.push(...rows(1,0));
  meta.episodeOrders[0].videos = rows(1,0,"special-");
  meta.episodeOrders.push({seriesId:"tt9", order:"absolute", videos:[{id:"abs-special",absoluteNumber:1}]});
  await show(meta);
  click("toggle");
  assert.match(control("provider-0").textContent, /S0E1/);
  assert.match(control("other-0").textContent, /S0E1/);
  link([0],[0]);
  click("order-absolute");
  link([0],[0]);
  click("find-0");
  assert.equal(document.activeElement.dataset.videoId, "tt9:0:1");
  assert.match(document.activeElement.textContent, /DVD S0E1.*Absolute 1/);
  assert.deepEqual(lookups, []);
});

test("an unsupported edit cannot write and a retired catalogue loses both lookup directions", async () => {
  const { episodeOrders } = await import("./episodeOrders.ts");
  const meta = fixture(), provider = addon();
  const snapshot = episodeOrders(meta,meta.videos,provider,[provider],new Set(),new WeakSet(),()=>true);
  const choice = {order:"dvd",provider:[0],other:[1]};
  assert.equal(snapshot.change("rename",choice),false);
  assert.equal(saved().length,0);
  assert.equal(snapshot.change("add",choice),true);
  meta.episodeOrders[0].videos[1].hidden = true;
  assert.equal(snapshot.current(),false);
  assert.equal(snapshot.owner("dvd","other",1),undefined);
  assert.equal(snapshot.owner("dvd","provider",0),undefined);
  assert.equal(snapshot.label(meta.videos[0]),"");
});

test("bound account resets, removal and reused profile identifiers retire links", async () => {
  const vault = await import("./vault.ts");
  vault.startSessionAuthority();
  const account = session("synthetic-account");
  seedOwned(account);
  storageEvent();
  const scope = "account.synthetic-account";
  const key = binding => profiles.seriesLocalKey("episode-links", account, "viewer", binding);
  const install = binding => {
    const row = { id: "viewer", name: "Viewer", binding, look: {}, restricted: false };
    profiles.setNativeProfiles(scope, [row]);
    store.setNativeAccountProjection({ scope, profiles: [row] });
  };
  try {
    install("old");
    const first = key("old");
    local.setItem(first, "opaque");
    assert.notEqual(first, profiles.seriesLocalKey("episode-links", session("synthetic-account", 4), "viewer", "old"));
    install("new");
    assert.equal(local.getItem(first), null);
    const second = key("new");
    local.setItem(second, "opaque");
    profiles.forgetAccountSeriesData(account.account.id);
    assert.equal(local.getItem(second), null);
  } finally {
    profiles.setNativeProfiles("", null);
    store.setNativeAccountProjection(null);
  }
});
