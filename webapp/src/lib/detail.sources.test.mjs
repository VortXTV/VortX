import { Storage } from "./auth-adoption.fixtures.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { existsSync } from "node:fs";
import { fileURLToPath } from "node:url";

// Real detail rendering/actions/ranking/paging; only transport, storage and the video sink are fixtures.
const mocks = {
  "../lib/streamRanking": `export * from "${new URL("./streamRanking.ts", import.meta.url)}";
    import { rankedGroups as rank } from "${new URL("./streamRanking.ts", import.meta.url)}";
    export function rankedGroups(groups,...args) {
      globalThis.detailFixture?.ranked?.push(...groups.map(group => group.transportUrl));
      return rank(groups,...args);
    }`,
  "../lib/addon": `export const fetchMeta=(a,t,id)=>globalThis.detailFixture.meta(id);
    export const fetchStreams=(a,t,id)=>globalThis.detailFixture.streams(id);
    export const fetchSimilar=async()=>[]; export const fetchSubtitles=async()=>[];`,
  "../lib/player": `export const play=async(url,title,options)=>{globalThis.detailFixture.played.push({url,title,options});};
    export const currentPlayToken=()=>1; export const setSkipSegments=()=>{};
    export const close=()=>{globalThis.detailFixture.closed=true;}; export const isPlayerOpen=()=>false;`,
  "../lib/desktop": `export const isDesktop=()=>false; export const nativePlaybackOwned=()=>false;`,
  "../lib/nativePlayer": `export const playNative=async()=>{}; export const releaseNative=()=>{};`,
  "../lib/store": `export const installedUrls=()=>globalThis.detailFixture?.installed ?? [];
    export const captureProgressAdmission=()=>()=>true;
    export const cwPosition=()=>0; export const completedMovieIds=()=>null; export const completedEpisodeIds=()=>new Set(); export const cwProgressForEpisodes=ids=>ids.map(()=>0); export const cwResumeId=()=>null;
    export const inLibrary=()=>false; export const toggleLibrary=()=>{};
    export const hasNativeAccountProjection=()=>false; export const canEditAccountWatchlist=()=>false;
    export const inAccountWatchlist=()=>false; export const setAccountWatchlist=()=>false;`,
  // A test may set globalThis.detailSettings; the source list's sort control saves through updateSettings.
  "../lib/settings": `const base={useAddonOrder:true,hideWords:"",requireWords:"",safetyFilter:"off",audioLang:"en"};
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
class Element {
  innerHTML = "";
  dataset;
  constructor(dataset = {}) { this.dataset = dataset; }
  closest() { return this; }
  querySelector() { return null; }
  contains(node) { return node.parentNode === this; }
}
globalThis.HTMLElement = Element;
globalThis.document = { title: "" };
// Real provider-order admission needs an empty browser tab, distinct from inaccessible storage.
globalThis.sessionStorage = new Storage();
const browserStorage = globalThis.localStorage = new Storage();
browserStorage.setItem("vortx.web.profiles.v1", JSON.stringify([{ id: "local", name: "Viewer", look: {} }]));
// List memory is device-local. Each scenario starts on a fresh install unless it opts out below.
test.beforeEach(() => {
  for (const key of browserStorage.values.keys())
    if (key.startsWith("vortx.web.source-filters.")) browserStorage.removeItem(key);
});
const { openDetail: openPage, closeDetail, handleDetailClick } = await import("../views/detail.ts");
let currentHost;
function openDetail(host, ...args) {
  currentHost = host;
  return openPage(host, ...args);
}
const flush = () => new Promise(resolve => setImmediate(resolve));
const action = (name, data = {}) => {
  const control = new Element({ action: name, ...data });
  if ((name === "play-best" && currentHost.innerHTML.includes('data-action="play-best"')) ||
      name === "quick-pick" || name === "quick-reset") control.parentNode = currentHost;
  return handleDetailClick(control);
};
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

test("only a direct, currently owned file can use a receiver, even before encryption events", async () => {
  const url = "https://media.invalid/film.mp4";
  const row = {url, name:"Film 1080p", behaviorHints:{filename:"film.mp4", notWebReady:false}};
  const f = fixture(movie, async () => [{transportUrl:"a",addonName:"A",streams:[row]}]);
  const host = new Element();
  await openDetail(host, [], "movie", "tt1"); await flush();
  await action("play-best");
  const eligible = f.played[0].options.receiverEligible;
  assert.equal(f.played[0].options.viewerSelectedSource, false, "Watch picked the row");
  assert.equal(eligible(url), true);
  assert.equal(eligible(url+"?other"), false);
  for (const [key, value] of Object.entries({drm:{},proxyHeaders:{},headers:{},licenseUrl:"private",infoHash:"a".repeat(40)})) {
    row[key] = value;
    assert.equal(eligible(url), false, key);
    delete row[key];
  }
  for (const key of ["drm", "proxyHeaders", "requestHeaders"]) {
    row.behaviorHints[key] = {};
    assert.equal(eligible(url), false, key);
    delete row.behaviorHints[key];
  }
  assert.equal(eligible(url), true);
  await openDetail(host, [], "movie", "tt2"); await flush();
  assert.equal(eligible(url), false);
  assert.equal(f.played.length, 1);
  closeDetail();
});

test("the controller can return to this listing without starting a fallback or closing a newer title", async () => {
  const f = fixture(movie, async () => [group("a"), group("b")]);
  const host = new Element();
  host.querySelectorAll = () => [];
  await openDetail(host, [], "movie", "tt1"); await flush();
  await action("play-best");
  assert.equal(f.played.length, 1);
  const show = f.played[0].options.onShowSources;
  assert.equal(show(), true);
  assert.equal(f.closed, true);
  assert.equal((host.innerHTML.match(/data-action="play-stream"/g) ?? []).length, 2);
  assert.equal(f.played.length, 1, "no implicit source choice");
  await openDetail(host, [], "movie", "tt2"); await flush();
  f.closed = false;
  assert.equal(show(), false);
  assert.equal(f.closed, false);
  assert.doesNotMatch(host.innerHTML, /data-action="play-stream"/);
  closeDetail();
});

test("manual Best and the saved default work with add-on ranking without changing Watch or the clicked file", async () => {
  for (const saved of [false, true]) {
    await withSettings({ useAddonOrder: true, preferredQuality: 720, hideWords: "cam",
      ...(saved ? { defaultSourceSort: "best" } : {}) }, async () => {
      const files = titled("a", ["Film 720p", "Film 2160p", "Film 1080p CAM"]);
      const f = fixture(movie, async () => [files]);
      const host = new Element();
      await openDetail(host, [], "movie", "tt1"); await flush();
      await action("toggle-sources");
      if (!saved) {
        assert.deepEqual(rowIds(host.innerHTML), ["a/0", "a/1"]);
        await action("source-sort", { sort: "best" });
      }
      assert.deepEqual(rowIds(host.innerHTML), ["a/1", "a/0"]);
      await action("play-best");
      const { url, options } = f.played.at(-1);
      assert.equal(url, files.streams[0].url, "Watch keeps its independent quality preference");
      assert.deepEqual(options.browse.sources(url).map(row => row.stream), files.streams.slice(0, 2).reverse());
      await playRow(host, "a", "1");
      assert.equal(f.played.at(-1).url, files.streams[1].url);
      await action("source-sort", { sort: "addon" });
      assert.deepEqual(rowIds(host.innerHTML), ["a/0", "a/1"]);
      assert.equal(globalThis.detailSettings.useAddonOrder, true);
    });
  }
});

test("the player uses supplied source order, respects explicit sorts and leaves the automatic winner alone", async () => {
  for (const order of ["addon", "best", "size", "seeders"]) {
    await withSettings({ useAddonOrder: false, preferredQuality: 2160 }, async () => {
      const first = titled("a", ["Film 720p 2 GB 👤 5", "Film 2160p 5 GB 👤 1"]);
      const second = titled("b", ["Film 1080p 9 GB 👤 3"]);
      first.addonName = second.addonName = "Same";
      const f = fixture(movie, async () => [first, second]);
      const host = new Element();
      await openDetail(host, [], "movie", "tt1"); await flush();
      await action("toggle-sources");
      if (order !== "addon") await action("source-sort", { sort: order });
      await action("play-best");
      const { url, options } = f.played[0];
      const [low, high] = first.streams, [middle] = second.streams;
      assert.equal(url, high.url);
      const expected = { addon: [low, high, middle], best: [high, low, middle],
        size: [middle, high, low], seeders: [low, middle, high] }[order];
      const offered = options.browse.sources(url);
      assert.equal(offered.length, expected.length);
      offered.forEach((entry, index) => assert.equal(entry.stream, expected[index], order));
      assert.equal(offered.find(entry => entry.current).stream, high);
    });
  }
});

test("in-player source picks carry the playhead once and cannot act on another selection", async () => {
  const g = group("one", 3);
  g.streams[2].drm = true;
  const f = fixture(movie, async () => [g]);
  const host = new Element();
  await openDetail(host, [], "movie", "tt1"); await flush();
  await action("play-best");
  const { url, options } = f.played[0];
  const offered = options.browse.sources(url);
  assert.equal(offered.length, 2);
  assert.equal(offered.filter(o => o.current).length, 1);
  assert.equal(offered.find(o => o.current).select(50), false);
  const other = offered.find(o => !o.current);
  assert.ok(other.facts().quality);
  assert.equal(other.select(NaN), false);
  const saved = other.stream.url;
  other.stream.url = "https://media.invalid/replaced";
  assert.equal(other.select(50), false);
  other.stream.url = saved;
  assert.equal(other.select(53.25), true);
  await flush();
  assert.equal(f.played[1].url, saved);
  assert.equal(f.played[1].options.startSeconds, 53.25);
  assert.equal(f.played[1].options.viewerSelectedSource, true);
  assert.equal(options.browse.current(), false);
  assert.equal(other.select(60), false);
  const current = f.played[1].options.browse;
  await openDetail(host, [], "movie", "tt2"); await flush();
  assert.deepEqual(current.sources(saved), []);
  assert.equal(f.played.length, 2);
  closeDetail();
});

test("the player can move backward deliberately, and rejects forged, future and retired episode choices", async t => {
  const page = globalThis.document;
  t.after(() => { closeDetail(); globalThis.document = page; });
  globalThis.document = {
    ...page, body: { appendChild() {} },
    createElement: () => ({ setAttribute() {}, remove() {}, style: {} }),
  };
  const calls = [];
  const meta = { ...series, videos: [...series.videos, { id: "tt123:2:1", season: 2, episode: 1, released: "2999-01-01" }] };
  const f = fixture(() => meta, async id => { calls.push(id); return [group(id)]; });
  const host = new Element();
  host.querySelectorAll = () => [];
  await openDetail(host, [], "series", series.id);
  await action("open-episode", { videoId: "tt123:1:2" });
  await action("play-best");
  const menu = f.played[0].options.browse;
  const episodes = menu.episodes();
  assert.deepEqual(menu.watched(episodes), new Set());
  assert.equal(menu.episode, episodes[1]);
  menu.play({ ...episodes[0] });
  menu.play(episodes[1]);
  menu.play(episodes[3]);
  assert.deepEqual(calls, ["tt123:1:2"]);
  menu.play(episodes[0]);
  await flush();
  assert.deepEqual(calls, ["tt123:1:2", "tt123:1:1"]);
  assert.equal(menu.current(), false);
  menu.play(episodes[2]);
  assert.equal(calls.length, 2);
  closeDetail();
});

test("source pages keep add-on order, exact click identity and reset on filtering", async () => {
  const f = fixture(movie, async () => [group("a", 50), group("b", 50)]);
  const host = new Element();
  await openDetail(host, [], "movie", "tt1"); await flush();
  await action("toggle-sources");
  assert.equal((host.innerHTML.match(/data-action="play-stream"/g) ?? []).length, 40);
  await action("source-page", { page: "1" });
  assert.match(host.innerHTML, /Sources 41–80 of 100/);
  await playRow(host, "b", "0");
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

test("source rows show quality, add-on, TORRENT, link, range and audio pills, then the facts line", async t => {
  // Torrent rows are listed only once the desktop shell's streaming server is known.
  const location = globalThis.location;
  globalThis.location = { origin: "https://web.vortx.tv" };
  t.after(() => { delete globalThis.__TAURI__; globalThis.location = location; });
  globalThis.__TAURI__ = { core: { invoke: async () => "http://127.0.0.1:11470" } };
  const desktop = await import("./desktop.ts");
  assert.equal(await desktop.primeTorrentServer(), true);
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
    '<span class="qtag">ATMOS 5.1</span>', '<span class="stream-facts">WEB · HEVC · 18.4 GB · EN ES</span>',
    '<div class="stream-name">Harborline</div>']);
  assert.doesNotMatch(rows[0], /qtag-cached/);
  assert.match(rows[0], /aria-label="4K, Harbor &lt;b&gt;, Torrent, Dolby Vision, HDR10 plus, Dolby Atmos 5\.1, web, HEVC, 18\.4 gigabytes, English, Spanish, Harborline, Saltwater/);
  // An unknown quality draws no quality pill; a junk word takes the audio pill's place.
  assert.doesNotMatch(rows[1], /qtag-res/);
  inOrder(rows[1], ['<span class="badge">HARBOR &lt;B&gt;</span>', '<span class="qtag">Web link</span>',
    '<span class="qtag">TELESYNC</span>', '<span class="stream-facts">H.264</span>',
    '<div class="stream-name">&lt;img src=x onerror=alert(1)&gt;</div>']);
  assert.doesNotMatch(rows[1], /<img src=x|badge-torrent/);
  // A direct link shows no seeders; the viewer's audio language leads the advertised ones.
  inOrder(rows[2], ['<span class="qtag qtag-res">1080p</span>', '<span class="qtag">Web link</span>',
    '<span class="qtag">AAC</span>', '<span class="stream-facts">WEB · H.264 · 4.4 GB · EN DE</span>']);
  closeDetail();
});
test("source pills and speech distinguish add-on claims and links from verified cache", async () => {
  for (const style of ["classic", "plain", "tinted"]) {
    globalThis.detailSettings = { "vortx.streams.badgeStyle": style, accentID: "blue" };
    try {
      const names = ["cached", "[RD+] Cached", "not cached ⚡", "{cached}", "cached false", "Uncached", "instantaneous", "[HDR10+]", "Instant Family",
        "[RD+] pending", "⚡ {not cached}", "[RD+] waiting", "[RD+] cache: miss", "✅ not in cache ⚡",
        "⚡ [RD U]", "⚡ Downloading", "[RD+] not.cached", "[RD+] not available", "⚡ not yet in cache", "{⚡",
        "[RD+] 🎟", "[RD+] unavailable", "⚡ {waiting}", "[RD+] {downloading}"];
      fixture(movie, async () => [{ transportUrl: "h", addonName: "Harbor", streams: names.map((name, i) =>
        ({ name, title: "1080p", url: "https://media.invalid/" + i })) }]);
      const host = new Element();
      await openDetail(host, [], "movie", "tt1"); await flush();
      await action("toggle-sources");
      const rows = host.innerHTML.split('<button class="stream"').slice(1).map(r => r.split("</button>")[0]);
      assert.equal(rows.length, names.length);
      for (const [i, row] of rows.entries()) {
        assert.doesNotMatch(row, /qtag-cached|data-badge="cached\.|aria-label="Harbor, Cached,/);
        const shown = i <= 1 ? "Instant per add-on" : "Web link";
        const quality = style === "classic" ? "1080p" : "1080p Full HD";
        assert.ok(row.includes('aria-label="' + quality + ', Harbor, ' + shown + ','), row);
        assert.ok(row.includes('>' + shown + '</span>'), row);
      }
    } finally { closeDetail(); delete globalThis.detailSettings; }
  }
});
test("a usenet link that failed twice before playing is remembered, labelled, listed last and skipped by Watch", async () => {
  const saved = new Map();
  globalThis.localStorage = { getItem: key => saved.has(key) ? saved.get(key) : browserStorage.getItem(key),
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
    await action("toggle-sources");
    await playRow(host, "nzb", "1");
    assert.equal(f.played[1].url, works);
    f.played[1].options.onSourceOutcome(works, { kind: "played" });
    await action("toggle-sources");
    await action("play-best");
    assert.equal(f.played[2].url, missing, "one failure does not move the link");
    f.played[2].options.onSourceOutcome(missing, { kind: "failed", code: 4 });
    await action("toggle-sources");
    const rows = host.innerHTML.slice(host.innerHTML.indexOf('class="streams"'));
    assert.ok(rows.indexOf("Usenet 1080p") >= 0 && rows.indexOf("Usenet 1080p") < rows.indexOf("Usenet 2160p"), "the dead link is listed last");
    assert.match(rows, /qtag-dead">Unavailable</); assert.match(rows, /qtag-played">Played fine</);
    assert.doesNotMatch([...saved.values()].join(""), /media\.invalid|KEY/);
    await action("play-best");
    assert.equal(f.played[3].url, works);
    assert.deepEqual(f.played[3].options.fallbacks, [works], "dead rows remain manual only");
    closeDetail();
  } finally {
    globalThis.localStorage = browserStorage;
  }
});
test("a network error or an offline browser never marks a usenet link unavailable", async () => {
  const saved = new Map();
  globalThis.localStorage = { getItem: key => saved.has(key) ? saved.get(key) : browserStorage.getItem(key),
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
    globalThis.localStorage = browserStorage;
  }
});

test("a row click plays the row the viewer saw, even after a verdict learned since the last render", async () => {
  const saved = new Map();
  globalThis.localStorage = { getItem: key => saved.has(key) ? saved.get(key) : browserStorage.getItem(key),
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
    await playRow(host, "nzb", "0");
    assert.equal(f.played[0].url, missing);
    // Two load failures while the player is open: the link is dead now, but the page has not rendered since.
    f.played[0].options.onSourceOutcome(missing, { kind: "failed", code: 4 });
    f.played[0].options.onSourceOutcome(missing, { kind: "failed", code: 4 });
    await playRow(host, "nzb", "0");
    assert.equal(f.played[1].url, missing, "the first row the viewer saw is the one that plays");
    closeDetail();
  } finally {
    globalThis.localStorage = browserStorage;
  }
});

// MARK: - Source list order, hidden sources, quick filters and compact rows.

/** The rendered source rows, each from its opening tag to its end. */
const rowsOf = (html) => html.split('<button class="stream').slice(1).map((row) => row.slice(0, row.indexOf("</button>")));
/** Each rendered row's add-on and index, the identity a click plays. */
const rowIds = (html) => rowsOf(html).map((row) => `${row.match(/data-base="([^"]*)"/)[1]}/${row.match(/data-index="(\d+)"/)[1]}`);
function playRow(host, base, index) {
  const markup = rowsOf(host.innerHTML).find(row => row.includes(`data-base="${base}" data-index="${index}"`));
  assert.ok(markup, "the chosen row is on the current page");
  const group = markup.match(/data-group="(\d+)"/)[1];
  const row = new Element({ action: "play-stream", base, index, group });
  row.parentNode = host;
  return handleDetailClick(row);
}
const titled = (base, titles) => ({ transportUrl: base, addonName: base,
  streams: titles.map((name, i) => ({ url: `https://media.invalid/${base}/${i}`, name })) });
async function withSettings(patch, run) {
  globalThis.detailSettings = { ...patch };
  try { await run(); } finally { delete globalThis.detailSettings; closeDetail(); }
}

test("Watch draws and rechecks the winner without sorting providers until a list opens", async () => {
  await withSettings({ useAddonOrder: false, preferredQuality: 1080 }, async () => {
    const groups = Array.from({ length: 16 }, (_, i) => titled("p" + i, ["Film 720p", "Film 1080p", "Film 2160p"]));
    const f = fixture(movie, async () => groups);
    const host = new Element();
    f.ranked = [];
    await openDetail(host, [], "movie", "tt1"); await flush();
    assert.match(host.innerHTML, /Watch · 1080p/);
    assert.match(host.innerHTML, /Sources · 48/);
    assert.deepEqual(f.ranked, [], "a closed panel needs only a count and one winner");
    globalThis.detailSettings.hideWords = "1080p";
    await action("play-best");
    assert.equal(f.played[0].url, groups[0].streams[0].url, "current filters and the first provider break the tie");
    assert.deepEqual(f.ranked, [], "Watch does not sort the listing again");
    await action("toggle-sources");
    assert.deepEqual(f.ranked, groups.map(g => g.transportUrl));
    assert.deepEqual(rowIds(host.innerHTML).slice(0, 2), ["p0/1", "p0/0"], "Add-on keeps the supplied order after the filter");
    await action("source-sort", { sort: "best" });
    assert.equal(rowIds(host.innerHTML)[0], "p0/0");
    await playRow(host, "p0", 0);
    assert.equal(f.played[1].url, groups[0].streams[2].url, "the open list keeps its normal ranked order");
    await action("toggle-sources");
    f.ranked = [];
    await action("toggle-picker");
    assert.deepEqual(f.ranked, groups.map(g => g.transportUrl));
  });
});

test("a row click ranks only the selected provider even in a long settled listing", async () => {
  await withSettings({ useAddonOrder: false }, async () => {
    const groups = Array.from({ length: 16 }, (_, i) => titled("p" + i, ["Film 720p", "Film 1080p"]));
    const f = fixture(movie, async () => groups);
    const host = new Element();
    await openDetail(host, [], "movie", "tt1"); await flush();
    await action("toggle-sources");
    f.ranked = [];
    await playRow(host, "p11", 0);
    assert.equal(f.played[0].url, groups[11].streams[1].url);
    assert.deepEqual(f.ranked, ["p11"]);
  });
});

test("provider slots skip unplayable groups, keep empty quick-filter slots and reject a moved duplicate", async () => {
  await withSettings({ hideWords: "skip" }, async () => {
    const shared = (id, name) => ({ ...titled(id, [name]), transportUrl: "shared" });
    const groups = [group("other"), { ...group("shared"), streams: [{ ytId: "clip" }] },
      shared("hidden", "skip"), shared("first", "1080p HEVC"), shared("chosen", "1080p H264"), shared("later", "720p H264")];
    const f = fixture(movie, async () => groups);
    const host = new Element();
    await openDetail(host, [], "movie", "tt1"); await flush();
    await action("toggle-sources");
    await action("filter", { base: "shared" });
    await action("quick-pick", { menu: "codec", facet: "avc" });
    assert.deepEqual(rowIds(host.innerHTML), ["shared/0", "shared/0"]);
    assert.match(rowsOf(host.innerHTML)[0], /data-group="1"/);
    await playRow(host, "shared", 0);
    assert.equal(f.played[0].url, groups[4].streams[0].url);
    globalThis.detailSettings.hideWords = "skip,hevc";
    await playRow(host, "shared", 0);
    assert.equal(f.played.length, 1, "a fresh press is required when a different file now occupies the same slot");
  });
});

test("separate link and waiting sorts change the list only, never Watch or the next title", async () => {
  await withSettings({}, async () => {
    const f = fixture(movie, async () => [titled("a", [
      "Uncached 720p 6 GB 👤 20", "Film 720p 2 GB", "Uncached 720p 9 GB 👤 5", "Film 1080p 4 GB",
    ])]);
    const host = new Element();
    await openDetail(host, [], "movie", "tt1"); await flush();
    await action("toggle-sources");
    const normal = rowIds(host.innerHTML);
    assert.deepEqual(normal, ["a/0", "a/1", "a/2", "a/3"]);
    assert.match(host.innerHTML, /data-action="source-separate" aria-pressed="false"/);
    await action("source-separate");
    assert.deepEqual(rowIds(host.innerHTML), ["a/1", "a/3", "a/0", "a/2"]);
    await action("source-other-sort", { sort: "size" });
    assert.deepEqual(rowIds(host.innerHTML), ["a/1", "a/3", "a/2", "a/0"]);
    await action("source-sort", { sort: "size" });
    await action("source-other-sort", { sort: "seeders" });
    assert.deepEqual(rowIds(host.innerHTML), ["a/3", "a/1", "a/0", "a/2"]);
    assert.equal(globalThis.detailSettings.defaultSourceSort, undefined);
    await playRow(host, "a", "2");
    assert.equal(f.played.at(-1).url, "https://media.invalid/a/2");
    await action("play-best");
    assert.equal(f.played.at(-1).url, "https://media.invalid/a/3");
    await action("source-separate");
    assert.deepEqual(rowIds(host.innerHTML), normal);
    await action("source-separate");
    closeDetail();
    await openDetail(host, [], "movie", "tt2"); await flush();
    await action("toggle-sources");
    assert.deepEqual(rowIds(host.innerHTML), normal);
  });
});

test("collapse applies after sorting per installation, keeps duplicates distinct and expands in one press", async () => {
  await withSettings({ defaultSourceSort: "size" }, async () => {
    const first = titled("a", ["1 GB", "4 GB", "3 GB", "2 GB"]);
    const second = { ...titled("b", ["8 GB", "5 GB", "7 GB", "6 GB"]), addonName: "a" };
    const f = fixture(movie, async () => [first, second, titled("c", ["900 MB"])]);
    const host = new Element();
    await openDetail(host, [], "movie", "tt1"); await flush();
    await action("toggle-sources");
    const normal = rowIds(host.innerHTML);
    assert.equal(normal.length, 9);
    await action("source-limit");
    assert.deepEqual(rowIds(host.innerHTML), ["b/0", "b/2", "b/3", "a/1", "a/2", "a/3", "c/0"]);
    assert.match(host.innerHTML, /Show 2 more/);
    await action("source-limit");
    assert.deepEqual(rowIds(host.innerHTML), normal);
    await playRow(host, "a", "0");
    assert.equal(f.played.at(-1).url, "https://media.invalid/a/0");
    await action("source-limit");
    await action("filter", { base: "b" });
    assert.deepEqual(rowIds(host.innerHTML), ["b/0", "b/2", "b/3", "b/1"], "choosing an add-on reveals every alternative");
  });
});

test("a new title starts expanded, with stable boundaries across pages", async () => {
  await withSettings({}, async () => {
    const first = group("a", 40);
    const second = titled("b", ["Uncached 720p", "Uncached 1080p"]);
    const f = fixture(movie, async () => [first, second]);
    const host = new Element();
    await openDetail(host, [], "movie", "tt1"); await flush();
    await action("toggle-sources");
    await action("source-separate");
    assert.equal(rowIds(host.innerHTML).length, 40);
    await action("source-page", { page: "1" });
    assert.match(host.innerHTML, /Torrents and other sources/);
    assert.deepEqual(rowIds(host.innerHTML), ["b/0", "b/1"]);
    await action("source-limit");
    assert.equal(rowIds(host.innerHTML).length, 5);
    assert.match(host.innerHTML, /Show 37 more/);
    await playRow(host, "b", "1");
    assert.equal(f.played.at(-1).url, second.streams[1].url);
    closeDetail();
    await openDetail(host, [], "movie", "tt2"); await flush();
    await action("toggle-sources");
    assert.equal(rowIds(host.innerHTML).length, 40);
    assert.doesNotMatch(host.innerHTML, /Show 37 more/);
  });
});

test("the local sort preserves row identity and a new title follows the Settings default", async () => {
  await withSettings({}, async () => {
    const f = fixture(movie, async () => [titled("a", ["Film 1080p 2 GB 👤 50", "Film 1080p 9 GB 👤 3"]), titled("b", ["Film 1080p 5 GB 👤 9"])]);
    const host = new Element();
    await openDetail(host, [], "movie", "tt1"); await flush();
    await action("toggle-sources");
    assert.match(host.innerHTML, /role="group" aria-label="Sort sources by"/);
    assert.match(host.innerHTML, /data-action="source-sort" data-sort="addon" aria-pressed="true">Add-on</);
    await action("source-sort", { sort: "best" });
    assert.match(host.innerHTML, /data-action="source-sort" data-sort="best" aria-pressed="true">Best</);
    assert.deepEqual(rowIds(host.innerHTML), ["a/1", "a/0", "b/0"], "Best scores the two 1080p rows within provider A while Add-on keeps the original order");
    await action("source-sort", { sort: "size" });
    assert.deepEqual(rowIds(host.innerHTML), ["a/1", "b/0", "a/0"], "largest file first, across add-ons");
    assert.match(host.innerHTML, /data-sort="size" aria-pressed="true">Size</);
    assert.equal(globalThis.detailSettings.defaultSourceSort, undefined, "temporary choices stay on the title");
    await playRow(host, "b", "0");
    assert.equal(f.played.at(-1).url, "https://media.invalid/b/0", "a sorted row still plays itself");
    await action("source-sort", { sort: "newest" });
    assert.match(host.innerHTML, /data-sort="size" aria-pressed="true">Size</);
    await action("source-sort", { sort: "seeders" });
    assert.deepEqual(rowIds(host.innerHTML), ["a/0", "b/0", "a/1"]);
    await action("play-best");
    assert.equal(f.played.at(-1).url, "https://media.invalid/a/1", "Watch plays the best source, not the top row");

    closeDetail();
    await openDetail(host, [], "movie", "tt2"); await flush();
    await action("toggle-sources");
    assert.deepEqual(rowIds(host.innerHTML), ["a/0", "a/1", "b/0"], "the next title uses add-on order");
    assert.match(host.innerHTML, /data-sort="addon" aria-pressed="true">Add-on</);
  });
});

test("provider order shows the supplied rows but Watch keeps the top ranked file", async () => {
  await withSettings({ useAddonOrder: false, preferredQuality: 2160 }, async () => {
    const providers = [titled("A", ["Film 720p", "Film 2160p"]), titled("a", ["Film 1080p"])];
    providers[0].addonName = providers[1].addonName = "Same";
    const f = fixture(movie, async () => providers);
    const host = new Element();
    await openDetail(host, [], "movie", "tt1"); await flush();
    await action("toggle-sources");
    assert.deepEqual(rowIds(host.innerHTML), ["A/1", "A/0", "a/0"], "indexes still point into the ranked groups");
    await playRow(host, "A", "1");
    assert.equal(f.played.at(-1).url, "https://media.invalid/A/0");
    await action("source-sort", { sort: "best" });
    assert.deepEqual(rowIds(host.innerHTML), ["A/0", "A/1", "a/0"]);
    await action("play-best");
    assert.equal(f.played.at(-1).url, "https://media.invalid/A/1");
  });
});

test("sources hidden by the filters are counted and can be shown for this visit, marked, without touching Watch", async () => {
  await withSettings({ hideWords: "cam" }, async () => {
    const f = fixture(movie, async () => [titled("a", ["Film 1080p WEB", "Film CAM", "Film HDCAM 720p"])]);
    const host = new Element();
    await openDetail(host, [], "movie", "tt1"); await flush();
    await action("toggle-sources");
    assert.deepEqual(rowIds(host.innerHTML), ["a/0"]);
    assert.match(host.innerHTML, /2 sources hidden by your filters\./);
    assert.match(host.innerHTML, /data-action="show-filtered">Show them</);
    await action("show-filtered");
    assert.deepEqual(rowIds(host.innerHTML), ["a/0", "a/1", "a/2"]);
    assert.match(host.innerHTML, /Showing 2 sources your filters would hide\./);
    assert.match(host.innerHTML, /data-action="show-filtered">Hide them again</);
    const [kept, cam] = rowsOf(host.innerHTML);
    assert.doesNotMatch(kept, /qtag-filtered/);
    assert.match(cam, /<span class="qtag qtag-filtered">Filtered<\/span>/);
    assert.match(cam, /aria-label="[^"]*Hidden by your filters/);
    await playRow(host, "a", "1");
    assert.equal(f.played.at(-1).url, "https://media.invalid/a/1", "a shown row plays itself");
    await action("play-best");
    assert.equal(f.played.at(-1).url, "https://media.invalid/a/0", "Watch still follows the filters");
    assert.deepEqual(globalThis.detailSettings, { hideWords: "cam" }, "showing them is never saved");
    await action("show-filtered");
    assert.deepEqual(rowIds(host.innerHTML), ["a/0"]);

    await action("show-filtered");
    closeDetail();
    await openDetail(host, [], "movie", "tt2"); await flush();
    await action("toggle-sources");
    assert.deepEqual(rowIds(host.innerHTML), ["a/0"], "the next title starts filtered again");
    assert.match(host.innerHTML, /2 sources hidden by your filters\./);
  });
});

test("hidden counts and revealed row identity use playable entries across installations", async () => {
  await withSettings({ useAddonOrder: false, hideWords: "cam" }, async () => {
    const a = titled("a", ["Film 1080p", "Film CAM"]);
    const b = titled("b", ["Film CAM"]);
    a.streams.push({ name: "Film CAM", externalUrl: "https://media.invalid/external" });
    // A torrent may be playable after another desktop fixture primes its server.
    b.streams.push({ name: "Film CAM", ytId: "clip" }, { ...a.streams[0] });
    const f = fixture(movie, async () => [a, b]);
    const host = new Element();
    await openDetail(host, [], "movie", "tt1"); await flush();
    await action("toggle-sources");
    assert.match(host.innerHTML, /2 of 4 sources pass your saved filters/);
    assert.match(host.innerHTML, /2 sources hidden by your filters/);
    assert.deepEqual(rowIds(host.innerHTML), ["a/0", "b/0"]);
    await action("show-filtered");
    assert.match(host.innerHTML, /Showing 2 sources your filters would hide/);
    assert.deepEqual(rowIds(host.innerHTML), ["a/0", "a/1", "b/1", "b/0"], "the revealed CAM keeps its supplied position");
    await playRow(host, "b", "1");
    assert.equal(f.played.at(-1).url, "https://media.invalid/b/0");
    await action("source-sort", { sort: "best" });
    assert.deepEqual(rowIds(host.innerHTML), ["a/0", "a/1", "b/0", "b/1"]);
    await playRow(host, "b", "1");
    assert.equal(f.played.at(-1).url, "https://media.invalid/b/0");
    await action("show-filtered");
    assert.deepEqual(rowIds(host.innerHTML), ["a/0", "b/0"]);
  });
});

test("when the filters hide every source the title says so and offers Show anyway", async () => {
  await withSettings({ hideWords: "cam" }, async () => {
    fixture(movie, async () => [titled("a", ["Film CAM"])]);
    const host = new Element();
    await openDetail(host, [], "movie", "tt1"); await flush();
    assert.match(host.innerHTML, /Your filters hide the only source for this title\./);
    assert.doesNotMatch(host.innerHTML, /None of your add-ons returned a playable source/);
    assert.match(host.innerHTML, /data-action="show-filtered">Show anyway</);
    await action("show-filtered");
    assert.deepEqual(rowIds(host.innerHTML), ["a/0"], "the list opens with the hidden source");
    closeDetail();

    fixture(movie, async () => [titled("a", ["Film CAM", "Film HDCAM"])]);
    await openDetail(host, [], "movie", "tt2"); await flush();
    assert.match(host.innerHTML, /Your filters hide all 2 sources for this title\./);
  });
});

test("hiding them again after Show anyway closes the list it opened, leaving one way back", async () => {
  await withSettings({ hideWords: "cam" }, async () => {
    fixture(movie, async () => [titled("a", ["Film CAM", "Film HDCAM"])]);
    const host = new Element();
    await openDetail(host, [], "movie", "tt1"); await flush();
    const showControls = () => (host.innerHTML.match(/data-action="show-filtered"/g) ?? []).length;
    await action("show-filtered");
    assert.deepEqual(rowIds(host.innerHTML), ["a/0", "a/1"]);
    assert.equal(showControls(), 1, "one control while they are shown");
    assert.match(host.innerHTML, /data-action="show-filtered">Hide them again</);
    await action("show-filtered");
    assert.equal(showControls(), 1, "one way to show them again");
    assert.match(host.innerHTML, /data-action="show-filtered">Show anyway</);
    assert.doesNotMatch(host.innerHTML, /stream-panel|source-tools/, "no empty list is left open");
    await action("show-filtered");
    assert.deepEqual(rowIds(host.innerHTML), ["a/0", "a/1"], "Show anyway opens it again");
  });
});

test("the next title remembers Range and Codec without hiding Watch, and Reset clears them", async () => {
  await withSettings({ useAddonOrder: true }, async () => {
    const f = fixture(movie, async () => [titled("a", ["Film 1080p H.264", "Film 2160p DV HEVC"])]);
    const host = new Element();
    await openDetail(host, [], "movie", "tt1"); await flush();
    await action("toggle-sources");
    await action("quick-pick", { menu: "range", facet: "dv" });
    await action("quick-pick", { menu: "codec", facet: "hevc" });
    closeDetail();
    await openDetail(host, [], "movie", "tt2"); await flush();
    await action("toggle-sources");
    assert.match(host.innerHTML, />Range: Dolby Vision</);
    assert.match(host.innerHTML, />Codec: HEVC \/ H\.265</);
    assert.equal(rowIds(host.innerHTML).length, 1);
    await action("play-best");
    assert.equal(f.played.at(-1).url, "https://media.invalid/a/0", "Watch keeps the add-on's first choice");
    await action("quick-reset");
    closeDetail();
    await openDetail(host, [], "movie", "tt3"); await flush();
    await action("toggle-sources");
    assert.match(host.innerHTML, />Range: All</);
    assert.match(host.innerHTML, />Codec: All</);
    assert.equal(rowIds(host.innerHTML).length, 2);
  });
});

test("detached and private controls never overwrite the viewer's source picks", async t => {
  const page = globalThis.document;
  t.after(() => { closeDetail(); globalThis.document = page; });
  globalThis.document = {
    ...page, body: { appendChild() {} },
    createElement: () => ({ setAttribute() {}, remove() {}, style: {} }),
  };
  fixture(movie, async () => [titled("a", ["Film 2160p DV HEVC", "Film 1080p H.264"])]);
  const host = new Element();
  host.querySelectorAll = () => [];
  await openDetail(host, [], "movie", "tt1"); await flush();
  await action("toggle-sources");
  await action("quick-pick", { menu: "range", facet: "dv" });
  await handleDetailClick(new Element({ action: "quick-reset" }));
  assert.match(host.innerHTML, />Range: Dolby Vision</);
  await handleDetailClick(Object.assign(new Element({ action: "private-playback" }), { parentNode: host }));
  await action("quick-reset");
  await action("quick-pick", { menu: "codec", facet: "hevc" });
  assert.match(host.innerHTML, />Range: All</);
  assert.match(host.innerHTML, />Codec: HEVC \/ H\.265</);
  closeDetail();
  await openDetail(host, [], "movie", "tt2"); await flush();
  await action("toggle-sources");
  assert.match(host.innerHTML, />Range: Dolby Vision</);
  assert.match(host.innerHTML, />Codec: All</);
  closeDetail();
});

async function forgetFilters() {
  const { sourceFilterMemory } = await import("./sourceQuickFilterMemory.ts");
  assert.equal(sourceFilterMemory({ id: "local" }).toggle(), true);
}

test("with Remember filters off, range and codec narrow the list only and reset for the next title", async () => {
  await forgetFilters();
  await withSettings({ showSourceExplanations: true }, async () => {
    const f = fixture(movie, async () => [titled("a", ["Film 2160p DV HEVC", "Film 1080p HDR10 x264", "Film 1080p x265", "Film 720p"])]);
    const host = new Element();
    await openDetail(host, [], "movie", "tt1"); await flush();
    await action("toggle-sources");
    assert.match(host.innerHTML, /data-action="quick-menu" data-menu="range" aria-expanded="false">Range: All</);
    assert.match(host.innerHTML, /data-action="quick-menu" data-menu="codec" aria-expanded="false">Codec: All</);
    assert.doesNotMatch(host.innerHTML, /Cache:/, "no cache choice: the web has no account cache check");
    assert.doesNotMatch(host.innerHTML, /List only/, "the help shows once a filter is in use");

    await action("quick-menu", { menu: "range" });
    assert.match(host.innerHTML, /data-menu="range" aria-expanded="true"/);
    assert.match(host.innerHTML, /role="group" aria-label="Video range the add-on reports"/);
    for (const option of ["All ranges (4)", "Dolby Vision (1)", "HDR10 (1)", "Unknown (2)"]) {
      assert.ok(host.innerHTML.includes(`>${option}</button>`), option);
    }
    assert.doesNotMatch(host.innerHTML, />HLG \(/, "a choice with no sources is left out");
    assert.match(host.innerHTML, /List only: Watch and Quality are unchanged\. Range and codec are what the add-on reports, not checked\. Unknown means not stated, not SDR\./);

    await action("quick-pick", { menu: "range", facet: "bogus" });
    assert.equal(rowIds(host.innerHTML).length, 4, "an unknown choice changes nothing");
    await action("quick-pick", { menu: "range", facet: "unknown" });
    assert.deepEqual(rowIds(host.innerHTML), ["a/0", "a/1"], "positions within the filtered add-on");
    assert.match(host.innerHTML, /data-menu="range" aria-expanded="false">Range: Unknown</);
    assert.doesNotMatch(host.innerHTML, /aria-expanded="true"/, "picking closes the choices");
    assert.match(host.innerHTML, /data-action="quick-reset">Reset list filters</);
    await playRow(host, "a", "0");
    assert.equal(f.played.at(-1).url, "https://media.invalid/a/2", "the row plays what it shows");
    await action("play-best");
    assert.equal(f.played.at(-1).url, "https://media.invalid/a/1", "Watch ignores the list filters");

    await action("quick-pick", { menu: "codec", facet: "avc" });
    assert.deepEqual(rowIds(host.innerHTML), []);
    assert.match(host.innerHTML, />Codec: AVC \/ H\.264</);
    assert.match(host.innerHTML, /No sources match these list filters\. Choose All or Reset list filters\./);
    await action("quick-pick", { menu: "range", facet: "" });
    assert.deepEqual(rowIds(host.innerHTML), ["a/0"], "All clears one filter");
    await playRow(host, "a", "0");
    assert.equal(f.played.at(-1).url, "https://media.invalid/a/1");
    await action("quick-reset");
    assert.equal(rowIds(host.innerHTML).length, 4);
    assert.doesNotMatch(host.innerHTML, /Reset list filters/);

    await action("quick-pick", { menu: "range", facet: "unknown" });
    closeDetail();
    await openDetail(host, [], "movie", "tt2"); await flush();
    await action("toggle-sources");
    assert.match(host.innerHTML, />Range: All</, "the next title starts unfiltered");
    assert.equal(rowIds(host.innerHTML).length, 4);
  });
});

test("with one add-on chosen, the range and codec choices count only that add-on's sources", async () => {
  await withSettings({}, async () => {
    fixture(movie, async () => [titled("a", ["Film 2160p DV HEVC", "Film 2160p DV x265"]), titled("b", ["Film 1080p x264", "Film 720p x264"])]);
    const host = new Element();
    await openDetail(host, [], "movie", "tt1"); await flush();
    await action("toggle-sources");
    await action("filter", { base: "b" });
    await action("quick-menu", { menu: "range" });
    for (const option of ["All ranges (2)", "Unknown (2)"]) assert.ok(host.innerHTML.includes(`>${option}</button>`), option);
    assert.doesNotMatch(host.innerHTML, />Dolby Vision \(/, "a range the chosen add-on does not have is left out");
    await action("quick-menu", { menu: "codec" });
    for (const option of ["All codecs (2)", "AVC / H.264 (2)"]) assert.ok(host.innerHTML.includes(`>${option}</button>`), option);
    assert.doesNotMatch(host.innerHTML, />HEVC \/ H\.265 \(/);
    assert.match(host.innerHTML, /data-action="filter" data-base="">All \(4\)</, "the add-on chips still count every add-on");
    assert.match(host.innerHTML, /data-base="a">a \(2\)</);

    await action("filter", { base: "" });
    await action("quick-menu", { menu: "range" });
    for (const option of ["All ranges (4)", "Dolby Vision (2)", "Unknown (2)"]) {
      assert.ok(host.innerHTML.includes(`>${option}</button>`), `${option} with every add-on`);
    }
  });
});

test("with Remember filters off, a list filter is kept across a refresh and cleared for the next episode", async () => {
  await forgetFilters();
  await withSettings({}, async () => {
    fixture(() => series, async (id) => [titled("a", [`${id} 2160p DV`, `${id} 1080p`])]);
    const host = new Element();
    await openDetail(host, [], "series", series.id);
    await action("open-episode", { videoId: "tt123:1:1" }); await flush();
    await action("toggle-sources");
    await action("quick-pick", { menu: "range", facet: "dv" });
    assert.equal(rowIds(host.innerHTML).length, 1);
    await action("refresh-sources"); await flush();
    assert.equal(rowIds(host.innerHTML).length, 1, "a refresh keeps the list open and the choice");
    await action("close-episode");
    await action("open-episode", { videoId: "tt123:1:2" }); await flush();
    await action("toggle-sources");
    assert.equal(rowIds(host.innerHTML).length, 2, "the next episode starts unfiltered");
    assert.match(host.innerHTML, />Range: All</);
  });
});

/** Narrow an open episode's list every way a visit can: a range, an open choice and the hidden sources shown. */
async function narrowEpisodeList(host) {
  await action("toggle-sources");
  await action("quick-pick", { menu: "range", facet: "dv" });
  await action("quick-menu", { menu: "codec" });
  await action("show-filtered");
  assert.match(host.innerHTML, />Range: Dolby Vision</);
  assert.match(host.innerHTML, /data-menu="codec" aria-expanded="true"/);
  assert.match(host.innerHTML, /Hide it again/);
}

/** The list a new episode opens with: every range, no choices open, and the hidden source hidden again. */
function assertFreshEpisodeList(host) {
  assert.match(host.innerHTML, />Range: All</);
  assert.doesNotMatch(host.innerHTML, /aria-expanded="true"/, "no choices are left open");
  assert.deepEqual(rowIds(host.innerHTML), ["a/0", "a/1"], "the hidden source is hidden again");
  assert.match(host.innerHTML, /1 source hidden by your filters\./);
}

test("next episode keeps the viewer's range without carrying revealed results or an open menu", async () => {
  await withSettings({ hideWords: "cam" }, async () => {
    fixture(() => series, async id => [titled("a", [id + " 2160p DV", id + " 1080p", id + " 720p DV CAM"])]);
    const host = new Element();
    await openDetail(host, [], "series", series.id);
    await action("open-episode", { videoId: "tt123:1:1" }); await flush();
    await narrowEpisodeList(host);
    await action("open-episode", { videoId: "tt123:1:2" }); await flush();
    await action("toggle-sources");
    assert.match(host.innerHTML, />Range: Dolby Vision</);
    assert.doesNotMatch(host.innerHTML, /aria-expanded="true"/);
    assert.equal(rowIds(host.innerHTML).length, 1);
    assert.match(host.innerHTML, /1 source hidden by your filters\./);
  });
});

test("with Remember filters off, opening the next episode directly starts its list unfiltered", async () => {
  await forgetFilters();
  await withSettings({ hideWords: "cam" }, async () => {
    fixture(() => series, async (id) => [titled("a", [`${id} 2160p DV`, `${id} 1080p`, `${id} 720p CAM`])]);
    const host = new Element();
    await openDetail(host, [], "series", series.id);
    await action("open-episode", { videoId: "tt123:1:1" }); await flush();
    await narrowEpisodeList(host);
    await action("open-episode", { videoId: "tt123:1:2" }); await flush();
    await action("toggle-sources");
    assertFreshEpisodeList(host);
  });
});

test("with Remember filters off, the episode the player moves on to starts its list unfiltered", async () => {
  await forgetFilters();
  await withSettings({ hideWords: "cam" }, async () => {
    const f = fixture(() => series, async (id) => {
      const group = titled("a", [`${id} 2160p DV English`, `${id} 1080p`, `${id} 720p CAM`]);
      group.streams[0].url = `https://media.invalid/${id}`;
      group.streams[0].behaviorHints = { bingeGroup: "edition" };
      return [group];
    });
    const host = new Element();
    await openDetail(host, [], "series", series.id);
    await action("open-episode", { videoId: "tt123:1:1" }); await flush();
    await narrowEpisodeList(host);
    await action("play-best");
    f.played[0].options.onSourceOutcome(f.played[0].url, { kind: "played", width: 3840, height: 2160 });
    f.played.at(-1).options.onNextEpisode(); await flush();
    assert.deepEqual(f.played.map((p) => p.title), ["Series · S1E1", "Series · S1E2"], "the next episode plays");
    await action("toggle-sources");
    assertFreshEpisodeList(host);
  });
});

test("full rows keep distinct add-on name, release title and formatted description alongside badges", async () => {
  await withSettings({}, async () => {
    const item = {
      url: "https://media.invalid/example-transport/1",
      name: "⚡ Harbor · 4K", title: "Harbor.2026.2160p.WEB-DL.DV.HDR10P.DDP5.1.Atmos.H265-NIMBUS",
      description: "🎧 English   •   Original\n📦 18.4 GB &amp; more\n🔖 Group <b>HD</b>",
    };
    fixture(movie, async () => [{ transportUrl: "a", addonName: "Harbor", streams: [item] }]);
    const host = new Element();
    await openDetail(host, [], "movie", "tt1"); await flush();
    await action("toggle-sources");
    const [row] = rowsOf(host.innerHTML);
    const visual = row.slice(row.indexOf("stream-text"));
    assert.ok(visual.includes(item.title), "the name must not replace the original release title");
    assert.ok(visual.includes(item.name));
    assert.match(visual, /🎧 English   •   Original\n📦 18\.4 GB &amp; more\n🔖 Group &lt;b&gt;HD&lt;\/b&gt;/);
    assert.ok(row.slice(0, row.indexOf("stream-text")).includes(item.title), "screen readers also get the release");
    for (const badge of ["4K", "HARBOR", "DV", "HDR10+", "ATMOS 5.1", "HEVC"]) assert.ok(visual.includes(badge), badge);
    await action("quick-menu", { menu: "range" });
    assert.doesNotMatch(host.innerHTML, /List only:|Add-ons with matches|Estimated from reported formats|Follows add-on order/);
    assert.doesNotMatch(row, /example-transport|<b>HD/);
  });
});

test("source labels never render private URLs or split credentials, including screen reader text", async () => {
  await withSettings({}, async () => {
    const item = { url: "https://media.invalid/private/", name: "Harbor 1080p",
      title: "Title.WEB-DL.mp4\nAuthorization:", description: "sample-secret-value\nEnglish\nh&#116;tps&#58;//private.invalid/a\n📦 2.5 GB" };
    fixture(movie, async () => [{ transportUrl: "a", addonName: "Harbor", streams: [item] }]);
    const host = new Element();
    await openDetail(host, [], "movie", "tt2"); await flush();
    await action("toggle-sources");
    const [row] = rowsOf(host.innerHTML);
    assert.doesNotMatch(row, /sample-secret-value|Authorization:|private\.invalid|media\.invalid/i);
    assert.match(row, /Title\.WEB-DL\.mp4/);
    assert.match(row, /English/);
    assert.match(row, /📦 2\.5 GB/);
  });
});

test("release names and codec slashes remain as formatted by the add-on, without duplicating identical fields", async () => {
  await withSettings({}, async () => {
    const title = "Secret.Garden.2160p.WEB-DL.H265.mkv";
    fixture(movie, async () => [{ transportUrl: "a", addonName: "Harbor", streams: [
      { url: "https://media.invalid/a", name: "⚡ Harbor\n  4K", title,
        description: "🎧 English/Hindi\n🔍 DebridAccount • Provider\n\n✨ DV/HDR10+" },
      { url: "https://media.invalid/b", name: "Two", title, description: title },
    ] }]);
    const host = new Element();
    await openDetail(host, [], "movie", "tt4"); await flush();
    await action("toggle-sources");
    const [first, other] = rowsOf(host.innerHTML).map(row => row.slice(row.indexOf("stream-text")));
    assert.ok(first.includes(title));
    assert.ok(first.includes("⚡ Harbor\n  4K"));
    assert.ok(first.includes("🎧 English/Hindi\n🔍 DebridAccount • Provider\n\n✨ DV/HDR10+"));
    assert.equal(other.split(title).length, 2);
  });
});

test("compact rows keep the pills and facts, drop the long release text, and keep the full spoken label", async () => {
  await withSettings({ compactLabels: true }, async () => {
    fixture(movie, async () => [{ transportUrl: "a", addonName: "Harbor", streams: [
      { url: "https://media.invalid/a/0", name: "Harbor 1080p", description: "Saltwater.Meridian.2026.1080p.WEB-DL.DDP5.1.x264 4.4 GB" },
      { url: "https://media.invalid/a/1", name: "Mystery link" },
    ] }]);
    const host = new Element();
    await openDetail(host, [], "movie", "tt1"); await flush();
    await action("toggle-sources");
    const [full, bare] = rowsOf(host.innerHTML);
    assert.match(full, /^ stream-compact"/);
    assert.match(full, /qtag qtag-res">1080p</);
    assert.match(full, /class="stream-facts"/);
    assert.doesNotMatch(full, /stream-name|stream-desc/);
    assert.match(full, /aria-label="[^"]*Saltwater\.Meridian\.2026/, "the spoken label stays complete");
    assert.match(bare, /<div class="stream-name">Mystery link<\/div>/, "a row with nothing else keeps its name");
  });
});

test("Prefer words lift Watch and the saved Best list without changing Add-on order", async () => {
  await withSettings({ defaultSourceSort: "best", useAddonOrder: false, preferKeywords: "imax" }, async () => {
    const f = fixture(movie, async () => [titled("a", ["Film 1080p WEB-DL", "Film 720p WEB-DL IMAX"])]);
    const host = new Element();
    await openDetail(host, [], "movie", "tt1"); await flush();
    await action("toggle-sources");
    assert.match(rowsOf(host.innerHTML)[0], /Film 720p WEB-DL IMAX/, "the IMAX source moves up within its type");
    await playRow(host, "a", "0");
    assert.equal(f.played.at(-1).url, "https://media.invalid/a/1", "the top row is the IMAX source");
    await action("source-sort", { sort: "addon" });
    assert.match(rowsOf(host.innerHTML)[0], /Film 1080p WEB-DL/, "Add-on restores the supplied first row");
    assert.equal(globalThis.detailSettings.defaultSourceSort, "best", "the saved choice is unchanged");
    await action("play-best");
    assert.equal(f.played.at(-1).url, "https://media.invalid/a/1", "Watch follows the lift");
  });
});

test("the source list controls are styled, focus on a TV, and the Filtered pill draws no edge", async () => {
  const { readFileSync } = await import("node:fs");
  const css = readFileSync(new URL("../styles/app.css", import.meta.url), "utf8").replace(/\/\*[\s\S]*?\*\//g, "");
  const rule = (selector) => {
    const escaped = selector.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
    const found = [...css.matchAll(new RegExp(`(?:^|\\})\\s*${escaped}\\s*\\{([^}]+)\\}`, "g"))];
    assert.equal(found.length, 1, `one ${selector} rule`);
    return found[0][1];
  };
  for (const selector of [".source-tools", ".source-quick", ".source-help", ".source-hidden", ".stream-compact .stream-meta"]) rule(selector);
  assert.doesNotMatch(rule(".qtag-filtered"), /border/, "only the quality pill draws an edge");
  const tv = readFileSync(new URL("../styles/tv.css", import.meta.url), "utf8");
  assert.match(tv, /\.tv button:focus/, "every list control is a button, so the TV focus ring covers it");
});

test("the Quality picker offers and plays the preferred release for a flavour", async () => {
  await withSettings({ useAddonOrder: false, preferKeywords: "imax" }, async () => {
    const f = fixture(movie, async () => [titled("a", ["Film 1080p WEB-DL 8 GB", "Film 1080p WEB-DL IMAX 4 GB"])]);
    const host = new Element();
    await openDetail(host, [], "movie", "tt1"); await flush();
    await action("toggle-picker");
    await action("picker-tier", { tier: "1080p" });
    assert.match(host.innerHTML, /data-action="play-variant" data-tier="1080p" data-index="0">WEB  ·  4 GB</);
    const variant = new Element({ action: "play-variant", tier: "1080p", index: "0" });
    variant.parentNode = host;
    await handleDetailClick(variant);
    assert.equal(f.played.at(-1).options.viewerSelectedSource, true, "quality variant is explicit");
    assert.equal(f.played.at(-1).url, "https://media.invalid/a/1", "the variant plays the release it names");
  });
});

test("no web cache miss, provider claim or authored count proves a fresh uncached swarm", async t => {
  const location = globalThis.location;
  globalThis.location = { origin: "https://web.vortx.tv" };
  t.after(() => { delete globalThis.__TAURI__; globalThis.location = location; });
  globalThis.__TAURI__ = { core: { invoke: async () => "http://127.0.0.1:11470" } };
  const desktop = await import("./desktop.ts");
  assert.equal(await desktop.primeTorrentServer(), true);
  await withSettings({},async () => {
    const descriptions = ["Seeders: 1","👤 1402","Uncached Seeds 9 Peers 3","Seeders: 0","Seeders: -1","Seeders: 2.5",
      "👤 1,402","Seeders: 2e5","Seeders: 1000001","👤 3 Seeds: 4","Cached Seeders: 5","⚡ Uncached Seeders: 6",
      "Seeders: 7","Seeders: 8","Seeders: 9","unknown","Seeders: 11","NZB Usenet Seeders: 12",
      "RealDebrid Seeders: 13","Seeders: 14/12","{cached} Seeders: 15","14 seeds","Seeders:\u00a014",
      "14\u00a0seeders","👤\u00a014","The Bad Seed 2018","The Bad Seeds 2018","1.2k seeders","3e2 seeds"];
    const streams = descriptions.map((description,i) => ({ description, name:"Film 720p", infoHash:i.toString(16).padStart(40,"0") }));
    Object.assign(streams[1], { cached: false, waitingSeeders: 1402, waitingObservedAt: Date.now() });
    streams[12].infoHash = "invalid";
    streams[13].url = "https://media.invalid/direct";
    streams[14].externalUrl = "https://media.invalid/external";
    streams[16].fileIdx = -1;
    fixture(movie,async () => [{ transportUrl:"p", addonName:"Fixture", streams }]);
    const host = new Element();
    await openDetail(host, [], "movie", "tt1"); await flush();
    await action("toggle-sources");
    const rows = rowsOf(host.innerHTML);
    assert.equal(rows.length,streams.length);
    for (const [i, description] of descriptions.entries()) {
      const row = rows.find(row => row.includes('data-index="'+i+'"'));
      assert.doesNotMatch(row, /\d+ seeders?\b/, description);
      const speech = row.match(/aria-label="([^"]*)"/)[1];
      assert.match(speech, /Film 720p/);
      if (i >= 21 && i <= 24) assert.doesNotMatch(speech, /14/, description);
      if (i === 25 || i === 26) {
        assert.ok(speech.includes(description), speech);
        continue;
      }
      if (i === 27 || i === 28) assert.doesNotMatch(speech, /1\.2k|3e2/, description);
      assert.doesNotMatch(speech, /👤|\b(?:seeds|seeders?)\s*:?\s*[-+]?\d/i, description);
    }
  });
});

test("seeder evidence cannot span source fields, split numbers or ranges", async t => {
  const location = globalThis.location;
  globalThis.location = { origin: "https://web.vortx.tv" };
  t.after(() => { delete globalThis.__TAURI__; globalThis.location = location; });
  globalThis.__TAURI__ = { core: { invoke: async () => "http://127.0.0.1:11470" } };
  const desktop = await import("./desktop.ts");
  assert.equal(await desktop.primeTorrentServer(), true);
  await withSettings({},async () => {
    const rows = [
      {name:"Seeders:",title:"2025 Film 720p"}, {title:"👤",description:"47"},
      {title:"Seeds 24",behaviorHints:{ filename:"Peers 32" }},
      ...["Seeders: 1\u202f402","Seeders: 3 - 5","Seeders: 3 to 5","👤 3 / 5","Seeders: 1 200",
        "Seeds 1 402 Peers 9","Seeders: 1 – 3","Seeders: 3.5", "Seeders: 2 – 5 Peers 7"].map(description => ({description})),
      {name:"Seeders: 3",title:"👤 5"}
    ];
    const streams = rows.map((fields,i) => ({...fields,infoHash:i.toString(16).padStart(40,"0")}));
    fixture(movie,async () => [{transportUrl:"p",addonName:"Fixture",streams}]);
    const host = new Element();
    await openDetail(host, [], "movie", "tt1"); await flush();
    await action("toggle-sources");
    const displayed = rowsOf(host.innerHTML);
    assert.equal(displayed.length,streams.length);
    assert.deepEqual(displayed.filter(row => /\d+ seeders?\b/.test(row)).map(row => row.match(/data-index="(\d+)"/)[1]),[]);
  });
});

const identified = (i, changes = {}) => ({
  url: "https://media.invalid/path/" + i + ".mp4",
  infoHash: "0123456789abcdef0123456789abcdef01234567", fileIdx: 0,
  title: "Episode S01E01 1080p", description: "English AAC", name: "[RD+] WEB-DL",
  behaviorHints: { filename: "episode.S01E01.mp4", bingeGroup: "standard" }, ...changes,
});
const alternativeCount = host => (host.innerHTML.match(/data-action="source-alternatives"/g) ?? []).length;
test("only an exact file and matching release details group on the visible page", async () => {
  const original = identified(0);
  const alternate = identified(1);
  const rejected = [
    { infoHash: undefined }, { infoHash: "not a hash" }, { infoHash: "f".repeat(40) }, { fileIdx: undefined },
    { fileIdx: 1 }, { fileIdx: -1 }, { fileIdx: "0" }, { fileIdx: 0.2 }, { fileIdx: 2 ** 32 },
    { title: "Episode S01E02 1080p" }, { title: "Episode S01E01 extended 1080p" }, { description: "French AAC" },
    { behaviorHints: { ...original.behaviorHints, filename: "other.mkv" } },
    { behaviorHints: { ...original.behaviorHints, bingeGroup: "extended" } },
    { behaviorHints: { ...original.behaviorHints, notWebReady: true } },
    { behaviorHints: { ...original.behaviorHints, proxyHeaders: {} } }, { drm: {} }, { subtitles: [] },
    { url: original.url }, { url: original.url + "#section" }, { url: "https://media.invalid/adaptive.m3u8" },
    { url: alternate.url + "?audio=2" }, { behaviorHints: { ...original.behaviorHints, notWebReady: 0 } },
    { externalUrl: "https://external.invalid/" }, { ytId: "another" },
  ];
  for (const changes of [{}, ...rejected]) {
    fixture(movie, async () => [{ ...group("a"), streams: [original, { ...alternate, ...changes }] }]);
    const host = new Element();
    await openDetail(host, [], "movie", "tt1"); await flush();
    await action("toggle-sources");
    assert.equal(alternativeCount(host), Object.keys(changes).length ? 0 : 1, JSON.stringify(changes));
    assert.deepEqual(rowIds(host.innerHTML), ["a/0", "a/1"]);
    closeDetail();
  }
});

test("a cross-page group keeps initial rendering bounded, honours limits and skips live listings", async () => {
  const host = new Element();
  const items = Array.from({ length: 42 }, (_, index) => identified(index));
  fixture(movie, async () => [{ ...group("a"), streams: items }]);
  await openDetail(host, [], "movie", "tt1"); await flush();
  await action("toggle-sources");
  assert.equal(alternativeCount(host), 1);
  assert.equal(rowIds(host.innerHTML).length, 40);
  assert.match(host.innerHTML, /Sources 1–40 of 42/);
  await action("source-page", { page: "1" });
  assert.deepEqual(rowIds(host.innerHTML), ["a/40", "a/41"]);
  assert.equal(alternativeCount(host), 1);
  await action("source-limit");
  assert.deepEqual(rowIds(host.innerHTML), ["a/0", "a/1", "a/2"]);
  closeDetail();
  fixture(id => ({ ...movie(id), isLive: true }), async () => [{ ...group("a"), streams: items.slice(0, 2) }]);
  await openDetail(host, [], "movie", "tt1"); await flush();
  await action("toggle-sources");
  assert.equal(alternativeCount(host), 0);
  closeDetail();
});

test("only the exact active direct source offers its attached caption choices", async t => {
  t.after(() => closeDetail());
  const transportUrl = "https://installed.example.org/manifest.json";
  const installed = { transportUrl, manifest: { name: "Example", id: "example", resources: ["stream"], types: ["movie"] } };
  const media = "https://media.example.org";
  const normal = { id: "normal", lang: "fr", url: media + "/dialogue.srt" };
  const row = { url: media + "/feature.mp4", name: "One", description: "First edition", sources: ["a"],
    behaviorHints: { filename: "feature.mp4", videoHash: "1234", videoSize: 4200, bingeGroup: "first" },
    opaque: { kept: 42 }, subtitles: [
      normal, false, { id: "broken", url: "file:///invalid.srt", lang: "fr" },
      { id: "signs", lang: "fr", label: "Signs", forced: true, url: media + "/signs.vtt" },
      { ...normal, url: media + "/duplicate.srt" }, { ...normal, id: "other", lang: "zh-Hant" },
      { id: "unapproved", lang: "es", url: media + "/extra.srt", headers: { Example: "sample" } },
    ] };
  const second = { url: media + "/other.mp4", name: "Other" };
  const source = { transportUrl, addonName: "Example", streams: [row, second] };
  const f = fixture(movie, async () => [source]);
  const before = JSON.stringify(row);
  f.installed = [transportUrl];
  browserStorage.setItem("vortx.web.addons.v1", JSON.stringify(f.installed));
  t.after(() => browserStorage.removeItem("vortx.web.addons.v1"));
  await openDetail(new Element(), [installed], "movie", "tt1"); await flush();
  await action("play-best");
  const choose = f.played[0].options.streamSubtitles;
  assert.deepEqual(choose(row.url, []).map(s => s.id), ["normal", "signs"]);
  assert.deepEqual(choose(row.url, [normal]).map(s => s.id), ["signs"]);
  assert.deepEqual(choose(second.url, []), []);
  assert.equal(JSON.stringify(row), before, "preserve provider extensions verbatim");
  for (const key of ["headers", "proxyHeaders", "drm", "licenseUrl"]) {
    row[key] = {};
    assert.deepEqual(choose(row.url, []), []);
    delete row[key];
  }
  row.behaviorHints.proxyHeaders = {};
  assert.deepEqual(choose(row.url, []), []);
  delete row.behaviorHints.proxyHeaders;
  closeDetail();
  assert.deepEqual(choose(row.url, []), []);
});

test("declared or conflicting protection stays in Sources without opening the file or leaking the declaration", async () => {
  const url = "https://media.invalid/film.mp4?signature=example";
  for (const fields of [{ drm: {} }, { behaviorHints: { drm: { type: "unknown" } } },
    { licenseUrl: "private marker" }, { keySystem: "unknown" }, { encrypted: true },
    { isDrmProtected: true }, { behaviorHints: { licenseType: "widevine" } },
    { protected: false, behaviorHints: { contentProtection: "unknown" } }]) {
    const f = fixture(movie, async () => [{ ...group("a"), streams: [{ url, name: "1080p", ...fields }] }]);
    const host = new Element();
    await openDetail(host, [], "movie", "tt1"); await flush();
    await action("play-best");
    assert.equal(f.played.length, 0);
    assert.match(host.innerHTML, /protected.*another source/i);
    assert.doesNotMatch(host.innerHTML, /private marker|signature=example/i);
    await action("toggle-sources");
    await playRow(host, "a", 0);
    assert.equal(f.played.length, 0);
    closeDetail();
  }
});

test("the player retains signed clear and ordinary playlist choices and omits protected automatic mirrors", async () => {
  for (const ext of ["mp4", "m3u8", "mpd"]) {
    const url = "https://media.invalid/film." + ext + "?signature=drm";
    const row = { url, name: "Widevine Road 1080p", encrypted: false, behaviorHints: { filename: "drm.mp4" } };
    const blocked = { ...row, url: "https://media.invalid/second.mp4", drm: true };
    const f = fixture(movie, async () => [{ ...group("a"), streams: [row, blocked] }]);
    const host = new Element();
    await openDetail(host, [], "movie", "tt1"); await flush();
    await action("toggle-sources");
    await playRow(host, "a", 0);
    assert.equal(f.played.length, 1);
    assert.equal(f.played[0].url, url);
    assert.deepEqual(f.played[0].options.fallbacks, [url]);
    closeDetail();
  }
});

test("an otherwise matching mirror cannot inherit playback rights", async () => {
  const primary = identified(0), blocked = identified(1, { drm: { type: "test" } }), allowed = identified(2);
  const f = fixture(movie, async () => [{ ...group("a"), streams: [primary, blocked, allowed] }]);
  const host = new Element();
  await openDetail(host, [], "movie", "tt1"); await flush();
  await action("toggle-sources");
  await playRow(host, "a", 0);
  assert.deepEqual(f.played[0].options.fallbacks, [primary.url, allowed.url]);
  closeDetail();
});

test("an explicit encryption scheme also requires permission", async () => {
  const f = fixture(movie, async () => [{ ...group("a"), streams: [identified(0, { encryptionScheme: "cenc" })] }]);
  const host = new Element();
  await openDetail(host, [], "movie", "tt1"); await flush();
  await action("play-best");
  assert.equal(f.played.length, 0);
  assert.match(host.innerHTML, /protected.*another source/i);
  closeDetail();
});

test("ordinary attribution and explicit clear declarations never become protection evidence", async () => {
  const row = identified(0, { license: "CC-BY", drmFree: true, isProtected: false, drmProtected: false,
    behaviorHints: { isDrmProtected: false } });
  const f = fixture(movie, async () => [{ ...group("a"), streams: [row] }]);
  const host = new Element();
  await openDetail(host, [], "movie", "tt1"); await flush();
  await action("play-best");
  assert.equal(f.played[0]?.url, row.url);
  closeDetail();
});

test("a nested licence declaration is not ordinary text attribution", async () => {
  for (const fields of [{ license: { keySystem: "widevine", licenseUrl: "opaque" } },
    { behaviorHints: { licence: { type: "unknown" } } }]) {
    const f = fixture(movie, async () => [{ ...group("a"), streams: [identified(0, fields)] }]);
    const host = new Element();
    await openDetail(host, [], "movie", "tt1"); await flush();
    await action("play-best");
    assert.equal(f.played.length, 0);
    assert.match(host.innerHTML, /protected.*another source/i);
    closeDetail();
  }
});

test("even raw archive-only results explain unavailability without Watch, YouTube or torrent fallback", async () => {
  const rows = ["rarUrls","zipUrls","7zipUrls","tgzUrls","tarUrls"].map(key=>({
    [key]:null, url:"https://hidden.invalid/film.mp4", name:"hidden", ytId:"aaaaaaaaaaa", fileMustInclude:["["],
  }));
  const f = fixture(id=>({...movie(id),trailerStreams:rows}),async()=>[{transportUrl:"a",addonName:"A",streams:rows}]);
  const host = new Element();
  await openDetail(host, [], "movie", "tt1"); await flush();
  assert.doesNotMatch(host.innerHTML,/data-action="(?:play-best|play-trailer|play-stream)"|hidden.invalid|only sources found are torrents/);
  for (const name of ["RAR","ZIP","7z","TGZ","TAR"]) assert.ok(host.innerHTML.includes(name+" archive"));
  await action("play-best");
  assert.equal(f.played.length,0);
  closeDetail();
});

test("archive conflicts remain separate from neighbouring Watch and fallback choices", async () => {
  const {isPlayable,isTorrent,continuityFacts,linkAvailability,variantOptions,tiers} = await import("./streamRanking.ts");
  const {isUsenetDirect} = await import("./usenetReleaseMemory.ts");
  const {playbackFallbacks} = await import("./streamRanking.ts");
  const left = {name:"Left 720p",url:"https://example.invalid/left.mp4"};
  const right = {name:"Right 720p",url:"https://example.invalid/right.mp4"};
  const row = {name:"Usenet 2160p",url:"https://hidden.invalid/film.mp4",rarUrls:[]};
  assert.equal(isPlayable(row),false);
  assert.equal(isTorrent({...row,url:undefined,infoHash:"c".repeat(40)}),false);
  assert.equal(isUsenetDirect(row),false);
  assert.equal(linkAvailability(row),null);
  assert.equal(continuityFacts(row),null);
  assert.deepEqual(tiers([{streams:[row]}]),[]);
  assert.deepEqual(variantOptions([{streams:[row]}],"4K"),[]);
  const f = fixture(movie,async()=>[{transportUrl:"a",addonName:"A",streams:[left,row,right]}]);
  const host = new Element();
  await openDetail(host, [], "movie", "tt1"); await flush();
  await action("toggle-sources");
  assert.equal((host.innerHTML.match(/data-action="play-stream"/g)??[]).length,2);
  assert.match(host.innerHTML,/A · 2 · RAR archive/);
  await action("play-best");
  assert.deepEqual(playbackFallbacks([{streams:[left,row,right]}]),[left,right]);
  assert.deepEqual(f.played[0].options.fallbacks,[left.url], "no automatic switch without continuity evidence");
  closeDetail();
});

test("an external placeholder alongside an archive is not reported as torrents only", async () => {
  fixture(movie,async()=>[{transportUrl:"a",addonName:"A",streams:[{zipUrls:null},{externalUrl:"opaque"}]}]);
  const host = new Element();
  await openDetail(host, [], "movie", "tt1"); await flush();
  assert.doesNotMatch(host.innerHTML,/only sources found are torrents/i);
  assert.match(host.innerHTML,/ZIP archive/);
  closeDetail();
});

test("an unavailable preview is bounded and counts even undisplayed archive rows", async () => {
  const streams = Array.from({length:500},()=>({tarUrls:null}));
  fixture(movie,async()=>[{transportUrl:"a",addonName:"A",streams}]);
  const host = new Element();
  await openDetail(host, [], "movie", "tt1"); await flush();
  assert.equal((host.innerHTML.match(/TAR archive/g)??[]).length,20);
  assert.match(host.innerHTML,/first 20 of 500/);
  closeDetail();
});

test("scrub preview proof belongs to the exact installed edition and unchanged episode", async t => {
  t.after(() => closeDetail());
  const id = "tt1111111", url = "https://media.invalid/private.mp4?token=private";
  const row = { url, name: "Film 1080p", behaviorHints: { videoHash: "1234567890ABCDEF", videoSize: 4200 } };
  const f = fixture(() => ({ type: "series", id, name: "Title", videos: [
    { id: id + ":1:2", season: 1, episode: 2, title: "Episode" },
  ] }), async () => [{ transportUrl: "a", addonName: "A", streams: [row] }]);
  await openDetail(new Element(), [], "series", id); await flush();
  await action("open-episode", { videoId: id + ":1:2" });
  await action("play-best");
  const selection = f.played[0].options.momentSource;
  assert.equal(selection(url + "other"), null);
  const { preview } = selection(url);
  assert.equal(preview?.path, "/series/tt1111111/1/2");
  assert.equal(preview.current(), true);
  assert.doesNotMatch(JSON.stringify(preview), /media.invalid|private|token|Film/);
  row.behaviorHints.videoSize++;
  assert.equal(preview.current(), false);
  delete row.behaviorHints.videoHash;
  assert.equal(selection(url).preview, undefined, "ordinary saved moments must remain available");
});

test("source explanations are opt-in on Watch, rows, filters, Quality and both player source menus", async () => {
  for (const enabled of [undefined, true, false]) {
    await withSettings({ showSourceExplanations: enabled }, async () => {
      const files = titled("choice", ["Film 1080p H264 AAC English", "Other 720p"]);
      files.streams[0].description = "Original release description";
      const f = fixture(movie, async () => [files]);
      const host = new Element();
      await openDetail(host, [], "movie", "tt54"); await flush();
      const check = (text, pattern) => enabled ? assert.match(text, pattern) : assert.doesNotMatch(text, pattern);
      check(host.innerHTML, /data-watch-reason/);
      await action("toggle-sources");
      await action("quick-menu", {menu:"codec"});
      assert.deepEqual(rowIds(host.innerHTML), ["choice/0", "choice/1"]);
      assert.match(rowsOf(host.innerHTML)[0], /Film 1080p H264 AAC English/);
      assert.match(rowsOf(host.innerHTML)[0], /Original release description/);
      assert.match(host.innerHTML, /data-action="source-compatible"/);
      check(rowsOf(host.innerHTML)[0], /Watch pick/);
      for (const pattern of [/List only: Watch/, /Format estimates use reported details/, /Every word must match/]) {
        check(host.innerHTML, pattern);
      }
      await action("toggle-picker");
      await action("picker-tier", {tier:"1080p"});
      const variant = host.innerHTML.match(/data-action="play-variant"[^>]*>(.*?)<\/button>/s)?.[1];
      assert.ok(variant);
      check(variant, /source-guidance/);
      check(variant, /Watch pick/);
      await action("play-best");
      const { url, options } = f.played[0];
      assert.equal(url, files.streams[0].url);
      check(options.sourcePresentation(url).reason ?? "", /Watch pick/);
      check(options.browse.sources(url).find(row => row.current).explain(), /Watch pick/);
    });
  }
});

test("Quality keeps the protected source warning with or without optional explanations", async () => {
  for (const showSourceExplanations of [false, true]) {
    await withSettings({ showSourceExplanations }, async () => {
      const files = titled("blocked", ["Film 1080p"]);
      files.streams[0].drm = true;
      const f = fixture(movie, async () => [files]);
      const host = new Element();
      await openDetail(host, [], "movie", "tt55"); await flush();
      await action("toggle-picker");
      await action("picker-tier", {tier:"1080p"});
      const variant = host.innerHTML.match(/data-action="play-variant"[^>]*>(.*?)<\/button>/s)?.[1];
      assert.match(variant, /Protected source · Unavailable here/);
      assert.deepEqual(f.played, []);
    });
  }
});

test("source guidance follows the real Watch cap, preference, audio and saved-filter decisions", async () => {
  await withSettings({showSourceExplanations:true, preferredQuality:1080, preferKeywords:"winner", hideWords:"skip", audioLang:"en"}, async () => {
    const files = titled("a", ["Film 2160p H264 AAC English", "Film 720p winner H264 AAC English",
      "Film 1080p HEVC DTS German", "Film 1080p skip", "Film"]);
    for (const row of files.streams) row.url += ".mp4?token=private-link";
    const f = fixture(movie, async () => [files]);
    const host = new Element();
    await openDetail(host, [], "movie", "tt42"); await flush();
    assert.match(host.innerHTML, /Watch pick.*Preferred word/);
    await action("toggle-sources");
    await action("show-filtered");
    const [high, pick, risk, hidden, unknown] = rowsOf(host.innerHTML);
    assert.match(high, /Above your preferred 1080p/);
    assert.match(pick, /Watch pick.*Preferred word.*Likely compatible.*Preferred audio listed/);
    assert.match(risk, /Audio may be silent.*Preferred audio unconfirmed/);
    assert.match(hidden, /Matches a Hide rule/);
    assert.match(unknown, /Compatibility unknown/);
    assert.doesNotMatch(host.innerHTML, /private-link|media\.invalid/);
    await action("play-best");
    assert.equal(f.played[0].url, files.streams[1].url);
    assert.match(f.played[0].options.sourcePresentation(f.played[0].url).reason, /Watch pick.*Preferred word/);
    await action("toggle-picker");
    await action("picker-tier", {tier:"720p"});
    assert.match(host.innerHTML, /data-action="play-variant"[^>]*>[\s\S]*?Watch pick/);
  });
});

test("source guidance keeps empty slots, row identity, user filters and Watch independent of compatibility", async () => {
  await withSettings({preferredQuality:720}, async () => {
    const first = titled("a", ["The 720p choice"]);
    const second = titled("b", ["Film 4K HEVC DTS", "Film 1080p H.264 AAC", "Film 720p H264 AAC"]);
    for (const row of second.streams) row.url += ".mp4";
    second.streams[2].drm = true;
    const f = fixture(movie, async () => [first, second]);
    const host = new Element();
    await openDetail(host, [], "movie", "tt43"); await flush();
    await action("toggle-sources");
    assert.match(host.innerHTML, /data-action="source-compatible" aria-pressed="false"/);
    assert.match(rowsOf(host.innerHTML).at(-1), /Protected source/);
    await handleDetailClick(Object.assign(new Element({action:"source-compatible"}),{parentNode:host}));
    assert.deepEqual(rowIds(host.innerHTML), ["b/0"]);
    assert.match(host.innerHTML, /Show all formats/);
    assert.match(host.innerHTML, /1 of 4 sources/);
    await playRow(host, "b", "0");
    assert.equal(f.played.at(-1).url, second.streams[1].url);
    const menu = f.played.at(-1).options.browse;
    assert.equal(menu.compatibleOnly, true);
    assert.deepEqual(menu.sources().map(row => row.stream), [second.streams[1]]);
    assert.equal(menu.sources(undefined, false).length, 3, "all formats still excludes protected switches");
    await action("play-best");
    assert.equal(f.played.at(-1).url, first.streams[0].url);
    await action("quick-pick", {menu:"codec",facet:"hevc"});
    assert.deepEqual(rowIds(host.innerHTML), []);
    assert.match(host.innerHTML, /No likely compatible sources/);
    await handleDetailClick(Object.assign(new Element({action:"source-compatible"}),{parentNode:host}));
    assert.deepEqual(rowIds(host.innerHTML), ["b/0"]);
    assert.match(rowsOf(host.innerHTML)[0], /DTS/);
    await action("quick-reset");
    assert.equal(rowsOf(host.innerHTML).length, 4);
  });
});

test("source guidance attributes starts to the exact row and viewer, never to a click, abort or stale session", async () => {
  await withSettings({}, async () => {
    const first = titled("a", ["Film 1080p"]);
    const other = titled("b", ["Film 1080p"]);
    const url = first.streams[0].url;
    other.streams[0].url = url;
    const f = fixture(movie, async () => [first, other]);
    const host = new Element();
    await openDetail(host, [], "movie", "tt44"); await flush();
    await action("toggle-sources");
    await playRow(host, "b", "0");
    const { options } = f.played[0];
    const observed = () => options.browse.sources(url).map(row => row.explain());
    assert.doesNotMatch(observed().join(" "), /started here|Recent .*failure/i);
    options.onSourceOutcome(url, {kind:"failed",code:1});
    options.onSourceOutcome(url + "unknown", {kind:"played"});
    assert.doesNotMatch(observed().join(" "), /started here|Recent .*failure/i);
    options.onSourceOutcome(url, {kind:"played",width:1920,height:1080});
    assert.doesNotMatch(observed()[0], /Last to start/);
    assert.match(observed()[1], /Last to start here/);
    await playRow(host, "b", "0");
    f.played[1].options.onSourceOutcome(url, {kind:"failed",code:3});
    options.onSourceOutcome(url, {kind:"played"});
    await action("source-sort", {sort:"addon"});
    assert.match(rowsOf(host.innerHTML)[1], /1 of 2 starts worked.*Recent decode failure/);
    assert.ok(![...browserStorage.values.values()].some(v => v.includes(url)));
    const previous = browserStorage.getItem("vortx.web.profiles.v1");
    try {
      browserStorage.setItem("vortx.web.profiles.v1", JSON.stringify([{id:"other",name:"Other",look:{}}]));
      await openDetail(host, [], "movie", "tt44"); await flush();
      await action("toggle-sources");
      assert.doesNotMatch(host.innerHTML, /Last to start|Recent decode failure/);
    } finally { browserStorage.setItem("vortx.web.profiles.v1", previous); }
  });
});

test("source guidance explains explicit playback, and an empty estimate cannot trap the controller", async () => {
  await withSettings({showSourceExplanations:true}, async () => {
    const files = titled("a", ["Film 1080p", "Film 720p"]);
    const f = fixture(movie, async () => [files]);
    const host = new Element();
    host.querySelectorAll = () => [];
    await openDetail(host, [], "movie", "tt45"); await flush();
    await action("toggle-sources");
    await playRow(host, "a", "1");
    const active = f.played[0];
    assert.match(active.options.sourcePresentation(active.url).reason, /Your choice/);
    assert.match(active.options.browse.sources(active.url).find(row=>row.current).explain(), /Your choice/);
    const button = new Element({action:"source-compatible"});
    button.parentNode = host;
    await handleDetailClick(button);
    assert.equal(rowsOf(host.innerHTML).length,0);
    await action("play-best");
    assert.equal(f.played.at(-1).options.onShowSources(),true);
    assert.equal(rowsOf(host.innerHTML).length,2);
    assert.equal(f.played.length,2);
  });
});

test("source guidance explains the choice at the press after settings changed on a mounted page", async () => {
  await withSettings({showSourceExplanations:true, preferredQuality:1080}, async () => {
    const files = titled("a", ["Film 1080p", "Film 720p"]);
    const f = fixture(movie, async () => [files]);
    const host = new Element();
    await openDetail(host, [], "movie", "tt46"); await flush();
    await action("toggle-sources");
    assert.match(rowsOf(host.innerHTML)[0], /Watch pick/);
    globalThis.detailSettings.preferredQuality = 720;
    await action("play-best");
    const {url,options} = f.played[0];
    assert.equal(url,files.streams[1].url);
    assert.match(options.sourcePresentation(url).reason,/Watch pick.*Within your preferred 720p/);
    assert.doesNotMatch(options.sourcePresentation(url).reason,/Lower quality score/);
  });
});

test("source guidance preserves 1200 row pagination, provider counts and exact route after narrowing", async () => {
  await withSettings({preferredQuality:720}, async () => {
    const files = group("a",1200);
    const last = files.streams.at(-1);
    last.name = "Film 720p H.264 AAC";
    last.url += ".mp4";
    const f = fixture(movie, async () => [files]);
    const host = new Element();
    await openDetail(host, [], "movie", "tt47"); await flush();
    await action("toggle-sources");
    assert.ok(rowsOf(host.innerHTML).length <= 48);
    await handleDetailClick(Object.assign(new Element({action:"source-compatible"}),{parentNode:host}));
    assert.match(host.innerHTML,/1 of 1200 sources/);
    assert.equal(rowsOf(host.innerHTML).length,1);
    assert.equal(f.played.length,0);
    await playRow(host,"a","0");
    assert.equal(f.played[0].url,last.url);
  });
});

test("source guidance counts the actual final shortlist and distinguishes web preference from fallback", async () => {
  await withSettings({showSourceExplanations:true, preferredQuality:1080}, async () => {
    const files = titled("a", ["Film 2160p", "Film 1080p HEVC", "Film 720p H264 AAC"]);
    const f = fixture(movie, async () => [files]);
    const host = new Element();
    await openDetail(host, [], "movie", "tt48"); await flush();
    assert.match(host.innerHTML, /Watch pick.*Only web-ready match/);
    await action("play-best");
    assert.equal(f.played.at(-1).url,files.streams[2].url);
    assert.match(f.played.at(-1).options.sourcePresentation(files.streams[2].url).reason,/Only web-ready match/);
    files.streams.pop();
    await openDetail(host, [], "movie", "tt49"); await flush();
    assert.match(host.innerHTML, /Watch pick.*No web-ready match/);
    await action("play-best");
    assert.equal(f.played.at(-1).url,files.streams[1].url);
    assert.equal(f.played.length,2);
  });
});
