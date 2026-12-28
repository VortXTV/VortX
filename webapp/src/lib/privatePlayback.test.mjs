import { afterEach, beforeEach, test } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { getEventListeners, setMaxListeners } from "node:events";
import { Storage, deferred } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

// Exercise Detail, the player, its controls and the real local stores as one flow.
// Only the media element, provider responses, native bridge and storage are fixtures.
const f = globalThis.privatePlaybackFixture = {};
const provider = "https://provider.invalid/manifest.json";
const installation = { transportUrl: provider, manifest: { id: "fixture", name: "Fixture", resources: ["stream"] } };
const movie = { id: "tt72", type: "movie", name: "Harbour" };
const series = { ...movie, type: "series", videos: [1, 2].map(episode => ({ id: "tt72:1:" + episode, season: 1, episode })) };
const stream = (file, changes = {}) => ({
  url: "https://media.invalid/" + file, name: "Usenet 1080p English",
  behaviorHints: { filename: "Harbour.1080p.English.mp4", bingeGroup: "A", videoSize: 1_200_000_000 },
  ...changes,
});
const fixture = "const f = globalThis.privatePlaybackFixture;";
const mocks = {
  "../lib/addon": fixture + `
    export const fetchMeta=async()=>f.meta, fetchSimilar=async()=>[], fetchSubtitles=async()=>[];
    export const fetchStreams=async(a,t,id,listing)=>{
      if (!a.length) return [];
      f.requests.push(id);
      const streams = listing?.refind ? await f.renewed : f.streams;
      return [{transportUrl:a[0].transportUrl, addonName:"Fixture", streams}];
    };`,
  "../lib/skip": fixture + "export const fetchSkipSegments=async()=>{f.timing++;return []};",
  "../lib/trailer": "export const resolveBackendTrailer=async()=>null, userTrailerLang=()=>'en';",
  "./board": "export const posterCard=()=>'';",
};
registerHooks({ resolve(specifier, context, next) {
  let code = context.parentURL?.endsWith("/views/detail.ts") && mocks[specifier];
  if (context.parentURL?.endsWith("/lib/player.ts") && specifier === "./store") {
    code = fixture + `import * as store from "${new URL("./store.ts", import.meta.url)}";
      export const {cwPosition,captureProgressAdmission}=store;
      export const recordProgress=(...args)=>{f.progress.push(args[1]);store.recordProgress(...args)};`;
  }
  return code ? { url: "data:text/javascript," + encodeURIComponent(code), shortCircuit: true } : next(specifier, context);
} });

globalThis.HTMLElement = class extends EventTarget {};
const dom = createFakeDom({ Base: HTMLElement, createElement: tag => {
  if (tag !== "video") return;
  const video = new dom.FakeElement("video");
  f.videos.push(video);
  return Object.assign(video, {
    currentTime: 0, duration: 1200, muted: false, volume: 1, readyState: 4, textTracks: [],
    videoWidth: 1920, videoHeight: 1080, playbackRate: 1, paused: true, ended: false, seeking: false,
    buffered: { length: 0 }, load() {}, canPlayType() { return ""; },
    play() { this.paused = false; event(this, "play"); return Promise.resolve(); },
    pause() { this.paused = true; event(this, "pause"); },
  });
} });
globalThis.document = dom.document;
document.documentElement.style = { setProperty() {}, removeProperty() {} };
globalThis.window = Object.assign(new EventTarget(), {
  setTimeout() { return 1; }, clearTimeout() {}, setInterval() { return 1; }, clearInterval() {},
});
// This one EventTarget stands in for the whole window, including real Detail and app listeners.
setMaxListeners(16, window);
globalThis.location = { hash: "#/", origin: "https://web.vortx.tv", href: "https://web.vortx.tv/" };
globalThis.localStorage = new Storage();
globalThis.sessionStorage = new Storage();
globalThis.fetch = async () => { f.outbound++; throw Error("Unexpected request"); };
localStorage.setItem("vortx.web.profiles.v1", JSON.stringify([{ id: "v", name: "Viewer", look: {} }]));
localStorage.setItem("vortx.web.activeProfile.v1", "v");
localStorage.setItem("vortx.web.addons.v1", JSON.stringify([provider]));
(await import("./vault.ts")).startSessionAuthority();
const { openDetail, closeDetail, handleDetailClick } = await import("../views/detail.ts");
const player = await import("./player.ts");
const desktop = await import("./desktop.ts");
const { playNative } = await import("./nativePlayer.ts");
const { speedChoice } = await import("./playbackSpeed.ts");
const store = await import("./store.ts");
const { activeProfile } = await import("./profiles.ts");
const { getSettings, updateSettings } = await import("./settings.ts");
const { webReleaseMemory } = await import("./usenetReleaseMemory.ts");
const detail = document.createElement("div"), host = document.createElement("div");
host.id = "player";
host.className = "hidden";
document.body.appendChild(detail);
document.body.appendChild(host);
const button = name => detail.querySelector(`[data-action="${name}"]`);
const video = () => host.querySelector("video");
const event = (node, type) => node.dispatchEvent(new FakeEvent(type));
const settle = () => new Promise(resolve => setImmediate(resolve));
const activate = async node => {
  assert.ok(node, "action rendered");
  node.focus();
  await handleDetailClick(node);
  await settle();
};
const toggle = () => activate(button("private-playback"));
async function open(meta = movie, rows = [stream("a")]) {
  f.meta = meta;
  f.streams = rows;
  await openDetail(detail, [installation], meta.type, meta.id);
  await settle();
}
function start(v = video()) {
  event(v, "loadedmetadata");
  event(v, "playing");
  return v;
}
function at(seconds, v = video()) {
  v.currentTime = seconds;
  event(v, "timeupdate");
}
function end(v = video()) {
  v.ended = true;
  v.currentTime = v.duration;
  event(v, "ended");
}
function watchWrites(t) {
  f.progress = []; f.sync = [];
  localStorage.writes.length = sessionStorage.writes.length = 0;
  const before = [...localStorage.values];
  const releases = ["recordFailure", "recordPlayed", "recordDead"].map(key => t.mock.method(webReleaseMemory, key));
  return () => {
    assert.deepEqual(f.progress, [], "never call the progress writer");
    assert.deepEqual(f.sync, [], "no progress or completion push");
    assert.deepEqual(releases.map(fn => fn.mock.callCount()), [0, 0, 0], "no release learning");
    assert.deepEqual([localStorage.writes, sessionStorage.writes], [[], []]);
    assert.deepEqual([...localStorage.values], before, "preserve previous choices and history");
  };
}
beforeEach(() => {
  Object.assign(f, { requests: [], progress: [], sync: [], renewed: [], videos: [], owner: 1, timing: 0, outbound: 0 });
  store.registerCwSyncPusher(hint => f.sync.push(hint), () => {
    const owner = f.owner;
    return () => owner === f.owner;
  });
  updateSettings({ timeLabelMode: "total", onlineSkipSuggestions: true, audioLang: "en" });
  store.recordProgress(movie, 101, 1200);
  f.profileListeners = getEventListeners(window, "vortx:profile-changed").length;
});
afterEach(() => {
  player.close(); closeDetail();
  delete activeProfile().kids;
  delete activeProfile().restricted;
  delete globalThis.__TAURI__;
  document.documentElement.classList.remove("tv");
  document.activeElement = document.body;
  document.hidden = false;
  assert.equal(f.outbound, 0);
  assert.equal(getEventListeners(window, "vortx:profile-changed").length, f.profileListeners);
});

test("private playback leaves resume, completion, release memory and sync untouched through a repaired direct source", async t => {
  await open(movie, [stream("a"), stream("b")]);
  const clean = watchWrites(t);
  assert.equal(store.cwPosition(movie.id), 101);
  assert.equal(button("private-playback")?.getAttribute("aria-pressed"), "false");
  await toggle();
  assert.equal(f.videos.length, 0);
  assert.deepEqual(f.requests, [movie.id]);
  assert.match(detail.textContent, /providers.*requests/i);
  await activate(button("play-best"));
  const original = start();
  assert.equal(original.currentTime, 101);
  assert.equal(original.disableRemotePlayback, true);
  assert.equal(original.getAttribute("x-webkit-airplay"), "deny");
  assert.match(host.textContent, /Private playback/);
  assert.match(host.querySelector('[data-action="close-player"]').getAttribute("aria-label"), /end private playback/i);
  at(405);
  original.error = { code: 4 };
  event(original, "error");
  await settle();
  const repaired = start();
  assert.notEqual(repaired, original);
  assert.equal(repaired.src, stream("b").url);
  assert.equal(repaired.currentTime, 405);
  assert.equal(repaired.disableRemotePlayback, true);
  assert.match(host.textContent, /Private playback/);
  at(500);
  end();
  player.close();
  end(original);
  await settle();
  clean();
  assert.equal(store.cwPosition(movie.id), 101);
  assert.equal(f.timing, 0);
  assert.equal(button("private-playback").getAttribute("aria-pressed"), "false");
  await activate(button("play-best"));
  const regular = start();
  assert.equal(regular.currentTime, 101);
  at(220);
  assert.deepEqual(f.progress, [220]);
  assert.equal(f.sync[0].entry.position, 220);
  assert.equal(webReleaseMemory.snapshot().verdict(stream("a")), "played");
  assert.doesNotMatch(host.textContent, /Private playback/);
});

for (const resolution of ["close", "discard", "replace", "subtitles", "info", "unarmed"]) {
  test("terminal failure offers the active local report before choosing a source · " + resolution, async () => {
    await open(movie, [stream("one", { name: "1080p English" })]);
    await activate(button("play-best"));
    const current = resolution === "discard" ? video() : start();
    const action = name => host.querySelector("[data-problem-" + name + "]");
    if (resolution !== "unarmed") {
      host.querySelector("#pl-settings-btn").click();
      action("open").click();
      action("start").click();
      action("mark").click();
      if (resolution === "subtitles") {
        host.querySelector("#pl-subs-btn").click();
        assert.ok(!host.querySelector("#pl-menu-subs").hidden);
      } else if (resolution === "info") {
        host.querySelector("#pl-settings-btn").click();
        host.querySelector('[data-action="player-info"]').click();
        assert.ok(host.querySelector(".pl-info"));
      }
    }
    current.error = { code: 4 };
    event(current, "error");
    event(current, "error");
    await settle();
    if (resolution !== "unarmed") {
      const report = action("report"), close = action("close");
      assert.match(report.textContent, /Mark 1/);
      assert.match(report.textContent, /Failed/);
      if (resolution === "replace") {
        await player.play(stream("new").url, movie.name, { item: movie });
        const next = video();
        close.click();
        assert.ok(next && next === video() && next !== current);
        assert.equal(report.textContent, "");
        return;
      }
      action(resolution === "discard" ? "discard" : "close").click();
      await settle();
      assert.equal(report.textContent, "");
    }
    assert.equal(player.isPlayerOpen(), false);
    assert.ok(button("play-stream"));
  });
}

test("private mode stays with a failed selection and explicit source choices, including the TV quality picker", async t => {
  document.documentElement.classList.add("tv");
  await open(movie, [stream("one", { name: "1080p English" })]);
  const clean = watchWrites(t);
  await toggle();
  assert.equal(document.activeElement, button("private-playback"));
  await activate(button("toggle-picker"));
  await activate(button("picker-tier"));
  await activate(button("play-variant"));
  const broken = video();
  broken.error = { code: 4 };
  event(broken, "error");
  await settle();
  assert.equal(player.isPlayerOpen(), false);
  assert.equal(button("private-playback").getAttribute("aria-pressed"), "true");
  assert.equal(document.activeElement, button("play-stream"));
  await activate(button("play-stream"));
  start(); at(405);
  host.querySelector("#pl-sources").click();
  await settle();
  assert.equal(button("private-playback").getAttribute("aria-pressed"), "true");
  await activate(button("play-stream"));
  assert.equal(start().currentTime, 405, "source switch keeps this private position");
  at(1160);
  document.hidden = true;
  event(document, "visibilitychange");
  player.close();
  clean();
  assert.equal(button("private-playback").getAttribute("aria-pressed"), "false");
});

test("private viewing covers one episode and excludes Next, neighbours, casting and saved controls", async t => {
  await open(series, [stream("file", { name: "1080p English" })]);
  await activate(button("open-episode"));
  assert.equal(speedChoice().save(1.25), true);
  t.after(() => speedChoice().save(null));
  const clean = watchWrites(t);
  await toggle();
  await activate(button("play-best"));
  const current = start();
  at(900);
  assert.equal(host.querySelector("#pl-next"), null);
  assert.equal(host.querySelector("#pl-browse"), null);
  assert.equal(host.querySelector("#pl-cast").disabled, true);
  assert.equal(host.querySelector("#pl-snap").hidden, true);
  host.querySelector("#pl-dur").click();
  assert.equal(getSettings().timeLabelMode, "total");
  assert.match(host.querySelector("#pl-dur").textContent, /^-/);
  current.volume = 0.4; event(current, "volumechange");
  host.querySelector("#pl-settings-btn").click();
  assert.equal(host.querySelector('[data-action="player-moment-add"]'), null);
  assert.equal(host.querySelector('[data-action="player-speed"][data-value="remember"]'), null);
  host.querySelector('[data-action="player-speed"][data-value="1.5"]').click();
  assert.equal(current.playbackRate, 1.5);
  assert.equal(speedChoice().normal, 1.25);
  host.querySelector('[data-action="player-aspect"][data-value="cover"]').click();
  assert.equal(current.style.objectFit, "cover");
  host.querySelector("#pl-settings-btn").click();
  host.querySelector("#pl-subs-btn").click();
  assert.equal(host.querySelector('[data-action="player-series-remember"]'), null);
  assert.equal(host.querySelector('[data-action="caption-style"]'), null);
  host.querySelector("#pl-subs-btn").click();
  document.body.dispatchEvent(keydown("n"));
  at(1170); end();
  await settle();
  clean();
  assert.deepEqual(f.requests, [series.videos[0].id]);
  assert.equal(f.videos.length, 1);
  player.close();
  await activate(button("close-episode"));
  await activate(detail.querySelectorAll('[data-action="open-episode"]').at(-1));
  assert.equal(button("private-playback").getAttribute("aria-pressed"), "false");
});

test("a private desktop selection cannot even ask the torrent server to check a file or use an external route", async () => {
  const calls = [];
  globalThis.__TAURI__ = { core: { invoke: async name => { calls.push(name); return "http://127.0.0.1:51234"; } } };
  assert.equal(await desktop.primeTorrentServer(), true);
  calls.length = 0;
  for (const row of [
    { name: "Torrent 1080p", infoHash: "a".repeat(40), fileIdx: 0 },
    stream("external", { externalUrl: "https://external.invalid/" }),
    stream("protected", { drm: true }),
    stream("programme", { live: true }),
  ]) {
    await open(movie, [row]);
    await toggle();
    await activate(button("play-best"));
    assert.equal(button("private-playback").getAttribute("aria-pressed"), "true");
    assert.match(detail.textContent, /choose a direct/i);
    assert.equal(f.videos.length, 0);
    assert.deepEqual(calls, []);
  }
  await open();
  await toggle();
  await activate(button("play-best"));
  assert.match(host.textContent, /Private playback/);
  assert.deepEqual(calls, []);
});

test("a private request passed straight to the desktop player cannot claim a file or start a session", async () => {
  const calls = [];
  globalThis.__TAURI__ = { core: { invoke: async name => { calls.push(name); return "http://127.0.0.1:51234"; } } };
  assert.equal(await desktop.primeTorrentServer(), true);
  calls.length = 0;
  const torrent = { infoHash: "b".repeat(40), fileIdx: 0 };
  assert.ok(desktop.torrentFile(torrent));
  await playNative(torrent, movie.name, { item: movie, privatePlayback: true,
    checkedFile: { permits() { calls.push("file"); return false; } } });
  assert.deepEqual(calls, []);
  assert.equal(player.isPlayerOpen(), false);
});

test("changing title, cancelling a private choice or a stale Detail action never arms another play", async () => {
  await open();
  await toggle();
  const stale = button("private-playback");
  await open({ ...movie, id: "tt73" });
  await handleDetailClick(stale);
  assert.equal(button("private-playback").getAttribute("aria-pressed"), "false");
  await toggle(); await toggle();
  await activate(button("play-best"));
  start(); at(210);
  assert.deepEqual(f.progress, [210]);
  player.close();
  activeProfile().kids = true;
  await open();
  assert.equal(button("private-playback"), null);
  delete activeProfile().kids;
  await open({ ...movie, live: true });
  assert.equal(button("private-playback"), null);
});

test("a detached private Watch cannot play or record the replacement movie", async t => {
  await open();
  await toggle();
  const stale = button("play-best");
  await open({ ...movie, id: "tt73" }, [stream("other")]);
  assert.equal(stale.isConnected, false);
  const clean = watchWrites(t);
  await handleDetailClick(stale);
  if (video()) { start(); at(600); player.close(); }
  clean();
  assert.equal(f.videos.length, 0);
  await activate(button("play-best"));
  assert.equal(start().src, stream("other").url);
  at(480);
  assert.deepEqual(f.progress, [480]);
});

test("a hidden Detail action cannot replace a private player with a recorded play", async t => {
  await open();
  const clean = watchWrites(t);
  await toggle();
  await activate(button("play-best"));
  const first = start();
  await handleDetailClick(button("play-best"));
  assert.equal(video(), first);
  at(450); end(); player.close();
  clean();
});

test("a page leaving before Play discards its unused private choice, even in the back cache", async () => {
  await open();
  await toggle();
  window.dispatchEvent(new Event("pagehide"));
  assert.equal(button("private-playback").getAttribute("aria-pressed"), "false");
  await activate(button("play-best"));
  start(); at(320);
  assert.deepEqual(f.progress, [320]);
});

for (const restriction of ["kids", "restricted"]) {
  test("direct private playback refuses a viewer marked " + restriction + " even without Detail", async t => {
    const clean = watchWrites(t);
    activeProfile()[restriction] = true;
    await player.play(stream("first").url, movie.name, { item: movie, privatePlayback: true });
    assert.equal(f.videos.length, 0);
    assert.equal(player.isPlayerOpen(), false);
    clean();
  });

  test("direct private playback ends when a viewer becomes " + restriction, async t => {
    const clean = watchWrites(t);
    await player.play(stream("first").url, movie.name, { item: movie, privatePlayback: true });
    const stale = start();
    activeProfile()[restriction] = true;
    window.dispatchEvent(new Event("vortx:profile-changed"));
    assert.equal(player.isPlayerOpen(), false);
    end(stale);
    clean();
  });
}

test("private direct playback checks ownership and does not acquire unsupported sources or unsafe fallback routes", async t => {
  const clean = watchWrites(t), url = stream("first").url;
  const privateOptions = { item: movie, privatePlayback: true };
  await player.play(url, movie.name, { ...privateOptions, live: true });
  await player.play(url, movie.name, { ...privateOptions, protection: null });
  await player.play(url, movie.name, { ...privateOptions, continuity: { current: () => false } });
  assert.equal(f.videos.length, 0);
  await player.play(url, movie.name, { ...privateOptions, fallbacks: [url, "magnet:unavailable"] });
  event(video(), "error");
  assert.equal(f.videos.length, 1);
  player.close();
  clean();
});

test("a private retry rejects a newly returned non-video route before handing it to the element", async t => {
  const clean = watchWrites(t), url = stream("first").url;
  let retries = 0, chooser = 0;
  await player.play(url, movie.name, {
    item: movie, privatePlayback: true, badSourceAutoRetry: () => true,
    sourceFacts: new Map([[url, { resolution: 1080, p2p: false }]]),
    continuity: { current: () => true, automatic: () => true, choose: () => chooser++ },
    usenetRecovery: { current: () => true, next: async () => { retries++; return stream("pack.nzb").url; } },
  });
  video().error = { code: 4 };
  event(video(), "error");
  await settle();
  assert.equal(retries, 1);
  assert.equal(chooser, 1);
  assert.equal(f.videos.length, 1);
  player.close();
  clean();
});

test("private playback rechecks its viewer after mounting before assigning the media URL", async t => {
  const clean = watchWrites(t);
  let checks = 0;
  await player.play(stream("first").url, movie.name, {
    item: movie, privatePlayback: true, continuity: { current: () => ++checks === 1 },
  });
  assert.ok(checks > 1);
  assert.equal(f.videos.some(v => v.src === stream("first").url), false);
  assert.equal(player.isPlayerOpen(), false);
  clean();
});

for (const reason of ["owner", "close", "pagehide"]) {
  test("a private retry cannot return after " + reason, async t => {
    const pending = deferred();
    await open();
    f.renewed = pending.promise;
    const clean = watchWrites(t);
    await toggle();
    await activate(button("play-best"));
    const old = video();
    old.error = { code: 4 };
    event(old, "error");
    await settle();
    assert.equal(f.requests.length, 2, "same provider is being refreshed");
    if (reason === "owner") {
      f.owner++;
      window.dispatchEvent(new Event("vortx:profile-changed"));
    } else if (reason === "close") player.close();
    else window.dispatchEvent(new Event("pagehide"));
    pending.resolve([stream("renewed")]);
    await settle();
    end(old);
    assert.equal(f.videos.length, 1);
    assert.equal(player.isPlayerOpen(), false);
    clean();
  });
}

test("direct private play never calls write observers, even on fallback, late metadata or a close over credits", async t => {
  const clean = watchWrites(t), callbacks = [];
  const urls = [stream("first").url, stream("second").url];
  const options = { privatePlayback: true, item: movie, fallbacks: urls, startSeconds: 185,
    onSourceOutcome: () => callbacks.push("learn"), onPrepareNextEpisode: () => callbacks.push("prepare"),
    onNextEpisode: () => callbacks.push("next"), receiverEligible: () => true };
  await player.play(urls[0], movie.name, options);
  options.privatePlayback = false;
  const first = video();
  event(first, "error");
  const second = start();
  assert.notEqual(second, first);
  assert.equal(second.currentTime, 185);
  assert.equal(second.disableRemotePlayback, true);
  at(670); at(1160);
  player.close();
  start(first); end(first); end(second);
  assert.deepEqual(callbacks, []);
  clean();
  await player.play(urls[0], movie.name, { item: movie });
  start(); at(230);
  assert.deepEqual(f.progress, [230]);
});

test("private playback clears the visible and spoken start record without repainting the source list", async () => {
  await open(movie, [stream("recent.mp4", { name: "Film 1080p English H264 AAC" })]);
  await activate(button("play-best"));
  start();
  at(210);
  player.close();
  await settle();
  await activate(button("toggle-sources"));
  const row = button("play-stream");
  const visible = shown => {
    assert.equal(button("play-stream"), row);
    assert.equal(row.textContent.includes("Last to start here"), shown);
    assert.equal(row.getAttribute("aria-label").includes("Last to start here"), shown);
  };
  visible(true);
  await toggle();
  visible(false);
  await toggle();
  visible(true);
});

test("private links stay redacted when other pages are expanded on demand", async () => {
  updateSettings({ useAddonOrder: true });
  const rows = Array.from({ length: 85 }, (_, n) => ({
    name: "[RD+] 1080p WEB-DL H264 AAC", url: "https://media.invalid/" + n + ".mp4",
    infoHash: "cd".repeat(20), fileIdx: 2,
  }));
  await open(movie, rows);
  await activate(button("toggle-sources"));
  const expand = () => activate(button("source-alternatives"));
  const item = () => detail.querySelector('.stream[data-index="40"]');
  await expand();
  await activate(item());
  start();
  at(210);
  player.close();
  await settle();
  await expand();
  await toggle();
  await expand();
  assert.doesNotMatch(item().textContent + item().getAttribute("aria-label"), /Last to start/);
  await toggle();
  assert.match(item().textContent, /Last to start/);
});

for (const before of [true, false]) test("private playback hides prior Usenet badges and reasons, private first = " + before, async () => {
  const rows = [stream("started.mp4"), stream("failed.mp4")];
  webReleaseMemory.recordPlayed(rows[0]);
  webReleaseMemory.recordDead(rows[1]);
  await open(movie, rows);
  if (before) await toggle();
  await activate(button("toggle-sources"));
  const buttons = () => [...detail.querySelectorAll('[data-action="play-stream"]')];
  const original = buttons();
  assert.equal(original.length, 2);
  if (!before) await toggle();
  for (const row of original) {
    assert.doesNotMatch(row.textContent + row.getAttribute("aria-label"), /Played fine|Unavailable|Ranked last after failed/);
  }
  await toggle();
  for (const [index, row] of original.entries()) {
    assert.equal(buttons()[index], row);
    assert.match(row.textContent, /Played fine|Unavailable/);
    assert.match(row.getAttribute("aria-label"), /Played fine|Unavailable/);
  }
});

test("private series shuffle keeps the exact chosen episode out of progress, history, sync and release memory", async t => {
  await open(series, [stream("file", { name: "1080p English" })]);
  const clean = watchWrites(t);
  const shuffle = name => detail.querySelector('[data-shuffle="' + name + '"]');
  shuffle("toggle").click();
  shuffle("private").click();
  const code = shuffle("open").textContent.match(/S1 E([12])/);
  assert.ok(code);
  assert.deepEqual(f.requests, []);
  shuffle("open").click();
  await settle();
  assert.ok(!video());
  assert.deepEqual(f.requests, ["tt72:1:" + code[1]]);
  assert.equal(button("private-playback").getAttribute("aria-pressed"), "true");
  await activate(button("play-best"));
  const current = start();
  assert.equal(current.disableRemotePlayback, true);
  assert.equal(host.querySelector("#pl-next"), null);
  assert.equal(host.querySelector("#pl-browse"), null);
  at(600); at(1190); end();
  await settle();
  player.close();
  clean();
});

test("More offers Save for offline only for a clear, current, non-private same-site file after its first picture", async () => {
  globalThis.isSecureContext = true;
  globalThis.indexedDB = {open() { throw Error("unexpected save"); }};
  try {
    const url = location.origin + "/media/harbour.mp4";
    await open(movie, [{url}]);
    await activate(button("play-best"));
    const live = video();
    live.currentSrc = live.src;
    assert.ok(host.querySelector("#pl-offline")?.hidden);
    start(live);
    await new Promise(resolve => setTimeout(resolve, 0));
    host.querySelector("#pl-settings-btn").click();
    assert.equal(host.querySelector("#pl-offline").hidden, false);
    assert.equal(host.querySelector("#pl-offline").textContent, "Save for offline");
    player.close();
    await toggle();
    await activate(button("play-best"));
    video().currentSrc = video().src;
    start(); await settle();
    assert.equal(host.querySelector("#pl-offline"), null);
  } finally {
    delete globalThis.isSecureContext;
    delete globalThis.indexedDB;
  }
});
