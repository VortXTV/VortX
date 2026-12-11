import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { existsSync } from "node:fs";
import { fileURLToPath } from "node:url";

// Real detail rendering/actions/ranking/paging; only transport, storage and the video sink are fixtures.
const mocks = {
  "../lib/addon": `export const fetchMeta=(a,t,id)=>globalThis.detailFixture.meta(id);
    export const fetchStreams=(a,t,id)=>globalThis.detailFixture.streams(id);
    export const fetchSimilar=async()=>[]; export const fetchSubtitles=async()=>[];`,
  "../lib/player": `export const play=async(url,title,options)=>{globalThis.detailFixture.played.push({url,title,options});};
    export const currentPlayToken=()=>1; export const setSkipSegments=()=>{};
    export const close=()=>{}; export const isPlayerOpen=()=>false;`,
  "../lib/desktop": `export const isDesktop=()=>false; export const nativePlaybackOwned=()=>false;`,
  "../lib/nativePlayer": `export const playNative=async()=>{}; export const releaseNative=()=>{};`,
  "../lib/store": `export const cwPosition=()=>0; export const cwProgress=()=>0; export const cwResumeId=()=>null;
    export const inLibrary=()=>false; export const toggleLibrary=()=>{};
    export const hasNativeAccountProjection=()=>false; export const canEditAccountWatchlist=()=>false;
    export const inAccountWatchlist=()=>false; export const setAccountWatchlist=()=>false;`,
  "../lib/settings": `export const getSettings=()=>({useAddonOrder:true,hideWords:"",requireWords:"",safetyFilter:"off",audioLang:"en"});`,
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
class Element {
  innerHTML = "";
  dataset;
  constructor(dataset = {}) { this.dataset = dataset; }
  closest() { return this; }
  querySelector() { return null; }
}
globalThis.HTMLElement = Element;
globalThis.document = { title: "" };
const { openDetail, closeDetail, handleDetailClick } = await import("../views/detail.ts");
const flush = () => new Promise(resolve => setImmediate(resolve));
const action = (name, data = {}) => handleDetailClick(new Element({ action: name, ...data }));
const group = (base, count = 1) => ({ transportUrl: base, addonName: base,
  streams: Array.from({ length: count }, (_, i) => ({ url: `https://media.invalid/${base}/${i}`, name: "1080p" })) });
const movie = id => ({ id, type: "movie", name: id });
const series = { id: "tt123", type: "series", name: "Series", videos: [1, 2, 3].map(episode =>
  ({ id: `tt123:1:${episode}`, season: 1, episode, title: `Episode ${episode}` })) };
function fixture(meta = movie, streams = async () => []) {
  globalThis.detailFixture = { meta: async id => meta(id), streams, played: [] };
  return globalThis.detailFixture;
}
function deferred() { let resolve; const promise = new Promise(done => { resolve = done; }); return { promise, resolve }; }

test("source pages keep add-on order, exact click identity and reset on filtering", async () => {
  const f = fixture(movie, async () => [group("a", 50), group("b", 50)]);
  const host = new Element();
  await openDetail(host, [], "movie", "tt1"); await flush();
  await action("toggle-sources");
  assert.equal((host.innerHTML.match(/data-action="play-stream"/g) ?? []).length, 40);
  await action("source-page", { page: "1" });
  assert.match(host.innerHTML, /Sources 41–80 of 100/);
  await action("play-stream", { base: "b", index: "0" });
  assert.equal(f.played[0].url, "https://media.invalid/b/0");
  await action("filter", { base: "b" });
  assert.match(host.innerHTML, /Sources 1–40 of 50/);
  closeDetail();
});
test("no-source refresh is recoverable and double clicks start only one request", async () => {
  const pending = deferred(); let calls = 0;
  fixture(movie, async () => ++calls === 1 ? [] : pending.promise);
  const host = new Element();
  await openDetail(host, [], "movie", "tt1"); await flush();
  assert.match(host.innerHTML, /data-action="refresh-sources"/);
  const refresh = action("refresh-sources");
  await action("refresh-sources");
  assert.equal(calls, 2);
  pending.resolve([group("recovered")]); await refresh;
  assert.match(host.innerHTML, /data-action="play-best"/);
  closeDetail();
});
test("a slower previous title cannot repaint a newer title", async () => {
  const pending = deferred();
  fixture(id => id === "ttA" ? pending.promise : movie(id), async id => [group(id)]);
  const host = new Element();
  const old = openDetail(host, [], "movie", "ttA");
  await openDetail(host, [], "movie", "ttB"); await flush();
  pending.resolve(movie("ttA")); await old;
  assert.match(host.innerHTML, />ttB</); assert.doesNotMatch(host.innerHTML, />ttA</);
  closeDetail();
});
test("closing an episode invalidates its sources and next-episode callback cannot play a later title", async () => {
  const pending = deferred();
  const f = fixture(id => id === series.id ? series : movie(id), async id => id === "tt123:1:2" ? pending.promise : [group(id)]);
  const host = new Element();
  await openDetail(host, [], "series", series.id);
  await action("open-episode", { videoId: "tt123:1:1" });
  await action("play-best");
  assert.equal(f.played.length, 1);
  f.played[0].options.onNextEpisode(); await flush();
  await openDetail(host, [], "movie", "ttOther"); await flush();
  pending.resolve([group("stale-episode")]); await flush();
  assert.equal(f.played.length, 1, "stale next callback must not auto-play the new title's sources");
  assert.doesNotMatch(host.innerHTML, /stale-episode/);
  closeDetail();
});
test("closing an episode prevents late sources from appearing on the series overview", async () => {
  const pending = deferred();
  fixture(() => series, async () => pending.promise);
  const host = new Element();
  await openDetail(host, [], "series", series.id);
  const opening = action("open-episode", { videoId: "tt123:1:1" });
  await action("close-episode");
  pending.resolve([group("late")]); await opening;
  assert.doesNotMatch(host.innerHTML, /data-action="play-best"|data-action="refresh-sources"/);
  closeDetail();
});

test("source rows show quality, add-on, TORRENT, cached, range and audio pills, then the facts line", async () => {
  // Torrent rows are listed only once the desktop shell's streaming server is known.
  globalThis.__TAURI__ = { core: { invoke: async () => "http://127.0.0.1:11470" } };
  const desktop = await import("./desktop.ts");
  assert.equal(await desktop.primeTorrentServer(), true);
  delete globalThis.__TAURI__;
  fixture(movie, async () => [{ transportUrl: "h", addonName: "Harbor <b>", streams: [
    { infoHash: "0000000000000000000000000000000000000009", name: "Harborline",
      description: "Saltwater.Meridian.2026.2160p.WEB-DL.DV.HDR10P.DDP5.1.Atmos.H265-NIMBUS\n18.4 GB  Seeds 212  Peers 19  Audio: English, Spanish" },
    { url: "https://media.invalid/h/1", name: "<img src=x onerror=alert(1)>", description: "Saltwater.Meridian.2026.TELESYNC.x264" },
    { url: "https://media.invalid/h/2", name: "Saltwater.Meridian.2026.1080p.WEB-DL.German.English.AAC.x264 4.4 GB Seeders: 33" },
  ] }]);
  const host = new Element();
  await openDetail(host, [], "movie", "tt1"); await flush();
  await action("toggle-sources");
  const rows = host.innerHTML.split('<button class="stream"').slice(1).map((row) => row.slice(0, row.indexOf("</button>")));
  assert.equal(rows.length, 3);
  const inOrder = (row, parts) => {
    const at = parts.map((part) => row.indexOf(part));
    assert.ok(at.every((i, n) => i >= 0 && (n === 0 || i > at[n - 1])), `${JSON.stringify(parts)} at ${at} in ${row}`);
  };
  inOrder(rows[0], ['<span class="qtag qtag-res">4K</span>', '<span class="badge">HARBOR &lt;B&gt;</span>',
    '<span class="badge badge-torrent">TORRENT</span>', '<span class="qtag">DV</span>', '<span class="qtag">HDR10+</span>',
    '<span class="qtag">ATMOS 5.1</span>', '<span class="stream-facts">WEB · HEVC · 18.4 GB · 212 seeders · EN ES</span>',
    '<div class="stream-name">Harborline</div>']);
  assert.doesNotMatch(rows[0], /qtag-cached/);
  assert.match(rows[0], /aria-label="4K, Harbor &lt;b&gt;, Torrent, Dolby Vision, HDR10 plus, Dolby Atmos 5\.1, web, HEVC, 18\.4 gigabytes, 212 seeders, English, Spanish, Harborline, Saltwater/);
  // An unknown quality draws no quality pill; a junk word takes the audio pill's place.
  assert.doesNotMatch(rows[1], /qtag-res/);
  inOrder(rows[1], ['<span class="badge">HARBOR &lt;B&gt;</span>', '<span class="qtag qtag-cached">Cached</span>',
    '<span class="qtag">TELESYNC</span>', '<span class="stream-facts">H.264</span>',
    '<div class="stream-name">&lt;img src=x onerror=alert(1)&gt;</div>']);
  assert.doesNotMatch(rows[1], /<img src=x|badge-torrent/);
  // A direct link shows no seeders; the viewer's audio language leads the advertised ones.
  inOrder(rows[2], ['<span class="qtag qtag-res">1080p</span>', '<span class="qtag qtag-cached">Cached</span>',
    '<span class="qtag">AAC</span>', '<span class="stream-facts">WEB · H.264 · 4.4 GB · EN DE</span>']);
  closeDetail();
});
test("a usenet link that failed twice before playing is remembered, labelled, listed last and skipped by Watch", async () => {
  const saved = new Map();
  globalThis.localStorage = { getItem: key => saved.has(key) ? saved.get(key) : null,
    setItem: (key, value) => saved.set(key, String(value)), removeItem: key => saved.delete(key) };
  try {
    const missing = "https://media.invalid/nzb/missing?apikey=KEY", works = "https://media.invalid/nzb/works?apikey=KEY";
    const f = fixture(movie, async () => [{ transportUrl: "nzb", addonName: "nzb", streams: [
      { url: missing, name: "Usenet 2160p", title: "Missing 2160p WEB-DL" },
      { url: works, name: "Usenet 1080p", title: "Works 1080p WEB-DL" }] }]);
    const host = new Element();
    await openDetail(host, [], "movie", "ttU"); await flush();
    await action("play-best");
    assert.equal(f.played[0].url, missing);
    f.played[0].options.onSourceOutcome(missing, { kind: "failed", code: 4 });
    f.played[0].options.onSourceOutcome(works, { kind: "played" });
    await action("play-best");
    assert.equal(f.played[1].url, missing, "one failure does not move the link");
    f.played[1].options.onSourceOutcome(missing, { kind: "failed", code: 4 });
    await action("toggle-sources");
    const rows = host.innerHTML.slice(host.innerHTML.indexOf('class="streams"'));
    assert.ok(rows.indexOf("Usenet 1080p") >= 0 && rows.indexOf("Usenet 1080p") < rows.indexOf("Usenet 2160p"), "the dead link is listed last");
    assert.match(rows, /qtag-dead">Unavailable</); assert.match(rows, /qtag-played">Played fine</);
    assert.doesNotMatch([...saved.values()].join(""), /media\.invalid|KEY/);
    await action("play-best");
    assert.equal(f.played[2].url, works);
    assert.equal(f.played[2].options.fallbacks.at(-1), missing);
    closeDetail();
  } finally {
    delete globalThis.localStorage;
  }
});
test("a network error or an offline browser never marks a usenet link unavailable", async () => {
  const saved = new Map();
  globalThis.localStorage = { getItem: key => saved.has(key) ? saved.get(key) : null,
    setItem: (key, value) => saved.set(key, String(value)), removeItem: key => saved.delete(key) };
  const navigator = Object.getOwnPropertyDescriptor(globalThis, "navigator");
  try {
    const flaky = "https://media.invalid/nzb/flaky?apikey=KEY", other = "https://media.invalid/nzb/other?apikey=KEY";
    const f = fixture(movie, async () => [{ transportUrl: "nzb", addonName: "nzb", streams: [
      { url: flaky, name: "Usenet 2160p", title: "Flaky 2160p WEB-DL" },
      { url: other, name: "Usenet 1080p", title: "Other 1080p WEB-DL" }] }]);
    const host = new Element();
    await openDetail(host, [], "movie", "ttN"); await flush();
    for (let attempt = 0; attempt < 3; attempt++) {
      await action("play-best");
      f.played.at(-1).options.onSourceOutcome(flaky, { kind: "failed", code: 2 });
    }
    Object.defineProperty(globalThis, "navigator", { value: { onLine: false }, configurable: true, writable: true });
    for (let attempt = 0; attempt < 3; attempt++) {
      await action("play-best");
      f.played.at(-1).options.onSourceOutcome(flaky, { kind: "failed", code: 4 });
    }
    await action("toggle-sources");
    assert.doesNotMatch(host.innerHTML, /qtag-dead/);
    await action("play-best");
    assert.equal(f.played.at(-1).url, flaky, "the link keeps its place");
    closeDetail();
  } finally {
    if (navigator) Object.defineProperty(globalThis, "navigator", navigator);
    else delete globalThis.navigator;
    delete globalThis.localStorage;
  }
});

test("a row click plays the row the viewer saw, even after a verdict learned since the last render", async () => {
  const saved = new Map();
  globalThis.localStorage = { getItem: key => saved.has(key) ? saved.get(key) : null,
    setItem: (key, value) => saved.set(key, String(value)), removeItem: key => saved.delete(key) };
  try {
    const missing = "https://media.invalid/nzb/missing?apikey=KEY", works = "https://media.invalid/nzb/works?apikey=KEY";
    const f = fixture(movie, async () => [{ transportUrl: "nzb", addonName: "nzb", streams: [
      { url: missing, name: "Usenet 2160p", title: "Missing 2160p WEB-DL" },
      { url: works, name: "Usenet 1080p", title: "Works 1080p WEB-DL" }] }]);
    const host = new Element();
    await openDetail(host, [], "movie", "ttRow"); await flush();
    await action("toggle-sources");
    const rows = host.innerHTML.slice(host.innerHTML.indexOf('class="streams"'));
    assert.ok(rows.indexOf("Usenet 2160p") < rows.indexOf("Usenet 1080p"), "the rows as the viewer sees them");
    await action("play-stream", { base: "nzb", index: "0" });
    assert.equal(f.played[0].url, missing);
    // Two load failures while the player is open: the link is dead now, but the page has not rendered since.
    f.played[0].options.onSourceOutcome(missing, { kind: "failed", code: 4 });
    f.played[0].options.onSourceOutcome(missing, { kind: "failed", code: 4 });
    await action("play-stream", { base: "nzb", index: "0" });
    assert.equal(f.played[1].url, missing, "the first row the viewer saw is the one that plays");
    closeDetail();
  } finally {
    delete globalThis.localStorage;
  }
});
