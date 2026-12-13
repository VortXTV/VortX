import { test, mock } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { existsSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { createFakeDom } from "./fixtures/fakeDom.mjs";

// The web next episode: its sources are found ahead of time when the player asks (never opening a link), used at
// once when the viewer moves on, and its automatic pick follows the source being watched. Real detail rendering,
// ranking and actions; only transport, storage and the video sink are fixtures.
const mocks = {
  "../lib/addon": `export const fetchMeta=(a,t,id)=>globalThis.detailFixture.meta(id);
    export const fetchStreams=(a,t,id)=>globalThis.detailFixture.fetchStreams(id);
    export const fetchSimilar=async()=>[]; export const fetchSubtitles=async()=>[];`,
  "../lib/player": `export const play=async(url,title,options)=>{globalThis.detailFixture.token++;globalThis.detailFixture.played.push({url,title,options});};
    export const currentPlayToken=()=>globalThis.detailFixture.token; export const setSkipSegments=()=>{};
    export const close=()=>{globalThis.detailFixture.token++;globalThis.detailFixture.closed+=1;}; export const isPlayerOpen=()=>false;`,
  "../lib/desktop": `export const isDesktop=()=>false; export const nativePlaybackOwned=()=>false;`,
  "../lib/nativePlayer": `export const playNative=async()=>{}; export const releaseNative=()=>{};`,
  "../lib/store": `export const cwPosition=()=>0; export const cwProgress=()=>0; export const cwResumeId=()=>null;
    export const inLibrary=()=>false; export const toggleLibrary=()=>{};
    export const hasNativeAccountProjection=()=>false; export const canEditAccountWatchlist=()=>false;
    export const inAccountWatchlist=()=>false; export const setAccountWatchlist=()=>false;`,
  "../lib/settings": `const base={useAddonOrder:true,hideWords:"",requireWords:"",safetyFilter:"off",audioLang:"en",preferredQuality:0};
    export const getSettings=()=>({...base,...(globalThis.detailSettings??{})});
    export const updateSettings=(patch)=>{globalThis.detailSettings={...(globalThis.detailSettings??{}),...patch};};`,
  "../lib/trailer": `export const resolveBackendTrailer=async()=>null; export const userTrailerLang=()=>"en";`,
  "../lib/skip": `export const fetchSkipSegments=async()=>[];`,
  "./board": `export const posterCard=()=>"";`,
};
registerHooks({ resolve(specifier, context, next) {
  if (context.parentURL?.endsWith("/views/detail.ts") && mocks[specifier]) {
    return { url: `data:text/javascript,${encodeURIComponent(mocks[specifier])}`, shortCircuit: true };
  }
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
    const url = new URL(specifier + ".ts", context.parentURL);
    if (existsSync(fileURLToPath(url))) return { url: url.href, shortCircuit: true };
  }
  return next(specifier, context);
} });
globalThis.HTMLElement = class extends EventTarget {};
const dom = createFakeDom({ Base: globalThis.HTMLElement });
globalThis.document = dom.document;
// Preparing an episode must never open a link: no request leaves except the add-on stream listing (a fixture).
globalThis.fetch = async (url) => { throw new Error(`a request left the page: ${url}`); };
const { openDetail, closeDetail, handleDetailClick } = await import("../views/detail.ts");
const { close: closePlayer } = await import(`data:text/javascript,${encodeURIComponent(mocks["../lib/player"])}`);
const flush = () => new Promise((resolve) => setImmediate(resolve));
/** Press a control with `data`, as a click on it would (the page resolves rows by their data, as it drew them). */
function action(name, data = {}) {
  const control = dom.document.createElement("button");
  control.setAttribute("data-action", name);
  for (const [key, value] of Object.entries(data)) control.setAttribute(`data-${key.replace(/[A-Z]/g, (c) => `-${c.toLowerCase()}`)}`, value);
  return handleDetailClick(control);
}
/** A Detail overlay in the document. */
function newHost() {
  const host = dom.document.createElement("div");
  dom.document.body.appendChild(host);
  dom.document.activeElement = dom.document.body;
  return host;
}
const series = { id: "tt7", type: "series", name: "Harbour", videos: [1, 2, 3].map((episode) =>
  ({ id: `tt7:1:${episode}`, season: 1, episode, title: `Episode ${episode}` })) };
const row = (id, name, extra = {}) => ({ url: `https://media.invalid/${id}/${encodeURIComponent(name)}`, name, ...extra });
const addon = (base, ...streams) => ({ transportUrl: base, addonName: base.toUpperCase(), streams });
function deferred() { let resolve; const promise = new Promise((done) => { resolve = done; }); return { promise, resolve }; }

/** A series whose episodes list `streamsOf(id)`; counts the stream lookups per episode. */
function fixture(streamsOf) {
  const calls = new Map();
  globalThis.detailFixture = {
    meta: async () => series,
    fetchStreams: (id) => {
      calls.set(id, (calls.get(id) ?? 0) + 1);
      return Promise.resolve(streamsOf(id));
    },
    played: [],
    closed: 0,
    token: 0,
    calls: (id) => calls.get(id) ?? 0,
  };
  return globalThis.detailFixture;
}

/** Open episode `n` and press Watch. */
async function watchEpisode(host, n) {
  await openDetail(host, [], "series", series.id);
  await action("open-episode", { videoId: `tt7:1:${n}` }); await flush();
  await action("play-best");
}

const HELD_NOTE = "This episode has no source as good as the one you were watching, so it did not start on its own. Pick one below.";

/** The polite status region the page reads its notes out through, outside the page itself. */
function statusRegion() {
  return dom.document.body.children.find((node) => node.getAttribute("role") === "status" && node.getAttribute("aria-live") === "polite") ?? null;
}

/** The player reports a source's first frame, with its decoded picture. */
function firstFrame(f, at, width, height) {
  const { url, options } = f.played[at];
  options.onSourceOutcome(url, { kind: "played", width, height });
}

test("the player's ask finds the next episode's sources once, opens no link and changes nothing on screen", async () => {
  const f = fixture((id) => [addon("a", row(id, "A 1080p WEB-DL"))]);
  const host = newHost();
  await watchEpisode(host, 1);
  const prepare = f.played[0].options.onPrepareNextEpisode;
  assert.equal(typeof prepare, "function");
  const before = host.innerHTML;
  prepare(); prepare(); await flush();
  prepare(); await flush();
  assert.equal(f.calls("tt7:1:2"), 1, "asked three times, looked up once");
  assert.equal(f.played.length, 1, "nothing plays");
  assert.equal(host.innerHTML, before);
  closeDetail();
});

test("the last episode has no next one to prepare", async () => {
  const f = fixture((id) => [addon("a", row(id, "A 1080p WEB-DL"))]);
  await watchEpisode(newHost(), 3);
  assert.equal(f.played[0].options.onPrepareNextEpisode, undefined);
  closeDetail();
});

test("moving on to a prepared episode plays it at once, with no second lookup", async () => {
  const f = fixture((id) => [addon("a", row(id, "A 1080p WEB-DL"))]);
  const host = newHost();
  await watchEpisode(host, 1);
  f.played[0].options.onPrepareNextEpisode(); await flush();
  f.played[0].options.onNextEpisode();
  assert.equal(f.played.length, 2, "it starts in the same turn as the press, keeping its gesture");
  assert.equal(f.played[1].url, "https://media.invalid/tt7:1:2/A%201080p%20WEB-DL");
  assert.equal(f.played[1].title, "Harbour · S1E2");
  assert.equal(f.calls("tt7:1:2"), 1);
  await flush();
  assert.match(host.innerHTML, /data-action="play-best"/, "the page shows the episode now playing");
  closeDetail();
});

test("moving on while the lookup is still out waits for it rather than asking again", async () => {
  const pending = deferred();
  const f = fixture((id) => (id === "tt7:1:2" ? pending.promise : [addon("a", row(id, "A 1080p WEB-DL"))]));
  await watchEpisode(newHost(), 1);
  f.played[0].options.onPrepareNextEpisode();
  f.played[0].options.onNextEpisode(); await flush();
  assert.equal(f.calls("tt7:1:2"), 1);
  assert.equal(f.played.length, 1);
  pending.resolve([addon("a", row("tt7:1:2", "A 1080p WEB-DL"))]); await flush(); await flush();
  assert.equal(f.played.length, 2);
  assert.equal(f.calls("tt7:1:2"), 1);
  closeDetail();
});

for (const prepare of [false, true]) {
  test(`closing the player while waiting for a ${prepare ? "prepared" : "fresh"} lookup cancels the next start`, async () => {
    const pending = deferred();
    const f = fixture((id) => id === "tt7:1:2" ? pending.promise : [addon("a", row(id, "A 1080p WEB-DL"))]);
    await watchEpisode(newHost(), 1);
    const { onPrepareNextEpisode, onNextEpisode } = f.played[0].options;
    if (prepare) onPrepareNextEpisode();
    onNextEpisode();
    assert.equal(f.calls("tt7:1:2"), 1);
    closePlayer();
    pending.resolve([addon("a", row("tt7:1:2", "A 1080p WEB-DL"))]); await flush();
    assert.equal(f.played.length, 1);
    closeDetail();
  });
}

test("a previous play cannot advance a reopened detail page for the same series", async () => {
  const f = fixture((id) => [addon("a", row(id, "A 1080p WEB-DL"))]);
  const host = newHost();
  await watchEpisode(host, 1);
  closeDetail();
  await openDetail(host, [], "series", series.id);
  f.played[0].options.onNextEpisode(); await flush();
  assert.equal(f.calls("tt7:1:2"), 0);
  assert.equal(f.played.length, 1);
  closeDetail();
});

test("a lookup that found nothing, or one older than thirty minutes, is done again", async () => {
  mock.timers.enable({ apis: ["Date"], now: 5_000_000 });
  try {
    let empty = true;
    const f = fixture((id) => (id === "tt7:1:2" && empty ? [] : [addon("a", row(id, "A 1080p WEB-DL"))]));
    await watchEpisode(newHost(), 1);
    const { onPrepareNextEpisode, onNextEpisode } = f.played[0].options;
    onPrepareNextEpisode(); await flush();
    empty = false;
    onPrepareNextEpisode(); await flush();
    assert.equal(f.calls("tt7:1:2"), 2, "nothing found is worth another try near the credits");
    mock.timers.tick(30 * 60_000);
    onNextEpisode(); await flush(); await flush();
    assert.equal(f.calls("tt7:1:2"), 3, "stale sources are looked up afresh");
    assert.equal(f.played.length, 2);
  } finally {
    mock.timers.reset();
    closeDetail();
  }
});

test("every play tells the player each source's label and class", async () => {
  const f = fixture((id) => [addon("a", row(id, "A 1080p WEB-DL"), row(id, "A 720p WEB-DL"))]);
  await watchEpisode(newHost(), 1);
  const { fallbacks, sourceFacts } = f.played[0].options;
  assert.equal(fallbacks.length, 2);
  assert.deepEqual(fallbacks.map((url) => sourceFacts.get(url)), [{ resolution: 1080, p2p: false }, { resolution: 720, p2p: false }]);
  closeDetail();
});

test("the next episode keeps the add-on and release being watched, ahead of a higher ranked source", async () => {
  const f = fixture((id) => [
    addon("b", row(id, "B 2160p REMUX")),
    addon("a", row(id, "A 1080p WEB-DL", { behaviorHints: { bingeGroup: "a|1080|web" } })),
  ]);
  const host = newHost();
  await openDetail(host, [], "series", series.id);
  await action("open-episode", { videoId: "tt7:1:1" }); await flush();
  await action("toggle-sources");
  await action("play-stream", { base: "a", index: "0" });
  firstFrame(f, 0, 1920, 1080);
  f.played[0].options.onNextEpisode(); await flush();
  assert.equal(f.played[1].url, "https://media.invalid/tt7:1:2/A%201080p%20WEB-DL");
  closeDetail();
});

test("a shared first URL follows the add-on the viewer picked when their next URLs differ", async () => {
  const f = fixture((id) => {
    const shared = id === "tt7:1:1" ? { url: "https://media.invalid/shared" } : {};
    return [
      addon("b", row(id, "B 2160p REMUX", { ...shared, behaviorHints: { bingeGroup: "b|remux" } })),
      addon("a", row(id, "A 1080p WEB-DL", { ...shared, behaviorHints: { bingeGroup: "a|web" } })),
    ];
  });
  await openDetail(newHost(), [], "series", series.id);
  await action("open-episode", { videoId: "tt7:1:1" }); await flush();
  await action("toggle-sources");
  await action("play-stream", { base: "a", index: "0" });
  assert.equal(f.played[0].url, "https://media.invalid/shared");
  firstFrame(f, 0, 1920, 1080);
  f.played[0].options.onNextEpisode(); await flush();
  assert.equal(f.played[1].url, "https://media.invalid/tt7:1:2/A%201080p%20WEB-DL");
  closeDetail();
});

test("duplicate fallback URLs keep the admitted row's label and add-on, once", async () => {
  const f = fixture((id) => id === "tt7:1:1" ? [addon("a", row(id, "A 1080p WEB-DL"))] : [
    addon("b", row(id, "B 720p WEB-DL", { url: "https://media.invalid/shared" })),
    addon("a", row(id, "A 1080p WEB-DL")),
    addon("c", row(id, "C 1080p WEB-DL", { url: "https://media.invalid/shared" })),
    addon("d", row(id, "D 1080p WEB-DL", { url: "https://media.invalid/shared" })),
  ]);
  await watchEpisode(newHost(), 1);
  firstFrame(f, 0, 1920, 1080);
  f.played[0].options.onNextEpisode(); await flush();
  const { fallbacks, sourceFacts } = f.played[1].options;
  assert.equal(sourceFacts.get("https://media.invalid/shared").resolution, 1080);
  assert.equal(fallbacks.filter((url) => url === "https://media.invalid/shared").length, 1);
  closeDetail();
});

test("with nothing as good as the source watched, the next episode does not start: its sources are shown", async () => {
  // Torrent rows count as playable only once the desktop shell's streaming server is known.
  globalThis.__TAURI__ = { core: { invoke: async () => "http://127.0.0.1:11470" } };
  const desktop = await import("./desktop.ts");
  assert.equal(await desktop.primeTorrentServer(), true);
  delete globalThis.__TAURI__;
  const f = fixture((id) => (id === "tt7:1:1"
    ? [addon("a", row(id, "A 1080p WEB-DL"))]
    : [addon("a", row(id, "A 720p WEB-DL")), addon("b", { infoHash: "0000000000000000000000000000000000000002", fileIdx: 0, name: "B 2160p WEB-DL" })]));
  const host = newHost();
  await watchEpisode(host, 1);
  firstFrame(f, 0, 1920, 1080);
  mock.timers.enable({ apis: ["setTimeout"] });
  try {
    f.played[0].options.onNextEpisode(); await flush();
    assert.equal(f.played.length, 1, "neither the lower picture nor the P2P torrent starts on its own");
    assert.equal(f.closed, 1, "the player gives way to the episode page");
    assert.match(host.innerHTML, /data-action="play-stream"/, "its sources are listed to pick from");
    assert.match(host.innerHTML, /This episode has no source as good as the one you were watching, so it did not start on its own\. Pick one below\./);
    assert.doesNotMatch(host.innerHTML, /role="status"/, "the note on the page is drawn again with the page, so it is not what is read out");
    // The player's controls went with it: focus lands on the first source to pick, in the browser as on a TV.
    assert.equal(dom.document.activeElement, host.querySelector('[data-action="play-stream"]'));
    // The reason is read out once, through a status region kept outside the page's redraws, set after a beat.
    const region = statusRegion();
    assert.ok(region, "a polite status region is in the document");
    assert.equal(region.textContent, "", "its text lands as a change, not with the region");
    mock.timers.tick(100);
    assert.equal(region.textContent, HELD_NOTE);
  } finally {
    mock.timers.reset();
  }
  // The viewer's own pick is theirs to make, and it becomes what the next episode follows.
  await action("play-stream", { base: "a", index: "0" });
  assert.equal(f.played.length, 2);
  assert.doesNotMatch(host.innerHTML, /did not start on its own/);
  assert.equal(statusRegion()?.textContent ?? "", "", "the note is not left to be found later");
  firstFrame(f, 1, 1280, 720);
  f.played[1].options.onNextEpisode(); await flush();
  assert.equal(f.played.length, 3, "after a 720p pick, a 720p next episode starts");
  assert.equal(f.played[2].url, "https://media.invalid/tt7:1:3/A%20720p%20WEB-DL");
  closeDetail();
});

test("a next episode started on its own falls back only to sources that qualify", async () => {
  const f = fixture((id) => (id === "tt7:1:1"
    ? [addon("a", row(id, "A 1080p WEB-DL"))]
    : [addon("a", row(id, "A 1080p WEB-DL")), addon("b", row(id, "B 720p WEB-DL")), addon("c", row(id, "C 2160p WEB-DL"))]));
  await watchEpisode(newHost(), 1);
  firstFrame(f, 0, 1920, 1080);
  f.played[0].options.onNextEpisode(); await flush();
  const { fallbacks, sourceFacts } = f.played[1].options;
  assert.equal(f.played[1].url, "https://media.invalid/tt7:1:2/A%201080p%20WEB-DL");
  assert.deepEqual(fallbacks.map((url) => sourceFacts.get(url).resolution).sort(), [1080, 2160]);
  closeDetail();
});

test("a decoded 576p episode does not roll on to a 540p source", async () => {
  const f = fixture((id) => [addon("a", row(id, id === "tt7:1:1" ? "A 576p WEB-DL" : "A 540p WEB-DL"))]);
  await watchEpisode(newHost(), 1);
  firstFrame(f, 0, 720, 576);
  f.played[0].options.onNextEpisode(); await flush();
  assert.equal(f.played.length, 1);
  assert.equal(f.closed, 1);
  closeDetail();
});

test("an automatic source that plays a lower picture than its label never lowers what the next episode follows", async () => {
  const f = fixture((id) => [addon("a", row(id, "A 1080p WEB-DL")), addon("b", row(id, "B 720p WEB-DL"))]);
  await watchEpisode(newHost(), 1);
  firstFrame(f, 0, 1920, 1080);
  f.played[0].options.onNextEpisode(); await flush();
  // Episode 2 starts on its own and its first frame is a lower picture than the 1080p it claimed.
  firstFrame(f, 1, 1280, 720);
  f.played[1].options.onNextEpisode(); await flush();
  assert.equal(f.played[2].url, "https://media.invalid/tt7:1:3/A%201080p%20WEB-DL");
  assert.ok(!f.played[2].options.fallbacks.some((url) => url.includes("B%20720p")));
  closeDetail();
});

test("a fallback the player moved to after the viewer's pick played is not their pick: it never lowers the next episode's floor", async () => {
  const f = fixture((id) => (id === "tt7:1:2"
    ? [addon("a", row(id, "A 720p WEB-DL"))]
    : [addon("a", row(id, "A 1080p WEB-DL"), row(id, "A 720p WEB-DL"))]));
  await watchEpisode(newHost(), 1);
  const { url, options } = f.played[0];
  assert.equal(url, "https://media.invalid/tt7:1:1/A%201080p%20WEB-DL");
  options.onSourceOutcome(url, { kind: "played", width: 1920, height: 1080 });
  // Minutes in the 1080p source fails, and the player falls back to the 720p row of the same add-on.
  const fallback = options.fallbacks.find((candidate) => candidate.includes("A%20720p"));
  options.onSourceOutcome(fallback, { kind: "played", width: 1280, height: 720 });
  options.onNextEpisode(); await flush();
  assert.equal(f.played.length, 1, "episode 2's only source is below the 1080p the viewer chose, so it does not start on its own");
  closeDetail();
});

test("the held note belongs to the episode it was held on: opening another episode clears it", async () => {
  const f = fixture((id) => (id === "tt7:1:1"
    ? [addon("a", row(id, "A 1080p WEB-DL"))]
    : [addon("a", row(id, "A 720p WEB-DL"))]));
  const host = newHost();
  await watchEpisode(host, 1);
  firstFrame(f, 0, 1920, 1080);
  f.played[0].options.onNextEpisode(); await flush();
  assert.match(host.innerHTML, /did not start on its own/);
  await action("open-episode", { videoId: "tt7:1:3" }); await flush();
  assert.match(host.innerHTML, /Episode 3/);
  assert.doesNotMatch(host.innerHTML, /did not start on its own/, "episode 3 was never held");
  closeDetail();
});

test("a slower lookup for the episode before cannot replace the prepared episode's sources once they are shown", async () => {
  const slow = deferred();
  let refreshing = false;
  const f = fixture((id) => (id === "tt7:1:1" && refreshing ? slow.promise : [addon("a", row(id, "A 1080p WEB-DL"))]));
  const host = newHost();
  await watchEpisode(host, 1);
  f.played[0].options.onPrepareNextEpisode(); await flush();
  // The viewer asks for episode 1's sources again; that lookup is still out when episode 2 is moved on to.
  refreshing = true;
  void action("refresh-sources"); await flush();
  f.played[0].options.onNextEpisode(); await flush();
  assert.equal(f.played[1].url, "https://media.invalid/tt7:1:2/A%201080p%20WEB-DL");
  slow.resolve([addon("a", row("tt7:1:1", "A 1080p WEB-DL"))]); await flush(); await flush();
  await action("play-best");
  assert.equal(f.played.at(-1).url, "https://media.invalid/tt7:1:2/A%201080p%20WEB-DL", "Watch still plays episode 2");
  closeDetail();
});
