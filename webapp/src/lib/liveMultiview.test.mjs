import test, { afterEach, beforeEach } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

// Run the real Live page, viewer checks, provider reader and TV navigation.
// Only the media decoder, network and platform events are synthetic.
const players = [], reads = [], videos = [], calls = [], alarms = new Map();
let timeout = 0, supported = true, respond, metas, addon, pick, headers, responseUrl;
class Hls {
  static Events = { MEDIA_ATTACHED: "attached", ERROR: "error", KEY_LOADING: "key",
    LEVEL_LOADED: "level", MANIFEST_PARSED: "parsed" };
  static isSupported() { return supported; }
  listeners = new Map();
  constructor(config) { this.config = config; players.push(this); }
  on(key, callback) { this.listeners.set(key, callback); }
  fire(key, value) { this.listeners.get(key)?.(key, value); }
  loadSource(url) { this.url = url; }
  attachMedia(video) { this.media = video; this.fire("attached"); }
  destroy() { this.destroyed = true; }
}
globalThis.wallDecoder = Hls;
registerHooks({ resolve(specifier, context, next) {
  if (specifier.endsWith(".css")) return { url: "data:text/javascript,", shortCircuit: true };
  if (specifier === "hls.js" && context.parentURL?.endsWith("/views/liveMultiview.ts")) return { url: "data:text/javascript," + encodeURIComponent(`
    export default globalThis.wallDecoder;
    export class LoadStats { loading = {}; buffering = {}; parsing = {}; loaded = 0; retry = 0; }
  `), shortCircuit: true };
  if (context.parentURL?.endsWith("/tvnav.ts") && ["./player", "./playerControls"].includes(specifier)) {
    const stub = "export const isPlayerOpen=()=>false, dismissPlayerSurface=()=>false, close=()=>{}, hidePlayerControls=()=>false;";
    return { url: "data:text/javascript," + encodeURIComponent(stub), shortCircuit: true };
  }
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL)
    return { url: new URL(specifier + ".ts", context.parentURL).href, shortCircuit: true };
  return next(specifier, context);
} });
globalThis.HTMLElement = class extends EventTarget {};
const dom = createFakeDom({ Base: HTMLElement, createElement(tag) {
  if (tag !== "video") return;
  let muted = false;
  const movie = new dom.FakeElement("video");
  Object.defineProperty(movie, "muted", {
    get: () => muted,
    set(value) {
      muted = value;
      if (!value) assert.equal(videos.filter(item => !item.muted).length, 1, "mute all before transferring audio");
    },
  });
  Object.assign(movie, { readyState: 4, videoWidth: 640, videoHeight: 360, mediaKeys: null, paused: true,
    pause() { this.paused = true; }, play() { this.paused = false; calls.push(this); return Promise.resolve(); }, load() {} });
  videos.push(movie);
  return movie;
} });
globalThis.document = dom.document;
document.querySelector = selector => document.documentElement.querySelector(selector);
document.querySelectorAll = selector => document.documentElement.querySelectorAll(selector);
document.documentElement.style = { setProperty() {}, removeProperty() {} };
const host = document.body.appendChild(document.createElement("main"));
host.id = "main";
const saved = new Map(), selected = "vortx.web.activeProfile.v1", roster = "vortx.web.profiles.v1";
globalThis.localStorage = {
  getItem: key => saved.get(key) ?? null, setItem: (key, value) => saved.set(key, value), removeItem: key => saved.delete(key),
};
globalThis.sessionStorage = { getItem: () => null };
globalThis.CSS = { escape: String };
globalThis.window = Object.assign(new EventTarget(), { webOS: {}, localStorage,
  setTimeout(fn) { alarms.set(++timeout, fn); return timeout; }, clearTimeout(id) { alarms.delete(id); },
  setInterval() { return 1; }, clearInterval() {} });
globalThis.location = { hash: "#/live", href: "https://app.example/", origin: "https://app.example" };
globalThis.requestAnimationFrame = () => 0;
globalThis.getComputedStyle = () => ({ visibility: "visible" });
globalThis.MutationObserver = class { observe() {} disconnect() {} };
const connection = new EventTarget();
Object.defineProperty(globalThis, "navigator", { configurable: true, value: {
  hardwareConcurrency: 8, deviceMemory: 8, onLine: true, userAgent: "webOS", connection,
} });
const { startSessionAuthority } = await import("./vault.ts");
startSessionAuthority();
const { initTvPlatform, controllerNavigate } = await import("./tvnav.ts");
const { renderLive, loadLive } = await import("../views/live.ts");
initTvPlatform();
const settle = () => new Promise(resolve => setImmediate(resolve));
const find = selector => document.querySelector(selector);
const all = selector => [...document.querySelectorAll(selector)];
const act = name => '[data-wall="' + name + '"]';
const pane = index => act("pane") + '[data-index="' + index + '"]';
const opener = '[data-action="live-multiview"]';
const modal = "#live-multiview";
const key = (name, data) => {
  const event = keydown(name, data);
  document.activeElement.dispatchEvent(event);
  return event;
};
function click(selector) {
  const node = typeof selector === "string" ? find(selector) : selector;
  assert.ok(node && !node.disabled && !node.closest("[hidden]"), "available " + selector);
  node.focus();
  node.click();
  return node;
}
const stream = (id, extra = {}) => ({ url: "https://media.example/live/" + id + ".m3u8", ...extra });
const channel = (id, name, extra = {}) => ({ type: "tv", id, name, ...extra });
const trigger = (node, type) => node.dispatchEvent(new FakeEvent(type));
const ready = video => trigger(video, "playing");
async function open(guide = false, providers = [addon]) {
  saved.set("vortx.web.addons.v1", JSON.stringify(providers.map(a => a.transportUrl)));
  renderLive(host, providers);
  await loadLive(providers);
  if (guide) click('[data-action="live-view"][data-view="guide"]');
  const button = click(opener);
  await settle();
  assert.ok(find(modal));
  return button;
}
async function play(index, id) {
  if (!find(act("play"))) click(pane(index));
  const choice = all(act("play")).find(button => button.textContent.includes(id));
  assert.ok(choice, "listed " + id);
  click(choice);
  await settle();
}
function allow(n) {
  click(act("limit"));
  click(act("confirm") + '[data-limit="' + n + '"]');
}
beforeEach(() => {
  location.hash = "#/live";
  supported = true;
  headers = {};
  responseUrl = undefined;
  document.hidden = false;
  navigator.hardwareConcurrency = 8;
  navigator.onLine = true;
  connection.saveData = false;
  saved.clear();
  saved.set(roster, JSON.stringify([{ id: "one", name: "Owner", look: {} }, { id: "two", name: "Guest", look: {} }]));
  saved.set(selected, "one");
  addon = { transportUrl: "https://live.example/private-fixture/manifest.json", manifest: {
    id: "linear", name: "Fixture", resources: ["catalog", "meta", "stream"], catalogs: [{ type: "tv", id: "live" }],
  } };
  metas = [channel("a", "Arena"), channel("b", "Books"), channel("c", "Culture"), channel("d", "Dance")];
  respond = id => ({ streams: [stream(id)] });
  globalThis.fetch = async (raw, init = {}) => {
    const url = new URL(raw);
    if (url.pathname.includes("/catalog/")) return Response.json({ metas });
    if (url.pathname.includes("/meta/")) return Response.json({ meta: { videos: [] } });
    const id = url.pathname.match(/\/stream\/tv\/(.*)\.json$/)?.[1];
    if (!id) throw Error("Unexpected fixture request");
    reads.push({ url, init, id });
    const reply = await respond(id);
    return Object.defineProperty(Response.json(reply, { headers }), "url", { value: responseUrl ?? url.href });
  };
});
afterEach(() => {
  renderLive(host, []);
  document.activeElement = document.body;
  for (const array of [reads, videos, players, calls]) array.length = 0;
  alarms.clear();
});

test("Live opens two empty panes and never requests a stream on focus, layout, limit or search", async () => {
  metas.push(channel("sport", "Event", { type: "sport" }), channel("b", "Different"), channel("no", "Denied", { isLive: false }),
    channel("cmd://fixture", "Secret"), channel("locked", "Locked", { behaviorHints: { drm: true } }));
  const button = await open(true);
  assert.equal(find(modal).getAttribute("aria-modal"), "true");
  assert.equal(all(act("pane")).filter(node => !node.closest("[hidden]")).length, 2);
  click(act("four"));
  assert.equal(all(act("pane")).filter(node => !node.closest("[hidden]")).length, 4);
  allow(4);
  click(pane(1));
  assert.equal(all(act("play")).length, 3);
  const input = find("#multiview-search");
  input.focus();
  input.value = "cul";
  trigger(input, "input");
  assert.equal(all(act("play")).length, 1);
  assert.match(find(act("play")).textContent, /Culture/);
  find(act("play")).focus();
  assert.doesNotMatch(find(modal).innerHTML, /private-fixture|live\.example|cmd:|Secret/);
  key("1");
  assert.ok(find("#live-number").hidden);
  key("Unidentified", { keyCode: 461 });
  assert.equal(find(act("play")), null);
  assert.ok(document.activeElement === find(pane(1)));
  key("Unidentified", { keyCode: 10009, repeat: true });
  assert.ok(find(modal));
  assert.equal(controllerNavigate("back"), true);
  assert.equal(find(modal), null);
  assert.ok(document.activeElement === button);
  assert.deepEqual(reads, []);
});

test("only Play starts one exact installed source, no storage writes or concurrent load by default", async () => {
  await open();
  const before = [...saved];
  await play(0, "Arena");
  assert.deepEqual(reads.map(r => r.id), ["a"]);
  assert.equal(reads[0].url.href, "https://live.example/private-fixture/stream/tv/a.json");
  for (const [key, value] of Object.entries({ credentials: "omit", cache: "no-store", referrerPolicy: "no-referrer", redirect: "error" }))
    assert.equal(reads[0].init[key], value);
  assert.equal(players.length, 1);
  assert.equal(calls.length, 1);
  assert.equal(videos[0].muted, true);
  ready(videos[0]);
  assert.match(find(pane(0)).textContent, /Live/);
  await play(1, "Books");
  assert.equal(players.length, 1);
  assert.equal(reads.length, 1);
  assert.match(find(modal).textContent, /limit/i);
  assert.deepEqual([...saved], before);
});

test("four panes, a single audio owner, resize, swap and nested Back without another request", async () => {
  await open();
  click(act("four"));
  allow(4);
  for (const [index, name] of ["Arena", "Books", "Culture", "Dance"].entries()) {
    await play(index, name);
    ready(videos[index]);
    click(pane(index));
    assert.deepEqual(videos.filter(video => !video.muted), [videos[index]]);
  }
  click(act("swap"));
  assert.match(find(pane(0)).textContent, /Dance/);
  assert.ok(videos.every(v => v.muted));
  click(act("two"));
  assert.equal(players.filter(p => !p.destroyed).length, 4, "shrinking never drops active panes by surprise");
  click(act("expand"));
  assert.equal(all(act("pane")).filter(node => !node.closest("[hidden]")).length, 1);
  key("Escape");
  assert.equal(all(act("pane")).filter(node => !node.closest("[hidden]")).length, 4);
  click(act("remove"));
  assert.ok(players[3].destroyed);
  click(pane(2));
  click(act("remove"));
  click(pane(3));
  click(act("remove"));
  click(act("two"));
  click(act("larger"));
  assert.equal(find(".multiview-grid").getAttribute("data-large"), "true");
  assert.equal(reads.length, 4);
  key("Escape");
  assert.equal(find(modal), null);
  assert.ok(players.every(p => p.destroyed));
  assert.ok(videos.every(v => v.muted && v.paused));
});

test("cancelled selections, late media events and an old error cannot transfer onto a replacement", async () => {
  await open();
  respond = id => id === "a" ? new Promise(resolve => { pick = resolve; }) : { streams: [stream(id)] };
  await play(0, "Arena");
  click(act("replace"));
  await play(0, "Books");
  assert.ok(reads[0].init.signal.aborted);
  pick({ streams: [stream("a")] });
  await settle();
  assert.equal(players.length, 1);
  assert.equal(players[0].url, stream("b").url);
  ready(videos[0]);
  click(pane(0));
  click(act("replace"));
  await play(0, "Culture");
  ready(videos[1]);
  click(pane(0));
  assert.ok(players[0].destroyed && videos[0].muted && !videos[1].muted);
  ready(videos[0]);
  players[0].fire("error", { fatal: true });
  assert.ok(!players[1].destroyed && !videos[1].muted);
  assert.match(find(pane(0)).textContent, /Culture/);
  assert.equal(reads.length, 3);
});

test("the tightest manifest, station, response, stream and device caps win before another decoder starts", async () => {
  for (const level of ["manifest", "station", "envelope", "stream", "hardware", "saveData"]) {
    navigator.hardwareConcurrency = level === "hardware" ? 2 : 8;
    connection.saveData = level === "saveData";
    addon.manifest.maxConnections = level === "manifest" ? 1 : 4;
    metas[0].behaviorHints = level === "station" ? { maxStreams: 1 } : {};
    respond = id => ({ ...(level === "envelope" ? { maxConcurrentStreams: 1 } : {}),
      streams: [stream(id, level === "stream" ? { behaviorHints: { concurrentStreamLimit: 1 } } : {})] });
    await open();
    if (!["hardware", "saveData"].includes(level)) allow(2);
    await play(0, "Arena");
    ready(videos.at(-1));
    const count = reads.length;
    await play(1, "Books");
    assert.equal(reads.length, count, level);
    assert.equal(players.filter(p => !p.destroyed).length, 1, level);
    renderLive(host, []);
  }
});

test("a strict second response cannot mount another decoder and an unavailable channel retries only on request", async () => {
  await open();
  allow(2);
  respond = id => ({ streams: [stream(id, id === "b" ? { maxConnections: 1 } : {})] });
  await play(0, "Arena");
  ready(videos[0]);
  await play(1, "Books");
  assert.equal(players.length, 1);
  assert.match(find(modal).textContent, /limit/i);
  assert.ok(!players[0].destroyed);
  click(pane(0));
  click(act("remove"));
  click(pane(1));
  click(act("retry"));
  await settle();
  ready(videos[1]);
  trigger(videos[1], "encrypted");
  assert.ok(players[1].destroyed);
  assert.ok(videos[1].muted);
  assert.match(find(pane(1)).textContent, /protected|unsupported/i);
  assert.equal(reads.length, 3);
});

test("closed, backgrounded and superseded visits release active and pending panes", async () => {
  for (const event of ["visibilitychange", "pagehide", "hashchange", "vortx:profile-changed", "vortx:addons-changed", "storage", "render"]) {
    location.hash = "#/live";
    document.hidden = false;
    saved.set(selected, "one");
    await open();
    await play(0, "Arena");
    const video = videos.at(-1), current = players.at(-1);
    ready(video);
    click(pane(0));
    assert.equal(video.muted, false);
    if (event === "visibilitychange") { document.hidden = true; trigger(document, event); }
    else if (event === "render") renderLive(host, []);
    else {
      if (event === "hashchange") location.hash = "#/detail/tv/a";
      if (event === "storage") saved.set(selected, "two");
      window.dispatchEvent(Object.assign(new Event(event), { key: selected }));
    }
    assert.equal(find(modal), null, event);
    assert.ok(current.destroyed && video.paused && video.muted, event);
  }
  saved.set(selected, "one");
  await open();
  respond = () => new Promise(resolve => { pick = resolve; });
  await play(0, "Arena");
  saved.set(selected, "two");
  pick({ streams: [stream("a")] });
  await settle();
  assert.equal(players.filter(p => !p.destroyed).length, 0);
  assert.equal(find(modal), null);
});

test("unsupported decoders and offline devices degrade without streaming or raw provider messages", async () => {
  supported = false;
  await open();
  if (!find(modal).textContent.match(/unsupported|not available|unavailable/i)) await play(0, "Arena");
  assert.match(find(modal).textContent, /unsupported|not available|unavailable/i);
  assert.equal(reads.length, 0);
  assert.equal(players.length, 0);
  renderLive(host, []);
  supported = true;
  navigator.onLine = false;
  await open();
  if (!find(modal).textContent.match(/offline/i)) await play(0, "Arena");
  assert.match(find(modal).textContent, /offline/i);
  assert.equal(reads.length, 0);
});

test("a live row needs positive direct evidence, clear transport, and no other route or rights conflict", async () => {
  const { directLive } = await import("./liveMultiview.ts");
  const positive = stream("a", { behaviorHints: { isLive: true, notWebReady: false, drmFree: true }, sourceType: "direct" });
  assert.equal(directLive(positive)?.href, positive.url);
  assert.equal(directLive(stream("b"))?.href, stream("b").url);
  for (const url of ["https://127.0.0.1/live.m3u8", "https://[::1]/live.m3u8", "https://home.local/a.m3u8",
    "https://media.example:8080/live.m3u8", "https://u:p@media.example/live.m3u8", "file:///live.m3u8",
    "https://media.example/movie.mp4", "https://media.example/live.m3u8#fragment", "http://media.example/live.m3u8",
    "https://debrid.example/stream.m3u8", "https://media.example/command/start.m3u8", "https://media.example/foo.m3u8?url=http://localhost",
    "https://media.example/tor%72ent/foo.m3u8"]) assert.equal(directLive({ url }), undefined, url);
  for (const extra of [{ fileIdx: 0 }, { infoHash: null }, { sources: [] }, { proxyHeaders: {} }, { ytId: "id" }, { command: "play" },
    { externalUrl: "" }, { sourceType: "cached" }, { name: "[RD+] Live" }, { name: "Torrent" }, { name: "real-debrid" },
    { name: "Usenet" }, { nzbUrl: "https://example.org/file" }, { drm: true }, { rights: { protected: true } },
    { behaviorHints: { notWebReady: true } }, { behaviorHints: { isLive: false } }, { behaviorHints: { licenseUri: "key" } },
    { behaviorHints: { drmFree: false } }, { behaviorHints: { vortx: { fileIdx: 0 } } }])
    assert.equal(directLive(stream("a", extra)), undefined, JSON.stringify(extra));
});

test("hidden or unsupported channels and protected response envelopes never mount", async () => {
  metas = [channel("a", "Arena"), channel("b", "Books", { maxConnections: 0 })];
  await open();
  click(pane(0));
  assert.equal(all(act("play")).length, 1);
  respond = () => ({ drm: true, streams: [stream("a")] });
  await play(0, "Arena");
  assert.equal(players.length, 0);
  respond = () => ({ streams: [stream("a", { drm: true }), stream("a")] });
  click(act("retry"));
  await settle();
  assert.equal(players.length, 0, "a contradictory duplicate cannot re-authorise the URL");
  respond = () => ({ streams: [stream("a", { infoHash: "bad" }), stream("also", { behaviorHints: { proxyHeaders: {} } })] });
  click(act("retry"));
  await settle();
  assert.equal(players.length, 0);
  assert.doesNotMatch(find(modal).textContent, /https:|media\.example|private-fixture/);
});

async function request(player, type, url, body, init = {}) {
  const reads = [], results = [];
  globalThis.fetch = async (raw, options) => {
    reads.push({ raw, options });
    return Object.defineProperty(new Response(body, { headers }), "url", { value: String(raw) });
  };
  const reader = new player.config.loader(player.config);
  reader.load({ type, url, responseType: type === "media-fragment" ? "arraybuffer" : "text", ...init },
    { timeout: 5000, loadPolicy: { maxLoadTimeMs: 5000 } },
    { onSuccess: response => results.push(response), onError: () => results.push(null),
      onTimeout: () => results.push(null), onProgress: () => {} });
  await settle();
  return { reads, results, reader };
}
const playlist = "#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXT-X-MEDIA-SEQUENCE:100\n#EXTINF:6,\none.ts\n#EXTINF:6,\ntwo.ts\n";
const directory = "https://media.example/live/";

test("only clear, current live HLS reaches the decoder, without redirects, credentials, spontaneous reads or keys", async () => {
  await open();
  await play(0, "Arena");
  const player = players[0];
  assert.equal(player.config.emeEnabled, false);
  const read = await request(player, "manifest", player.url, playlist);
  assert.equal(read.results[0].data, playlist);
  assert.equal(read.reads.length, 1);
  for (const [key, value] of Object.entries({ credentials: "omit", cache: "no-store", referrerPolicy: "no-referrer", redirect: "error" }))
    assert.equal(read.reads[0].options[key], value);
  const bytes = new Uint8Array(188 * 3);
  bytes[0] = bytes[188] = bytes[376] = 0x47;
  const chunk = await request(player, "media-fragment", directory + "one.ts", bytes);
  assert.deepEqual(new Uint8Array(chunk.results[0].data), bytes);
  key("Escape");
  assert.equal((await request(player, "manifest", player.url, playlist)).reads.length, 0);
});

test("encrypted, VOD, non-HLS, unexpected origins and undeclared segment loads are denied", async () => {
  for (const [kind, path, body, count] of [
    ["manifest", "", playlist + "#EXT-X-ENDLIST\n", 1],
    ["manifest", "", playlist + '#EXT-X-KEY:METHOD=AES-128,URI="key"\n', 1],
    ["manifest", "", playlist + '#EXT-X-SESSION-KEY:METHOD=SAMPLE-AES,URI="key"\n', 1],
    ["manifest", "", playlist.replace("two.ts", "http://localhost/two.ts"), 1],
    ["manifest", "", "#EXTM3U\n#EXTINF:6,\nfile.mp4", 1],
    ["manifest", "", "unrelated", 1], ["key", directory + "key", "key", 0],
    ["media-fragment", "https://localhost/one.ts", "bad", 0],
    ["media-fragment", "https://cdn.example/one.ts", "bad", 0],
    ["media-fragment", directory + "unknown.ts", "bad", 0],
  ]) {
    // Re-use a mounted decoder with a fresh loader guard on each play.
    const fetchAddon = globalThis.fetch;
    await open();
    await play(0, "Arena");
    const player = players.at(-1);
    const result = await request(player, kind, path || player.url, body);
    assert.equal(result.reads.length, count, path || body);
    assert.ok(!result.results.some(Boolean), "no bytes passed for " + (path || body));
    assert.ok(player.destroyed, "invalid media retires the pane");
    renderLive(host, []);
    globalThis.fetch = fetchAddon;
  }
});

test("a stalled start is bounded, decoder failures leave peer panes available and no error retries by itself", async () => {
  await open();
  allow(2);
  await play(0, "Arena");
  ready(videos[0]);
  await play(1, "Books");
  for (const fn of [...alarms.values()]) fn();
  assert.ok(!players[0].destroyed && players[1].destroyed);
  assert.equal(reads.length, 2);
  click(act("retry"));
  await settle();
  players[2].fire("error", { fatal: true, type: "mediaError", details: "private-fixture" });
  assert.ok(players[2].destroyed && !players[0].destroyed);
  assert.equal(reads.length, 3);
  assert.doesNotMatch(find(modal).textContent, /private-fixture/);
});

test("one reserved pane per station and resolved media identity, even under delayed duplicate actions", async () => {
  await open();
  allow(2);
  respond = () => ({ streams: [stream("same")] });
  click(pane(0));
  const button = click(find(act("play")));
  button.click();
  await settle();
  assert.equal(reads.length, 1);
  click(pane(1));
  assert.ok(!all(act("play")).some(row => row.textContent.includes("Arena") && !row.disabled));
  await play(1, "Books");
  assert.equal(players.length, 1);
  assert.match(find(modal).textContent, /already|duplicate/i);
});

test("a catalogue hide in another tab retires the whole wall and hidden stations never appear on reopen", async () => {
  await open();
  key("Escape");
  const action = name => '[data-action="live-' + name + '"]';
  click(action("organise"));
  click(action("list-channels") + '[data-index="0"]');
  click(action("list-toggle") + '[data-index="0"]');
  click(action("apply-list"));
  const keyName = [...saved.keys()].find(k => k.startsWith("vortx.live.lineup."));
  assert.ok(keyName);
  click(opener);
  click(pane(0));
  assert.doesNotMatch(find(modal).textContent, /Arena/);
  await play(0, "Books");
  ready(videos[0]);
  saved.delete(keyName);
  window.dispatchEvent(Object.assign(new Event("storage"), { key: keyName }));
  assert.equal(find(modal), null);
  assert.ok(players[0].destroyed);
});

test("a protected profile cannot open a wall or receive a retired viewer's pending response", async () => {
  await open();
  respond = () => new Promise(resolve => { pick = resolve; });
  await play(0, "Arena");
  saved.set(roster, JSON.stringify([{ id: "one", name: "One", kids: true, look: {} }]));
  pick({ streams: [stream("a")] });
  await settle();
  assert.equal(find(modal), null);
  assert.equal(players.length, 0);
  renderLive(host, [addon]);
  await loadLive([addon]);
  assert.equal(find(opener), null);
  assert.equal(reads.length, 1);
});

test("mid-session provider reversals and reduced network capacity never increase concurrency", async () => {
  await open();
  allow(2);
  await play(0, "Arena");
  await play(1, "Books");
  assert.equal(players.length, 2);
  addon.manifest.maxConcurrentStreams = 1;
  window.dispatchEvent(new Event("online"));
  assert.equal(players.filter(p => !p.destroyed).length, 1);
  addon.manifest.maxConcurrentStreams = 0;
  window.dispatchEvent(new Event("online"));
  assert.equal(players.filter(p => !p.destroyed).length, 0);
  assert.equal(reads.length, 2);
});

test("data saver and offline changes stop excess streams with no auto-resume, including a pending synchronised start", async () => {
  await open();
  allow(2);
  await play(0, "Arena");
  ready(videos[0]);
  click(pane(0));
  respond = () => new Promise(resolve => { pick = resolve; });
  await play(1, "Books");
  connection.saveData = true;
  connection.dispatchEvent(new Event("change"));
  assert.equal(reads[1].init.signal.aborted, true);
  pick({ streams: [stream("b")] });
  await settle();
  assert.equal(players.length, 1);
  assert.ok(!players[0].destroyed);
  navigator.onLine = false;
  window.dispatchEvent(new Event("offline"));
  assert.ok(players[0].destroyed);
  assert.match(find(modal).textContent, /offline/i);
  navigator.onLine = true;
  window.dispatchEvent(new Event("online"));
  assert.equal(reads.length, 2);
  assert.equal(players.length, 1);
});

test("a selected pane never leaves a different pane audible, including while changing the layout or waiting", async () => {
  await open();
  await play(0, "Arena");
  ready(videos[0]);
  click(pane(0));
  click(pane(1));
  assert.equal(videos[0].muted, true);
  key("Escape");
  click(pane(0));
  click(act("four"));
  assert.equal(videos[0].muted, true);
  click(pane(0));
  trigger(videos[0], "waiting");
  assert.equal(videos[0].muted, true);
  ready(videos[0]);
  assert.equal(videos[0].muted, true);
});

test("source permissions cannot be smuggled inside hints, rights or contradictory identity declarations", async () => {
  const { directLive } = await import("./liveMultiview.ts");
  for (const extra of [
    { rights: { multiview: false } }, { rights: { allowed: false } },
    { behaviorHints: { rights: { sourceType: "debrid" } } }, { behaviorHints: { behaviorHints: { proxy: {} } } },
    { rights: { command: "start" } }, { rights: { headers: { Authorization: "fixture" } } },
    { behaviorHints: { limits: { infoHash: "unsafe" } } }, { name: "DRM protected" },
  ]) assert.equal(directLive(stream("a", extra)), undefined, JSON.stringify(extra));
  await open();
  respond = () => ({ id: "b", type: "tv", streams: [stream("a")] });
  await play(0, "Arena");
  assert.equal(players.length, 0);
});

test("a muted stream cannot race the viewer's first audio selection after loading, even with concurrent delayed starts", async () => {
  await open();
  allow(2);
  respond = id => id === "a" ? new Promise(resolve => { pick = resolve; }) : { streams: [stream(id)] };
  await play(0, "Arena");
  await play(1, "Books");
  ready(videos[0]);
  click(pane(1));
  assert.equal(videos[0].muted, false);
  pick({ streams: [stream("a")] });
  await settle();
  ready(videos[1]);
  assert.equal(videos[0].muted, false);
  assert.equal(videos[1].muted, true);
  assert.match(find("#multiview-selection").textContent, /2/);
  assert.ok(document.activeElement === find(pane(1)));
});

test("a master playlist admits only published same-origin variants and each live refresh revokes expired segments", async () => {
  await open();
  await play(0, "Arena");
  const player = players[0];
  const master = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=800000\none.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=2000000\ntwo.m3u8\n";
  assert.equal((await request(player, "manifest", player.url, master)).results[0].data, master);
  assert.equal((await request(player, "level", directory + "one.m3u8", playlist)).results[0].data, playlist);
  const next = playlist.replace("one.ts", "three.ts");
  assert.equal((await request(player, "level", directory + "one.m3u8", next)).results[0].data, next);
  assert.equal((await request(player, "media-fragment", directory + "one.ts", new Uint8Array(188))).reads.length, 0);
  assert.ok(player.destroyed);
});

test("exposed provider headers cap the whole session before another stream read", async () => {
  for (const header of ["x-max-connections", "x-max-streams", "x-max-concurrent-streams", "x-stream-limit"]) {
    headers = { [header]: "1" };
    await open();
    allow(2);
    await play(0, "Arena");
    const count = reads.length;
    assert.ok(!players.at(-1)?.destroyed);
    headers = {};
    await play(1, "Books");
    assert.equal(reads.length, count, header);
    renderLive(host, []);
  }
});

test("stricter playlist and segment headers immediately enforce the smaller budget", async () => {
  const fetchAddon = globalThis.fetch;
  for (const kind of ["manifest", "media-fragment"]) {
    globalThis.fetch = fetchAddon;
    headers = {};
    await open();
    allow(2);
    await play(0, "Arena");
    await play(1, "Books");
    const first = players.at(-2), second = players.at(-1);
    if (kind === "media-fragment") await request(first, "manifest", first.url, playlist);
    headers = { "x-stream-limit": "1", "x-max-streams": "3" };
    const url = kind === "manifest" ? first.url : directory + "one.ts";
    await request(first, kind, url, kind === "manifest" ? playlist : new Uint8Array(188));
    assert.ok(second.destroyed && !first.destroyed, kind);
    renderLive(host, []);
  }
});

test("a per-request redirect, oversized playlist and ambiguous limit all fail closed", async () => {
  const savedFetch = globalThis.fetch;
  for (const cause of ["redirect", "oversize", "malformed"]) {
    globalThis.fetch = savedFetch;
    await open();
    await play(0, "Arena");
    const player = players.at(-1);
    globalThis.fetch = async url => Object.defineProperties(new Response(playlist, { headers:
      cause === "oversize" ? { "content-length": "2000000" } : cause === "malformed" ? { "x-max-streams": "1,4" } : {}
    }), { url: { value: url }, redirected: { value: cause === "redirect" } });
    let accepted = false;
    const loader = new player.config.loader(player.config);
    loader.load({ type: "manifest", responseType: "text", url: player.url }, { loadPolicy: { maxLoadTimeMs: 5000 } },
      { onSuccess() { accepted = true; } });
    await settle();
    assert.ok(player.destroyed && !accepted, cause);
    renderLive(host, []);
  }
});

test("the installed HLS parser receives the live rendition through the production loader, exactly once", async t => {
  // Exercise the library's actual loader contract and playlist parser without a browser media sink.
  globalThis.self = globalThis;
  globalThis.MediaSource = class { static isTypeSupported() { return true; } };
  window.location = location;
  t.after(() => { delete globalThis.self; delete globalThis.MediaSource; delete window.location; });
  const hls = await import("hls.js");
  const { mountWallMedia } = await import("./liveMultiviewMedia.ts");
  const url = new URL(stream("a").url);
  const seen = [], outcomes = [];
  globalThis.fetch = async raw => {
    seen.push(raw);
    return Object.defineProperty(new Response(playlist), "url", { value: raw });
  };
  const cancel = new AbortController();
  t.after(() => cancel.abort());
  class Parser extends hls.default {
    constructor(config) {
      super({ ...config, autoStartLoad: false });
      this.on(hls.default.Events.MANIFEST_PARSED, (_, data) => outcomes.push(data.levels.length));
      this.on(hls.default.Events.LEVEL_LOADED, (_, { details }) => outcomes.push(details.live, details.fragments.length));
      this.on(hls.default.Events.ERROR, (_, data) => outcomes.push(data.details));
    }
    attachMedia() {}
  }
  mountWallMedia({ ...hls, default: Parser }, {}, url, cancel.signal, () => !cancel.signal.aborted,
    reason => outcomes.push(reason), n => outcomes.push(n));
  await settle();
  assert.deepEqual(seen, [url.href]);
  assert.deepEqual(outcomes, [1, true, 2]);
});

test("the session abort signal cancels a pending playlist fetch independently of browser decoder disposal", async () => {
  await open();
  await play(0, "Arena");
  const player = players[0];
  let answer, signal, delivered = false;
  globalThis.fetch = (_url, options) => new Promise(resolve => { answer = resolve; signal = options.signal; });
  const reader = new player.config.loader(player.config);
  void reader.load({ type: "manifest", url: player.url, responseType: "text" }, { loadPolicy: { maxLoadTimeMs: 2000 } },
    { onSuccess() { delivered = true; } });
  key("Escape");
  const aborted = signal.aborted;
  answer(Object.defineProperty(new Response(playlist), "url", { value: player.url }));
  await settle();
  assert.equal(aborted, true);
  assert.equal(delivered, false);
});

test("a provider-wide route conflict or wrong stream response origin cannot supply a Multiview channel", async () => {
  for (const extra of [{ infoHash: "blocked" }, { sourceType: "debrid" }, { behaviorHints: { proxyHeaders: {} } },
    { rights: { allowMultiview: false } }, { headers: { Cookie: "fixture" } }, { peerId: "foreign" }, { wrongOrigin: true }]) {
    responseUrl = extra.wrongOrigin ? "https://unexpected.example/a.json" : undefined;
    respond = () => ({ ...extra, streams: [stream("a")] });
    await open();
    await play(0, "Arena");
    assert.equal(players.length, 0, JSON.stringify(extra));
    renderLive(host, []);
  }
});

test("a fresh provider limit can withdraw active capacity even when that reply has no eligible rows", async () => {
  await open();
  allow(2);
  await play(0, "Arena");
  ready(videos[0]);
  headers = { "x-max-concurrent-streams": "0" };
  respond = () => ({ streams: [] });
  await play(1, "Books");
  assert.ok(players[0].destroyed);
  assert.ok(videos.every(v => v.muted));
});

test("a network failure stays retryable and never exposes provider details or masquerades as protection", async () => {
  await open();
  respond = async () => { throw Error("private-fixture"); };
  await play(0, "Arena");
  assert.doesNotMatch(find(pane(0)).textContent, /protected|private-fixture/);
  assert.match(find(pane(0)).textContent, /connection|unavailable/i);
  respond = () => ({ streams: [stream("a")] });
  click(act("retry"));
  await settle();
  assert.equal(players.length, 1);
});

test("raw movie references and zero-length fake live windows cannot be used as HLS renditions", async () => {
  for (const text of [playlist.replace("one.ts", "movie.mp4"), playlist.replaceAll("EXTINF:6", "EXTINF:0")]) {
    const savedFetch = globalThis.fetch;
    await open();
    await play(0, "Arena");
    const player = players.at(-1);
    const result = await request(player, "manifest", player.url, text);
    assert.ok(player.destroyed && !result.results.some(Boolean), text);
    renderLive(host, []);
    globalThis.fetch = savedFetch;
  }
});

test("a zero connection budget in a provider envelope retires older panes, including when no sources remain", async () => {
  await open();
  allow(2);
  await play(0, "Arena");
  ready(videos[0]);
  respond = () => ({ limits: { max_connections: 0 }, streams: [] });
  await play(1, "Books");
  assert.ok(players[0].destroyed);
  assert.equal(players.length, 1);
});

test("a playlist suffix cannot turn a control query into a media request", async () => {
  const { directLive } = await import("./liveMultiview.ts");
  for (const suffix of ["?action=add", "?operation=start", "?op=save", "?url=local", "?file=movie.mp4", "?%61ction=run"])
    assert.equal(directLive({ url: stream("a").url + suffix }), undefined, suffix);
});

test("account and installation limits include in-use connections, whether reported at root or under user_info", async () => {
  for (const limits of [
    { user_info: { max_connections: "1", active_cons: "0" } },
    { user_info: { max_connections: "3", active_cons: "2" } },
    { max_connections: 2, active_connections: 1 },
    { max_connections: 3, userInfo: { activeConnections: 2 } },
  ]) {
    const base = addon.manifest;
    addon.manifest = { ...base, ...limits };
    await open();
    allow(2);
    const count = reads.length;
    await play(0, "Arena");
    await play(1, "Books");
    assert.equal(reads.length, count + 1, JSON.stringify(limits));
    assert.equal(players.filter(p => !p.destroyed).length, 1);
    renderLive(host, []);
    addon.manifest = base;
  }
});

test("malformed or exhausted active connections cannot reserve a decoder", async () => {
  for (const active_cons of ["2", "19", "-1", true, "n/a", null, 1.2]) {
    addon.manifest.user_info = { max_connections: "2", active_cons };
    await open();
    click(pane(0));
    assert.equal(all(act("play")).length, 0, String(active_cons));
    key("Escape");
    key("Escape");
  }
  assert.equal(reads.length, 0);
});

test("a newly stricter response row retires all excess decoders before another timer or poll", async () => {
  await open();
  click(act("four"));
  allow(3);
  await play(0, "Arena");
  await play(1, "Books");
  assert.equal(players.length, 2);
  respond = id => ({ streams: [stream(id, { maxStreams: 1 })] });
  await play(2, "Culture");
  assert.ok(!players[0].destroyed && players[1].destroyed);
  assert.equal(players.length, 2);
});

test("the original JSON response cannot erase a rights veto or stricter maximum with duplicate fields", async () => {
  for (const extra of ['"drm":true,"drm":false', '"maxConnections":0,"maxConnections":4',
    '"behaviorHints":{"drm":true,"\\u0064rm":false}']) {
    const savedFetch = globalThis.fetch;
    await open();
    globalThis.fetch = async url => Object.defineProperty(new Response(
      '{"streams":[{"url":"https://media.example/live/a.m3u8",' + extra + '}]}'), "url", { value: String(url) });
    await play(0, "Arena");
    assert.equal(players.length, 0, extra);
    renderLive(host, []);
    globalThis.fetch = savedFetch;
  }
});

test("audio-only, incomplete and protected media cannot claim a ready pane or own sound", async () => {
  for (const fields of [{ videoWidth: 0 }, { videoHeight: 0 }, { readyState: 1 }, { mediaKeys: {} }]) {
    await open();
    await play(0, "Arena");
    const video = Object.assign(videos.at(-1), fields);
    ready(video);
    assert.ok(players.at(-1).destroyed && video.paused && video.muted);
    assert.match(find(pane(0)).textContent, /unsupported/i);
    renderLive(host, []);
  }
});

test("pending catalogue limits count before the first provider responds", async () => {
  metas[0].maxStreams = 1;
  respond = id => id === "a" ? new Promise(resolve => { pick = resolve; }) : { streams: [stream(id)] };
  await open();
  allow(2);
  await play(0, "Arena");
  await play(1, "Books");
  pick({ streams: [stream("a")] });
  await settle();
  assert.deepEqual(reads.map(r => r.id), ["a"]);
  assert.deepEqual(players.map(p => p.url), [stream("a").url]);
});

test("archive, time-shift and video-on-demand locators cannot start an extra stream", async () => {
  const { directLive } = await import("./liveMultiview.ts");
  for (const folder of ["catchup", "catch-up", "timeshift", "time_shift", "vod", "archive", "replay"])
    assert.equal(directLive({ url: "https://media.example/" + folder + "/now.m3u8" }), undefined, folder);
  for (const key of ["start", "utc", "timeshift", "catchup"])
    assert.equal(directLive({ url: stream("a").url + "?" + key + "=100" }), undefined, key);
});

test("zero connection ceiling on a valid media route revokes all provider attempts before the old one can continue", async () => {
  await open();
  allow(2);
  await play(0, "Arena");
  respond = id => ({ streams: [stream(id, { maxConnections: 0 })] });
  await play(1, "Books");
  assert.ok(players[0].destroyed);
  assert.equal(players.length, 1);
});

test("only a positive, matching live stream envelope may authorize a response row", async () => {
  for (const fields of [{ live: false }, { canPlay: false }, { rights: { canPlay: false } }, { error: "No rights" },
    { download: true }, { cmd: "play" }, { channel_id: "b" }, { videoId: "b" }, { channelType: "movie" },
    { url: stream("b").url }, { permissions: { play: false } }]) {
    respond = () => ({ ...fields, streams: [stream("a")] });
    await open();
    await play(0, "Arena");
    assert.equal(players.length, 0, Object.keys(fields).join(","));
    renderLive(host, []);
  }
  respond = () => ({ type: "tv", channelId: "a", live: true, rights: { canPlay: true }, cacheMaxAge: 30, streams: [stream("a")] });
  await open();
  await play(0, "Arena");
  assert.equal(players.length, 1);
});

test("a protected stream cannot reappear as a second signed copy of the same media", async () => {
  for (const alias of ["a", "%61"]) {
    respond = () => ({ streams: [
      { url: directory + "a.m3u8?sig=first", drm: true },
      { url: directory + alias + ".m3u8?sig=second" },
    ] });
    await open();
    await play(0, "Arena");
    assert.equal(players.length, 0);
    renderLive(host, []);
  }
});

test("a catalogue, installation or malformed duplicate can veto a channel before a source request", async () => {
  const fetchAddon = globalThis.fetch;
  const denied = async label => {
    await open();
    click(pane(0));
    assert.equal(all(act("play")).length, 0, label);
    assert.equal(reads.length, 0);
    renderLive(host, []);
  };
  for (const veto of [{ hidden: true }, { blocked: true }, { copyProtected: true }, { isVisible: false },
    { permissions: { allowPlayback: false } }, { behaviorHints: { permissions: { canMultiview: false } } },
    { rights: { isAvailable: false } }, { regionBlocked: true }, { maxConnections: 0 }]) {
    metas = [channel("a", "Arena"), { id: "a", type: "tv", ...veto }];
    await denied(JSON.stringify(veto));
    metas = [channel("a", "Arena")];
    globalThis.fetch = async () => Response.json({ ...veto, metas });
    await denied("envelope " + JSON.stringify(veto));
    globalThis.fetch = fetchAddon;
  }
  for (const name of ["catalog", "stream"]) {
    addon.manifest.resources.push({ name, permissions: { play: false } });
    await denied(name);
    addon.manifest.resources.pop();
  }
  addon.permissions = { allowPlayback: false };
  await denied("installation");
  delete addon.permissions;
  globalThis.fetch = async () => new Response('{"blocked":true,"blocked":false,"metas":' + JSON.stringify(metas) + '}');
  await denied("duplicate catalogue claims");
});

test("manual and reviewed manifest loads retain only the restrictions for their own installation", async () => {
  const { loadAddon, manifestRecordingDenied } = await import("./addon.ts");
  const fetchAddon = globalThis.fetch;
  const address = "https://live.example/manifest.json";
  for (const review of [undefined, { id: "linear", signal: new AbortController().signal }]) {
    for (const [fields, playable, recordable] of [
      [{ "X-Allow-Multiview": "false" }, false, true],
      [{ "X-No-Recording": "true" }, true, false],
      [{ "X-DRM": "true" }, false, false],
      [{}, true, true],
    ]) {
      const original = addon.manifest;
      globalThis.fetch = async () => Response.json(original, { headers: fields });
      addon = await loadAddon(address, review);
      assert.deepEqual(addon.manifest, original);
      globalThis.fetch = fetchAddon;
      await open();
      click(pane(0));
      assert.equal(!!find(act("play")), playable, JSON.stringify(fields));
      assert.equal(manifestRecordingDenied(addon.manifest), !recordable);
      renderLive(host, []);
    }
  }
});

const refusals = [
  { "X-Allow-Playback": "false" }, { "X-Allow-Multiview": "false" }, { "X-Blocked": "true" },
  { "X-DRM": "true" }, { "X-Visible": "false" }, { "X-Copy-Protected": "true" },
  { "X-Encrypted": "true" }, { "X-Playback-Allowed": "true, false" },
];
test("catalogue and stream response headers reject blocked, protected or invisible sources", async () => {
  const fetchAddon = globalThis.fetch;
  for (const fields of refusals) {
    globalThis.fetch = async () => Response.json({ metas }, { headers: fields });
    await open();
    click(pane(0));
    assert.equal(all(act("play")).length, 0, JSON.stringify(fields));
    renderLive(host, []);
    globalThis.fetch = fetchAddon;
    headers = fields;
    await open();
    await play(0, "Arena");
    assert.equal(players.length, 0, JSON.stringify(fields));
    renderLive(host, []);
  }
});

test("each manifest, refreshed playlist and segment applies playback rights before passing any bytes", async () => {
  const fetchAddon = globalThis.fetch;
  for (const kind of ["manifest", "level", "media-fragment"]) for (const fields of refusals) {
    globalThis.fetch = fetchAddon;
    headers = {};
    await open();
    await play(0, "Arena");
    const player = players.at(-1);
    if (kind !== "manifest") await request(player, "manifest", player.url, playlist);
    headers = fields;
    const segment = kind === "media-fragment";
    const result = await request(player, kind, segment ? directory + "one.ts" : player.url, segment ? new Uint8Array(188) : playlist);
    assert.ok(!result.results.some(Boolean) && player.destroyed, kind + JSON.stringify(fields));
    renderLive(host, []);
  }
});

test("recording-only refusals preserve ordinary clear Multiview playback", async () => {
  headers = { "X-No-Recording": "true", "X-Allow-Recording": "false", "X-Allow-Playback": "true" };
  const fields = { noRecording: true, permissions: { allowRecording: false, allowPlayback: true } };
  Object.assign(addon.manifest, fields);
  Object.assign(metas[0], fields);
  respond = id => ({ ...fields, streams: [stream(id, { behaviorHints: fields, rights: { canRecord: false } })] });
  await open();
  await play(0, "Arena");
  assert.equal(players.length, 1);
  const player = players[0];
  assert.equal((await request(player, "manifest", player.url, playlist)).results[0].data, playlist);
  const result = await request(player, "media-fragment", directory + "one.ts", new Uint8Array(188));
  assert.equal(result.results[0].data.byteLength, 188);
});

test("an unusable or failed stream reply can still revoke a provider's remaining connections", async () => {
  const fetchAddon = globalThis.fetch;
  for (const [data, status = 200, fields = {}] of [
    [{ error: "unavailable", maxConnections: 0 }],
    [{ streams: [{ url: "http://media.example/unavailable", maxConnections: 0 }] }],
    [{ streams: [{ blocked: true, limits: { maxStreams: 0 } }] }],
    [{ streams: [null, { url: false, permissions: { maxConnections: 0 } }] }],
    [{ error: "denied", maxConnections: 0 }, 403],
    [{ error: "denied", maxConnections: 0 }, 403, { "X-Max-Connections": "1" }],
    [null, 429, { "X-Max-Connections": "0" }],
  ]) {
    globalThis.fetch = fetchAddon;
    await open();
    allow(2);
    await play(0, "Arena");
    const first = players.at(-1);
    globalThis.fetch = async raw => Object.defineProperty(Response.json(data, { status, headers: fields }), "url", { value: String(raw) });
    await play(1, "Books");
    assert.ok(first.destroyed && videos.every(video => video.muted), JSON.stringify(data));
    renderLive(host, []);
  }
});

test("one catalogue's channel veto stays local while the provider's connection limit is shared", async () => {
  addon.manifest.catalogs.push({ type: "tv", id: "other" });
  for (const [fields, count] of [[{ allowMultiview: false }, 1], [{ maxConnections: 0 }, 0]]) {
    // This case isolates catalogue scope. The separate /meta/ reads do not veto either station.
    globalThis.fetch = async raw => Response.json(String(raw).includes("/meta/") ? {} :
      String(raw).includes("/other.json") ? { metas: [channel("b", "Books")] } :
        { metas: [channel("a", "Arena")], ...fields });
    await open();
    click(pane(0));
    assert.equal(all(act("play")).length, count, JSON.stringify(fields));
    if (count) assert.match(find(act("play")).textContent, /Books/);
    renderLive(host, []);
  }
  assert.equal(reads.length, 0);
});

test("a stream or media refusal retires just the selected channel when no provider cap changed", async () => {
  await open();
  allow(2);
  await play(0, "Arena");
  headers = { "X-Blocked": "true" };
  await play(1, "Books");
  assert.equal(players.length, 1);
  assert.ok(!players[0].destroyed);
  headers = {};
  click(act("retry"));
  await settle();
  headers = { "X-Copy-Protected": "true" };
  await request(players[1], "manifest", players[1].url, playlist);
  assert.ok(!players[0].destroyed && players[1].destroyed);
});

test("a changed installation cannot supply more media while the wall waits for its next device check", async () => {
  await open();
  await play(0, "Arena");
  const player = players[0];
  assert.ok((await request(player, "manifest", player.url, playlist)).results[0]);
  addon.manifest.permissions = { allowMultiview: false };
  const result = await request(player, "media-fragment", directory + "one.ts", new Uint8Array(188));
  assert.equal(result.reads.length, 0);
  assert.ok(player.destroyed);
});

test("a newly withdrawn stream resource leaves other eligible stations playing", async () => {
  await open();
  allow(2);
  await play(0, "Arena");
  await play(1, "Books");
  addon.manifest.resources.push({ name: "stream", idPrefixes: ["b"], hidden: true });
  window.dispatchEvent(new Event("online"));
  assert.ok(players[1].destroyed && !players[0].destroyed);
});

test("the channel picker rechecks visibility on Web, desktop and both TV packages", async t => {
  const { isTvPlatform } = await import("./tvnav.ts");
  const { isDesktop } = await import("./desktop.ts");
  const { webOS } = window, { userAgent } = navigator, { origin } = location;
  t.after(() => {
    window.webOS = webOS;
    navigator.userAgent = userAgent;
    location.origin = origin;
    delete globalThis.__TAURI__;
  });
  delete window.webOS;
  for (const platform of ["browser", "desktop", "Tizen", "webOS"]) {
    navigator.userAgent = platform;
    location.origin = platform === "desktop" ? "https://web.vortx.tv" : origin;
    if (platform === "desktop") globalThis.__TAURI__ = { core: { invoke() { assert.fail("no native side effects"); } } };
    else delete globalThis.__TAURI__;
    assert.equal(isTvPlatform(), ["Tizen", "webOS"].includes(platform));
    assert.equal(isDesktop(), platform === "desktop");
    await open();
    addon.manifest.resources.push({ name: "stream", idPrefixes: ["a"], isHidden: true });
    click(pane(0));
    assert.doesNotMatch(find(modal).textContent, /Arena/, platform);
    await play(0, "Books");
    assert.equal(players.at(-1).url, stream("b").url);
    addon.manifest.resources.pop();
    renderLive(host, []);
  }
  assert.deepEqual(reads.map(item => item.id), ["b", "b", "b", "b"]);
});

test("the guide's existing metadata read can withdraw a station without making an extra request", async () => {
  const fetchAddon = globalThis.fetch;
  for (const [body, fields, playable] of [
    [{ permissions: { allowPlayback: false } }, {}, false],
    [{ meta: { type: "tv", id: "a", isHidden: true } }, {}, false],
    [{}, { "X-Allow-Multiview": "false" }, false],
    [{}, { "X-No-Recording": "true" }, true],
  ]) {
    metas = [channel("a", "Arena")];
    let metadata = 0;
    globalThis.fetch = async (raw, init) => {
      if (!String(raw).includes("/meta/")) return fetchAddon(raw, init);
      metadata++;
      return Object.defineProperty(Response.json({ meta: { type: "tv", id: "a" }, ...body }, { headers: fields }),
        "url", { value: String(raw) });
    };
    await open(true);
    click(pane(0));
    assert.equal(metadata, 1);
    assert.equal(!!find(act("play")), playable, JSON.stringify([body, fields]));
    assert.equal(reads.length, 0);
    renderLive(host, []);
  }
});

test("guide restrictions apply before a complete schedule, including refusals on failed reads", async () => {
  const fetchAddon = globalThis.fetch;
  for (const [status, body, headers, allowed] of [
    [403, "", { "X-Allow-Multiview": "false" }, false],
    [403, "", { "X-Max-Connections": "0" }, false],
    [403, '{"permissions":{"allowMultiview":false}}', {}, false],
    [200, "{}", { "X-Allow-Playback": "false" }, false],
    [200, '{"allowMultiview":false}', {}, false],
    [200, '{"allowMultiview":false,"allowMultiview":true,"meta":{"id":"a","type":"tv"}}', {}, false],
    [200, "{}", { "X-Allow-Recording": "false" }, true],
    [200, "{}", {}, true],
  ]) {
    metas = [channel("a", "Arena")];
    globalThis.fetch = async (raw, init) => {
      if (!String(raw).includes("/meta/")) return fetchAddon(raw, init);
      return Object.defineProperty(new Response(body, { status, headers }), "url", { value: String(raw) });
    };
    await open(true);
    click(pane(0));
    assert.equal(!!find(act("play")), allowed, JSON.stringify([status, body, headers]));
    renderLive(host, []);
  }
});

test("an unsuccessful later catalogue page can withdraw a previously available channel", async () => {
  const fetchAddon = globalThis.fetch;
  addon.manifest.catalogs[0].extraSupported = ["skip"];
  for (const rejected of [
    () => new Response("unavailable", { status: 503, headers: { "X-Blocked": "true" } }),
    () => Response.json({ error: "denied", maxConnections: 0 }, { status: 403 }),
    () => Response.json({ allowMultiview: false }),
  ]) {
    globalThis.fetch = fetchAddon;
    await open();
    key("Escape");
    globalThis.fetch = async () => rejected();
    click('[data-action="live-more"]');
    await settle();
    click(opener);
    click(pane(0));
    assert.equal(all(act("play")).length, 0);
    renderLive(host, []);
  }
  assert.equal(reads.length, 0);
});

test("Multiview reads only the projected station under a lock and retires it on a lock change", async () => {
  const { liveLocks, LIVE_LOCKS_KEY } = await import("./liveLocks.ts");
  const { channelsFrom } = await import("./liveGuide.ts");
  const [first] = channelsFrom([{ addonBase: addon.transportUrl, items: metas }]);
  const edit = liveLocks().editor(addon.transportUrl, "a".repeat(64), () => true);
  edit.toggle(first);
  assert.equal(edit.review()(), true);
  await open();
  click(pane(0));
  assert.ok(!all(act("play")).some(button => button.textContent.includes("Arena")));
  await play(0, "Books");
  assert.deepEqual(reads.map(r => r.id), ["b"]);
  assert.equal(calls.length, 1);
  saved.delete(LIVE_LOCKS_KEY);
  window.dispatchEvent(Object.assign(new Event("storage"), { key: LIVE_LOCKS_KEY }));
  assert.equal(find(modal), null);
  assert.equal(players[0].destroyed, true);
});

test("multiview caps only the current viewer’s local audio and never unmutes another pane", async () => {
  await open();
  const { viewerLocal } = await import("./viewerLocal.ts");
  const { key } = viewerLocal("night-sound");
  const set = ceiling => saved.set(key, JSON.stringify({ enabled: false, start: 1320, end: 420, ceiling, codecs: 0 }));
  set(45);
  await play(0, "Arena");
  videos[0].volume = 1;
  ready(videos[0]);
  click(pane(0));
  assert.equal(videos[0].muted, false);
  assert.equal(videos[0].volume, .45);
  set(20);
  window.dispatchEvent(Object.assign(new Event("storage"), { key }));
  assert.equal(videos[0].volume, .2);
  set(100);
  window.dispatchEvent(Object.assign(new Event("storage"), { key }));
  assert.equal(videos[0].volume, .2);
});
