import test, { beforeEach } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { createHash } from "node:crypto";
import { setMaxListeners } from "node:events";
import { Storage } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

registerHooks({ resolve(specifier, context, next) {
  if (specifier.endsWith(".css")) return { url: "data:text/javascript,", shortCircuit: true };
  if (specifier === "../lib/player" && context.parentURL.endsWith("detail.ts")) {
    return { url: "data:text/javascript," + encodeURIComponent(`
      export const play=async (url, title, options)=>{
        if (!globalThis.boundPlays) throw Error("unexpected playback");
        globalThis.boundPlays.push(options);
      }, currentPlayToken=()=>globalThis.boundPlays?.length ?? 0;
      export const isPlayerOpen=()=>false, close=()=>{}, setSkipSegments=()=>{};`), shortCircuit: true };
  }
  if (context.parentURL?.endsWith("/tvnav.ts") && ["./player", "./playerControls"].includes(specifier))
    return { url: "data:text/javascript,export const isPlayerOpen=()=>false, dismissPlayerSurface=()=>false, close=()=>{}, hidePlayerControls=()=>false;", shortCircuit: true };
  return next(specifier, context);
} });

globalThis.HTMLElement = class extends EventTarget {};
globalThis.document = createFakeDom({ Base: HTMLElement }).document;
document.querySelector = selector => document.documentElement.querySelector(selector);
document.querySelectorAll = selector => document.documentElement.querySelectorAll(selector);
document.documentElement.style = { setProperty() {}, removeProperty() {} };
globalThis.location = { hash: "#/live", href: "https://app.invalid/" };
globalThis.CSS = { escape: String };
globalThis.MutationObserver = class { observe() {} };
globalThis.requestAnimationFrame = () => 0;
globalThis.getComputedStyle = () => ({ visibility: "visible" });
const local = globalThis.localStorage = new Storage();
globalThis.sessionStorage = new Storage();
globalThis.window = Object.assign(new EventTarget(), { webOS: {}, localStorage,
  clearTimeout() {}, setTimeout: () => 1, setInterval: () => 1, clearInterval() {} });
setMaxListeners(24, window);
const host = document.body.appendChild(document.createElement("main"));
host.id = "main";
const detail = document.body.appendChild(document.createElement("div"));
detail.id = "detail-host";
const { startSessionAuthority } = await import("./vault.ts");
startSessionAuthority();
const { initTvPlatform } = await import("./tvnav.ts");
initTvPlatform();
const { renderLive, loadLive } = await import("../views/live.ts");
const { openDetail, closeDetail } = await import("../views/detail.ts");
const { sourcePreferenceProfile } = await import("./store.ts");
const { channelsFrom, LivePrefs, LIVE_FAVOURITES_KEY } = await import("./liveGuide.ts");
const { LiveLineup } = await import("./liveLineup.ts");
const { parseRoute, hashFor } = await import("./router.ts");
const station = (id, name) => ({ type: "tv", id, name });
const alpha = station("red", "News"), beta = station("blue", "Culture"), gamma = station("green", "Nature");
const film = { type: "movie", id: "tt1234567", name: "Shared film", releaseInfo: "2022" };
const series = { type: "series", id: film.id, name: "Shared series" };
const source = n => ({ transportUrl: "https://source" + n + ".invalid/private-install/manifest.json",
  manifest: { id: "synthetic", name: "Playlist " + n, resources: ["catalog", "meta", "stream"],
    types: ["tv", "movie", "series"], catalogs: ["tv", "movie", "series"].map(type => ({ id: type, name: type, type })) } });
const first = source(1), second = source(2);
const viewer = "vortx.web.activeProfile.v1";
const favourites = LIVE_FAVOURITES_KEY + ".viewer";
const list = [alpha, beta, gamma];
const tick = () => new Promise(resolve => setImmediate(resolve));
const requests = [];
const digest = (...parts) => createHash("sha256").update(["vortx.live.1", ...parts].join("\0")).digest("hex");
const forStation = (row, provider = first) => digest(provider.transportUrl, row.type, row.id);
const query = (name, index) => '[data-action="live-' + name + '"]' + (index === undefined ? "" : '[data-index="' + index + '"]');
const find = (name, index) => host.querySelector(query(name, index));
const all = name => [...host.querySelectorAll(query(name))];
function press(name, index) {
  const node = find(name, index);
  assert.ok(node && !node.disabled, "available " + name);
  node.focus();
  node.click();
}
const text = () => host.querySelector("#live-transfer-text");
const show = async (addons = [first, second]) => {
  local.setItem("vortx.web.addons.v1", JSON.stringify(addons.map(item => item.transportUrl)));
  renderLive(host, addons);
  await loadLive(addons);
  await tick();
};
function lineup(provider = first) {
  const rows = channelsFrom([{ addonBase: provider.transportUrl, items: list }]);
  const store = new LiveLineup(local, sourcePreferenceProfile(), provider.transportUrl, () => true, provider.manifest.id);
  return { draft: store.draft(rows), store, rows };
}
beforeEach(() => {
  closeDetail();
  host.innerHTML = detail.innerHTML = "";
  document.hidden = false;
  location.hash = "#/live";
  local.fault = undefined;
  local.values.clear();
  local.setItem("vortx.web.profiles.v1", JSON.stringify([{ id: "viewer", name: "Main" }, { id: "kid", name: "Child", kids: true }]));
  local.setItem(viewer, "viewer");
  local.setItem("vortx.web.addons.v1", JSON.stringify([first.transportUrl, second.transportUrl]));
  requests.length = 0;
  globalThis.fetch = async raw => {
    const url = new URL(raw);
    requests.push(url);
    if (url.pathname.includes("/catalog/tv/")) return Response.json({ metas: [...list, film, series] });
    if (url.pathname.includes("/catalog/movie/")) return Response.json({ metas: [
      film, { ...film, id: "local", name: "Local film" }, { ...film, id: "private", name: "Blocked", private: true },
      { ...film, id: "game", name: "Schedule", behaviorHints: { isLive: true } }, alpha,
    ] });
    if (url.pathname.includes("/catalog/series/")) return Response.json({ metas: [series] });
    if (url.pathname.includes("/meta/movie/")) return Response.json({ meta: film });
    if (url.pathname.includes("/stream/movie/")) return Response.json({ streams: [] });
    throw Error("No other endpoint belongs to this visit");
  };
});

test("Live contains only channels. An explicit on-demand visit combines eligible catalogues without preparing playback", async () => {
  await show();
  assert.match(host.textContent, /News/);
  assert.doesNotMatch(host.textContent, /Shared film|Shared series/);
  assert.equal(requests.length, 2);
  press("vod");
  await tick();
  assert.equal(requests.length, 6);
  assert.ok(requests.every(url => url.pathname.includes("/catalog/")));
  assert.match(host.textContent, /Shared film/);
  assert.match(host.textContent, /Shared series/);
  assert.doesNotMatch(host.textContent, /News|Schedule|Blocked/);
  assert.doesNotMatch(host.innerHTML, /source1.invalid|private-install|tt1234567/);
  assert.equal(all("vod-title").length, 4, "opaque IDs and same-name local films stay separate");
  press("vod-movies");
  assert.equal(all("vod-title").length, 3);
  press("vod-series");
  assert.equal(all("vod-title").length, 1);
  press("vod-all");
  const search = host.querySelector("#live-list-filter");
  search.value = "local";
  search.dispatchEvent(new FakeEvent("input", { bubbles: true }));
  assert.equal(all("vod-title").length, 2);
  assert.equal(requests.length, 6, "the filter never leaves the device");
  search.dispatchEvent(keydown("Escape"));
  assert.ok(find("vod"));
  assert.equal(document.activeElement, find("vod"));
});

test("review, separate and restore exact links. A chosen alternative is the only metadata and stream source", async () => {
  await show();
  press("vod");
  await tick();
  press("vod-title", 0);
  assert.equal(all("vod-open").length, 2);
  press("vod-review");
  assert.ok(find("vod-apply"));
  assert.equal(document.activeElement, host.querySelector("#live-clear"));
  press("vod-apply");
  assert.equal(all("vod-title").length, 5);
  press("vod-title", 0);
  assert.equal(all("vod-open").length, 1);
  press("vod-review");
  press("vod-apply");
  assert.equal(all("vod-title").length, 4);
  press("vod-title", 0);
  press("vod-open", 1);
  assert.doesNotMatch(location.hash, /tt1234567|private-install|source2/);
  const route = parseRoute();
  assert.equal(route.name, "detail");
  assert.equal(route.id, film.id);
  assert.equal(hashFor(route), location.hash);
  requests.length = 0;
  await openDetail(detail, [first, second], route.type, route.id);
  await tick();
  assert.ok(requests.some(url => url.pathname.includes("/stream/movie/")));
  assert.ok(requests.every(url => url.host === "source2.invalid"), "no other add-on, preview or recommendation requests");
  local.setItem(viewer, "kid");
  assert.notEqual(parseRoute().name, "detail", "a stale opaque locator cannot be replayed under another viewer");
});

test("on-demand-only sources, mismatched declarations, disputed years, ambiguous aliases and refusal evidence", async () => {
  const a = source(1), b = source(2), c = source(3);
  for (const addon of [a, b, c]) addon.manifest.catalogs = [addon.manifest.catalogs[1]];
  c.manifest.types = ["series"];
  globalThis.fetch = async raw => {
    const url = new URL(raw);
    requests.push(url);
    return Response.json({ metas: [
      { ...film, releaseInfo: url.host === "source1.invalid" ? "2022" : "2023" },
      { ...film, name: "Ambiguous", id: "alias" }, { ...film, name: "Disputed", id: "alias" },
      { ...film, name: "Withdrawn", id: "veto" }, { ...film, id: "veto", hidden: true },
      { ...series, name: "Mismatched" },
    ] });
  };
  await show([a, b, c]);
  assert.equal(requests.length, 0);
  press("vod");
  await tick();
  assert.equal(requests.length, 2);
  assert.equal(all("vod-title").length, 2);
  assert.doesNotMatch(host.textContent, /Ambiguous|Disputed|Withdrawn|Mismatched/);
  press("vod-title", 0);
  assert.equal(all("vod-open").length, 1);
  assert.equal(find("vod-review"), null);
});

test("source details use only provider-reported transports, counts, status and actual expiry", async () => {
  const addon = source(1);
  addon.manifest.user_info = { allowed_output_formats: ["m3u8", "ts", "secret-url"],
    active_cons: "2", max_connections: "5", reserved_connections: "1", status: "Active",
    exp_date: "1893456000", username: "member-private", password: "never-paint" };
  await show([addon]);
  press("provider-info");
  assert.match(host.textContent, /HLS/);
  assert.match(host.textContent, /MPEG-TS/);
  assert.match(host.textContent, /Active/);
  assert.match(host.textContent, /2 active/);
  assert.match(host.textContent, /1 reserved/);
  assert.match(host.textContent, /2030/);
  assert.doesNotMatch(host.innerHTML, /member-private|never-paint|secret-url|source1.invalid|private-install/);
  assert.equal(requests.length, 1);
  press("info-back");
  const clean = source(1);
  clean.manifest.user_info = { status: "member-private", active_cons: "-3", exp_date: "never" };
  await show([clean]);
  assert.equal(find("provider-info"), null, "missing details are never invented");
});

test("local export preserves exact cross-device tokens and drops private names, hidden, disputed and retired stations", async () => {
  const { draft, store, rows } = lineup();
  assert.equal(draft.setCollection(undefined, "Private list", rows), "");
  draft.toggleChannel(rows[1]);
  assert.ok(store.save(draft));
  const prefs = new LivePrefs(local, "viewer");
  for (const row of rows) prefs.toggleFavourite(row.stationKey);
  const base = globalThis.fetch;
  globalThis.fetch = async raw => raw.includes("/catalog/tv/") ?
    Response.json({ metas: [...list, { ...gamma, name: "Other station" }] }) : base(raw);
  await show([first]);
  press("transfer");
  assert.equal(text().value, "");
  press("transfer-export");
  const raw = text().value;
  assert.deepEqual(JSON.parse(raw), { format: "vortx.live.1", favourites: [forStation(alpha)],
    groups: [{ source: digest(first.transportUrl), members: [forStation(alpha)] }] });
  assert.doesNotMatch(raw, /News|Private|viewer|install|Culture|Nature|station\.|https|secret/);
  assert.ok(raw.length <= 65536);
  const field = text();
  local.setItem(viewer, "kid");
  window.dispatchEvent(new Event("vortx:profile-changed"));
  assert.ok(!field.isConnected);
  assert.equal(find("transfer"), null);
});

test("preview is read only, exact, additive and single-use. Stale confirmations and mixed-source groups cannot be applied", async () => {
  const { rows } = lineup();
  const prefs = new LivePrefs(local, "viewer");
  prefs.toggleFavourite(rows[1].stationKey);
  await show();
  press("transfer");
  const file = { format: "vortx.live.1", favourites: [forStation(alpha), forStation(gamma, source(9))],
    groups: [{ source: digest(first.transportUrl), members: [forStation(alpha)] }] };
  const initial = new Map(local.values);
  text().value = JSON.stringify(file);
  press("transfer-preview");
  assert.deepEqual(local.values, initial);
  assert.match(host.textContent, /1 matched/);
  assert.match(host.textContent, /1 unavailable/);
  assert.ok(find("transfer-merge"));
  const stale = find("transfer-merge");
  stale.dispatchEvent(keydown("Back", { keyCode: 461 }));
  assert.equal(find("transfer-merge"), null);
  stale.click();
  assert.deepEqual(local.values, initial);
  text().value = JSON.stringify({ ...file, groups: [{ source: digest(second.transportUrl), members: [forStation(alpha)] }] });
  press("transfer-preview");
  assert.equal(find("transfer-merge"), null, "reject mismatched source and member");
  text().value = JSON.stringify(file);
  press("transfer-preview");
  press("transfer-merge");
  assert.deepEqual(JSON.parse(local.getItem(favourites)), [rows[1].stationKey, rows[0].stationKey]);
  const groups = lineup().draft.collections();
  assert.equal(groups.length, 1);
  assert.deepEqual(groups[0].channels.map(row => row.id), [alpha.id]);
  assert.equal(requests.length, 2);
  press("transfer");
  text().value = JSON.stringify(file);
  press("transfer-preview");
  assert.equal(find("transfer-merge"), null, "reimport does not duplicate groups or favourites");
});

test("malformed files and stale or failed writes preserve every existing choice", async () => {
  await show();
  press("transfer");
  const entry = { format: "vortx.live.1", favourites: [forStation(alpha)], groups: [
    { source: digest(first.transportUrl), members: [forStation(alpha)] }] };
  const initial = new Map(local.values);
  for (const raw of ["x".repeat(65537), "", "{}", JSON.stringify({ ...entry, url: "https://private.invalid" }),
    JSON.stringify({ ...entry, favourites: [forStation(alpha), forStation(alpha)] }),
    JSON.stringify({ ...entry, format: "bad" }), JSON.stringify({ ...entry, favourites: ["station.bad"] }),
    JSON.stringify(entry).replace('{"format"', '{"format":"bad","format"')]) {
    text().value = raw;
    press("transfer-preview");
    assert.equal(find("transfer-merge"), null);
    assert.deepEqual(local.values, initial);
  }
  text().value = JSON.stringify(entry);
  press("transfer-preview");
  local.fault = (op, key) => { if (op === "before-set" && key === favourites) throw Error("quota"); };
  press("transfer-merge");
  local.fault = undefined;
  assert.deepEqual(local.values, initial, "roll back a successful group write when favourites could not be saved");
  text().value = JSON.stringify(entry);
  press("transfer-preview");
  local.setItem(favourites, JSON.stringify([lineup().rows[2].stationKey]));
  press("transfer-merge");
  assert.deepEqual(lineup().draft.collections(), []);
  assert.deepEqual(JSON.parse(local.getItem(favourites)), [lineup().rows[2].stationKey]);
});

test("remote Back returns from a provider title without replaying catalogues or changing the selected source", async () => {
  const providers = [first, second];
  await show(providers);
  press("vod");
  await tick();
  press("vod-title", 0);
  press("vod-open", 1);
  const route = parseRoute();
  detail.classList.add("active");
  await openDetail(detail, providers, route.type, route.id);
  await tick();
  assert.ok(detail.querySelector('a[href="#/live"]'), "touch and keyboard users can return to alternatives");
  document.activeElement.dispatchEvent(keydown("Back", { keyCode: 10009 }));
  assert.equal(location.hash, "#/live");
  detail.classList.remove("active");
  closeDetail();
  requests.length = 0;
  renderLive(host, providers);
  await loadLive(providers);
  assert.equal(requests.length, 0);
  assert.equal(document.activeElement, find("vod-open", 1));
});

test("Live transport details can come from a successful response. Conflicts and failed replies give no facts", async () => {
  const one = source(1);
  globalThis.fetch = async () => Response.json({
    user_info: { status: "Active", allowed_output_formats: ["m3u8"], reserved_connections: "2" }, metas: list,
  }, { headers: { "X-Max-Connections": "7", "X-Active-Connections": "3" } });
  await show([one]);
  press("provider-info");
  assert.match(host.textContent, /3 active/);
  assert.match(host.textContent, /2 reserved/);
  assert.match(host.textContent, /7 max/);
  assert.match(host.textContent, /HLS/);
  assert.doesNotMatch(host.textContent, /Expires/);
  one.manifest.limits = { maxConnections: "8" };
  await show([one]);
  press("provider-info");
  assert.doesNotMatch(host.textContent, /[78] max/);
  delete one.manifest.limits;
  globalThis.fetch = async () => Response.json({ user_info: { status: "Active" }, metas: list }, { status: 403 });
  await show([one]);
  assert.equal(find("provider-info"), null);
});

test("provider-declared play denials and changed title identity cannot open under a movie alias", async () => {
  const a = source(1);
  const fetch = globalThis.fetch;
  globalThis.fetch = async raw => {
    if (raw.includes("/catalog/movie/")) return Response.json({ metas: [
      film, { ...film, id: "denied", name: "Forbidden", rights: { playbackAllowed: false } },
      { ...film, id: "drm", name: "Encrypted", drm: true },
      { ...film, id: "private", name: "Private", permissions: { private: true } },
    ] });
    if (raw.includes("/meta/movie/")) return Response.json({ meta: { ...film, releaseInfo: "2023" } });
    return fetch(raw);
  };
  await show([a]);
  press("vod");
  await tick();
  assert.doesNotMatch(host.textContent, /Forbidden|Encrypted|Private/);
  press("vod-title", 0);
  press("vod-open", 0);
  await openDetail(detail, [a], film.type, film.id);
  await tick();
  assert.doesNotMatch(detail.textContent, /Shared film/);
  assert.ok(!requests.some(url => url.pathname.includes("/stream/")));
});

test("late catalogues are aborted on Back. Duplicate fields, mixed types and error pages cannot supply a title", async () => {
  const a = source(1);
  const fetch = globalThis.fetch;
  let pending;
  globalThis.fetch = (raw, options) => {
    if (!raw.includes("/catalog/movie/")) return fetch(raw);
    pending = options.signal;
    return new Promise((_, reject) => pending.addEventListener("abort", () => reject(Error("cancelled"))));
  };
  await show([a]);
  press("vod");
  await tick();
  press("vod-back");
  assert.equal(pending.aborted, true);
  await tick();
  assert.ok(find("vod"));
  globalThis.fetch = async raw => {
    if (raw.includes("/catalog/movie/")) return Response.json({ metas: [film] }, { status: 503 });
    if (raw.includes("/catalog/series/")) return new Response('{"metas":[],"metas":[' + JSON.stringify(series) + ']}');
    return fetch(raw);
  };
  press("vod");
  await tick();
  assert.equal(all("vod-title").length, 0);
  assert.match(host.textContent, /Retry/);
});

test("no locked or hidden membership in transfer, including a locked station on a second group", async () => {
  const { liveLocks } = await import("./liveLocks.ts");
  const { rows, store, draft } = lineup();
  const prefs = new LivePrefs(local, "viewer");
  for (const row of rows) prefs.toggleFavourite(row.stationKey);
  assert.equal(draft.setCollection(undefined, "Family", rows), "");
  draft.toggleChannel(rows[1]);
  assert.ok(store.save(draft));
  const editor = liveLocks().editor(first.transportUrl, "a".repeat(64), () => true);
  editor.toggle(rows[0]);
  assert.ok(editor.review()());
  await show([first]);
  press("transfer");
  press("transfer-export");
  assert.deepEqual(JSON.parse(text().value).favourites, [forStation(gamma)]);
  text().value = JSON.stringify({ format: "vortx.live.1", groups: [], favourites: [forStation(alpha), forStation(beta)] });
  press("transfer-preview");
  assert.match(host.textContent, /2 unavailable/);
  assert.ok(!find("transfer-merge"));
  assert.doesNotMatch(host.textContent, /News|Culture/);
});

test("a full favourites list is never truncated. A file is bounded before its first read and a delayed selection cannot replace a paste", async () => {
  const full = Array.from({ length: 500 }, (_, i) => "station." + digest("existing" + i));
  local.setItem(favourites, JSON.stringify(full));
  await show();
  press("transfer");
  const file = host.querySelector("#live-transfer-file");
  let reads = 0;
  file.files = [{ size: 65537, arrayBuffer() { reads++; } }];
  file.dispatchEvent(new FakeEvent("change"));
  assert.equal(reads, 0);
  let finish;
  file.files = [{ size: 100, arrayBuffer() { return new Promise(resolve => { finish = resolve; }); } }];
  file.dispatchEvent(new FakeEvent("change"));
  const pasted = JSON.stringify({ format: "vortx.live.1", groups: [], favourites: [forStation(alpha)] });
  text().value = pasted;
  text().dispatchEvent(new FakeEvent("input"));
  finish(new TextEncoder().encode("old"));
  await tick();
  assert.equal(text().value, pasted);
  press("transfer-preview");
  assert.ok(!find("transfer-merge"));
  assert.match(host.textContent, /no room/i);
  assert.deepEqual(JSON.parse(local.getItem(favourites)), full);
});

test("a shared public ID never overrides disagreement about the title or an unverified typed namespace", async () => {
  const { onDemandGroups } = await import("./liveOnDemand.ts");
  const row = (addon, item, year = 2022) => ({ addon, item, facts: { age: null, day: null, year }, label: "Source" });
  const groups = (a, b) => onDemandGroups([row(first, a), row(second, b)], new Set());
  assert.equal(groups(film, { ...film, name: "Unrelated" }).length, 2);
  const tmdb = { ...film, id: "tmdb:2" };
  assert.equal(groups(tmdb, tmdb).length, 1);
  for (const id of ["tt1", "tt0000000", "imdb:tt1234567", "tmdb:movie:2", "tmdb:12345678901"]) {
    const item = { ...film, id };
    assert.equal(groups(item, item).length, 2, id);
  }
  const local = { ...film, id: "tvdb:2" };
  assert.equal(groups(local, local).length, 2);
});

test("a reviewed correction survives a new visit for the exact source set only and cannot overwrite another tab", async () => {
  await show();
  press("vod");
  await tick();
  press("vod-title", 0);
  press("vod-review");
  const before = new Map(local.values);
  press("vod-apply");
  const change = [...local.values].filter(([key, value]) => before.get(key) !== value);
  assert.equal(change.length, 1);
  assert.doesNotMatch(JSON.stringify(change), /private-install|source1|tt1234567|Shared film|viewer/);
  await show([second, first]);
  press("vod");
  await tick();
  assert.equal(all("vod-title").length, 5, "the order of the sources is irrelevant");
  press("vod-title", 0);
  press("vod-review");
  const apply = find("vod-apply");
  local.removeItem(change[0][0]);
  window.dispatchEvent(Object.assign(new Event("storage"), { key: change[0][0] }));
  apply.click();
  assert.ok(!find("vod-apply"));
  assert.equal(local.getItem(change[0][0]), null);
  local.setItem(change[0][0], change[0][1]);
  await show([first, source(3)]);
  press("vod");
  await tick();
  assert.equal(all("vod-title").length, 4);
  const { forgetLiveProfile } = await import("./liveGuide.ts");
  forgetLiveProfile("viewer");
  assert.ok(!local.getItem(change[0][0]));
  assert.equal(all("vod-title").length, 0);
});

test("source order is independent of completion time. A single missing release year is insufficient evidence", async () => {
  const fetch = globalThis.fetch;
  let finish;
  globalThis.fetch = (raw, options) => raw.includes("source1.invalid") && raw.includes("/catalog/movie/") ?
    new Promise(resolve => { finish = () => resolve(Response.json({ metas: [film] })); }) : fetch(raw, options);
  await show();
  press("vod");
  await tick();
  finish();
  await tick();
  press("vod-movies");
  press("vod-title", 0);
  assert.match(find("vod-open", 0).textContent, /Playlist 1/);
  const { onDemandGroups } = await import("./liveOnDemand.ts");
  const rows = [2022, null].map((year, i) => ({ addon: [first, second][i], item: film,
    facts: { age: null, day: null, year }, label: "Source" }));
  assert.equal(onDemandGroups(rows, new Set()).length, 2);
});

test("the exact shared transfer vector survives a cross-device import without raw identifiers", async () => {
  const a = source(1);
  a.transportUrl = "https://a.invalid/private/manifest.json";
  globalThis.fetch = async () => Response.json({ metas: [station("1", "First")] });
  await show([a]);
  press("transfer");
  const raw = JSON.stringify({ format: "vortx.live.1",
    favourites: ["eeb36b336894e59f673088522bedaf2b1c3289f1c6041d7107fdcaf46978727e"],
    groups: [{ source: "0964dc18e7a325099ee8735ef96a1ba77011cc4e5997b9301035d797ea6cad7f",
      members: ["eeb36b336894e59f673088522bedaf2b1c3289f1c6041d7107fdcaf46978727e"] }] });
  text().value = raw;
  press("transfer-preview");
  press("transfer-merge");
  press("transfer");
  press("transfer-export");
  assert.equal(text().value, raw);
});

test("VOD headers, envelopes and duplicate claims are rechecked before an initial lookup, a retry and a new stream", async () => {
  const { fetchStreams } = await import("./addon.ts");
  const good = { name: "Film", url: "https://media.invalid/approved.mp4" };
  for (const [body, headers, expected] of [
    [{ streams: [good] }, { "x-is-live": "false" }, 1],
    [{ streams: [good] }, { "x-is-live": "true" }, 0],
    [{ streams: [good] }, { "x-allow-playback": "false" }, 0],
    [{ streams: [good], private: true }, {}, 0],
    [{ streams: [{ ...good, rights: { playbackAllowed: false } }] }, {}, 0],
    [{ streams: [{ ...good, isLive: true }] }, {}, 0],
    [{ streams: [good, { ...good, hidden: true, url: good.url + "?v=2" }] }, {}, 0],
    [{ streams: [good, { ...good, hidden: true, url: "https://media.invalid/other.mp4" }] }, {}, 1],
    ['{"hidden":true,"hidden":false,"streams":[' + JSON.stringify(good) + ']}', {}, 0],
  ]) {
    globalThis.fetch = async () => typeof body === "string" ? new Response(body, { headers }) : Response.json(body, { headers });
    for (const refind of [false, true]) {
      const [group] = await fetchStreams([first], "movie", film.id, { current: () => true, onDemand: true, refind });
      assert.equal(group.streams.length, expected, JSON.stringify({ body, headers, refind }));
    }
  }
});

test("the catalogue and metadata retain their own VOD header and envelope checks", async () => {
  const { fetchMeta } = await import("./addon.ts");
  for (const [body, headers, expected] of [
    [{ meta: film }, { "x-is-live": "false" }, true],
    [{ meta: film }, { "x-allow-playback": "false" }, false],
    [{ meta: film, hidden: true }, {}, false],
    ['{"isLive":true,"isLive":false,"meta":' + JSON.stringify(film) + '}', {}, false],
  ]) {
    globalThis.fetch = async () => typeof body === "string" ? new Response(body, { headers }) : Response.json(body, { headers });
    const result = await fetchMeta([first], "movie", film.id, { current: () => true, onDemand: true });
    assert.equal(!!result, expected);
  }
  for (const value of ["true", "false"]) {
    globalThis.fetch = async raw => Response.json({ metas: raw.includes("/catalog/movie/") ? [film] : [] },
      { headers: { "x-is-live": value } });
    await show([first]);
    press("vod");
    await tick();
    assert.equal(all("vod-title").length, value === "false" ? 1 : 0);
  }
});

test("only visible linear channels transfer, with a veto from repeated cards and sensitive flags", async () => {
  const one = source(1), event = { ...gamma, id: "show", type: "event" };
  one.manifest.types.push(event.type);
  one.manifest.catalogs.push({ id: event.type, name: event.type, type: event.type });
  const rows = channelsFrom([{ addonBase: one.transportUrl, items: [...list, event] }]);
  const prefs = new LivePrefs(local, "viewer");
  for (const row of rows) prefs.toggleFavourite(row.stationKey);
  globalThis.fetch = async raw => Response.json({ metas: raw.includes("/catalog/tv/") ?
    [...list, { ...alpha, adult: true }, { ...beta, behaviorHints: { sensitive: true } }] : [event] });
  await show([one]);
  press("transfer");
  press("transfer-export");
  assert.deepEqual(JSON.parse(text().value).favourites, [forStation(gamma)]);
});

test("a hidden channel vetoes related IDs only on its installation, including metadata and streams", async () => {
  const { draft, store, rows } = lineup();
  draft.toggleChannel(rows[0]);
  assert.ok(store.save(draft));
  const original = globalThis.fetch;
  globalThis.fetch = async raw => {
    if (raw.includes("/catalog/tv/")) return Response.json({ metas: [{ ...alpha, videoId: "alias" }, beta] });
    if (raw.includes("/catalog/movie/")) return Response.json({ metas: [
      { ...film, id: alpha.id }, { ...film, id: "blocked", defaultVideoId: "alias" }, film,
    ] });
    if (raw.includes("/stream/movie/")) return Response.json({ streams: [
      { url: "https://media.invalid/m.mp4", metaId: "alias" },
    ] });
    return original(raw);
  };
  await show();
  press("vod");
  await tick();
  press("vod-movies");
  assert.equal(all("vod-title").length, 3);
  press("vod-title", 0);
  press("vod-open", 0);
  await openDetail(detail, [first, second], film.type, film.id);
  await tick();
  assert.equal(detail.querySelector('[data-action="play-best"]'), null);
});

test("an in-place provider rights change retires the locator before a second lookup", async () => {
  const one = source(1);
  await show([one]);
  press("vod");
  await tick();
  press("vod-title", 0);
  press("vod-open", 0);
  assert.equal(parseRoute().name, "detail");
  one.manifest.rights = { playbackAllowed: false };
  assert.equal(parseRoute().name, "live");
});

test("a withdrawn episode vetoes duplicate rows while keeping unrelated episodes available", async () => {
  const original = globalThis.fetch;
  const episode = n => ({ id: series.id + ":1:" + n, season: 1, episode: n, title: "Show " + n, released: "2022-01-01T00:00:00Z" });
  const vetoes = [{ hidden: true }, { private: true }, { permissions: { allowPlayback: false } },
    { adult: true }, { restricted: true }, { isLive: true }];
  globalThis.fetch = async raw => raw.includes("/meta/series/") ? Response.json({ meta: { ...series, videos: [
    ...vetoes.flatMap((flag, i) => [episode(i + 1), { ...episode(i + 1), ...flag }]), episode(7),
  ] } }) : original(raw);
  await show([first]);
  press("vod");
  await tick();
  press("vod-series");
  press("vod-title", 0);
  press("vod-open", 0);
  await openDetail(detail, [first], series.type, series.id);
  await tick();
  const choices = detail.querySelectorAll('[data-action="open-episode"]');
  assert.ok(choices.length);
  assert.ok(choices.every(node => node.dataset.videoId === episode(7).id));
});

test("TV Back leaves the chosen episode first, then returns to the same on-demand alternatives", async t => {
  const { handleDetailClick } = await import("../views/detail.ts");
  const original = globalThis.fetch;
  const episode = { id: series.id + ":1:1", title: "One", season: 1, episode: 1, released: "2022-01-01T00:00:00Z" };
  globalThis.fetch = async raw => {
    if (raw.includes("/meta/series/")) return Response.json({ meta: { ...series, videos: [episode] } });
    if (raw.includes("/stream/series/")) {
      requests.push(new URL(raw));
      return Response.json({ streams: [{ url: "https://media.invalid/episode.mp4" }] });
    }
    return original(raw);
  };
  await show();
  press("vod");
  await tick();
  press("vod-series");
  press("vod-title", 0);
  press("vod-open", 1);
  const hash = location.hash;
  detail.classList.add("active");
  t.after(() => detail.classList.remove("active"));
  await openDetail(detail, [first, second], series.type, series.id);
  requests.length = 0;
  await handleDetailClick(detail.querySelector('[data-action="open-episode"]'));
  assert.deepEqual(requests.map(url => url.host), ["source2.invalid"]);
  const close = detail.querySelector('[data-action="close-episode"]');
  close.addEventListener("click", () => { void handleDetailClick(close); });
  close.focus();
  close.dispatchEvent(keydown("Back", { keyCode: 10009 }));
  assert.equal(location.hash, hash);
  assert.ok(detail.querySelector('[data-action="open-episode"]'));
  const back = detail.querySelector('a[href="#/live"]');
  back.dispatchEvent(keydown("Back", { keyCode: 10009 }));
  assert.equal(location.hash, "#/live");
});

test("a local provider ID cannot read, delete or change a general saved title or resume record", async t => {
  const { handleDetailClick } = await import("../views/detail.ts");
  const { toggleLibrary, inLibrary, cwPosition, recordProgress } = await import("./store.ts");
  const shared = { ...film, id: "local-id" };
  const original = globalThis.fetch;
  globalThis.fetch = async raw => {
    if (raw.includes("/catalog/movie/")) return Response.json({ metas: [shared] });
    if (raw.includes("/meta/movie/")) return Response.json({ meta: shared });
    if (raw.includes("/stream/movie/")) return Response.json({ streams: [{ url: "https://media.invalid/clip.mp4" }] });
    return original(raw);
  };
  await show();
  assert.ok(toggleLibrary({ ...shared, name: "Unrelated title" }));
  recordProgress({ ...shared, name: "Unrelated title" }, 123, 600);
  assert.equal(cwPosition(shared.id), 123);
  press("vod");
  await tick();
  press("vod-movies");
  press("vod-title", 1);
  assert.match(host.textContent, /Library and Continue Watching stay unchanged/);
  press("vod-open", 0);
  await openDetail(detail, [first, second], shared.type, shared.id);
  await tick();
  assert.doesNotMatch(detail.textContent, /Resume|In Library|Account Watchlist/);
  for (const action of ["toggle-library", "toggle-account-watchlist", "share"]) {
    assert.equal(detail.querySelector('[data-action="' + action + '"]'), null);
    const stale = detail.appendChild(document.createElement("button"));
    stale.setAttribute("data-action", action);
    await handleDetailClick(stale);
  }
  assert.ok(inLibrary(shared.id));
  globalThis.boundPlays = [];
  t.after(() => { delete globalThis.boundPlays; });
  await handleDetailClick(detail.querySelector('[data-action="play-best"]'));
  assert.equal(boundPlays.length, 1);
  assert.equal(boundPlays[0].providerBound, true);
  assert.equal(boundPlays[0].item.id, shared.id, "retain exact identity for quality and retry checks");
  assert.equal(cwPosition(shared.id), 123);
});

function intercept(path, response) {
  const previous = globalThis.fetch;
  globalThis.fetch = async (raw, options) => {
    const url = new URL(raw);
    if (!url.pathname.includes(path)) return previous(raw, options);
    requests.push(url);
    return response();
  };
}

test("on demand and station export exclude denied rows and private display text", async () => {
  const { rows } = lineup();
  new LivePrefs(local, "viewer").toggleFavourite(rows[0].stationKey);
  intercept("/catalog/tv/", () => Response.json({ metas: [{ ...alpha, regionAvailable: false }, beta] }));
  intercept("/catalog/movie/", () => Response.json({ metas: [
    { ...film, name: "A &amp;amp; B" },
    { ...film, id: "private", name: "token&equals;private" },
    { ...film, id: "denied", public: false }, { ...film, id: "withdrawn", withdrawn: true },
  ] }));
  await show([first]);
  press("transfer");
  press("transfer-export");
  assert.ok(!text().value.includes(forStation(alpha)));
  await show([first]);
  press("vod");
  await tick();
  press("vod-movies");
  assert.equal(all("vod-title").length, 1);
  assert.ok(host.textContent.includes("A & B"));
});

for (const [label, status, body] of [["empty", 200, { metas: [] }], ["failed", 403, {}], ["malformed", 200, {}]]) {
  test("a playback veto withdraws prior titles on a later " + label + " page", async () => {
    const one = source(1);
    one.manifest.catalogs.find(row => row.type === "movie").extraSupported = ["skip"];
    let reads = 0;
    intercept("/catalog/movie/", () => ++reads === 1 ? Response.json({ metas: [film] }) :
      Response.json(body, { status, headers: { "x-allow-playback": "false" } }));
    await show([one]);
    press("vod");
    await tick();
    press("vod-movies");
    assert.equal(all("vod-title").length, 1);
    press("vod-more", 0);
    await tick();
    assert.equal(reads, 2);
    assert.equal(all("vod-title").length, 0);
  });
}

test("a second catalogue claiming the same identity retires a pending stream retry", async () => {
  const { handleDetailClick } = await import("../views/detail.ts");
  const a = source(1), b = source(1);
  b.transportUrl = b.transportUrl.replace("private-install", "selected-install");
  let reads = 0;
  intercept("/stream/movie/", () => ++reads === 1 ? new Response("", { status: 503 }) :
    Response.json({ streams: [{ name: "1080p", url: "https://media.invalid/example.mp4" }] }));
  await show([a, b]);
  press("vod");
  await tick();
  press("vod-title", 0);
  press("vod-open", 1);
  requests.length = 0;
  await openDetail(detail, [a, b], film.type, film.id);
  await tick();
  assert.equal(requests.length, 2);
  assert.ok(requests.every(url => url.pathname.startsWith("/selected-install/")));
  const retry = detail.querySelector('[data-action="retry-provider"]');
  assert.ok(retry);
  const def = b.manifest.catalogs.find(row => row.type === "movie");
  b.manifest.catalogs.push({ ...def, rights: { allowPlayback: false } });
  await handleDetailClick(retry);
  await tick();
  assert.equal(parseRoute().name, "live");
  assert.equal(reads, 1);
  assert.equal(detail.querySelector('[data-action="play-best"]'), null);
});
