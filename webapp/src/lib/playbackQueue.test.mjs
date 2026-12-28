import { afterEach, beforeEach, test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { registerHooks, stripTypeScriptTypes } from "node:module";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";
import { Storage, deferred } from "./auth-adoption.fixtures.mjs";

// Use the real viewer, add-on admission, Library, routes and Detail. No network or media.
const replacements = {
  "../lib/player": `export const play = async (url, title, options) => globalThis.plays.push({url, title, options}),
    currentPlayToken = () => 1, setSkipSegments = () => {}, close = () => {}, isPlayerOpen = () => false;`,
  "../lib/trailer": 'export const resolveBackendTrailer = async () => null, userTrailerLang = () => "en";',
  "../lib/skip": "export const fetchSkipSegments = async () => [];",
};
registerHooks({ resolve(specifier, context, next) {
  if (context.parentURL?.endsWith("/views/detail.ts") && replacements[specifier]) {
    return { url: "data:text/javascript," + encodeURIComponent(replacements[specifier]), shortCircuit: true };
  }
  return next(specifier, context);
} });
globalThis.HTMLElement = class extends EventTarget {};
globalThis.document = createFakeDom({ Base: HTMLElement }).document;
globalThis.window = Object.assign(new EventTarget(), { setTimeout, clearTimeout });
globalThis.matchMedia = () => ({ matches: false });
globalThis.location = { hash: "#/library", href: "https://example.invalid/", origin: "https://example.invalid" };
globalThis.history = { replaceState(_data, _unused, url) { location.hash = url; },
  pushState(_data, _unused, url) { location.hash = url; } };
const local = globalThis.localStorage = new Storage();
globalThis.sessionStorage = new Storage();
const active = "vortx.web.activeProfile.v1", installed = "vortx.web.addons.v1";
const roster = [{ id: "a", name: "First" }, { id: "b", name: "Other" }, { id: "k", name: "Child", kids: true }];
const list = [{ transportUrl: "https://fixture.invalid/secret/manifest.json",
  manifest: { id: "sample", name: "Sample", resources: ["meta", "stream"] } }];
function select() {
  local.setItem("vortx.web.profiles.v1", JSON.stringify(roster));
  local.setItem(active, "a");
  local.setItem(installed, JSON.stringify(list.map(a => a.transportUrl)));
}
select();
const store = await import("./store.ts");
const profiles = await import("./profiles.ts");
const vault = await import("./vault.ts");
vault.startSessionAuthority();
const { hiddenRecommendations } = await import("./hiddenRecommendations.ts");
const { episodeChoices } = await import("./episodeChoices.ts");
const { disposeLibrary, renderLibrary } = await import("../views/library.ts");
const { openDetail, closeDetail, handleDetailClick } = await import("../views/detail.ts");
const { navigate, parseRoute, replaceRoute, hashFor } = await import("./router.ts");
const { controllerNavigate } = await import("./tvnav.ts");
const film = { type: "movie", id: "tt31", name: "River &amp; Sky", edition: "Original",
  poster: "https://private.invalid/poster", description: "Do not retain this" };
const video = (episode, id = "tt32:1:" + episode) => ({ id, season: 1, episode, title: "Spoiler " + episode });
const show = { type: "series", id: "tt32", name: "Across town", videos: [video(1), video(2)] };
const tick = () => new Promise(resolve => setImmediate(resolve));
let main, detail, route, answers, requests, busy, streams;

function app() {
  const source = readFileSync(new URL("../main.ts", import.meta.url), "utf8");
  const state = source.slice(source.indexOf("let addons: Addon[]"), source.indexOf("const APP_SHELL ="));
  const routes = source.slice(source.indexOf("async function renderRoute("), source.indexOf("/** Wire the search box:"));
  const noop = () => {};
  const deps = { disposeLogin: noop, disposeApprove: noop, disposeFeatured: noop, disposeLibrary, disposeSearch: noop,
    disposeDiscover: noop, disposeSettingsHistory: noop, isPlayerOpen: () => busy, nativePlaybackOwned: () => false,
    closePlayer: () => assert.fail("replaced existing playback"), markActiveNav: noop, pageTitle: noop,
    setDetailVisible: on => { detail.classList.toggle("active", on); if (!on) closeDetail(); },
    mainHost: () => main, el: id => document.getElementById(id), renderLibrary, openDetail, liveChannelLookup: noop,
    navigate, parseRoute, replaceRoute, hashFor, list };
  return Function(...Object.keys(deps), stripTypeScriptTypes(state + routes) +
    "; addons = list; focusLookup = { take: () => undefined }; return renderRoute;")(...Object.values(deps));
}
const button = (op, index = 0) => main.querySelectorAll('[data-queue="' + op + '"]')[index];
function press(op, index = 0) {
  const node = button(op, index);
  assert.ok(node && !node.disabled, op + " is available");
  node.focus();
  node.click();
}
const action = op => detail.querySelector('[data-action="' + op + '"]');
async function tap(op) {
  const node = action(op);
  assert.ok(node && !node.disabled, op + " is available");
  node.focus();
  await handleDetailClick(node);
  await tick();
}
async function visit(hash = "#/library") {
  location.hash = hash;
  await route(parseRoute());
  await tick();
}
async function add(item, episode, op = "queue-add") {
  await visit(episode ? "#/watch/series/" + item.id + "?s=1&e=" + episode : "#/detail/" + item.type + "/" + item.id);
  const count = requests.length;
  await tap(op);
  assert.equal(requests.length, count, "queue edits must never fetch");
}
function saveAs(name) {
  press("save");
  const input = main.querySelector("#queue-name");
  input.value = name;
  input.dispatchEvent(new FakeEvent("input", { bubbles: true }));
  press("submit");
}
const key = () => [...local.values.keys()].find(k => k.startsWith("vortx.web.playback-queue."));
const raw = () => local.getItem(key());
const data = () => JSON.parse(raw());
const titles = () => data().queue.map(row => row.name);
const queue = () => main.querySelector("#playback-queue");

beforeEach(() => {
  local.fault = undefined;
  local.values.clear();
  select();
  document.body.innerHTML = '<main id="main"></main><div id="detail-host"></div>';
  document.activeElement = document.body;
  main = document.getElementById("main");
  detail = document.getElementById("detail-host");
  busy = false;
  requests = [];
  streams = [{ url: "https://media.invalid/credential", name: "HD 1080p" }];
  answers = { tt31: film, tt32: show };
  globalThis.plays = [];
  globalThis.fetch = async (url, init) => {
    const path = new URL(url).pathname;
    requests.push({ path, signal: init.signal });
    if (path.includes("/meta/")) return Response.json({ meta: await answers[path.split("/").at(-1).slice(0, -5)] });
    if (path.includes("/stream/")) return Response.json({ streams });
    throw Error("unexpected request");
  };
  route = app();
});
afterEach(() => {
  disposeLibrary();
  closeDetail();
  document.documentElement.classList.remove("tv");
});

test("Detail queues a film and one episode, Play next inserts at the front, Library edits without playback or requests", async () => {
  await add(film);
  await add(show, 2, "queue-next");
  const before = requests.length;
  await visit();
  assert.deepEqual(titles(), ["Across town", "River & Sky"]);
  assert.match(queue().textContent, /Across town.*S1E2/s);
  assert.doesNotMatch(raw(), /invalid|private|secret|Spoiler|tt32:1:2|Do not retain|credential|transportUrl|Original/);
  assert.equal(button("up").disabled, true);
  assert.equal(button("down", 1).disabled, true);
  press("down");
  assert.deepEqual(titles(), ["River & Sky", "Across town"]);
  assert.equal(document.activeElement, button("up", 1));
  press("next", 1);
  assert.deepEqual(titles(), ["Across town", "River & Sky"]);
  press("remove", 1);
  assert.deepEqual(titles(), ["Across town"]);
  assert.equal(requests.length, before);
  assert.deepEqual(plays, []);
});

test("saved playlists reopen, edit separately, append in order and delete only on confirmation", async () => {
  await add(film);
  await add(show, 2);
  await visit();
  saveAs("Weekend");
  await visit();
  press("open");
  press("up", 1);
  press("rename");
  const field = main.querySelector("#queue-name");
  field.value = "Family night";
  field.dispatchEvent(new FakeEvent("input", { bubbles: true }));
  press("submit");
  assert.deepEqual(titles(), ["River & Sky", "Across town"]);
  assert.equal(data().lists[0].name, "Family night");
  press("append");
  assert.deepEqual(titles(), ["River & Sky", "Across town", "Across town", "River & Sky"]);
  press("open");
  press("next", 1);
  assert.equal(data().queue.length, 5);
  assert.equal(data().lists[0].rows.length, 2);
  press("remove");
  assert.equal(data().lists[0].rows.length, 1);
  press("delete");
  press("cancel");
  assert.equal(data().lists.length, 1);
  press("delete");
  press("confirm");
  assert.equal(data().lists.length, 0);
  assert.equal(data().queue.length, 5);
  assert.deepEqual(plays, []);
});

test("TV opens the exact episode. Only a matched playing observation advances once, Back returns to the queue", async () => {
  document.documentElement.classList.add("tv");
  await add(show, 2);
  await add(show, 2);
  await visit();
  busy = true;
  press("play");
  assert.equal(location.hash, "#/library");
  busy = false;
  press("play");
  await tick();
  assert.equal(location.hash, "#/watch/series/tt32?s=1&e=2");
  assert.match(requests.at(-1).path, /stream\/series\/tt32:1:2\.json$/);
  assert.deepEqual(plays, []);
  await tap("play-best");
  const { url, options } = plays.at(-1);
  assert.equal(options.item.resumeId, "tt32:1:2");
  options.onSourceOutcome(url, { kind: "failed", code: 3 });
  options.onSourceOutcome("https://other.invalid/", { kind: "played" });
  assert.equal(data().queue.length, 2);
  options.onSourceOutcome(url, { kind: "played" });
  options.onSourceOutcome(url, { kind: "played" });
  assert.equal(data().queue.length, 1);
  assert.equal(controllerNavigate("back"), true);
  assert.equal(location.hash, "#/library");
  await visit();
  assert.equal(document.activeElement, button("play"));
  await visit("#/watch/series/tt32?s=1&e=2");
  await tap("play-best");
  plays.at(-1).options.onSourceOutcome(plays.at(-1).url, { kind: "played" });
  assert.equal(data().queue.length, 1, "a shared link has no queue authority");
});

test("hidden, protected, ambiguous, unaired or unsafe catalogue data never enters a queue", async () => {
  for (const changes of [{ name: "token=secret" }, { name: "&lt;img src=x&gt;" }, { isPrivate: true },
    { behaviorHints: { drm: true } }, { hidden: true }, { videos: [{ id: "tt99" }] }, { isLive: true }]) {
    answers.tt31 = { ...film, ...changes };
    await visit("#/detail/movie/tt31");
    assert.equal(action("queue-add"), null, JSON.stringify(changes));
  }
  for (const changes of [{ hidden: true }, { protected: true }, { released: "2999-01-01" }, { scheduled: true }, { id: "file:local" }]) {
    answers.tt32 = { ...show, videos: [video(1), { ...video(2), ...changes }] };
    await visit("#/watch/series/tt32?s=1&e=2");
    assert.equal(action("queue-add"), null, JSON.stringify(changes));
  }
  answers.tt32 = { ...show, videos: [video(2), video(2, "other")] };
  await visit("#/watch/series/tt32?s=1&e=2");
  assert.equal(action("queue-add"), null);
  answers.tt31 = film;
  await visit("#/detail/movie/tt31");
  const stale = action("queue-add");
  assert.ok(stale);
  await tap("private-playback");
  await handleDetailClick(stale);
  assert.equal(key(), undefined);
});

test("changed edition, episode identity or protection fails closed before a stream lookup and never spends the row", async () => {
  for (const replacement of [{ ...film, edition: "Another" }, { ...film, hidden: true },
    { ...show, videos: [video(2, "another")] }, { ...show, videos: [{ ...video(2), private: true }] }]) {
    const series = replacement.type === "series";
    const original = series ? show : film;
    answers[original.id] = original;
    await add(original, series ? 2 : undefined, "queue-next");
    await visit();
    const before = raw();
    answers[original.id] = replacement;
    requests = [];
    press("play");
    await tick();
    assert.match(detail.textContent, /unavailable|could not be verified/i);
    assert.equal(requests.some(row => row.path.includes("/stream/")), false);
    assert.equal(raw(), before);
  }
});

test("stale viewer, account lock, hidden choices and removed installations revoke old controls and title text", async () => {
  await add(film);
  await add(show, 2);
  await visit();
  const original = raw();
  const stale = button("remove");
  local.setItem(active, "b");
  stale.click();
  assert.equal(raw(), original);
  await visit();
  assert.doesNotMatch(queue().textContent, /River|Across/);
  local.setItem(active, "k");
  await visit();
  assert.doesNotMatch(main.textContent, /Playback queue|Across/);
  local.setItem(active, "a");
  await visit();
  assert.equal(hiddenRecommendations().read().hide(film), true);
  assert.doesNotMatch(queue().textContent, /River/);
  const labels = () => episodeChoices(profiles.activeProfile());
  assert.equal(labels().series(show.id, show.videos, new WeakSet(), new Set()).mark(show.videos[1], "filler"), true);
  assert.equal(labels().toggle("filler", "hide"), true);
  await visit();
  assert.doesNotMatch(queue().textContent, /Across/);
  assert.equal(button("play"), undefined);
  local.setItem(installed, "[]");
  await visit();
  assert.equal(button("play"), undefined);
  store.blockNativeAccountProjection("account.closed");
  await visit();
  assert.doesNotMatch(main.textContent, /Playback queue/);
  store.setNativeAccountProjection(null);
});

test("quota, corrupt records, stale writes and conflicting snapshots never silently succeed", async () => {
  await add(film);
  await visit();
  const name = key(), initial = raw(), old = button("remove");
  local.setItem(name, "{");
  old.click();
  assert.equal(raw(), "{");
  await visit();
  assert.match(queue().textContent, /unavailable/i);
  local.setItem(name, initial);
  await visit();
  local.fault = (op, k) => { if (op === "before-set" && k === name) throw Error("quota"); };
  saveAs("Keep");
  assert.equal(raw(), initial);
  assert.match(queue().textContent, /could not|couldn’t/i);
  local.fault = undefined;
  const invalid = JSON.parse(initial);
  invalid.queue[0].url = "https://never.invalid/";
  local.setItem(name, JSON.stringify(invalid));
  await visit();
  assert.equal(button("play"), undefined);
  assert.doesNotMatch(queue().textContent, /never|River/);
});

test("a changed owner during Detail loading cannot reach sources. Back cancels a playlist edit on TV", async () => {
  document.documentElement.classList.add("tv");
  await add(film);
  await visit();
  press("save");
  assert.equal(controllerNavigate("back"), true);
  assert.equal(main.querySelector("#queue-name"), null);
  press("save");
  main.querySelector("#queue-name").dispatchEvent(keydown("Escape"));
  assert.equal(main.querySelector("#queue-name"), null);
  const wait = deferred();
  answers.tt31 = wait.promise;
  requests = [];
  press("play");
  await tick();
  local.setItem(active, "b");
  window.dispatchEvent(Object.assign(new Event("storage"), { key: active }));
  wait.resolve(film);
  await tick();
  assert.equal(requests.some(row => row.path.includes("/stream/")), false);
  assert.equal(plays.length, 0);
  assert.equal(data().queue.length, 1);
});

test("protocol-relative links, credentials and encoded URLs cannot appear as names. Absolute numbering remains exact", async () => {
  const { playlistName, queueTarget } = await import("./playbackQueue.ts");
  for (const name of ["passphrase: fixture", "//example.invalid/fixture", "https%3A%2F%2Fexample.invalid",
    "https%253A%252F%252Fexample.invalid", "secret=abc", "bearer abc", "token: secret", "Cookie: fixture",
    "Session=fixture", "Credentials: fixture", "access_token=fixture", "key: fixture", "smb:fixture", "%68%74%74%70%73"]) {
    assert.equal(playlistName(name), false);
    assert.equal(queueTarget({ ...film, name }, list[0], null), undefined);
  }
  const ep = video(4, "kitsu:42:4");
  const anime = { ...show, id: "kitsu:42", videos: [ep] };
  assert.ok(queueTarget(anime, list[0], ep));
  assert.equal(queueTarget(anime, list[0], { ...ep, season: 2 }), undefined);
});

test("Back on TV during metadata cancels an unspent visit and goes to Library", async () => {
  document.documentElement.classList.add("tv");
  await add(film);
  await visit();
  const task = deferred();
  answers.tt31 = task.promise;
  requests = [];
  press("play");
  await tick();
  assert.equal(controllerNavigate("back"), true);
  const destination = location.hash;
  await visit();
  task.resolve(film);
  await tick();
  assert.equal(requests.some(row => row.path.includes("/stream/")), false);
  assert.equal(data().queue.length, 1);
  assert.equal(destination, "#/library");
});

test("buttons retain the displayed address when a hash change precedes route rendering", async () => {
  for (const [from, to] of [["#/detail/movie/tt31", "#/library"],
    ["#/watch/series/tt32?s=1&e=1", "#/watch/series/tt32?s=1&e=2"]]) {
    await visit(from);
    const stale = action("queue-add");
    assert.ok(stale);
    location.hash = to;
    await handleDetailClick(stale);
    assert.equal(key(), undefined);
  }
});

test("the series overview adds the displayed primary episode without opening a source", async () => {
  await visit("#/detail/series/tt32");
  const before = requests.length;
  assert.match(action("queue-add").textContent, /S1E1/);
  await tap("queue-add");
  assert.equal(data().queue[0].episode, 1);
  assert.equal(requests.length, before);
  assert.equal(requests.some(row => row.path.includes("/stream/")), false);
});

test("changing only the advertised movie file cut invalidates the old selection", async () => {
  answers.tt31 = { ...film, videos: [{ id: film.id, editionId: 1 }] };
  await add(film);
  await visit();
  answers.tt31 = { ...film, videos: [{ id: film.id, editionId: 2 }] };
  requests = [];
  press("play");
  await tick();
  assert.equal(requests.some(row => row.path.includes("/stream/")), false);
  assert.equal(data().queue.length, 1);
});

test("a first frame arriving after a hide, a queue edit or private playback never consumes another row", async () => {
  await add(film);
  await visit();
  press("play");
  await tick();
  await tap("private-playback");
  await tap("play-best");
  assert.equal(plays.at(-1).options.onSourceOutcome, undefined);
  assert.equal(data().queue.length, 1);
  await visit();
  press("play");
  await tick();
  await tap("play-best");
  const { playbackQueue } = await import("./playbackQueue.ts");
  const edit = playbackQueue(list).read();
  assert.ok(edit.enqueue(edit.queue));
  const first = plays.at(-1);
  first.options.onSourceOutcome(first.url, { kind: "played" });
  assert.equal(data().queue.length, 2);
  await visit();
  press("play");
  await tick();
  await tap("play-best");
  const second = plays.at(-1);
  assert.equal(hiddenRecommendations().read().hide(film), true);
  second.options.onSourceOutcome(second.url, { kind: "played" });
  assert.equal(data().queue.length, 2);
});

test("a full queue rejects an entire playlist import, including when only one item would overflow", async () => {
  await add(film);
  await add(show, 1);
  await visit();
  saveAs("Sunday");
  const { playbackQueue } = await import("./playbackQueue.ts");
  const store = playbackQueue(list);
  const first = store.read();
  assert.equal(first.enqueue(Array(97).fill(first.queue[0])), true);
  const next = store.read(), before = raw();
  assert.equal(next.enqueue(next.lists[0].rows), false);
  assert.equal(raw(), before);
  assert.equal(next.enqueue([next.queue[0]]), true);
  assert.equal(data().queue.length, 100);
  assert.equal(store.read().enqueue([next.queue[0]], true), false);
  await visit();
  press("more");
  assert.equal(document.activeElement, button("play"));
  assert.match(queue().textContent, /Page 2 of 13/);
});

test("desktop verifies the selected file only on Play and spends a row only on advancing time for that session", async () => {
  const desktop = await import("./desktop.ts"), native = await import("./nativePlayer.ts");
  const previous = { fetch, origin: location.origin };
  const host = document.createElement("div");
  host.id = "player";
  host.classList.add("hidden");
  document.body.appendChild(host);
  const element = Object.getPrototypeOf(host);
  element.append = function (...nodes) { for (const node of nodes) this.appendChild(node); };
  element.replaceChildren = function (...nodes) { this.textContent = ""; this.append(...nodes); };
  const infoHash = "a".repeat(40), base = "http://127.0.0.1:49152";
  let creates = 0, progress, starts = 0;
  location.origin = "https://web.vortx.tv";
  globalThis.__TAURI__ = { core: { invoke: async command => {
    if (command === "server_base_url") return { base, contract: 1,
      methods: ["mpv_play", "mpv_stop", "mpv_seek_relative", "mpv_set_paused", "mpv_status"] };
    if (command === "mpv_play") return String(++starts);
    if (command === "mpv_status") return { state: "playing" };
  } }, event: { listen: async (_event, fn) => { progress = fn; return () => {}; } } };
  globalThis.fetch = async (url, init) => {
    if (url !== base + "/" + infoHash + "/create") return previous.fetch(url, init);
    creates++;
    const name = "Series.S01E02.1080p.mkv";
    const response = Response.json({ infoHash, files: [{ name, path: name, offset: 0, length: 100000 }] });
    Object.defineProperty(response, "url", { value: url });
    return response;
  };
  try {
    assert.equal(await desktop.primeTorrentServer(), true);
    streams = [{ infoHash: infoHash.toUpperCase(), fileIdx: 0, name: "Series 1080p" }];
    await add(show, 2);
    await visit();
    press("play");
    await tick();
    assert.equal(creates, 0);
    await tap("play-best");
    assert.equal(creates, 1);
    assert.equal(starts, 1);
    assert.equal(data().queue.length, 1);
    const report = (sessionId, positionMs) => progress({ payload: { sessionId, positionMs, durationMs: 100000 } });
    report("2", 1000);
    report("2", 2000);
    report("1", 5000);
    report("1", 5000);
    assert.equal(data().queue.length, 1);
    report("1", 6000);
    assert.equal(key(), undefined);
  } finally {
    await native.closeNative();
    delete globalThis.__TAURI__;
    delete element.append;
    delete element.replaceChildren;
    globalThis.fetch = previous.fetch;
    location.origin = previous.origin;
  }
});

test("a rejected history write leaves the item focused in Library with a useful message", async () => {
  await add(film);
  await visit();
  const count = requests.length;
  const push = history.pushState;
  try {
    history.pushState = () => { throw Error("unavailable"); };
    press("play");
  } finally {
    history.pushState = push;
  }
  assert.equal(document.activeElement, button("play"));
  assert.match(queue().querySelector('[role="status"]').textContent, /could not open/i);
  assert.equal(requests.length, count);
  assert.equal(data().queue.length, 1);
});

test("a withdrawn source cannot start from the queue even if private playback is turned on", async () => {
  await add(film);
  await visit();
  streams[0].withdrawn = true;
  press("play");
  await tick();
  assert.equal(action("play-best"), null, "withdrawn source is absent from the queue visit");
  await tap("private-playback");
  assert.equal(action("play-best"), null, "private mode cannot bring it back");
  assert.equal(plays.length, 0);
  assert.equal(data().queue.length, 1);
});

test("an explicit playback refusal on the only source prevents queueing", async () => {
  for (const change of [{ available: false }, { behaviorHints: { canPlay: false } }, { isPlayable: false }]) {
    streams = [{ url: "https://media.invalid/item", ...change }];
    await visit("#/detail/movie/tt31");
    assert.equal(action("queue-add"), null, JSON.stringify(change));
  }
});

test("a queued movie skips withdrawn and denied mirrors while retaining both allowed sources", async () => {
  streams = [{}, { withdrawn: true }, { permissions: { canPlay: false } }, {}].map((fields, index) => ({
    url: "https://media.invalid/movie/" + index + ".mp4",
    infoHash: "0123456789abcdef0123456789abcdef01234567", fileIdx: 0,
    title: "River 1080p", description: "English AAC", name: "[RD+] WEB-DL",
    behaviorHints: { filename: "River.mp4", bingeGroup: "movie" }, ...fields,
  }));
  await add(film);
  await visit();
  press("play");
  await tick();
  await tap("play-best");
  const opened = plays.at(-1);
  assert.deepEqual(opened.options.fallbacks, [streams[0].url, streams[3].url]);
  assert.equal(opened.options.browse.allowMiniPlayer, false);
  opened.options.onSourceOutcome(opened.url, { kind: "played" });
  assert.equal(raw(), null);
  await tap("play-best");
  assert.equal(plays.at(-1).options.browse.allowMiniPlayer, false);
});

for (const refusal of [{ available: false }, { permissions: { canPlay: false } }, { withdrawn: true },
  { resources: [{ name: "stream", types: ["movie"], idPrefixes: ["tt31"], isPlayable: false }, "meta"] }]) {
  test("the queue rechecks the provider before opening a saved title " + JSON.stringify(refusal), async () => {
    await add(film);
    await visit();
    const previous = list[0].manifest;
    try {
      requests = [];
      list[0].manifest = { ...previous, ...refusal };
      press("play");
      await tick();
      assert.equal(requests.some(request => request.path.includes("/meta/")), false);
      assert.equal(data().queue.length, 1);
      await visit("#/detail/movie/tt31");
      assert.equal(action("queue-add"), null);
    } finally {
      list[0].manifest = previous;
    }
  });
}

for (const [status, flags] of Object.entries({ withdrawn: { withdrawn: true }, denied: { permissions: { canPlay: false } }, ready: {} })) {
  test("a queued title checks an independent stream provider before lookup " + status, async () => {
    list.push({ transportUrl: "https://secondary.invalid/second/manifest.json",
      manifest: { name: "Second", id: "second", resources: ["stream"], ...flags } });
    try {
      select();
      await add(film);
      await visit();
      requests = [];
      press("play");
      await tick();
      assert.equal(requests.some(row => row.path.includes("/second/stream/")), status === "ready");
      assert.equal(requests.some(row => row.path.includes("/secret/stream/")), true);
      assert.equal(data().queue.length, 1);
    } finally {
      list.pop();
      select();
    }
  });
}
